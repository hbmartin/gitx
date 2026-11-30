import CryptoKit
import Darwin
import GitXCore
import QuickLookUI
import Synchronization

// swiftlint:disable:next unused_import -- Logger interpolation requires OSLog.
import OSLog

nonisolated struct HistoryExternalPreviewRequest: Sendable {
    struct Key: Hashable, Sendable {
        let gitDirectory: Data
        let workingDirectory: Data?
        let revision: String
        let rawPath: Data
    }

    let repository: QuickLookGitRepositoryDescriptor
    let revision: String
    let rawPath: Data
    let path: String

    var key: Key {
        Key(
            gitDirectory: Data(repository.gitDirectoryPath.utf8),
            workingDirectory: repository.workingDirectoryPath.map { Data($0.utf8) },
            revision: revision,
            rawPath: rawPath
        )
    }

    var fileName: String {
        (path as NSString).lastPathComponent
    }
}

private nonisolated enum HistoryExternalPreviewError: LocalizedError {
    case invalidBlob
    case unavailableFile
    case unavailableLFS(LFSPointer)
    case invalidLFS(LFSPointer)
    case cannotOpen(String)

    var errorDescription: String? {
        switch self {
        case .invalidBlob:
            "Git did not return a complete file for this revision."
        case .unavailableFile:
            "The selected file could not be located in this revision."
        case let .unavailableLFS(pointer):
            "Download the Git LFS content (\(LFSPresentation.byteCount(pointer.size))), then try again."
        case let .invalidLFS(pointer):
            "The local Git LFS object (sha256 \(pointer.abbreviatedOID)…) is incomplete or corrupt."
        case let .cannotOpen(name):
            "Couldn’t open “\(name)” in its default application."
        }
    }
}

/// The prepared file lives as long as Quick Look holds its item. Files handed to an external application retain
/// the usual system temporary-file lifetime because GitX cannot observe when that application is done reading.
final nonisolated class HistoryExternalPreviewFile: Sendable {
    let url: URL
    private let ownedDirectory: URL?
    private let keepForExternalApp = Mutex(false)
    private let modifiedAt: Date?

    init(url: URL, ownedDirectory: URL? = nil) {
        self.url = url
        self.ownedDirectory = ownedDirectory
        modifiedAt = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    deinit {
        guard let ownedDirectory, !keepForExternalApp.withLock({ $0 }) else { return }
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: ownedDirectory)
        }
    }

    var isCurrent: Bool {
        guard let modifiedAt else { return false }
        // Use a fresh URL so resource-value caching cannot hide an external edit.
        let fresh = URL(fileURLWithPath: url.path)
        return (try? fresh.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) == modifiedAt
    }

    func retainForExternalApp() {
        keepForExternalApp.withLock { $0 = true }
    }

    func quickLookItem(title: String? = nil) -> any QLPreviewItem & Sendable {
        HistoryQuickLookItem(file: self, title: title)
    }

    static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GitX-History-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
}

// swift6-safety-justification: Only the owning worker configures and launches the task. The cancellation callback
// can only terminate its process group, and PBTask delivers all output chunks before launch returns.
private final nonisolated class HistoryExternalPreviewGitRead: @unchecked Sendable {
    private let task: PBTask

    init(_ arguments: [String], repository: QuickLookGitRepositoryDescriptor) {
        task = PBTask(
            launchPath: repository.executablePath,
            arguments: ["--git-dir=\(repository.gitDirectoryPath)", "-c", "core.precomposeUnicode=false"] + arguments,
            inDirectory: repository.workingDirectoryPath
        )
        task.separatesStandardError = true
        task.additionalEnvironment = ["GIT_TERMINAL_PROMPT": "0", "GIT_LITERAL_PATHSPECS": "1"]
    }

    func run(cancellation: StagingReadCancellation, writingTo output: FileHandle? = nil, limit: Int = 4096) throws -> Data {
        let observation = cancellation.observe { [weak self] in self?.task.terminate() }
        defer { cancellation.removeObserver(observation) }
        guard !cancellation.isCancelled else { throw CancellationError() }
        task.capturesStandardOutput = false
        let buffer = Mutex<Data>(Data())
        let writeError = Mutex<(any Error)?>(nil)
        let result = Result {
            try task.launch { [self] chunk in
                guard !cancellation.isCancelled else { return }
                do {
                    if let output {
                        try output.write(contentsOf: chunk)
                    } else {
                        try buffer.withLock {
                            guard chunk.count <= limit - $0.count else { throw HistoryExternalPreviewError.invalidBlob }
                            $0.append(chunk)
                        }
                    }
                } catch {
                    writeError.withLock { $0 = error }
                    task.terminate()
                }
            }
        }
        guard !cancellation.isCancelled else { throw CancellationError() }
        if let error = writeError.withLock({ $0 }) {
            throw error
        }
        try result.get()
        return buffer.withLock { $0 }
    }
}

nonisolated struct HistoryExternalPreviewWorker: Sendable {
    private let queue = DispatchQueue(label: "com.gitx.gitx.history-preview", qos: .userInitiated)

    func prepare(_ request: HistoryExternalPreviewRequest, cancellation: StagingReadCancellation) async throws -> HistoryExternalPreviewFile {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try Self.materialize(request, cancellation: cancellation) })
            }
        }
    }

    private static func materialize(
        _ request: HistoryExternalPreviewRequest, cancellation: StagingReadCancellation
    ) throws -> HistoryExternalPreviewFile {
        let repository = request.repository
        let object = "\(request.revision):\(request.path)"
        let sizeOutput = try HistoryExternalPreviewGitRead(["cat-file", "-s", object], repository: repository).run(cancellation: cancellation)
        guard let size = Int64(String(decoding: sizeOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)), size >= 0
        else { throw HistoryExternalPreviewError.invalidBlob }

        let directory = try HistoryExternalPreviewFile.makeDirectory()
        do {
            let writer = try StagedFileWriter(rootURL: directory)
            let stagedName = UUID().uuidString
            let output = try writer.openFile(stagedName, permissions: 0o600)
            defer { try? output.close() }
            let blob = HistoryExternalPreviewGitRead(["cat-file", "blob", object], repository: repository)
            if size < LFSPointer.maximumSize {
                let bytes = try blob.run(cancellation: cancellation, limit: Int(LFSPointer.maximumSize))
                guard bytes.count == size else { throw HistoryExternalPreviewError.invalidBlob }
                if let pointer = LFSPointer.parse(bytes), try tracksLFS(request, cancellation: cancellation) {
                    try copyVerified(pointer, repository: repository, to: output, cancellation: cancellation)
                } else {
                    try output.write(contentsOf: bytes)
                }
            } else {
                _ = try blob.run(cancellation: cancellation, writingTo: output)
                guard try output.offset() == size else { throw HistoryExternalPreviewError.invalidBlob }
            }
            guard !cancellation.isCancelled else { throw CancellationError() }
            try output.close()
            let url = directory.appendingPathComponent(request.fileName, isDirectory: false)
            try FileManager.default.moveItem(at: directory.appendingPathComponent(stagedName), to: url)
            return HistoryExternalPreviewFile(url: url, ownedDirectory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func tracksLFS(_ request: HistoryExternalPreviewRequest, cancellation: StagingReadCancellation) throws -> Bool {
        let task = HistoryExternalPreviewGitRead(["check-attr", "-z", "filter", "--", request.path], repository: request.repository)
        let fields = try task.run(cancellation: cancellation, limit: request.rawPath.count + 64)
            .split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0].elementsEqual(request.rawPath), fields[1].elementsEqual("filter".utf8), fields[3].isEmpty
        else { throw HistoryExternalPreviewError.invalidBlob }
        return fields[2].elementsEqual("lfs".utf8)
    }

    private static func copyVerified(
        _ pointer: LFSPointer, repository: QuickLookGitRepositoryDescriptor, to output: FileHandle, cancellation: StagingReadCancellation
    ) throws {
        let inspector = LFSPointerInspector(
            executablePath: repository.executablePath, gitDirectoryPath: repository.gitDirectoryPath,
            workingDirectoryPath: repository.workingDirectoryPath
        )
        guard let object = inspector.objectURL(for: pointer) else { throw HistoryExternalPreviewError.unavailableLFS(pointer) }
        let fd = open(object.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                throw HistoryExternalPreviewError.unavailableLFS(pointer)
            }
            throw HistoryExternalPreviewError.invalidLFS(pointer)
        }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), status.st_size == pointer.size
        else { throw HistoryExternalPreviewError.invalidLFS(pointer) }
        var hasher = SHA256()
        var remaining = pointer.size
        while true {
            guard !cancellation.isCancelled else { throw CancellationError() }
            guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            guard chunk.count <= remaining else { throw HistoryExternalPreviewError.invalidLFS(pointer) }
            remaining -= Int64(chunk.count)
            hasher.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard remaining == 0, digest == pointer.oid else { throw HistoryExternalPreviewError.invalidLFS(pointer) }
    }
}

/// Quick Look reads these immutable properties from its own file-coordination queue.
private final nonisolated class HistoryQuickLookItem: NSObject, QLPreviewItem, Sendable {
    let file: HistoryExternalPreviewFile
    let previewItemTitle: String?

    init(file: HistoryExternalPreviewFile, title: String? = nil) {
        self.file = file
        previewItemTitle = title
    }

    var previewItemURL: URL? {
        file.url
    }
}

/// Owns both consumers of materialized History files. Selection changes release Quick Look's interest,
/// while an explicit Open keeps its original file request until delivery or owner close.
@MainActor
@objc(PBHistoryExternalPreviews)
final class HistoryExternalPreviews: NSObject {
    typealias Loader = @Sendable (HistoryExternalPreviewRequest, StagingReadCancellation) async throws -> HistoryExternalPreviewFile

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "HistoryExternalPreview")

    private struct OpenAction {
        let open: (URL) -> Bool
        let fail: (Error) -> Void

        func deliver(_ file: HistoryExternalPreviewFile, fileName: String) {
            if open(file.url) {
                file.retainForExternalApp()
            } else {
                fail(HistoryExternalPreviewError.cannotOpen(fileName))
            }
        }
    }

    private enum SelectionItem {
        case committed(HistoryExternalPreviewRequest)
        case unavailable(String)
        case other(PBGitTree)

        init(tree: PBGitTree) {
            if let request = HistoryFilePreview.externalRequest(for: tree) {
                self = .committed(request)
            } else if HistoryFilePreview.isCommittedFile(tree) {
                self = .unavailable(tree.displayPath ?? "file")
            } else {
                self = .other(tree)
            }
        }
    }

    private final class Entry {
        let id = UUID()
        let cancellation = StagingReadCancellation()
        var pending = false
        var prepared: HistoryExternalPreviewFile?
        var item: (any QLPreviewItem & Sendable)?
        var open: OpenAction?

        /// A prepared file and its Quick Look item describe the same version of the file.
        func invalidateEditedFile() -> Bool {
            guard let prepared, !prepared.isCurrent else { return false }
            self.prepared = nil
            item = nil
            return true
        }
    }

    private let load: Loader
    private var selection: [SelectionItem] = []
    private var previewKeys: Set<HistoryExternalPreviewRequest.Key> = []
    private var entries: [HistoryExternalPreviewRequest.Key: Entry] = [:]
    private var reload: (() -> Void)?
    private var isClosed = false

    @objc override convenience init() {
        let worker = HistoryExternalPreviewWorker()
        self.init(load: worker.prepare)
    }

    init(load: @escaping Loader) {
        self.load = load
        super.init()
    }

    @objc var itemCount: Int {
        selection.count
    }

    @objc(updateSelection:reload:)
    func updateSelection(_ trees: [PBGitTree], reload: (() -> Void)?) {
        guard !isClosed else { return }
        selection = trees.map(SelectionItem.init)
        self.reload = reload
        previewKeys = Set(selection.compactMap { item in
            guard case let .committed(request) = item else { return nil }
            return request.key
        })
        for (key, entry) in entries where !previewKeys.contains(key) && entry.open == nil {
            entry.cancellation.cancel()
            entries[key] = nil
        }
    }

    @objc func endPreviewing() {
        updateSelection([], reload: nil)
    }

    @objc func close() {
        endPreviewing()
        isClosed = true
        for entry in entries.values {
            entry.cancellation.cancel()
        }
        entries.removeAll()
    }

    @objc(previewItemAtIndex:)
    func previewItem(at index: Int) -> (any QLPreviewItem)? {
        guard selection.indices.contains(index) else { return nil }
        switch selection[index] {
        case let .other(tree):
            return HistoryFilePreview.url(for: tree).map { $0 as NSURL }
        case let .unavailable(name):
            return Self.placeholder(title: "Couldn’t preview \(name)", message: HistoryExternalPreviewError.unavailableFile.localizedDescription)
        case let .committed(request):
            let entry = entry(for: request.key)
            _ = entry.invalidateEditedFile()
            if entry.item == nil {
                startPreview(request, entry: entry)
            }
            return entry.item
        }
    }

    @objc(openTree:opener:onError:)
    func open(tree: PBGitTree, opener: @escaping (URL) -> Bool, onError: @escaping (Error) -> Void) -> Bool {
        guard HistoryFilePreview.isCommittedFile(tree) else { return false }
        guard !isClosed else { return true }
        guard let request = HistoryFilePreview.externalRequest(for: tree) else {
            Self.logger.debug("Cannot open a committed History file without its path and revision")
            onError(HistoryExternalPreviewError.unavailableFile)
            return true
        }
        let action = OpenAction(open: opener, fail: onError)
        let entry = entry(for: request.key)
        let invalidated = entry.invalidateEditedFile()
        if let prepared = entry.prepared {
            action.deliver(prepared, fileName: request.fileName)
        } else {
            entry.open = action
            if invalidated, previewKeys.contains(request.key) {
                Self.logger.debug("Refreshing Quick Look after an external edit")
                startPreview(request, entry: entry)
                reload?()
            } else {
                start(request, entry: entry)
            }
        }
        return true
    }

    private func startPreview(_ request: HistoryExternalPreviewRequest, entry: Entry) {
        entry.item = Self.placeholder(title: "Loading \(request.fileName)…", message: "Preparing this revision’s file for Quick Look.")
        start(request, entry: entry)
    }

    private func entry(for key: HistoryExternalPreviewRequest.Key) -> Entry {
        if let entry = entries[key] {
            return entry
        }
        let entry = Entry()
        entries[key] = entry
        return entry
    }

    private func start(_ request: HistoryExternalPreviewRequest, entry: Entry) {
        guard !entry.pending else { return }
        entry.pending = true
        let id = entry.id
        let cancellation = entry.cancellation
        Self.logger.debug("Preparing History preview for \(request.path, privacy: .private)")
        Task { [weak self, load] in
            let result: Result<HistoryExternalPreviewFile, Error>
            do {
                result = try .success(await load(request, cancellation))
            } catch {
                result = .failure(error)
            }
            self?.complete(request, id: id, result: result)
        }
    }

    private func complete(_ request: HistoryExternalPreviewRequest, id: UUID, result: Result<HistoryExternalPreviewFile, Error>) {
        let key = request.key
        guard let entry = entries[key], entry.id == id else {
            Self.logger.debug("Discarded a retired History preview")
            return
        }
        entry.pending = false
        let open = entry.open
        entry.open = nil
        let isSelected = previewKeys.contains(key)
        if !isSelected {
            entries[key] = nil
        }
        switch result {
        case let .success(file):
            entry.prepared = file
            entry.item = file.quickLookItem()
            Self.logger.debug("Prepared History preview for \(request.path, privacy: .private)")
            open?.deliver(file, fileName: request.fileName)
        case let .failure(error):
            if isSelected {
                entry.item = Self.placeholder(title: "Couldn’t preview \(request.fileName)", message: error.localizedDescription)
            }
            Self.logger.error("History preview failed for \(request.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
            open?.fail(error)
        }
        if isSelected {
            reload?()
        }
    }

    private static func placeholder(title: String, message: String) -> (any QLPreviewItem & Sendable)? {
        do {
            let directory = try HistoryExternalPreviewFile.makeDirectory()
            let url = directory.appendingPathComponent("Preview.txt")
            let file = HistoryExternalPreviewFile(url: url, ownedDirectory: directory)
            try (title + "\n\n" + message + "\n").write(to: url, atomically: true, encoding: .utf8)
            return file.quickLookItem(title: title)
        } catch {
            logger.error("Could not create Quick Look status item: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }
}
