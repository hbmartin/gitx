import Darwin
import ForgeKit
import Foundation
import GitXCore
import OSLog // swiftlint:disable:this unused_import
import Synchronization

private nonisolated enum RepositoryPullRequestDiffCommandOptions {
    static var arguments: [String] {
        DiffCommandOptions.arguments.filter { $0 != "--ignore-all-space" }
    }
}

nonisolated struct RepositoryLocalPullRequestDiff: Equatable, Sendable {
    let title: String
    let patch: String
    let cacheIdentifier: String
}

nonisolated protocol RepositoryPullRequestChangesProviding: Sendable {
    func changes(
        repository: ForgeRepositoryIdentity,
        base: ForgeBranchReference,
        head: ForgeBranchReference
    ) async throws -> RepositoryLocalPullRequestDiff
}

/// The repository object is confined to this serial operation queue, matching the
/// existing History and staging diff producers. Only immutable Forge values cross it.
// swift6-safety-justification: every repository access is serialized by `queue` and results are Sendable values.
private final nonisolated class RepositoryPullRequestDiffWorker: @unchecked Sendable {
    private let repository: PBGitRepository
    private let queue = OperationQueue()

    init(repository: PBGitRepository) {
        self.repository = repository
        queue.name = "com.gitx.gitx.pull-request-local-diff"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
    }

    func changes(
        repository forgeRepository: ForgeRepositoryIdentity,
        base: ForgeBranchReference,
        head: ForgeBranchReference
    ) async throws -> RepositoryLocalPullRequestDiff {
        guard forgeRepository == base.repository,
              forgeRepository.forge == head.repository.forge
        else {
            throw ForgePullRequestWorkflowError.mismatchedRepository
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.addOperation { [self] in
                do {
                    let mergeBase = try self.repository.outputOfTask(withArguments: [
                        "merge-base", base.commit.value, head.commit.value,
                    ]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !mergeBase.isEmpty else {
                        throw RepositoryPullRequestServiceError.localDiffUnavailable
                    }
                    var arguments = ["diff"]
                    arguments.append(contentsOf: RepositoryPullRequestDiffCommandOptions.arguments)
                    arguments.append(contentsOf: [
                        "--find-renames", "--no-ext-diff", mergeBase, head.commit.value,
                    ])
                    let patch = try self.repository.outputOfTask(withArguments: arguments)
                    continuation.resume(returning: RepositoryLocalPullRequestDiff(
                        title: "Changes from \(base.name.value) to \(head.name.value)",
                        patch: patch,
                        cacheIdentifier: "pr-local-\(mergeBase)-\(head.commit.value)"
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

nonisolated struct RepositoryLocalPullRequestChangesProvider: RepositoryPullRequestChangesProviding {
    private let worker: RepositoryPullRequestDiffWorker

    init(repository: PBGitRepository) {
        worker = RepositoryPullRequestDiffWorker(repository: repository)
    }

    func changes(
        repository: ForgeRepositoryIdentity,
        base: ForgeBranchReference,
        head: ForgeBranchReference
    ) async throws -> RepositoryLocalPullRequestDiff {
        try await worker.changes(repository: repository, base: base, head: head)
    }
}

// MARK: - Explicit Pull Request checkout

nonisolated protocol RepositoryPullRequestGitCommandRunning: Sendable {
    @discardableResult
    func run(_ arguments: [String]) throws -> String
}

nonisolated enum RepositoryForgeProcessError: Error, Equatable, LocalizedError, Sendable {
    case launchFailed
    case commandFailed(exitCode: Int32)

    var errorDescription: String? {
        switch self {
        case .launchFailed:
            "Half Dark could not start Git for the clone operation."
        case let .commandFailed(exitCode):
            "Git could not clone the repository (exit code \(exitCode))."
        }
    }
}

/// Executes one explicit clone command without retaining or logging command
/// output, which may contain credential-helper diagnostics.
nonisolated struct RepositoryForgeProcessGitRunner: RepositoryPullRequestGitCommandRunning {
    func run(_ arguments: [String]) throws -> String {
        guard let executable = PBGitBinary.path() else {
            throw RepositoryForgeProcessError.launchFailed
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
        } catch {
            throw RepositoryForgeProcessError.launchFailed
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw RepositoryForgeProcessError.commandFailed(exitCode: process.terminationStatus)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// ObjectiveGit's task runner is used from one serial workflow executor.
// swift6-safety-justification: the command runner is invoked serially and never exposes its Objective-C repository.
final nonisolated class RepositoryPullRequestObjectiveGitRunner: RepositoryPullRequestGitCommandRunning,
    @unchecked Sendable
{
    private let repository: PBGitRepository

    init(repository: PBGitRepository) {
        self.repository = repository
    }

    func run(_ arguments: [String]) throws -> String {
        try repository.outputOfTask(withArguments: arguments)
    }
}

nonisolated struct RepositoryPullRequestCheckoutReceipt: Equatable, Sendable {
    let localBranch: ForgeRefName
    let remoteName: String
    let addedRemote: Bool
    let fetchedHead: ForgeCommitID
}

/// Builds the provider-neutral checkout plan from a serialized snapshot of the
/// current local repository immediately before the user confirms checkout.
// swift6-safety-justification: all ObjectiveGit access is confined to one serial queue.
final nonisolated class RepositoryPullRequestCheckoutPlanner: @unchecked Sendable {
    private let repository: PBGitRepository
    private let queue = OperationQueue()

    init(repository: PBGitRepository) {
        self.repository = repository
        queue.name = "com.gitx.gitx.pull-request-checkout-planning"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
    }

    func plan(for pullRequest: ForgePullRequestSummary) async throws -> ForgePullRequestCheckoutPlan {
        try await withCheckedThrowingContinuation { continuation in
            queue.addOperation { [self] in
                do {
                    let status = try self.repository.outputOfTask(withArguments: [
                        "status", "--porcelain=v2", "--untracked-files=normal",
                    ]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let workingState = ForgeLocalWorkingState(
                        stagedCount: status.isEmpty ? 0 : 1,
                        unstagedCount: 0,
                        untrackedCount: 0,
                        conflictCount: 0,
                        operationName: nil
                    )
                    let remoteNames = try self.repository.outputOfTask(withArguments: ["remote"])
                        .components(separatedBy: .newlines)
                        .filter { !$0.isEmpty }
                    let remotes = try remoteNames.compactMap { name -> ForgeGitRemote? in
                        let rawURL = try self.repository.outputOfTask(withArguments: ["remote", "get-url", name])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard let normalizedURL = Self.normalizedRemoteURL(rawURL) else { return nil }
                        let identity = try? ForgeRemoteParser.parse(rawURL).repository
                        return try ForgeGitRemote(name: name, repository: identity, fetchURL: normalizedURL)
                    }
                    let branches = try Set(self.repository.outputOfTask(withArguments: [
                        "for-each-ref", "--format=%(refname:short)", "refs/heads",
                    ]).components(separatedBy: .newlines).filter { !$0.isEmpty }.map(ForgeRefName.init))
                    guard case let .available(headValue) = pullRequest.head,
                          let head = headValue.reference
                    else {
                        throw ForgePullRequestWorkflowError.headReferenceUnavailable
                    }
                    let path = (head.repository.ownerPathComponents + [head.repository.name + ".git"])
                        .map(Self.percentEncodedPathComponent)
                        .joined(separator: "/")
                    guard let headURL = URL(string: "https://github.com/\(path)") else {
                        throw ForgePullRequestWorkflowError.invalidRemoteURL
                    }
                    try continuation.resume(returning: ForgePullRequestCheckoutPolicy.plan(
                        pullRequest: pullRequest,
                        workingState: workingState,
                        remotes: remotes,
                        existingLocalBranches: branches,
                        headRemoteURL: headURL
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func normalizedRemoteURL(_ raw: String) -> URL? {
        if let url = URL(string: raw), url.scheme != nil {
            return url
        }
        guard let separator = raw.firstIndex(of: ":"), raw[..<separator].contains("@") else { return nil }
        let authority = raw[..<separator]
        let path = raw[raw.index(after: separator)...]
        return URL(string: "ssh://\(authority)/\(path)")
    }

    private static func percentEncodedPathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(.init(charactersIn: "/"))) ?? value
    }
}

nonisolated struct RepositoryPullRequestCheckoutPreflightError: LocalizedError {
    let underlying: Error

    var errorDescription: String? {
        underlying.localizedDescription
    }
}

nonisolated struct RepositoryPullRequestCheckoutExecutor: Sendable {
    private let runner: any RepositoryPullRequestGitCommandRunning
    private let logger = Logger(subsystem: "com.gitx.gitx", category: "PullRequestCheckout")

    init(runner: any RepositoryPullRequestGitCommandRunning) {
        self.runner = runner
    }

    init(repository: PBGitRepository) {
        runner = RepositoryPullRequestObjectiveGitRunner(repository: repository)
    }

    func execute(_ plan: ForgePullRequestCheckoutPlan) throws -> RepositoryPullRequestCheckoutReceipt {
        let activity = try RepositoryLocalMutationRegistry.shared.admit()
        defer { RepositoryLocalMutationRegistry.shared.finish(activity) }
        try ensureSafeWorkingState()
        if plan.addsRemote {
            _ = try runner.run(["remote", "add", plan.remote.name, plan.remote.fetchURL.absoluteString])
            // A contributor remote added for checkout is deliberately narrow: no broad
            // wildcard fetch is retained, only the exact branch approved by the plan.
            _ = try? runner.run(["config", "--unset-all", "remote.\(plan.remote.name).fetch"])
            _ = try runner.run([
                "config", "--add", "remote.\(plan.remote.name).fetch", plan.fetchRefspec,
            ])
        }

        _ = try runner.run(["fetch", "--no-tags", plan.remote.name, plan.fetchRefspec])
        let remoteTracking = String(plan.fetchRefspec.split(separator: ":", maxSplits: 1)[1])
        let fetched = try ForgeCommitID(runner.run([
            "rev-parse", "--verify", remoteTracking,
        ]).trimmingCharacters(in: .whitespacesAndNewlines))
        guard fetched == plan.expectedHead else {
            throw RepositoryPullRequestServiceError.checkoutVerificationFailed
        }

        // Create the named branch before switching. If checkout reports a conflict,
        // the branch remains visible for the user's explicit manual resolution.
        _ = try runner.run(["branch", plan.localBranch.value, fetched.value])
        _ = try runner.run(["switch", plan.localBranch.value])
        logger.notice(
            "Checked out Pull Request using explicit remote/refspec; addedRemote=\(plan.addsRemote, privacy: .public)"
        )
        return RepositoryPullRequestCheckoutReceipt(
            localBranch: plan.localBranch,
            remoteName: plan.remote.name,
            addedRemote: plan.addsRemote,
            fetchedHead: fetched
        )
    }

    private func ensureSafeWorkingState() throws {
        let status: String
        do {
            status = try runner.run([
                "status", "--porcelain=v2", "--untracked-files=normal",
            ]).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            throw RepositoryPullRequestCheckoutPreflightError(underlying: error)
        }
        // Ask this exact repository rather than resolving a possibly relative
        // `--git-dir` against the process working directory.
        let operationRefs = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD"]
        let operationActive = operationRefs.contains { name in
            (try? runner.run(["rev-parse", "--verify", "--quiet", name])) != nil
        }
        guard status.isEmpty, !operationActive else {
            throw ForgePullRequestWorkflowError.unsafeWorkingState
        }
    }
}

// MARK: - Sync Fork local reconciliation

nonisolated struct RepositorySyncForkReceipt: Equatable, Sendable {
    let serverSummary: String
    let fetchedRemote: String
    let fetchedBranch: ForgeRefName
}

nonisolated enum RepositorySyncForkError: Error, Equatable, LocalizedError, Sendable {
    case localFetchFailed(serverSummary: String)

    var errorDescription: String? {
        switch self {
        case let .localFetchFailed(serverSummary):
            "\(serverSummary) The server-side fork sync completed, but Half Dark could not fetch the updated branch."
        }
    }
}

nonisolated struct RepositorySyncForkCoordinator: Sendable {
    private let service: any RepositoryPullRequestMutationServing
    private let runner: any RepositoryPullRequestGitCommandRunning
    private let mutations: RepositoryLocalMutationRegistry
    private let logger = Logger(subsystem: "com.gitx.gitx", category: "SyncFork")

    init(
        service: any RepositoryPullRequestMutationServing,
        runner: any RepositoryPullRequestGitCommandRunning,
        mutations: RepositoryLocalMutationRegistry = .shared
    ) {
        self.service = service
        self.runner = runner
        self.mutations = mutations
    }

    func sync(
        accountID: ForgeAccountID,
        plan: ForgeSyncForkPlan
    ) async throws -> RepositorySyncForkReceipt {
        let reservation = try mutations.reserveFetch()
        defer { mutations.releaseFetchReservation(reservation) }
        let server = try await service.syncFork(accountID: accountID, plan: plan) {
            mutations.activateFetchReservation(reservation)
        }
        do {
            let activity = try mutations.beginReservedFetch(reservation)
            defer { mutations.finish(activity) }
            try mutations.withStartedActivity(activity) {
                _ = try runner.run([
                    "fetch", "--no-tags", plan.localFetchRemoteName,
                    "+refs/heads/\(plan.branch.value):refs/remotes/\(plan.localFetchRemoteName)/\(plan.branch.value)",
                ])
            }
        } catch {
            throw RepositorySyncForkError.localFetchFailed(serverSummary: server.serverSummary)
        }
        logger.notice("Completed server-side Sync Fork and explicit local fetch")
        return RepositorySyncForkReceipt(
            serverSummary: server.serverSummary,
            fetchedRemote: plan.localFetchRemoteName,
            fetchedBranch: plan.branch
        )
    }
}

// MARK: - Owned and organization repository clone

nonisolated enum RepositoryForgeCloneError: String, LocalizedError {
    case accountRequired
    case credentialVerificationRequired
    case repositoryRequired
    case destinationRequired
    case absoluteDestinationRequired
    case unsupportedPathCharacters
    case destinationIsNotDirectory
    case destinationParentRequired
    case destinationUnavailable
    case destinationNeedsApproval
    case destinationCreationFailed
    case destinationCheckTimedOut
    case destinationCheckBusy
    case destinationCloneInProgress
    case destinationNoLongerAvailable
    case destinationFolderIsSymbolicLink
    case destinationRepositoryFolderIsSymbolicLink
    case destinationRepositoryFolderIsNotDirectory

    var errorDescription: String? {
        switch self {
        case .accountRequired: "Choose a GitHub account."
        case .credentialVerificationRequired: "Verify this account’s Credential before cloning."
        case .repositoryRequired: "Choose a repository to clone."
        case .destinationRequired: "Enter or choose a destination folder."
        case .absoluteDestinationRequired: "Enter an absolute path or choose a folder."
        case .unsupportedPathCharacters: "The path contains a line break, tab, text-direction mark, or other control character."
        case .destinationIsNotDirectory: "The destination is not a folder. Enter or choose a folder."
        case .destinationParentRequired: "The parent folder doesn’t exist or isn’t a folder. Choose an existing folder or create the parent first."
        case .destinationUnavailable: "GitX couldn’t check the destination. Check the path and your permissions."
        case .destinationNeedsApproval: "The destination folder doesn’t exist. Choose an existing folder or try Clone again to approve creating it."
        case .destinationCreationFailed: "GitX couldn’t create the destination folder. Check that its parent exists and is writable."
        case .destinationCheckTimedOut: "GitX couldn’t check the destination in time. Make sure the volume is connected, then try again."
        case .destinationCheckBusy: "Earlier destination checks are still running. Reconnect any unavailable volumes or try again later."
        case .destinationCloneInProgress: "A clone is already using this destination. Wait for it to finish or choose another folder."
        case .destinationNoLongerAvailable: "The destination folder is no longer available. Reconnect its volume or choose another folder, then clone again."
        case .destinationFolderIsSymbolicLink:
            "The destination folder became a symbolic link. Choose a different destination folder, then clone again."
        case .destinationRepositoryFolderIsSymbolicLink: "The repository folder is a symbolic link. Choose a different destination folder."
        case .destinationRepositoryFolderIsNotDirectory:
            "The destination folder already has a file with the repository’s name. Choose a different destination folder."
        }
    }

    var concernsRepositoryName: Bool {
        self == .destinationRepositoryFolderIsSymbolicLink || self == .destinationRepositoryFolderIsNotDirectory
    }

    var concernsDestination: Bool {
        switch self {
        case .accountRequired, .credentialVerificationRequired, .repositoryRequired: false
        default: true
        }
    }
}

/// The text field can validate this value without contacting a filesystem or account service.
nonisolated struct RepositoryForgeClonePath: Sendable {
    let value: String

    init(_ value: String) throws(RepositoryForgeCloneError) {
        guard !value.isEmpty else { throw .destinationRequired }
        try Self.validateCharacters(in: value)
        guard value.hasPrefix("/") || value.hasPrefix("~") else { throw .absoluteDestinationRequired }
        self.value = value
    }

    init(directoryURL: URL) throws(RepositoryForgeCloneError) {
        guard directoryURL.isFileURL else { throw .absoluteDestinationRequired }
        try self.init(directoryURL.path)
    }

    static func validateCharacters(in path: String) throws(RepositoryForgeCloneError) {
        // Bidi controls can change the displayed folder name. Joiners and other format characters remain valid.
        guard !path.unicodeScalars.contains(where: {
            switch $0.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: true
            default: $0.properties.isBidiControl
            }
        }) else { throw .unsupportedPathCharacters }
    }
}

nonisolated struct RepositoryForgeCloneDestination: Hashable, Sendable {
    typealias ParentMetadataReader = @Sendable (Int32, inout stat) -> Int32

    enum Availability: Sendable {
        case existingDirectory
        case missingFinalFolder
    }

    private enum DirectoryStatus {
        case directory
        case missing
        case other
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "ForgeClone")

    let url: URL
    fileprivate let probeKey: RepositoryForgeCloneDestinationKey

    init(path: String) throws(RepositoryForgeCloneError) {
        try self.init(resolving: RepositoryForgeClonePath(path))
    }

    init(resolving path: RepositoryForgeClonePath) throws(RepositoryForgeCloneError) {
        let expandedPath = (path.value as NSString).expandingTildeInPath
        guard expandedPath.hasPrefix("/") else { throw .absoluteDestinationRequired }
        let resolvedURL = URL(fileURLWithPath: expandedPath, isDirectory: true).standardizedFileURL
        try RepositoryForgeClonePath.validateCharacters(in: resolvedURL.path)
        url = resolvedURL
        probeKey = RepositoryForgeCloneDestinationKey(path: path.value)
    }

    init(directoryURL: URL) throws(RepositoryForgeCloneError) {
        try self.init(resolving: RepositoryForgeClonePath(directoryURL: directoryURL))
    }

    /// Spellings of one resolved folder, such as `~/x` and its absolute path, are the same destination.
    /// Only probe admission uses the typed spelling.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }

    func availability() throws(RepositoryForgeCloneError) -> Availability {
        switch try Self.directoryStatus(at: url) {
        case .directory:
            return .existingDirectory
        case .other:
            throw .destinationIsNotDirectory
        case .missing:
            guard try Self.directoryStatus(at: url.deletingLastPathComponent()) == .directory else {
                throw .destinationParentRequired
            }
            return .missingFinalFolder
        }
    }

    /// Follows a directory link and keeps the reason if its target disappeared before the write.
    fileprivate func requireExistingDirectory() throws(RepositoryForgeCloneError) -> RepositoryForgeCloneWriteKey.Directory {
        try Self.directoryIdentity(at: url, missing: .destinationNoLongerAvailable, other: .destinationIsNotDirectory)
    }

    /// Refuses the write unless the folder the plan reserved, or the parent of the folder it
    /// creates, is still the one Git would write into. A repointed link resolves elsewhere.
    fileprivate func requireReservedDirectory(
        _ reserved: RepositoryForgeCloneWriteKey.Directory,
        creatingDestination: Bool
    ) throws(RepositoryForgeCloneError) {
        let current: RepositoryForgeCloneWriteKey.Directory
        if creatingDestination {
            current = try Self.directoryIdentity(
                at: url.deletingLastPathComponent(), missing: .destinationNoLongerAvailable, other: .destinationNoLongerAvailable
            )
        } else {
            current = try requireExistingDirectory()
        }
        guard current == reserved else {
            Self.logger.notice("Refused clone write because the destination now resolves to another folder")
            throw .destinationNoLongerAvailable
        }
    }

    /// Returns the write keys and the directory identity Git will write into: the destination,
    /// or its parent when the plan creates the destination.
    fileprivate func writeReservation(
        for repositoryName: String,
        creatingDestination: Bool,
        caseSensitiveNames: (URL) -> Bool?
    ) throws(RepositoryForgeCloneError) -> (keys: Set<RepositoryForgeCloneWriteKey>, directory: RepositoryForgeCloneWriteKey.Directory) {
        let directory = creatingDestination ? url : url.resolvingSymlinksInPath()
        let parent = directory.deletingLastPathComponent()
        let parentIdentity = try Self.directoryIdentity(at: parent, missing: .destinationParentRequired, other: .destinationParentRequired)
        let parentCaseSensitive = caseSensitiveNames(parent)
        let repositoryCaseSensitive = creatingDestination ? parentCaseSensitive : caseSensitiveNames(directory)
        if parentCaseSensitive == nil || repositoryCaseSensitive == nil {
            Self.logger.notice("Clone volume case behavior is unknown; reserving both spellings")
        }
        let destinationNames = Self.reservationNames(directory.lastPathComponent, caseSensitive: parentCaseSensitive)
        let repositoryNames = Self.reservationNames(repositoryName, caseSensitive: repositoryCaseSensitive)
        var keys = Set(destinationNames.flatMap { destinationName in
            repositoryNames.map { RepositoryForgeCloneWriteKey.location(parentIdentity, destinationName, $0) }
        })
        guard !creatingDestination else { return (keys, parentIdentity) }
        let existing = try requireExistingDirectory()
        keys.formUnion(repositoryNames.map { .directory(existing, $0) })
        return (keys, existing)
    }

    fileprivate static func caseSensitiveNames(at url: URL) -> Bool? {
        let directory = url.resolvingSymlinksInPath()
        return try? directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
    }

    /// An unknown case behavior reserves both spellings, so it overlaps either answer for the same
    /// folder. Full case folding can merge names a case-insensitive volume keeps apart, such as ß and
    /// SS; that only delays a second clone, while folding too little could let two share one folder.
    private static func reservationNames(_ name: String, caseSensitive: Bool?) -> Set<String> {
        let exact = name.precomposedStringWithCanonicalMapping
        let folded = name.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
        return switch caseSensitive {
        case true?: [exact]
        case false?: [folded]
        case nil: [exact, folded]
        }
    }

    private static func directoryIdentity(
        at url: URL,
        missing: RepositoryForgeCloneError,
        other: RepositoryForgeCloneError
    ) throws(RepositoryForgeCloneError) -> RepositoryForgeCloneWriteKey.Directory {
        var metadata = stat()
        guard stat(url.path, &metadata) == 0 else {
            let code = errno
            switch code {
            // A component that vanished, became a file, or now loops means the checked folder is gone.
            case ENOENT, ENOTDIR, ELOOP: throw missing
            default:
                logger.notice("Clone directory identity lookup failed errno=\(code, privacy: .public)")
                throw .destinationUnavailable
            }
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR else { throw other }
        return .init(device: metadata.st_dev, inode: metadata.st_ino)
    }

    /// Creates the approved folder through a handle to its parent, after checking that the handle is
    /// the reserved parent. A parent alias repointed after the last check then cannot place the folder
    /// anywhere else. The handle is opened for search only: creating a folder needs write and search
    /// permission on the parent, never permission to list it. Returns whether GitX created the folder
    /// or an entry was already present.
    fileprivate func createFinalFolder(
        in reserved: RepositoryForgeCloneWriteKey.Directory,
        readParentMetadata: ParentMetadataReader,
        afterOpeningParent: () -> Void
    ) throws(RepositoryForgeCloneError) -> Bool {
        let parent = url.deletingLastPathComponent().withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_SEARCH | O_CLOEXEC) } ?? -1
        }
        guard parent >= 0 else {
            let code = errno
            switch code {
            // The checked parent vanished, became a file, or now loops.
            case ENOENT, ENOTDIR, ELOOP:
                Self.logger.notice("Refused clone write because the approved folder's parent disappeared")
                throw .destinationNoLongerAvailable
            default:
                Self.logger.notice("Clone destination parent could not be opened errno=\(code, privacy: .public)")
                throw .destinationUnavailable
            }
        }
        defer { Darwin.close(parent) }
        var metadata = stat()
        guard readParentMetadata(parent, &metadata) == 0 else {
            let code = errno
            Self.logger.notice("Clone destination parent identity lookup failed errno=\(code, privacy: .public)")
            throw .destinationUnavailable
        }
        guard RepositoryForgeCloneWriteKey.Directory(device: metadata.st_dev, inode: metadata.st_ino) == reserved else {
            Self.logger.notice("Refused clone write because the approved folder's parent is no longer the reserved folder")
            throw .destinationNoLongerAvailable
        }
        afterOpeningParent()
        // Darwin can skip the first search check on an O_SEARCH descriptor.
        // Resolve the leaf through "." to check current search permission in mkdirat.
        let relativeLeaf = "./\(url.lastPathComponent)"
        guard relativeLeaf.withCString({ mkdirat(parent, $0, 0o777) }) == 0 else {
            let code = errno
            if code == EEXIST {
                Self.logger.info("Checking a clone destination entry that appeared after the recheck")
                return false
            }
            Self.logger.notice("Could not create the approved clone destination folder errno=\(code, privacy: .public)")
            throw .destinationCreationFailed
        }
        Self.logger.info("Created the approved clone destination folder in its reserved parent")
        return true
    }

    /// Preserve the link-specific error even when availability cannot follow a dangling link.
    /// The ordinary availability and reservation checks diagnose missing or inaccessible paths.
    fileprivate func rejectApprovedFolderLink() throws(RepositoryForgeCloneError) {
        if (try? Self.writeLeafStatus(at: url)) == .symbolicLink {
            throw Self.approvedFolderLinkError()
        }
    }

    private static func approvedFolderLinkError() -> RepositoryForgeCloneError {
        logger.notice("Refused clone write because the approved destination folder is now a symbolic link")
        return .destinationFolderIsSymbolicLink
    }

    /// Creation approval covers this directory entry. A new link may point outside the reservation.
    fileprivate func requireCreatedFinalFolder() throws(RepositoryForgeCloneError) {
        switch try Self.writeLeafStatus(at: url) {
        case .directory:
            return
        case .symbolicLink:
            throw Self.approvedFolderLinkError()
        case .missing:
            Self.logger.notice("Refused clone write because the approved destination folder disappeared")
            throw .destinationNoLongerAvailable
        case .other:
            Self.logger.notice("Refused clone write because the approved destination folder is not a directory")
            throw .destinationIsNotDirectory
        }
    }

    /// The repository-name entry may be absent or a directory; Git itself refuses a non-empty one.
    /// This path-based check is best-effort: it can't stop a process that replaces the entry while Git starts.
    fileprivate static func requireUsableRepositoryEntry(at url: URL) throws(RepositoryForgeCloneError) {
        switch try writeLeafStatus(at: url) {
        case .missing, .directory:
            return
        case .symbolicLink:
            logger.notice("Refused clone write because the repository folder is a symbolic link")
            throw .destinationRepositoryFolderIsSymbolicLink
        case .other:
            logger.notice("Refused clone write because the repository folder is not a directory")
            throw .destinationRepositoryFolderIsNotDirectory
        }
    }

    enum WriteLeafStatus: Equatable {
        case missing, directory, symbolicLink, other
    }

    /// Checks the final component itself, including dangling links. The selected destination's
    /// checked aliases remain valid as intermediate components of the repository path.
    static func writeLeafStatus(at url: URL) throws(RepositoryForgeCloneError) -> WriteLeafStatus {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else {
            let code = errno
            switch code {
            case ENOENT: return .missing
            case ENOTDIR, ELOOP: throw .destinationNoLongerAvailable
            default:
                logger.notice("Clone directory entry lookup failed errno=\(code, privacy: .public)")
                throw .destinationUnavailable
            }
        }
        return switch metadata.st_mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFLNK: .symbolicLink
        default: .other
        }
    }

    private static func directoryStatus(at url: URL) throws(RepositoryForgeCloneError) -> DirectoryStatus {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch let error as CocoaError where (error.underlying as? POSIXError)?.code == .ENOTDIR {
            // An ancestor is a file; the parent check reports it as an unusable parent.
            logger.info("Clone destination path passes through a file")
            return .missing
        } catch {
            let error = error as NSError
            logger.notice(
                "Clone destination check failed domain=\(error.domain, privacy: .public) code=\(error.code, privacy: .public)"
            )
            throw .destinationUnavailable
        }
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory:
            return .directory
        case .typeSymbolicLink:
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
                ? .directory
                : .other
        default:
            return .other
        }
    }
}

/// A lexical admission key. Only the bounded worker resolves named homes, parent references, and symlinks.
nonisolated struct RepositoryForgeCloneDestinationKey: Hashable, Sendable {
    private static let slash = UInt8(ascii: "/")
    private static let tilde = UInt8(ascii: "~")
    /// The resolver's own expansion of the current home, so `~/x` and its absolute spelling share a key.
    private static let home: String? = {
        let home = ("~" as NSString).expandingTildeInPath
        return home.utf8.first == slash ? home : nil
    }()

    let value: String

    init(path: String) {
        // Compare bytes: a combining mark after "~" or "/" would join it into one Character.
        let bytes = path.utf8
        let namesCurrentHome = bytes.first == Self.tilde && (bytes.dropFirst().first.map { $0 == Self.slash } ?? true)
        let expanded = if namesCurrentHome, let home = Self.home {
            home + String(decoding: bytes.dropFirst(), as: UTF8.self)
        } else {
            path
        }
        let components = expanded.utf8.split(separator: Self.slash).map { String(decoding: $0, as: UTF8.self) }
        let pathComponents = components.filter { $0 != "." }
        if expanded.utf8.first == Self.tilde, let homeComponent = pathComponents.first {
            let suffix = pathComponents.dropFirst().joined(separator: "/")
            value = suffix.isEmpty ? homeComponent : homeComponent + "/" + Self.fold(suffix)
        } else {
            value = "/" + Self.fold(pathComponents.joined(separator: "/"))
        }
    }

    private static func fold(_ path: String) -> String {
        path.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }
}

/// Bounds destination checks whose filesystem call has not returned, including
/// checks the picker stopped waiting for. Each destination key holds at most one
/// worker. A repeat waits for the running check and then runs its own, unless that
/// check has passed its deadline, which marks the volume unresponsive. An
/// unresponsive volume therefore pins at most `capacity` threads, however often the
/// user retries.
final nonisolated class RepositoryForgeCloneProbeGate: Sendable {
    static let shared = RepositoryForgeCloneProbeGate(capacity: 4)

    enum Admission: Sendable {
        case admitted(Ticket)
        case queued
        case busy
    }

    struct Ticket: Sendable {
        fileprivate let key: RepositoryForgeCloneDestinationKey
        fileprivate let id: UInt64
    }

    private struct Waiter {
        let id: UUID
        let resume: @Sendable () -> Void
    }

    private struct Slot {
        let id: UInt64
        var pastDeadline = false
        var waiters: [Waiter] = []
    }

    private struct State {
        var slots: [RepositoryForgeCloneDestinationKey: Slot] = [:]
        var nextID: UInt64 = 0
    }

    let capacity: Int
    private let state = Mutex(State())

    init(capacity: Int) {
        self.capacity = capacity
    }

    var outstandingCount: Int {
        state.withLock { $0.slots.count }
    }

    /// Requests still waiting for an earlier check of the same destination.
    var queuedCount: Int {
        state.withLock { $0.slots.values.reduce(0) { $0 + $1.waiters.count } }
    }

    func admit(
        _ key: RepositoryForgeCloneDestinationKey,
        waiterID: UUID,
        whenReleased: @escaping @Sendable () -> Void
    ) -> Admission {
        state.withLock { state in
            if let slot = state.slots[key] {
                guard !slot.pastDeadline else { return .busy }
                state.slots[key]?.waiters.append(Waiter(id: waiterID, resume: whenReleased))
                return .queued
            }
            guard state.slots.count < capacity else { return .busy }
            state.nextID += 1
            state.slots[key] = Slot(id: state.nextID)
            return .admitted(Ticket(key: key, id: state.nextID))
        }
    }

    func removeWaiter(_ waiterID: UUID, for key: RepositoryForgeCloneDestinationKey) {
        state.withLock { $0.slots[key]?.waiters.removeAll { $0.id == waiterID } }
    }

    /// Marks a check whose filesystem call outlived its deadline. Returns false once
    /// that call has returned.
    func markPastDeadline(_ ticket: Ticket) -> Bool {
        state.withLock { state in
            guard state.slots[ticket.key]?.id == ticket.id else { return false }
            state.slots[ticket.key]?.pastDeadline = true
            return true
        }
    }

    /// Frees the destination's slot, then lets each waiting request try again.
    func release(_ ticket: Ticket) {
        let waiters = state.withLock { state -> [Waiter] in
            guard let slot = state.slots[ticket.key], slot.id == ticket.id else { return [] }
            state.slots[ticket.key] = nil
            return slot.waiters
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
}

/// Checks a clone destination without blocking Swift's cooperative pool. A stat
/// call on an unresponsive network volume cannot be cancelled, so the check runs
/// on a Dispatch thread and the picker stops waiting after `timeout`.
nonisolated struct RepositoryForgeCloneDestinationProbe: Sendable {
    typealias Availability = RepositoryForgeCloneDestination.Availability
    typealias Resolve = @Sendable (RepositoryForgeClonePath) throws(RepositoryForgeCloneError) -> RepositoryForgeCloneDestination
    typealias Check = @Sendable (RepositoryForgeCloneDestination) throws(RepositoryForgeCloneError) -> Availability
    typealias ScheduleDeadline = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    static let live = Self(timeout: 15, gate: .shared) { destination throws(RepositoryForgeCloneError) in
        try destination.availability()
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "ForgeClone")
    private static let deadlineQueue = DispatchQueue(label: "com.gitx.gitx.clone-destination-deadline", qos: .userInitiated)

    let timeout: TimeInterval
    let gate: RepositoryForgeCloneProbeGate
    private let resolve: Resolve
    private let scheduleDeadline: ScheduleDeadline
    private let check: Check

    init(
        timeout: TimeInterval,
        gate: RepositoryForgeCloneProbeGate,
        resolve: @escaping Resolve = { path throws(RepositoryForgeCloneError) in try RepositoryForgeCloneDestination(resolving: path) },
        scheduleDeadline: @escaping ScheduleDeadline = { timeout, action in
            Self.deadlineQueue.asyncAfter(deadline: .now() + timeout, execute: action)
        },
        check: @escaping Check
    ) {
        self.timeout = timeout
        self.gate = gate
        self.resolve = resolve
        self.scheduleDeadline = scheduleDeadline
        self.check = check
    }

    func inspect(_ path: RepositoryForgeClonePath) async throws -> (destination: RepositoryForgeCloneDestination, availability: Availability) {
        try await run(key: RepositoryForgeCloneDestinationKey(path: path.value)) {
            let destination = try resolve(path)
            return try (destination, check(destination))
        }
    }

    func recheck(_ choice: RepositoryForgeCloneChoice) async throws -> RepositoryForgeCloneExecutionPlan {
        try await run(key: choice.destination.probeKey) {
            if choice.allowDestinationCreation {
                try choice.destination.rejectApprovedFolderLink()
            }
            return try choice.executionPlan(after: check(choice.destination))
        }
    }

    private func run<Value: Sendable>(
        key: RepositoryForgeCloneDestinationKey,
        operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let (results, producer) = AsyncStream<Result<Value, any Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let attempt = Attempt(
            key: key, gate: gate, timeout: timeout, scheduleDeadline: scheduleDeadline, producer: producer, operation: operation
        )
        return try await withTaskCancellationHandler {
            // The caller's deadline covers queue time as well as the filesystem call.
            scheduleDeadline(timeout) { [weak attempt] in attempt?.expire() }
            attempt.start()
            var iterator = results.makeAsyncIterator()
            guard let result = await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            attempt.cancel()
        }
    }

    /// One request. Lock order is attempt then gate. Gate callbacks run after the gate unlocks.
    private final class Attempt<Value: Sendable>: Sendable {
        typealias Producer = AsyncStream<Result<Value, any Error>>.Continuation

        private struct State {
            var producer: Producer?
            var ticket: RepositoryForgeCloneProbeGate.Ticket?
            /// Set once this request waited for an earlier check of the same destination.
            var waitedInQueue = false

            mutating func takeProducer() -> Producer? {
                defer { producer = nil }
                return producer
            }
        }

        private let key: RepositoryForgeCloneDestinationKey
        private let gate: RepositoryForgeCloneProbeGate
        private let timeout: TimeInterval
        private let scheduleDeadline: ScheduleDeadline
        private let operation: @Sendable () throws -> Value
        private let waiterID = UUID()
        private let state: Mutex<State>

        init(
            key: RepositoryForgeCloneDestinationKey,
            gate: RepositoryForgeCloneProbeGate,
            timeout: TimeInterval,
            scheduleDeadline: @escaping ScheduleDeadline,
            producer: Producer,
            operation: @escaping @Sendable () throws -> Value
        ) {
            self.key = key
            self.gate = gate
            self.timeout = timeout
            self.scheduleDeadline = scheduleDeadline
            self.operation = operation
            state = Mutex(State(producer: producer))
        }

        func start() {
            let started = state.withLock { state -> (admission: RepositoryForgeCloneProbeGate.Admission, waitedInQueue: Bool)? in
                guard state.producer != nil else { return nil }
                let admission = gate.admit(key, waiterID: waiterID) { [weak self] in self?.start() }
                switch admission {
                case let .admitted(ticket):
                    state.ticket = ticket
                case .queued:
                    state.waitedInQueue = true
                case .busy:
                    break
                }
                return (admission, state.waitedInQueue)
            }
            switch started?.admission {
            case let .admitted(ticket):
                let outstanding = gate.outstandingCount
                RepositoryForgeCloneDestinationProbe.logger.info("Started clone destination check outstanding=\(outstanding, privacy: .public)")
                if started?.waitedInQueue == true {
                    // Queue time counts against the caller's wait, not this call. The call gets a full
                    // deadline of its own before it can mark the destination unresponsive.
                    scheduleDeadline(timeout) { [gate] in
                        if gate.markPastDeadline(ticket) {
                            RepositoryForgeCloneDestinationProbe.logger.notice("Queued clone destination check is still blocked past its own deadline")
                        }
                    }
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in perform(ticket) }
            case .queued:
                RepositoryForgeCloneDestinationProbe.logger.info("Waiting for an earlier check of the same clone destination")
            case .busy:
                let producer = state.withLock { $0.takeProducer() }
                if let producer {
                    RepositoryForgeCloneDestinationProbe.logger.notice("Refused a clone destination check while earlier checks are still blocked")
                    producer.yield(.failure(RepositoryForgeCloneError.destinationCheckBusy))
                    producer.finish()
                }
            case nil:
                break
            }
        }

        func cancel() {
            let producer = state.withLock { state in
                gate.removeWaiter(waiterID, for: key)
                return state.takeProducer()
            }
            producer?.finish()
        }

        func expire() {
            let (producer, pastDeadline) = state.withLock { state -> (Producer?, Bool) in
                if let ticket = state.ticket {
                    // A call admitted from the queue keeps its own deadline instead.
                    guard !state.waitedInQueue else { return (state.takeProducer(), false) }
                    // Publish the gate state before the caller can observe the timeout and retry.
                    return (state.takeProducer(), gate.markPastDeadline(ticket))
                }
                gate.removeWaiter(waiterID, for: key)
                return (state.takeProducer(), false)
            }
            if pastDeadline {
                RepositoryForgeCloneDestinationProbe.logger.notice("Clone destination check is still blocked past its deadline")
            }
            if let producer {
                RepositoryForgeCloneDestinationProbe.logger.notice("Clone destination check timed out")
                producer.yield(.failure(RepositoryForgeCloneError.destinationCheckTimedOut))
                producer.finish()
            }
        }

        private func perform(_ ticket: RepositoryForgeCloneProbeGate.Ticket) {
            let isWaiting = state.withLock { $0.producer != nil }
            let result = isWaiting ? Result(catching: operation) : nil
            let producer = state.withLock { state in
                state.ticket = nil
                return state.takeProducer()
            }
            gate.release(ticket)
            if let producer, let result {
                producer.yield(result)
                producer.finish()
            } else if result != nil {
                RepositoryForgeCloneDestinationProbe.logger.notice("Discarded a clone destination result after its waiter left")
            }
        }
    }
}

/// A location stays reserved when an approved folder is created. Directory identity also covers aliases.
nonisolated enum RepositoryForgeCloneWriteKey: Hashable, Sendable {
    struct Directory: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    case location(Directory, String, String)
    case directory(Directory, String)
}

nonisolated struct RepositoryForgeCloneChoice: Hashable, Sendable {
    let request: ForgeCloneRequest
    let destination: RepositoryForgeCloneDestination
    fileprivate let allowDestinationCreation: Bool

    var destinationDirectory: URL {
        destination.url
    }

    init(request: ForgeCloneRequest, destination: RepositoryForgeCloneDestination, allowDestinationCreation: Bool = false) {
        self.request = request
        self.destination = destination
        self.allowDestinationCreation = allowDestinationCreation
    }

    init(request: ForgeCloneRequest, destinationDirectory: URL) throws {
        try self.init(request: request, destination: RepositoryForgeCloneDestination(directoryURL: destinationDirectory))
    }

    func approvingDestinationCreation() -> Self {
        Self(request: request, destination: destination, allowDestinationCreation: true)
    }

    func executionPlan(
        after availability: RepositoryForgeCloneDestination.Availability,
        caseSensitiveNames: (URL) -> Bool? = RepositoryForgeCloneDestination.caseSensitiveNames
    ) throws(RepositoryForgeCloneError) -> RepositoryForgeCloneExecutionPlan {
        let needsCreation = availability == .missingFinalFolder
        guard !needsCreation || allowDestinationCreation else { throw .destinationNeedsApproval }
        let reservation = try destination.writeReservation(
            for: request.repository.name, creatingDestination: needsCreation, caseSensitiveNames: caseSensitiveNames
        )
        if !needsCreation {
            // Report a link or file at the repository name while the picker is still open.
            try RepositoryForgeCloneDestination.requireUsableRepositoryEntry(
                at: destination.url.appendingPathComponent(request.repository.name, isDirectory: true)
            )
        }
        return RepositoryForgeCloneExecutionPlan(
            request: request,
            destination: destination,
            createsFinalFolder: needsCreation,
            approvedFinalFolderCreation: allowDestinationCreation,
            writeKeys: reservation.keys,
            reservedDirectory: reservation.directory
        )
    }
}

/// Carries the destination and creation authority from the submission recheck through the write.
nonisolated struct RepositoryForgeCloneExecutionPlan: Sendable {
    let request: ForgeCloneRequest
    fileprivate let destination: RepositoryForgeCloneDestination
    fileprivate let createsFinalFolder: Bool
    fileprivate let approvedFinalFolderCreation: Bool
    let writeKeys: Set<RepositoryForgeCloneWriteKey>
    /// The folder Git writes into, or the parent of the folder the plan creates.
    fileprivate let reservedDirectory: RepositoryForgeCloneWriteKey.Directory

    var destinationDirectory: URL {
        destination.url
    }

    var repositoryDirectory: URL {
        destinationDirectory.appendingPathComponent(request.repository.name, isDirectory: true)
    }
}

nonisolated enum RepositoryForgeCloneURLPolicy {
    static func url(for request: ForgeCloneRequest) throws -> URL {
        guard request.repository.forge.kind == .github,
              request.repository.forge.origin.host.lowercased() == "github.com"
        else {
            throw ForgePullRequestWorkflowError.mismatchedForge
        }
        let owner = request.repository.ownerPathComponents.joined(separator: "/")
        switch request.transport {
        case .ssh:
            guard let url = URL(string: "ssh://git@github.com/\(owner)/\(request.repository.name).git") else {
                throw ForgePullRequestWorkflowError.invalidRemoteURL
            }
            return url
        case .https:
            guard let url = URL(string: "https://github.com/\(owner)/\(request.repository.name).git") else {
                throw ForgePullRequestWorkflowError.invalidRemoteURL
            }
            return url
        }
    }
}

nonisolated struct RepositoryForgeCloneReceipt: Equatable, Sendable {
    let repository: ForgeRepositoryIdentity
    let destinationURL: URL
    let transport: ForgeCloneTransport
}

nonisolated struct RepositoryForgeCloneExecutor: Sendable {
    /// Points between the write checks where tests change the filesystem.
    enum Checkpoint: Sendable {
        case beforeCreatingDestination
        /// The reserved parent is open and verified; the folder does not exist yet.
        case afterOpeningReservedParent
        case afterCreatingDestination
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "ForgeClone")
    private let runner: any RepositoryPullRequestGitCommandRunning
    private let readParentMetadata: RepositoryForgeCloneDestination.ParentMetadataReader
    private let checkpoint: @Sendable (Checkpoint) -> Void

    init(runner: any RepositoryPullRequestGitCommandRunning, checkpoint: @escaping @Sendable (Checkpoint) -> Void = { _ in }) {
        self.init(
            runner: runner,
            readParentMetadata: { descriptor, metadata in Darwin.fstat(descriptor, &metadata) },
            checkpoint: checkpoint
        )
    }

    init(
        runner: any RepositoryPullRequestGitCommandRunning,
        readParentMetadata: @escaping RepositoryForgeCloneDestination.ParentMetadataReader,
        checkpoint: @escaping @Sendable (Checkpoint) -> Void = { _ in }
    ) {
        self.runner = runner
        self.readParentMetadata = readParentMetadata
        self.checkpoint = checkpoint
    }

    func clone(_ plan: RepositoryForgeCloneExecutionPlan) throws -> RepositoryForgeCloneReceipt {
        let remoteURL = try RepositoryForgeCloneURLPolicy.url(for: plan.request)
        do throws(RepositoryForgeCloneError) {
            if plan.approvedFinalFolderCreation, !plan.createsFinalFolder {
                try plan.destination.requireCreatedFinalFolder()
            }
            try plan.destination.requireReservedDirectory(plan.reservedDirectory, creatingDestination: plan.createsFinalFolder)
            if plan.createsFinalFolder {
                try createApprovedFolder(for: plan)
            } else {
                try RepositoryForgeCloneDestination.requireUsableRepositoryEntry(at: plan.repositoryDirectory)
            }
        } catch {
            Self.logger.notice("Refused clone write before running Git reason=\(error.rawValue, privacy: .public)")
            throw error
        }
        _ = try runner.run([
            "-C", plan.destinationDirectory.path, "clone", "--origin", "origin", "--",
            remoteURL.absoluteString, plan.request.repository.name,
        ])
        return RepositoryForgeCloneReceipt(
            repository: plan.request.repository,
            destinationURL: plan.repositoryDirectory,
            transport: plan.request.transport
        )
    }

    /// Creates the approved folder and checks it again before handing off to Git.
    private func createApprovedFolder(for plan: RepositoryForgeCloneExecutionPlan) throws(RepositoryForgeCloneError) {
        checkpoint(.beforeCreatingDestination)
        let created = try plan.destination.createFinalFolder(in: plan.reservedDirectory, readParentMetadata: readParentMetadata) {
            checkpoint(.afterOpeningReservedParent)
        }
        do throws(RepositoryForgeCloneError) {
            checkpoint(.afterCreatingDestination)
            try plan.destination.requireCreatedFinalFolder()
            try plan.destination.requireReservedDirectory(plan.reservedDirectory, creatingDestination: true)
            try RepositoryForgeCloneDestination.requireUsableRepositoryEntry(at: plan.repositoryDirectory)
        } catch {
            if created {
                Self.logger.notice("Left the created clone destination in its reserved parent after refusing the write")
            }
            throw error
        }
    }
}

// MARK: - Create Pull Request preparation

// swift6-safety-justification: the lock linearizes parent cancellation with detached task installation.
final nonisolated class RepositoryPullRequestPreparationTaskOwnership: @unchecked Sendable {
    typealias PreparationTask = Task<RepositoryPullRequestCreationPreparation, Error>

    private let lock = NSLock()
    private var task: PreparationTask?
    private var cancelled = false

    func install(_ task: PreparationTask) {
        let shouldCancel = lock.withLock { () -> Bool in
            guard !cancelled else { return true }
            self.task = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        let task = lock.withLock { () -> PreparationTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}

/// Builds the provider-neutral Create Pull Request input exclusively from the
/// exact bound remotes and local Git objects. Repository templates and commit
/// heuristics therefore remain available offline after the live account and
/// default-branch authorization preflight succeeds.
nonisolated struct RepositoryPullRequestLocalPreparationSource:
    RepositoryPullRequestLocalPreparationProviding, Sendable
{
    private let runner: any RepositoryPullRequestGitCommandRunning

    init(runner: any RepositoryPullRequestGitCommandRunning) {
        self.runner = runner
    }

    init(repository: PBGitRepository) {
        runner = RepositoryPullRequestObjectiveGitRunner(repository: repository)
    }

    func preparation(
        accountID: ForgeAccountID,
        binding: ForgeRepositoryBinding,
        localBranch: ForgeRefName,
        localHead: ForgeCommitID,
        defaultBranch: ForgeRefName
    ) async throws -> RepositoryPullRequestCreationPreparation {
        let ownership = RepositoryPullRequestPreparationTaskOwnership()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let start = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let task = Task.detached(priority: .userInitiated) {
                var iterator = start.stream.makeAsyncIterator()
                _ = await iterator.next()
                try Task.checkCancellation()
                return try prepare(
                    accountID: accountID,
                    binding: binding,
                    localBranch: localBranch,
                    localHead: localHead,
                    defaultBranch: defaultBranch
                )
            }
            ownership.install(task)
            // Git must not start until parent cancellation owns the worker.
            start.continuation.yield(())
            start.continuation.finish()
            let preparation = try await task.value
            try Task.checkCancellation()
            return preparation
        } onCancel: {
            ownership.cancel()
        }
    }

    private func prepare(
        accountID: ForgeAccountID,
        binding: ForgeRepositoryBinding,
        localBranch: ForgeRefName,
        localHead: ForgeCommitID,
        defaultBranch: ForgeRefName
    ) throws -> RepositoryPullRequestCreationPreparation {
        let upstream = try optionalRun([
            "for-each-ref", "--format=%(upstream:short)", "refs/heads/\(localBranch.value)",
        ])?.trimmingCharacters(in: .whitespacesAndNewlines)
        let upstreamParts = upstream?.split(separator: "/", maxSplits: 1).map(String.init) ?? []
        let trackingRemoteName = upstreamParts.count == 2 ? upstreamParts[0] : nil
        let branchPushRemoteName = try optionalConfigurationValue(
            for: "branch.\(localBranch.value).pushRemote"
        )
        let defaultPushRemoteName = try optionalConfigurationValue(for: "remote.pushDefault")
        guard let headRemoteName = RepositoryPullRequestPushRemotePolicy.effectiveRemoteName(
            requestedRemoteName: nil,
            branchPushRemoteName: branchPushRemoteName,
            defaultPushRemoteName: defaultPushRemoteName,
            trackingRemoteName: trackingRemoteName,
            boundRemoteName: binding.localRemoteName
        ) else {
            throw RepositoryPullRequestServiceError.repositoryUnavailable
        }
        let pushURLs = try run(
            RepositoryPullRequestPushRemotePolicy.pushURLArguments(remoteName: headRemoteName)
        )
        guard let headRepository = RepositoryPullRequestPushRemotePolicy.pushRepository(rawURLs: pushURLs)
        else {
            throw ForgePullRequestWorkflowError.invalidRemoteURL
        }
        guard headRepository.forge == binding.primaryRepository.forge else {
            throw ForgePullRequestWorkflowError.mismatchedForge
        }

        let remoteHeadRef = "refs/remotes/\(headRemoteName)/\(localBranch.value)"
        let pushedCommit = try optionalRun([
            "rev-parse", "--verify", remoteHeadRef,
        ]).flatMap { try? ForgeCommitID($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let branchAlreadyPushed = pushedCommit == localHead

        let baseRemoteRef = "refs/remotes/\(binding.localRemoteName)/\(defaultBranch.value)"
        let baseCommit = try resolveCommit(
            candidates: [baseRemoteRef, "refs/heads/\(defaultBranch.value)", defaultBranch.value]
        )
        let base = ForgeBranchReference(
            repository: binding.primaryRepository,
            name: defaultBranch,
            commit: baseCommit
        )
        let head = ForgeBranchReference(
            repository: headRepository,
            name: localBranch,
            commit: localHead
        )
        return try RepositoryPullRequestCreationPreparation(
            accountID: accountID,
            repository: binding.primaryRepository,
            base: base,
            head: head,
            branchAlreadyPushed: branchAlreadyPushed,
            templates: templates(at: baseCommit),
            commitsOldestFirst: commitSummaries(base: baseCommit, head: localHead)
        )
    }

    private func resolveCommit(candidates: [String]) throws -> ForgeCommitID {
        for candidate in candidates {
            if let value = try optionalRun(["rev-parse", "--verify", candidate])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               let commit = try? ForgeCommitID(value)
            {
                return commit
            }
        }
        throw RepositoryPullRequestServiceError.invalidLocalHead
    }

    private func templates(at commit: ForgeCommitID) throws -> [ForgePullRequestTemplate] {
        let roots = [
            ".github/PULL_REQUEST_TEMPLATE.md",
            "docs/PULL_REQUEST_TEMPLATE.md",
            "PULL_REQUEST_TEMPLATE.md",
            ".github/PULL_REQUEST_TEMPLATE",
            "docs/PULL_REQUEST_TEMPLATE",
            "PULL_REQUEST_TEMPLATE",
        ]
        guard let names = try optionalRun([
            "ls-tree", "-r", "--name-only", commit.value, "--",
        ]) else { return [] }
        var templates: [ForgePullRequestTemplate] = []
        for path in names.components(separatedBy: .newlines) {
            let lowercased = path.lowercased()
            guard !path.isEmpty,
                  lowercased.hasSuffix(".md"),
                  roots.contains(where: {
                      lowercased == $0.lowercased() || lowercased.hasPrefix($0.lowercased() + "/")
                  }),
                  let filePath = try? ForgeFilePath(path),
                  let reader = GitBlobReader(source: .revision(commit.value), path: GitPath(path)),
                  let markdown = try optionalRun(reader.arguments(for: .contents)),
                  let template = try? ForgePullRequestTemplate(path: filePath, bodyMarkdown: markdown)
            else { continue }
            templates.append(template)
        }
        return templates
    }

    private func commitSummaries(
        base: ForgeCommitID,
        head: ForgeCommitID
    ) throws -> [ForgePullRequestCommitSummary] {
        guard let output = try optionalRun([
            "log", "--reverse", "--format=%H%x00%s%x00%b%x00", "\(base.value)..\(head.value)",
        ]) else { return [] }
        let values = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        guard values.count >= 3 else { return [] }
        return stride(from: 0, to: values.count - 2, by: 3).compactMap { index in
            guard let id = try? ForgeCommitID(values[index]) else { return nil }
            return try? ForgePullRequestCommitSummary(
                id: id,
                subject: values[index + 1],
                body: values[index + 2].trimmingCharacters(in: .newlines)
            )
        }
    }

    private func optionalConfigurationValue(for key: String) throws -> String? {
        let value = try optionalRun(["config", "--get", key])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private func optionalRun(_ arguments: [String]) throws -> String? {
        do {
            return try run(arguments)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func run(_ arguments: [String]) throws -> String {
        try Task.checkCancellation()
        let output = try runner.run(arguments)
        try Task.checkCancellation()
        return output
    }
}
