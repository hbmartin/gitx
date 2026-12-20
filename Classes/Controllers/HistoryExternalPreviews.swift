import CryptoKit
import Darwin
import GitXCore

// swiftlint:disable:next unused_import -- Logger interpolation requires OSLog.
import OSLog
import QuickLookUI
import Synchronization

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

nonisolated enum HistoryExternalPreviewError: LocalizedError {
    case invalidBlob
    case gitReadStartupTimedOut
    case blobReadStalled
    case invalidFilter
    case invalidLFSStorage
    case unavailableFile
    case gitUnavailable
    case repositoryUnavailable
    case submodule(String)
    case unavailableLFS(LFSPointer)
    case invalidLFS(LFSPointer)
    case cannotOpen(String)

    var errorDescription: String? {
        switch self {
        case .invalidBlob:
            "Git did not return a complete file for this revision."
        case .gitReadStartupTimedOut:
            "Git took too long to prepare this file. Try opening it again."
        case .blobReadStalled:
            "Git stopped making progress while reading this file. Try opening it again."
        case .invalidFilter:
            "Git did not return valid filter information for this file."
        case .invalidLFSStorage:
            "Git did not return a valid local Git LFS storage path."
        case .unavailableFile:
            "The selected file could not be located in this revision."
        case .gitUnavailable:
            "Git must be available to read this revision."
        case .repositoryUnavailable:
            "The repository is no longer available."
        case let .submodule(path):
            "“\(path)” is a submodule entry and has no file contents to open."
        case let .unavailableLFS(pointer):
            "Download the Git LFS content (\(LFSPresentation.byteCount(pointer.size))), then try again."
        case let .invalidLFS(pointer):
            "The local Git LFS object (sha256 \(pointer.abbreviatedOID)…) is incomplete or corrupt."
        case let .cannotOpen(name):
            "Couldn’t open “\(name)” in its default application."
        }
    }
}

nonisolated struct HistoryBlobStreamTiming: Sendable {
    let startupLimit: TimeInterval
    let inactivityLimit: TimeInterval
    let now: @Sendable () -> TimeInterval
    let schedule: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    static let live = Self(startupLimit: 300, inactivityLimit: 120, now: { ProcessInfo.processInfo.systemUptime }) { delay, action in
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: action)
    }
}

/// One scheduled check per live stream. Chunk delivery updates the deadline without creating timers.
final nonisolated class HistoryBlobStreamWatchdog: Sendable {
    enum Phase: String, Sendable {
        case startup, inactivity
    }

    private struct State {
        var deadline: TimeInterval
        var phase = Phase.startup
        var expiration: Phase?
        var finished = false
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "HistoryExternalPreview")
    private let timing: HistoryBlobStreamTiming
    private let state: Mutex<State>
    private let onTimeout: @Sendable () -> Void

    init(timing: HistoryBlobStreamTiming, startupDeadline: TimeInterval? = nil, onTimeout: @escaping @Sendable () -> Void) {
        self.timing = timing
        state = Mutex(State(deadline: startupDeadline ?? timing.now() + timing.startupLimit))
        self.onTimeout = onTimeout
    }

    func start() {
        check()
    }

    func receivedProgress() {
        state.withLock { state in
            let now = timing.now()
            guard !state.finished, state.expiration == nil, now < state.deadline else { return }
            state.phase = .inactivity
            state.deadline = now + timing.inactivityLimit
        }
    }

    func finish() -> Phase? {
        state.withLock {
            $0.finished = true
            return $0.expiration
        }
    }

    func complete(
        _ result: Result<Void, any Error>, consumerError: (any Error)? = nil, cancelled: Bool
    ) throws {
        let expiration = finish()
        guard !cancelled else { throw CancellationError() }
        if let consumerError {
            throw consumerError
        }
        if case let .failure(error) = result, let expiration, Self.isInterruptedGitRead(error) {
            Self.logger.error("History Git read reached its \(expiration.rawValue, privacy: .public) deadline")
            switch expiration {
            case .startup: throw HistoryExternalPreviewError.gitReadStartupTimedOut
            case .inactivity: throw HistoryExternalPreviewError.blobReadStalled
            }
        }
        try result.get()
    }

    private static func isInterruptedGitRead(_ error: any Error) -> Bool {
        let failure = error as NSError
        if failure.domain == PBTaskErrorDomain {
            return failure.code == Int(PBTaskErrorCode.caughtSignalError.rawValue)
        }
        return failure.domain == NSCocoaErrorDomain && failure.code == NSUserCancelledError
    }

    private func schedule(after delay: TimeInterval) {
        // The first written chunk can shorten the deadline while a startup check is pending.
        timing.schedule(min(delay, timing.inactivityLimit)) { [weak self] in self?.check() }
    }

    private func check() {
        let remaining = state.withLock { state -> TimeInterval? in
            guard !state.finished, state.expiration == nil else { return nil }
            let remaining = state.deadline - timing.now()
            if remaining <= 0 {
                state.expiration = state.phase
            }
            return remaining
        }
        guard let remaining else { return }
        if remaining > 0 {
            schedule(after: remaining)
        } else {
            onTimeout()
        }
    }
}

private nonisolated struct HistoryGitReadBudget {
    let timing: HistoryBlobStreamTiming
    let deadline: TimeInterval

    init(timing: HistoryBlobStreamTiming) {
        self.timing = timing
        deadline = timing.now() + timing.startupLimit
    }
}

/// The prepared file lives as long as Quick Look holds its item. Files handed to an external application retain
/// the usual system temporary-file lifetime because GitX cannot observe when that application is done reading.
final nonisolated class HistoryExternalPreviewFile: Sendable {
    let url: URL
    let submodulePath: String?
    private let ownedDirectory: URL?
    private let keepForExternalApp = Mutex(false)
    private let modifiedAt: Date?

    init(url: URL, ownedDirectory: URL? = nil, submodulePath: String? = nil) {
        self.url = url
        self.ownedDirectory = ownedDirectory
        self.submodulePath = submodulePath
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
        HistoryQuickLookItem(file: self, title: title ?? submodulePath.map { "Submodule: \($0)" })
    }

    static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GitX-History-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    static func statusFile(title: String, message: String, submodulePath: String? = nil) throws -> HistoryExternalPreviewFile {
        let directory = try makeDirectory()
        do {
            let url = directory.appendingPathComponent("Preview.txt")
            try (title + "\n\n" + message + "\n").write(to: url, atomically: true, encoding: .utf8)
            return HistoryExternalPreviewFile(url: url, ownedDirectory: directory, submodulePath: submodulePath)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

// swift6-safety-justification: Only the owning worker configures and launches PBTask, which drains output before returning.
// Cancellation, the watchdog and chunk errors request process group termination through PBTask's synchronized terminate method.
private final nonisolated class HistoryExternalPreviewGitRead: @unchecked Sendable {
    private let task: PBTask

    init(_ arguments: [String], repository: QuickLookGitRepositoryDescriptor) {
        task = PBTask(
            launchPath: repository.executablePath,
            arguments: ["--git-dir=\(repository.gitDirectoryPath)"] + GitBlobReader.exactPathOptions + arguments,
            inDirectory: repository.workingDirectoryPath
        )
        task.separatesStandardError = true
        task.additionalEnvironment = [
            "GIT_TERMINAL_PROMPT": "0", "GIT_LITERAL_PATHSPECS": "1", "GIT_GLOB_PATHSPECS": "0",
            "GIT_NOGLOB_PATHSPECS": "0", "GIT_ICASE_PATHSPECS": "0",
        ]
    }

    func read(
        cancellation: StagingReadCancellation, budget: HistoryGitReadBudget, limit: Int,
        overflowError: HistoryExternalPreviewError = .invalidBlob
    ) throws -> Data {
        let buffer = Mutex(Data())
        try consume(cancellation: cancellation, budget: budget) { chunk in
            try buffer.withLock {
                guard chunk.count <= limit - $0.count else { throw overflowError }
                $0.append(chunk)
            }
        }
        return buffer.withLock { $0 }
    }

    func writeBlob(to output: FileHandle, cancellation: StagingReadCancellation, budget: HistoryGitReadBudget) throws {
        try consume(cancellation: cancellation, budget: budget, streamsBlob: true) { data in
            try output.write(contentsOf: data)
        }
    }

    func consume(
        cancellation: StagingReadCancellation, budget: HistoryGitReadBudget, streamsBlob: Bool = false,
        chunk: @escaping @Sendable (Data) throws -> Void
    ) throws {
        let observation = cancellation.observe { [weak self] in self?.task.terminate() }
        defer { cancellation.removeObserver(observation) }
        guard !cancellation.isCancelled else { throw CancellationError() }
        task.timeout = 0
        task.capturesStandardOutput = false
        let consumerError = Mutex<(any Error)?>(nil)
        let watchdog = HistoryBlobStreamWatchdog(timing: budget.timing, startupDeadline: budget.deadline) { [weak self] in
            self?.task.terminate()
        }
        watchdog.start()
        let result = Result {
            try task.launch { [self] data in
                guard !cancellation.isCancelled else { return }
                do {
                    try chunk(data)
                    if streamsBlob {
                        watchdog.receivedProgress()
                    }
                } catch {
                    consumerError.withLock { $0 = error }
                    task.terminate()
                }
            }
        }
        try watchdog.complete(result, consumerError: consumerError.withLock { $0 }, cancelled: cancellation.isCancelled)
    }
}

/// The selected path and attribute name must match byte-for-byte. Only the three bytes in `lfs`
/// can affect the match, so arbitrarily long custom values need no additional storage.
private nonisolated struct HistoryFilterAttribute {
    private let prefix: Data
    private var prefixBytes = 0
    private var matchingBytes: Int? = 0
    private(set) var isComplete = false

    init(path: Data) {
        var prefix = path
        prefix.append(contentsOf: [0] + Array("filter".utf8) + [0])
        self.prefix = prefix
    }

    var tracksLFS: Bool {
        matchingBytes == 3
    }

    mutating func append(_ data: Data) throws {
        let lfs = Array("lfs".utf8)
        for byte in data {
            if prefixBytes < prefix.count {
                guard byte == prefix[prefix.startIndex + prefixBytes] else { throw HistoryExternalPreviewError.invalidFilter }
                prefixBytes += 1
            } else if isComplete {
                throw HistoryExternalPreviewError.invalidFilter
            } else if byte == 0 {
                isComplete = true
            } else if let matchingBytes {
                self.matchingBytes = matchingBytes < lfs.count && byte == lfs[matchingBytes] ? matchingBytes + 1 : nil
            }
        }
    }
}

private nonisolated enum HistoryPreviewTreeEntry {
    case blob(GitBlobReader, Int64)
    case submodule(String)

    init(_ data: Data, path: Data) throws {
        guard !data.isEmpty else { throw HistoryExternalPreviewError.unavailableFile }
        guard data.last == 0, let tab = data.firstIndex(of: 9), data[tab + 1 ..< data.endIndex - 1].elementsEqual(path),
              let header = String(data: data[..<tab], encoding: .utf8)
        else { throw HistoryExternalPreviewError.invalidBlob }
        let fields = header.split(separator: " ")
        guard fields.count == 4 else { throw HistoryExternalPreviewError.invalidBlob }
        let object = String(fields[2])
        if fields[0] == "160000", fields[1] == "commit", fields[3] == "-", ReflogParser.isObjectID(object) {
            self = .submodule(object)
            return
        }
        guard fields[1] == "blob", ["100644", "100755", "120000"].contains(fields[0]),
              let reader = GitBlobReader(objectID: object), let size = Int64(fields[3]), size >= 0
        else { throw HistoryExternalPreviewError.invalidBlob }
        self = .blob(reader, size)
    }
}

nonisolated struct HistoryExternalPreviewWorker: Sendable {
    /// Admission is bounded by the History owner's preview and Open slots.
    private let queue = DispatchQueue(label: "com.gitx.gitx.history-preview", qos: .userInitiated, attributes: .concurrent)
    private let streamTiming: HistoryBlobStreamTiming

    init(streamTiming: HistoryBlobStreamTiming = .live) {
        self.streamTiming = streamTiming
    }

    func prepare(_ request: HistoryExternalPreviewRequest, cancellation: StagingReadCancellation) async throws -> HistoryExternalPreviewFile {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try materialize(request, cancellation: cancellation) })
            }
        }
    }

    private func materialize(
        _ request: HistoryExternalPreviewRequest, cancellation: StagingReadCancellation
    ) throws -> HistoryExternalPreviewFile {
        let repository = request.repository
        let budget = HistoryGitReadBudget(timing: streamTiming)
        let listing = HistoryExternalPreviewGitRead(["ls-tree", "-l", "-z", "--full-tree", request.revision, "--", request.path], repository: repository)
        let entry = try HistoryPreviewTreeEntry(listing.read(cancellation: cancellation, budget: budget, limit: request.rawPath.count + 128), path: request.rawPath)
        switch entry {
        case let .submodule(commit):
            return try HistoryExternalPreviewFile.statusFile(
                title: "Submodule: \(request.path)", message: "Recorded commit: \(commit)", submodulePath: request.path
            )
        case let .blob(reader, size):
            return try materializeBlob(reader, size: size, request: request, cancellation: cancellation, budget: budget)
        }
    }

    private func materializeBlob(
        _ reader: GitBlobReader, size: Int64, request: HistoryExternalPreviewRequest, cancellation: StagingReadCancellation, budget: HistoryGitReadBudget
    ) throws -> HistoryExternalPreviewFile {
        let repository = request.repository
        let directory = try HistoryExternalPreviewFile.makeDirectory()
        do {
            let writer = try StagedFileWriter(rootURL: directory)
            let stagedName = UUID().uuidString
            let output = try writer.openFile(stagedName, permissions: 0o600)
            defer { try? output.close() }
            let blob = HistoryExternalPreviewGitRead(reader.arguments(for: .contents), repository: repository)
            if size < LFSPointer.maximumSize {
                let bytes = try blob.read(cancellation: cancellation, budget: budget, limit: Int(LFSPointer.maximumSize))
                guard bytes.count == size else { throw HistoryExternalPreviewError.invalidBlob }
                if let pointer = LFSPointer.parse(bytes), try Self.tracksLFS(request, cancellation: cancellation, budget: budget) {
                    try Self.copyVerified(pointer, repository: repository, to: output, cancellation: cancellation, budget: budget)
                } else {
                    try output.write(contentsOf: bytes)
                }
            } else {
                try blob.writeBlob(to: output, cancellation: cancellation, budget: budget)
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

    private static func tracksLFS(_ request: HistoryExternalPreviewRequest, cancellation: StagingReadCancellation, budget: HistoryGitReadBudget) throws -> Bool {
        let task = HistoryExternalPreviewGitRead(["check-attr", "-z", "filter", "--", request.path], repository: request.repository)
        let attribute = Mutex(HistoryFilterAttribute(path: request.rawPath))
        try task.consume(cancellation: cancellation, budget: budget) { chunk in
            try attribute.withLock { try $0.append(chunk) }
        }
        return try attribute.withLock {
            guard $0.isComplete else { throw HistoryExternalPreviewError.invalidFilter }
            return $0.tracksLFS
        }
    }

    private static func copyVerified(
        _ pointer: LFSPointer, repository: QuickLookGitRepositoryDescriptor, to output: FileHandle,
        cancellation: StagingReadCancellation, budget: HistoryGitReadBudget
    ) throws {
        let configured = try lfsStorageSetting(repository: repository, cancellation: cancellation, budget: budget)
        let common = LFSPointerInspector.commonDirectory(ofGitDirectory: repository.gitDirectoryPath)
        let storage = LFSObjectStore.storageDirectory(commonDirectory: common, configuredStorage: configured)
        let object = LFSObjectStore.objectPath(for: pointer, storageDirectory: storage)
        guard !cancellation.isCancelled else { throw CancellationError() }
        let fd = open(object, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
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

    private static func lfsStorageSetting(
        repository: QuickLookGitRepositoryDescriptor, cancellation: StagingReadCancellation, budget: HistoryGitReadBudget
    ) throws -> String? {
        let setting = HistoryExternalPreviewGitRead(["config", "--get", "lfs.storage"], repository: repository)
        do {
            let data = try setting.read(cancellation: cancellation, budget: budget, limit: 64 << 10, overflowError: .invalidLFSStorage)
            guard !data.contains(0), let path = String(data: data, encoding: .utf8) else {
                throw HistoryExternalPreviewError.invalidLFSStorage
            }
            return path
        } catch let error as NSError where error.domain == PBTaskErrorDomain
            && error.code == Int(PBTaskErrorCode.nonZeroExitCodeError.rawValue)
            && (error.userInfo[PBTaskTerminationStatusKey] as? NSNumber)?.intValue == 1
        {
            // Git config exits with status 1 when the fixed key is unset.
            return nil
        }
    }
}

/// Quick Look reads these immutable properties from its own file-coordination queue.
private final nonisolated class HistoryQuickLookItem: NSObject, QLPreviewItem, Sendable {
    let file: HistoryExternalPreviewFile?
    let previewItemTitle: String?

    init(file: HistoryExternalPreviewFile?, title: String? = nil) {
        self.file = file
        previewItemTitle = title
    }

    var previewItemURL: URL? {
        file?.url
    }
}

/// Owns both consumers of materialized History files. Selection changes release Quick Look's interest,
/// while an explicit Open keeps its original file request until delivery or owner close.
@MainActor
@objc(PBHistoryExternalPreviews)
final class HistoryExternalPreviews: NSObject {
    typealias Loader = @Sendable (HistoryExternalPreviewRequest, StagingReadCancellation) async throws -> HistoryExternalPreviewFile
    typealias StatusFileMaker = @Sendable (String, String) throws -> HistoryExternalPreviewFile

    private nonisolated static let logger = Logger(subsystem: "com.gitx.gitx", category: "HistoryExternalPreview")

    private struct OpenAction {
        let open: (URL) -> Bool
        let fail: (Error) -> Void

        func deliver(_ file: HistoryExternalPreviewFile, fileName: String) {
            if let path = file.submodulePath {
                fail(HistoryExternalPreviewError.submodule(path))
            } else if open(file.url) {
                file.retainForExternalApp()
            } else {
                fail(HistoryExternalPreviewError.cannotOpen(fileName))
            }
        }
    }

    private enum SelectionItem {
        case committed(HistoryExternalPreviewRequest)
        case unavailable(UnavailableItem)
        case other(PBGitTree)
    }

    private final class UnavailableItem {
        let tree: PBGitTree
        let title: String
        let explanation: String
        var item: any QLPreviewItem & Sendable

        init(tree: PBGitTree, explanation: String) {
            self.tree = tree
            self.explanation = explanation
            title = "Couldn’t preview \(tree.displayPath ?? "file")"
            item = HistoryQuickLookItem(file: nil, title: title)
        }
    }

    private final class Entry {
        let id = UUID()
        let cancellation = StagingReadCancellation()
        var pending = false
        var wantsPreview = false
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

    private struct Preparation {
        let request: HistoryExternalPreviewRequest
        let entry: Entry
    }

    private let load: Loader
    private let makeStatusFile: StatusFileMaker
    private var selection: [SelectionItem] = []
    private var previewKeys: Set<HistoryExternalPreviewRequest.Key> = []
    private var entries: [HistoryExternalPreviewRequest.Key: Entry] = [:]
    private var queue: [Preparation] = []
    private var activePreview: Preparation?
    private var activeOpen: Preparation?
    private var reload: (() -> Void)?
    @objc private(set) var isClosed = false

    @objc override convenience init() {
        let worker = HistoryExternalPreviewWorker()
        self.init(load: worker.prepare)
    }

    init(makeStatusFile: @escaping StatusFileMaker = { try HistoryExternalPreviewFile.statusFile(title: $0, message: $1) }, load: @escaping Loader) {
        self.makeStatusFile = makeStatusFile
        self.load = load
        super.init()
    }

    @objc var itemCount: Int {
        selection.count
    }

    @objc(updateSelection:reload:)
    func updateSelection(_ trees: [PBGitTree], reload: (() -> Void)?) {
        guard !isClosed else { return }
        let previous = selection
        selection = trees.map { tree in
            guard HistoryFilePreview.isCommittedFile(tree) else { return .other(tree) }
            do {
                return try .committed(HistoryFilePreview.externalRequest(for: tree))
            } catch {
                let explanation = error.localizedDescription
                for case let .unavailable(item) in previous where item.tree === tree && item.explanation == explanation {
                    return .unavailable(item)
                }
                let item = UnavailableItem(tree: tree, explanation: explanation)
                prepareUnavailableItem(item)
                return .unavailable(item)
            }
        }
        self.reload = reload
        previewKeys = Set(selection.compactMap { item in
            guard case let .committed(request) = item else { return nil }
            return request.key
        })
        for (key, entry) in entries where !previewKeys.contains(key) {
            entry.wantsPreview = false
            if entry.open == nil {
                entry.cancellation.cancel()
                entries[key] = nil
            }
        }
        admitPreparations()
    }

    @objc func endPreviewing() {
        updateSelection([], reload: nil)
    }

    @objc func close() {
        guard !isClosed else { return }
        isClosed = true
        selection.removeAll()
        previewKeys.removeAll()
        reload = nil
        queue.removeAll()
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
        case let .unavailable(status):
            return status.item
        case let .committed(request):
            let entry = entry(for: request.key)
            _ = entry.invalidateEditedFile()
            if entry.item == nil {
                startPreview(request, entry: entry)
            } else if entry.pending, !entry.wantsPreview {
                entry.wantsPreview = true
                admitPreparations()
            }
            return entry.item
        }
    }

    @objc(openTree:opener:onError:)
    func open(tree: PBGitTree, opener: @escaping (URL) -> Bool, onError: @escaping (Error) -> Void) -> Bool {
        guard HistoryFilePreview.isCommittedFile(tree) else { return false }
        guard !isClosed else { return true }
        let request: HistoryExternalPreviewRequest
        do {
            request = try HistoryFilePreview.externalRequest(for: tree)
        } catch {
            Self.logger.debug("Could not build History Open request: \(error.localizedDescription, privacy: .private)")
            onError(error)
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
        entry.wantsPreview = true
        let title = "Loading \(request.fileName)…"
        entry.item = Self.placeholder(title: title, message: "Preparing this revision’s file for Quick Look.", using: makeStatusFile)
            ?? HistoryQuickLookItem(file: nil, title: title)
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
        if !entry.pending {
            entry.pending = true
            queue.append(Preparation(request: request, entry: entry))
        }
        admitPreparations()
    }

    private func admitPreparations() {
        guard !isClosed else { return }
        queue.removeAll { $0.entry.cancellation.isCancelled }
        if activeOpen == nil, let preview = activePreview, preview.entry.open != nil, !preview.entry.wantsPreview {
            // Open still owns this read after selection changes. The same worker can finish in the Open slot.
            activeOpen = preview
            activePreview = nil
        }
        if activePreview == nil, let index = queue.firstIndex(where: { $0.entry.wantsPreview }) {
            let next = queue.remove(at: index)
            activePreview = next
            prepare(next)
        } else if activePreview == nil, let opening = activeOpen, opening.entry.wantsPreview,
                  queue.contains(where: { $0.entry.open != nil })
        {
            // The selected file already has a reader. Free the Open slot for the next explicit request.
            activePreview = opening
            activeOpen = nil
        }
        if activeOpen == nil, let index = queue.firstIndex(where: { $0.entry.open != nil }) {
            let next = queue.remove(at: index)
            activeOpen = next
            prepare(next)
        }
    }

    private func prepare(_ preparation: Preparation) {
        let request = preparation.request
        let entry = preparation.entry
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
        if activePreview?.entry.id == id {
            activePreview = nil
        }
        if activeOpen?.entry.id == id {
            activeOpen = nil
        }
        defer { admitPreparations() }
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
                let title = "Couldn’t preview \(request.fileName)"
                entry.item = Self.placeholder(title: title, message: error.localizedDescription, using: makeStatusFile)
                    ?? HistoryQuickLookItem(file: nil, title: title)
            }
            Self.logger.error("History preview failed for \(request.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
            open?.fail(error)
        }
        if isSelected {
            reload?()
        }
    }

    private func prepareUnavailableItem(_ status: UnavailableItem) {
        let title = status.title
        let explanation = status.explanation
        Task { [weak self, weak status, makeStatusFile] in
            let item = await Task.detached(priority: .utility) {
                Self.placeholder(title: title, message: explanation, using: makeStatusFile)
            }.value
            guard let self, let status, let item, selection.contains(where: {
                if case let .unavailable(current) = $0 {
                    return current === status
                }
                return false
            }) else { return }
            status.item = item
            reload?()
        }
    }

    private nonisolated static func placeholder(title: String, message: String, using makeStatusFile: StatusFileMaker) -> (any QLPreviewItem & Sendable)? {
        do {
            return try makeStatusFile(title, message).quickLookItem(title: title)
        } catch {
            logger.error("Could not create Quick Look status item: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }
}
