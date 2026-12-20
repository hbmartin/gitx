import AppKit
import GitXCore

// Objective-C callers are not visible to SwiftLint's analyzer.
// swiftlint:disable unused_declaration
private final nonisolated class HistoryFlatTreeRoot: PBGitTree {
    var flatChildren: [PBGitTree] = []

    override var children: [Any]! {
        flatChildren
    }

    override var fullPath: String! {
        ""
    }
}

private struct HistoryChangedPath {
    let path: String
    let rawPath: Data?
    let status: String
    let previousPath: String?
    let order: Int

    init(path: String, rawPath: Data? = nil, status: String, previousPath: String?, order: Int) {
        self.path = path
        self.rawPath = rawPath
        self.status = status
        self.previousPath = previousPath
        self.order = order
    }

    var statusRank: Int {
        switch status.first {
        case "A", "?": 0
        case "M", "T": 1
        case "R", "C": 2
        case "D": 3
        default: 4
        }
    }

    var displayTitle: String {
        let code = status.isEmpty ? "M" : String(status.prefix(1))
        if let previousPath, Data(previousPath.utf8) != Data(path.utf8) {
            return "\(code)  \(path)  ←  \(previousPath)"
        }
        return "\(code)  \(path)"
    }
}

@objc(PBHistoryTreePresentation)
final class HistoryTreePresentation: NSObject {
    private let repository: PBGitRepository
    private var metadata: [ObjectIdentifier: HistoryChangedPath] = [:]

    @objc(initWithRepository:)
    init(repository: PBGitRepository) {
        self.repository = repository
        super.init()
    }

    @objc(treeForCommit:)
    func tree(for commit: PBGitCommit) -> PBGitTree {
        guard ApplicationSettings.changedFilesOnly else { return commit.tree }
        metadata.removeAll()
        let changes = commit is PBUncommittedChanges
            ? workingChanges()
            : committedChanges(sha: commit.sha)
        let root = HistoryFlatTreeRoot()
        root.repository = repository
        root.sha = commit.sha
        root.path = ""
        root.leaf = false

        var nodes: [PBGitTree] = []
        if commit is PBUncommittedChanges {
            var byRawPath: [Data: PBGitTree] = [:]
            for case let leaf as PBWorkingTree in leafNodes(in: commit.tree) {
                if let rawPath = leaf.rawPath {
                    byRawPath[rawPath] = leaf
                }
            }
            for change in changes {
                guard let rawPath = change.rawPath, let node = byRawPath[rawPath] else { continue }
                nodes.append(node)
                metadata[ObjectIdentifier(node)] = change
            }
        } else {
            for change in changes {
                let node = HistoryCommittedTreeNode(rawPath: change.rawPath ?? Data(change.path.utf8))
                node.repository = repository
                node.sha = commit.sha
                node.path = change.path
                node.parent = root
                node.leaf = true
                nodes.append(node)
                metadata[ObjectIdentifier(node)] = change
            }
        }
        root.flatChildren = sorted(nodes)
        NSLog("[GitX] Built flat changed-file tree with %lu items", root.flatChildren.count)
        return root
    }

    @objc(displayTitleForTree:)
    func displayTitle(for tree: PBGitTree) -> String {
        metadata[ObjectIdentifier(tree)]?.displayTitle ?? tree.displayPath
    }

    @objc(toolTipForTree:)
    func toolTip(for tree: PBGitTree) -> String {
        guard let value = metadata[ObjectIdentifier(tree)] else { return tree.fullPath }
        if let previousPath = value.previousPath {
            return "\(value.path)\nRenamed from \(previousPath)"
        }
        return value.path
    }

    private func committedChanges(sha: String) -> [HistoryChangedPath] {
        let task = repository.task(withArguments: ["diff-tree", "--root", "--no-commit-id", "--name-status", "-r", "-M", "-z", sha])
        task.separatesStandardError = true
        guard (try? task.launch()) != nil else { return [] }
        return parseNameStatus(task.standardOutputData)
    }

    private func workingChanges() -> [HistoryChangedPath] {
        let task = repository.task(withArguments: ["status", "--porcelain=v1", "-z", "--untracked-files=all"])
        task.separatesStandardError = true
        guard (try? task.launch()) != nil else { return [] }
        let tokens = IndexFilePresentation.rawPaths(data: task.standardOutputData)
        var result: [HistoryChangedPath] = []
        var positions: [Data: Int] = [:]
        var index = 0
        while index < tokens.count {
            let record = tokens[index]
            guard record.count >= 3, record[record.startIndex + 2] == 0x20,
                  let statusField = String(data: record.prefix(2), encoding: .ascii) else { index += 1; continue }
            let status = statusField.trimmingCharacters(in: .whitespaces)
            let rawPath = Data(record.dropFirst(3))
            let rename = status.contains("R") || status.contains("C")
            let previous = rename && index + 1 < tokens.count
                ? IndexPathDisplayName.string(for: tokens[index + 1]) : nil
            if let path = IndexFilePresentation.safePath(rawPath: rawPath) {
                if let position = positions[rawPath] {
                    if result[position].status == "??", status != "??" {
                        result[position] = HistoryChangedPath(path: path, rawPath: rawPath, status: status, previousPath: previous, order: position)
                    }
                } else {
                    positions[rawPath] = result.count
                    result.append(HistoryChangedPath(path: path, rawPath: rawPath, status: status, previousPath: previous, order: result.count))
                }
            } else {
                NSLog("[GitX] Omitted unsupported filename from working-state tree: %@", IndexPathDisplayName.string(for: rawPath))
            }
            index += rename ? 2 : 1
        }
        return result
    }

    private func parseNameStatus(_ output: Data) -> [HistoryChangedPath] {
        let tokens = IndexFilePresentation.rawPaths(data: output)
        var result: [HistoryChangedPath] = []
        var index = 0
        while index < tokens.count {
            guard let status = String(data: tokens[index], encoding: .ascii) else { break }
            let rename = status.hasPrefix("R") || status.hasPrefix("C")
            let required = rename ? 3 : 2
            guard index + required - 1 < tokens.count else { break }
            let oldPath = rename ? IndexPathDisplayName.string(for: tokens[index + 1]) : nil
            let rawPath = tokens[index + required - 1]
            result.append(HistoryChangedPath(path: IndexPathDisplayName.string(for: rawPath), rawPath: rawPath,
                                             status: status, previousPath: oldPath, order: result.count))
            index += required
        }
        return result
    }

    private func leafNodes(in root: PBGitTree) -> [PBGitTree] {
        var result: [PBGitTree] = []
        var pending = (root.children as? [PBGitTree]) ?? []
        while let node = pending.popLast() {
            if node.leaf {
                result.append(node)
            } else {
                pending.append(contentsOf: (node.children as? [PBGitTree]) ?? [])
            }
        }
        return result
    }

    private func orderedBefore(_ left: PBGitTree, _ right: PBGitTree) -> Bool {
        let comparison = left.fullPath.localizedStandardCompare(right.fullPath)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        let leftBytes = metadata[ObjectIdentifier(left)]?.rawPath ?? Data(left.fullPath.utf8)
        let rightBytes = metadata[ObjectIdentifier(right)]?.rawPath ?? Data(right.fullPath.utf8)
        return GitPath(bytes: leftBytes) < GitPath(bytes: rightBytes)
    }

    private func sorted(_ nodes: [PBGitTree]) -> [PBGitTree] {
        switch ApplicationSettings.changedFilesSort {
        case .gitOrder:
            return nodes.sorted { metadata[$0.objectIdentifier]?.order ?? 0 < metadata[$1.objectIdentifier]?.order ?? 0 }
        case .status:
            return nodes.sorted {
                let left = metadata[ObjectIdentifier($0)]
                let right = metadata[ObjectIdentifier($1)]
                if left?.statusRank != right?.statusRank {
                    return left?.statusRank ?? 4 < right?.statusRank ?? 4
                }
                return orderedBefore($0, $1)
            }
        case .alphabetical:
            return nodes.sorted(by: orderedBefore)
        @unknown default:
            return nodes
        }
    }
}

/// Availability decisions are shared by opening and Quick Look; Cocoa callers
/// never construct file URLs from missing temporary paths.
@objc(PBHistoryFilePreview)
final class HistoryFilePreview: NSObject {
    static func isCommittedFile(_ tree: PBGitTree) -> Bool {
        tree.leaf && !(tree is PBWorkingTree)
    }

    static func externalRequest(for tree: PBGitTree) throws(HistoryExternalPreviewError) -> HistoryExternalPreviewRequest {
        guard isCommittedFile(tree),
              let rawPath = (tree as? HistoryCommittedTreeNode)?.rawPath ?? fullTreePath(for: tree),
              let path = IndexFilePresentation.safePath(rawPath: rawPath),
              let revision = tree.sha, ReflogParser.isObjectID(revision)
        else { throw .unavailableFile }
        guard let repository = tree.repository, let gitDirectoryPath = repository.gitURL()?.path else { throw .repositoryUnavailable }
        guard let executablePath = PBGitBinary.path() else { throw .gitUnavailable }
        return HistoryExternalPreviewRequest(
            repository: QuickLookGitRepositoryDescriptor(
                executablePath: executablePath,
                gitDirectoryPath: gitDirectoryPath,
                workingDirectoryPath: repository.workingDirectoryURL()?.path
            ),
            revision: revision,
            rawPath: rawPath,
            path: path
        )
    }

    /// PBGitTree owns the synchronous Cocoa API. Resolve its path exactly
    /// as the external preview worker does, without interpreting display text.
    @objc(blobArgumentsForTree:sizeOnly:)
    nonisolated static func blobArguments(for tree: PBGitTree, sizeOnly: Bool) -> [String]? {
        let part: GitBlobReader.Part = sizeOnly ? .size : .contents
        // PBWorkingTree delegates missing checkout files to the inherited
        // temporary-file writer. Only that subclass may read stage zero.
        if let working = tree as? PBWorkingTree {
            guard working.leaf, let bytes = working.rawPath else { return nil }
            return GitBlobReader(source: .index, path: GitPath(bytes: bytes))?.arguments(for: part)
        }
        guard let revision = tree.sha,
              let bytes = (tree as? HistoryCommittedTreeNode)?.rawPath ?? fullTreePath(for: tree),
              let reader = GitBlobReader(source: .commit(revision), path: GitPath(bytes: bytes))
        else { return nil }
        return reader.arguments(for: part)
    }

    /// Full-tree nodes carry one Git name per level. Join the names without filesystem normalization.
    private nonisolated static func fullTreePath(for tree: PBGitTree) -> Data? {
        var components: [String] = []
        var node = tree
        while let parent = node.parent {
            guard let name = node.path, !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
            components.append(name)
            node = parent
        }
        guard !node.leaf, node.path?.isEmpty == true, !components.isEmpty else { return nil }
        return Data(components.reversed().joined(separator: "/").utf8)
    }

    @objc(urlForTree:)
    static func url(for tree: PBGitTree) -> URL? {
        if let raw = (tree as? HistoryCommittedTreeNode)?.rawPath, IndexFilePresentation.safePath(rawPath: raw) == nil {
            return nil
        }
        guard let path = tree.tmpFileNameForContents(), !path.isEmpty else {
            NSLog("[GitX] History preview path is unavailable for %@", tree.fullPath ?? "")
            return nil
        }
        return URL(fileURLWithPath: path)
    }
}

private extension PBGitTree {
    var objectIdentifier: ObjectIdentifier {
        ObjectIdentifier(self)
    }
}

/// Preserve Git's identity independently of Swift String equivalence. Unsafe
/// byte paths remain visible but never become an unrelated escaped argv path.
private final nonisolated class HistoryCommittedTreeNode: PBGitTree, CommittedPathProviding {
    let gitPath: GitPath
    @objc var rawPath: Data { gitPath.bytes }

    init(rawPath: Data) {
        gitPath = GitPath(bytes: rawPath)
        super.init()
    }

    override var fullPath: String! {
        IndexPathDisplayName.string(for: rawPath)
    }

    private var canPreview: Bool {
        gitPath.argument != nil
    }

    private var previewPath: String?
    private var previewModificationDate: Date?

    private var hasCurrentPreview: Bool {
        guard let previewPath, let previewModificationDate,
              let attributes = try? FileManager.default.attributesOfItem(atPath: previewPath),
              let modificationDate = attributes[.modificationDate] as? Date else { return false }
        return modificationDate == previewModificationDate
    }

    private func output(_ arguments: [String], diagnosticOnFailure: Bool = true) -> String? {
        guard let command = repository?.task(withArguments: arguments) else { return nil }
        command.separatesStandardError = true
        do { try command.launch() } catch { return diagnosticOnFailure ? String(data: command.standardErrorData, encoding: .utf8) : nil }
        guard var text = command.standardOutputString() else { return nil }
        // Retain PBGitTree's existing one-newline stripping behavior.
        if text.utf16.count > 1, text.hasSuffix("\n") {
            text.removeLast()
        }
        return text
    }

    private func pathOutput(_ arguments: [String], diagnosticOnFailure: Bool = true) -> String? {
        guard let repository else { return nil }
        var error: NSError?
        guard let command = repository.index.literalArguments(forRawPath: rawPath, commandArguments: arguments, error: &error) else {
            NSLog("[GitX] History path operation unavailable: %@", error?.localizedDescription ?? "Unsupported filename")
            return diagnosticOnFailure ? error?.localizedDescription : nil
        }
        return output(GitBlobReader.exactPathOptions + command, diagnosticOnFailure: diagnosticOnFailure)
    }

    /// Never send the escaped display string back to Git. The synchronous
    /// AppKit adapter keeps PBTask and the repository's execution context.
    private var reader: GitBlobReader? {
        guard let sha else { return nil }
        return GitBlobReader(source: .commit(sha), path: gitPath)
    }

    /// The object's LFS resolution, read once per object: a blob too large to be a pointer costs one size query.
    private let lfsCacheLock = NSLock()
    private var lfsCache: (revision: String, size: Int64, resolution: LFSPointerInspector.Resolution)?

    private var lfs: (size: Int64, resolution: LFSPointerInspector.Resolution) {
        inspectLFS(limit: LFSObjectStore.previewByteLimit)
    }

    private func inspectLFS(limit: Int64?) -> (size: Int64, resolution: LFSPointerInspector.Resolution) {
        lfsCacheLock.lock()
        defer { lfsCacheLock.unlock() }
        guard let sha, let reader else { return (-1, .ordinary) }
        if let lfsCache, lfsCache.revision == sha {
            switch lfsCache.resolution {
            case let .stored(pointer, _) where limit.map { pointer.size > $0 } == true:
                return (lfsCache.size, .pointer(pointer, .tooLargeToPreview))
            case .ordinary, .stored:
                return (lfsCache.size, lfsCache.resolution)
            case .pointer:
                break
            }
        }
        let size = output(reader.arguments(for: .size)).flatMap(Int64.init) ?? -1
        var resolution = LFSPointerInspector.Resolution.ordinary
        if size >= 0, size < LFSPointer.maximumSize, let repository,
           let inspector = LFSPointerInspector(repository: repository)
        {
            let command = repository.task(withArguments: reader.arguments(for: .contents))
            command.separatesStandardError = true
            if (try? command.launch()) != nil {
                resolution = inspector.resolve(command.standardOutputData, path: fullPath ?? "", maximumObjectBytes: limit)
            }
        }
        lfsCache = (sha, size, resolution)
        return (size, resolution)
    }

    override var contents: String! {
        guard canPreview else { return "This filename cannot be represented for preview." }
        guard let reader else { return nil }
        let resolution = lfs.resolution
        if case .pointer(_, .tooLargeToPreview) = resolution {
            return resolution.placeholder
        }
        if hasCurrentPreview, let previewPath, let data = try? Data(contentsOf: URL(fileURLWithPath: previewPath)) {
            return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        }
        switch resolution {
        case .ordinary:
            return output(reader.arguments(for: .contents))
        case let .stored(_, url):
            guard var text = (try? Data(contentsOf: url)).flatMap({ String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) }) else {
                return output(reader.arguments(for: .contents))
            }
            if text.utf16.count > 1, text.hasSuffix("\n") {
                text.removeLast()
            }
            return text
        case let resolution:
            return resolution.placeholder
        }
    }

    private var unavailableText: String? {
        let attributes = pathOutput(["check-attr", "binary"], diagnosticOnFailure: false)
        let binaryAttribute = attributes?.hasSuffix("binary: set") == true
        let binaryExtension = [".pdf", ".jpg", ".jpeg", ".png", ".bmp", ".gif", ".o"].contains { fullPath.hasSuffix($0) }
        let binary = binaryAttribute || (attributes != nil && attributes?.hasSuffix("binary: unset") != true && binaryExtension)
        let size = fileSize()
        if binary {
            return "\(fullPath ?? "") appears to be a binary file of \(size) bytes"
        }
        if size > 52_428_800 {
            return "\(fullPath ?? "") is too big to be displayed (\(size) bytes)"
        }
        return nil
    }

    private func checkedText(_ text: String?) -> String? {
        guard let text else { return nil }
        if (text as NSString).range(of: "\0", options: [], range: NSRange(location: 0, length: text.utf16.count >= 8000 ? 7999 : text.utf16.count)).location != NSNotFound {
            return "\(fullPath ?? "") appears to be a binary file of \(fileSize()) bytes"
        }
        return text
    }

    override func textContents() -> String! {
        guard canPreview else { return contents }
        return lfs.resolution.placeholder ?? unavailableText ?? checkedText(contents)
    }

    override func blame() -> String! {
        guard canPreview else { return contents }
        return unavailableText ?? checkedText(pathOutput(["blame", "-p", sha]))
    }

    override func log(_ format: String!) -> String! {
        guard canPreview else { return contents }
        return unavailableText ?? checkedText(pathOutput(["log", "--pretty=format:\(format ?? "")", "--follow"]))
    }

    override func tmpFileNameForContents() -> String! {
        guard canPreview, let repository, let reader else { return nil }
        if hasCurrentPreview, let previewPath {
            return previewPath
        }
        let resolution = inspectLFS(limit: nil).resolution
        if resolution.placeholder != nil {
            NSLog("[GitX] History preview unavailable for %@: its Git LFS object is not downloaded", fullPath ?? "")
            return nil
        }
        do {
            let destination: URL
            if let previewPath {
                destination = URL(fileURLWithPath: previewPath)
            } else {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GitX-History-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                destination = directory.appendingPathComponent((fullPath as NSString).lastPathComponent)
            }
            if case let .stored(_, url) = resolution {
                let manager = FileManager.default
                let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                defer { try? manager.removeItem(at: temporary) }
                try manager.copyItem(at: url, to: temporary)
                if manager.fileExists(atPath: destination.path) {
                    _ = try manager.replaceItemAt(destination, withItemAt: temporary)
                } else {
                    try manager.moveItem(at: temporary, to: destination)
                }
            } else {
                let command = repository.task(withArguments: reader.arguments(for: .contents))
                command.separatesStandardError = true
                try command.launch()
                try command.standardOutputData.write(to: destination, options: .atomic)
            }
            previewPath = destination.path
            previewModificationDate = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.modificationDate] as? Date
            return previewPath
        } catch {
            NSLog("[GitX] History preview creation failed for %@: %@", fullPath ?? "", error.localizedDescription)
            return nil
        }
    }

    /// The size of the content, which for an LFS pointer is the size of its object.
    override func fileSize() -> Int64 {
        guard canPreview else { return 0 }
        let lfs = lfs
        return lfs.size < 0 ? -1 : lfs.resolution.contentSize(ofBlobSize: lfs.size)
    }
}

@objc(PBHistoryFileOpening)
final class HistoryFileOpening: NSObject {
    @objc(openTree:outline:item:opener:)
    static func open(tree: PBGitTree, outline: NSOutlineView?, item: Any?, opener: (URL) -> Bool) -> Bool {
        if !tree.leaf {
            guard let outline, let item else { return false }
            if outline.isItemExpanded(item) {
                outline.collapseItem(item)
            } else {
                outline.expandItem(item)
            }
            NSLog("[GitX] Toggled history directory %@", tree.fullPath ?? "")
            return true
        }
        guard let url = HistoryFilePreview.url(for: tree) else { return false }
        NSLog("[GitX] Opening history leaf preview %@", tree.fullPath ?? "")
        return opener(url)
    }
}

// swiftlint:enable unused_declaration
