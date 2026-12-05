import AppKit
import ForgeKit
import GitHubForgeAdapter
import Synchronization
import XCTest

/// Workflow inspection (ADR 0015): the access policy, the cached service, the checks view and its sheet,
/// and the pull request inspector's Checks section.
@MainActor
final class ForgeWorkflowInspectionTests: XCTestCase {
    // MARK: Fixtures

    private enum WorkflowFixture {
        static let repository = try! ForgeRepositoryIdentity(
            forge: ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com")),
            owner: "hbmartin",
            name: "gitx"
        )
        static let other = try! ForgeRepositoryIdentity(forge: repository.forge, owner: "hbmartin", name: "other")
        static let commit = try! ForgeCommitID(String(repeating: "a", count: 40))
        static let credential = try! ForgeCredentialReference(
            accountID: ForgeAccountID(forge: repository.forge, value: "octocat"),
            credentialID: ForgeCredentialID("credential"),
            generation: ForgeCredentialGeneration(1)
        )

        @MainActor
        static func service(
            _ reader: any ForgeWorkflowReading,
            credential: ForgeCredentialReference = credential,
            registry: ForgeCredentialCooldownRegistry = ForgeCredentialCooldownRegistry(),
            now: @escaping () -> Date = Date.init
        ) -> ForgeWorkflowInspectionService {
            ForgeWorkflowInspectionService(reader: reader, credential: credential, cooldowns: registry, now: now)
        }

        static func id(_ value: String) -> ForgeObjectID {
            try! ForgeObjectID(forge: repository.forge, value: value)
        }

        static func pullRequest(repository: ForgeRepositoryIdentity = repository, head: Bool = true, commit: ForgeCommitID = commit) throws -> ForgePullRequestSummary {
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            let headReference = try ForgeBranchReference(repository: repository, name: ForgeRefName("feature"), commit: commit)
            let baseReference = try ForgeBranchReference(repository: repository, name: ForgeRefName("main"), commit: ForgeCommitID(String(repeating: "b", count: 40)))
            return try ForgePullRequestSummary(
                repository: repository,
                number: ForgeItemNumber(42),
                state: .open,
                isDraft: false,
                title: "Fix the build",
                author: .available(.deleted),
                head: head ? .available(ForgePullRequestHead(reference: headReference)) : .unavailable(.partialResponse),
                base: .available(baseReference),
                createdAt: date,
                updatedAt: date,
                labels: .available([]),
                checkRollup: .available(.failed),
                reviewRollup: .available(.approved)
            )
        }

        static func job(_ name: String, _ outcome: ForgeWorkflowOutcome, job: Int64? = 555, url: URL? = nil) throws -> ForgeWorkflowJob {
            let destination = try job.map { try ForgeDestination.workflowJob(repository, run: ForgeWorkflowRunID(777), job: ForgeWorkflowJobID($0)) }
            return try ForgeWorkflowJob(repository: repository, id: id("job-\(name)"), destination: destination, name: name, outcome: outcome, detailsURL: url)
        }

        static func runDetails(_ run: Int64 = 777) throws -> ForgeWorkflowRunDetails {
            try ForgeWorkflowRunDetails(destination: .workflowRun(repository, ForgeWorkflowRunID(run)), workflowName: "CI", runNumber: 42, attempt: 1)
        }

        static func suite(
            _ name: String,
            _ outcome: ForgeWorkflowOutcome,
            run: ForgeWorkflowRunSection? = nil,
            jobs: [ForgeWorkflowJob] = [],
            isActions: Bool = true,
            nextJobs: ForgePageCursor? = nil
        ) throws -> ForgeWorkflowRun {
            try ForgeWorkflowRun(
                repository: repository,
                id: id("suite-\(name)"),
                appName: isActions ? "GitHub Actions" : name,
                isActions: isActions,
                run: run ?? (isActions ? .available(runDetails()) : .notRequested),
                outcome: outcome,
                jobs: ForgeWorkflowPage(items: jobs, nextCursor: nextJobs, totalCount: nextJobs == nil ? jobs.count : jobs.count + 5)
            )
        }

        static func snapshot(
            _ suites: [ForgeWorkflowRun], next: ForgePageCursor? = nil, denied: Bool = false, commit: ForgeCommitID = commit
        ) throws -> ForgeCommitWorkflowSnapshot {
            try ForgeCommitWorkflowSnapshot(
                repository: repository,
                commit: commit,
                suites: ForgeWorkflowPage(items: suites, nextCursor: next, totalCount: suites.count + (next == nil ? 0 : 1)),
                actionsUnavailable: denied
            )
        }

        /// An unverified read, as the evaluator issues it when the credential's Actions permission is unknown.
        static var unverified: ForgeOperationCapability {
            let account = try! ForgeAccount(
                id: credential.accountID,
                login: "octocat",
                currentCredential: ForgeCredentialMetadata(reference: credential, source: .fineGrainedPersonalAccessToken)
            )
            let permissions = try! ForgePermissionEvidence(
                credential: credential,
                repository: repository,
                freshness: .current,
                grants: ForgeRepositoryPermission.allCases.map { ForgePermissionGrant(permission: $0, authority: .unknown) }
            )
            let access = ForgeRepositoryAccessEvidence(
                credential: credential,
                repository: repository,
                freshness: .current,
                status: .granted,
                role: .known(.read)
            )
            let capability = ForgeCapabilityEvaluator.capability(
                account: account,
                repository: repository,
                operation: .readWorkflowRuns,
                operationSupported: true,
                credentialAvailability: .available,
                now: Date(timeIntervalSince1970: 1),
                permissionEvidence: permissions,
                accessEvidence: access,
                promotions: ForgeCapabilityPromotionLedger()
            )
            guard case .unverifiedRead = capability else { preconditionFailure("Expected an unverified read, got \(capability)") }
            return capability
        }

        static func inspection(_ snapshot: ForgeCommitWorkflowSnapshot, access: ForgeWorkflowAccess = .granted, partial: Bool = false) -> ForgeWorkflowInspection {
            ForgeWorkflowInspection(
                pullRequest: try! ForgeItemNumber(42),
                commit: commit,
                snapshot: snapshot,
                access: access,
                permissionsURL: nil,
                isPartial: partial
            )
        }
    }

    // swift6-safety-justification: the service awaits each read in turn and tests configure the fake between reads,
    // so its state is never accessed concurrently.
    private final class FakeReader: ForgeWorkflowReading, @unchecked Sendable {
        let repository = WorkflowFixture.repository
        var capability: ForgeOperationCapability = .verified(.knownAuthority)
        var capabilityFailure: (any Error)?
        var snapshots: [Result<ForgeCommitWorkflowSnapshot, Error>] = []
        var jobPages: [ForgeWorkflowPage<ForgeWorkflowJob>] = []
        var stepPage = try! ForgeWorkflowPage<ForgeWorkflowStep>(items: [])
        var stepPageIsPartial = false
        var moreStepPages: [ForgeWorkflowPage<ForgeWorkflowStep>] = []
        var moreStepsFailure: (any Error)?
        var lastStepPageIsPartial = false
        var recorded: [ForgeCapabilityAttemptOutcome] = []
        var reads: [(includeWorkflowRuns: Bool, after: ForgePageCursor?)] = []
        var stepReads = 0
        var beforeReturning: (@Sendable () async -> Void)?
        var beforeReturningSteps: (@Sendable () async throws -> Void)?
        var permissionsURL: URL?

        func readCapability() async throws -> ForgeOperationCapability {
            if let capabilityFailure {
                throw capabilityFailure
            }
            return capability
        }

        func record(_ outcome: ForgeCapabilityAttemptOutcome, for _: ForgeUnverifiedReadAttempt) async {
            recorded.append(outcome)
        }

        func commitWorkflowRuns(commit _: ForgeCommitID, includeWorkflowRuns: Bool, after: ForgePageCursor?) async throws -> ForgeWorkflowReadPage<ForgeCommitWorkflowSnapshot> {
            reads.append((includeWorkflowRuns, after))
            await beforeReturning?()
            let value = try snapshots.removeFirst().get()
            return ForgeWorkflowReadPage(value: value, isPartial: false, permissionsURL: permissionsURL)
        }

        func jobs(of _: ForgeWorkflowRun, after _: ForgePageCursor) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowJob>> {
            ForgeWorkflowReadPage(value: jobPages.removeFirst(), isPartial: true, permissionsURL: nil)
        }

        func steps(of _: ForgeWorkflowJob) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowStep>> {
            stepReads += 1
            try await beforeReturningSteps?()
            return ForgeWorkflowReadPage(value: stepPage, isPartial: stepPageIsPartial, permissionsURL: nil)
        }

        func steps(of _: ForgeWorkflowJob, after _: ForgePageCursor) async throws -> ForgeWorkflowReadPage<ForgeWorkflowPage<ForgeWorkflowStep>> {
            if let moreStepsFailure {
                throw moreStepsFailure
            }
            return ForgeWorkflowReadPage(value: moreStepPages.removeFirst(), isPartial: lastStepPageIsPartial && moreStepPages.isEmpty, permissionsURL: nil)
        }
    }

    private final class RecordingRouter: ForgeReadDestinationRouting, ForgeMarkdownNavigationRouting {
        var browser: [ForgeDestination] = []
        var links: [ForgeMarkdownLinkTarget] = []
        func openNative(destination _: ForgeDestination) {}
        func openInBrowser(destination: ForgeDestination) {
            browser.append(destination)
        }

        func activateMarkdownLink(_ target: ForgeMarkdownLinkTarget) {
            links.append(target)
        }

        func openMarkdownLinkInBrowser(_: URL) {}
    }

    private final class PlainMarkdown: ForgeReadMarkdownRendering {
        func makeView(markdown: String, context _: ForgeMarkdownContext) -> NSView {
            NSTextField(labelWithString: markdown)
        }
    }

    private final class PlainAvatars: ForgeReadAvatarRendering {
        func makeAvatarView(for _: ForgeActor, size: NSSize) -> NSView {
            NSView(frame: NSRect(origin: .zero, size: size))
        }
    }

    private func waitUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "Timed out waiting for an observable state")
    }

    private func waitForAsyncState(_ description: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), description)
    }

    private func host(_ view: NSView, size: NSSize = NSSize(width: 560, height: 320)) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return window
    }

    // MARK: Access policy

    func testAccessPolicyAsksForRunsOnlyWhenAllowedAndLearnsFromTheAnswer() throws {
        let verified = ForgeOperationCapability.verified(.knownAuthority)
        let unverified = WorkflowFixture.unverified
        let unavailable = ForgeOperationCapability.unavailable(.missingPermission(.actions))
        XCTAssertTrue(ForgeWorkflowAccessPolicy.includesWorkflowRuns(verified))
        XCTAssertTrue(ForgeWorkflowAccessPolicy.includesWorkflowRuns(unverified))
        XCTAssertFalse(ForgeWorkflowAccessPolicy.includesWorkflowRuns(unavailable))

        let proven = try WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed)])
        let unproven = try WorkflowFixture.snapshot([WorkflowFixture.suite("lint", .failed, isActions: false)])
        let denied = try WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed, run: .permissionDenied)], denied: true)

        XCTAssertEqual(ForgeWorkflowAccessPolicy.access(verified, snapshot: proven), .granted)
        XCTAssertEqual(ForgeWorkflowAccessPolicy.access(unverified, snapshot: proven), .granted)
        XCTAssertEqual(ForgeWorkflowAccessPolicy.access(unverified, snapshot: unproven), .unverified)
        XCTAssertEqual(ForgeWorkflowAccessPolicy.access(unverified, snapshot: denied), .denied)
        XCTAssertEqual(ForgeWorkflowAccessPolicy.access(verified, snapshot: denied), .denied)
        XCTAssertEqual(ForgeWorkflowAccessPolicy.access(unavailable, snapshot: unproven), .denied)

        XCTAssertEqual(ForgeWorkflowAccessPolicy.outcome(unverified, snapshot: proven)?.0, .success)
        XCTAssertEqual(ForgeWorkflowAccessPolicy.outcome(unverified, snapshot: denied)?.0, .authorizationDenied)
        XCTAssertNil(ForgeWorkflowAccessPolicy.outcome(unverified, snapshot: unproven), "A commit without Actions suites proves nothing")
        XCTAssertNil(ForgeWorkflowAccessPolicy.outcome(verified, snapshot: denied), "Only unverified reads are recorded")
    }

    // MARK: Service

    func testServiceCachesPerCommitRecordsWhatAnUnverifiedReadProvedAndRefreshes() async throws {
        let reader = FakeReader()
        reader.capability = WorkflowFixture.unverified
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed)])),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .succeeded)])),
        ]
        let service = WorkflowFixture.service(reader)
        let pullRequest = try WorkflowFixture.pullRequest()
        XCTAssertEqual(service.repository, WorkflowFixture.repository)
        XCTAssertTrue(service.canInspect(pullRequest))
        XCTAssertNil(service.cachedInspection(for: pullRequest))

        let first = try await service.inspect(pullRequest)
        XCTAssertEqual(first.access, .granted)
        XCTAssertEqual(reader.recorded, [.success])
        XCTAssertEqual(reader.reads.map(\.includeWorkflowRuns), [true])
        let cached = try await service.inspect(pullRequest)
        XCTAssertEqual(cached, first)
        XCTAssertEqual(reader.reads.count, 1, "A cached answer is not read again")
        XCTAssertEqual(service.cachedInspection(for: pullRequest), first)

        let refreshed = try await service.inspect(pullRequest, refresh: true)
        XCTAssertEqual(refreshed.snapshot.suites.items.first?.outcome, .succeeded)
        XCTAssertEqual(reader.reads.count, 2)

        service.invalidate()
        XCTAssertNil(service.cachedInspection(for: pullRequest))
    }

    func testServiceRecordsADenialAndStopsAskingForRunsOnceTheEvidenceSaysNo() async throws {
        let reader = FakeReader()
        reader.capability = WorkflowFixture.unverified
        reader.permissionsURL = URL(string: "https://github.com/settings/installations/1")
        reader.snapshots = try [.success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed, run: .permissionDenied)], denied: true))]
        let service = WorkflowFixture.service(reader)
        let denied = try await service.inspect(WorkflowFixture.pullRequest())
        XCTAssertEqual(denied.access, .denied)
        XCTAssertEqual(denied.permissionsURL, reader.permissionsURL)
        XCTAssertEqual(reader.recorded, [.authorizationDenied])

        reader.capability = .unavailable(.missingPermission(.actions))
        reader.snapshots = try [.success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed, run: .notRequested)]))]
        let later = try await service.inspect(WorkflowFixture.pullRequest(), refresh: true)
        XCTAssertEqual(reader.reads.last?.includeWorkflowRuns, false)
        XCTAssertEqual(later.access, .denied)
        XCTAssertEqual(reader.recorded, [.authorizationDenied], "Evidence-based answers are not recorded again")
    }

    func testLaterSuitePageRecordsDenialAndPermissionReviewEnablesRetry() async throws {
        let reader = FakeReader()
        reader.capability = WorkflowFixture.unverified
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([], next: ForgePageCursor("next"))),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed, run: .permissionDenied)], denied: true)),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed)])),
        ]
        let service = WorkflowFixture.service(reader)
        let pullRequest = try WorkflowFixture.pullRequest()
        let first = try await service.inspect(pullRequest)
        XCTAssertEqual(first.access, .unverified)
        reader.permissionsURL = URL(string: "https://github.com/settings/installations/1")
        let second = try await service.loadMoreSuites(first)
        XCTAssertEqual(second.access, .denied)
        XCTAssertEqual(second.permissionsURL, reader.permissionsURL)
        XCTAssertEqual(reader.recorded, [.authorizationDenied])

        await service.allowActionsRetry()
        let refreshed = try await service.inspect(pullRequest, refresh: true)
        XCTAssertEqual(refreshed.access, .granted)
        XCTAssertEqual(reader.reads.map(\.includeWorkflowRuns), [true, true, true])
    }

    func testInconclusiveInspectionCannotOverwriteANewerActionsDenial() async throws {
        let reader = FakeReader()
        reader.capability = WorkflowFixture.unverified
        let otherCommit = try ForgeCommitID(String(repeating: "c", count: 40))
        let otherRequest = try WorkflowFixture.pullRequest(commit: otherCommit)
        let service = WorkflowFixture.service(reader)
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([], denied: true, commit: otherCommit)),
            .success(WorkflowFixture.snapshot([])),
            .success(WorkflowFixture.snapshot([])),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .succeeded)])),
        ]
        reader.beforeReturning = { [weak reader] in
            reader?.beforeReturning = nil
            do {
                let denied = try await service.inspect(otherRequest)
                XCTAssertEqual(denied.access, .denied)
            } catch {
                XCTFail("Concurrent denial failed: \(error)")
            }
        }
        let request = try WorkflowFixture.pullRequest()
        _ = try await service.inspect(request)
        _ = try await service.inspect(request, refresh: true)
        XCTAssertEqual(reader.reads.map(\.includeWorkflowRuns), [true, true, false])

        await service.allowActionsRetry()
        let retry = try await service.inspect(request)
        XCTAssertEqual(retry.access, .granted)
        XCTAssertEqual(reader.reads.last?.includeWorkflowRuns, true)
    }

    func testLaterSuitePagePromotesActionsReadWithoutRecordingAlreadyProvedAccessAgain() async throws {
        let reader = FakeReader()
        reader.capability = WorkflowFixture.unverified
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([], next: ForgePageCursor("next"))),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed)])),
            .success(WorkflowFixture.snapshot([])),
        ]
        let service = WorkflowFixture.service(reader)
        let pullRequest = try WorkflowFixture.pullRequest()
        let first = try await service.inspect(pullRequest)
        XCTAssertEqual(first.access, .unverified)
        let second = try await service.loadMoreSuites(first)
        XCTAssertEqual(second.access, .granted)
        XCTAssertEqual(service.cachedInspection(for: pullRequest)?.access, .granted)
        let refreshed = try await service.inspect(pullRequest, refresh: true)
        XCTAssertEqual(refreshed.access, .granted)
        XCTAssertEqual(reader.recorded, [.success])
    }

    func testServiceRefusesOtherRepositoriesUnknownHeadsAndSupersededReads() async throws {
        let reader = FakeReader()
        let service = WorkflowFixture.service(reader)
        for pullRequest in try [WorkflowFixture.pullRequest(head: false), WorkflowFixture.pullRequest(repository: WorkflowFixture.other)] {
            XCTAssertFalse(service.canInspect(pullRequest))
            XCTAssertNil(service.cachedInspection(for: pullRequest))
            do {
                _ = try await service.inspect(pullRequest)
                XCTFail("Expected headUnavailable")
            } catch {
                XCTAssertEqual(error as? ForgeWorkflowInspectionError, .headUnavailable)
            }
        }

        reader.snapshots = try [.success(WorkflowFixture.snapshot([]))]
        reader.beforeReturning = { await service.invalidate() }
        do {
            _ = try await service.inspect(WorkflowFixture.pullRequest())
            XCTFail("Expected superseded")
        } catch {
            XCTAssertEqual(error as? ForgeWorkflowInspectionError, .superseded)
        }
        reader.beforeReturning = nil

        let otherCommit = try ForgeCommitWorkflowSnapshot(
            repository: WorkflowFixture.repository,
            commit: ForgeCommitID(String(repeating: "c", count: 40)),
            suites: ForgeWorkflowPage(items: []),
            actionsUnavailable: false
        )
        reader.snapshots = [.success(otherCommit)]
        do {
            _ = try await service.inspect(WorkflowFixture.pullRequest())
            XCTFail("An answer for another commit is never shown")
        } catch {
            XCTAssertEqual(error as? ForgeWorkflowInspectionError, .superseded)
        }
    }

    func testPaginationCannotUseAnOldCursorWhileRefreshIsInFlight() async throws {
        let reader = FakeReader()
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .running)], next: ForgePageCursor("shared-cursor"))),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed)], next: ForgePageCursor("shared-cursor"))),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("deploy", .succeeded)])),
        ]
        let service = WorkflowFixture.service(reader)
        let pullRequest = try WorkflowFixture.pullRequest()
        let first = try await service.inspect(pullRequest)
        reader.beforeReturning = { [weak reader] in
            reader?.beforeReturning = nil
            do {
                _ = try await service.loadMoreSuites(first)
                XCTFail("Refresh must finish before the old page can be requested")
            } catch {
                XCTAssertEqual(error as? ForgeWorkflowInspectionError, .superseded)
            }
        }

        let refreshed = try await service.inspect(pullRequest, refresh: true)
        XCTAssertEqual(refreshed.snapshot.suites.items.first?.outcome, .failed)
        let extended = try await service.loadMoreSuites(first)
        XCTAssertEqual(extended.snapshot.suites.items.map(\.id.value), ["suite-ci", "suite-deploy"])
        XCTAssertEqual(extended.snapshot.suites.items.first?.outcome, .failed)
    }

    func testServiceMapsRateLimitsAndFailures() async throws {
        let reader = FakeReader()
        let retry = Date(timeIntervalSince1970: 1_800_000_000)
        var now = retry.addingTimeInterval(-60)
        let service = WorkflowFixture.service(reader, now: { now })
        let limited = GitHubResponseMetadata(
            statusCode: 403,
            rateLimit: GitHubRateLimitParser.parse(
                statusCode: 403,
                headers: [
                    "x-ratelimit-limit": "5000",
                    "x-ratelimit-remaining": "200",
                    "x-ratelimit-used": "4800",
                    "x-ratelimit-reset": String(Int(now.timeIntervalSince1970) + 3300),
                    "x-ratelimit-resource": "graphql",
                    "retry-after": "60",
                ],
                receivedAt: retry.addingTimeInterval(-60)
            )
        )
        reader.snapshots = [.failure(GitHubReadError.rateLimited(limited)), .failure(GitHubReadError.malformedResponse), .failure(CancellationError())]
        do {
            _ = try await service.inspect(WorkflowFixture.pullRequest())
            XCTFail("Expected a rate limit")
        } catch {
            XCTAssertEqual(error as? ForgeWorkflowInspectionError, .rateLimited(until: retry))
            XCTAssertTrue(error.localizedDescription.contains("rate limiting requests until"))
        }
        now = retry
        do {
            _ = try await service.inspect(WorkflowFixture.pullRequest())
            XCTFail("Expected a failure")
        } catch let ForgeWorkflowInspectionError.readFailed(message) {
            XCTAssertFalse(message.isEmpty)
        }
        do {
            _ = try await service.inspect(WorkflowFixture.pullRequest())
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(ForgeWorkflowInspectionError.rateLimited(until: nil).errorDescription, "GitHub is rate limiting requests.")
        XCTAssertNotNil(ForgeWorkflowInspectionError.headUnavailable.errorDescription)
        XCTAssertNotNil(ForgeWorkflowInspectionError.superseded.errorDescription)
    }

    func testASecondHeaderlessThrottleAfterExpiryRegistersANewCooldown() async throws {
        let reader = FakeReader()
        let initial = Date(timeIntervalSince1970: 1_800_000_000)
        var now = initial
        let service = WorkflowFixture.service(reader, now: { now })
        let pullRequest = try WorkflowFixture.pullRequest()
        reader.snapshots = [
            .failure(ForgeWorkflowInspectionError.rateLimited(until: initial.addingTimeInterval(10))),
            .failure(ForgeWorkflowInspectionError.rateLimited(until: nil)),
            .failure(ForgeWorkflowInspectionError.rateLimited(until: initial)),
        ]
        let cases: [(elapsed: TimeInterval, cooldown: TimeInterval?)] = [(0, 10), (10, 60), (70, nil)]
        for (elapsed, fallback) in cases {
            now = initial.addingTimeInterval(elapsed)
            let expected = fallback.map { now.addingTimeInterval($0) }
            do {
                _ = try await service.inspect(pullRequest)
                XCTFail("Expected rate limiting")
            } catch {
                XCTAssertEqual(error as? ForgeWorkflowInspectionError, expected.map { .rateLimited(until: $0) } ?? .rateLimitedRetryAvailable)
            }
            let admittedDeadline = await service.cooldowns.waitingDeadline(for: service.credential, at: now)
            XCTAssertEqual(admittedDeadline, expected)
        }
        XCTAssertEqual(reader.reads.count, 3)
    }

    func testCapabilityRateLimitingAndSupersessionDoNotStartAnOrdinaryChecksRead() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let pullRequest = try WorkflowFixture.pullRequest()
        let deadline = now.addingTimeInterval(60)
        let cases: [(any Error, ForgeWorkflowInspectionError)] = [
            (ForgeWorkflowInspectionError.superseded, .superseded),
            (ForgeWorkflowInspectionError.rateLimited(until: deadline), .rateLimited(until: deadline)),
            (ForgeGitHubPullRequestCompositionError.rateLimited(until: deadline), .rateLimited(until: deadline)),
            (ForgeGitHubPullRequestCompositionError.rateLimitedRetryAvailable, .rateLimitedRetryAvailable),
        ]
        for (error, expected) in cases {
            let reader = FakeReader()
            reader.capabilityFailure = error
            reader.snapshots = try [.success(WorkflowFixture.snapshot([]))]
            let service = WorkflowFixture.service(reader, now: { now })
            do {
                _ = try await service.inspect(pullRequest)
                XCTFail("Expected capability failure to escape the fallback")
            } catch let observed as ForgeWorkflowInspectionError {
                XCTAssertEqual(observed, expected)
            }
            XCTAssertTrue(reader.reads.isEmpty)
        }
    }

    func testServiceAppendsSuitesJobsAndCachesSteps() async throws {
        let reader = FakeReader()
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [WorkflowFixture.job("build", .failed)], nextJobs: ForgePageCursor("jobs-1"))
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([suite], next: ForgePageCursor("suites-1"))),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("deploy", .succeeded)])),
        ]
        let service = WorkflowFixture.service(reader)
        let first = try await service.inspect(WorkflowFixture.pullRequest())
        let more = try await service.loadMoreSuites(first)
        XCTAssertEqual(more.snapshot.suites.items.map(\.id.value), ["suite-ci", "suite-deploy"])
        XCTAssertEqual(reader.reads.last?.after?.value, "suites-1")
        let unchanged = try await service.loadMoreSuites(more)
        XCTAssertEqual(unchanged, more, "Without a cursor there is nothing more to read")

        reader.jobPages = try [ForgeWorkflowPage(items: [WorkflowFixture.job("test", .succeeded, job: 556)])]
        let grown = try await service.loadMoreJobs(of: suite, in: more)
        XCTAssertEqual(grown.snapshot.suites.items.first?.jobs.items.map(\.name), ["build", "test"])
        XCTAssertTrue(grown.isPartial)
        let noCursor = try await service.loadMoreJobs(of: XCTUnwrap(grown.snapshot.suites.items.last), in: grown)
        XCTAssertEqual(noCursor, grown)

        reader.stepPage = try ForgeWorkflowPage(
            items: [ForgeWorkflowStep(number: 1, name: "Set up job", outcome: .succeeded)], nextCursor: ForgePageCursor("more-steps")
        )
        reader.moreStepPages = try [.init(items: [ForgeWorkflowStep(number: 101, name: "Check build", outcome: .running)])]
        let job = try WorkflowFixture.job("build", .failed)
        let steps = try await service.steps(of: job)
        let again = try await service.steps(of: job)
        XCTAssertTrue(steps.isComplete)
        XCTAssertEqual(steps.steps.map(\.name), ["Set up job", "Check build"])
        XCTAssertEqual(again, steps)
        XCTAssertEqual(reader.stepReads, 1)

        reader.snapshots = try [.success(WorkflowFixture.snapshot([suite]))]
        _ = try await service.inspect(WorkflowFixture.pullRequest(), refresh: true)
        reader.moreStepPages = try [.init(items: [ForgeWorkflowStep(number: 101, name: "Check build", outcome: .failed)])]
        let refreshedSteps = try await service.steps(of: job)
        XCTAssertEqual(refreshedSteps.steps.last?.outcome, .failed)
        XCTAssertEqual(reader.stepReads, 2)

        service.invalidate()
        reader.jobPages = try [ForgeWorkflowPage(items: [])]
        do {
            _ = try await service.loadMoreJobs(of: suite, in: grown)
            XCTFail("A forgotten inspection is not extended")
        } catch {
            XCTAssertEqual(error as? ForgeWorkflowInspectionError, .superseded)
        }
    }

    func testIncompleteStepsCanBeRetriedAndThenCached() async throws {
        for reason in ["partial first page", "partial final page", "repeated cursor"] {
            let reader = FakeReader()
            let service = WorkflowFixture.service(reader)
            let job = try WorkflowFixture.job("build", .failed)
            let cursor = try ForgePageCursor("next")
            let build = try ForgeWorkflowStep(number: 1, name: "Build", outcome: .succeeded)
            let tests = try ForgeWorkflowStep(number: 2, name: "Run tests", outcome: .failed)
            reader.stepPage = try ForgeWorkflowPage(items: [build], nextCursor: cursor)
            reader.stepPageIsPartial = reason == "partial first page"
            reader.lastStepPageIsPartial = reason == "partial final page"
            reader.moreStepPages = try [.init(items: [build, tests], nextCursor: reason == "repeated cursor" ? cursor : nil)]
            let partial = try await service.steps(of: job)
            XCTAssertFalse(partial.isComplete, reason)
            XCTAssertEqual(partial.steps, [build, tests], reason)
            reader.stepPage = try ForgeWorkflowPage(items: [build, tests])
            reader.stepPageIsPartial = false
            let retry = try await service.steps(of: job)
            let cached = try await service.steps(of: job)
            XCTAssertTrue(retry.isComplete, reason)
            XCTAssertEqual(retry, cached, reason)
            XCTAssertEqual(reader.stepReads, 2, reason)
        }
    }

    func testGitHubReaderAsksTheMutationServiceRecordsInTheSharedLedgerAndFailsClosedWithoutAuthentication() async throws {
        let state = ForgeGitHubMutationStateStore()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WorkflowNoNetworkURLProtocol.self]
        let reader = ForgeGitHubWorkflowReader(
            adapter: GitHubReadAdapter(sessionConfiguration: configuration),
            accountID: WorkflowFixture.credential.accountID,
            repository: WorkflowFixture.repository,
            capabilities: UnavailableRepositoryPullRequestMutationService(),
            state: state
        )
        let capability = try await reader.readCapability()
        XCTAssertEqual(capability, .unavailable(.unsupportedProviderOperation))

        guard case let .unverifiedRead(attempt) = WorkflowFixture.unverified else {
            return XCTFail("Expected an unverified read")
        }
        await reader.record(.authorizationDenied, for: attempt)
        let account = try ForgeAccount(
            id: WorkflowFixture.credential.accountID,
            login: "octocat",
            currentCredential: ForgeCredentialMetadata(reference: WorkflowFixture.credential, source: .fineGrainedPersonalAccessToken)
        )
        let ledger = await state.promotionLedger(for: account)
        XCTAssertTrue(ledger.deniesRead(attempt.key), "Every window's reads share the denial")

        let suite = try WorkflowFixture.suite("ci", .failed)
        let job = try WorkflowFixture.job("build", .failed)
        let cursor = try ForgePageCursor("next")
        let reads: [() async throws -> Void] = [
            { _ = try await reader.commitWorkflowRuns(commit: WorkflowFixture.commit, includeWorkflowRuns: true, after: nil) },
            { _ = try await reader.jobs(of: suite, after: cursor) },
            { _ = try await reader.steps(of: job) },
        ]
        for read in reads {
            do {
                try await read()
                XCTFail("An unauthenticated adapter must not read")
            } catch {
                XCTAssertEqual(error as? GitHubReadError, .authenticationRequired)
            }
        }
    }

    // MARK: Presentation

    func testPresentationExplainsDegradedPartialAndEmptyAnswers() throws {
        let empty = try ForgeWorkflowChecksPresentation(WorkflowFixture.inspection(WorkflowFixture.snapshot([])))
        XCTAssertEqual(empty.note, "No checks have run on this commit.")
        XCTAssertFalse(empty.showsPermissionsButton)
        let degraded = try ForgeWorkflowChecksPresentation(WorkflowFixture.inspection(
            WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed, run: .permissionDenied)], next: ForgePageCursor("more"), denied: true),
            access: .denied,
            partial: true
        ))
        XCTAssertTrue(degraded.showsPermissionsButton)
        XCTAssertTrue(degraded.canLoadMoreSuites)
        XCTAssertTrue(degraded.note?.contains("can’t read Actions") == true)
        XCTAssertTrue(degraded.note?.hasSuffix("GitHub left part of this answer out.") == true)
        XCTAssertNil(try ForgeWorkflowChecksPresentation(WorkflowFixture.inspection(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .succeeded)]))).note)

        let paged = try WorkflowFixture.suite("ci", .failed, jobs: [WorkflowFixture.job("build", .failed)], nextJobs: ForgePageCursor("j"))
        XCTAssertEqual(ForgeWorkflowChecksPresentation.title(paged), "CI #42 · Failed — 1 of 6 jobs")
        XCTAssertEqual(try ForgeWorkflowChecksPresentation.title(WorkflowFixture.job("build", .timedOut)), "build · Timed out")
        XCTAssertEqual(try ForgeWorkflowChecksPresentation.title(ForgeWorkflowStep(number: 3, name: "Test", outcome: .running)), "3. Test · Running")
        for outcome in ForgeWorkflowOutcome.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: ForgeWorkflowChecksPresentation.symbol(outcome).name, accessibilityDescription: nil), "\(outcome)")
        }
    }

    func testRerunOpensTheSelectedOrOnlyEligibleRunAndJobsOpenTheirPages() throws {
        let failed = try WorkflowFixture.suite("ci", .failed, jobs: [WorkflowFixture.job("build", .failed)])
        let alsoFailed = try WorkflowFixture.suite("deploy", .failed, run: .available(WorkflowFixture.runDetails(888)), jobs: [WorkflowFixture.job("ship", .failed)])
        let passed = try WorkflowFixture.suite("lint", .succeeded)
        let single = try WorkflowFixture.inspection(WorkflowFixture.snapshot([failed, passed]))
        XCTAssertEqual(ForgeWorkflowChecksPresentation.rerunDestination(selected: nil, in: single), try .workflowRun(WorkflowFixture.repository, ForgeWorkflowRunID(777)))
        let two = try WorkflowFixture.inspection(WorkflowFixture.snapshot([failed, alsoFailed]))
        XCTAssertNil(ForgeWorkflowChecksPresentation.rerunDestination(selected: nil, in: two), "With two candidates the person picks one")
        XCTAssertEqual(ForgeWorkflowChecksPresentation.rerunDestination(selected: alsoFailed, in: two), try .workflowRun(WorkflowFixture.repository, ForgeWorkflowRunID(888)))
        XCTAssertNil(ForgeWorkflowChecksPresentation.rerunDestination(selected: passed, in: two))

        let actionsJob = try WorkflowFixture.job("build", .failed)
        XCTAssertEqual(ForgeWorkflowChecksPresentation.jobTarget(actionsJob), actionsJob.destination.map(ForgeWorkflowLinkTarget.destination))
        let external = try WorkflowFixture.job("lint", .failed, job: nil, url: URL(string: "https://lint.example/run/1"))
        XCTAssertEqual(ForgeWorkflowChecksPresentation.jobTarget(external), try .url(XCTUnwrap(URL(string: "https://lint.example/run/1"))))
        XCTAssertNil(try ForgeWorkflowChecksPresentation.jobTarget(WorkflowFixture.job("mystery", .failed, job: nil)))
    }

    // MARK: View

    func testChecksViewShowsRunsJobsAndStepsAndOpensGitHubPages() throws {
        let reader = FakeReader()
        reader.stepPage = try ForgeWorkflowPage(items: [
            ForgeWorkflowStep(number: 1, name: "Set up job", outcome: .succeeded),
            ForgeWorkflowStep(number: 2, name: "Run tests", outcome: .failed),
        ])
        let failed = try WorkflowFixture.suite("ci", .failed, jobs: [WorkflowFixture.job("test", .succeeded, job: 556), WorkflowFixture.job("build", .failed)])
        let lint = try WorkflowFixture.suite("Lint App", .succeeded, jobs: [WorkflowFixture.job("lint", .succeeded, job: nil, url: URL(string: "https://lint.example/1"))], isActions: false)
        reader.snapshots = try [.success(WorkflowFixture.snapshot([lint, failed]))]
        let service = WorkflowFixture.service(reader)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        var opened: [ForgeWorkflowLinkTarget] = []
        view.openTarget = { opened.append($0) }
        let window = host(view)
        XCTAssertEqual(view.accessibilityIdentifier(), "GitX.Workflows.View")
        view.start()
        XCTAssertFalse(view.statusLabel.isHidden)
        XCTAssertEqual(view.statusLabel.stringValue, "Loading checks…")
        try attachScreenshot(of: view, named: "Workflow Checks - Loading")
        waitUntil { view.inspection != nil }

        XCTAssertEqual(view.roots.count, 2)
        XCTAssertEqual(view.outlineView.numberOfRows, 4, "The failed suite opens with its jobs, failures first")
        let firstRow = try XCTUnwrap(view.outlineView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
        XCTAssertEqual(firstRow.textField?.stringValue, "CI #42 · Failed")
        let failedJobRow = try XCTUnwrap(view.outlineView.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTableCellView)
        XCTAssertEqual(failedJobRow.textField?.stringValue, "build · Failed")
        XCTAssertTrue(view.rerunButton.isEnabled, "One eligible run needs no selection")
        XCTAssertFalse(view.viewJobButton.isEnabled)
        XCTAssertTrue(view.permissionsButton.isHidden)
        XCTAssertTrue(view.refreshButton.isEnabled)

        view.rerunFailedJobs(nil)
        XCTAssertEqual(opened, try [.destination(.workflowRun(WorkflowFixture.repository, ForgeWorkflowRunID(777)))])

        view.outlineView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertTrue(view.viewJobButton.isEnabled)
        view.viewJob(nil)
        XCTAssertEqual(opened.last, try .destination(.workflowJob(WorkflowFixture.repository, run: ForgeWorkflowRunID(777), job: ForgeWorkflowJobID(555))))

        let buildNode = try XCTUnwrap(view.selectedNode)
        view.outlineView.expandItem(buildNode)
        waitUntil { buildNode.children.count == 2 }
        XCTAssertEqual(view.outlineView.numberOfRows, 6)
        try attachScreenshot(of: view, named: "Workflow Checks - Runs Jobs and Steps")

        view.outlineView.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        XCTAssertTrue(view.viewJobButton.isEnabled, "A step opens its job's page")

        let lintNode = try XCTUnwrap(view.roots.last)
        view.outlineView.expandItem(lintNode)
        let lintJobRow = view.outlineView.row(forItem: lintNode.children.first)
        view.outlineView.selectRowIndexes(IndexSet(integer: lintJobRow), byExtendingSelection: false)
        XCTAssertFalse(view.rerunButton.isEnabled, "Another app's suite has no run to rerun")
        view.viewJob(nil)
        XCTAssertEqual(opened.last, try .url(XCTUnwrap(URL(string: "https://lint.example/1"))))
        window.close()
    }

    func testChecksViewDegradesWithoutActionsAccessAndDisablesRefreshWhileRateLimited() throws {
        let reader = FakeReader()
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([
                WorkflowFixture.suite("ci", .failed, run: .permissionDenied, jobs: [WorkflowFixture.job("build", .failed)], nextJobs: ForgePageCursor("jobs")),
            ], next: ForgePageCursor("suites"), denied: true)),
            .failure(GitHubReadError.rateLimited(GitHubResponseMetadata(
                statusCode: 403,
                rateLimit: GitHubRateLimitParser.parse(
                    statusCode: 403,
                    headers: ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "1800000000", "x-ratelimit-resource": "graphql"],
                    receivedAt: Date(timeIntervalSince1970: 1_799_999_000)
                )
            ))),
        ]
        let service = WorkflowFixture.service(reader)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        var opened: [ForgeWorkflowLinkTarget] = []
        view.openTarget = { opened.append($0) }
        let window = host(view)
        view.start()
        waitUntil { view.inspection != nil }
        XCTAssertFalse(view.noteLabel.isHidden)
        XCTAssertTrue(view.noteLabel.stringValue.contains("can’t read Actions"))
        XCTAssertFalse(view.permissionsButton.isHidden)
        XCTAssertFalse(view.rerunButton.isEnabled, "Without the run GitX cannot say which to rerun")
        try attachScreenshot(of: view, named: "Workflow Checks - Without Actions Access")
        view.reviewPermissions(nil)
        XCTAssertEqual(opened, [.url(ForgeWorkflowChecksPresentation.fallbackPermissionsURL)])

        view.refresh(nil)
        waitUntil { view.statusLabel.stringValue.hasPrefix("Rate limited until") }
        XCTAssertFalse(view.refreshButton.isEnabled)
        XCTAssertEqual(view.refreshButton.toolTip, view.statusLabel.stringValue)
        XCTAssertFalse(view.loadMoreButton.isEnabled)
        let suiteRow = try view.outlineView.row(forItem: XCTUnwrap(view.roots.first))
        view.outlineView.selectRowIndexes(IndexSet(integer: suiteRow), byExtendingSelection: false)
        XCTAssertEqual(view.loadMoreButton.title, "Load More Jobs")
        XCTAssertFalse(view.loadMoreButton.isEnabled)
        view.loadMore(nil)
        XCTAssertTrue(view.statusLabel.stringValue.hasPrefix("Rate limited until"))
        try attachScreenshot(of: view, named: "Workflow Checks - Rate Limited")
        window.close()
    }

    func testChecksViewShowsPartialStepsAndRetriesWhenReopened() throws {
        let reader = FakeReader()
        reader.stepPage = try ForgeWorkflowPage(items: [ForgeWorkflowStep(number: 1, name: "Build", outcome: .succeeded)])
        reader.stepPageIsPartial = true
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [WorkflowFixture.job("build", .failed)])
        reader.snapshots = try [.success(WorkflowFixture.snapshot([suite]))]
        let service = WorkflowFixture.service(reader)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        let retry = StepReadGate()
        defer {
            retry.finish(.failure(CancellationError()))
            window.close()
        }
        view.start()
        waitUntil { view.inspection != nil }
        let job = try XCTUnwrap(view.roots.first?.children.first)
        view.outlineView.expandItem(job)
        waitUntil {
            guard case let .message(message) = job.children.last?.kind else { return false }
            return message == "Some steps could not be loaded."
        }
        XCTAssertEqual(job.children.count, 2)
        XCTAssertEqual(reader.stepReads, 1)
        try attachScreenshot(of: view, named: "Workflow Checks - Partial Job Steps")
        reader.stepPageIsPartial = false
        reader.beforeReturningSteps = { try await retry.wait() }
        view.outlineView.collapseItem(job)
        view.outlineView.expandItem(job)
        waitUntil { retry.isWaiting }
        guard case let .message(message) = job.children.last?.kind else { return XCTFail("Expected a loading row for the retry") }
        XCTAssertEqual(message, "Loading steps…")
        XCTAssertEqual(job.stepChildren.count, 1)
        try attachScreenshot(of: view, named: "Workflow Checks - Retrying Partial Job Steps")
        retry.finish(.success(()))
        waitUntil { job.children.count == 1 }
        XCTAssertEqual(reader.stepReads, 2)
    }

    func testPaginationAndRefreshRecoverAfterTheFallbackCooldown() throws {
        let reader = FakeReader()
        let suite = try WorkflowFixture.suite("ci", .running, nextJobs: ForgePageCursor("jobs"))
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([suite], next: ForgePageCursor("suites"))),
            .failure(GitHubReadError.rateLimited(GitHubResponseMetadata(
                statusCode: 403,
                rateLimit: GitHubRateLimitParser.parse(statusCode: 403, headers: [:], receivedAt: Date(timeIntervalSince1970: 1_800_000_000))
            ))),
        ]
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let service = WorkflowFixture.service(reader, now: { now })
        var sleep: CheckedContinuation<Void, Never>?
        let view = try ForgeWorkflowChecksView(
            service: service,
            pullRequest: WorkflowFixture.pullRequest(),
            waitForCooldown: { duration in
                XCTAssertEqual(duration, .seconds(60))
                await withCheckedContinuation { sleep = $0 }
            }
        )
        let window = host(view)
        defer {
            sleep?.resume()
            window.close()
        }
        view.start()
        waitUntil { view.inspection != nil }
        XCTAssertTrue(view.loadMoreButton.isEnabled)
        view.loadMore(nil)
        waitUntil { sleep != nil }
        XCTAssertFalse(view.loadMoreButton.isEnabled)
        XCTAssertFalse(view.refreshButton.isEnabled)
        view.refresh(nil)
        view.loadMore(nil)
        XCTAssertTrue(view.statusLabel.stringValue.hasPrefix("Rate limited until"))
        XCTAssertEqual(reader.reads.count, 2)

        now = now.addingTimeInterval(60)
        sleep?.resume()
        sleep = nil
        waitUntil { view.loadMoreButton.isEnabled && view.refreshButton.isEnabled }
        let suiteRow = try view.outlineView.row(forItem: XCTUnwrap(view.roots.first))
        view.outlineView.selectRowIndexes(IndexSet(integer: suiteRow), byExtendingSelection: false)
        XCTAssertEqual(view.loadMoreButton.title, "Load More Jobs")
        XCTAssertTrue(view.loadMoreButton.isEnabled)
    }

    func testStepRateLimitPausesAllChecksReadsUntilTheDeadline() throws {
        let reader = FakeReader()
        let job = try WorkflowFixture.job("build", .running)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [job])
        reader.snapshots = try [.success(WorkflowFixture.snapshot([suite], next: ForgePageCursor("suites")))]
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let service = WorkflowFixture.service(reader, now: { now })
        let deadline = now.addingTimeInterval(30)
        let extendedDeadline = now.addingTimeInterval(300)
        reader.beforeReturningSteps = { throw ForgeWorkflowInspectionError.rateLimited(until: deadline) }
        var sleeps: [Duration: CheckedContinuation<Void, Never>] = [:]
        let cancelledWaits = Mutex(Set<Duration>())
        let view = try ForgeWorkflowChecksView(
            service: service,
            pullRequest: WorkflowFixture.pullRequest(),
            waitForCooldown: { duration in
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        sleeps.updateValue(continuation, forKey: duration)?.resume()
                    }
                } onCancel: {
                    _ = cancelledWaits.withLock { $0.insert(duration) }
                }
            }
        )
        let window = host(view)
        defer {
            window.close()
            for sleep in sleeps.values {
                sleep.resume()
            }
        }
        var availability: [Bool] = []
        view.onChecksAvailability = { availability.append($0) }
        view.start()
        waitUntil { view.inspection != nil }
        let node = try XCTUnwrap(view.roots.first?.children.first)
        view.outlineView.expandItem(node)
        waitUntil {
            guard case let .message(message) = node.children.first?.kind else { return false }
            return message.hasPrefix("Couldn’t load steps:")
        }
        // The job can report failure before the view receives the shared cooldown.
        waitUntil { sleeps[.seconds(30)] != nil }
        XCTAssertFalse(view.refreshButton.isEnabled)
        XCTAssertFalse(view.loadMoreButton.isEnabled)
        XCTAssertEqual(availability, [true])
        XCTAssertTrue(view.statusLabel.stringValue.hasPrefix("Rate limited until"))
        guard case let .message(message) = node.children.first?.kind else {
            return XCTFail("Expected the step read error")
        }
        XCTAssertEqual(message, "Couldn’t load steps: GitHub is rate limiting requests.")
        XCTAssertTrue(node.children.contains {
            guard case let .message(hint) = $0.kind else { return false }
            return hint == "Collapse and reopen after the rate limit to try again."
        })

        Task {
            await service.cooldowns.register(ForgeCredentialCooldown(credential: service.credential, deadline: extendedDeadline))
        }
        let extendedStatus = "Rate limited until \(extendedDeadline.formatted(date: .omitted, time: .shortened))"
        waitUntil { sleeps[.seconds(300)] != nil && view.statusLabel.stringValue == extendedStatus }
        XCTAssertTrue(cancelledWaits.withLock { $0.contains(.seconds(30)) }, "Extending the cooldown must cancel the original wait")
        XCTAssertEqual(view.refreshButton.toolTip, extendedStatus)
        guard case let .message(retainedMessage) = node.children.first?.kind else {
            return XCTFail("Expected the retained step read error")
        }
        XCTAssertEqual(retainedMessage, "Couldn’t load steps: GitHub is rate limiting requests.")
        try attachScreenshot(of: view, named: "Workflow Checks - Extended Job Step Cooldown")

        now = deadline
        try XCTUnwrap(sleeps.removeValue(forKey: .seconds(30))).resume()
        XCTAssertFalse(view.refreshButton.isEnabled)
        XCTAssertFalse(view.loadMoreButton.isEnabled)
        view.refresh(nil)
        view.loadMore(nil)
        view.outlineView.collapseItem(node)
        view.outlineView.expandItem(node)
        XCTAssertEqual(reader.reads.count, 1)
        XCTAssertTrue(node.loadsStepsOnExpand)
        XCTAssertEqual(reader.stepReads, 1)

        reader.beforeReturningSteps = nil
        reader.stepPage = try ForgeWorkflowPage(items: [ForgeWorkflowStep(number: 1, name: "Build", outcome: .succeeded)])
        now = extendedDeadline
        try XCTUnwrap(sleeps.removeValue(forKey: .seconds(300))).resume()
        waitUntil { view.refreshButton.isEnabled && view.loadMoreButton.isEnabled }
        XCTAssertEqual(reader.stepReads, 1, "Expiration only makes retry available")
        view.outlineView.collapseItem(node)
        view.outlineView.expandItem(node)
        waitUntil {
            guard case let .step(step) = node.children.first?.kind else { return false }
            return step.name == "Build"
        }
        XCTAssertEqual(reader.stepReads, 2)
    }

    func testLaterStepFailureOffersManualRetryAndKeepsCompletedRows() throws {
        let reader = FakeReader()
        let job = try WorkflowFixture.job("build", .running)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [job])
        let step = try ForgeWorkflowStep(number: 1, name: "Compile", outcome: .succeeded)
        reader.snapshots = try [.success(WorkflowFixture.snapshot([suite]))]
        reader.stepPage = try ForgeWorkflowPage(items: [step], nextCursor: ForgePageCursor("next"))
        reader.moreStepsFailure = ForgeWorkflowInspectionError.readFailed("Second step page failed")
        let service = WorkflowFixture.service(reader)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        defer { window.close() }
        view.start()
        waitUntil { view.inspection != nil }
        let node = try XCTUnwrap(view.roots.first?.children.first)
        view.outlineView.expandItem(node)
        waitUntil { node.loadsStepsOnExpand && node.stepChildren.count == 1 }
        guard case let .message(hint) = node.children.last?.kind else { return XCTFail("Missing retry hint") }
        XCTAssertEqual(hint, "Collapse and reopen to try again.")
        try attachScreenshot(of: view, named: "Workflow Checks - Retry Later Step Page")

        reader.beforeReturningSteps = { throw ForgeWorkflowInspectionError.readFailed("Retry failed before the first page") }
        view.outlineView.collapseItem(node)
        view.outlineView.expandItem(node)
        waitUntil { reader.stepReads == 2 && node.loadsStepsOnExpand }
        guard case let .step(retained) = node.stepChildren.first?.kind else {
            return XCTFail("A failed retry must keep completed steps from the earlier page")
        }
        XCTAssertEqual(retained, step)

        reader.beforeReturningSteps = nil
        reader.moreStepsFailure = nil
        reader.moreStepPages = try [ForgeWorkflowPage(items: [])]
        view.outlineView.collapseItem(node)
        view.outlineView.expandItem(node)
        waitUntil { service.cachedSteps(of: job) != nil }
        XCTAssertEqual(service.cachedSteps(of: job)?.steps, [step])
    }

    func testLaterStepRateLimitPreservesCompletedRowsAndUsesTheSharedDeadline() throws {
        let reader = FakeReader()
        let job = try WorkflowFixture.job("build", .running)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [job])
        reader.snapshots = try [.success(WorkflowFixture.snapshot([suite]))]
        let compiled = try ForgeWorkflowStep(number: 1, name: "Compile", outcome: .succeeded)
        reader.stepPage = try ForgeWorkflowPage(items: [compiled], nextCursor: ForgePageCursor("next"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let deadline = now.addingTimeInterval(90)
        reader.moreStepsFailure = ForgeWorkflowInspectionError.rateLimited(until: deadline)
        let service = WorkflowFixture.service(reader, now: { now })
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        defer { window.close() }
        view.start()
        waitUntil { view.inspection != nil }
        let node = try XCTUnwrap(view.roots.first?.children.first)
        view.outlineView.expandItem(node)
        let cooldown = "Rate limited until \(deadline.formatted(date: .omitted, time: .shortened))"
        waitUntil { node.stepChildren.count == 1 && view.statusLabel.stringValue == cooldown }
        guard case let .step(step) = node.children.first?.kind else { return XCTFail("Expected the completed step") }
        let messages = node.children.compactMap { child -> String? in
            guard case let .message(message) = child.kind else { return nil }
            return message
        }
        XCTAssertEqual(step, compiled)
        XCTAssertEqual(messages, ["Some steps could not be loaded: GitHub is rate limiting requests.", "Collapse and reopen after the rate limit to try again."])
        XCTAssertEqual(view.refreshButton.toolTip, cooldown)
        XCTAssertTrue(node.loadsStepsOnExpand)
        XCTAssertNil(service.cachedSteps(of: job))
        try attachScreenshot(of: view, named: "Workflow Checks - Partial Steps Cooldown")
    }

    func testZeroRetryAfterOffersExplicitStepRetryWithoutPausingCredential() async throws {
        let job = try WorkflowFixture.job("build", .running)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [job])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let metadata = GitHubRateLimitParser.parse(
            statusCode: 403, headers: ["Retry-After": "0", "X-RateLimit-Remaining": "5", "X-RateLimit-Reset": "1800003000"],
            receivedAt: now
        )
        let failure = GitHubReadError.rateLimited(GitHubResponseMetadata(statusCode: 403, rateLimit: metadata))
        for laterPage in [false, true] {
            let reader = FakeReader()
            reader.snapshots = try [.success(WorkflowFixture.snapshot([suite]))]
            if laterPage {
                reader.stepPage = try ForgeWorkflowPage(
                    items: [ForgeWorkflowStep(number: 1, name: "Compile", outcome: .succeeded)], nextCursor: ForgePageCursor("next")
                )
                reader.moreStepsFailure = failure
            } else {
                reader.beforeReturningSteps = { throw failure }
            }
            let service = WorkflowFixture.service(reader, now: { now })
            let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
            let window = host(view)
            defer { window.close() }
            view.start()
            try await waitForView { view.inspection != nil }
            let node = try XCTUnwrap(view.roots.first?.children.first)
            view.outlineView.expandItem(node)
            try await waitForView {
                guard case let .message(message) = node.children.last?.kind else { return false }
                return message == "Collapse and reopen to try again."
            }
            let deadline = await service.cooldowns.waitingDeadline(for: service.credential, at: now)
            XCTAssertNil(deadline)
            XCTAssertTrue(view.refreshButton.isEnabled)
            XCTAssertEqual(reader.stepReads, 1)
            XCTAssertEqual(node.stepChildren.count, laterPage ? 1 : 0)
            if !laterPage {
                try attachScreenshot(of: view, named: "Workflow Checks - Manual Step Retry")
            }

            reader.beforeReturningSteps = nil
            reader.moreStepsFailure = nil
            reader.stepPage = try ForgeWorkflowPage(items: [ForgeWorkflowStep(number: 1, name: "Build", outcome: .succeeded)])
            view.outlineView.collapseItem(node)
            view.outlineView.expandItem(node)
            try await waitForView {
                guard case let .step(step) = node.children.first?.kind else { return false }
                return step.name == "Build"
            }
            XCTAssertEqual(reader.stepReads, 2)
        }
    }

    private func waitForView(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for the Checks view", file: file, line: line)
    }

    func testFailedPaginationLeavesAVisibleStepRetryForTheRetainedJob() throws {
        let reader = FakeReader()
        let job = try WorkflowFixture.job("build", .running)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [job])
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([suite], next: ForgePageCursor("suites"))),
            .failure(ForgeWorkflowInspectionError.readFailed("Pagination failed")),
        ]
        let stepGate = StepReadGate()
        reader.beforeReturningSteps = { try await stepGate.wait() }
        let service = WorkflowFixture.service(reader)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        defer {
            stepGate.finish(.failure(CancellationError()))
            window.close()
        }
        view.start()
        waitUntil { view.inspection != nil }
        let node = try XCTUnwrap(view.roots.first?.children.first)
        view.outlineView.expandItem(node)
        waitUntil { stepGate.isWaiting }
        view.loadMore(nil)
        waitUntil { view.statusLabel.stringValue.contains("Pagination failed") }
        XCTAssertIdentical(view.roots.first?.children.first, node)
        reader.beforeReturningSteps = nil
        stepGate.finish(.failure(ForgeWorkflowInspectionError.readFailed("Earlier step result")))
        waitUntil { node.loadsStepsOnExpand }
        guard case let .message(message) = node.children.first?.kind,
              case let .message(retry) = node.children.last?.kind
        else {
            return XCTFail("Expected a visible retry message")
        }
        XCTAssertEqual(message, "Couldn’t load steps: Earlier step result")
        XCTAssertEqual(retry, "Collapse and reopen to try again.")
        XCTAssertTrue(view.statusLabel.stringValue.contains("Pagination failed"))
        XCTAssertTrue(view.outlineView.isItemExpanded(node))
        try attachScreenshot(of: view, named: "Workflow Checks - Retry Steps After Pagination")
        view.outlineView.collapseItem(node)
        view.outlineView.expandItem(node)
        waitUntil {
            guard case let .message(message) = node.children.first?.kind else { return false }
            return message == "No steps"
        }
        XCTAssertEqual(reader.stepReads, 2)
    }

    func testFailedPaginationKeepsASuccessfulStepReadForTheRetainedJob() throws {
        let reader = FakeReader()
        let job = try WorkflowFixture.job("build", .running)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [job])
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([suite], next: ForgePageCursor("suites"))),
            .failure(ForgeWorkflowInspectionError.readFailed("Pagination failed")),
        ]
        reader.stepPage = try ForgeWorkflowPage(items: [ForgeWorkflowStep(number: 1, name: "Compile", outcome: .succeeded)])
        let gate = StepReadGate()
        reader.beforeReturningSteps = { try await gate.wait() }
        let service = WorkflowFixture.service(reader)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        defer {
            gate.finish(.failure(CancellationError()))
            window.close()
        }
        view.start()
        waitUntil { view.inspection != nil }
        let node = try XCTUnwrap(view.roots.first?.children.first)
        view.outlineView.expandItem(node)
        waitUntil { gate.isWaiting }
        view.loadMore(nil)
        waitUntil { view.statusLabel.stringValue.contains("Pagination failed") }
        gate.finish(.success(()))
        waitUntil {
            guard case let .step(step) = node.children.first?.kind else { return false }
            return step.name == "Compile"
        }
        XCTAssertIdentical(view.roots.first?.children.first, node)
        XCTAssertEqual(reader.stepReads, 1)
    }

    func testFailedRefreshRevokesAPreviousStepReadForTheRetainedJob() throws {
        let reader = FakeReader()
        let job = try WorkflowFixture.job("build", .running)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [job])
        reader.snapshots = try [.success(WorkflowFixture.snapshot([suite])), .failure(ForgeWorkflowInspectionError.readFailed("Refresh failed"))]
        reader.stepPage = try ForgeWorkflowPage(items: [ForgeWorkflowStep(number: 1, name: "Old step", outcome: .succeeded)])
        let gate = StepReadGate()
        reader.beforeReturningSteps = { try await gate.wait() }
        let service = WorkflowFixture.service(reader)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        defer {
            gate.finish(.failure(CancellationError()))
            window.close()
        }
        view.start()
        waitUntil { view.inspection != nil }
        let node = try XCTUnwrap(view.roots.first?.children.first)
        view.outlineView.expandItem(node)
        waitUntil { gate.isWaiting }
        view.refresh(nil)
        waitUntil { view.statusLabel.stringValue.contains("Refresh failed") }
        gate.finish(.success(()))
        waitUntil { node.loadsStepsOnExpand }
        XCTAssertIdentical(view.roots.first?.children.first, node)
        XCTAssertTrue(node.stepChildren.isEmpty)
        XCTAssertNil(service.cachedSteps(of: job))
    }

    func testFailedLaterStepPageRetainsThePartialResultWithoutCachingIt() async throws {
        let reader = FakeReader()
        let job = try WorkflowFixture.job("build", .running)
        let step = try ForgeWorkflowStep(number: 1, name: "Compile", outcome: .succeeded)
        reader.stepPage = try ForgeWorkflowPage(items: [step], nextCursor: ForgePageCursor("next"))
        let failure = ForgeWorkflowInspectionError.readFailed("Second step page failed")
        reader.moreStepsFailure = failure
        let service = WorkflowFixture.service(reader)
        let first = try await service.steps(of: job)
        XCTAssertEqual(first.steps, [step])
        XCTAssertFalse(first.isComplete)
        XCTAssertEqual(first.failure, failure)
        XCTAssertNil(service.cachedSteps(of: job))
        reader.moreStepsFailure = nil
        reader.moreStepPages = try [ForgeWorkflowPage(items: [])]
        let complete = try await service.steps(of: job)
        XCTAssertEqual(complete.steps, [step])
        XCTAssertTrue(complete.isComplete)
        XCTAssertEqual(service.cachedSteps(of: job), complete)
    }

    func testStepThrottleFromAReplacedOutlinePausesBothViewsUsingTheSameCredential() throws {
        let reader = FakeReader()
        let siblingReader = FakeReader()
        let otherReader = FakeReader()
        let job = try WorkflowFixture.job("build", .running)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [job])
        let snapshot = try WorkflowFixture.snapshot([suite], next: ForgePageCursor("next"))
        reader.snapshots = [.success(snapshot), .success(snapshot)]
        siblingReader.snapshots = [.success(snapshot)]
        otherReader.snapshots = [.success(snapshot)]
        siblingReader.stepPage = try ForgeWorkflowPage(items: [ForgeWorkflowStep(number: 1, name: "Cached build step", outcome: .succeeded)])
        let gate = StepReadGate()
        reader.beforeReturningSteps = { try await gate.wait() }
        let registry = ForgeCredentialCooldownRegistry()
        let same = WorkflowFixture.credential
        let replacement = try ForgeCredentialReference(accountID: same.accountID, credentialID: same.credentialID, generation: ForgeCredentialGeneration(2))
        let service = WorkflowFixture.service(reader, registry: registry)
        let siblingService = WorkflowFixture.service(siblingReader, registry: registry)
        let otherService = WorkflowFixture.service(otherReader, credential: replacement, registry: registry)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let sibling = try ForgeWorkflowChecksView(service: siblingService, pullRequest: WorkflowFixture.pullRequest())
        let other = try ForgeWorkflowChecksView(service: otherService, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        let siblingWindow = host(sibling)
        let otherWindow = host(other)
        defer {
            gate.finish(.failure(CancellationError()))
            window.close()
            siblingWindow.close()
            otherWindow.close()
        }
        view.start()
        sibling.start()
        other.start()
        waitUntil { view.inspection != nil && sibling.inspection != nil && other.inspection != nil }
        Task {
            do {
                _ = try await siblingService.steps(of: job)
            } catch {
                XCTFail("Could not populate the step cache: \(error)")
            }
        }
        waitUntil { siblingService.cachedSteps(of: job) != nil }
        let original = try XCTUnwrap(view.roots.first?.children.first)
        view.outlineView.expandItem(original)
        waitUntil { gate.isWaiting }
        view.refresh(nil)
        waitUntil { view.refreshButton.isEnabled && view.roots.first?.children.first !== original }
        let current = try XCTUnwrap(view.roots.first?.children.first)
        reader.beforeReturningSteps = nil
        gate.finish(.failure(ForgeWorkflowInspectionError.rateLimited(until: nil)))
        waitUntil { !view.refreshButton.isEnabled && !sibling.refreshButton.isEnabled }
        XCTAssertFalse(view.loadMoreButton.isEnabled)
        XCTAssertTrue(other.refreshButton.isEnabled)

        view.outlineView.expandItem(current)
        let cached = try XCTUnwrap(sibling.roots.first?.children.first)
        sibling.outlineView.expandItem(cached)
        guard case let .step(step) = cached.children.first?.kind else {
            return XCTFail("Cached steps should be available on expansion during cooldown")
        }
        XCTAssertEqual(step.name, "Cached build step")
        XCTAssertEqual(reader.stepReads, 1)
        XCTAssertEqual(siblingReader.stepReads, 1)
        try attachScreenshot(of: sibling, named: "Workflow Checks - Cached Steps During Credential Cooldown")
    }

    func testChecksKeepLoadingStatusWhileAnotherReadLimitsTheCredential() throws {
        let reader = FakeReader()
        reader.snapshots = try [.success(WorkflowFixture.snapshot([]))]
        let read = StepReadGate()
        reader.beforeReturning = { try? await read.wait() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let service = WorkflowFixture.service(reader, now: { now })
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        defer {
            read.finish(.failure(CancellationError()))
            window.close()
        }
        view.start()
        waitUntil { read.isWaiting }
        Task {
            await service.cooldowns.register(ForgeCredentialCooldown(credential: service.credential, deadline: now.addingTimeInterval(60)))
        }
        waitUntil { view.refreshButton.toolTip?.hasPrefix("Rate limited until") == true }
        XCTAssertEqual(view.statusLabel.stringValue, "Loading checks…")
        try attachScreenshot(of: view, named: "Workflow Checks - In Flight During Credential Cooldown")
        read.finish(.success(()))
        waitUntil { view.inspection != nil && view.statusLabel.stringValue.hasPrefix("Rate limited until") }
    }

    func testFirstLoadKeepsARefreshInstructionWhenTheCooldownEnds() throws {
        let reader = FakeReader()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let deadline = now.addingTimeInterval(30)
        reader.snapshots = [.failure(ForgeWorkflowInspectionError.rateLimited(until: deadline))]
        let service = WorkflowFixture.service(reader, now: { now })
        var sleep: CheckedContinuation<Void, Never>?
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest()) { _ in
            await withCheckedContinuation { sleep = $0 }
        }
        let window = host(view)
        defer {
            sleep?.resume()
            window.close()
        }
        view.start()
        waitUntil { sleep != nil && !view.refreshButton.isEnabled }
        view.refresh(nil)
        now = deadline
        let resume = try XCTUnwrap(sleep)
        sleep = nil
        resume.resume()
        waitUntil { view.refreshButton.isEnabled && view.statusLabel.stringValue.contains("Choose Refresh") }
        XCTAssertEqual(reader.reads.count, 1, "Expiry makes Retry available without starting a read")
        XCTAssertNil(view.inspection)
        try attachScreenshot(of: view, named: "Workflow Checks - Refresh Available After Cooldown")
    }

    func testChecksKeepTheSharedPauseWhileOfflineUntilItExpires() async throws {
        let reader = FakeReader()
        let gate = GitHubMutationSessionGate()
        let registry = ForgeCredentialCooldownRegistry(sessionGate: gate)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let deadline = now.addingTimeInterval(60)
        let pullRequest = try WorkflowFixture.pullRequest()
        let cachedJob = try WorkflowFixture.job("cached", .failed)
        let uncachedJob = try WorkflowFixture.job("uncached", .failed, job: 556)
        let suite = try WorkflowFixture.suite("ci", .failed, jobs: [cachedJob, uncachedJob])
        reader.snapshots = try [.success(WorkflowFixture.snapshot([suite], next: ForgePageCursor("more")))]
        reader.stepPage = try ForgeWorkflowPage(items: [ForgeWorkflowStep(number: 1, name: "Cached step", outcome: .failed)])
        let service = WorkflowFixture.service(reader, registry: registry, now: { now })
        _ = try await service.inspect(pullRequest)
        _ = try await service.steps(of: cachedJob)
        await gate.setOffline(true)
        await registry.register(ForgeCredentialCooldown(credential: service.credential, deadline: deadline))

        var sleep: CheckedContinuation<Void, Never>?
        let inspector = ForgeWorkflowChecksView(service: service, pullRequest: pullRequest) { _ in
            await withCheckedContinuation { sleep = $0 }
        }
        let attention = ForgeWorkflowChecksSheet(service: service, pullRequest: pullRequest)
        let window = host(inspector)
        defer {
            now = deadline
            sleep?.resume()
            attention.panel.orderOut(nil)
            window.close()
        }
        inspector.start()
        attention.checks.start()
        try await waitForAsyncState("Both Checks surfaces should show the offline cooldown") {
            sleep != nil && !inspector.refreshButton.isEnabled && !attention.checks.refreshButton.isEnabled
        }
        guard sleep != nil else { return }

        for view in [inspector, attention.checks] {
            XCTAssertTrue(view.statusLabel.stringValue.hasPrefix("Rate limited until"))
            XCTAssertFalse(view.loadMoreButton.isEnabled)
            let jobs = try XCTUnwrap(view.roots.first?.children)
            let cached = try XCTUnwrap(jobs.first)
            let uncached = try XCTUnwrap(jobs.last)
            view.outlineView.expandItem(cached)
            view.outlineView.expandItem(uncached)
            guard case let .step(step) = cached.children.first?.kind else {
                return XCTFail("Cached steps should remain available while offline and paused")
            }
            XCTAssertEqual(step.name, "Cached step")
        }
        XCTAssertEqual(reader.stepReads, 1)
        do {
            _ = try await service.steps(of: uncachedJob)
            XCTFail("A fresh read should be blocked by the shared pause")
        } catch {
            XCTAssertEqual(error as? ForgeWorkflowInspectionError, .rateLimited(until: deadline))
        }
        XCTAssertEqual(reader.stepReads, 1)
        try attachScreenshot(of: window, named: "Workflow Checks - Shared Cooldown While Offline")

        now = deadline
        let resume = try XCTUnwrap(sleep)
        sleep = nil
        resume.resume()
        try await waitForAsyncState("Refresh should become available at expiry") { inspector.refreshButton.isEnabled }
        XCTAssertEqual(reader.reads.count, 1)
        let environment = await gate.environment(for: service.credential, at: now)
        XCTAssertEqual(environment, .offline)
    }

    @MainActor
    private final class StepReadGate {
        private var pending: CheckedContinuation<Void, Error>?
        private var terminal: Result<Void, Error>?

        var isWaiting: Bool {
            pending != nil
        }

        func wait() async throws {
            if let terminal {
                return try terminal.get()
            }
            try await withCheckedThrowingContinuation { pending = $0 }
        }

        func finish(_ result: Result<Void, Error>) {
            terminal = result
            pending?.resume(with: result)
            pending = nil
        }
    }

    func testChecksViewLoadsMoreSuitesAndJobsAndReportsFailures() throws {
        let reader = FakeReader()
        let suite = try WorkflowFixture.suite("ci", .running, jobs: [WorkflowFixture.job("build", .running)], nextJobs: ForgePageCursor("jobs"))
        reader.snapshots = try [
            .success(WorkflowFixture.snapshot([suite], next: ForgePageCursor("suites"))),
            .success(WorkflowFixture.snapshot([WorkflowFixture.suite("deploy", .queued, run: .notRequested)])),
            .failure(GitHubReadError.malformedResponse),
        ]
        reader.jobPages = try [ForgeWorkflowPage(items: [WorkflowFixture.job("test", .queued, job: 556)])]
        let service = WorkflowFixture.service(reader)
        let view = try ForgeWorkflowChecksView(service: service, pullRequest: WorkflowFixture.pullRequest())
        let window = host(view)
        view.load(refresh: false)
        waitUntil { view.inspection != nil }
        XCTAssertTrue(view.loadMoreButton.isEnabled)
        XCTAssertEqual(view.loadMoreButton.title, "Load More")
        view.loadMore(nil)
        waitUntil { view.roots.count == 2 }

        let ciRow = view.outlineView.row(forItem: view.roots.first { node in
            if case let .suite(value) = node.kind {
                return value.id == suite.id
            }
            return false
        })
        view.outlineView.selectRowIndexes(IndexSet(integer: ciRow), byExtendingSelection: false)
        XCTAssertEqual(view.loadMoreButton.title, "Load More Jobs")
        view.loadMore(nil)
        waitUntil {
            view.roots.contains { node in
                guard case let .suite(value) = node.kind else { return false }
                return value.id == suite.id && value.jobs.items.count == 2
            }
        }

        view.refresh(nil)
        waitUntil { view.statusLabel.stringValue.hasPrefix("Couldn’t load checks") }
        XCTAssertTrue(view.refreshButton.isEnabled)
        window.close()
    }

    func testFailedJobsSheetHostsTheChecksAndCloses() throws {
        let reader = FakeReader()
        reader.snapshots = try [.success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed, jobs: [WorkflowFixture.job("build", .failed)])]))]
        let service = WorkflowFixture.service(reader)
        let sheet = try ForgeWorkflowChecksSheet(service: service, pullRequest: WorkflowFixture.pullRequest())
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        var closed = false
        sheet.present(for: parent) { closed = true }
        XCTAssertTrue(parent.attachedSheet === sheet.panel)
        XCTAssertEqual(sheet.panel.accessibilityIdentifier(), "GitX.Workflows.Sheet")
        waitUntil { sheet.checks.inspection != nil }
        try attachScreenshot(of: XCTUnwrap(sheet.panel.contentView), named: "Workflow Checks - Attention Failed Jobs Sheet")
        sheet.done(nil)
        waitUntil { closed }
        XCTAssertNil(parent.attachedSheet)
        parent.close()
    }

    // MARK: Inspector

    func testInspectorReplacesTheChecksRowWithWorkflowRunsForItsRepository() throws {
        let router = RecordingRouter()
        let controller = try ForgeReadInspectorViewController(
            markdownRenderer: PlainMarkdown(),
            avatarRenderer: PlainAvatars(),
            destinationRouter: router,
            defaultRevision: .branch(ForgeRefName("main"))
        )
        func presentation(_ pullRequest: ForgePullRequestSummary, legacyStatus: Bool = false) throws -> ForgeReadInspectorPresentation {
            try ForgeReadInspectorPresentation(
                item: .pullRequest(pullRequest),
                title: pullRequest.title,
                subtitle: "Pull Request #42 • Open",
                author: nil,
                metadata: [
                    ForgeReadInspectorMetadata(title: "Author", value: "Deleted user", isUnavailable: false),
                    ForgeReadInspectorMetadata(
                        title: "Checks", value: legacyStatus ? "Jenkins: Failed" : "build: Failed", isUnavailable: false,
                        kind: legacyStatus ? .checksWithCommitStatuses : .checks
                    ),
                ],
                bodyMarkdown: nil,
                bodyUnavailableMessage: "No description",
                timeline: [],
                timelineUnavailableMessage: nil,
                nextTimelineCursor: nil,
                nextCheckCursor: ForgePageCursor("checks"),
                isMutationStateFresh: true,
                freshnessMessage: nil
            )
        }
        func texts() -> [String] {
            func collect(_ view: NSView) -> [String] {
                guard !view.isHidden else { return [] }
                let own = (view as? NSTextField).map { [$0.stringValue] } ?? (view as? NSButton).map { [$0.title] } ?? []
                return own + view.subviews.flatMap(collect)
            }
            return collect(controller.view)
        }

        try controller.apply(presentation(WorkflowFixture.pullRequest()))
        XCTAssertNil(controller.workflowChecksView)
        XCTAssertTrue(texts().contains("build: Failed"), "Without a workflow reader the checks stay one Details row")
        XCTAssertTrue(texts().contains("Load More Checks"))

        let reader = FakeReader()
        reader.snapshots = try [.success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .failed, jobs: [WorkflowFixture.job("build", .failed)])]))]
        controller.workflowInspector = WorkflowFixture.service(reader)
        try controller.apply(presentation(WorkflowFixture.pullRequest()))
        let checks = try XCTUnwrap(controller.workflowChecksView)
        XCTAssertTrue(texts().contains("build: Failed"))
        XCTAssertTrue(texts().contains("Load More Checks"))
        waitUntil { checks.inspection != nil }
        XCTAssertFalse(texts().contains("build: Failed"))
        XCTAssertTrue(texts().contains("Load More Checks"), "Later summary pages can contain status contexts")
        checks.rerunFailedJobs(nil)
        XCTAssertEqual(router.browser, try [.workflowRun(WorkflowFixture.repository, ForgeWorkflowRunID(777))])
        try controller.openWorkflowTarget(.url(XCTUnwrap(URL(string: "https://lint.example/1"))))
        XCTAssertEqual(router.links.count, 1)
        let window = host(controller.view, size: NSSize(width: 420, height: 640))
        try attachScreenshot(of: controller.view, named: "Workflow Checks - Pull Request Inspector")

        reader.snapshots = [.failure(URLError(.notConnectedToInternet))]
        checks.load(refresh: true)
        waitUntil { checks.statusLabel.stringValue.hasPrefix("Couldn’t load checks:") }
        XCTAssertTrue(texts().contains("build: Failed"))
        XCTAssertTrue(texts().contains("Load More Checks"))

        reader.snapshots = try [.success(WorkflowFixture.snapshot([WorkflowFixture.suite("ci", .succeeded)]))]
        try controller.apply(presentation(WorkflowFixture.pullRequest(), legacyStatus: true), refreshWorkflowChecks: true)
        let refreshed = try XCTUnwrap(controller.workflowChecksView)
        waitUntil { refreshed.inspection?.snapshot.suites.items.first?.outcome == .succeeded }
        XCTAssertTrue(texts().contains("Jenkins: Failed"))
        XCTAssertTrue(texts().contains("Load More Checks"))

        try controller.apply(presentation(WorkflowFixture.pullRequest(repository: WorkflowFixture.other)))
        XCTAssertNil(controller.workflowChecksView, "Another repository's pull request keeps the Details row")
        window.close()
    }
}

/// Fails every request, so a read that unexpectedly reaches the transport never touches the network.
// swift6-safety-justification: URLProtocol owns request delivery, and this protocol keeps no mutable state.
private final class WorkflowNoNetworkURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
