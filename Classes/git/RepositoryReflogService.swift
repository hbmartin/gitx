import CryptoKit
import Foundation
import GitXCore
import OSLog // swiftlint:disable:this unused_import -- Logger requires OSLog; removing it fails Debug compilation.

nonisolated struct RepositoryReflogPage: Sendable {
    let entries: [ReflogEntry]
    let hasMore: Bool
    let fingerprint: WorktreeFileFingerprint?
}

nonisolated struct RepositoryReflogReference: Equatable, Sendable {
    let rawName: Data
    var name: String? {
        String(data: rawName, encoding: .utf8)
    }

    var displayName: String {
        let short = Data(rawName.dropFirst("refs/heads/".utf8.count))
        let display = ReflogParser.displayText(short)
        return name == nil ? display + " (unsupported encoding)" : display
    }
}

nonisolated enum RepositoryReflogCommandExecution {
    case read, mutation
    var timeout: TimeInterval {
        self == .read ? 60 : 0
    }
}

nonisolated struct RepositoryRecoveryPreview: Equatable, Sendable {
    let target: String
    let previousHead: String
    let branch: String
    let mode: ReflogResetMode
    let affectedPaths: [String]
    let discardedPaths: [String]
    fileprivate let evidence: Data
}

nonisolated enum RepositoryReflogError: Error, LocalizedError {
    case unavailable(String)
    case changed
    case branchAlreadyExists(String)
    case resetFailed(backup: String, reason: String)
    case branchUnverified(name: String, expected: String, observed: String?, reason: String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(reason): reason
        case .changed: "The repository changed. Refresh the reflog or prepare a new reset preview, then confirm again."
        case let .branchAlreadyExists(name): "A branch named \(name) already exists. Choose another name."
        case let .branchUnverified(name, expected, observed, reason):
            "Recovery branch creation has an unverified outcome. Branch: \(name). Expected commit: \(expected). Observed commit: \(observed ?? "unavailable"). Inspect the branch before continuing. No automatic retry or rollback was attempted.\n\n\(reason)"
        case let .resetFailed(backup, reason): "Reset did not complete safely or its outcome could not be verified. The validated preview commit is preserved in \(backup).\n\n\(reason)"
        }
    }
}

/// Immutable process configuration; the lock owns cancellation and the active
/// task. Repository/index mutation ownership remains with IndexWriterCoordinator.
// swift6-safety-justification: Configuration is immutable; the lock protects cancellation and active process access.
final nonisolated class RepositoryReflogService: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "ReflogRecovery")
    private let context: PBTaskExecutionContext
    private let writer: IndexWriterCoordinator
    private let contentRead: @Sendable (String, Int) -> Void
    private let lock = NSRecursiveLock()
    private var mutationDepth = 0
    private var cancelled = false
    private var activeTask: PBTask?
    private var referenceFormat: String?

    init(repository: PBGitRepository, context: PBTaskExecutionContext? = nil,
         contentRead: @escaping @Sendable (String, Int) -> Void = { _, _ in
             // Production needs no observer; tests and diagnostics can measure content reads.
         }) throws
    {
        self.context = try context ?? repository.task(withArguments: []).executionContext()
        writer = IndexWriterCoordinator.coordinator(for: repository)
        self.contentRead = contentRead
    }

    func cancel() {
        lock.lock()
        guard mutationDepth == 0 else {
            lock.unlock()
            Self.logger.notice("Ignored read cancellation while an admitted mutation finishes")
            return
        }
        cancelled = true
        activeTask?.terminate()
        lock.unlock()
    }

    private func checkCancellation() throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled {
            throw CancellationError()
        }
    }

    private func withMutation<Value>(_ work: () throws -> Value) throws -> Value {
        let activity = try RepositoryLocalMutationRegistry.shared.admit()
        defer { RepositoryLocalMutationRegistry.shared.finish(activity) }
        lock.lock()
        guard !cancelled else { lock.unlock(); throw CancellationError() }
        mutationDepth += 1
        lock.unlock()
        defer { lock.lock(); mutationDepth -= 1; lock.unlock() }
        return try work()
    }

    private func data(_ arguments: [String], execution: RepositoryReflogCommandExecution = .read) throws -> Data {
        let task = PBTask(launchPath: context.launchPath, arguments: context.arguments + arguments, inDirectory: context.workingDirectory)
        task.additionalEnvironment = context.environment.merging([
            "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": "/dev/null/gitx-recovery-grafts",
            "GIT_NO_LAZY_FETCH": "1", "GIT_OPTIONAL_LOCKS": "0",
        ]) { _, value in value }
        task.separatesStandardError = true
        task.timeout = execution.timeout
        lock.lock()
        if cancelled {
            lock.unlock(); throw CancellationError()
        }
        activeTask = task
        lock.unlock()
        defer {
            lock.lock()
            if activeTask === task {
                activeTask = nil
            }
            lock.unlock()
        }
        try task.launch()
        try checkCancellation()
        return task.standardOutputData
    }

    private func text(_ arguments: [String]) throws -> String {
        let bytes = try data(arguments)
        guard let value = IndexFilenameUTF8.decode(bytes) else { throw ReflogReadError.invalidRecord }
        return value.trimmingCharacters(in: .newlines)
    }

    /// Runs a query whose exit status `absentStatus` means "no", such as 1
    /// for `reflog exists` or 2 for `show-ref --exists`; any other failure
    /// still throws.
    private func succeeds(_ arguments: [String], absentStatus: Int = 1) throws -> Bool {
        do {
            _ = try data(arguments)
            return true
        } catch let error as NSError where error.domain == PBTaskErrorDomain
            && error.code == Int(PBTaskErrorCode.nonZeroExitCodeError.rawValue)
            && (error.userInfo[PBTaskTerminationStatusKey] as? NSNumber)?.intValue == absentStatus
        {
            return false
        }
    }

    /// Whether a root ref such as ORIG_HEAD exists under exactly that name.
    /// `rev-parse` would also accept a branch or tag of the same name.
    /// `show-ref --exists` (Git 2.43, older than any Git that can use
    /// reftable) exits 2 for a missing ref and 1 when the lookup fails.
    private func rootRefExists(_ name: String) throws -> Bool {
        let exists = try succeeds(["show-ref", "--exists", name], absentStatus: 2)
        Self.logger.info("Reftable root ref lookup name=\(name, privacy: .public) exists=\(exists, privacy: .public)")
        return exists
    }

    /// Reftable keeps reflogs and root refs such as ORIG_HEAD, CHERRY_PICK_HEAD
    /// and REVERT_HEAD in its table stack instead of `logs/` and loose files.
    /// A Git too old to know `--show-ref-format` echoes the option back, which
    /// reads as the files backend; such a Git cannot use reftable anyway.
    private func usesReftable() throws -> Bool {
        lock.lock()
        let cached = referenceFormat
        lock.unlock()
        if let cached {
            return cached == "reftable"
        }
        let format = try text(["rev-parse", "--show-ref-format"])
        lock.lock()
        referenceFormat = format
        lock.unlock()
        Self.logger.debug("Reflog reference backend format=\(format, privacy: .public)")
        return format == "reftable"
    }

    /// The table stack whose `tables.list` changes with every reference update.
    /// Linked worktrees keep HEAD and other per-worktree refs in their own stack.
    private func reftableStackPath(perWorktree: Bool) throws -> String {
        let directory = try text(perWorktree ? ["rev-parse", "--absolute-git-dir"]
            : ["rev-parse", "--path-format=absolute", "--git-common-dir"])
        return (directory as NSString).appendingPathComponent("reftable/tables.list")
    }

    /// The file whose identity proves a reference's reflog did not change while
    /// it was read, or nil when the reference keeps no reflog. For reftable this
    /// is the whole stack, so any reference update in it counts as a change.
    ///
    /// Git lists no reftable reflogs while any log in the stack is unreadable,
    /// so it cannot tell a reference without a reflog from one whose own log
    /// is damaged. A page reports that as unreadable. Evidence that is only
    /// corroborating passes `ifUndetermined`, which hears of it, and counts it
    /// as no reflog instead.
    private func reflogEvidencePath(for reference: String, ifUndetermined: (() -> Void)? = nil) throws -> String? {
        guard try usesReftable() else {
            return try text(["rev-parse", "--path-format=absolute", "--git-path", "logs/" + reference])
        }
        guard try succeeds(["reflog", "exists", reference]) else {
            do {
                try confirmReftableReflogAbsent(reference)
            } catch RepositoryReflogError.unavailable where ifUndetermined != nil {
                Self.logger.notice("Reftable reflogs unlisted; no reflog evidence reference=\(reference == "HEAD" ? "HEAD" : "branch", privacy: .public)")
                ifUndetermined?()
                return nil
            }
            Self.logger.debug("Reftable reflog absent reference=\(reference == "HEAD" ? "HEAD" : "branch", privacy: .public)")
            return nil
        }
        return try reftableStackPath(perWorktree: reference == "HEAD")
    }

    /// `reflog exists` also answers no when Git cannot read the reflog, as
    /// with an unreadable table or a damaged log block, so list the reflogs
    /// Git has (Git 2.45, like reftable). Listing reads every log record, so
    /// it fails wherever reading this reflog would; `reflog show` would print
    /// nothing for a damaged block and succeed. The list names only
    /// references with a reflog of their own: not an unborn HEAD, nor a HEAD
    /// that only borrows the reflog of the branch it names.
    private func confirmReftableReflogAbsent(_ reference: String) throws {
        let listed: Data
        do {
            listed = try data(["reflog", "list"])
        } catch {
            // A cancelled read reports cancellation, not an unreadable reflog.
            try checkCancellation()
            let diagnostic = operationDiagnostic(error)
            Self.logger.error("Reftable reflogs unreadable reference=\(reference == "HEAD" ? "HEAD" : "branch", privacy: .public) diagnostic=\(diagnostic, privacy: .private)")
            throw RepositoryReflogError.unavailable("Git could not read the reflog. Check the repository’s file permissions, or run “git reflog list” in Terminal to see what Git reports, then refresh.\n\n\(diagnostic)")
        }
        guard !listed.split(separator: 10).contains(where: { $0.elementsEqual(reference.utf8) }) else {
            // Written since `reflog exists` looked.
            Self.logger.notice("Reftable reflog appeared between queries reference=\(reference == "HEAD" ? "HEAD" : "branch", privacy: .public)")
            throw RepositoryReflogError.changed
        }
        Self.logger.info("Reftable reflog absent; Git lists no reflog of its own reference=\(reference == "HEAD" ? "HEAD" : "branch", privacy: .public)")
    }

    func referenceChoices() throws -> [RepositoryReflogReference] {
        try data(["for-each-ref", "--format=%(refname)", "refs/heads/"])
            .split(separator: 10).map { RepositoryReflogReference(rawName: Data($0)) }
    }

    func branches() throws -> [String] {
        try referenceChoices().compactMap(\.name)
    }

    func page(reference: String = "HEAD", offset: Int = 0,
              expectedFingerprint: WorktreeFileFingerprint? = nil,
              references: [RepositoryReflogReference]? = nil) throws -> RepositoryReflogPage
    {
        let validReference = try reference == "HEAD" || (references ?? referenceChoices()).contains { $0.name == reference }
        guard offset >= 0, validReference else {
            throw RepositoryReflogError.unavailable("Choose a current local branch or this checkout’s HEAD reflog.")
        }
        let logPath = try reflogEvidencePath(for: reference)
        let before = try logPath.flatMap { try fingerprintIfPresent($0) }
        if offset > 0, before != expectedFingerprint {
            throw RepositoryReflogError.changed
        }
        guard let logPath, before != nil else { return RepositoryReflogPage(entries: [], hasMore: false, fingerprint: nil) }
        let bytes = try data(["reflog", "show", "--no-show-signature", "--date=iso-strict",
                              "--format=%H%x00%gD%x00%gs%x00%gn%x00%ge%x00%s%x00", "--max-count=201",
                              "--skip=\(offset)", reference, "--"])
        guard try fingerprintIfPresent(logPath) == before else { throw RepositoryReflogError.changed }
        let entries = try ReflogParser.entries(from: bytes)
        Self.logger.debug("Read reflog page count=\(entries.count) offset=\(offset)")
        return RepositoryReflogPage(entries: Array(entries.prefix(200)), hasMore: entries.count > 200, fingerprint: before)
    }

    private func fingerprintIfPresent(_ path: String, evidenceName: String = "reflog") throws -> WorktreeFileFingerprint? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw RepositoryReflogError.unavailable("The \(evidenceName) is not a regular file and cannot be inspected safely.")
            }
            // Git may silently omit an unreadable reflog. Prove read access so
            // permissions errors cannot masquerade as an empty history.
            let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            try reader.close()
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
            return nil
        }
        return try WorktreeFileFingerprint.capture(path: path)
    }

    private func validateCommit(_ objectID: String) throws {
        guard ReflogParser.isObjectID(objectID) else {
            throw RepositoryReflogError.unavailable("The selected commit is no longer available locally.")
        }
        do {
            guard try text(["cat-file", "-t", objectID]) == "commit" else {
                throw RepositoryReflogError.unavailable("The selected object is not a commit.")
            }
        } catch let error as NSError where error.domain == PBTaskErrorDomain && error.code == 4 {
            throw RepositoryReflogError.unavailable("The selected commit is no longer available locally. Git may have expired its object; recovery requires an available commit.")
        }
    }

    func details(objectID: String, compareWithHead: Bool = false) throws -> String {
        try validateCommit(objectID)
        let arguments = compareWithHead
            ? ["diff", "--no-ext-diff", "--no-textconv", "--stat", "--patch", "HEAD", objectID, "--"]
            : ["show", "--no-ext-diff", "--no-textconv", "--no-show-signature", "--format=fuller", "--stat", "--patch", objectID, "--"]
        return try String(decoding: data(arguments), as: UTF8.self)
    }

    func createRecoveryBranch(objectID: String, name: String) throws {
        try withMutation { try writer.perform("create-recovery-branch") {
            try validateCommit(objectID)
            guard !name.hasPrefix("-"), !name.isEmpty else { throw RepositoryReflogError.unavailable("Enter a valid branch name.") }
            _ = try data(["check-ref-format", "refs/heads/" + name])
            let branchRef = "refs/heads/" + name
            do {
                _ = try data(["show-ref", "--verify", "--quiet", branchRef])
                throw RepositoryReflogError.branchAlreadyExists(name)
            } catch let error as NSError where error.domain == PBTaskErrorDomain && error.code == 4 &&
                (error.userInfo[PBTaskTerminationStatusKey] as? NSNumber)?.intValue == 1
            {
                // Git uses status 1 for a missing exact reference.
            }
            let reference = branchRef + "^{commit}"
            do {
                _ = try data(["branch", "--", name, objectID], execution: .mutation)
            } catch {
                throw unverifiedBranch(name: name, expected: objectID, observed: try? text(["rev-parse", "--verify", reference]), reason: operationDiagnostic(error))
            }
            let observed: String
            do { observed = try text(["rev-parse", "--verify", reference]) }
            catch { throw unverifiedBranch(name: name, expected: objectID, observed: nil, reason: operationDiagnostic(error)) }
            guard observed == objectID else {
                throw unverifiedBranch(name: name, expected: objectID, observed: observed, reason: "The resulting branch does not match the validated commit.")
            }
            Self.logger.info("Created recovery branch \(name, privacy: .private) at \(objectID, privacy: .public)")
        } }
    }

    private func operationDiagnostic(_ error: Error) -> String {
        let error = error as NSError
        var parts = [error.localizedDescription]
        for detail in [error.localizedFailureReason, error.userInfo[PBTaskTerminationOutputKey] as? String].compactMap({ $0 }) {
            guard !detail.isEmpty, !parts.contains(detail) else { continue }
            parts.append(detail)
        }
        return parts.joined(separator: "\n\n")
    }

    private func unverifiedBranch(name: String, expected: String, observed: String?, reason: String) -> RepositoryReflogError {
        let observedCommit = observed.flatMap { ReflogParser.isObjectID($0) ? $0 : nil } ?? "unavailable"
        Self.logger.error("Recovery branch outcome unverified name=\(name, privacy: .private) expected=\(expected, privacy: .public) observed=\(observedCommit, privacy: .public) diagnostic=\(reason, privacy: .private)")
        return .branchUnverified(name: name, expected: expected, observed: observed, reason: reason)
    }

    func preview(target: String, mode: ReflogResetMode) throws -> RepositoryRecoveryPreview {
        try validateCommit(target)
        let bare = try text(["rev-parse", "--is-bare-repository"]) == "true"
        let gitDirectory = try text(["rev-parse", "--absolute-git-dir"])
        let operationPaths = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG"]
        var inProgress = operationPaths.contains { FileManager.default.fileExists(atPath: gitDirectory + "/" + $0) }
        if !inProgress, try usesReftable() {
            inProgress = try ["CHERRY_PICK_HEAD", "REVERT_HEAD"].contains { try rootRefExists($0) }
        }
        let head = try text(["rev-parse", "--verify", "HEAD"])
        if let reason = ReflogRecoveryPolicy.blocker(isBare: bare, operationInProgress: inProgress, hasHead: ReflogParser.isObjectID(head), targetAvailable: true, previewComplete: true) {
            throw RepositoryReflogError.unavailable(reason)
        }
        let root = try text(["rev-parse", "--show-toplevel"])
        let branch = try text(["rev-parse", "--abbrev-ref", "HEAD"])
        let indexPath = try text(["rev-parse", "--path-format=absolute", "--git-path", "index"])
        let index = try Data(contentsOf: URL(fileURLWithPath: indexPath))
        let unmerged = try data(["ls-files", "--unmerged", "-z"])
        guard unmerged.isEmpty else { throw RepositoryReflogError.unavailable("Resolve the unmerged index before resetting.") }

        let current = try treePaths(["ls-files", "--stage", "-z"])
        if mode == .hard {
            let flags = try data(["ls-files", "-v", "-z"]).split(separator: 0)
            guard flags.allSatisfy({ record in
                guard let flag = record.first else { return false }
                return flag != 83 && !(97 ... 122).contains(flag)
            }) else {
                throw RepositoryReflogError.unavailable("A complete hard-reset preview is unavailable while files are marked assume-unchanged or skip-worktree. Review these index flags and sparse-checkout settings in Terminal first.")
            }
        }
        let destination = try treePaths(["ls-tree", "-r", "-z", "--full-tree", target])
        let changed = try paths(["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=none", "--name-only", "-z", "HEAD", target, "--"])
        let staged = try paths(["diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=none", "--name-only", "-z", "--"])
        let unstaged = try paths(["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--name-only", "-z", "--"])
        var affected = Set(changed + staged + unstaged)
        var discarded = Set(staged + unstaged)
        var evidence = SHA256()
        func record(_ value: Data) {
            evidence.update(data: Data("\(value.count):".utf8)); evidence.update(data: value)
        }
        record(Data(target.utf8)); record(Data(head.utf8)); record(Data(branch.utf8)); record(index)
        record(Data(context.launchPath.utf8))
        try record(Data(String(describing: WorktreeFileFingerprint.capture(path: context.launchPath)).utf8))
        let commonDirectory = try text(["rev-parse", "--path-format=absolute", "--git-common-dir"])
        for directory in [root, gitDirectory, commonDirectory] {
            record(Data(directory.utf8))
            try record(Data(String(describing: WorktreeFileIdentity.capture(path: directory)).utf8))
        }
        // Classify against every target path before the first visit. A current-only
        // child may sort before the target child which exposes its ancestor obstruction.
        let targetHierarchy = Set(destination.keys.flatMap { path -> [String] in
            let components = path.split(separator: "/")
            return components.indices.map { components[...$0].joined(separator: "/") }
        })
        var captured: [String: Set<String>] = [:]
        var kinds: [String: FileAttributeType] = [:]
        for path in Set(current.keys).union(destination.keys).sorted() {
            try checkCancellation()
            if current[path] == "160000" || destination[path] == "160000" {
                if mode == .hard, current[path] != destination[path] || changed.contains(path) {
                    throw RepositoryReflogError.unavailable("This reset changes a submodule. Use Git in Terminal to inspect its working state first.")
                }
                if mode == .hard {
                    let existingDirectory = try captureSubmodulePath(root: root, path: path, affected: &affected, discarded: &discarded, record: record)
                    if existingDirectory, !staged.contains(path) {
                        affected.remove(path)
                        discarded.remove(path)
                    }
                }
                continue
            }
            let components = path.split(separator: "/").map(String.init)
            for index in components.indices {
                let candidate = components[...index].joined(separator: "/")
                let url = URL(fileURLWithPath: root).appendingPathComponent(candidate)
                let isTarget = destination[candidate] != nil
                if captured[candidate] == nil {
                    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let kind = attributes?[.type] as? FileAttributeType
                    let obstruction = targetHierarchy.contains(candidate) && attributes != nil &&
                        (current[candidate] == nil || (isTarget && kind == .typeDirectory)) &&
                        (isTarget || kind != .typeDirectory)
                    let fullContent = mode == .hard && (affected.contains(candidate) || obstruction)
                    var capturedPaths = Set<String>()
                    let observedKind = try capture(url: url, relative: candidate, descend: isTarget, fullContent: fullContent,
                                                   capturedPaths: &capturedPaths, record: record)
                    guard observedKind == kind else { throw RepositoryReflogError.changed }
                    captured[candidate] = capturedPaths
                    kinds[candidate] = kind
                    if obstruction {
                        affected.insert(candidate); discarded.insert(candidate)
                        affected.formUnion(capturedPaths); discarded.formUnion(capturedPaths)
                    }
                }
                // Never follow a regular file or symlink ancestor through its obstruction.
                if index != components.indices.last, kinds[candidate] != nil, kinds[candidate] != .typeDirectory {
                    break
                }
            }
        }
        guard try text(["rev-parse", "--verify", "HEAD"]) == head,
              try Data(contentsOf: URL(fileURLWithPath: indexPath)) == index else { throw RepositoryReflogError.changed }
        Self.logger.debug("Prepared recovery preview paths=\(affected.count) mode=\(mode.rawValue, privacy: .public)")
        return RepositoryRecoveryPreview(target: target, previousHead: head, branch: branch, mode: mode,
                                         affectedPaths: affected.sorted(), discardedPaths: discarded.sorted(), evidence: Data(evidence.finalize()))
    }

    private func paths(_ arguments: [String]) throws -> [String] {
        try data(arguments).split(separator: 0).map { bytes in
            guard let path = IndexFilenameUTF8.decode(Data(bytes)), WorkingTreePaths.validatedHierarchyPath(path) != nil else {
                throw RepositoryReflogError.unavailable("A path cannot be represented safely in the reset preview.")
            }
            return path
        }
    }

    private func treePaths(_ arguments: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        for record in try data(arguments).split(separator: 0) {
            guard let tab = record.firstIndex(of: 9),
                  let path = IndexFilenameUTF8.decode(Data(record[record.index(after: tab)...])),
                  WorkingTreePaths.validatedHierarchyPath(path) != nil,
                  let mode = String(data: Data(record[..<tab]), encoding: .utf8)?.split(separator: " ").first
            else { throw ReflogReadError.invalidRecord }
            result[path] = String(mode)
        }
        return result
    }

    private func captureSubmodulePath(root: String, path: String, affected: inout Set<String>, discarded: inout Set<String>, record: (Data) -> Void) throws -> Bool {
        // --no-recurse-submodules preserves existing directories, but reset
        // still creates missing directories and removes files in their way.
        let components = path.split(separator: "/").map(String.init)
        for index in components.indices {
            let candidate = components[...index].joined(separator: "/")
            let url = URL(fileURLWithPath: root).appendingPathComponent(candidate)
            var capturedPaths = Set<String>()
            let kind = try capture(url: url, relative: candidate, descend: false, fullContent: true, capturedPaths: &capturedPaths, record: record)
            if kind == .typeDirectory {
                continue
            }
            affected.insert(path)
            if kind != nil {
                affected.insert(candidate)
                discarded.insert(candidate)
            }
            // Never follow a symlink ancestor into another working copy.
            return false
        }
        return true
    }

    @discardableResult
    private func capture(url: URL, relative: String, descend: Bool, fullContent: Bool, capturedPaths: inout Set<String>, record: (Data) -> Void) throws -> FileAttributeType? {
        try checkCancellation()
        record(Data(relative.utf8))
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
            record(Data("missing".utf8)); return nil
        }
        capturedPaths.insert(relative)
        guard let kind = attributes[.type] as? FileAttributeType else { throw ReflogReadError.invalidRecord }
        record(Data(kind.rawValue.utf8))
        switch kind {
        case .typeRegular:
            let before = try WorktreeFileFingerprint.capture(path: url.path)
            if fullContent {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                while let bytes = try handle.read(upToCount: 262_144), !bytes.isEmpty {
                    try checkCancellation()
                    contentRead(relative, bytes.count)
                    record(bytes)
                }
                guard try WorktreeFileFingerprint.capture(path: url.path) == before else { throw RepositoryReflogError.changed }
            }
            record(Data(String(describing: before).utf8))
        case .typeSymbolicLink:
            try record(Data(FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8))
        case .typeDirectory:
            try record(Data(String(describing: WorktreeFileIdentity.capture(path: url.path)).utf8))
            if descend {
                let children = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
                guard !children.contains(where: { $0.caseInsensitiveCompare(".git") == .orderedSame }) else {
                    throw RepositoryReflogError.unavailable("A nested repository obstructs this reset. Inspect it in Terminal first.")
                }
                for child in children {
                    try capture(url: url.appendingPathComponent(child), relative: relative + "/" + child, descend: true,
                                fullContent: fullContent, capturedPaths: &capturedPaths, record: record)
                }
            }
        default:
            throw RepositoryReflogError.unavailable("A special filesystem object prevents a complete reset preview.")
        }
        return kind
    }

    private func originalHeadEvidence() throws -> String? {
        let path: String
        let reftable = try usesReftable()
        if reftable {
            guard try rootRefExists("ORIG_HEAD") else { return nil }
            path = try reftableStackPath(perWorktree: true)
        } else {
            path = try text(["rev-parse", "--path-format=absolute", "--git-path", "ORIG_HEAD"])
        }
        guard let before = try fingerprintIfPresent(path, evidenceName: "ORIG_HEAD evidence") else { return nil }
        let original: String
        if reftable {
            // `show-ref --verify` reads the exact root ref, printing "<oid> ORIG_HEAD".
            let record = try text(["show-ref", "--verify", "ORIG_HEAD"])
            let objectID = String(record.prefix { $0 != " " })
            guard ReflogParser.isObjectID(objectID) else { throw ReflogReadError.invalidRecord }
            original = try text(["rev-parse", "--verify", objectID + "^{commit}"])
        } else {
            original = try text(["rev-parse", "--verify", "ORIG_HEAD^{commit}"])
        }
        guard ReflogParser.isObjectID(original) else { throw ReflogReadError.invalidRecord }
        guard try fingerprintIfPresent(path, evidenceName: "ORIG_HEAD evidence") == before else { throw RepositoryReflogError.changed }
        return original
    }

    /// The commit HEAD's reflog names before the reset, or nil when HEAD keeps
    /// no reflog, or Git cannot tell whether it keeps one, which sets
    /// `undetermined`. ORIG_HEAD then verifies the reset alone.
    private func headPredecessorEvidence(undetermined: inout Bool) throws -> String? {
        var unlisted = false
        guard let path = try reflogEvidencePath(for: "HEAD", ifUndetermined: { unlisted = true }),
              let before = try fingerprintIfPresent(path)
        else {
            undetermined = unlisted
            return nil
        }
        // Git can recover the old value from a single retained reflog record.
        // A present but unreadable or invalid log must not masquerade as absent.
        let predecessor = try text(["rev-parse", "--verify", "HEAD@{1}^{commit}"])
        guard ReflogParser.isObjectID(predecessor) else { throw ReflogReadError.invalidRecord }
        guard try fingerprintIfPresent(path) == before else { throw RepositoryReflogError.changed }
        return predecessor
    }

    func reset(confirmed preview: RepositoryRecoveryPreview, discardConfirmed: Bool) throws -> String {
        try withMutation { try writer.perform("reflog-reset") {
            guard !preview.mode.requiresDiscardConfirmation || discardConfirmed else {
                throw RepositoryReflogError.unavailable("Confirm discarding local changes before a hard reset.")
            }
            guard try self.preview(target: preview.target, mode: preview.mode) == preview else { throw RepositoryReflogError.changed }
            let backup = "recovery/" + String(preview.previousHead.prefix(12)) + "-" + UUID().uuidString.lowercased()
            do { try createRecoveryBranch(objectID: preview.previousHead, name: backup) }
            catch {
                Self.logger.error("Backup creation unverified backup=\(backup, privacy: .public) expected=\(preview.previousHead, privacy: .public) diagnostic=\(error.localizedDescription, privacy: .private)")
                throw error
            }
            var observedHead: String?
            var original: String?
            var predecessor: String?
            do {
                try checkCancellation()
                guard try self.preview(target: preview.target, mode: preview.mode) == preview else { throw RepositoryReflogError.changed }
                // A value ORIG_HEAD already held cannot show that this reset wrote it.
                let originalBefore: ResetOriginalHeadBefore
                do {
                    originalBefore = try originalHeadEvidence().map { .observed($0) } ?? .absent
                } catch {
                    Self.logger.notice("ORIG_HEAD was unreadable before the reset diagnostic=\(error.localizedDescription, privacy: .private)")
                    originalBefore = .unreadable
                }
                _ = try data(["reset", "--" + preview.mode.rawValue, "--no-recurse-submodules", preview.target], execution: .mutation)
                observedHead = try text(["rev-parse", "--verify", "HEAD"])
                guard observedHead == preview.target else { throw RepositoryReflogError.changed }
                let branch = try text(["rev-parse", "--abbrev-ref", "HEAD"])
                guard branch == preview.branch else {
                    throw RepositoryReflogError.unavailable("The checkout changed from \(preview.branch) to \(branch) during reset. The backup preserves the preview commit \(preview.previousHead) only; inspect the checkout before continuing.")
                }
                original = try originalHeadEvidence()
                var undetermined = false
                predecessor = try headPredecessorEvidence(undetermined: &undetermined)
                if let reason = RepositoryResetOutcomePolicy.problem(expected: preview.previousHead, original: original, predecessor: predecessor,
                                                                     originalBefore: originalBefore, predecessorUndetermined: undetermined)
                {
                    throw RepositoryReflogError.unavailable(reason)
                }
            } catch {
                Self.logger.error("Recovery reset failed after backup creation backup=\(backup, privacy: .public) reason=\(error.localizedDescription, privacy: .private)")
                let evidence = "Expected target \(preview.target); validated previous HEAD \(preview.previousHead).\nObserved HEAD \(observedHead ?? "unavailable"), ORIG_HEAD \(original ?? "unavailable"), HEAD reflog predecessor \(predecessor ?? "unavailable")."
                throw RepositoryReflogError.resetFailed(backup: backup, reason: evidence + "\n\n" + operationDiagnostic(error))
            }
            Self.logger.info("Recovery reset completed mode=\(preview.mode.rawValue, privacy: .public) backup=\(backup, privacy: .public)")
            return backup
        } }
    }
}

/// What ORIG_HEAD held just before a reset.
nonisolated enum ResetOriginalHeadBefore: Equatable, Sendable {
    case observed(String)
    case absent
    /// Git could not read it, so it may have held any commit.
    case unreadable
}

/// Post-reset evidence detects concurrent movement; it cannot prevent external writers.
nonisolated enum RepositoryResetOutcomePolicy {
    /// Why the reset that was to replace `expected` is unverified or was
    /// overtaken, or nil. `original` is ORIG_HEAD after the reset and
    /// `originalBefore` before it; `predecessor` is what HEAD's reflog names,
    /// and `predecessorUndetermined` says Git could not tell whether HEAD
    /// keeps a reflog. Git reports only HEAD's write, so an ORIG_HEAD write
    /// that failed leaves the value it held: with no reflog to doubt, that
    /// value still verifies the reset, as it always has, but not when Git
    /// cannot read the reflogs at all.
    static func problem(expected: String, original: String?, predecessor: String?,
                        originalBefore: ResetOriginalHeadBefore = .absent, predecessorUndetermined: Bool = false) -> String?
    {
        if predecessorUndetermined, predecessor == nil, let original {
            switch originalBefore {
            case .observed(original):
                return "Reset outcome is unverified: ORIG_HEAD already named \(original) before the reset, and Git could not read the reflogs to show that this reset replaced \(expected). The backup preserves the validated commit. Inspect the repository before continuing."
            case .unreadable:
                // It may have named the previewed commit already.
                return "Reset outcome is unverified: Git could not read ORIG_HEAD before the reset or the reflogs after it, so nothing shows that this reset replaced \(expected). The backup preserves the validated commit. Inspect the repository before continuing."
            case .observed, .absent:
                break
            }
        }
        let observations = [original, predecessor].compactMap { $0 }.filter(ReflogParser.isObjectID)
        guard !observations.isEmpty else {
            return "Reset outcome is unverified: expected to replace \(expected), but neither ORIG_HEAD nor the HEAD reflog provides a valid predecessor. Inspect the repository before continuing."
        }
        guard observations.allSatisfy({ $0 == expected }) else {
            return "A concurrent HEAD change was detected. The preview validated \(expected); observed ORIG_HEAD is \(original ?? "unavailable") and HEAD reflog predecessor is \(predecessor ?? "unavailable"). The backup preserves the validated commit only. Inspect these commits before continuing; no automatic rollback was attempted."
        }
        return nil
    }
}
