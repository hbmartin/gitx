import ForgeKit
import Foundation
import GitHubForgeAdapter
import OSLog // swiftlint:disable:this unused_import

/// Whether GitX may show which workflow runs a pull request's check suites belong to (ADR 0015).
enum ForgeWorkflowAccess: Equatable, Sendable {
    /// The credential can read GitHub Actions.
    case granted
    /// GitX has not yet learned whether it can; the next read settles it.
    case unverified
    /// GitHub refused, or the credential's evidence says it cannot.
    case denied
}

/// The check suites on a pull request's head commit, and what GitX may say about them.
struct ForgeWorkflowInspection: Equatable, Sendable {
    let pullRequest: ForgeItemNumber
    let commit: ForgeCommitID
    let snapshot: ForgeCommitWorkflowSnapshot
    let access: ForgeWorkflowAccess
    /// Where the person reviews the GitHub App's permissions, when GitHub said.
    let permissionsURL: URL?
    /// Whether GitHub left some of the answer out.
    let isPartial: Bool
    var accessUnavailable: ForgeCapabilityUnavailableReason?

    func replacingSnapshot(
        _ snapshot: ForgeCommitWorkflowSnapshot, isPartial: Bool, permissionsURL: URL? = nil, access: ForgeWorkflowAccess? = nil
    ) -> ForgeWorkflowInspection {
        ForgeWorkflowInspection(
            pullRequest: pullRequest,
            commit: commit,
            snapshot: snapshot,
            access: snapshot.actionsUnavailable ? .denied : access ?? self.access,
            permissionsURL: permissionsURL ?? self.permissionsURL,
            isPartial: self.isPartial || isPartial,
            accessUnavailable: accessUnavailable
        )
    }
}

enum ForgeWorkflowInspectionError: Error, Equatable, LocalizedError {
    /// The pull request's head commit is unknown, so there is nothing to inspect.
    case headUnavailable
    /// A newer request or a credential change replaced this one.
    case superseded
    case rateLimited(until: Date?)
    case rateLimitedRetryAvailable
    case readFailed(String)

    var errorDescription: String? {
        switch self {
        case .headUnavailable: "GitHub did not say which commit this pull request is on."
        case .superseded: "A newer request replaced this one."
        case let .rateLimited(until):
            if let until {
                "GitHub is rate limiting requests until \(until.formatted(date: .omitted, time: .shortened))."
            } else {
                "GitHub is rate limiting requests."
            }
        case .rateLimitedRetryAvailable: "GitHub rate limited this request. You can try again."
        case let .readFailed(message): message
        }
    }
}

/// One answer from the forge, with what the inspection needs to know about it.
struct ForgeWorkflowReadPage<Value: Sendable>: Sendable {
    let value: Value
    let isPartial: Bool
    let permissionsURL: URL?
}

struct ForgeWorkflowStepsResult: Equatable, Sendable {
    let steps: [ForgeWorkflowStep]
    let isComplete: Bool
    var failure: ForgeWorkflowInspectionError?
}

/// The reads a workflow inspection makes, so its decisions are testable without the network.
protocol ForgeWorkflowReading: Sendable {
    /// The repository every read is bound to.
    var repository: ForgeRepositoryIdentity { get }
    func readCapability() async throws -> ForgeOperationCapability
    func record(_ outcome: ForgeCapabilityAttemptOutcome, for attempt: ForgeUnverifiedReadAttempt) async
    func commitWorkflowRuns(
        commit: ForgeCommitID,
        includeWorkflowRuns: Bool,
        after: ForgePageCursor?
    ) async throws -> ForgeWorkflowReadPage<ForgeCommitWorkflowSnapshot>
    func jobs(of suite: ForgeWorkflowRun, after: ForgePageCursor) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowJob>>
    func steps(of job: ForgeWorkflowJob) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowStep>>
    func steps(of job: ForgeWorkflowJob, after: ForgePageCursor) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowStep>>
    func allowActionsRetry() async
}

extension ForgeWorkflowReading {
    func steps(of _: ForgeWorkflowJob, after _: ForgePageCursor) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowStep>> {
        try ForgeWorkflowReadPage(value: ForgeWorkflowPage(items: []), isPartial: false, permissionsURL: nil)
    }

    func allowActionsRetry() async {}
}

/// Decides whether to ask for workflow runs and what the answer proves about the credential.
enum ForgeWorkflowAccessPolicy {
    static func includesWorkflowRuns(_ capability: ForgeOperationCapability) -> Bool {
        switch capability {
        case .verified, .unverifiedRead: true
        case .unverifiedWrite, .unavailable: false
        }
    }

    static func access(
        _ capability: ForgeOperationCapability,
        snapshot: ForgeCommitWorkflowSnapshot
    ) -> ForgeWorkflowAccess {
        if snapshot.actionsUnavailable {
            return .denied
        }
        switch capability {
        case .verified:
            return .granted
        case .unverifiedRead:
            return proves(snapshot) ? .granted : .unverified
        case .unverifiedWrite, .unavailable:
            return .denied
        }
    }

    /// What the read proved about an unverified read, or nil when it proved nothing: a commit without
    /// GitHub Actions suites says nothing about the permission.
    static func outcome(
        _ capability: ForgeOperationCapability,
        snapshot: ForgeCommitWorkflowSnapshot
    ) -> (ForgeCapabilityAttemptOutcome, ForgeUnverifiedReadAttempt)? {
        guard case let .unverifiedRead(attempt) = capability else { return nil }
        if snapshot.actionsUnavailable {
            return (.authorizationDenied, attempt)
        }
        return proves(snapshot) ? (.success, attempt) : nil
    }

    private static func proves(_ snapshot: ForgeCommitWorkflowSnapshot) -> Bool {
        snapshot.suites.items.contains {
            if case .available = $0.run {
                return true
            }
            return false
        }
    }
}

/// Reads the workflow runs on pull requests' head commits on demand, for one credential and repository.
/// Answers are cached per commit until Refresh; nothing polls (ADR 0015).
@MainActor
final class ForgeWorkflowInspectionService {
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "ForgeWorkflows")

    private let reader: any ForgeWorkflowReading
    let credential: ForgeCredentialReference
    let cooldowns: ForgeCredentialCooldownRegistry
    let now: () -> Date
    private var inspections: [ForgeCommitID: ForgeWorkflowInspection] = [:]
    private var capabilityRevision = 0
    private var cachedCapability: ForgeOperationCapability? {
        didSet { capabilityRevision &+= 1 }
    }

    private var deniedCommits: Set<ForgeCommitID> = []
    private var steps: [ForgeObjectID: [ForgeWorkflowStep]] = [:]
    private var refreshGenerations: [ForgeCommitID: UInt64] = [:]
    private(set) var generation: UInt64 = 0

    init(
        reader: any ForgeWorkflowReading, credential: ForgeCredentialReference, cooldowns: ForgeCredentialCooldownRegistry,
        now: @escaping () -> Date = Date.init
    ) {
        self.reader = reader
        self.credential = credential
        self.cooldowns = cooldowns
        self.now = now
    }

    /// The repository whose pull requests this service inspects; others are not shown.
    var repository: ForgeRepositoryIdentity {
        reader.repository
    }

    func canInspect(_ pullRequest: ForgePullRequestSummary) -> Bool {
        pullRequest.repository == repository && Self.headCommit(of: pullRequest) != nil
    }

    func cachedInspection(for pullRequest: ForgePullRequestSummary) -> ForgeWorkflowInspection? {
        guard let commit = Self.headCommit(of: pullRequest) else { return nil }
        return inspections[commit]
    }

    /// Reads the check suites on the pull request's head commit, or returns the cached answer.
    func inspect(_ pullRequest: ForgePullRequestSummary, refresh: Bool = false) async throws -> ForgeWorkflowInspection {
        guard pullRequest.repository == repository, let commit = Self.headCommit(of: pullRequest) else {
            throw ForgeWorkflowInspectionError.headUnavailable
        }
        if !refresh, let cached = inspections[commit] {
            return cached
        }
        if refresh {
            generation &+= 1
            steps.removeAll()
            refreshGenerations[commit] = generation
        }
        let started = generation
        let startingCapabilityRevision = capabilityRevision
        defer {
            if refresh, refreshGenerations[commit] == started {
                refreshGenerations[commit] = nil
            }
        }
        Self.logger.info("Reading workflow runs pr=\(pullRequest.number.rawValue) refresh=\(refresh)")
        let capability: ForgeOperationCapability
        if let cachedCapability {
            capability = cachedCapability
        } else {
            do {
                capability = try await read { try await reader.readCapability() }
            } catch is CancellationError {
                throw CancellationError()
            } catch ForgeWorkflowInspectionError.superseded {
                throw ForgeWorkflowInspectionError.superseded
            } catch let ForgeWorkflowInspectionError.rateLimited(until) {
                throw ForgeWorkflowInspectionError.rateLimited(until: until)
            } catch ForgeWorkflowInspectionError.rateLimitedRetryAvailable {
                throw ForgeWorkflowInspectionError.rateLimitedRetryAvailable
            } catch {
                Self.logger.notice("Actions capability unavailable; reading ordinary checks")
                capability = .unavailable(.authorizationEvidenceUnavailable)
            }
        }
        let includeWorkflowRuns = ForgeWorkflowAccessPolicy.includesWorkflowRuns(capability) && !deniedCommits.contains(commit)
        let page = try await read {
            try await reader.commitWorkflowRuns(commit: commit, includeWorkflowRuns: includeWorkflowRuns, after: nil)
        }
        guard started == generation, page.value.commit == commit else { throw ForgeWorkflowInspectionError.superseded }
        let evidence = includeWorkflowRuns ? ForgeWorkflowAccessPolicy.outcome(capability, snapshot: page.value) : nil
        if let (outcome, attempt) = evidence {
            Self.logger.notice("Recorded unverified Actions read outcome=\(String(describing: outcome), privacy: .public)")
            await reader.record(outcome, for: attempt)
        }
        guard started == generation else { throw ForgeWorkflowInspectionError.superseded }
        if page.value.actionsUnavailable {
            deniedCommits.insert(commit)
        }
        let unavailable: ForgeCapabilityUnavailableReason? = if case let .unavailable(reason) = capability {
            reason
        } else {
            nil
        }
        let inspection = ForgeWorkflowInspection(
            pullRequest: pullRequest.number,
            commit: commit,
            snapshot: page.value,
            access: deniedCommits.contains(commit) ? .denied : ForgeWorkflowAccessPolicy.access(capability, snapshot: page.value),
            permissionsURL: page.permissionsURL ?? inspections[commit]?.permissionsURL,
            isPartial: page.isPartial,
            accessUnavailable: unavailable
        )
        if page.value.actionsUnavailable {
            cachedCapability = .unavailable(.missingPermission(.actions))
        } else if evidence?.0 == .success {
            promoteUnverifiedRead(capability)
        } else if startingCapabilityRevision == capabilityRevision, unavailable != .authorizationEvidenceUnavailable {
            cachedCapability = capability
        }
        inspections[commit] = inspection
        Self.logger.info("Read workflow runs suites=\(page.value.suites.items.count) access=\(String(describing: inspection.access), privacy: .public) partial=\(page.isPartial)")
        return inspection
    }

    /// Reads the next page of check suites.
    func loadMoreSuites(_ inspection: ForgeWorkflowInspection) async throws -> ForgeWorkflowInspection {
        guard refreshGenerations[inspection.commit] == nil, let snapshot = inspections[inspection.commit] else {
            throw ForgeWorkflowInspectionError.superseded
        }
        guard let cursor = snapshot.snapshot.suites.nextCursor else { return snapshot }
        let started = generation
        let capability = cachedCapability
        let includeWorkflowRuns = snapshot.access != .denied && capability.map(ForgeWorkflowAccessPolicy.includesWorkflowRuns) == true
        let page = try await read {
            try await reader.commitWorkflowRuns(
                commit: inspection.commit,
                includeWorkflowRuns: includeWorkflowRuns,
                after: cursor
            )
        }
        guard started == generation, let beforeRecording = inspections[inspection.commit],
              beforeRecording.snapshot.suites.nextCursor == cursor
        else { throw ForgeWorkflowInspectionError.superseded }
        let evidence = includeWorkflowRuns ? capability.flatMap { ForgeWorkflowAccessPolicy.outcome($0, snapshot: page.value) } : nil
        if let (outcome, attempt) = evidence {
            await reader.record(outcome, for: attempt)
        }
        guard started == generation, let current = inspections[inspection.commit],
              current.snapshot.suites.nextCursor == cursor
        else { throw ForgeWorkflowInspectionError.superseded }
        if page.value.actionsUnavailable {
            deniedCommits.insert(inspection.commit)
            cachedCapability = .unavailable(.missingPermission(.actions))
        } else if evidence?.0 == .success, let capability {
            promoteUnverifiedRead(capability)
        }
        let mergedSnapshot = try current.snapshot.appendingSuites(page.value)
        let access = if includeWorkflowRuns, let capability, current.access != .denied {
            ForgeWorkflowAccessPolicy.access(capability, snapshot: mergedSnapshot)
        } else {
            current.access
        }
        let merged = current.replacingSnapshot(
            mergedSnapshot, isPartial: page.isPartial, permissionsURL: page.permissionsURL, access: access
        )
        inspections[inspection.commit] = merged
        return merged
    }

    private func promoteUnverifiedRead(_ capability: ForgeOperationCapability) {
        if cachedCapability == nil || cachedCapability == capability {
            cachedCapability = .verified(.successfulConfirmedOperation)
        }
    }

    /// Reads the next page of one suite's jobs.
    func loadMoreJobs(of suite: ForgeWorkflowRun, in inspection: ForgeWorkflowInspection) async throws -> ForgeWorkflowInspection {
        guard refreshGenerations[inspection.commit] == nil, let snapshot = inspections[inspection.commit],
              let currentSuite = snapshot.snapshot.suites.items.first(where: { $0.id == suite.id })
        else { throw ForgeWorkflowInspectionError.superseded }
        guard let cursor = currentSuite.jobs.nextCursor else { return snapshot }
        let started = generation
        let page = try await read { try await reader.jobs(of: currentSuite, after: cursor) }
        guard started == generation, let current = inspections[inspection.commit],
              current.snapshot.suites.items.first(where: { $0.id == suite.id })?.jobs.nextCursor == cursor
        else { throw ForgeWorkflowInspectionError.superseded }
        let suites = try current.snapshot.suites.items.map { $0.id == suite.id ? try $0.appendingJobs(page.value) : $0 }
        let updatedSnapshot = try ForgeCommitWorkflowSnapshot(
            repository: current.snapshot.repository,
            commit: current.commit,
            suites: ForgeWorkflowPage(
                items: suites,
                nextCursor: current.snapshot.suites.nextCursor,
                totalCount: current.snapshot.suites.totalCount
            ),
            actionsUnavailable: current.snapshot.actionsUnavailable
        )
        let merged = current.replacingSnapshot(updatedSnapshot, isPartial: page.isPartial)
        inspections[inspection.commit] = merged
        return merged
    }

    func cachedSteps(of job: ForgeWorkflowJob) -> ForgeWorkflowStepsResult? {
        steps[job.id].map { ForgeWorkflowStepsResult(steps: $0, isComplete: true) }
    }

    /// Reads a job's steps and remembers the result only after a complete traversal.
    func steps(of job: ForgeWorkflowJob, expecting expectedGeneration: UInt64? = nil) async throws -> ForgeWorkflowStepsResult {
        if let expectedGeneration, expectedGeneration != generation {
            throw ForgeWorkflowInspectionError.superseded
        }
        if let cached = cachedSteps(of: job) {
            return cached
        }
        let started = generation
        var page = try await read { try await reader.steps(of: job) }
        var items = page.value.items
        var isComplete = !page.isPartial
        var cursors: Set<ForgePageCursor> = []
        var numbers = Set(items.map(\.number))
        while let cursor = page.value.nextCursor {
            guard cursors.insert(cursor).inserted else {
                isComplete = false
                break
            }
            guard started == generation else { throw ForgeWorkflowInspectionError.superseded }
            do {
                page = try await read { try await reader.steps(of: job, after: cursor) }
            } catch let error as ForgeWorkflowInspectionError where started == generation && error != .superseded {
                Self.logger.notice("Workflow steps retained partial results after a later page failed")
                return ForgeWorkflowStepsResult(steps: items, isComplete: false, failure: error)
            }
            isComplete = isComplete && !page.isPartial
            items.append(contentsOf: page.value.items.filter { numbers.insert($0.number).inserted })
        }
        guard started == generation else { throw ForgeWorkflowInspectionError.superseded }
        if isComplete {
            steps[job.id] = items
        } else {
            Self.logger.notice("Workflow step read was incomplete after loading \(items.count) steps")
        }
        return ForgeWorkflowStepsResult(steps: items, isComplete: isComplete)
    }

    /// Forgets every answer, for example after the credential changes.
    func invalidate() {
        generation &+= 1
        inspections.removeAll()
        cachedCapability = nil
        deniedCommits.removeAll()
        steps.removeAll()
        refreshGenerations.removeAll()
        Self.logger.info("Invalidated workflow inspection cache")
    }

    func allowActionsRetry() async {
        invalidate()
        await reader.allowActionsRetry()
    }

    static func headCommit(of pullRequest: ForgePullRequestSummary) -> ForgeCommitID? {
        guard case let .available(head) = pullRequest.head else { return nil }
        return head.commit
    }

    private func read<Value>(_ operation: () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let deadline = await cooldowns.waitingDeadline(for: credential, at: now())
        try Task.checkCancellation()
        if let deadline {
            throw ForgeWorkflowInspectionError.rateLimited(until: deadline)
        }
        do {
            return try await operation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ForgeWorkflowInspectionError {
            if case let .rateLimited(until) = error {
                throw await recordRateLimit(until ?? now().addingTimeInterval(60))
            }
            throw error
        } catch let GitHubReadError.rateLimited(response) {
            let disposition = response.rateLimit.throttleDisposition(statusCode: response.statusCode, now: now(), confirmed: true)
            if let deadline = disposition.deadline {
                throw await recordRateLimit(deadline)
            }
            throw await recordRateLimit(nil)
        } catch let ForgeGitHubPullRequestCompositionError.rateLimited(until) {
            throw await recordRateLimit(until)
        } catch ForgeGitHubPullRequestCompositionError.rateLimitedRetryAvailable {
            throw await recordRateLimit(nil)
        } catch {
            Self.logger.error("Workflow read failed: \(error.localizedDescription, privacy: .private)")
            throw ForgeWorkflowInspectionError.readFailed(error.localizedDescription)
        }
    }

    private func recordRateLimit(_ reported: Date?) async -> ForgeWorkflowInspectionError {
        // The adapter may already have recorded a deadline, including its fallback for a headerless throttle.
        let recorded = await cooldowns.retainedDeadline(for: credential)
        let current = now()
        let deadline = [reported, recorded].compactMap { $0 }
            .filter { $0.timeIntervalSinceReferenceDate.isFinite && $0 > current }.max()
        guard let deadline else {
            Self.logger.notice("Workflow read was throttled with manual retry available")
            return .rateLimitedRetryAvailable
        }
        await cooldowns.register(ForgeCredentialCooldown(credential: credential, deadline: deadline))
        Self.logger.notice("Workflow read reported an active credential cooldown")
        return .rateLimited(until: deadline)
    }
}

/// Reads workflow runs from GitHub with the window's credential and records what an unverified read proved
/// in the credential's shared promotion ledger.
struct ForgeGitHubWorkflowReader: ForgeWorkflowReading {
    let adapter: GitHubReadAdapter
    let accountID: ForgeAccountID
    let repository: ForgeRepositoryIdentity
    let capabilities: any RepositoryPullRequestMutationServing
    let state: ForgeGitHubMutationStateStore

    func readCapability() async throws -> ForgeOperationCapability {
        let evaluated = try await capabilities.capabilities(
            accountID: accountID,
            repository: repository,
            operations: [.readWorkflowRuns]
        )
        return evaluated[.readWorkflowRuns] ?? .unavailable(.unsupportedProviderOperation)
    }

    func record(_ outcome: ForgeCapabilityAttemptOutcome, for attempt: ForgeUnverifiedReadAttempt) async {
        await state.recordUnverifiedRead(outcome, for: attempt)
    }

    func allowActionsRetry() async {
        await state.allowWorkflowReadRetry(accountID: accountID, repository: repository)
    }

    func commitWorkflowRuns(
        commit: ForgeCommitID,
        includeWorkflowRuns: Bool,
        after: ForgePageCursor?
    ) async throws -> ForgeWorkflowReadPage<ForgeCommitWorkflowSnapshot> {
        let result = try await adapter.commitWorkflowRuns(
            repository: repository,
            commit: commit,
            includeWorkflowRuns: includeWorkflowRuns,
            after: after
        )
        return page(result)
    }

    func jobs(of suite: ForgeWorkflowRun, after: ForgePageCursor) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowJob>> {
        try await page(adapter.checkSuiteJobs(repository: repository, suite: suite, after: after))
    }

    func steps(of job: ForgeWorkflowJob) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowStep>> {
        try await page(adapter.workflowJobSteps(repository: repository, job: job))
    }

    func steps(of job: ForgeWorkflowJob, after: ForgePageCursor) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowStep>> {
        try await page(adapter.workflowJobSteps(repository: repository, job: job, after: after))
    }

    private func page<Value>(_ result: GitHubReadResult<Value>) -> ForgeWorkflowReadPage<Value> {
        ForgeWorkflowReadPage(
            value: result.value,
            isPartial: result.completeness == .partial,
            permissionsURL: result.response.installation?.configurationURL
        )
    }
}
