import CryptoKit
import Darwin
import Dispatch
import FlowDeltaCore
import FlowDeltaGit
import Foundation
import GitXCore
import OSLog // swiftlint:disable:this unused_import -- Logger and privacy interpolation require OSLog.
import Synchronization

/// A regular file's modification time as the descriptor that read it reported it, when opened and after the read.
/// A modification time as `stat` gives it, to the nanosecond. A `Date` holds about a tenth of a microsecond, so
/// two times a `Date` cannot tell apart can still differ.
private nonisolated struct FileTime: Comparable, Sendable {
    let seconds: Int
    let nanoseconds: Int

    init(_ time: timespec) {
        seconds = time.tv_sec
        nanoseconds = time.tv_nsec
    }

    var date: Date {
        Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanoseconds) / 1_000_000_000)
    }

    static func < (lhs: FileTime, rhs: FileTime) -> Bool {
        (lhs.seconds, lhs.nanoseconds) < (rhs.seconds, rhs.nanoseconds)
    }
}

private nonisolated struct WorkingTreeFileTimes: Equatable, Sendable {
    let beforeRead: FileTime
    let afterRead: FileTime
}

nonisolated enum HistoryFlowRevisionProviderError: Error, Equatable, Sendable, CustomStringConvertible {
    case launchFailed(executable: String, reason: String)
    case readFailed(reason: String)
    case invalidBlobSize(path: String, value: String)
    case errorOutputLimitExceeded(context: String, limit: Int)
    case outputLimitExceeded(context: String, limit: Int)
    case unsupportedSourcePath(String)
    /// `git diff --raw` printed a record GitX cannot read.
    case malformedChangedFileList
    /// The file stores a Git LFS pointer whose object is not in the local store.
    case lfsObjectNotDownloaded(String)
    case lfsObjectExceedsBlobLimit(path: String, limit: Int, size: Int64)

    var description: String {
        switch self {
        case let .launchFailed(executable, reason):
            "Could not run \(executable): \(reason)"
        case let .readFailed(reason):
            "Could not read git output: \(reason)"
        case let .invalidBlobSize(path, value):
            "Git returned an invalid size for \(path): \(value)"
        case let .errorOutputLimitExceeded(context, limit):
            "Git returned more than \(limit) bytes of error output for \(context)."
        case let .outputLimitExceeded(context, limit):
            "Git returned more than \(limit) bytes for \(context)."
        case let .unsupportedSourcePath(path):
            "\(path) is not in a language Flow can analyze."
        case .malformedChangedFileList:
            "Git returned a malformed changed-file list."
        case let .lfsObjectNotDownloaded(path):
            "\(path): \(LFSPresentation.flowSkipReason)."
        case let .lfsObjectExceedsBlobLimit(path, limit, size):
            "\(path): \(Self.lfsBlobLimitMessage(limit: limit, size: size))"
        }
    }

    static func lfsBlobLimitMessage(limit: Int, size: Int64) -> String {
        "The \(size)-byte Git LFS object exceeds Flow’s \(limit)-byte source limit."
    }
}

/// Loads the changed source files of one comparison through GitX's
/// configured git binary: two commits, or a commit or the index against
/// the index or the working tree.
///
/// Since 0.3.0, FlowDelta's own `GitCLIRevisionProvider` runs a caller-chosen
/// git, skips the unsupported side of a rename and terminates git when its task
/// is cancelled. GitX keeps this provider because it also bounds every git read:
/// it checks a blob's size before reading it and terminates git once its output
/// or error output passes a fixed limit. It reuses FlowDelta's error type and
/// revision identities so failures and reports read the same either way.
nonisolated struct HistoryFlowRevisionProvider: RevisionProvider {
    /// A comparison, with the files it left out and why.
    struct LoadedComparison: Sendable {
        let comparison: RevisionComparison
        let diagnostics: [HistoryFlowDiagnosticInput]
    }

    /// One side of a comparison, resolved for git.
    private enum Side: Equatable, Sendable {
        /// A commit, or the empty tree for an unborn HEAD, by object name.
        case object(String)
        case index
        case workingTree

        var identity: RevisionIdentity {
            switch self {
            case let .object(id): RevisionIdentity(id)
            case .index: .index
            case .workingTree: .workingTree
            }
        }

        /// How `git cat-file` names `path` on this side; the working tree has no object.
        func objectName(for path: String) -> String? {
            switch self {
            case let .object(id): "\(id):\(path)"
            // Stage 0 names the merged entry; ":path" would read a leading "/" or "!" as search syntax.
            case .index: ":0:\(path)"
            case .workingTree: nil
            }
        }
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "FlowDelta")
    /// Comes before a command that names a path, so Git reads the path as its bytes, as GitX's other readers do.
    /// `git init` on macOS sets `core.precomposeUnicode`, and Git then composes each decomposed accent in the paths it
    /// is given, so it would miss a path committed with an accent decomposed. GitX passes arguments as they are, so
    /// a path Git listed names the same entry here.
    private static let exactPathOptions = ["-c", "core.precomposeUnicode=false"]
    private static let maximumRevisionOutputBytes = 4 * 1024
    static let maximumNameStatusOutputBytes = 8 * 1024 * 1024
    /// The most bytes `git diff --raw` may print for the changed-file list. A raw record adds 17 bytes of modes and
    /// separators, plus both sides' abbreviated objects, to a path's name-status record; both carry its status. So
    /// three times the name-status limit holds as many changes as that limit did for paths of about 13 bytes and
    /// longer.
    static let maximumRawDiffOutputBytes = 3 * maximumNameStatusOutputBytes
    /// The most bytes `git ls-files` may print listing every file of a working tree for coverage: about a million
    /// paths, where the name-status limit failed in checkouts of about 140,000 files.
    static let maximumWorkingTreeListingBytes = 64 * 1024 * 1024
    private static let maximumErrorOutputBytes = 64 * 1024
    /// Room a unified diff needs beyond both sides' text, for its headers and line prefixes.
    private static let unifiedDiffOverheadBytes = 64 * 1024
    static let unmergedPathMessage = "Resolve this file’s merge conflict to review its flow."

    let gitExecutableURL: URL

    func comparison(
        repositoryURL: URL,
        base: String,
        target: String,
        limits: AnalysisLimits
    ) async throws -> RevisionComparison {
        try await comparisonWithDiagnostics(repositoryURL: repositoryURL, base: base, target: target, limits: limits).comparison
    }

    func comparisonWithDiagnostics(
        repositoryURL: URL,
        base: String,
        target: String,
        limits: AnalysisLimits = .default
    ) async throws -> (comparison: RevisionComparison, diagnostics: [HistoryFlowDiagnosticInput]) {
        let loaded = try await load(repositoryURL: repositoryURL, base: .commit(base), target: .commit(target), limits: limits)
        return (loaded.comparison, loaded.diagnostics)
    }

    func load(
        repositoryURL: URL,
        base: HistoryFlowEndpoint,
        target: HistoryFlowEndpoint,
        limits: AnalysisLimits = .default
    ) async throws -> LoadedComparison {
        var repositoryURL = repositoryURL.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: repositoryURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw GitRevisionProviderError.repositoryNotFound(repositoryURL.path)
        }
        if base.isUncommitted || target.isUncommitted {
            // Git lists working tree paths from the top level, and they are read from there.
            repositoryURL = try await topLevel(of: repositoryURL)
        }

        let baseSide = try await side(for: base, context: "base revision", in: repositoryURL)
        let targetSide = try await side(for: target, context: "target revision", in: repositoryURL)
        var diagnostics: [HistoryFlowDiagnosticInput] = []
        let comparesUncommittedTarget = targetSide == .index || targetSide == .workingTree
        let unmerged = comparesUncommittedTarget ? try await unmergedPaths(in: repositoryURL) : []
        for path in unmerged.map(\.path).sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) })
            where SourceLanguage(path: path) != nil
        {
            Self.logger.notice("Leaving out \(path, privacy: .private): it has unresolved merge conflicts")
            diagnostics.append(.init(severity: .warning, path: path, message: Self.unmergedPathMessage))
        }
        var changedFiles = try await changedFiles(from: baseSide, to: targetSide, in: repositoryURL)
            .filter { file in ![file.oldPath, file.newPath].contains { $0.map { unmerged.contains(.init($0)) } ?? false } }
        var untracked: Set<HistoryFlowGoModules.ExactPath> = []
        if targetSide == .workingTree, case .object = baseSide {
            untracked = try await untrackedPaths(in: repositoryURL).subtracting(unmerged)
            changedFiles = HistoryFlowChangeSet.reconciling(untracked: untracked, with: changedFiles) { path in
                SourceLanguage(path: path) != nil
            }
        }
        guard changedFiles.count <= limits.maximumChangedFiles else {
            throw GitRevisionProviderError.changedFileLimitExceeded(
                limit: limits.maximumChangedFiles,
                actual: changedFiles.count
            )
        }

        let baseGoPackages = try await goPackages(
            for: changedFiles.compactMap(\.oldPath), side: baseSide, forCoverage: false, in: repositoryURL, limits: limits
        ).importPaths
        let targetGoPackages = try await goPackages(
            for: changedFiles.compactMap(\.newPath), side: targetSide, forCoverage: false, in: repositoryURL, limits: limits
        ).importPaths
        var files: [FileComparison] = []
        files.reserveCapacity(changedFiles.count)
        let patchFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitX-FlowPatches-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: patchFolder) }
        for file in changedFiles {
            do {
                var old: SourceSnapshot?
                if let path = file.oldPath {
                    old = try await snapshot(
                        path: path, side: baseSide, goPackageImportPath: baseGoPackages[.init(path)],
                        in: repositoryURL, limits: limits
                    )
                }
                var new: SourceSnapshot?
                if let path = file.newPath {
                    new = try await snapshot(
                        path: path, side: targetSide, goPackageImportPath: targetGoPackages[.init(path)],
                        in: repositoryURL, limits: limits
                    )
                }
                if let old, let new, untracked.contains(.init(old.path)), old.path.utf8.elementsEqual(new.path.utf8),
                   old.text.utf8.elementsEqual(new.text.utf8)
                {
                    // An untracked file back on disk unchanged, as a restored rename source, changes nothing. Bytes
                    // are compared: String equality would also equate a change of Unicode normalization.
                    Self.logger.debug("Skipping \(old.path, privacy: .private): both sides are identical")
                    continue
                }
                let diff = try await unifiedDiff(from: old, to: new, in: patchFolder, limits: limits)
                files.append(FileComparison(old: old, new: new, unifiedDiff: diff))
            } catch let HistoryFlowRevisionProviderError.lfsObjectNotDownloaded(path) {
                // Pointer text is not source; analyzing it would report a meaningless change.
                Self.logger.notice("Skipping \(path, privacy: .private): \(LFSPresentation.flowSkipReason, privacy: .public)")
                diagnostics.append(.init(severity: .warning, path: path, message: LFSPresentation.flowSkipReason))
            } catch let HistoryFlowRevisionProviderError.lfsObjectExceedsBlobLimit(path, limit, size) {
                Self.logger.notice("Skipping \(path, privacy: .private): LFS size \(size) exceeds the Flow blob limit \(limit)")
                diagnostics.append(.init(
                    severity: .warning, path: path,
                    message: HistoryFlowRevisionProviderError.lfsBlobLimitMessage(limit: limit, size: size),
                    code: .resourceLimit
                ))
            } catch let GitRevisionProviderError.workingTreeFileUnreadable(path, reason) {
                // A file can change between git's listing and the read; the next index refresh reloads.
                Self.logger.notice("Skipping \(path, privacy: .private): unreadable in the working tree: \(reason, privacy: .private)")
                diagnostics.append(.init(severity: .warning, path: path, message: "Could not read it from the working tree: \(reason)"))
            }
        }

        Self.logger.notice(
            "Loaded \(files.count) changed source files from \(baseSide.identity.value, privacy: .public) to \(targetSide.identity.value, privacy: .public)"
        )
        let comparison = RevisionComparison(base: baseSide.identity, target: targetSide.identity, files: files)
        return LoadedComparison(comparison: comparison, diagnostics: diagnostics)
    }

    /// The commit HEAD names, or nil while HEAD is unborn.
    func headCommit(in repositoryURL: URL) async throws -> String? {
        do {
            let data = try await runGit(
                ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"],
                in: repositoryURL,
                context: "HEAD",
                maximumOutputBytes: Self.maximumRevisionOutputBytes
            )
            guard let text = String(data: data, encoding: .utf8) else {
                throw GitRevisionProviderError.invalidUTF8(context: "HEAD")
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch let GitRevisionProviderError.gitFailed(_, status, message) where status == 1 && message.isEmpty {
            // --quiet fails silently, with status 1, only when HEAD names no commit.
            Self.logger.info("HEAD names no commit yet")
            return nil
        }
    }

    private func topLevel(of repositoryURL: URL) async throws -> URL {
        let data = try await runGit(
            ["rev-parse", "--show-toplevel"],
            in: repositoryURL,
            context: "working tree",
            maximumOutputBytes: Self.maximumNameStatusOutputBytes
        )
        // Git ends the path with one LF; the path itself may end in a newline or a CR.
        let path = data.last == UInt8(ascii: "\n") ? data.dropLast() : data[...]
        guard let text = String(data: path, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: "working tree")
        }
        return URL(fileURLWithPath: text, isDirectory: true).standardizedFileURL
    }

    private func side(for endpoint: HistoryFlowEndpoint, context: String, in repositoryURL: URL) async throws -> Side {
        switch endpoint {
        case let .commit(revision):
            return try await .object(canonicalRevision(revision, context: context, in: repositoryURL))
        case .head:
            if let head = try await headCommit(in: repositoryURL) {
                return .object(head)
            }
            // Before the first commit, everything staged or on disk is new.
            let tree = try await runGit(
                ["hash-object", "-t", "tree", "/dev/null"],
                in: repositoryURL,
                context: "empty tree",
                maximumOutputBytes: Self.maximumRevisionOutputBytes
            )
            guard let text = String(data: tree, encoding: .utf8) else {
                throw GitRevisionProviderError.invalidUTF8(context: "empty tree")
            }
            Self.logger.notice("Comparing with the empty tree, since HEAD is unborn")
            return .object(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case .index:
            return .index
        case .workingTree:
            return .workingTree
        }
    }

    private func canonicalRevision(_ revision: String, context: String, in repositoryURL: URL) async throws -> String {
        let data = try await runGit(
            ["rev-parse", "--verify", "\(revision)^{commit}"],
            in: repositoryURL,
            context: context,
            maximumOutputBytes: Self.maximumRevisionOutputBytes
        )
        guard let text = String(data: data, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: context)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The `git diff` options and revisions that compare `base` with `target`: `--cached` compares a commit with
    /// the index, a commit alone compares it with the working tree, and no revision compares the index with it.
    private static func diffSelection(from base: Side, to target: Side) -> [String] {
        switch (base, target) {
        case let (.object(base), .object(target)): [base, target]
        case let (.object(base), .index): ["--cached", base]
        case let (.object(base), .workingTree): [base]
        default: []
        }
    }

    private func changedFiles(from base: Side, to target: Side, in repositoryURL: URL) async throws -> [HistoryFlowChangedFile] {
        let raw = try await runGit(
            // T is a type change, such as a file that became a symbolic link: the same path on both sides. The raw
            // format gives each side's mode, so a side that is a submodule, whose commit has no text here, is left
            // out. Its object names go unread, so they are abbreviated as far as Git allows, whatever core.abbrev
            // says, to leave room for large comparisons.
            ["diff", "--raw", "-z", "--abbrev=4", "--find-renames", "--diff-filter=ACDMRT"]
                + Self.diffSelection(from: base, to: target) + ["--"],
            in: repositoryURL,
            context: "changed-file list",
            maximumOutputBytes: Self.maximumRawDiffOutputBytes
        )
        do {
            return try HistoryFlowChangeSet.changedFiles(raw: raw) { path in
                SourceLanguage(path: path) != nil
            }
        } catch HistoryFlowChangeSetError.invalidUTF8 {
            throw GitRevisionProviderError.invalidUTF8(context: "changed-file list")
        } catch {
            Self.logger.error("Git returned a malformed changed-file list: \(String(describing: error), privacy: .public)")
            throw HistoryFlowRevisionProviderError.malformedChangedFileList
        }
    }

    /// Paths with unresolved conflicts, which have no single side to compare.
    private func unmergedPaths(in repositoryURL: URL) async throws -> Set<HistoryFlowGoModules.ExactPath> {
        let data = try await runGit(
            ["diff", "--name-only", "-z", "--diff-filter=U"],
            in: repositoryURL,
            context: "unmerged-file list",
            maximumOutputBytes: Self.maximumNameStatusOutputBytes
        )
        return try Self.paths(in: data, context: "unmerged-file list")
    }

    /// Untracked files that are not ignored, which a comparison with the working tree adds.
    private func untrackedPaths(in repositoryURL: URL) async throws -> Set<HistoryFlowGoModules.ExactPath> {
        let data = try await runGit(
            ["ls-files", "--others", "--exclude-standard", "-z"],
            in: repositoryURL,
            context: "untracked-file list",
            maximumOutputBytes: Self.maximumNameStatusOutputBytes
        )
        let paths = try Self.paths(in: data, context: "untracked-file list")
        Self.logger.info("Found \(paths.count) untracked files")
        return paths
    }

    /// The paths of a NUL-separated listing, by their bytes: Git lists a path with a precomposed accent apart from
    /// one with it decomposed, which a `Set<String>` would take for one.
    private static func paths(in data: Data, context: String) throws -> Set<HistoryFlowGoModules.ExactPath> {
        var paths: Set<HistoryFlowGoModules.ExactPath> = []
        for field in data.split(separator: 0) {
            guard let path = String(data: field, encoding: .utf8) else {
                throw GitRevisionProviderError.invalidUTF8(context: context)
            }
            paths.insert(.init(path))
        }
        return paths
    }

    /// One file's `git diff -U0` of exactly the texts handed to FlowDelta, for the source gutter's marks of changes
    /// outside functions and of deleted lines. As FlowDelta's own `diffAgainstDisk` does, both texts are written
    /// below `folder` as `a/<old path>` and `b/<new path>` and compared there with `git diff --no-index`, which
    /// applies no clean filter, end-of-line conversion or attribute: a diff from the repository would describe the
    /// filtered working tree, or Git LFS pointers, and mark the wrong lines of the text shown. The diff options are
    /// FlowDelta's `GitUnifiedDiffCommand.options`, so no context lines appear, not even between hunks when Git
    /// configures `diff.interHunkContext`; the git environment leaves out `GIT_DIFF_OPTS`, which would override
    /// `-U0`. Nil when git cannot produce it within bounds: the gutter then marks only what the function deltas show.
    private func unifiedDiff(
        from old: SourceSnapshot?,
        to new: SourceSnapshot?,
        in folder: URL,
        limits: AnalysisLimits
    ) async throws -> String? {
        let path = new?.path ?? old?.path ?? ""
        do {
            let oldArgument = try Self.writePatchSide("a", of: old, in: folder)
            let newArgument = try Self.writePatchSide("b", of: new, in: folder)
            defer {
                for side in ["a", "b"] {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent(side, isDirectory: true))
                }
            }
            let data = try await runGit(
                ["-c", "core.attributesFile=/dev/null", "diff"] + GitUnifiedDiffCommand.options
                    // A relative diff.orderFile names a file the temporary folder lacks, which ends the
                    // command; -O/dev/null overrides it, and the patch has one file to order anyway.
                    + ["--no-index", "--no-prefix", "--text", "-O/dev/null", "--", oldArgument, newArgument],
                in: folder,
                context: "unified diff for \(path)",
                maximumOutputBytes: 2 * limits.maximumBlobBytes + Self.unifiedDiffOverheadBytes,
                acceptedStatuses: [0, 1],
                environment: ["GIT_ATTR_NOSYSTEM": "1"]
            )
            guard let text = String(data: data, encoding: .utf8) else {
                Self.logger.notice("No unified diff for \(path, privacy: .private): git returned non-UTF-8 text")
                return nil
            }
            return text
        } catch let error where !(error is CancellationError) {
            Self.logger.notice(
                "No unified diff for \(path, privacy: .private); the gutter marks only function changes: \(String(describing: error), privacy: .private)"
            )
            return nil
        }
    }

    /// Writes `snapshot`'s text as `<side>/<path>` below `folder`, and returns the argument naming it for
    /// `git diff --no-index`: that relative path, or /dev/null for a side the file does not have.
    private static func writePatchSide(_ side: String, of snapshot: SourceSnapshot?, in folder: URL) throws -> String {
        guard let snapshot else { return "/dev/null" }
        let relative = "\(side)/\(snapshot.path)"
        let file = folder.appendingPathComponent(relative, isDirectory: false)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(snapshot.text.utf8).write(to: file)
        return relative
    }

    // MARK: Coverage

    /// An opaque fingerprint of `text`, which coverage binds a file's text by.
    static func fingerprint(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Binds `coverage` to the working tree of `repositoryURL` as it is now: each analyzable file the coverage
    /// names, with the fingerprint of its text as the provider reads it, unless it was modified after
    /// `writtenAt`, when the coverage file was written. A Go profile names files by import path, which each
    /// file's nearest go.mod gives, so files of nested modules match; LCOV paths resolve under the top level, or
    /// by a unique suffix. Only files on disk whose name some coverage path ends with are considered.
    func bindCoverage(
        _ coverage: CoverageData,
        isGoProfile: Bool,
        writtenAt: Date?,
        in repositoryURL: URL,
        limits: AnalysisLimits = .default
    ) async throws -> HistoryFlowBoundCoverage {
        let top = try await topLevel(of: repositoryURL)
        let listing = try await runGit(
            ["ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            in: top,
            context: "working tree file list",
            maximumOutputBytes: Self.maximumWorkingTreeListingBytes
        )
        // Only files named as a coverage path ends, read as FlowDelta reads it, can match it. A Go record names its
        // file by what follows its last `/` byte too, as a module's file does, so every file a record may describe
        // reaches the check that leaves a record two files share unbound. Names compare as Swift compares them, which
        // may keep a file whose name is spelled another way; which file a record names is decided by its bytes below.
        let coverageNames = coverage.files.reduce(into: Set<Substring>()) { names, file in
            for name in HistoryFlowCoverageBinding.fileNames(ofCoveragePath: file.path) {
                names.insert(Substring(name))
            }
            if isGoProfile {
                names.insert(HistoryFlowCoverageBinding.goFileName(ofPath: file.path))
            }
        }
        let listed = try Self.paths(in: listing, context: "working tree file list").map(\.path)
            .filter { path in
                SourceLanguage(path: path) != nil
                    && (coverageNames.contains(HistoryFlowCoverageBinding.fileName(ofRepositoryPath: path))
                        || isGoProfile && coverageNames.contains(HistoryFlowCoverageBinding.goFileName(ofPath: path)))
            }
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        // Git lists tracked files that are not on disk: one deleted, even without staging the deletion, and one
        // outside a sparse checkout, which `ls-files --deleted` does not name. Such a file has no text for coverage
        // to describe, and counting it would make a coverage path look ambiguous.
        var candidates: [String] = []
        candidates.reserveCapacity(listed.count)
        for (index, path) in listed.enumerated() {
            if index.isMultiple(of: 1024) {
                try Task.checkCancellation()
            }
            if Self.isInWorkingTree(path, in: top) {
                candidates.append(path)
            }
        }
        if candidates.count < listed.count {
            Self.logger.info(
                "Coverage ignores \(listed.count - candidates.count) listed files not in the working tree: deleted, or outside the sparse checkout"
            )
        }
        try Task.checkCancellation()
        var files: [String: FileCoverage] = [:]
        // A coverage path is its bytes: Swift would take two spellings of one name for the same path.
        var matchedCoveragePaths = Set<HistoryFlowGoModules.ExactPath>()
        if isGoProfile {
            let packages = try await goPackages(for: candidates, side: .workingTree, forCoverage: true, in: top, limits: limits)
            // Two modules can declare one path, so a coverage path can name several files; it then matches none. Go
            // names a file by its bytes, so a record names only the files whose coverage path has its bytes.
            var pathsByCoveragePath: [HistoryFlowGoModules.ExactPath: [String]] = [:]
            for (path, importPath) in packages.importPaths {
                let coveragePath = HistoryFlowCoverageBinding.goCoveragePath(forRepositoryPath: path.path, packageImportPath: importPath)
                pathsByCoveragePath[.init(coveragePath), default: []].append(path.path)
            }
            // A file below a go.mod that could not be checked has the path the go.mod above would give it, were that
            // go.mod not there, so coverage for that path may be its own, and is no other file's.
            let mayBeUnknownModules = Set(packages.alternativeImportPaths.map { path, importPath in
                HistoryFlowGoModules.ExactPath(
                    HistoryFlowCoverageBinding.goCoveragePath(forRepositoryPath: path.path, packageImportPath: importPath)
                )
            })
            var records: [String: [FileCoverage]] = [:]
            for record in coverage.files where !mayBeUnknownModules.contains(.init(record.path)) {
                guard let paths = pathsByCoveragePath[.init(record.path)] else { continue }
                guard paths.count == 1, let path = paths.first else {
                    Self.logger.notice("Leaving a Go coverage path unmatched: \(paths.count) working tree files share it")
                    continue
                }
                records[path, default: []].append(record)
                matchedCoveragePaths.insert(.init(record.path))
            }
            for (path, matched) in records {
                files[path] = FileCoverage(path: path, lines: matched.flatMap(\.lines), branches: matched.flatMap(\.branches))
            }
            let withheld = coverage.files.count { mayBeUnknownModules.contains(.init($0.path)) }
            if withheld > 0 {
                Self.logger.notice("Withheld \(withheld) Go coverage paths that a file whose module is unknown may own")
            }
            // A profile written in GOPATH mode names a file by its import path below GOPATH/src, which no go.mod
            // gives. Its records that no module path explains resolve by a unique suffix among the Go files outside
            // every module, by FlowDelta's rules, so two files that match equally get neither. A file under a go.mod
            // whose module GitX could not name is in some module, so another module's path is not its coverage; but
            // its own coverage may end with its path, or with its path below any go.mod that may own it after
            // whatever module that go.mod declares. So it competes for each record with all of them, and a record
            // that ends with more of one than of any file outside every module binds nothing, as does one whose best
            // match is a file outside every module whose path is also such a tail.
            let unexplained = coverage.files.filter {
                pathsByCoveragePath[.init($0.path)] == nil && !mayBeUnknownModules.contains(.init($0.path))
            }
            let moduleless = candidates.filter { packages.outsideModules.contains(.init($0)) }
            if !unexplained.isEmpty, !moduleless.isEmpty {
                try Task.checkCancellation()
                let tails = Set(packages.unknownModules.flatMap { path, manifests in
                    manifests.map { HistoryFlowGoModules.path(of: path.path, below: $0) }
                })
                let contenders = Set(moduleless).union(packages.unknownModules.keys.map(\.path)).union(tails).sorted()
                let resolution = CoveragePathResolver().resolve(contenders, in: CoverageData(files: unexplained))
                // The resolver cannot be interrupted, so a Clear Coverage during it takes effect here.
                try Task.checkCancellation()
                let bound = resolution.matches.filter { packages.outsideModules.contains(.init($0.path)) && !tails.contains($0.path) }
                for match in bound {
                    files[match.path] = resolution.coverage(for: match.path)
                    matchedCoveragePaths.formUnion(match.coveragePaths.map { HistoryFlowGoModules.ExactPath($0) })
                }
                Self.logger.info(
                    "Matched \(bound.count) Go files outside a module by suffix, and left \(resolution.matches.count - bound.count) paths that a file whose module is unknown may own; \(resolution.diagnostics.count) did not match"
                )
            }
        } else {
            try Task.checkCancellation()
            let resolution = CoveragePathResolver(root: top.path).resolve(candidates, in: coverage)
            try Task.checkCancellation()
            Self.logger.info(
                "Matched \(resolution.matches.count) working tree candidates to coverage; \(resolution.diagnostics.count) diagnostics"
            )
            for match in resolution.matches {
                files[match.path] = resolution.coverage(for: match.path)
                matchedCoveragePaths.formUnion(match.coveragePaths.map { HistoryFlowGoModules.ExactPath($0) })
            }
        }
        var states: [String: HistoryFlowCoverageBinding.FileState] = [:]
        for (path, file) in files.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            states[path] = try await coverageState(of: path, coverage: file, in: top, writtenAt: writtenAt, limits: limits)
        }
        let unmatched = Set(coverage.files.map { HistoryFlowGoModules.ExactPath($0.path) }).subtracting(matchedCoveragePaths).count
        Self.logger.notice("Bound coverage to \(states.count) working tree files; \(unmatched) coverage files match none")
        return HistoryFlowBoundCoverage(
            files: files,
            binding: HistoryFlowCoverageBinding(states: states, unmatchedCoveragePathCount: unmatched)
        )
    }

    /// What `coverage`, written at `writtenAt`, can say about the working tree file at `path`.
    ///
    /// Line checksums, as `lcov --checksum` writes them, can say only that the tests ran another text: a file with
    /// a line that differs from its checksum has unknown coverage, whenever either was written. They cannot say the
    /// tests ran this text, since lcov records them only for instrumented lines, and an edit to another line, such
    /// as a type alias, leaves them agreeing; nor can a record merged from a stamped and an unstamped run. So a file
    /// whose checksums agree, like one without any, is taken as the source its tests ran only when it was not
    /// modified after the coverage was written. The file's modification times come from the descriptor its bytes
    /// were read through, before and after the read, so a file replaced or removed at its path meanwhile cannot
    /// vouch for text it did not supply. Text whose times cannot be had, or coverage whose write time cannot, is not
    /// taken as what the tests ran.
    private func coverageState(
        of path: String,
        coverage: FileCoverage,
        in top: URL,
        writtenAt: Date?,
        limits: AnalysisLimits
    ) async throws -> HistoryFlowCoverageBinding.FileState {
        do {
            let (snapshot, times) = try await readSnapshot(
                path: path, side: .workingTree, goPackageImportPath: nil, in: top, limits: limits
            )
            #if DEBUG
                Self.afterCoverageReadForTesting.withLock { $0 }?(top.appendingPathComponent(path, isDirectory: false))
            #endif
            if coverage.lines.contains(where: { $0.checksum != nil }) {
                if let line = coverage.firstLineDifferingFromChecksums(in: snapshot.text) {
                    Self.logger.info("\(path, privacy: .private) differs from its coverage's checksum of line \(line + 1)")
                    return .differsFromCoverage(line: line)
                }
                Self.logger.debug(
                    "\(path, privacy: .private) agrees with its coverage's line checksums; checking when it was modified"
                )
            }
            guard let writtenAt else {
                Self.logger.info("\(path, privacy: .private) cannot be checked against coverage whose write time is unknown")
                return .unverifiable
            }
            guard let times else {
                Self.logger.info("\(path, privacy: .private) has no modification time to check against its coverage")
                return .unverifiable
            }
            if max(times.beforeRead, times.afterRead).date > writtenAt {
                Self.logger.info("\(path, privacy: .private) changed after its coverage was written")
                return .modifiedAfterCoverage
            }
            return .loaded(fingerprint: Self.fingerprint(of: snapshot.text))
        } catch let error where !(error is CancellationError) {
            Self.logger.notice("Could not read \(path, privacy: .private) for coverage: \(String(describing: error), privacy: .private)")
            return .unreadable((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    #if DEBUG
        /// Called with a file's URL after its bytes are read and before its modification time is read again. Tests
        /// write to the file there, as a test run still writing its coverage might.
        static let afterFileBytesReadForTesting = Mutex<(@Sendable (URL) -> Void)?>(nil)

        /// Called with a working tree file's URL after coverage read it and before its state is decided. Tests
        /// replace or remove the file there, as an editor's save might.
        static let afterCoverageReadForTesting = Mutex<(@Sendable (URL) -> Void)?>(nil)
    #endif

    /// Whether a file Git lists is in the working tree at `top`: neither deleted nor left out by a sparse checkout,
    /// and not a folder. A path whose status cannot be read is kept, so that reading it says why.
    private static func isInWorkingTree(_ path: String, in top: URL) -> Bool {
        var status = stat()
        guard lstat(top.appendingPathComponent(path, isDirectory: false).path, &status) == 0 else {
            let code = errno
            return code != ENOENT && code != ENOTDIR
        }
        return status.st_mode & S_IFMT != S_IFDIR
    }

    /// What the go.mod files above some Go files on one side say about them. Files are keyed by the bytes of their
    /// paths, as Git tells them apart: a file in a folder spelled one way is not in the module of one spelled another
    /// way, though Swift takes the two spellings for one string.
    private struct GoPackages {
        /// The import path of each file's package, when its nearest go.mod declares a module GitX can read.
        var importPaths: [HistoryFlowGoModules.ExactPath: String] = [:]
        /// The files no folder above holds a go.mod for, as far as Git or the working tree can tell.
        var outsideModules: Set<HistoryFlowGoModules.ExactPath> = []
        /// The files whose module GitX could not name, each with the go.mod files that may own it whose module GitX
        /// cannot read, nearest first: their nearest go.mod, when it declares none GitX can read, or the nearest whose
        /// presence GitX could not check; and, for coverage, each one farther up to the nearest present one, unless
        /// GitX can read that one's module.
        var unknownModules: [HistoryFlowGoModules.ExactPath: [String]] = [:]
        /// For coverage, for a file below a go.mod that could not be checked, the import path of its package were
        /// that go.mod not there: the one the nearest go.mod above gives, when it declares a module GitX can read.
        var alternativeImportPaths: [HistoryFlowGoModules.ExactPath: String] = [:]
    }

    /// Which go.mod candidates a side has, and which it may have: a working tree candidate whose status could not
    /// be read. Paths compare by their bytes, as Git's do.
    private struct ManifestPresence {
        var present: Set<HistoryFlowGoModules.ExactPath> = []
        var undetermined: Set<HistoryFlowGoModules.ExactPath> = []
    }

    /// The import path of each Go file's package on `side`, read from the
    /// nearest go.mod as FlowDelta's own provider does, so calls between
    /// packages resolve, and the Go files outside every module. A file
    /// whose nearest go.mod declares no module GitX can read, as when it is
    /// invalid, unreadable or too large, gets no import path, and is not
    /// outside every module either: its module is unknown. So is the module
    /// of a file whose nearest folder that may hold a go.mod is one whose
    /// go.mod could not be checked, whatever folders farther up hold. When
    /// the go.mod files cannot be listed, no file is taken to be outside
    /// every module. Only `forCoverage` looks above a go.mod that could not
    /// be checked, for the go.mod files there that may own the files below
    /// and the alternative import path the nearest present one gives them,
    /// which only coverage uses: on a commit or the index, as in a partial
    /// clone, reading that go.mod could fetch it from a remote for nothing.
    private func goPackages(
        for paths: [String],
        side: Side,
        forCoverage: Bool,
        in repositoryURL: URL,
        limits: AnalysisLimits
    ) async throws -> GoPackages {
        let goPaths = paths.filter { SourceLanguage(path: $0) == .go }
        guard !goPaths.isEmpty else { return GoPackages() }
        let manifests: ManifestPresence
        do {
            manifests = try await presentManifests(
                among: HistoryFlowGoModules.manifestCandidates(for: goPaths), side: side, in: repositoryURL
            )
        } catch let error where !(error is CancellationError) {
            // Package metadata only helps calls between packages resolve;
            // the source comparison stands without it.
            Self.logger.error(
                "Could not list Go modules on \(side.identity.value, privacy: .public); comparing without import paths, and with no file outside every module: \(String(describing: error), privacy: .private)"
            )
            return GoPackages()
        }
        // Keyed by bytes: a go.mod in a folder spelled one way declares nothing for one spelled another way.
        var modules: [HistoryFlowGoModules.ExactPath: String?] = [:]
        func module(declaredBy manifest: String) async throws -> String? {
            if let known = modules[.init(manifest)] {
                return known
            }
            try Task.checkCancellation()
            let module = try await goModuleName(at: manifest, side: side, in: repositoryURL, limits: limits)
            modules[.init(manifest)] = module
            return module
        }
        var packages = GoPackages()
        for path in goPaths {
            let owners = HistoryFlowGoModules.possibleOwners(
                of: path, present: manifests.present, undetermined: manifests.undetermined
            )
            switch owners.first {
            case let .present(manifest)?:
                if let module = try await module(declaredBy: manifest) {
                    packages.importPaths[.init(path)] = HistoryFlowGoModules.importPath(of: path, manifest: manifest, module: module)
                } else {
                    packages.unknownModules[.init(path)] = [manifest]
                }
            case let .undetermined(manifest)?:
                // That go.mod may own the file, so neither a go.mod farther up nor GOPATH matching names its package.
                // Each go.mod farther up to the nearest present one may own it too, so coverage any of them would give
                // it may be its own, and no other file takes that: the path the nearest present one gives it, when
                // GitX can read that one's module, and otherwise a path that ends with its path below one of them.
                var mayOwn = [manifest]
                for owner in forCoverage ? owners.dropFirst() : [] {
                    switch owner {
                    case let .present(above):
                        if let module = try await module(declaredBy: above) {
                            packages.alternativeImportPaths[.init(path)] = HistoryFlowGoModules.importPath(
                                of: path, manifest: above, module: module
                            )
                        } else {
                            mayOwn.append(above)
                        }
                    case let .undetermined(above):
                        mayOwn.append(above)
                    }
                }
                packages.unknownModules[.init(path)] = mayOwn
                Self.logger.debug(
                    "The module of \(path, privacy: .private) is unknown: whether \(manifest, privacy: .private) exists could not be checked; \(mayOwn.count) go.mod files whose module GitX cannot read may own it"
                )
            case nil:
                packages.outsideModules.insert(.init(path))
            }
        }
        Self.logger.info(
            "Found Go import paths for \(packages.importPaths.count) of \(goPaths.count) Go files on \(side.identity.value, privacy: .public); \(packages.outsideModules.count) are outside every module, and \(packages.unknownModules.count) are in a module GitX could not name"
        )
        return packages
    }

    /// Which of `candidates` are go.mod files on `side`, and which might be. A folder named go.mod is never one, nor
    /// is a submodule, which a checkout makes a folder. In the working tree a go.mod is what its path leads to, so a
    /// symbolic link to a file is one, and a link that loops is none. On a commit or the index Git stores a link as
    /// the text of its target, which a checkout may or may not lead to a go.mod, so a link named go.mod might be one,
    /// and its files' module is unknown.
    private func presentManifests(among candidates: [String], side: Side, in repositoryURL: URL) async throws -> ManifestPresence {
        if side == .workingTree {
            var manifests = ManifestPresence()
            for (index, candidate) in candidates.enumerated() {
                if index.isMultiple(of: 1024) {
                    try Task.checkCancellation()
                }
                switch Self.workingTreeManifest(at: repositoryURL.appendingPathComponent(candidate, isDirectory: false)) {
                case .some(true): manifests.present.insert(.init(candidate))
                case .some(false): break
                case .none: manifests.undetermined.insert(.init(candidate))
                }
            }
            if !manifests.undetermined.isEmpty {
                Self.logger.notice(
                    "Could not tell whether \(manifests.undetermined.count) folders of the working tree hold a go.mod"
                )
            }
            return manifests
        }
        // Every changed file's folders can name hundreds of thousands of
        // bytes of candidates, past what one command line may hold. `ls-tree`
        // lists a folder as itself, but `ls-files` lists every entry below
        // it, which could take a folder named go.mod past the output limit, so
        // on the index each candidate's pathspecs leave those out; they need
        // pathspec magic, which an inherited GIT_LITERAL_PATHSPECS would turn off.
        // Other inherited pathspec settings would change what both lookups
        // match: Git refuses literal pathspecs with icase or glob, and with
        // icase the index's exclusion of what lies below x/go.mod would also
        // drop X/go.mod/nested/go.mod. So the lookups clear them all, as the
        // history previews do.
        let isIndex = side == .index
        var environment = ["GIT_ICASE_PATHSPECS": "0", "GIT_GLOB_PATHSPECS": "0", "GIT_NOGLOB_PATHSPECS": "0"]
        if isIndex {
            environment["GIT_LITERAL_PATHSPECS"] = "0"
        }
        let batches = HistoryFlowGoModules.batches(
            of: candidates,
            maximumBytes: HistoryFlowGoModules.maximumArgumentBytes,
            arguments: isIndex ? HistoryFlowGoModules.exactIndexPathspecs(for:) : { [$0] }
        )
        var manifests = ManifestPresence()
        for batch in batches {
            // Both listings start each entry with its mode, and end it with a tab and its path.
            let arguments: [String]
            if case let .object(id) = side {
                arguments = Self.exactPathOptions + ["--literal-pathspecs", "ls-tree", "-z", id, "--"] + batch
            } else {
                arguments = Self.exactPathOptions + ["ls-files", "-z", "--stage", "--"] + batch
            }
            let listing = try await runGit(
                arguments,
                in: repositoryURL,
                context: "Go module list",
                maximumOutputBytes: Self.maximumNameStatusOutputBytes,
                environment: environment
            )
            for entry in listing.split(separator: 0) {
                switch Self.manifestEntry(entry) {
                case let .file(path)?: manifests.present.insert(.init(path))
                case let .link(path)?: manifests.undetermined.insert(.init(path))
                case nil: break
                }
            }
        }
        Self.logger.info(
            "Listed \(manifests.present.count) go.mod files on \(side.identity.value, privacy: .public) in \(batches.count) batches, and \(manifests.undetermined.count) symbolic links named go.mod, whose module is unknown"
        )
        return manifests
    }

    /// Whether a working tree go.mod is at `url`: true for a regular file; false when nothing or a folder is
    /// there, or a symbolic link that loops, as the Go command, which follows links and moves on to the folder above
    /// whenever it cannot stat a go.mod, finds none there; and nil for anything else, such as a path GitX is not
    /// allowed to check, which the tools that wrote a coverage file may have been.
    private static func workingTreeManifest(at url: URL) -> Bool? {
        var status = stat()
        guard stat(url.path, &status) == 0 else {
            let code = errno
            return code == ENOENT || code == ENOTDIR || code == ELOOP ? false : nil
        }
        switch status.st_mode & S_IFMT {
        case S_IFREG: return true
        case S_IFDIR: return false
        default: return nil
        }
    }

    /// A go.mod Git lists on a commit or the index.
    private enum ManifestEntry: Equatable {
        /// A regular file, whose text declares the module.
        case file(String)
        /// A symbolic link, which Git stores as the text of its target.
        case link(String)
    }

    /// The go.mod an `ls-tree -z` entry, `<mode> <type> <object>\t<path>`,
    /// or an `ls-files -z --stage` entry, `<mode> <object> <stage>\t<path>`,
    /// names by its mode, or nil for a folder or a submodule, which is none.
    private static func manifestEntry(_ entry: Data.SubSequence) -> ManifestEntry? {
        guard let line = String(bytes: entry, encoding: .utf8),
              let tab = line.firstIndex(of: "\t"),
              let mode = line[..<tab].split(separator: " ").first
        else { return nil }
        let path = String(line[line.index(after: tab)...])
        if mode == "120000" {
            return .link(path)
        }
        return mode.hasPrefix("100") ? .file(path) : nil
    }

    /// The module a go.mod on `side` declares, or nil when it declares
    /// none, cannot be read or is larger than a source file may be.
    private func goModuleName(
        at manifest: String,
        side: Side,
        in repositoryURL: URL,
        limits: AnalysisLimits
    ) async throws -> String? {
        let text: Data
        do {
            if let object = side.objectName(for: manifest) {
                text = try await runGit(
                    Self.exactPathOptions + ["cat-file", "blob", object],
                    in: repositoryURL,
                    context: "Go module \(manifest)",
                    maximumOutputBytes: limits.maximumBlobBytes
                )
            } else {
                // The Go command follows a go.mod that is a symbolic link, as `presentManifests` does when it finds
                // one, so its module is read from the file the link names. On the other sides `presentManifests`
                // finds such a link undetermined, so its text is never read as a go.mod.
                text = try Self.regularFileRead(
                    at: repositoryURL.appendingPathComponent(manifest, isDirectory: false),
                    path: manifest,
                    limit: limits.maximumBlobBytes,
                    followsLinks: true
                ).data
            }
        } catch HistoryFlowRevisionProviderError.outputLimitExceeded, GitRevisionProviderError.blobLimitExceeded {
            Self.logger.notice("Skipped \(manifest, privacy: .private): larger than the Flow blob limit")
            return nil
        } catch let error where !(error is CancellationError) {
            // A partial clone may list a go.mod whose blob it cannot fetch;
            // its packages then have no import path, as without a module.
            Self.logger.error(
                "Could not read \(manifest, privacy: .private) on \(side.identity.value, privacy: .public); its files get no import path: \(String(describing: error), privacy: .private)"
            )
            return nil
        }
        return String(data: text, encoding: .utf8).flatMap(HistoryFlowGoModules.moduleName(in:))
    }

    private func snapshot(
        path: String,
        side: Side,
        goPackageImportPath: String?,
        in repositoryURL: URL,
        limits: AnalysisLimits
    ) async throws -> SourceSnapshot {
        try await readSnapshot(
            path: path, side: side, goPackageImportPath: goPackageImportPath, in: repositoryURL, limits: limits
        ).snapshot
    }

    /// `snapshot(path:side:goPackageImportPath:in:limits:)`, with the modification times the descriptor that read
    /// a regular working tree file reported. An object or a symbolic link has none.
    private func readSnapshot(
        path: String,
        side: Side,
        goPackageImportPath: String?,
        in repositoryURL: URL,
        limits: AnalysisLimits
    ) async throws -> (snapshot: SourceSnapshot, times: WorkingTreeFileTimes?) {
        // HistoryFlowChangeSet only keeps analyzable sides; failing softly here
        // keeps a future filter change from becoming a trap.
        guard let language = SourceLanguage(path: path) else {
            throw HistoryFlowRevisionProviderError.unsupportedSourcePath(path)
        }
        let data: Data
        var times: WorkingTreeFileTimes?
        if let object = side.objectName(for: path) {
            data = try await blob(object, path: path, in: repositoryURL, limits: limits)
        } else {
            (data, times) = try Self.workingTreeRead(path: path, in: repositoryURL, limit: limits.maximumBlobBytes)
        }
        let source = try lfsSource(data, path: path, in: repositoryURL, limits: limits)
        guard let text = String(data: source, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: path)
        }
        let snapshot = SourceSnapshot(
            path: path, revision: side.identity, language: language, text: text,
            goPackageImportPath: goPackageImportPath
        )
        return (snapshot, times)
    }

    private func blob(_ object: String, path: String, in repositoryURL: URL, limits: AnalysisLimits) async throws -> Data {
        let sizeData = try await runGit(
            Self.exactPathOptions + ["cat-file", "-s", object],
            in: repositoryURL,
            context: "blob size for \(path)",
            maximumOutputBytes: Self.maximumRevisionOutputBytes
        )
        guard let sizeText = String(data: sizeData, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: "blob size for \(path)")
        }
        let trimmedSize = sizeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let blobSize = Int(trimmedSize), blobSize >= 0 else {
            throw HistoryFlowRevisionProviderError.invalidBlobSize(path: path, value: trimmedSize)
        }
        guard blobSize <= limits.maximumBlobBytes else {
            Self.logger.error(
                "Refused \(path, privacy: .private) at \(blobSize) bytes; Flow limit is \(limits.maximumBlobBytes)"
            )
            throw GitRevisionProviderError.blobLimitExceeded(
                path: path,
                limit: limits.maximumBlobBytes,
                actual: blobSize
            )
        }
        do {
            // `cat-file` takes one object name. `show` parses revisions, so it would read `<commit>:New..swift` as the
            // range from the folder `New` to a branch `swift`, when both exist.
            return try await runGit(
                Self.exactPathOptions + ["cat-file", "blob", object],
                in: repositoryURL,
                context: "blob \(path)",
                maximumOutputBytes: limits.maximumBlobBytes
            )
        } catch HistoryFlowRevisionProviderError.outputLimitExceeded {
            throw GitRevisionProviderError.blobLimitExceeded(
                path: path,
                limit: limits.maximumBlobBytes,
                actual: max(blobSize, limits.maximumBlobBytes + 1)
            )
        }
    }

    /// A working tree file as it is on disk, as FlowDelta's own reader reads it: no clean filter or end-of-line
    /// conversion, and a symbolic link as its target path, which is what Git stores for it. The file opened is
    /// checked to be a regular file within the limit, and at most one byte past the limit is read, in case it grew.
    /// The bytes of the working tree file at `path`, with the modification times of a regular file as the
    /// descriptor that read it reported them. A symbolic link's text has none.
    private static func workingTreeRead(
        path: String,
        in repositoryURL: URL,
        limit: Int
    ) throws -> (data: Data, times: WorkingTreeFileTimes?) {
        let url = repositoryURL.appendingPathComponent(path, isDirectory: false)
        let data: Data
        var times: WorkingTreeFileTimes?
        do {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                data = try Data(FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8)
            } else {
                (data, times) = try regularFileRead(at: url, path: path, limit: limit)
            }
        } catch let error as GitRevisionProviderError {
            throw error
        } catch {
            throw GitRevisionProviderError.workingTreeFileUnreadable(path: path, reason: error.localizedDescription)
        }
        try checkSize(data.count, path: path, limit: limit)
        return (data, times)
    }

    /// The bytes of the regular file at `url`, at most `limit`, and its modification time before and after they
    /// were read. It is opened without waiting for a writer, and without following a link unless
    /// `followsLinks`, so a path replaced since Git listed it fails rather than blocks, and the file opened is the
    /// one checked. The times come from the same descriptor, so they describe the bytes even if the path is
    /// replaced or removed meanwhile.
    private static func regularFileRead(
        at url: URL,
        path: String,
        limit: Int,
        followsLinks: Bool = false
    ) throws -> (data: Data, times: WorkingTreeFileTimes) {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followsLinks ? 0 : O_NOFOLLOW))
        guard descriptor >= 0 else {
            throw GitRevisionProviderError.workingTreeFileUnreadable(path: path, reason: String(cString: strerror(errno)))
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw GitRevisionProviderError.workingTreeFileUnreadable(path: path, reason: String(cString: strerror(errno)))
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw GitRevisionProviderError.workingTreeFileUnreadable(path: path, reason: "Expected a regular file or symbolic link.")
        }
        try checkSize(Int(status.st_size), path: path, limit: limit)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        // A file that grew while it was read is checked by what was read.
        try checkSize(data.count, path: path, limit: limit)
        #if DEBUG
            afterFileBytesReadForTesting.withLock { $0 }?(url)
        #endif
        var after = stat()
        // The handle owns the descriptor, so it must outlive this last use.
        guard withExtendedLifetime(handle, { fstat(descriptor, &after) }) == 0 else {
            throw GitRevisionProviderError.workingTreeFileUnreadable(path: path, reason: String(cString: strerror(errno)))
        }
        return (data, WorkingTreeFileTimes(beforeRead: FileTime(status.st_mtimespec), afterRead: FileTime(after.st_mtimespec)))
    }

    /// The bytes of the coverage file at `url`, at most `limit`, and when it was written: the modification time
    /// the descriptor that read it reported, or nil when that time changed while it was read. A symbolic link, such
    /// as one naming a build's latest tracefile, reads the file it names and gives that file's time, so the bytes
    /// and their time are always one file's.
    static func readCoverageFile(at url: URL, limit: Int) throws -> (data: Data, writtenAt: Date?) {
        let name = url.lastPathComponent
        let read: (data: Data, times: WorkingTreeFileTimes)
        do {
            read = try regularFileRead(at: url, path: name, limit: limit, followsLinks: true)
        } catch GitRevisionProviderError.blobLimitExceeded {
            throw HistoryFlowCoverageLoadError(fileName: name, reason: "It is larger than \(limit / (1024 * 1024)) MB.")
        } catch let GitRevisionProviderError.workingTreeFileUnreadable(_, reason) {
            throw HistoryFlowCoverageLoadError(fileName: name, reason: reason)
        } catch {
            throw HistoryFlowCoverageLoadError(fileName: name, reason: error.localizedDescription)
        }
        // The times compare as `stat` gave them: as `Date`s, two that differ by less than a `Date` holds are one.
        guard read.times.beforeRead == read.times.afterRead else {
            logger.notice("Coverage file \(url.path, privacy: .private) changed while it was read; its write time is unknown")
            return (read.data, nil)
        }
        return (read.data, read.times.beforeRead.date)
    }

    private static func checkSize(_ size: Int, path: String, limit: Int) throws {
        guard size <= limit else {
            logger.error("Refused \(path, privacy: .private) at \(size) bytes; Flow limit is \(limit)")
            throw GitRevisionProviderError.blobLimitExceeded(path: path, limit: limit, actual: size)
        }
    }

    /// The source a blob stands for: itself, or its stored Git LFS object within the blob limit.
    private func lfsSource(_ data: Data, path: String, in repositoryURL: URL, limits: AnalysisLimits) throws -> Data {
        guard data.count < LFSPointer.maximumSize, LFSPointer.parse(data) != nil else { return data }
        let inspector = LFSPointerInspector(
            executablePath: gitExecutableURL.path,
            gitDirectoryPath: nil,
            workingDirectoryPath: repositoryURL.path
        )
        switch inspector.resolve(data, path: path, maximumObjectBytes: Int64(limits.maximumBlobBytes)) {
        case .ordinary:
            return data
        case let .stored(_, url):
            Self.logger.info("Analyzing the stored Git LFS object for \(path, privacy: .private)")
            return try Data(contentsOf: url)
        case let .pointer(pointer, .tooLargeToPreview):
            throw HistoryFlowRevisionProviderError.lfsObjectExceedsBlobLimit(path: path, limit: limits.maximumBlobBytes, size: pointer.size)
        case .pointer:
            throw HistoryFlowRevisionProviderError.lfsObjectNotDownloaded(path)
        }
    }

    /// Runs one git command, terminating it if the surrounding task is cancelled. Any exit status outside
    /// `acceptedStatuses` is a failure.
    private func runGit(
        _ arguments: [String],
        in repositoryURL: URL,
        context: String,
        maximumOutputBytes: Int,
        acceptedStatuses: Set<Int32> = [0],
        environment: [String: String] = [:]
    ) async throws -> Data {
        try Task.checkCancellation()
        let run = HistoryFlowGitProcessRun(
            executableURL: gitExecutableURL,
            arguments: ["-C", repositoryURL.path] + arguments,
            extraEnvironment: environment,
            maximumOutputBytes: maximumOutputBytes,
            maximumErrorOutputBytes: Self.maximumErrorOutputBytes
        )
        let result = try await withTaskCancellationHandler {
            try await run.result()
        } onCancel: {
            run.cancel()
        }
        // A terminated process reports a signal status; report the cancellation
        // instead of a misleading git failure.
        try Task.checkCancellation()
        guard !result.didExceedErrorOutputLimit else {
            Self.logger.error(
                "Terminated git after error output for \(context, privacy: .private) exceeded \(Self.maximumErrorOutputBytes) bytes"
            )
            throw HistoryFlowRevisionProviderError.errorOutputLimitExceeded(
                context: context,
                limit: Self.maximumErrorOutputBytes
            )
        }
        guard !result.didExceedOutputLimit else {
            Self.logger.error(
                "Terminated git after \(context, privacy: .private) exceeded \(maximumOutputBytes) bytes"
            )
            throw HistoryFlowRevisionProviderError.outputLimitExceeded(
                context: context,
                limit: maximumOutputBytes
            )
        }
        if let signal = result.terminationSignal {
            // A signal number can equal an accepted status, such as SIGHUP and the 1 of a differing --no-index diff.
            Self.logger.error("Git was terminated by signal \(signal) for \(context, privacy: .private)")
            throw GitRevisionProviderError.gitFailed(
                arguments: arguments,
                status: result.status,
                message: "Git was terminated by signal \(signal)."
            )
        }
        guard acceptedStatuses.contains(result.status) else {
            throw GitRevisionProviderError.gitFailed(
                arguments: arguments,
                status: result.status,
                message: String(data: result.error, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown error"
            )
        }
        return result.output
    }
}

#if DEBUG
    // swift6-safety-justification: The mutex protects the only mutable task reference shared with cancellation callers.
    @objc(PBHistoryFlowRevisionProviderTestOperation)
    final nonisolated class HistoryFlowRevisionProviderTestOperation: NSObject, @unchecked Sendable {
        private let task = Mutex<Task<Void, Never>?>(nil)

        fileprivate func install(_ task: Task<Void, Never>) {
            self.task.withLock { $0 = task }
        }

        @objc func cancel() {
            task.withLock { $0?.cancel() }
        }
    }

    @objc(PBHistoryFlowRevisionProviderTestHarness)
    // swiftlint:disable:next unused_declaration -- Objective-C XCTest reaches this DEBUG-only bridge by runtime name.
    final nonisolated class HistoryFlowRevisionProviderTestHarness: NSObject {
        @objc(unsupportedPathDescription:)
        // swiftlint:disable:next unused_declaration -- The DEBUG-only XCTest bridge exercises this error boundary.
        static func unsupportedPathDescription(_ path: String) -> String {
            HistoryFlowRevisionProviderError.unsupportedSourcePath(path).description
        }

        @objc(
            compareRepositoryAtURL:gitExecutableURL:base:target:maximumChangedFiles:maximumBlobBytes:completionHandler:
        )
        // swiftlint:disable:next unused_declaration -- The manual XCTest compatibility declaration invokes this selector.
        static func compare(
            repositoryURL: URL,
            gitExecutableURL: URL,
            base: String,
            target: String,
            maximumChangedFiles: Int,
            maximumBlobBytes: Int,
            completionHandler: @escaping @Sendable (Data?, String?) -> Void
        ) -> HistoryFlowRevisionProviderTestOperation {
            let operation = HistoryFlowRevisionProviderTestOperation()
            let task = Task.detached {
                do {
                    let comparison = try await HistoryFlowRevisionProvider(gitExecutableURL: gitExecutableURL)
                        .comparison(
                            repositoryURL: repositoryURL,
                            base: base,
                            target: target,
                            limits: AnalysisLimits(
                                maximumChangedFiles: maximumChangedFiles,
                                maximumBlobBytes: maximumBlobBytes
                            )
                        )
                    let data = try JSONEncoder().encode(comparison)
                    completionHandler(data, nil)
                } catch {
                    completionHandler(nil, String(describing: error))
                }
            }
            operation.install(task)
            return operation
        }

        /// Compares endpoints named "INDEX", "WORKTREE" or "HEAD", or else a commit, returning the comparison as
        /// JSON and each diagnostic as "path: message".
        @objc(
            compareRepositoryAtURL:gitExecutableURL:baseEndpoint:targetEndpoint:maximumChangedFiles:maximumBlobBytes:completionHandler:
        )
        // swiftlint:disable:next unused_declaration -- The manual XCTest compatibility declaration invokes this selector.
        static func compare(
            repositoryURL: URL,
            gitExecutableURL: URL,
            baseEndpoint: String,
            targetEndpoint: String,
            maximumChangedFiles: Int,
            maximumBlobBytes: Int,
            completionHandler: @escaping @Sendable (Data?, [String], String?) -> Void
        ) -> HistoryFlowRevisionProviderTestOperation {
            func endpoint(_ name: String) -> HistoryFlowEndpoint {
                switch name {
                case "INDEX": .index
                case "WORKTREE": .workingTree
                case "HEAD": .head
                default: .commit(name)
                }
            }
            let operation = HistoryFlowRevisionProviderTestOperation()
            let task = Task.detached {
                do {
                    let loaded = try await HistoryFlowRevisionProvider(gitExecutableURL: gitExecutableURL).load(
                        repositoryURL: repositoryURL,
                        base: endpoint(baseEndpoint),
                        target: endpoint(targetEndpoint),
                        limits: AnalysisLimits(maximumChangedFiles: maximumChangedFiles, maximumBlobBytes: maximumBlobBytes)
                    )
                    let data = try JSONEncoder().encode(loaded.comparison)
                    completionHandler(data, loaded.diagnostics.map { "\($0.path ?? ""): \($0.message)" }, nil)
                } catch {
                    completionHandler(nil, [], String(describing: error))
                }
            }
            operation.install(task)
            return operation
        }

        @objc(headCommitInRepositoryAtURL:gitExecutableURL:completionHandler:)
        // swiftlint:disable:next unused_declaration -- The manual XCTest compatibility declaration invokes this selector.
        static func headCommit(
            repositoryURL: URL,
            gitExecutableURL: URL,
            completionHandler: @escaping @Sendable (String?, String?) -> Void
        ) {
            Task.detached {
                do {
                    let head = try await HistoryFlowRevisionProvider(gitExecutableURL: gitExecutableURL).headCommit(in: repositoryURL)
                    completionHandler(head, nil)
                } catch {
                    completionHandler(nil, String(describing: error))
                }
            }
        }

        @objc(cancelledBeforeLaunchWithGitExecutableURL:completionHandler:)
        // swiftlint:disable:next unused_declaration -- The test-only compatibility header reaches this selector.
        static func cancelledBeforeLaunch(
            gitExecutableURL: URL,
            completionHandler: @escaping @Sendable (String?) -> Void
        ) -> HistoryFlowRevisionProviderTestOperation {
            let operation = HistoryFlowRevisionProviderTestOperation()
            let run = HistoryFlowGitProcessRun(
                executableURL: gitExecutableURL,
                arguments: [],
                maximumOutputBytes: 0,
                maximumErrorOutputBytes: 0
            )
            run.cancel()
            let task = Task.detached {
                do {
                    _ = try await run.result()
                    completionHandler(nil)
                } catch {
                    completionHandler(String(describing: error))
                }
            }
            operation.install(task)
            return operation
        }

        @objc(drainPipeWithFileDescriptor:)
        // swiftlint:disable:next unused_declaration -- The test-only compatibility header reaches this selector.
        static func drainPipe(fileDescriptor: Int32) -> [String: Any] {
            drainPipe(fileDescriptor: fileDescriptor, injectedPollError: nil)
        }

        @objc(drainPipeWithFileDescriptor:pollError:)
        // swiftlint:disable:next unused_declaration -- The test-only compatibility header reaches this selector.
        static func drainPipe(fileDescriptor: Int32, pollError: Int32) -> [String: Any] {
            drainPipe(fileDescriptor: fileDescriptor, injectedPollError: pollError)
        }

        private static func drainPipe(fileDescriptor: Int32, injectedPollError: Int32?) -> [String: Any] {
            let stopCount = Mutex(0)
            let handle = FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: false)
            let reader: HistoryFlowBoundedPipeReader
            if let injectedPollError {
                reader = HistoryFlowBoundedPipeReader(testingFileHandle: handle, pollError: injectedPollError,
                                                      stopProcess: { stopCount.withLock { $0 += 1 } })
            } else {
                reader = HistoryFlowBoundedPipeReader(fileHandle: handle, maximumBytes: 1024,
                                                      shouldStop: { false }, stopProcess: { stopCount.withLock { $0 += 1 } })
            }
            reader.drain()
            return [
                "data": reader.data,
                "didExceedLimit": reader.didExceedLimit,
                "stopCount": stopCount.withLock { $0 },
                "failure": reader.failure.map { HistoryFlowRevisionProviderError.readFailed(reason: $0).description } ?? "",
            ]
        }
    }
#endif

/// Coverage bound to a working tree: each described file's records under its repository-relative path, and the
/// text each had when the coverage was loaded.
nonisolated struct HistoryFlowBoundCoverage: Sendable {
    let files: [String: FileCoverage]
    let binding: HistoryFlowCoverageBinding
}

/// One git invocation whose process group remains owned until its pipes drain.
/// Blocking I/O runs on dispatch queues, outside Swift's cooperative pool.
private final nonisolated class HistoryFlowGitProcessRun: Sendable {
    struct Outcome: Sendable {
        let output: Data
        let error: Data
        let status: Int32
        /// The signal that terminated git, or nil when it exited.
        let terminationSignal: Int32?
        let didExceedOutputLimit: Bool
        let didExceedErrorOutputLimit: Bool
    }

    private struct State {
        var isCancelled = false
        var shouldStopReading = false
        var hasLaunched = false
    }

    private struct Exit: Sendable {
        let rawStatus: Int32
        let error: NSError?

        var status: Int32 {
            terminationSignal ?? (rawStatus >> 8) & 0xFF
        }

        var terminationSignal: Int32? {
            let signal = rawStatus & 0x7F
            return signal == 0 ? nil : signal
        }
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "FlowGitProcess")
    private let executableURL: URL
    private let arguments: [String]
    private let extraEnvironment: [String: String]
    private let maximumOutputBytes: Int
    private let maximumErrorOutputBytes: Int
    private let owner = PBChildProcessOwner(queueLabel: "com.gitx.flow-git-process")
    private let state = Mutex(State())
    private let exit = Mutex<Exit?>(nil)

    init(
        executableURL: URL,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        maximumOutputBytes: Int,
        maximumErrorOutputBytes: Int
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.extraEnvironment = extraEnvironment
        self.maximumOutputBytes = max(0, maximumOutputBytes)
        self.maximumErrorOutputBytes = max(0, maximumErrorOutputBytes)
    }

    func cancel() {
        state.withLock { state in
            state.isCancelled = true
            state.shouldStopReading = true
            guard state.hasLaunched else { return }
            Self.logger.notice("Cancelling Flow git process group")
            // Readers cannot observe the stop flag until group cleanup has
            // been scheduled, so their lease release cannot race cancellation.
            owner.requestTermination(gracePeriod: 0, forceKillDelay: 0.25)
        }
    }

    private func stopForReadFailureOrLimit() {
        state.withLock { $0.shouldStopReading = true }
        Self.logger.error("Stopping Flow git process group after a pipe failure or byte limit")
        owner.requestTermination(gracePeriod: 0, forceKillDelay: 0)
    }

    private var shouldStopReading: Bool {
        state.withLock { $0.shouldStopReading } || exit.withLock { $0?.error != nil }
    }

    func result() async throws -> Outcome {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try self.runBlocking() })
            }
        }
    }

    private func runBlocking() throws -> Outcome {
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // Git lets GIT_DIFF_OPTS override -U0, which would add context lines
        // that the source gutter reads as changed.
        environment["GIT_DIFF_OPTS"] = nil
        environment.merge(extraEnvironment) { _, extra in extra }
        let output = Pipe()
        let error = Pipe()
        var writeEndsAreClosed = false
        defer {
            try? output.fileHandleForReading.close()
            try? error.fileHandleForReading.close()
            if !writeEndsAreClosed {
                try? output.fileHandleForWriting.close()
                try? error.fileHandleForWriting.close()
            }
        }
        let exited = DispatchGroup()
        try state.withLock { state in
            guard !state.isCancelled else { throw CancellationError() }
            exited.enter()
            do {
                try owner.launch(
                    configuration: PBChildProcessConfiguration(
                        launchPath: executableURL.path,
                        arguments: arguments,
                        environment: environment,
                        workingDirectory: nil,
                        standardInputFileDescriptor: nil,
                        standardOutputFileDescriptor: output.fileHandleForWriting.fileDescriptor,
                        standardErrorFileDescriptor: error.fileHandleForWriting.fileDescriptor
                    ),
                    retainLeaderUntilReleased: true
                ) { rawStatus, supervisionError in
                    self.exit.withLock { $0 = Exit(rawStatus: rawStatus, error: supervisionError) }
                    exited.leave()
                }
            } catch {
                exited.leave()
                throw HistoryFlowRevisionProviderError.launchFailed(
                    executable: executableURL.path,
                    reason: error.localizedDescription
                )
            }
            state.hasLaunched = true
        }
        // Only the spawned group may keep the write ends open. Keeping a parent
        // write end would prevent EOF even after every child has exited.
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForWriting.close()
        writeEndsAreClosed = true
        let outputReader = HistoryFlowBoundedPipeReader(
            fileHandle: output.fileHandleForReading,
            maximumBytes: maximumOutputBytes,
            shouldStop: { self.shouldStopReading },
            stopProcess: { self.stopForReadFailureOrLimit() }
        )
        let errorReader = HistoryFlowBoundedPipeReader(
            fileHandle: error.fileHandleForReading,
            maximumBytes: maximumErrorOutputBytes,
            shouldStop: { self.shouldStopReading },
            stopProcess: { self.stopForReadFailureOrLimit() }
        )
        let readers = [outputReader, errorReader]
        let drained = DispatchGroup()
        for reader in readers {
            drained.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { drained.leave() }
                reader.drain()
            }
        }
        drained.wait()
        owner.releaseLeaderRetention()
        exited.wait()
        // Keep the read endpoints open through termination, even when readers
        // stop early, so SIGTERM handlers can finish without receiving SIGPIPE.
        state.withLock { $0.hasLaunched = false }
        guard !state.withLock({ $0.isCancelled }) else { throw CancellationError() }
        guard let completion = exit.withLock({ $0 }) else {
            throw HistoryFlowRevisionProviderError.readFailed(reason: "Git process completion was missing.")
        }
        if let supervisionError = completion.error {
            throw HistoryFlowRevisionProviderError.readFailed(reason: supervisionError.localizedDescription)
        }
        if let failure = readers.compactMap(\.failure).first {
            throw HistoryFlowRevisionProviderError.readFailed(reason: failure)
        }
        Self.logger.debug(
            "Flow git finished status=\(completion.status) stdout=\(outputReader.data.count) stderr=\(errorReader.data.count)"
        )
        return Outcome(
            output: outputReader.data,
            error: errorReader.data,
            status: completion.status,
            terminationSignal: completion.terminationSignal,
            didExceedOutputLimit: outputReader.didExceedLimit,
            didExceedErrorOutputLimit: errorReader.didExceedLimit
        )
    }
}

/// Drains stdout and stderr concurrently without unbounded allocation. A normal
/// process exit still drains through EOF; only cancellation or failure stops early.
private final nonisolated class HistoryFlowBoundedPipeReader: Sendable {
    private struct State {
        var data = Data()
        var didExceedLimit = false
        var failure: String?
    }

    private let fileHandle: FileHandle
    private let maximumBytes: Int
    private let shouldStop: @Sendable () -> Bool
    private let stopProcess: @Sendable () -> Void
    private let state = Mutex(State())
    #if DEBUG
        private let pollErrorForTesting: Int32?

        init(testingFileHandle: FileHandle, pollError: Int32, stopProcess: @escaping @Sendable () -> Void) {
            fileHandle = testingFileHandle
            maximumBytes = 1024
            shouldStop = { false }
            self.stopProcess = stopProcess
            pollErrorForTesting = pollError
        }
    #endif

    init(
        fileHandle: FileHandle,
        maximumBytes: Int,
        shouldStop: @escaping @Sendable () -> Bool,
        stopProcess: @escaping @Sendable () -> Void
    ) {
        self.fileHandle = fileHandle
        self.maximumBytes = max(0, maximumBytes)
        self.shouldStop = shouldStop
        self.stopProcess = stopProcess
        #if DEBUG
            pollErrorForTesting = nil
        #endif
    }

    var data: Data {
        state.withLock { $0.data }
    }

    var didExceedLimit: Bool {
        state.withLock { $0.didExceedLimit }
    }

    var failure: String? {
        state.withLock { $0.failure }
    }

    func drain() {
        let descriptor = fileHandle.fileDescriptor
        let existingFlags = fcntl(descriptor, F_GETFL)
        guard existingFlags >= 0, fcntl(descriptor, F_SETFL, existingFlags | O_NONBLOCK) >= 0 else {
            recordFailure(errno)
            return
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !shouldStop() {
            let byteCount = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if byteCount > 0 {
                let exceededNow = state.withLock { state in
                    let remaining = max(0, maximumBytes - state.data.count)
                    state.data.append(contentsOf: buffer.prefix(byteCount).prefix(remaining))
                    guard byteCount > remaining else { return false }
                    state.didExceedLimit = true
                    return true
                }
                if exceededNow {
                    stopProcess()
                    return
                }
                continue
            }
            if byteCount == 0 {
                return
            }
            let readError = errno
            if readError == EINTR {
                continue
            }
            if readError == EAGAIN || readError == EWOULDBLOCK {
                var descriptor = pollfd(
                    fd: descriptor,
                    events: Int16(POLLIN | POLLHUP | POLLERR),
                    revents: 0
                )
                #if DEBUG
                    let result: Int32
                    if let pollErrorForTesting {
                        errno = pollErrorForTesting
                        result = -1
                    } else {
                        result = poll(&descriptor, 1, 100)
                    }
                #else
                    let result = poll(&descriptor, 1, 100)
                #endif
                if result >= 0 || errno == EINTR {
                    continue
                }
                recordFailure(errno)
            } else {
                recordFailure(readError)
            }
            return
        }
    }

    private func recordFailure(_ errorCode: Int32) {
        state.withLock { $0.failure = String(cString: strerror(errorCode)) }
        stopProcess()
    }
}
