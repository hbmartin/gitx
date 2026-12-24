import AppKit
import Darwin
import ForgeKit
import GitHubForgeAdapter
@testable import class GitX.AccessibilityAnnouncer
@testable import class GitX.ForgeRepositoryCloneApplicationController
@testable import class GitX.ForgeRepositoryCloneSheetController
@testable import struct GitX.RepositoryForgeCloneCatalog
@testable import enum GitX.RepositoryForgeCloneCatalogPresenter
@testable import protocol GitX.RepositoryForgeCloneCatalogServing
@testable import struct GitX.RepositoryForgeCloneCatalogUnavailable
@testable import struct GitX.RepositoryForgeCloneChoice
@testable import struct GitX.RepositoryForgeCloneDestination
@testable import struct GitX.RepositoryForgeCloneDestinationKey
@testable import enum GitX.RepositoryForgeCloneDestinationPresenter
@testable import struct GitX.RepositoryForgeCloneDestinationProbe
@testable import enum GitX.RepositoryForgeCloneError
@testable import struct GitX.RepositoryForgeCloneExecutionPlan
@testable import struct GitX.RepositoryForgeCloneExecutor
@testable import struct GitX.RepositoryForgeClonePath
@testable import enum GitX.RepositoryForgeClonePickerReuse
@testable import class GitX.RepositoryForgeCloneProbeGate
@testable import struct GitX.RepositoryForgeCloneReceipt
@testable import enum GitX.RepositoryForgeCloneURLPolicy
@testable import enum GitX.RepositoryForgeProcessError
@testable import protocol GitX.RepositoryPullRequestGitCommandRunning
import Synchronization
import XCTest

private extension XCTestCase {
    /// Fails and throws instead of hanging when the expectations are not met in time.
    func waitForBoundedExpectations(
        _ expectations: [XCTestExpectation],
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let result = await XCTWaiter.fulfillment(of: expectations, timeout: timeout)
        guard result != .completed else { return }
        let descriptions = expectations.map(\.expectationDescription).joined(separator: ", ")
        let outcome = switch result {
        case .timedOut: "timed out after \(timeout) s"
        case .incorrectOrder: "was fulfilled out of order"
        case .invertedFulfillment: "fulfilled an inverted expectation"
        case .interrupted: "was interrupted"
        default: "ended with XCTWaiter result \(result.rawValue)"
        }
        XCTFail("Waiting for \(descriptions) \(outcome)", file: file, line: line)
        throw XCTestError(result == .timedOut ? .timeoutWhileWaiting : .failureWhileWaiting)
    }

    /// Order the fixture window before asking Launch Services to restore its foreground state.
    @MainActor
    func activateTestHost(focusing window: NSWindow, file: StaticString = #filePath, line: UInt = #line) async throws {
        window.makeKeyAndOrderFront(nil)
        let focused = await waitForWorktreeTestCondition(
            { NSApp.isActive && window.isKeyWindow }, restoreForegroundFor: window, file: file, line: line
        )
        guard focused else {
            XCTFail("The visible test window did not become active and key", file: file, line: line)
            throw XCTestError(.timeoutWhileWaiting)
        }
    }
}

final class RepositoryPullRequestWorkflowAppTests: XCTestCase {
    @MainActor
    func testLocalPullRequestFixtureIgnoresInheritedGitDirectoryAndIndex() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX-Hostile-Location-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let foreignGitDirectory = root.appendingPathComponent("foreign.git")
        let foreignIndex = root.appendingPathComponent("foreign-index")
        var inherited = ProcessInfo.processInfo.environment
        inherited["GIT_DIR"] = foreignGitDirectory.path
        inherited["GIT_INDEX_FILE"] = foreignIndex.path
        let fixture = try LocalPullRequestRepositoryFixture(remoteURL: "https://github.com/example/fixture.git", inheritedEnvironment: inherited)
        defer { fixture.cleanup() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".git/HEAD").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: foreignGitDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: foreignIndex.path))
        XCTAssertEqual(try fixture.repository.outputOfTask(withArguments: ["show", "HEAD:tracked.txt"]), "fixture")
    }

    @MainActor
    func testLocalPullRequestFixtureIgnoresInheritedHooksSigningTemplatesAndInjectedConfiguration() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX-Hostile-Config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hooks = root.appendingPathComponent("hooks", isDirectory: true)
        let template = root.appendingPathComponent("template", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: template, withIntermediateDirectories: true)
        try "inherited-template\n".write(to: template.appendingPathComponent("inherited-template-marker"), atomically: true, encoding: .utf8)
        let hook = hooks.appendingPathComponent("pre-commit")
        try "#!/bin/sh\nprintf inherited-hook >\"$GITX_FIXTURE_HOOK_MARKER\"\nexit 9\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let signingProgram = root.appendingPathComponent("signing-program")
        try "#!/bin/sh\nprintf inherited-signing >\"$GITX_FIXTURE_SIGNING_MARKER\"\nexit 9\n".write(to: signingProgram, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: signingProgram.path)
        let configuration = root.appendingPathComponent("gitconfig")
        try """
        [core]
            hooksPath = \(hooks.path)
        [commit]
            gpgsign = true
        [tag]
            gpgsign = true
        [gpg]
            program = \(signingProgram.path)
        [init]
            templateDir = \(template.path)
        """.write(to: configuration, atomically: true, encoding: .utf8)
        let hookMarker = root.appendingPathComponent("hook-ran")
        let signingMarker = root.appendingPathComponent("signing-ran")
        var inherited = ProcessInfo.processInfo.environment
        inherited["GIT_CONFIG_GLOBAL"] = configuration.path
        inherited["GIT_CONFIG_SYSTEM"] = configuration.path
        inherited["GIT_CONFIG_NOSYSTEM"] = "0"
        inherited["GIT_CONFIG_COUNT"] = "1"
        inherited["GIT_CONFIG_KEY_0"] = "core.hooksPath"
        inherited["GIT_CONFIG_VALUE_0"] = hooks.path
        inherited["GIT_CONFIG_PARAMETERS"] = "'commit.gpgsign=true'"
        inherited["GITX_FIXTURE_HOOK_MARKER"] = hookMarker.path
        inherited["GITX_FIXTURE_SIGNING_MARKER"] = signingMarker.path
        let fixture = try LocalPullRequestRepositoryFixture(remoteURL: "https://github.com/example/fixture.git", inheritedEnvironment: inherited)
        defer { fixture.cleanup() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: hookMarker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: signingMarker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".git/inherited-template-marker").path))
        XCTAssertEqual(try fixture.repository.outputOfTask(withArguments: ["log", "-1", "--format=%s"]), "Fixture")
    }

    func testPostPushBrowserSuggestionRequiresUnavailableNativeCreationAndPreservesUncheckedSilence() {
        XCTAssertTrue(RepositoryPostPushBrowserSuggestionPolicy.shouldOpen(
            nativeCreationWasAvailable: false,
            explicitlySuppressed: false
        ))
        XCTAssertFalse(
            RepositoryPostPushBrowserSuggestionPolicy.shouldOpen(
                nativeCreationWasAvailable: true,
                explicitlySuppressed: false
            ),
            "Availability suppresses the legacy side effect even when the native checkbox is unchecked"
        )
        XCTAssertFalse(RepositoryPostPushBrowserSuggestionPolicy.shouldOpen(
            nativeCreationWasAvailable: false,
            explicitlySuppressed: true
        ))
    }

    func testUnavailableCloneCatalogReportsUnavailableInsteadOfAnEmptyCatalog() async {
        let service = UnavailableRepositoryForgeCloneCatalogService()
        let error = await capturedError {
            try await service.cloneCatalogs()
        }
        XCTAssertEqual(error as? RepositoryPullRequestServiceError, .nativeCreationUnavailable)
    }

    func testUnavailableMutationServiceFailsClosedForEveryOperation() async throws {
        let fixture = try PullRequestAppFixture()
        let service = UnavailableRepositoryPullRequestMutationService()
        let operations: Set<ForgeOperation> = [
            .createPullRequest,
            .editPullRequest,
            .syncFork,
        ]
        let capabilities = try await service.capabilities(
            accountID: fixture.accountID,
            repository: fixture.repository,
            operations: operations
        )
        XCTAssertEqual(
            capabilities,
            Dictionary(uniqueKeysWithValues: operations.map {
                ($0, .unavailable(.unsupportedProviderOperation))
            })
        )

        let preparationError = await capturedError {
            try await service.prepareCreation(
                repository: fixture.repository,
                localBranch: fixture.head.name,
                localHead: fixture.head.commit
            )
        }
        let createError = await capturedError {
            try await service.createPullRequest(
                accountID: fixture.accountID,
                form: XCTUnwrap(fixture.preparation().initialForms().forms.first)
            )
        }
        let editError = await capturedError {
            try await service.editPullRequest(
                accountID: fixture.accountID,
                edit: ForgePullRequestEdit(
                    snapshot: ForgePullRequestEditableSnapshot(
                        repository: fixture.repository,
                        number: ForgeItemNumber(42),
                        title: "Server title",
                        bodyMarkdown: "Server body",
                        updatedAt: Date(timeIntervalSince1970: 1)
                    ),
                    title: "Unavailable",
                    bodyMarkdown: "Unavailable"
                )
            )
        }
        let syncError = await capturedError {
            try await service.syncFork(
                accountID: fixture.accountID,
                plan: ForgeSyncForkPlan(
                    fork: fixture.fork,
                    parent: fixture.repository,
                    branch: fixture.base.name,
                    localFetchRemoteName: "origin"
                )
            )
        }
        for error in [preparationError, createError, editError, syncError] {
            XCTAssertEqual(error as? RepositoryPullRequestServiceError, .nativeCreationUnavailable)
        }
    }

    func testPushProgressStartPolicyTerminatesFailedPresentationWithoutClosingSuccessfulStart() {
        XCTAssertEqual(RepositoryPushProgressStartPolicy.terminalEvent(didStart: false), .failed)
        XCTAssertNil(RepositoryPushProgressStartPolicy.terminalEvent(didStart: true))
    }

    func testRejectedPushContextUsesOneValidTerminalFailureTransition() throws {
        let fixture = try PullRequestAppFixture()
        let preparation = try fixture.preparation(branchAlreadyPushed: false)
        let form = try XCTUnwrap(preparation.initialForms().forms.first)
        let intent = try ForgePushPullRequestIntent(
            form: form,
            draftIdentity: RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        )
        let events = RepositoryPushProgressStartPolicy.rejectedEvents(
            createPullRequestSelected: true
        )
        XCTAssertEqual(events, [.began(createPullRequestSelected: true), .failed])
        XCTAssertEqual(events.filter(\.isTerminal).count, 1)

        var flow = RepositoryPullRequestPushFlow()
        try flow.beginOrdinaryPush(intent: intent)
        for event in events {
            switch event {
            case let .began(selected):
                try flow.pushBegan(createPullRequestSelected: selected)
            case .failed:
                try flow.pushFailed()
            case .succeeded:
                try flow.pushSucceeded()
            case .cancelled:
                try flow.pushCancelled()
            }
        }
        XCTAssertEqual(flow.state, .draftPreserved(intent))
        XCTAssertFalse(flow.isActive)
        try flow.beginOrdinaryPush(intent: intent)
        XCTAssertTrue(flow.isActive)
    }

    func testApplicationPushFlowRejectsOverlappingIntentWithoutCrossPairing() throws {
        let fixture = try PullRequestAppFixture()
        let preparation = try fixture.preparation(branchAlreadyPushed: false)
        let firstForm = try XCTUnwrap(preparation.initialForms().forms.first)
        let secondForm = try firstForm.editing(
            title: "Second Pull Request",
            bodyMarkdown: firstForm.bodyMarkdown,
            isDraft: firstForm.isDraft
        )
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        let first = try ForgePushPullRequestIntent(form: firstForm, draftIdentity: identity)
        let second = try ForgePushPullRequestIntent(form: secondForm, draftIdentity: identity)
        var flow = RepositoryPullRequestPushFlow()

        try flow.beginOrdinaryPush(intent: first)
        try flow.pushBegan(createPullRequestSelected: true)
        let pushingFirst = flow.state
        XCTAssertThrowsError(try flow.beginOrdinaryPush(intent: second)) {
            XCTAssertEqual($0 as? ForgePullRequestWorkflowError, .invalidTransition)
        }
        XCTAssertEqual(flow.state, pushingFirst)

        try flow.pushSucceeded()
        XCTAssertEqual(flow.createSheetIntent, first)
        XCTAssertThrowsError(try flow.beginNewPullRequest(branchAlreadyPushed: true, intent: second)) {
            XCTAssertEqual($0 as? ForgePullRequestWorkflowError, .invalidTransition)
        }
        XCTAssertEqual(flow.createSheetIntent, first)
    }

    func testPreparationCacheRequiresExactFreshRemoteBindingAccountBranchAndHead() throws {
        let fixture = try PullRequestAppFixture()
        let preparation = try fixture.preparation()
        let form = try XCTUnwrap(preparation.initialForms().forms.first)
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "origin",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let key = try XCTUnwrap(RepositoryPullRequestPreparationCacheKey(
            binding: binding,
            branch: preparation.head.name,
            localHead: preparation.head.commit,
            effectiveRemoteName: "origin",
            effectiveRemoteRepository: preparation.head.repository
        ))
        let expiration = Date(timeIntervalSince1970: 200)
        let cache = RepositoryPullRequestPreparationCache(
            key: key,
            preparation: preparation,
            initialForm: form,
            expiresAt: expiration
        )
        XCTAssertTrue(cache.isExact(for: key, now: Date(timeIntervalSince1970: 199)))
        XCTAssertFalse(cache.isExact(for: key, now: expiration))

        var store = RepositoryPullRequestPreparationCacheStore()
        store.replace(with: cache)
        XCTAssertEqual(
            store.takeExact(for: key, now: Date(timeIntervalSince1970: 199)),
            cache
        )
        XCTAssertNil(store.takeExact(for: key, now: Date(timeIntervalSince1970: 199)))
        store.replace(with: cache)
        XCTAssertNil(store.takeExact(for: key, now: expiration))
        store.replace(with: cache)
        XCTAssertEqual(
            store.takeExact(for: key, now: Date(timeIntervalSince1970: 199)),
            cache
        )

        let differentRemote = try XCTUnwrap(RepositoryPullRequestPreparationCacheKey(
            binding: binding,
            branch: preparation.head.name,
            localHead: preparation.head.commit,
            effectiveRemoteName: "upstream",
            effectiveRemoteRepository: fixture.repository
        ))
        XCTAssertFalse(cache.isExact(for: differentRemote, now: Date(timeIntervalSince1970: 199)))
        store.replace(with: cache)
        XCTAssertNil(store.takeExact(for: differentRemote, now: Date(timeIntervalSince1970: 199)))
        XCTAssertNil(store.takeExact(for: key, now: Date(timeIntervalSince1970: 199)))

        let otherAccount = try ForgeAccountID(forge: fixture.accountID.forge, value: "other")
        let otherBinding = try ForgeRepositoryBinding(
            localRemoteName: "origin",
            primaryRepository: fixture.repository,
            preferredAccount: otherAccount
        )
        let differentAccount = try XCTUnwrap(RepositoryPullRequestPreparationCacheKey(
            binding: otherBinding,
            branch: preparation.head.name,
            localHead: preparation.head.commit,
            effectiveRemoteName: "origin",
            effectiveRemoteRepository: preparation.head.repository
        ))
        XCTAssertFalse(cache.isExact(for: differentAccount, now: Date(timeIntervalSince1970: 199)))

        let differentHead = try XCTUnwrap(RepositoryPullRequestPreparationCacheKey(
            binding: binding,
            branch: preparation.head.name,
            localHead: fixture.baseCommit,
            effectiveRemoteName: "origin",
            effectiveRemoteRepository: preparation.head.repository
        ))
        XCTAssertFalse(cache.isExact(for: differentHead, now: Date(timeIntervalSince1970: 199)))

        let accountlessBinding = try ForgeRepositoryBinding(
            localRemoteName: "origin",
            primaryRepository: fixture.repository
        )
        XCTAssertNil(RepositoryPullRequestPreparationCacheKey(
            binding: accountlessBinding,
            branch: preparation.head.name,
            localHead: preparation.head.commit,
            effectiveRemoteName: "origin",
            effectiveRemoteRepository: preparation.head.repository
        ))
    }

    func testUntrackedPushUsesBoundRemoteWhileExplicitAndTrackingRemotesWin() {
        let untrackedRemoteName = RepositoryPullRequestPushRemotePolicy.effectiveRemoteName(
            requestedRemoteName: nil,
            branchPushRemoteName: nil,
            defaultPushRemoteName: nil,
            trackingRemoteName: nil,
            boundRemoteName: "origin"
        )
        XCTAssertEqual(untrackedRemoteName, "origin")
        let untrackedRemote = PBGitRef(string: kGitXRemoteRefPrefix + (untrackedRemoteName ?? ""))
        XCTAssertTrue(untrackedRemote.isRemote)
        XCTAssertEqual(untrackedRemote.remoteName, "origin")
        XCTAssertEqual(RepositoryPullRequestPushRemotePolicy.effectiveRemoteName(
            requestedRemoteName: nil,
            branchPushRemoteName: nil,
            defaultPushRemoteName: nil,
            trackingRemoteName: "fork",
            boundRemoteName: "origin"
        ), "fork")
        XCTAssertEqual(RepositoryPullRequestPushRemotePolicy.effectiveRemoteName(
            requestedRemoteName: "review",
            branchPushRemoteName: "push-remote",
            defaultPushRemoteName: "default-push",
            trackingRemoteName: "fork",
            boundRemoteName: "origin"
        ), "review")
        XCTAssertEqual(RepositoryPullRequestPushRemotePolicy.effectiveRemoteName(
            requestedRemoteName: nil,
            branchPushRemoteName: "push-remote",
            defaultPushRemoteName: "default-push",
            trackingRemoteName: "fork",
            boundRemoteName: "origin"
        ), "push-remote")
        XCTAssertEqual(RepositoryPullRequestPushRemotePolicy.effectiveRemoteName(
            requestedRemoteName: nil,
            branchPushRemoteName: nil,
            defaultPushRemoteName: "default-push",
            trackingRemoteName: "fork",
            boundRemoteName: "origin"
        ), "default-push")

        XCTAssertEqual(
            RepositoryPullRequestPushRemotePolicy.pushURLArguments(remoteName: "fork"),
            ["remote", "get-url", "--push", "--all", "fork"]
        )
        XCTAssertEqual(
            RepositoryPullRequestPushRemotePolicy.pushRepository(
                rawURLs: "git@github.com:contributor/repo.git\nhttps://github.com/contributor/repo.git\n"
            )?.owner,
            "contributor"
        )
        XCTAssertNil(RepositoryPullRequestPushRemotePolicy.pushRepository(
            rawURLs: "https://github.com/contributor/repo.git\nhttps://github.com/other/repo.git\n"
        ))
        XCTAssertNil(RepositoryPullRequestPushRemotePolicy.pushRepository(
            rawURLs: "https://github.com/contributor/repo.git\nnot a Forge remote\n"
        ))
        XCTAssertNil(RepositoryPullRequestPushRemotePolicy.pushRepository(rawURLs: "\n"))
    }

    func testWindowlessConfirmationCancelsExactlyOnceWithoutActing() {
        var cancellationCount = 0

        let didAct = WindowDialogPresentationPolicy.cancelWithoutPresentation(
            onCancel: { cancellationCount += 1 }
        )

        XCTAssertFalse(didAct)
        XCTAssertEqual(cancellationCount, 1)
    }

    func testApplicationPushFlowPreservesExactIntentAcrossFailureAndReopen() throws {
        let fixture = try PullRequestAppFixture()
        let preparation = try fixture.preparation(branchAlreadyPushed: false)
        let form = try XCTUnwrap(preparation.initialForms().forms.first)
        let intent = try ForgePushPullRequestIntent(
            form: form,
            draftIdentity: RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        )
        var flow = RepositoryPullRequestPushFlow()

        try flow.beginNewPullRequest(branchAlreadyPushed: false, intent: intent)
        XCTAssertEqual(flow.state, .pushSheet(createPullRequestSelected: true, intent: intent))
        try flow.pushBegan(createPullRequestSelected: true)
        try flow.pushFailed()
        XCTAssertEqual(flow.preservedIntent, intent)

        try flow.beginNewPullRequest(branchAlreadyPushed: true, intent: intent)
        XCTAssertEqual(flow.createSheetIntent, intent)
        let destination = try ForgeDestination.pullRequest(fixture.repository, ForgeItemNumber(42))
        try flow.existingPullRequest(destination)
        XCTAssertEqual(flow.state, .completed(destination))
    }

    func testPreparationUsesCommitHeuristicsAndRestoredDraftAlwaysResetsDraftFlag() throws {
        let fixture = try PullRequestAppFixture()
        let preparation = try RepositoryPullRequestCreationPreparation(
            accountID: fixture.accountID,
            repository: fixture.repository,
            base: fixture.base,
            head: fixture.head,
            branchAlreadyPushed: true,
            commitsOldestFirst: [ForgePullRequestCommitSummary(
                id: fixture.headCommit,
                subject: "Native creation",
                body: "Keep local Git authoritative"
            )]
        )
        let initial = try XCTUnwrap(preparation.initialForms().forms.first)
        XCTAssertEqual(initial.title, "Native creation")
        XCTAssertFalse(initial.isDraft)

        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        let draft = try ForgeDraft(
            identity: identity,
            content: ForgeDraftContent(title: "Saved title", body: "Saved body"),
            createdAt: Date(timeIntervalSince1970: 1),
            lastActivityAt: Date(timeIntervalSince1970: 2)
        )
        let restored = try RepositoryPullRequestDraftPolicy.restoredForm(
            preparation: preparation,
            initial: initial.editing(title: initial.title, bodyMarkdown: initial.bodyMarkdown, isDraft: true),
            draft: draft
        )
        XCTAssertEqual(restored.title, "Saved title")
        XCTAssertEqual(restored.bodyMarkdown, "Saved body")
        XCTAssertFalse(restored.isDraft)
    }

    func testEditDraftIdentityIsExactAndRestoresTitleAndBody() throws {
        let fixture = try PullRequestAppFixture()
        let number = try ForgeItemNumber(42)
        let snapshot = try ForgePullRequestEditableSnapshot(
            repository: fixture.repository,
            number: number,
            title: "Server title",
            bodyMarkdown: "Server body",
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        let identity = try RepositoryPullRequestDraftPolicy.editIdentity(
            accountID: fixture.accountID,
            snapshot: snapshot
        )
        XCTAssertEqual(
            identity.destination,
            .pullRequest(repository: fixture.repository, number: number)
        )
        let draft = try ForgeDraft(
            identity: identity,
            content: ForgeDraftContent(title: "Draft title", body: "Draft body"),
            createdAt: Date(timeIntervalSince1970: 2),
            lastActivityAt: Date(timeIntervalSince1970: 3)
        )

        XCTAssertEqual(
            RepositoryPullRequestDraftPolicy.restoredEditContent(snapshot: snapshot, draft: draft),
            ForgeDraftContent(title: "Draft title", body: "Draft body")
        )
    }

    func testCheckoutExecutorRechecksSafetyFetchesExactRefAndCreatesNamedBranchBeforeSwitch() throws {
        let fixture = try PullRequestAppFixture()
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let plan = try fixture.checkoutPlan(addsRemote: true)

        let receipt = try RepositoryPullRequestCheckoutExecutor(runner: runner).execute(plan)

        XCTAssertEqual(receipt.localBranch, plan.localBranch)
        XCTAssertEqual(receipt.fetchedHead, fixture.headCommit)
        XCTAssertEqual(runner.commands.prefix(2).map { $0 }, [
            ["status", "--porcelain=v2", "--untracked-files=normal"],
            ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"],
        ])
        XCTAssertTrue(runner.commands.contains(["fetch", "--no-tags", "github-contributor", plan.fetchRefspec]))
        let branchIndex = try XCTUnwrap(runner.commands.firstIndex(of: [
            "branch", plan.localBranch.value, fixture.headCommit.value,
        ]))
        let switchIndex = try XCTUnwrap(runner.commands.firstIndex(of: ["switch", plan.localBranch.value]))
        XCTAssertLessThan(branchIndex, switchIndex)
    }

    func testCheckoutExecutorDoesNotPersistAnExactRefspecOnAnExistingRemote() throws {
        let fixture = try PullRequestAppFixture()
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let plan = try fixture.checkoutPlan(addsRemote: false)

        _ = try RepositoryPullRequestCheckoutExecutor(runner: runner).execute(plan)

        XCTAssertFalse(runner.commands.contains { $0.first == "config" })
        XCTAssertFalse(runner.commands.contains { $0.starts(with: ["remote", "add"]) })
        XCTAssertTrue(runner.commands.contains([
            "fetch", "--no-tags", plan.remote.name, plan.fetchRefspec,
        ]))
    }

    func testCheckoutExecutorStopsBeforeMutationForDirtyOrInProgressRepository() throws {
        let fixture = try PullRequestAppFixture()
        let dirty = RecordingPullRequestGitRunner(head: fixture.headCommit.value, status: "? untracked")
        XCTAssertThrowsError(try RepositoryPullRequestCheckoutExecutor(runner: dirty).execute(
            fixture.checkoutPlan(addsRemote: true)
        )) {
            XCTAssertEqual($0 as? ForgePullRequestWorkflowError, .unsafeWorkingState)
        }
        XCTAssertFalse(dirty.commands.contains { $0.first == "remote" || $0.first == "fetch" })

        let merging = RecordingPullRequestGitRunner(
            head: fixture.headCommit.value,
            activeOperation: "MERGE_HEAD"
        )
        XCTAssertThrowsError(try RepositoryPullRequestCheckoutExecutor(runner: merging).execute(
            fixture.checkoutPlan(addsRemote: false)
        )) {
            XCTAssertEqual($0 as? ForgePullRequestWorkflowError, .unsafeWorkingState)
        }
        XCTAssertFalse(merging.commands.contains { $0.first == "fetch" })
    }

    func testCloneProcessRunnerReturnsSuccessfulGitOutput() throws {
        let output = try RepositoryForgeProcessGitRunner().run(["--version"])

        XCTAssertTrue(output.hasPrefix("git version "))
    }

    func testCloneProcessRunnerReportsExitStatusWithoutExposingGitDiagnostics() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitXMissingCloneSource-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("missing-private-source", isDirectory: true)
        let destination = directory.appendingPathComponent("destination", isDirectory: true)

        XCTAssertThrowsError(try RepositoryForgeProcessGitRunner().run([
            "clone", "--", source.path, destination.path,
        ])) { error in
            XCTAssertEqual(error as? RepositoryForgeProcessError, .commandFailed(exitCode: 128))
            XCTAssertEqual(error.localizedDescription, "Git could not clone the repository (exit code 128).")
            XCTAssertFalse(error.localizedDescription.contains(source.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCloneLaunchErrorProvidesAnActionableDescriptionWithoutCommandDetails() {
        XCTAssertEqual(
            RepositoryForgeProcessError.launchFailed.localizedDescription,
            "Half Dark could not start Git for the clone operation."
        )
    }

    func testCloneExecutorCreatesOnlyAnApprovedFinalFolder() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitX Clone Policy \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try ForgeCloneRequest(
            accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https
        )
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)
        let folder = root.appendingPathComponent("Projects ", isDirectory: true)
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: folder)

        let probe = GitX.RepositoryForgeCloneDestinationProbe.live
        await assertCloneRecheckFails(choice, with: .destinationNeedsApproval)
        XCTAssertTrue(GitX.RepositoryForgeCloneError.destinationNeedsApproval.localizedDescription.contains("doesn’t exist"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let missingParent = root.appendingPathComponent("missing", isDirectory: true)
        let nested = try GitX.RepositoryForgeCloneChoice(
            request: request, destinationDirectory: missingParent.appendingPathComponent("nested", isDirectory: true)
        )
        await assertCloneRecheckFails(nested.approvingDestinationCreation(), with: .destinationParentRequired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingParent.path))
        let file = root.appendingPathComponent("existing-file")
        try Data().write(to: file)
        let fileChoice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: file)
        await assertCloneRecheckFails(fileChoice.approvingDestinationCreation(), with: .destinationIsNotDirectory)
        XCTAssertTrue(runner.commands.isEmpty)

        let plan = try await probe.recheck(choice.approvingDestinationCreation())
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "A recheck cannot create a folder")
        let receipt = try executor.clone(plan)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(receipt.destinationURL, choice.destinationDirectory.appendingPathComponent("gitx", isDirectory: true))
        XCTAssertEqual(runner.commands, [[
            "-C", choice.destinationDirectory.path, "clone", "--origin", "origin", "--",
            "https://github.com/gitx/gitx.git", "gitx",
        ]])
        _ = try await probe.recheck(choice)
        try FileManager.default.removeItem(at: folder)
        await assertCloneRecheckFails(choice, with: .destinationNeedsApproval)
        XCTAssertEqual(runner.commands.count, 1)
    }

    func testCloneExecutorAcceptsAnApprovedFolderCreatedBeforeTheWriteAndAStableAlias() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Existing \(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("Projects", isDirectory: true)
        let repository = folder.appendingPathComponent(request.repository.name, isDirectory: true)
        let alias = root.appendingPathComponent("Alias", isDirectory: true)
        let probe = GitX.RepositoryForgeCloneDestinationProbe.live
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: folder)
        let approved = try await probe.recheck(choice.approvingDestinationCreation())

        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try files.createDirectory(at: repository, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: alias, withDestinationURL: folder)
        let linkedChoice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: alias)
        let linked = try await probe.recheck(linkedChoice)
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)

        for plan in [approved, linked] {
            let receipt = try executor.clone(plan)
            XCTAssertEqual(receipt.destinationURL, plan.repositoryDirectory)
            XCTAssertEqual(runner.commands.last, [
                "-C", plan.destinationDirectory.path, "clone", "--origin", "origin", "--",
                "https://github.com/gitx/gitx.git", request.repository.name,
            ])
        }
        XCTAssertEqual(runner.commands.count, 2)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: repository.path).isEmpty)
    }

    private func assertCloneRecheckFails(
        _ choice: GitX.RepositoryForgeCloneChoice,
        with expected: GitX.RepositoryForgeCloneError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice)
            XCTFail("Expected a refusal before cloning", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GitX.RepositoryForgeCloneError, expected, file: file, line: line)
        }
    }

    func testCloneExecutorRefusesADestinationRemovedAfterTheRecheck() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitX Clone Removed \(UUID())", isDirectory: true)
        let folder = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: folder)
        let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice)
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)

        // The volume was ejected or the folder deleted between the recheck and the write.
        try FileManager.default.removeItem(at: folder)
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationNoLongerAvailable)
            XCTAssertTrue($0.localizedDescription.contains("no longer available"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "Only an approved plan may create the folder")
        try Data().write(to: folder)
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationIsNotDirectory)
        }
        let linkedFolder = root.appendingPathComponent("Linked Projects", isDirectory: true)
        let linkTarget = root.appendingPathComponent("Mounted Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: linkTarget, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: linkTarget)
        let linkedChoice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: linkedFolder)
        let linkedPlan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(linkedChoice)
        try FileManager.default.removeItem(at: linkTarget)
        XCTAssertThrowsError(try executor.clone(linkedPlan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationNoLongerAvailable)
        }
        try Data().write(to: linkTarget)
        XCTAssertThrowsError(try executor.clone(linkedPlan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationIsNotDirectory)
        }
        // The link now loops back to itself, so the checked folder can no longer be reached.
        try FileManager.default.removeItem(at: linkTarget)
        try FileManager.default.createSymbolicLink(at: linkTarget, withDestinationURL: linkedFolder)
        XCTAssertThrowsError(try executor.clone(linkedPlan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationNoLongerAvailable)
        }
        // A parent replaced by a file removes the folder; it did not become a file itself.
        let parent = root.appendingPathComponent("Parent", isDirectory: true)
        let nestedFolder = parent.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedFolder, withIntermediateDirectories: true)
        let nestedPlan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(
            GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: nestedFolder)
        )
        try FileManager.default.removeItem(at: parent)
        try Data().write(to: parent)
        XCTAssertThrowsError(try executor.clone(nestedPlan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationNoLongerAvailable)
        }

        XCTAssertTrue(runner.commands.isEmpty, "Git never runs against a missing destination")
        XCTAssertTrue(GitX.RepositoryForgeCloneError.destinationNoLongerAvailable.concernsDestination)
    }

    func testCloneExecutorRefusesADestinationRepointedAfterTheRecheck() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitX Clone Repointed \(UUID())", isDirectory: true)
        let checked = root.appendingPathComponent("Checked", isDirectory: true)
        let replacement = root.appendingPathComponent("Replacement", isDirectory: true)
        let link = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: checked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: checked)
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let existingPlan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(
            GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: link)
        )
        let creatingPlan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(
            GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: link.appendingPathComponent("New", isDirectory: true))
                .approvingDestinationCreation()
        )

        // Another process repoints the link between the recheck and the write.
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: replacement)
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)
        for plan in [existingPlan, creatingPlan] {
            XCTAssertThrowsError(try executor.clone(plan), plan.destinationDirectory.path) {
                XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationNoLongerAvailable)
            }
        }
        XCTAssertTrue(runner.commands.isEmpty, "Git never writes into a folder the plan did not reserve")
        for folder in [checked, replacement] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("New").path))
        }
    }

    func testCloneExecutorRefusesASymbolicLinkThatAppearsAtTheApprovedFolder() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Approved Link \(UUID())", isDirectory: true)
        let target = root.appendingPathComponent("Other Projects", isDirectory: true)
        let approvedFolder = root.appendingPathComponent("Approved", isDirectory: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: approvedFolder)
        let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice.approvingDestinationCreation())
        try files.createSymbolicLink(at: approvedFolder, withDestinationURL: target)

        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationFolderIsSymbolicLink)
            XCTAssertFalse($0.localizedDescription.contains("Reconnect"), "A link is not a disconnected volume")
        }
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: approvedFolder.path), target.path)
        try files.removeItem(at: approvedFolder)
        try Data().write(to: approvedFolder)
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationIsNotDirectory)
        }
        XCTAssertTrue(runner.commands.isEmpty)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testCloneRecheckKeepsApprovalWhenTheDestinationEntryAppears() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("Projects", isDirectory: true)
        let target = root.appendingPathComponent("Other", isDirectory: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: folder)
            .approvingDestinationCreation()
        let probe = GitX.RepositoryForgeCloneDestinationProbe.live
        for destination in [target, root.appendingPathComponent("Missing"), folder] {
            try files.createSymbolicLink(at: folder, withDestinationURL: destination)
            await assertCloneRecheckFails(choice, with: .destinationFolderIsSymbolicLink)
            try files.removeItem(at: folder)
        }

        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let plan = try await probe.recheck(choice)
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)
        let receipt = try executor.clone(plan)
        XCTAssertEqual(receipt.destinationURL, plan.repositoryDirectory)
        XCTAssertEqual(runner.commands.count, 1)

        try files.removeItem(at: folder)
        try files.createSymbolicLink(at: folder, withDestinationURL: target)
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationFolderIsSymbolicLink)
        }
        // The approval covered an existing folder; a file there now is not one.
        try files.removeItem(at: folder)
        try Data().write(to: folder)
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationIsNotDirectory)
            XCTAssertTrue($0.localizedDescription.contains("not a folder"), $0.localizedDescription)
        }
        XCTAssertEqual(runner.commands.count, 1)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testCloneExecutorRefusesRepositoryFolderSymlinksBeforeAndAfterTheRecheck() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Repository Link \(UUID())", isDirectory: true)
        let folder = root.appendingPathComponent("Projects", isDirectory: true)
        let target = root.appendingPathComponent("Outside", isDirectory: true)
        let repository = folder.appendingPathComponent(request.repository.name, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: target, withIntermediateDirectories: false)
        let missing = root.appendingPathComponent("Missing", isDirectory: true)
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: folder)
        let probe = GitX.RepositoryForgeCloneDestinationProbe.live
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)

        let beforeLinkAppears = try await probe.recheck(choice)
        for destination in [target, missing, repository] {
            try files.createSymbolicLink(at: repository, withDestinationURL: destination)
            // The picker's recheck reports the link while the picker is still open.
            await assertCloneRecheckFails(choice, with: .destinationRepositoryFolderIsSymbolicLink)
            XCTAssertThrowsError(try executor.clone(beforeLinkAppears), "Reject a repository symlink to \(destination.lastPathComponent)") {
                XCTAssertEqual($0.localizedDescription, "The repository folder is a symbolic link. Choose a different destination folder.")
            }
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: repository.path), destination.path)
            try files.removeItem(at: repository)
        }
        // Git would refuse a file, FIFO or socket with its own error; GitX names the problem first.
        try Data().write(to: repository)
        await assertCloneRecheckFails(choice, with: .destinationRepositoryFolderIsNotDirectory)
        try files.removeItem(at: repository)
        XCTAssertEqual(mkfifo(repository.path, 0o600), 0)
        await assertCloneRecheckFails(choice, with: .destinationRepositoryFolderIsNotDirectory)
        XCTAssertThrowsError(try executor.clone(beforeLinkAppears)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationRepositoryFolderIsNotDirectory)
        }
        try files.removeItem(at: repository)
        XCTAssertTrue(runner.commands.isEmpty)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: target.path).isEmpty)
        XCTAssertFalse(files.fileExists(atPath: missing.path))
    }

    func testCloneWriteLeafStatusDistinguishesEntriesAndUnreachableParents() throws {
        typealias Destination = GitX.RepositoryForgeCloneDestination
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Leaf \(UUID())", isDirectory: true)
        let closed = root.appendingPathComponent("Closed", isDirectory: true)
        try files.createDirectory(at: closed, withIntermediateDirectories: true)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path)
            try? files.removeItem(at: root)
        }
        let directory = root.appendingPathComponent("Directory", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("File")
        try Data().write(to: file)
        let fifo = root.appendingPathComponent("FIFO")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let dangling = root.appendingPathComponent("Dangling")
        try files.createSymbolicLink(at: dangling, withDestinationURL: root.appendingPathComponent("Missing"))
        let loop = root.appendingPathComponent("Loop")
        try files.createSymbolicLink(at: loop, withDestinationURL: loop)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: closed.path)

        XCTAssertEqual(try Destination.writeLeafStatus(at: root.appendingPathComponent("Absent")), .missing)
        XCTAssertEqual(try Destination.writeLeafStatus(at: directory), .directory)
        XCTAssertEqual(try Destination.writeLeafStatus(at: dangling), .symbolicLink)
        XCTAssertEqual(try Destination.writeLeafStatus(at: loop), .symbolicLink, "The last component is inspected, not followed")
        XCTAssertEqual(try Destination.writeLeafStatus(at: file), .other)
        XCTAssertEqual(try Destination.writeLeafStatus(at: fifo), .other)
        let unreachable: [(URL, GitX.RepositoryForgeCloneError)] = [
            (file.appendingPathComponent("gitx"), .destinationNoLongerAvailable), // ENOTDIR: a parent became a file
            (loop.appendingPathComponent("gitx"), .destinationNoLongerAvailable), // ELOOP: a parent link loops
            (closed.appendingPathComponent("gitx"), .destinationUnavailable), // EACCES: the parent can't be searched
        ]
        for (url, expected) in unreachable {
            XCTAssertThrowsError(try Destination.writeLeafStatus(at: url), url.deletingLastPathComponent().lastPathComponent) {
                XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, expected)
            }
        }
    }

    func testCloneExecutorLeavesExistingEntriesInPlaceWhenRefusingTheWrite() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Created Folder \(UUID())", isDirectory: true)
        let target = root.appendingPathComponent("Other Projects", isDirectory: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let repositoryName = request.repository.name
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let probe = GitX.RepositoryForgeCloneDestinationProbe.live

        // Each change happens after GitX creates the approved folder and before it checks the folder again.
        let changes: [(String, GitX.RepositoryForgeCloneError, @Sendable (URL) throws -> Void)] = [
            ("Removed", .destinationNoLongerAvailable, { try FileManager.default.removeItem(at: $0) }),
            ("Linked", .destinationFolderIsSymbolicLink, { folder in
                try FileManager.default.removeItem(at: folder)
                try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: target)
            }),
            ("Filled", .destinationRepositoryFolderIsSymbolicLink, { folder in
                try Data("keep".utf8).write(to: folder.appendingPathComponent("notes.txt"))
                try FileManager.default.createSymbolicLink(
                    at: folder.appendingPathComponent(repositoryName), withDestinationURL: target
                )
            }),
        ]
        for (name, expected, change) in changes {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: folder)
            let plan = try await probe.recheck(choice.approvingDestinationCreation())
            let executor = GitX.RepositoryForgeCloneExecutor(runner: runner) { checkpoint in
                guard checkpoint == .afterCreatingDestination else { return }
                do {
                    try change(folder)
                } catch {
                    XCTFail("Could not change \(name): \(error)")
                }
            }
            XCTAssertThrowsError(try executor.clone(plan), name) {
                XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, expected)
            }
        }
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("Removed").path))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: root.appendingPathComponent("Linked").path), target.path)
        XCTAssertEqual(
            try String(contentsOf: root.appendingPathComponent("Filled/notes.txt"), encoding: .utf8), "keep",
            "A created folder that gained contents stays"
        )
        XCTAssertTrue(try files.contentsOfDirectory(atPath: target.path).isEmpty)
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testCloneExecutorCreatesTheApprovedFolderOnlyInsideTheReservedParent() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        // Another process repoints the approved folder's parent link after the last check: before GitX
        // opens the reserved parent, or after it opened it and before the folder exists.
        let repointings: [(GitX.RepositoryForgeCloneExecutor.Checkpoint, Bool)] = [
            (.beforeCreatingDestination, false),
            (.afterOpeningReservedParent, true),
        ]
        for (repointAt, createsInReservedParent) in repointings {
            let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Reserved Parent \(UUID())", isDirectory: true)
            let checked = root.appendingPathComponent("Checked", isDirectory: true)
            let replacement = root.appendingPathComponent("Replacement", isDirectory: true)
            let link = root.appendingPathComponent("Projects", isDirectory: true)
            try files.createDirectory(at: checked, withIntermediateDirectories: true)
            try files.createDirectory(at: replacement, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: root) }
            try files.createSymbolicLink(at: link, withDestinationURL: checked)
            let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: link.appendingPathComponent("New", isDirectory: true))
            let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice.approvingDestinationCreation())
            let executor = GitX.RepositoryForgeCloneExecutor(runner: runner) { checkpoint in
                guard checkpoint == repointAt else { return }
                do {
                    try FileManager.default.removeItem(at: link)
                    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: replacement)
                } catch {
                    XCTFail("Could not repoint the parent: \(error)")
                }
            }

            XCTAssertThrowsError(try executor.clone(plan), "\(repointAt)") {
                XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationNoLongerAvailable)
            }
            XCTAssertTrue(try files.contentsOfDirectory(atPath: replacement.path).isEmpty, "Creation followed the repointed parent")
            XCTAssertEqual(
                try files.contentsOfDirectory(atPath: checked.path), createsInReservedParent ? ["New"] : [],
                "A refusal leaves a folder GitX created, always in the reserved parent"
            )
        }
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testCloneExecutorCreatesTheApprovedFolderInAParentItCannotList() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Unlistable Parent \(UUID())", isDirectory: true)
        let parent = root.appendingPathComponent("Drop Box", isDirectory: true)
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try? files.removeItem(at: root)
        }
        // The parent allows creating and entering folders, but not listing them.
        try files.setAttributes([.posixPermissions: 0o300], ofItemAtPath: parent.path)
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: parent.appendingPathComponent("New", isDirectory: true))
        let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice.approvingDestinationCreation())
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)

        _ = try GitX.RepositoryForgeCloneExecutor(runner: runner).clone(plan)

        XCTAssertTrue(files.fileExists(atPath: parent.appendingPathComponent("New", isDirectory: true).path))
        XCTAssertEqual(runner.commands.count, 1)
    }

    func testCloneExecutorReportsAParentItCannotSearchAsUnavailable() async throws {
        try await assertCloneRefusesUnsearchableParent(at: .beforeCreatingDestination, with: .destinationUnavailable)
    }

    func testCloneExecutorRefusesWhenParentLosesSearchPermissionAfterOpening() async throws {
        try await assertCloneRefusesUnsearchableParent(at: .afterOpeningReservedParent, with: .destinationCreationFailed)
    }

    func testCloneExecutorReportsUnreadableParentMetadataAsUnavailable() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let parent = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Unreadable Parent \(UUID())", isDirectory: true)
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: parent.appendingPathComponent("New", isDirectory: true))
        let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice.approvingDestinationCreation())
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner, readParentMetadata: { _, _ in
            errno = EIO
            return -1
        })

        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationUnavailable)
        }
        XCTAssertTrue(try files.contentsOfDirectory(atPath: parent.path).isEmpty)
        XCTAssertTrue(runner.commands.isEmpty)
    }

    private func assertCloneRefusesUnsearchableParent(
        at expectedCheckpoint: GitX.RepositoryForgeCloneExecutor.Checkpoint,
        with expectedError: GitX.RepositoryForgeCloneError
    ) async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Unsearchable Parent \(UUID())", isDirectory: true)
        let parent = root.appendingPathComponent("Locked", isDirectory: true)
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try? files.removeItem(at: root)
        }
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: parent.appendingPathComponent("New", isDirectory: true))
        let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice.approvingDestinationCreation())
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner) { checkpoint in
            guard checkpoint == expectedCheckpoint else { return }
            // Its identity is still readable, but nothing inside it can be reached.
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: parent.path)
            } catch {
                XCTFail("Could not lock the parent: \(error)")
            }
        }

        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, expectedError)
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: parent.path).isEmpty)
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testCloneExecutorRefusesWhenTheApprovedFoldersParentDisappearsBeforeCreation() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Parent Removed \(UUID())", isDirectory: true)
        let parent = root.appendingPathComponent("Removed Parent", isDirectory: true)
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: parent.appendingPathComponent("New", isDirectory: true))
        let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice.approvingDestinationCreation())
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner) { checkpoint in
            guard checkpoint == .beforeCreatingDestination else { return }
            do {
                try FileManager.default.removeItem(at: parent)
            } catch {
                XCTFail("Could not remove the parent: \(error)")
            }
        }

        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationNoLongerAvailable)
        }
        XCTAssertFalse(files.fileExists(atPath: parent.path))
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testCloneExecutorRefusesWhenItLosesAccessToTheReservedDirectory() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let parent = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = parent.appendingPathComponent("Projects", isDirectory: true)
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try? files.removeItem(at: parent)
        }
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: destination)
        let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: parent.path)
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationUnavailable)
        }
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testCloneExecutorRefusesARepositoryEntryItCanNoLongerInspect() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let files = FileManager.default
        let folder = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Unsearchable \(UUID())", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? files.removeItem(at: folder)
        }
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: folder)
        let plan = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.path)

        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let executor = GitX.RepositoryForgeCloneExecutor(runner: runner)
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationUnavailable)
        }
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testCloneDestinationAllowsLiteralSpacesAndUnicodeFormatCharacters() throws {
        let path = "/tmp/ Projects 👩‍💻 "
        let destination = try GitX.RepositoryForgeCloneDestination(path: path)
        XCTAssertEqual(destination.url.lastPathComponent, " Projects 👩‍💻 ")
        XCTAssertNoThrow(try GitX.RepositoryForgeCloneDestination(path: "/tmp/Pro\u{200D}jects\u{200B}"))
        let bidiControls = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
            .compactMap(Unicode.Scalar.init).map { String(Character($0)) }
        for character in ["\0", "\t", "\n", "\r", "\u{2028}", "\u{2029}"] + bidiControls {
            XCTAssertThrowsError(try GitX.RepositoryForgeCloneDestination(path: path + character)) {
                XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .unsupportedPathCharacters)
            }
            // NUL cannot be present in a folder selected by the system panel.
            if character != "\0" {
                let folderURL = URL(fileURLWithPath: path + character, isDirectory: true)
                XCTAssertThrowsError(try GitX.RepositoryForgeCloneDestination(directoryURL: folderURL)) {
                    XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .unsupportedPathCharacters)
                }
            }
        }
    }

    func testCloneDestinationChecksCharactersIntroducedByPathResolution() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Resolved Path \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("Target\u{200E}", isDirectory: true)
        let nested = target.appendingPathComponent("nested", isDirectory: true)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("clones"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: nested)
        let input = link.path + "/../clones"
        XCTAssertTrue(URL(fileURLWithPath: input, isDirectory: true).standardizedFileURL.path.contains("\u{200E}"))
        XCTAssertThrowsError(try GitX.RepositoryForgeCloneDestination(path: input)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .unsupportedPathCharacters)
        }
    }

    func testCloneDestinationsCompareByTheirResolvedFolder() throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let suffix = "GitX Clone Destination \(UUID())"
        let home = ("~" as NSString).expandingTildeInPath
        let relative = try GitX.RepositoryForgeCloneDestination(path: "~/\(suffix)")
        let absolute = try GitX.RepositoryForgeCloneDestination(path: "\(home)/\(suffix)")
        XCTAssertEqual(relative, absolute)
        XCTAssertEqual(Set([relative, absolute]).count, 1)

        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(suffix, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        for component in ["Sibling", "Projects"] {
            try files.createDirectory(at: root.appendingPathComponent(component, isDirectory: true), withIntermediateDirectories: false)
        }
        let spellings = try [
            "\(root.path)/Projects", "\(root.path)/./Projects/", "\(root.path)/Sibling/../Projects",
        ].map { try GitX.RepositoryForgeCloneDestination(path: $0) }
        let choice = GitX.RepositoryForgeCloneChoice(request: request, destination: spellings[0])
        for destination in spellings.dropFirst() {
            XCTAssertEqual(destination, spellings[0], destination.url.path)
            XCTAssertEqual(GitX.RepositoryForgeCloneChoice(request: request, destination: destination), choice)
        }
        XCTAssertEqual(Set(spellings).count, 1)
        let other = try GitX.RepositoryForgeCloneDestination(path: "\(root.path)/Sibling")
        XCTAssertNotEqual(other, spellings[0])
        XCTAssertNotEqual(choice, choice.approvingDestinationCreation(), "Creation approval still distinguishes choices")
    }

    func testCloneDestinationDistinguishesDirectoryLinksFromFilesystemFailures() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitX Clone Filesystem \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let link = directory.appendingPathComponent("directory-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        let linkedDirectory = try GitX.RepositoryForgeCloneDestination(directoryURL: link)
        XCTAssertEqual(try linkedDirectory.availability(), .existingDirectory)

        let missing = directory.appendingPathComponent("missing")
        let brokenLink = directory.appendingPathComponent("dangling-link")
        try FileManager.default.createSymbolicLink(at: brokenLink, withDestinationURL: missing)
        let dangling = try GitX.RepositoryForgeCloneDestination(directoryURL: brokenLink)
        XCTAssertThrowsError(try dangling.availability()) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationIsNotDirectory)
        }

        let file = directory.appendingPathComponent("notes.txt")
        try Data().write(to: file)
        for throughFile in [file.appendingPathComponent("child"), file.appendingPathComponent("a").appendingPathComponent("b")] {
            let destination = try GitX.RepositoryForgeCloneDestination(directoryURL: throughFile)
            XCTAssertThrowsError(try destination.availability(), throughFile.path) {
                XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationParentRequired)
                XCTAssertTrue($0.localizedDescription.contains("isn’t a folder"))
            }
        }

        let longName = directory.appendingPathComponent(String(repeating: "x", count: 300))
        let unreadable = try GitX.RepositoryForgeCloneDestination(directoryURL: longName)
        XCTAssertThrowsError(try unreadable.availability()) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationUnavailable)
            XCTAssertTrue($0.localizedDescription.contains("path and your permissions"))
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let uncreatable = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: missing).approvingDestinationCreation()
        let executor = GitX.RepositoryForgeCloneExecutor(runner: RecordingPullRequestGitRunner(head: fixture.headCommit.value))
        let plan = try uncreatable.executionPlan(after: uncreatable.destination.availability())
        XCTAssertThrowsError(try executor.clone(plan)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationCreationFailed)
            XCTAssertTrue($0.localizedDescription.contains("couldn’t create"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testCloneDestinationPresenterOrdersFeedbackAndGatesSubmission() {
        typealias Presenter = GitX.RepositoryForgeCloneDestinationPresenter
        let valid = GitXTestGitEnvironment.temporaryDirectoryPath
        XCTAssertEqual(
            Presenter.presentation(path: valid, refusal: nil, phase: .editing, hasSelectedRepository: true),
            Presenter.Presentation(message: "", isCloneEnabled: true)
        )
        for phase in [Presenter.Phase.checking, .confirming, .finished] {
            let presentation = Presenter.presentation(path: valid, refusal: nil, phase: phase, hasSelectedRepository: true)
            XCTAssertFalse(presentation.isCloneEnabled, "Clone stays unavailable while \(phase)")
            XCTAssertEqual(presentation.message, phase == .checking ? Presenter.checkingMessage : "")
        }
        XCTAssertFalse(Presenter.presentation(path: valid, refusal: nil, phase: .editing, hasSelectedRepository: false).isCloneEnabled)
        XCTAssertEqual(
            Presenter.presentation(path: "", refusal: nil, phase: .editing, hasSelectedRepository: true),
            Presenter.Presentation(message: "", isCloneEnabled: false)
        )
        let relative = Presenter.presentation(path: "Projects", refusal: nil, phase: .checking, hasSelectedRepository: true)
        XCTAssertEqual(relative.message, Presenter.checkingMessage)
        let edited = Presenter.presentation(path: "Projects", refusal: nil, phase: .editing, hasSelectedRepository: true)
        XCTAssertEqual(edited.message, GitX.RepositoryForgeCloneError.absoluteDestinationRequired.localizedDescription)
        XCTAssertFalse(edited.isCloneEnabled)

        // A refusal outranks progress and syntax feedback and leaves Clone available for a retry.
        let refused = Presenter.presentation(path: valid, refusal: .destinationParentRequired, phase: .editing, hasSelectedRepository: true)
        XCTAssertEqual(refused.message, GitX.RepositoryForgeCloneError.destinationParentRequired.localizedDescription)
        XCTAssertTrue(refused.isCloneEnabled)
        XCTAssertEqual(
            Presenter.presentation(path: "Projects", refusal: .destinationCheckTimedOut, phase: .checking, hasSelectedRepository: true).message,
            GitX.RepositoryForgeCloneError.destinationCheckTimedOut.localizedDescription
        )
    }

    func testCloneDestinationProbeStopsWaitingForAStalledVolumeAndBoundsBlockedChecks() async throws {
        let stalled = try GitX.RepositoryForgeClonePath("/stalled")
        let otherStalled = try GitX.RepositoryForgeClonePath("/other-stalled")
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 2)
        let deadlines = CloneProbeDeadlines()
        let release = DispatchSemaphore(value: 0)
        defer {
            release.signal()
            release.signal()
        }
        let firstChecking = expectation(description: "The first blocking worker entered the check")
        let secondChecking = expectation(description: "The second blocking worker entered the check")
        let probe = GitX.RepositoryForgeCloneDestinationProbe(
            timeout: 15, gate: gate, scheduleDeadline: { _, action in deadlines.schedule(action) }
        ) { destination in
            if destination.url.lastPathComponent.hasSuffix("stalled") {
                (destination.url.lastPathComponent == "stalled" ? firstChecking : secondChecking).fulfill()
                release.wait()
            }
            return .existingDirectory
        }
        let refusedProbe = GitX.RepositoryForgeCloneDestinationProbe(timeout: 15, gate: gate) { _ in
            XCTFail("A busy request must not start another filesystem call")
            return .existingDirectory
        }
        let first = startCloneProbe("The timed-out inspection and its busy retry finish") {
            do {
                _ = try await probe.inspect(stalled)
                XCTFail("Expected a timeout from the admitted worker")
            } catch {
                XCTAssertEqual(error as? GitX.RepositoryForgeCloneError, .destinationCheckTimedOut)
            }
            // Retry from the timeout consumer while the original worker remains blocked.
            do {
                _ = try await refusedProbe.inspect(stalled)
                XCTFail("A repeat must use no additional worker")
            } catch {
                XCTAssertEqual(error as? GitX.RepositoryForgeCloneError, .destinationCheckBusy)
            }
        }
        defer { first.task.cancel() }
        try await waitForBoundedExpectations([firstChecking])
        DispatchQueue.global().async { deadlines.expireAll() }
        try await waitForBoundedExpectations([first.finished])
        XCTAssertEqual(gate.queuedCount, 0, "A refused repeat does not wait")
        let healthy = try GitX.RepositoryForgeClonePath(GitXTestGitEnvironment.temporaryDirectoryPath)
        let available = startCloneProbe("The healthy inspection finishes beside the blocked worker") { try await probe.inspect(healthy) }
        defer { available.task.cancel() }
        try await waitForBoundedExpectations([available.finished])
        let availableResult = try await available.task.value
        XCTAssertEqual(availableResult.availability, .existingDirectory)
        let second = startCloneProbe("The cancelled second inspection finishes") { try await probe.inspect(otherStalled) }
        defer { second.task.cancel() }
        try await waitForBoundedExpectations([secondChecking])
        let refused = startCloneProbe("The refused third inspection finishes") { try await refusedProbe.inspect(healthy) }
        defer { refused.task.cancel() }
        try await waitForBoundedExpectations([refused.finished])

        do {
            _ = try await refused.task.value
            XCTFail("A third path cannot start a worker at capacity")
        } catch {
            XCTAssertEqual(error as? GitX.RepositoryForgeCloneError, .destinationCheckBusy)
        }
        second.task.cancel()
        try await waitForBoundedExpectations([second.finished])
        do {
            _ = try await second.task.value
            XCTFail("Cancellation must end the wait before the worker returns")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(gate.outstandingCount, 2, "Blocked calls own both slots after cancellation and timeout")
        release.signal()
        release.signal()
        let drained = expectation(for: NSPredicate { _, _ in gate.outstandingCount == 0 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([drained])
        let retried = startCloneProbe("The healthy inspection after the workers return finishes") { try await probe.inspect(healthy) }
        defer { retried.task.cancel() }
        try await waitForBoundedExpectations([retried.finished])
        let retriedResult = try await retried.task.value
        XCTAssertEqual(retriedResult.availability, .existingDirectory)
        XCTAssertEqual(GitX.RepositoryForgeCloneDestinationProbe.live.timeout, 15)
        XCTAssertEqual(GitX.RepositoryForgeCloneProbeGate.shared.capacity, 4)
    }

    func testCloneDestinationDeadlineCanExpireBeforeTheWorkerStarts() async throws {
        let input = try GitX.RepositoryForgeClonePath("~root/Projects")
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 1)
        let probe = GitX.RepositoryForgeCloneDestinationProbe(
            timeout: 15, gate: gate,
            resolve: { _ throws(GitX.RepositoryForgeCloneError) in
                XCTFail("An expired request must not resolve the path")
                throw .destinationUnavailable
            }, scheduleDeadline: { _, expire in expire() }
        ) { _ in
            XCTFail("An expired request must not check availability")
            return .existingDirectory
        }
        do {
            _ = try await probe.inspect(input)
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertEqual(error as? GitX.RepositoryForgeCloneError, .destinationCheckTimedOut)
        }
        let drained = expectation(for: NSPredicate { _, _ in gate.outstandingCount == 0 }, evaluatedWith: nil)
        await fulfillment(of: [drained], timeout: 10)
    }

    func testCloneDestinationRetryAfterCancellationWaitsForTheRunningCheck() async throws {
        let path = try GitX.RepositoryForgeClonePath("/slow-volume/Projects")
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 2)
        let deadlines = CloneProbeDeadlines()
        let calls = CloneProbeCalls()
        defer { calls.releaseBlockedCall() }
        let probe = GitX.RepositoryForgeCloneDestinationProbe(
            timeout: 15, gate: gate, scheduleDeadline: { _, action in deadlines.schedule(action) }
        ) { _ in
            calls.enter()
            return .existingDirectory
        }

        calls.blockNextCall()
        let cancelled = startCloneProbe("The cancelled inspection finishes") { try await probe.inspect(path) }
        defer { cancelled.task.cancel() }
        let entered = expectation(for: NSPredicate { _, _ in calls.started == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([entered])
        cancelled.task.cancel()
        try await waitForBoundedExpectations([cancelled.finished])
        do {
            _ = try await cancelled.task.value
            XCTFail("Cancellation must end the wait before the worker returns")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        // The slow call has not reached its deadline, so a retry waits for it instead of reporting busy.
        let retry = startCloneProbe("The retry after cancellation finishes after worker release") { try await probe.inspect(path) }
        defer { retry.task.cancel() }
        let queued = expectation(for: NSPredicate { _, _ in gate.queuedCount == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([queued])
        XCTAssertEqual(gate.outstandingCount, 1, "A waiting retry holds no worker")
        XCTAssertEqual(calls.started, 1)
        calls.releaseBlockedCall()
        try await waitForBoundedExpectations([retry.finished])
        let retried = try await retry.task.value
        XCTAssertEqual(retried.availability, .existingDirectory)
        XCTAssertEqual(calls.started, 2, "The retry runs its own check after the earlier one returns")
        XCTAssertEqual(calls.maximumConcurrent, 1)
        XCTAssertEqual(gate.queuedCount, 0)
        let drained = expectation(for: NSPredicate { _, _ in gate.outstandingCount == 0 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([drained])

        // A waiting retry still has its own deadline and reports a timeout, not busy.
        calls.blockNextCall()
        let blocked = startCloneProbe("The second cancelled inspection finishes") { try await probe.inspect(path) }
        defer { blocked.task.cancel() }
        let blockedEntered = expectation(for: NSPredicate { _, _ in calls.started == 3 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([blockedEntered])
        blocked.task.cancel()
        try await waitForBoundedExpectations([blocked.finished])
        _ = try? await blocked.task.value
        let waiting = startCloneProbe("The expired queued retry finishes") { try await probe.inspect(path) }
        defer { waiting.task.cancel() }
        let waitingQueued = expectation(for: NSPredicate { _, _ in gate.queuedCount == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([waitingQueued])
        let cancelledRetry = startCloneProbe("The cancelled queued retry finishes") { try await probe.inspect(path) }
        defer { cancelledRetry.task.cancel() }
        let bothQueued = expectation(for: NSPredicate { _, _ in gate.queuedCount == 2 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([bothQueued])
        cancelledRetry.task.cancel()
        try await waitForBoundedExpectations([cancelledRetry.finished])
        do {
            _ = try await cancelledRetry.task.value
            XCTFail("Expected cancellation to end the queued retry")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(gate.queuedCount, 1, "A cancelled retry drops its registration while the worker is blocked")
        deadlines.expireAll()
        try await waitForBoundedExpectations([waiting.finished])
        do {
            _ = try await waiting.task.value
            XCTFail("Expected the waiting retry to time out")
        } catch {
            XCTAssertEqual(error as? GitX.RepositoryForgeCloneError, .destinationCheckTimedOut)
        }
        XCTAssertEqual(gate.queuedCount, 0, "An expired retry drops its registration while the worker is blocked")
        XCTAssertEqual(gate.outstandingCount, 1, "The running call still owns its slot")
        calls.releaseBlockedCall()
        let drainedAgain = expectation(for: NSPredicate { _, _ in gate.outstandingCount == 0 && gate.queuedCount == 0 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([drainedAgain])
        XCTAssertEqual(calls.started, 3, "A retry that stopped waiting never starts a check")
        XCTAssertEqual(calls.maximumConcurrent, 1)
    }

    func testCloneDestinationQueuedRetryGetsAFullDeadlineForItsOwnCheck() async throws {
        let path = try GitX.RepositoryForgeClonePath("/slow-volume/Queued")
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 2)
        let deadlines = CloneProbeDeadlines()
        let intervals = Mutex<[TimeInterval]>([])
        let timeout: TimeInterval = 9
        let calls = CloneProbeCalls()
        defer {
            calls.releaseBlockedCall()
            calls.releaseBlockedCall()
        }
        let probe = GitX.RepositoryForgeCloneDestinationProbe(
            timeout: timeout, gate: gate, scheduleDeadline: { interval, action in
                intervals.withLock { $0.append(interval) }
                deadlines.schedule(action)
            }
        ) { _ in
            calls.enter()
            return .existingDirectory
        }
        let refusedProbe = GitX.RepositoryForgeCloneDestinationProbe(timeout: timeout, gate: gate, scheduleDeadline: { _, _ in }) { _ in
            XCTFail("A busy request must not start another filesystem call")
            return .existingDirectory
        }

        calls.blockNextCall()
        let first = startCloneProbe("The first inspection finishes after its worker returns") { try await probe.inspect(path) }
        defer { first.task.cancel() }
        let firstEntered = expectation(for: NSPredicate { _, _ in calls.started == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([firstEntered])
        let retry = startCloneProbe("The queued retry times out") { try await probe.inspect(path) }
        defer { retry.task.cancel() }
        let queued = expectation(for: NSPredicate { _, _ in gate.queuedCount == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([queued])

        XCTAssertEqual(intervals.withLock { $0 }, [timeout, timeout], "Each caller has a deadline while the retry is queued")

        // The first call returns late, and the retry's own call starts and blocks.
        calls.blockNextCall()
        calls.releaseBlockedCall()
        let retryEntered = expectation(for: NSPredicate { _, _ in calls.started == 2 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([first.finished, retryEntered])
        _ = try await first.task.value
        XCTAssertEqual(intervals.withLock { $0 }, [timeout, timeout, timeout], "Admission schedules a new full worker interval")
        try deadlines.expireNext() // The first request's deadline, after it finished.
        try deadlines.expireNext() // The retry's deadline, which also covered its time in the queue.
        try await waitForBoundedExpectations([retry.finished])
        do {
            _ = try await retry.task.value
            XCTFail("Expected the retry to stop waiting at its deadline")
        } catch {
            XCTAssertEqual(error as? GitX.RepositoryForgeCloneError, .destinationCheckTimedOut)
        }

        // The retry's call has not used a full deadline yet, so the destination is not unresponsive.
        let follower = startCloneProbe("The cancelled follower finishes") { try await probe.inspect(path) }
        defer { follower.task.cancel() }
        let followerQueued = expectation(for: NSPredicate { _, _ in gate.queuedCount == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([followerQueued])
        follower.task.cancel()
        try await waitForBoundedExpectations([follower.finished])
        XCTAssertEqual(gate.queuedCount, 0)

        // Once the call outlives a deadline of its own, a repeat is refused without waiting.
        try deadlines.expireNext()
        let refused = startCloneProbe("The busy repeat finishes") { try await refusedProbe.inspect(path) }
        defer { refused.task.cancel() }
        try await waitForBoundedExpectations([refused.finished])
        do {
            _ = try await refused.task.value
            XCTFail("Expected a busy refusal after the queued call passed its own deadline")
        } catch {
            XCTAssertEqual(error as? GitX.RepositoryForgeCloneError, .destinationCheckBusy)
        }
        calls.releaseBlockedCall()
        let drained = expectation(for: NSPredicate { _, _ in gate.outstandingCount == 0 && gate.queuedCount == 0 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([drained])
        XCTAssertEqual(calls.started, 2)
        XCTAssertEqual(calls.maximumConcurrent, 1)
    }

    func testCloneDestinationKeyIgnoresSpellingButNotParentReferences() async throws {
        typealias Key = GitX.RepositoryForgeCloneDestinationKey
        let canonical = Key(path: "/Volumes/NAS/Café")
        for spelling in [
            "/Volumes/NAS/Café/", "//Volumes/./NAS//Café", "/volumes/nas/CAFÉ", "/Volumes/NAS/Cafe\u{0301}",
        ] {
            XCTAssertEqual(Key(path: spelling), canonical, spelling)
        }
        XCTAssertEqual(Key(path: "~/Projects"), Key(path: NSHomeDirectory() + "/Projects/"))
        XCTAssertTrue(Key(path: "~root/Projects").value.hasPrefix("~root/"), "Admission leaves named homes unresolved")
        XCTAssertNotEqual(Key(path: "/Volumes/NAS/link/../Café"), canonical, "Resolving .. requires the filesystem")
        XCTAssertNotEqual(Key(path: "/Volumes/NAS/Cafe"), canonical)
        XCTAssertEqual(Key(path: "/Volumes/NAS/\u{0301}Projects"), Key(path: "/Volumes/NAS/./\u{0301}Projects"))
        XCTAssertEqual(
            Key(path: "~/\u{0301}Projects"), Key(path: NSHomeDirectory() + "/\u{0301}Projects"),
            "A combining mark after ~/ still names a folder in the current home"
        )
        XCTAssertEqual(
            Key(path: "~/Projects"), Key(path: ("~/Projects" as NSString).expandingTildeInPath),
            "Admission expands the current home exactly as the resolver does"
        )
        XCTAssertEqual(Key(path: "~"), Key(path: NSHomeDirectory()))

        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("Café", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 4)
        let calls = CloneProbeCalls()
        calls.blockNextCall()
        defer { calls.releaseBlockedCall() }
        let probe = GitX.RepositoryForgeCloneDestinationProbe(timeout: 15, gate: gate, scheduleDeadline: { _, _ in }) { _ in
            calls.enter()
            return .existingDirectory
        }
        let first = startCloneProbe("The original inspection finishes after worker release") {
            try await probe.inspect(GitX.RepositoryForgeClonePath(folder.path))
        }
        defer { first.task.cancel() }
        let entered = expectation(for: NSPredicate { _, _ in calls.started == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([entered])
        let respelled = startCloneProbe("The equivalent-path inspection finishes after worker release") {
            try await probe.inspect(GitX.RepositoryForgeClonePath(root.path + "/Cafe\u{0301}/"))
        }
        defer { respelled.task.cancel() }
        let choice = try GitX.RepositoryForgeCloneChoice(
            request: request, destinationDirectory: folder
        )
        let recheck = startCloneProbe("The equivalent-path recheck finishes after worker release") { try await probe.recheck(choice) }
        defer { recheck.task.cancel() }
        let queued = expectation(for: NSPredicate { _, _ in gate.queuedCount == 2 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([queued])
        XCTAssertEqual(gate.outstandingCount, 1, "Other spellings of one folder wait for its worker")
        calls.releaseBlockedCall()
        try await waitForBoundedExpectations([first.finished, respelled.finished, recheck.finished])
        _ = try await first.task.value
        _ = try await respelled.task.value
        _ = try await recheck.task.value
        XCTAssertEqual(calls.started, 3)
        XCTAssertEqual(calls.maximumConcurrent, 1)
    }

    func testCloneRetryUsesTheInspectionKeyWhileAStandardizedRecheckRuns() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = try GitX.RepositoryForgeClonePath(child.path + "/..")
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 1)
        let deadlines = CloneProbeDeadlines()
        let calls = CloneProbeCalls()
        defer { calls.releaseBlockedCall() }
        let probe = GitX.RepositoryForgeCloneDestinationProbe(
            timeout: 15, gate: gate, scheduleDeadline: { _, action in deadlines.schedule(action) }
        ) { _ in
            calls.enter()
            return .existingDirectory
        }
        let inspection = startCloneProbe("The inspection before the standardized recheck finishes") { try await probe.inspect(input) }
        defer { inspection.task.cancel() }
        try await waitForBoundedExpectations([inspection.finished])
        let inspected = try await inspection.task.value
        XCTAssertNotEqual(inspected.destination.url.path, input.value)
        let choice = GitX.RepositoryForgeCloneChoice(request: request, destination: inspected.destination)
        calls.blockNextCall()
        let recheck = startCloneProbe("The cancelled standardized recheck finishes") { try await probe.recheck(choice) }
        defer { recheck.task.cancel() }
        let entered = expectation(for: NSPredicate { _, _ in calls.started == 2 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([entered])
        recheck.task.cancel()
        try await waitForBoundedExpectations([recheck.finished])
        _ = try? await recheck.task.value
        // The inspection's old deadline cannot mark the later worker busy.
        try deadlines.expireNext()

        let retry = startCloneProbe("The retry after standardized recheck finishes after worker release") { try await probe.inspect(input) }
        defer { retry.task.cancel() }
        let queued = expectation(for: NSPredicate { _, _ in gate.queuedCount == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([queued])
        calls.releaseBlockedCall()
        try await waitForBoundedExpectations([retry.finished])
        let result = try await retry.task.value
        XCTAssertEqual(result.availability, .existingDirectory)
        XCTAssertEqual(calls.started, 3)
        XCTAssertEqual(calls.maximumConcurrent, 1)
    }

    private func startCloneProbe<Value: Sendable>(
        _ description: String,
        operation: @escaping @Sendable () async throws -> Value
    ) -> (task: Task<Value, Error>, finished: XCTestExpectation) {
        let finished = XCTestExpectation(description: description)
        let task = Task {
            defer { finished.fulfill() }
            return try await operation()
        }
        return (task, finished)
    }

    func testCloneCatalogExcludesStarredAndURLChoiceIsExact() throws {
        let fixture = try PullRequestAppFixture()
        XCTAssertThrowsError(try GitX.RepositoryForgeCloneCatalog.Entry(
            repository: fixture.repository,
            relationship: .starred
        )) {
            XCTAssertEqual($0 as? ForgePullRequestWorkflowError, .unsupportedRepositoryRelationship)
        }
        let organization = try GitX.RepositoryForgeCloneCatalog.Entry(
            repository: fixture.repository,
            relationship: .organization
        )
        let ownedRepository = try ForgeRepositoryIdentity(
            forge: fixture.repository.forge,
            owner: "account",
            name: "aardvark"
        )
        let owned = try GitX.RepositoryForgeCloneCatalog.Entry(repository: ownedRepository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID,
            accountDisplayName: "account",
            credentialSource: .fineGrainedPersonalAccessToken,
            repositories: [organization, owned]
        )
        XCTAssertEqual(catalog.repositories.map(\.repository.name), ["aardvark", "gitx"])

        let ssh = try ForgeCloneRequest(
            accountID: fixture.accountID,
            repository: fixture.repository,
            relationship: .organization,
            transport: .ssh
        )
        let https = try ForgeCloneRequest(
            accountID: fixture.accountID,
            repository: fixture.repository,
            relationship: .organization,
            transport: .https
        )
        XCTAssertEqual(try GitX.RepositoryForgeCloneURLPolicy.url(for: ssh).absoluteString, "ssh://git@github.com/gitx/gitx.git")
        XCTAssertEqual(try GitX.RepositoryForgeCloneURLPolicy.url(for: https).absoluteString, "https://github.com/gitx/gitx.git")
    }

    func testSyncForkRunsServerMutationThenFetchesExactBoundForkBranch() async throws {
        let fixture = try PullRequestAppFixture()
        let plan = try ForgeSyncForkPlan(
            fork: fixture.fork,
            parent: fixture.repository,
            branch: ForgeRefName("main"),
            localFetchRemoteName: "origin"
        )
        let runner = RecordingPullRequestGitRunner(head: fixture.headCommit.value)
        let receipt = try await RepositorySyncForkCoordinator(
            service: StubPullRequestMutationService(),
            runner: runner
        ).sync(accountID: fixture.accountID, plan: plan)

        XCTAssertEqual(receipt.serverSummary, "Fork updated")
        XCTAssertEqual(receipt.fetchedRemote, "origin")
        XCTAssertEqual(runner.commands, [[
            "fetch", "--no-tags", "origin", "+refs/heads/main:refs/remotes/origin/main",
        ]])

        let failingRunner = RecordingPullRequestGitRunner(head: fixture.headCommit.value, failsFetch: true)
        do {
            _ = try await RepositorySyncForkCoordinator(
                service: StubPullRequestMutationService(),
                runner: failingRunner
            ).sync(accountID: fixture.accountID, plan: plan)
            XCTFail("Expected the completed-server/local-fetch split to remain visible")
        } catch {
            XCTAssertEqual(error as? RepositorySyncForkError, .localFetchFailed(serverSummary: "Fork updated"))
        }
    }
}

private func capturedError<T>(
    _ operation: () async throws -> T
) async -> Error? {
    do {
        _ = try await operation()
        return nil
    } catch {
        return error
    }
}

@MainActor
private struct CachedPushContext {
    let repositoryFixture: LocalPullRequestRepositoryFixture
    let binding: ForgeRepositoryBinding
    let branch: PBGitRef
    let cache: RepositoryPullRequestPreparationCache
}

@MainActor
private func makeCachedPushContext(fixture: PullRequestAppFixture) throws -> CachedPushContext {
    let repositoryFixture = try LocalPullRequestRepositoryFixture(
        remoteURL: "git@github.com:contributor/gitx.git"
    )
    do {
        let branch = try XCTUnwrap(repositoryFixture.repository.headRef()?.ref())
        let branchName = try ForgeRefName(branch.shortName())
        let localHead = try ForgeCommitID(repositoryFixture.repository.outputOfTask(withArguments: [
            "rev-parse", branch.ref,
        ]).trimmingCharacters(in: .whitespacesAndNewlines))
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "origin",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let head = ForgeBranchReference(
            repository: fixture.fork,
            name: branchName,
            commit: localHead
        )
        let preparation = try RepositoryPullRequestCreationPreparation(
            accountID: fixture.accountID,
            repository: fixture.repository,
            base: fixture.base,
            head: head,
            branchAlreadyPushed: false,
            commitsOldestFirst: [
                ForgePullRequestCommitSummary(id: localHead, subject: "Cached native PR"),
            ]
        )
        let initialForm = try XCTUnwrap(preparation.initialForms().forms.first)
        let key = try XCTUnwrap(RepositoryPullRequestPreparationCacheKey(
            binding: binding,
            branch: branchName,
            localHead: localHead,
            effectiveRemoteName: "origin",
            effectiveRemoteRepository: fixture.fork
        ))
        return CachedPushContext(
            repositoryFixture: repositoryFixture,
            binding: binding,
            branch: branch,
            cache: RepositoryPullRequestPreparationCache(
                key: key,
                preparation: preparation,
                initialForm: initialForm,
                expiresAt: .distantFuture
            )
        )
    } catch {
        repositoryFixture.cleanup()
        throw error
    }
}

private func unverifiedCreateCapability(
    fixture: PullRequestAppFixture
) throws -> ForgeOperationCapability {
    let credential = try ForgeCredentialReference(
        accountID: fixture.accountID,
        credentialID: ForgeCredentialID("rotated-fine-grained-token"),
        generation: ForgeCredentialGeneration(2)
    )
    let account = try ForgeAccount(
        id: fixture.accountID,
        login: "octocat",
        currentCredential: ForgeCredentialMetadata(
            reference: credential,
            source: .fineGrainedPersonalAccessToken
        )
    )
    let permissionEvidence = try ForgePermissionEvidence(
        credential: credential,
        repository: fixture.repository,
        freshness: .current,
        grants: ForgeRepositoryPermission.allCases.map {
            ForgePermissionGrant(permission: $0, authority: .unknown)
        }
    )
    let accessEvidence = ForgeRepositoryAccessEvidence(
        credential: credential,
        repository: fixture.repository,
        freshness: .current,
        status: .granted,
        role: .known(.write)
    )
    return ForgeCapabilityEvaluator.capability(
        account: account,
        repository: fixture.repository,
        operation: .createPullRequest,
        operationSupported: true,
        credentialAvailability: .available,
        now: Date(timeIntervalSince1970: 1),
        permissionEvidence: permissionEvidence,
        accessEvidence: accessEvidence,
        promotions: ForgeCapabilityPromotionLedger()
    )
}

@MainActor
final class RepositoryPullRequestUIControllerAppTests: XCTestCase {
    func testPublicModeOrdinaryPushNeverOffersCachedNativeCreation() async throws {
        let fixture = try PullRequestAppFixture()
        let service = CapabilityOnlyMutationService(
            capability: .verified(.knownAuthority)
        )
        let context = try makeCachedPushContext(fixture: fixture)
        defer { context.repositoryFixture.cleanup() }
        let remoteActions = RecordingRepositoryRemoteActions(events: [])
        let controller = RepositoryPullRequestUIController(
            repository: context.repositoryFixture.repository,
            windowController: PBGitWindowController(window: NSWindow()),
            remoteActions: remoteActions,
            service: service,
            destinationOpening: { _ in false },
            bindingResolving: { context.binding },
            postPushBrowserFallback: { _ in XCTFail("The recording coordinator owns fallback reporting") },
            createPullRequestControlResolving: {
                .publicReadOnly(action: "create a Pull Request")
            }
        )
        controller.installUITestOrdinaryPushPreparationCache(context.cache)

        controller.performPush(
            branch: context.branch,
            remote: nil,
            requiresConfirmation: true,
            initiallyCreatePullRequest: true
        )

        let invocation = try XCTUnwrap(remoteActions.invocations.first)
        XCTAssertNil(invocation.option)
        XCTAssertNil(invocation.offer)
        XCTAssertFalse(invocation.suppressesPostPushBrowserSuggestion)
        let requests = await service.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testCachedPreparationRechecksExactCapabilityAfterCredentialRotation() async throws {
        let fixture = try PullRequestAppFixture()
        let service = CapabilityOnlyMutationService(
            capability: .unavailable(.mismatchedCredentialEvidence)
        )
        let context = try makeCachedPushContext(fixture: fixture)
        defer { context.repositoryFixture.cleanup() }
        let remoteActions = RecordingRepositoryRemoteActions(events: [])
        let controller = RepositoryPullRequestUIController(
            repository: context.repositoryFixture.repository,
            windowController: PBGitWindowController(window: NSWindow()),
            remoteActions: remoteActions,
            service: service,
            destinationOpening: { _ in false },
            bindingResolving: { context.binding },
            postPushBrowserFallback: { _ in XCTFail("The recording coordinator owns fallback reporting") }
        )
        controller.installUITestOrdinaryPushPreparationCache(context.cache)

        controller.performPush(
            branch: context.branch,
            remote: nil,
            requiresConfirmation: true,
            initiallyCreatePullRequest: true
        )

        let invocation = try XCTUnwrap(remoteActions.invocations.first)
        let offer = try XCTUnwrap(invocation.offer)
        XCTAssertNil(invocation.option)
        XCTAssertFalse(offer.presentation.isEnabled)
        XCTAssertTrue(try XCTUnwrap(offer.presentation.helpText).contains("Checking"))
        let rotationWasRejected = await eventually {
            offer.presentation.helpText?.contains("exact GitHub account and repository authority") == true
        }
        XCTAssertTrue(rotationWasRejected)
        XCTAssertFalse(offer.presentation.isEnabled)
        XCTAssertFalse(invocation.suppressesPostPushBrowserSuggestion)
        let requests = await service.requests
        XCTAssertEqual(requests, [CapabilityOnlyMutationService.Request(
            accountID: fixture.accountID,
            repository: fixture.repository,
            operations: [.createPullRequest]
        )])
    }

    func testCachedPreparationUnavailableCapabilityKeepsOfferDisabledAndFallbackEligible() async throws {
        let fixture = try PullRequestAppFixture()
        let service = CapabilityOnlyMutationService(
            capability: .unavailable(.knownOperationRestriction)
        )
        let context = try makeCachedPushContext(fixture: fixture)
        defer { context.repositoryFixture.cleanup() }
        let remoteActions = RecordingRepositoryRemoteActions(events: [])
        let controller = RepositoryPullRequestUIController(
            repository: context.repositoryFixture.repository,
            windowController: PBGitWindowController(window: NSWindow()),
            remoteActions: remoteActions,
            service: service,
            destinationOpening: { _ in false },
            bindingResolving: { context.binding },
            postPushBrowserFallback: { _ in XCTFail("The recording coordinator owns fallback reporting") }
        )
        controller.installUITestOrdinaryPushPreparationCache(context.cache)

        controller.performPush(
            branch: context.branch,
            remote: nil,
            requiresConfirmation: true,
            initiallyCreatePullRequest: true
        )

        let invocation = try XCTUnwrap(remoteActions.invocations.first)
        let offer = try XCTUnwrap(invocation.offer)
        let restrictionBecameVisible = await eventually {
            offer.presentation.helpText?.contains("does not currently allow") == true
        }
        XCTAssertTrue(restrictionBecameVisible)
        XCTAssertFalse(offer.presentation.isEnabled)
        XCTAssertFalse(invocation.suppressesPostPushBrowserSuggestion)
    }

    func testCachedPreparationPreservesRawUnverifiedCapabilityPresentation() async throws {
        let fixture = try PullRequestAppFixture()
        let unverified = try unverifiedCreateCapability(fixture: fixture)
        let service = CapabilityOnlyMutationService(capability: unverified)
        let context = try makeCachedPushContext(fixture: fixture)
        defer { context.repositoryFixture.cleanup() }
        let remoteActions = RecordingRepositoryRemoteActions(events: [])
        let controller = RepositoryPullRequestUIController(
            repository: context.repositoryFixture.repository,
            windowController: PBGitWindowController(window: NSWindow()),
            remoteActions: remoteActions,
            service: service,
            destinationOpening: { _ in false },
            bindingResolving: { context.binding },
            postPushBrowserFallback: { _ in XCTFail("The recording coordinator owns fallback reporting") }
        )
        controller.installUITestOrdinaryPushPreparationCache(context.cache)

        controller.performPush(
            branch: context.branch,
            remote: nil,
            requiresConfirmation: true,
            initiallyCreatePullRequest: true
        )

        let invocation = try XCTUnwrap(remoteActions.invocations.first)
        let offer = try XCTUnwrap(invocation.offer)
        let unverifiedBecameVisible = await eventually {
            offer.presentation.isEnabled &&
                offer.presentation.helpText?.contains("fine-grained token") == true
        }
        XCTAssertTrue(unverifiedBecameVisible)
        XCTAssertEqual(
            offer.presentation,
            .capability(unverified, action: "create a Pull Request after pushing")
        )
        XCTAssertFalse(invocation.suppressesPostPushBrowserSuggestion)
    }

    func testBusyDeferredFlowKeepsValidatedBrowserFallbackForFollowingPush() throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "origin",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let repositoryFixture = try LocalPullRequestRepositoryFixture(
            remoteURL: "git@github.com:contributor/gitx.git"
        )
        defer { repositoryFixture.cleanup() }
        let windowController = PBGitWindowController(window: NSWindow())
        let remoteActions = RecordingRepositoryRemoteActions(events: [])
        let controller = RepositoryPullRequestUIController(
            repository: repositoryFixture.repository,
            windowController: windowController,
            remoteActions: remoteActions,
            service: FailingPreparationMutationService(),
            destinationOpening: { _ in false },
            bindingResolving: { binding },
            postPushBrowserFallback: { _ in XCTFail("The recording coordinator owns fallback reporting") }
        )
        let branch = try XCTUnwrap(repositoryFixture.repository.headRef()?.ref())

        controller.performPush(branch: branch, remote: nil, requiresConfirmation: true)
        controller.performPush(branch: branch, remote: nil, requiresConfirmation: true)

        XCTAssertEqual(remoteActions.invocations.count, 2)
        XCTAssertNotNil(remoteActions.invocations[0].offer)
        XCTAssertNil(remoteActions.invocations[1].option)
        XCTAssertNil(remoteActions.invocations[1].offer)
        XCTAssertFalse(remoteActions.invocations[1].suppressesPostPushBrowserSuggestion)
    }

    func testDeferredOrdinaryPushDoesNotWaitForPreparationAndOpensExactSelectedSheet() async throws {
        try await exerciseDeferredPush(repeatedNewRequest: false)
    }

    func testRepeatedNewRequestExplainsPendingPushWithoutAnotherPreparation() async throws {
        try await exerciseDeferredPush(repeatedNewRequest: true)
    }

    private func exerciseDeferredPush(repeatedNewRequest: Bool) async throws {
        let fixture = try PullRequestAppFixture()
        let context = try makeCachedPushContext(fixture: fixture)
        let preparation = context.cache.preparation
        let gate = IgnoringCancellationGate<RepositoryPullRequestCreationPreparation>()
        let bindingBox = PullRequestBindingBox()
        defer { context.repositoryFixture.cleanup() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let windowController = PBGitWindowController(window: window)
        let remoteActions = RecordingRepositoryRemoteActions(events: [
            .began(createPullRequestSelected: true),
            .succeeded,
        ])
        var browserFallbackCount = 0
        let controller = RepositoryPullRequestUIController(
            repository: context.repositoryFixture.repository,
            windowController: windowController,
            remoteActions: remoteActions,
            service: GatedPreparationMutationService(gate: gate),
            destinationOpening: { _ in false },
            bindingResolving: { bindingBox.binding },
            postPushBrowserFallback: { _ in browserFallbackCount += 1 }
        )
        bindingBox.binding = context.binding

        controller.performPush(
            branch: context.branch,
            remote: nil,
            requiresConfirmation: true,
            initiallyCreatePullRequest: true
        )

        XCTAssertEqual(remoteActions.invocations.count, 1)
        XCTAssertNil(remoteActions.invocations[0].option)
        XCTAssertEqual(remoteActions.invocations[0].offer?.initiallySelected, true)
        XCTAssertFalse(try XCTUnwrap(remoteActions.invocations[0].offer).presentation.isEnabled)
        XCTAssertTrue(try XCTUnwrap(remoteActions.invocations[0].offer?.presentation.helpText).contains("Checking"))
        XCTAssertNil(window.attachedSheet)
        if repeatedNewRequest {
            controller.newPullRequest()
            XCTAssertEqual(controller.activity?.message, "A Pull Request workflow is already pending. Finish or cancel it before starting another.")
            if controller.activity == nil {
                controller.invalidateOwner()
                await gate.release(preparation)
                return
            }
        }
        await gate.release(preparation)
        let capabilityBecameAvailable = await eventually {
            remoteActions.invocations[0].offer?.presentation.isEnabled == true
        }
        XCTAssertTrue(capabilityBecameAvailable)
        let didPresentSheet = await eventually { window.attachedSheet != nil }
        XCTAssertTrue(didPresentSheet)
        let sheetView = try XCTUnwrap(window.attachedSheet?.contentView)
        let title = try XCTUnwrap(descendant("GitX.PullRequest.Title", in: sheetView) as? NSTextField)
        XCTAssertEqual(title.stringValue, "Cached native PR")
        XCTAssertEqual(browserFallbackCount, 0)
    }

    func testUncheckedDeferredOrdinaryPushHasNoPullRequestNavigationSideEffect() throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "origin",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let bindingBox = PullRequestBindingBox()
        let repositoryFixture = try LocalPullRequestRepositoryFixture(remoteURL: "git@github.com:contributor/gitx.git")
        defer { repositoryFixture.cleanup() }
        let window = NSWindow()
        let windowController = PBGitWindowController(window: window)
        let remoteActions = RecordingRepositoryRemoteActions(events: [
            .began(createPullRequestSelected: false),
            .succeeded,
        ])
        var browserFallbackCount = 0
        let controller = try RepositoryPullRequestUIController(
            repository: repositoryFixture.repository,
            windowController: windowController,
            remoteActions: remoteActions,
            service: ImmediatePreparationMutationService(preparation: fixture.preparation()),
            destinationOpening: { _ in false },
            bindingResolving: { bindingBox.binding },
            postPushBrowserFallback: { _ in browserFallbackCount += 1 }
        )
        bindingBox.binding = binding

        try controller.performPush(
            branch: XCTUnwrap(repositoryFixture.repository.headRef()?.ref()),
            remote: nil,
            requiresConfirmation: true
        )

        XCTAssertEqual(remoteActions.invocations.count, 1)
        XCTAssertNotNil(remoteActions.invocations[0].offer)
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(browserFallbackCount, 0)
    }

    func testUnavailableDeferredPreparationKeepsCreateOfferDisabled() async throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "origin",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let bindingBox = PullRequestBindingBox()
        let repositoryFixture = try LocalPullRequestRepositoryFixture(
            remoteURL: "git@github.com:contributor/gitx.git"
        )
        defer { repositoryFixture.cleanup() }
        let windowController = PBGitWindowController(window: NSWindow())
        let remoteActions = RecordingRepositoryRemoteActions(events: [])
        let controller = RepositoryPullRequestUIController(
            repository: repositoryFixture.repository,
            windowController: windowController,
            remoteActions: remoteActions,
            service: FailingPreparationMutationService(),
            destinationOpening: { _ in false },
            bindingResolving: { bindingBox.binding },
            postPushBrowserFallback: { _ in XCTFail("The push has not completed") }
        )
        bindingBox.binding = binding

        try controller.performPush(
            branch: XCTUnwrap(repositoryFixture.repository.headRef()?.ref()),
            remote: nil,
            requiresConfirmation: true
        )

        let offer = try XCTUnwrap(remoteActions.invocations.first?.offer)
        let failureBecameVisible = await eventually {
            offer.presentation.helpText?.contains("Native Pull Request creation is unavailable") == true
        }
        XCTAssertTrue(failureBecameVisible)
        XCTAssertFalse(offer.presentation.isEnabled)
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0 ..< 1000 {
            if condition() {
                return true
            }
            await Task.yield()
        }
        return condition()
    }

    private func descendant(_ identifier: String, in view: NSView) -> NSView? {
        if view.accessibilityIdentifier() == identifier {
            return view
        }
        return view.subviews.lazy.compactMap { self.descendant(identifier, in: $0) }.first
    }
}

@MainActor
final class RepositoryMutationCompletionTests: XCTestCase {
    private enum OwnerState { case current, revoked, released }

    func testCompletionPreservesTheDraftWhenTheServerOutcomeHasAnotherRepository() async throws {
        for returnsIssue in [false, true] {
            let fixture = try DirectMutationFixture(started: expectation(description: "The captured server request executes once"))
            try await fixture.saveSubmittedDraft()
            let original = try await fixture.drafts.load(identity: fixture.identity)
            let destination: ForgeDestination = try returnsIssue
                ? .issue(fixture.app.repository, ForgeItemNumber(42))
                : .pullRequest(fixture.app.fork, ForgeItemNumber(42))
            await fixture.service.release(.created(destination))
            do {
                _ = try await fixture.operation.create(accountID: fixture.app.accountID, form: fixture.form, preparation: fixture.preparation)
                XCTFail("Only a Pull Request in the submitted repository can certify publication")
            } catch { XCTAssertEqual(error as? ForgePullRequestWorkflowError, .mismatchedRepository) }
            let retained = try await fixture.drafts.load(identity: fixture.identity)
            XCTAssertEqual(retained, original)
            let deletions = await fixture.drafts.conditionalDeletes
            XCTAssertEqual(deletions, 0)
            await fulfillment(of: [fixture.started], timeout: 5)
        }
    }

    func testCleanupFailurePreservesTheDraftAndTheActualSuccessfulResult() async throws {
        let fixture = try DirectMutationFixture(started: expectation(description: "The successful server request is not retried"))
        try await fixture.saveSubmittedDraft()
        let original = try await fixture.drafts.load(identity: fixture.identity)
        await fixture.drafts.failDeletion(true)
        await fixture.service.release(fixture.outcome)
        let actual = try await fixture.operation.create(accountID: fixture.app.accountID, form: fixture.form, preparation: fixture.preparation)
        XCTAssertEqual(actual, fixture.outcome)
        let retained = try await fixture.drafts.load(identity: fixture.identity)
        XCTAssertEqual(retained, original)
        let attempts = await fixture.service.createCount
        let deletions = await fixture.drafts.conditionalDeletes
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(deletions, 1)
        await fulfillment(of: [fixture.started], timeout: 5)
    }

    func testUnreadableSubmittedSnapshotDoesNotTurnServerSuccessIntoFailure() async throws {
        let fixture = try DirectMutationFixture(started: expectation(description: "A snapshot failure never resubmits the server request"))
        try await fixture.saveSubmittedDraft()
        let original = try await fixture.drafts.load(identity: fixture.identity)
        await fixture.drafts.failLoads(true)
        await fixture.service.release(fixture.outcome)
        let actual = try await fixture.operation.create(accountID: fixture.app.accountID, form: fixture.form, preparation: fixture.preparation)
        XCTAssertEqual(actual, fixture.outcome)
        await fixture.drafts.failLoads(false)
        let retained = try await fixture.drafts.load(identity: fixture.identity)
        let deletions = await fixture.drafts.conditionalDeletes
        XCTAssertEqual(retained, original)
        XCTAssertEqual(deletions, 0)
        await fulfillment(of: [fixture.started], timeout: 5)
    }

    func testMissingOrDifferentDraftContentSurvivesVerifiedPublication() async throws {
        for newer in [false, true] {
            let fixture = try DirectMutationFixture(started: expectation(description: "Publish without a matching snapshot"))
            if newer {
                try await fixture.drafts.save(identity: fixture.identity, content: ForgeDraftContent(title: "Other edit", body: "Keep this"), at: Date(timeIntervalSince1970: 100))
            }
            let original = try await fixture.drafts.load(identity: fixture.identity)
            await fixture.service.release(fixture.outcome)
            let actual = try await fixture.operation.create(accountID: fixture.app.accountID, form: fixture.form, preparation: fixture.preparation)
            XCTAssertEqual(actual, fixture.outcome)
            let retained = try await fixture.drafts.load(identity: fixture.identity)
            let deletions = await fixture.drafts.conditionalDeletes
            XCTAssertEqual(retained, original)
            XCTAssertEqual(deletions, 0)
            await fulfillment(of: [fixture.started], timeout: 5)
        }
    }

    func testFailedServerRequestPreservesItsOriginalDraftAndError() async throws {
        let fixture = try DirectMutationFixture(started: expectation(description: "The refused server request executes once"))
        try await fixture.saveSubmittedDraft()
        let original = try await fixture.drafts.load(identity: fixture.identity)
        await fixture.service.rejectMutations()
        do {
            _ = try await fixture.operation.create(accountID: fixture.app.accountID, form: fixture.form, preparation: fixture.preparation)
            XCTFail("The original server error must propagate")
        } catch { XCTAssertEqual(error as? CompletionFixtureError, .unavailable) }
        let retained = try await fixture.drafts.load(identity: fixture.identity)
        let deletions = await fixture.drafts.conditionalDeletes
        XCTAssertEqual(retained, original)
        XCTAssertEqual(deletions, 0)
        await fulfillment(of: [fixture.started], timeout: 5)
    }

    func testEditCompletionRejectsADifferentDestinationWithoutDeletingTheDraft() async throws {
        let fixture = try DirectMutationFixture(started: expectation(description: "The exact edit request executes once"))
        let snapshot = try ForgePullRequestEditableSnapshot(repository: fixture.app.repository, number: ForgeItemNumber(42), title: "Submitted", bodyMarkdown: "Text", updatedAt: Date(timeIntervalSince1970: 100))
        let identity = try RepositoryPullRequestDraftPolicy.editIdentity(accountID: fixture.app.accountID, snapshot: snapshot)
        let edit = try ForgePullRequestEdit(snapshot: snapshot, title: snapshot.title, bodyMarkdown: snapshot.bodyMarkdown)
        try await fixture.drafts.save(identity: identity, content: ForgeDraftContent(title: edit.title, body: edit.bodyMarkdown), at: snapshot.updatedAt)
        let original = try await fixture.drafts.load(identity: identity)
        try await fixture.service.releaseEdit(RepositoryPullRequestEditOutcome(snapshot: snapshot, destination: .pullRequest(fixture.app.repository, ForgeItemNumber(43))))
        do {
            _ = try await fixture.operation.edit(accountID: fixture.app.accountID, edit: edit, destination: .pullRequest(fixture.app.repository, snapshot.number), identity: identity, submittedDraft: original)
            XCTFail("Another destination cannot certify this edit")
        } catch { XCTAssertEqual(error as? ForgePullRequestWorkflowError, .mismatchedRepository) }
        let retained = try await fixture.drafts.load(identity: identity)
        XCTAssertEqual(retained, original)
        await fulfillment(of: [fixture.started], timeout: 5)
    }

    func testConditionalDraftDeletionPreservesNewerEditsAndSupportsLegacyPayloadEncoding() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("Conditional-draft-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try ForgeSQLiteStore(configuration: ForgeSQLiteConfiguration(databaseURL: root.appendingPathComponent("Forge.sqlite3"), recoveryDirectoryURL: root.appendingPathComponent("Recovery")))
        let store = ForgeSQLitePullRequestDraftStore(database: database)
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        try await store.save(identity: identity, content: ForgeDraftContent(title: "Submitted", body: "Old"), at: Date(timeIntervalSince1970: 100))
        let loaded = try await store.load(identity: identity)
        let submitted = try XCTUnwrap(loaded)
        try await store.save(identity: identity, content: ForgeDraftContent(title: "Newer", body: "Keep"), at: Date(timeIntervalSince1970: 101))
        let stale = try await store.delete(identity: identity, matching: submitted)
        XCTAssertFalse(stale)
        let interimValue = try await store.load(identity: identity)
        let interim = try XCTUnwrap(interimValue)
        XCTAssertEqual(interim.createdAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(interim.lastActivityAt, Date(timeIntervalSince1970: 101))
        // Identical text is still a distinct snapshot when its activity time advances.
        try await store.save(identity: identity, content: interim.content, at: Date(timeIntervalSince1970: 103))
        let timestampOnlyDeletion = try await store.delete(identity: identity, matching: interim)
        XCTAssertFalse(timestampOnlyDeletion)
        try await store.save(identity: identity, content: interim.content, at: Date(timeIntervalSince1970: 99))
        let updated = try await store.load(identity: identity)
        let newer = try XCTUnwrap(updated)
        XCTAssertEqual(newer.content, ForgeDraftContent(title: "Newer", body: "Keep"))
        XCTAssertEqual(newer.createdAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(newer.lastActivityAt, Date(timeIntervalSince1970: 103))
        let wrongIdentity = try ForgeDraftIdentity(accountID: fixture.accountID, destination: .pullRequest(repository: fixture.repository, number: ForgeItemNumber(42)))
        let wrong = try await store.delete(identity: wrongIdentity, matching: newer)
        XCTAssertFalse(wrong)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let legacyPayload = try encoder.encode(newer)
        let key = try ForgeSQLiteStore.encodedKey(identity)
        try await database.saveDurableRecord(ForgeSQLiteDurableRecord(kind: .draft, accountID: fixture.accountID, repository: fixture.repository, key: key, payload: legacyPayload, lastActivityAt: newer.lastActivityAt))
        let removed = try await store.delete(identity: identity, matching: newer)
        XCTAssertTrue(removed, "Deletion must use stored bytes rather than a freshly encoded snapshot")
        let missing = try await store.delete(identity: identity, matching: newer)
        XCTAssertFalse(missing)
        let absent = try await NullRepositoryPullRequestDraftStore().delete(identity: identity, matching: newer)
        XCTAssertFalse(absent)
        await database.close()
    }

    func testConditionalDraftDeletionProtectsMalformedMismatchedAndUnavailableStorage() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("Protected-draft-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try ForgeSQLiteStore(configuration: ForgeSQLiteConfiguration(databaseURL: root.appendingPathComponent("Forge.sqlite3"), recoveryDirectoryURL: root.appendingPathComponent("Recovery")))
        let store = ForgeSQLitePullRequestDraftStore(database: database)
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let submitted = try ForgeDraft(identity: identity, content: ForgeDraftContent(title: "Submitted", body: "Text"), createdAt: Date(timeIntervalSince1970: 100), lastActivityAt: Date(timeIntervalSince1970: 100))
        let otherIdentity = try ForgeDraftIdentity(accountID: fixture.accountID, destination: .pullRequest(repository: fixture.repository, number: ForgeItemNumber(42)))
        let other = try ForgeDraft(identity: otherIdentity, content: submitted.content, createdAt: submitted.createdAt, lastActivityAt: submitted.lastActivityAt)
        let key = try ForgeSQLiteStore.encodedKey(identity)
        for (payload, mismatchedIdentity) in try [(JSONEncoder().encode(other), true), (Data("invalid JSON".utf8), false)] {
            try await database.saveDurableRecord(ForgeSQLiteDurableRecord(kind: .draft, accountID: fixture.accountID, repository: fixture.repository, key: key, payload: payload, lastActivityAt: submitted.lastActivityAt))
            do {
                _ = try await store.delete(identity: identity, matching: submitted)
                XCTFail("Invalid stored evidence cannot be deleted")
            } catch {
                if mismatchedIdentity {
                    XCTAssertEqual(error as? RepositoryPullRequestServiceError, .draftUnavailable)
                } else {
                    XCTAssertTrue(error is DecodingError)
                }
            }
            let retained = try await database.durableRecord(kind: .draft, accountID: fixture.accountID, repository: fixture.repository, key: key)
            XCTAssertEqual(retained?.payload, payload)
        }
        await database.close()
        do {
            _ = try await store.delete(identity: identity, matching: submitted)
            XCTFail("Storage errors must propagate")
        } catch ForgeSQLiteError.closed {
            // Closed storage must fail rather than silently preserve a success value.
        } catch { XCTFail("Expected closed storage, got \(error)") }
    }

    func testCreateSuccessDeletesTheSubmittedDraftBeforeOpeningItsDestination() async throws {
        try await characterizeSuccessfulCreation(existing: false)
    }

    func testExistingPullRequestDeletesTheSubmittedDraftWithoutCreatingAgain() async throws {
        try await characterizeSuccessfulCreation(existing: true)
    }

    func testSuccessfulCreateCleansItsDraftAfterOwnerRevocationWithoutPresentation() async throws {
        try await characterizeSuccessfulCreation(existing: false, ownerState: .revoked)
    }

    func testSuccessfulCreateCleansItsDraftAfterAllPresentationOwnersDeallocate() async throws {
        try await characterizeSuccessfulCreation(existing: false, ownerState: .released)
    }

    func testOutcomeCallbackRevocationPreventsLaterPresentationCallbacks() async throws {
        try await characterizeSuccessfulCreation(existing: false, revokeDuringOutcome: true)
    }

    func testSuccessfulCreatePreservesNewerDraftEdits() async throws {
        try await characterizeSuccessfulCreation(existing: false, newerDraft: true)
    }

    func testSupersededAdmittedCreateSettlesItsFlowAndCleansItsDraft() async throws {
        try await characterizeSuccessfulCreation(existing: false, supersedeWithEdit: true)
    }

    func testStaleForkSyncAuthorizationRetryCannotReplaceANewerEditor() async throws {
        let alerts = ScopedAlertRunModalDriver()
        defer { alerts.restore() }
        let fixture = try PullRequestAppFixture()
        let local = try LocalPullRequestRepositoryFixture(remoteURL: "https://github.com/contributor/gitx.git")
        defer { local.cleanup() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450), styleMask: [.titled], backing: .buffered, defer: false)
        let owner = PBGitWindowController(window: window)
        defer { owner.close() }
        let service = AuthorizationSyncMutationService()
        let controller = RepositoryPullRequestUIController(repository: local.repository, windowController: owner,
                                                           remoteActions: RecordingRepositoryRemoteActions(events: []), service: service,
                                                           destinationOpening: { _ in false }, bindingResolving: { nil }, postPushBrowserFallback: { _ in })
        defer { controller.invalidateOwner() }
        window.makeKeyAndOrderFront(nil)
        let plan = try ForgeSyncForkPlan(fork: fixture.fork, parent: fixture.repository, branch: ForgeRefName("main"), localFetchRemoteName: "origin")
        controller.syncFork(accountID: fixture.accountID, plan: plan)
        await controller.mutationTask?.value
        let browser = try XCTUnwrap(window.attachedSheet)
        window.endSheet(browser, returnCode: .alertFirstButtonReturn)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil && window.attachedSheet !== browser }, object: nil)
        await fulfillment(of: [ready], timeout: 5)
        let retry = try XCTUnwrap(window.attachedSheet)
        let snapshot = try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: ForgeItemNumber(43), title: "New editor", bodyMarkdown: "Keep current ownership", updatedAt: .distantPast)
        controller.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: .pullRequest(fixture.repository, snapshot.number))
        window.endSheet(retry, returnCode: .alertFirstButtonReturn)
        let editor = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let content = window.attachedSheet?.contentView else { return false }
            return (self.find("GitX.PullRequest.Title", in: content) as? NSTextField)?.stringValue == snapshot.title
        }, object: nil)
        await fulfillment(of: [editor], timeout: 5)
        let calls = await service.calls
        XCTAssertEqual(calls, 1, "A stale authorization Retry must not supersede or resubmit")
        XCTAssertEqual(alerts.openedURLs.count, 1)
    }

    func testExplicitRevocationDisablesEveryWrappedPresentationCapability() throws {
        let fixture = try PullRequestAppFixture()
        let local = try LocalPullRequestRepositoryFixture(remoteURL: "https://github.com/contributor/gitx.git")
        defer { local.cleanup() }
        let window = NSWindow()
        let owner = PBGitWindowController(window: window)
        defer { owner.close() }
        let binding = try ForgeRepositoryBinding(localRemoteName: "origin", primaryRepository: fixture.repository, preferredAccount: fixture.accountID)
        let destination = try ForgeDestination.pullRequest(fixture.repository, ForgeItemNumber(42))
        var openings = 0
        var fallbacks = 0
        let controller = RepositoryPullRequestUIController(repository: local.repository, windowController: owner,
                                                           remoteActions: RecordingRepositoryRemoteActions(events: []), service: FailingPreparationMutationService(),
                                                           destinationOpening: { _ in openings += 1; return true }, bindingResolving: { binding },
                                                           postPushBrowserFallback: { _ in fallbacks += 1 })
        controller.invalidateOwner()
        XCTAssertFalse(controller.destinationOpening(destination))
        XCTAssertNil(controller.bindingResolving())
        controller.postPushBrowserFallback(nil)
        XCTAssertEqual(openings, 0)
        XCTAssertEqual(fallbacks, 0)
    }

    func testEscapedPresentationCapabilitiesDoNotRetainOrOutliveTheirController() throws {
        let fixture = try PullRequestAppFixture()
        let local = try LocalPullRequestRepositoryFixture(remoteURL: "https://github.com/contributor/gitx.git")
        defer { local.cleanup() }
        let owner = PBGitWindowController(window: NSWindow())
        defer { owner.close() }
        let box = PullRequestBindingBox()
        let binding = try ForgeRepositoryBinding(localRemoteName: "origin", primaryRepository: fixture.repository, preferredAccount: fixture.accountID)
        let destination = try ForgeDestination.pullRequest(fixture.repository, ForgeItemNumber(42))
        var openings = 0
        var fallbacks = 0
        var controller: RepositoryPullRequestUIController? = RepositoryPullRequestUIController(repository: local.repository, windowController: owner,
                                                                                               remoteActions: RecordingRepositoryRemoteActions(events: []), service: FailingPreparationMutationService(),
                                                                                               destinationOpening: { _ in openings += 1; return true }, bindingResolving: { box.binding },
                                                                                               postPushBrowserFallback: { _ in fallbacks += 1 })
        box.binding = binding
        let open = try XCTUnwrap(controller?.destinationOpening)
        let resolve = try XCTUnwrap(controller?.bindingResolving)
        let fallback = try XCTUnwrap(controller?.postPushBrowserFallback)
        XCTAssertNotNil(resolve())
        weak let weakController = controller
        controller = nil
        XCTAssertNil(weakController)
        XCTAssertFalse(open(destination))
        XCTAssertNil(resolve())
        fallback(nil)
        XCTAssertEqual(openings, 0)
        XCTAssertEqual(fallbacks, 0)
    }

    func testVerifiedSuccessCleansItsDraftAfterCancellationDuringTheServerRequest() async throws {
        try await characterizeSuccessfulCreation(existing: false, cancelAfterAdmission: true)
    }

    func testEditSuccessCleansItsDraftForTheCurrentOwner() async throws {
        try await exerciseEdit(ownerState: .current)
    }

    func testEditSuccessCleansItsDraftAfterOwnerRevocation() async throws {
        try await exerciseEdit(ownerState: .revoked)
    }

    func testEditSuccessCleansItsDraftAfterPresentationDeallocation() async throws {
        try await exerciseEdit(ownerState: .released)
    }

    func testEditPersistsItsFinalSubmittedPayloadBeforePublication() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Final submitted title", body: "Final submitted body"))
    }

    func testFinalEditSaveFailureStillPublishesAndPreservesUnverifiedDraft() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Published title", body: "Published body"), finalSaveFails: true)
    }

    func testFinalEditPublicationPreservesANewerDraftWrittenAfterAdmission() async throws {
        try await exerciseEdit(ownerState: .revoked, finalContent: ForgeDraftContent(title: "Submitted title", body: "Submitted body"), newerAfterAdmission: true)
    }

    func testFinalEditPreservesANewerDraftWrittenBeforeSubmission() async throws {
        try await exerciseEdit(ownerState: .released, finalContent: ForgeDraftContent(title: "Older editor title", body: "Older editor body"), newerBeforeSubmission: true)
    }

    func testConditionalEditSnapshotProtectsOtherConnectionsAndKeepsTimestampPolicy() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("conditional-edit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ForgeSQLiteConfiguration(databaseURL: root.appendingPathComponent("drafts.sqlite"), recoveryDirectoryURL: root.appendingPathComponent("Recovery"))
        let first = try ForgeSQLiteStore(configuration: config)
        let second = try ForgeSQLiteStore(configuration: config)
        let store = ForgeSQLitePullRequestDraftStore(database: first)
        let other = ForgeSQLitePullRequestDraftStore(database: second)
        let snapshot = try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: ForgeItemNumber(42), title: "Original", bodyMarkdown: "Original", updatedAt: Date(timeIntervalSince1970: 100))
        let identity = try RepositoryPullRequestDraftPolicy.editIdentity(accountID: fixture.accountID, snapshot: snapshot)
        let content = ForgeDraftContent(title: "Submitted", body: "Submitted")
        let created = try await store.saveSnapshot(identity: identity, content: content, at: snapshot.updatedAt, matching: nil)
        let original = try XCTUnwrap(created)
        let collision = try await other.saveSnapshot(identity: identity, content: content, at: .distantFuture, matching: nil)
        XCTAssertNil(collision)
        let earlier = try await store.saveSnapshot(identity: identity, content: content, at: .distantPast, matching: original)
        XCTAssertEqual(earlier, original)
        let newer = ForgeDraftContent(title: "Another editor", body: "Keep these bytes")
        try await other.save(identity: identity, content: newer, at: .distantFuture)
        let conflict = try await store.saveSnapshot(identity: identity, content: content, at: .distantFuture, matching: original)
        XCTAssertNil(conflict)
        let retained = try await store.load(identity: identity)
        XCTAssertEqual(retained?.content, newer)
        XCTAssertEqual(retained?.createdAt, snapshot.updatedAt)
        await first.close()
        await second.close()
    }

    func testStoredDraftSnapshotsPreserveFullPrecisionDatesForConditionalOperations() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("precise-draft-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try ForgeSQLiteStore(configuration: ForgeSQLiteConfiguration(databaseURL: root.appendingPathComponent("drafts.sqlite"), recoveryDirectoryURL: root.appendingPathComponent("Recovery")))
        let store = ForgeSQLitePullRequestDraftStore(database: database)
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let content = ForgeDraftContent(title: "Precise", body: "Retain every timestamp bit")
        let date = Date(timeIntervalSinceReferenceDate: 815_000_000.1234567)
        let saved = try await store.saveSnapshot(identity: identity, content: content, at: date)
        let loaded = try await store.load(identity: identity)
        XCTAssertEqual(saved, loaded)
        XCTAssertEqual(loaded?.createdAt, date)
        XCTAssertEqual(loaded?.lastActivityAt, date)
        let updated = try await store.saveSnapshot(identity: identity, content: content, at: date.addingTimeInterval(0.000001), matching: saved)
        let submitted = try XCTUnwrap(updated)
        let deleted = try await store.delete(identity: identity, matching: submitted)
        XCTAssertTrue(deleted)
        let remaining = try await store.load(identity: identity)
        XCTAssertNil(remaining)
        await database.close()
    }

    func testUnavailableEditorEvidenceCannotAdoptMatchingStoredContentForCleanup() async throws {
        let fixture = try PullRequestAppFixture()
        let snapshot = try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: ForgeItemNumber(42), title: "Same", bodyMarkdown: "Same", updatedAt: Date(timeIntervalSince1970: 100))
        let identity = try RepositoryPullRequestDraftPolicy.editIdentity(accountID: fixture.accountID, snapshot: snapshot)
        let drafts = CompletionDraftStore()
        let content = ForgeDraftContent(title: snapshot.title, body: snapshot.bodyMarkdown)
        let editor = RepositoryEditDraftSession(identity: identity, observed: nil)
        await drafts.failSaves(true)
        await editor.autosave(content, drafts: drafts, at: snapshot.updatedAt)
        await drafts.failSaves(false)
        try await drafts.save(identity: identity, content: content, at: snapshot.updatedAt)
        let eligible = await editor.saveSubmissionResult(content, drafts: drafts, at: .distantFuture).snapshot
        XCTAssertNil(eligible, "Matching text is insufficient after evidence became unavailable")
        let retained = try await drafts.load(identity: identity)
        XCTAssertEqual(retained?.lastActivityAt, snapshot.updatedAt)
    }

    func testSubmissionLifetimeRetainsUnsavedTextAcrossSupersessionAndAdmittedCompletion() throws {
        let fixture = try PullRequestAppFixture()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let content = ForgeDraftContent(title: "Exact submitted title", body: "Exact submitted body")
        let record = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: content)
        XCTAssertTrue(record.needsCloseProtection)
        record.supersede()
        record.persisted(.conflict)
        XCTAssertFalse(record.admit())
        XCTAssertTrue(record.finish())
        XCTAssertFalse(record.finish(), "Each operation settles exactly once")
        XCTAssertTrue(record.needsRecovery)
        XCTAssertEqual(record.recoveryContent, content)
        record.markRecoverySaved(content)
        XCTAssertFalse(record.needsCloseProtection)
        let changed = ForgeDraftContent(title: "Further edit", body: "Still memory-only")
        record.updateRecoveryContent(changed)
        XCTAssertTrue(record.needsCloseProtection)
        record.resolveRecovery()
        XCTAssertFalse(record.needsRecovery)

        let admitted = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: content)
        admitted.persisted(.unavailable)
        XCTAssertTrue(admitted.admit())
        admitted.supersede()
        XCTAssertEqual(admitted.phase, .admitted, "Presentation changes cannot cancel an admitted remote request")
        admitted.finish()
        XCTAssertTrue(admitted.needsRecovery)
    }

    func testRecoveryReasonPreservesAuthoritativeRejectionAndRequiresFreshDataAfterConflict() {
        XCTAssertEqual(RepositoryPullRequestRecoveryReason.message(for: ForgeGitHubPullRequestCompositionError.authoritative("The title is invalid.")),
                       "GitHub rejected the edit: The title is invalid. This recovered text has not been saved as a draft.")
        XCTAssertTrue(RepositoryPullRequestRecoveryReason.message(for: ForgePullRequestWorkflowError.editConflict).contains("refresh the Pull Request and open a new edit"))
        XCTAssertTrue(RepositoryPullRequestRecoveryReason.message(for: CancellationError()).contains("interrupted"))
    }

    func testUnsentDispositionDistinguishesSavedConflictingAndUnavailablePersistence() throws {
        let fixture = try PullRequestAppFixture()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let content = ForgeDraftContent(title: "Never sent", body: "Exact submitted text")
        let saved = try ForgeDraft(identity: identity, content: content, createdAt: .distantPast, lastActivityAt: .distantPast)
        for result in [RepositoryDraftSubmissionSave.saved(saved), .conflict, .unavailable] {
            let submission = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: content)
            submission.persisted(result)
            submission.supersede()
            XCTAssertFalse(submission.admit())
            submission.finish()
            XCTAssertEqual(submission.disposition, .notSent(savedAsDraft: result.snapshot != nil))
            XCTAssertEqual(submission.recoveryContent, content)
            XCTAssertEqual(submission.canRetire, result.snapshot != nil)
            XCTAssertEqual(submission.needsRecovery, result.snapshot == nil)
            XCTAssertTrue(submission.unsentNotice?.contains(result.snapshot == nil ? "has not been saved" : "saved as a draft") == true)
            XCTAssertEqual(submission.recoveryMessage, submission.unsentNotice)
        }
    }

    func testMutationHandleNeverCancelsAdmittedWorkAndRejectsUnadmittedSupersession() async {
        let started = expectation(description: "The admitted task starts")
        let gate = IgnoringCancellationGate<Bool>()
        var cancelled = true
        let admission = RepositoryPullRequestMutationAdmission()
        let task = Task { started.fulfill(); _ = await gate.wait(); cancelled = Task.isCancelled }
        admission.task = task
        XCTAssertTrue(admission.admit())
        await fulfillment(of: [started], timeout: 5)
        admission.supersede()
        admission.supersede()
        await gate.release(true)
        await task.value
        XCTAssertFalse(cancelled)
        admission.finish()
        XCTAssertTrue(admission.wasAdmitted)
        XCTAssertNil(admission.task)
        XCTAssertFalse(admission.admit())
        let pending = RepositoryPullRequestMutationAdmission()
        let pendingTask = Task {}
        pending.task = pendingTask
        pending.supersede()
        XCTAssertTrue(pendingTask.isCancelled)
        XCTAssertFalse(pending.admit())
        await pendingTask.value
    }

    func testTerminalDispositionDistinguishesRejectionUncertaintyAndKnownSuccess() throws {
        let fixture = try PullRequestAppFixture()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let content = ForgeDraftContent(title: "Exact", body: "Retain text")
        for (error, expected) in [(ForgePullRequestWorkflowError.editConflict as Error, RepositoryEditSubmissionLifetime.Disposition.rejected),
                                  (ForgeGitHubPullRequestCompositionError.authoritative("Rejected") as Error, .rejected),
                                  (CancellationError() as Error, .uncertain), (CompletionFixtureError.unavailable as Error, .uncertain)]
        {
            let submission = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: content)
            submission.persisted(.unavailable)
            XCTAssertTrue(submission.admit())
            submission.finish(error: error)
            XCTAssertEqual(submission.disposition, expected)
            XCTAssertEqual(submission.recoveryContent, content)
        }
        for saved in [false, true] {
            let submission = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: content)
            try submission.persisted(saved ? .saved(ForgeDraft(identity: identity, content: content, createdAt: .distantPast, lastActivityAt: .distantPast)) : .unavailable)
            submission.finish(error: CancellationError())
            XCTAssertEqual(submission.disposition, .notSent(savedAsDraft: saved))
            XCTAssertTrue(submission.recoveryMessage?.hasPrefix("This edit was not sent.") == true)
        }
        let submission = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: content)
        XCTAssertNil(submission.disposition)
        XCTAssertTrue(submission.admit())
        let snapshot = try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: ForgeItemNumber(42), title: "Exact", bodyMarkdown: content.body, updatedAt: .distantFuture)
        submission.finish(RepositoryPullRequestEditOutcome(snapshot: snapshot, destination: .pullRequest(fixture.repository, snapshot.number)))
        XCTAssertEqual(submission.disposition, .succeeded)
    }

    func testConflictFreshnessRequiresNewServerDataIndependentlyOfRecoveryLifetime() throws {
        let fixture = try PullRequestAppFixture()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        var freshness = RepositoryEditConflictFreshness()
        let rejected = Date(timeIntervalSince1970: 100)
        freshness.requireRefresh(identity: identity, after: rejected)
        freshness.requireRefresh(identity: identity, after: rejected.addingTimeInterval(-1))
        XCTAssertFalse(freshness.permits(identity: identity, updatedAt: rejected))
        XCTAssertFalse(freshness.permits(identity: identity, updatedAt: rejected.addingTimeInterval(-1)))
        XCTAssertTrue(freshness.permits(identity: identity, updatedAt: rejected.addingTimeInterval(1)))
        XCTAssertTrue(freshness.permits(identity: identity, updatedAt: rejected))
    }

    func testDraftQueueDrainsAfterFailureWithoutReorderingLaterWork() async throws {
        let queue = RepositoryDraftOperationQueue()
        let gate = IgnoringCancellationGate<Bool>()
        let started = expectation(description: "The first draft operation starts")
        var order: [String] = []
        let first = queue.enqueue { order.append("first"); started.fulfill(); _ = await gate.wait() }
        let failure: Task<Void, Error> = queue.enqueueThrowing { order.append("failure"); throw CompletionFixtureError.unavailable }
        let last = queue.enqueue { order.append("last"); return 42 }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(order, ["first"])
        await gate.release(true)
        await first.value
        do { try await failure.value; XCTFail("The failure must propagate") }
        catch { XCTAssertEqual(error as? CompletionFixtureError, .unavailable) }
        let result = await last.value
        XCTAssertEqual(result, 42)
        XCTAssertEqual(order, ["first", "failure", "last"])
        await queue.tail?.value
    }

    func testDeferredRecoveryPreservesAdmissionOrderAcrossOutOfOrderRemoteCompletion() throws {
        let fixture = try PullRequestAppFixture()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let first = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: ForgeDraftContent(title: "First", body: "First content"))
        let second = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: ForgeDraftContent(title: "Second", body: "Second content"))
        first.persisted(.unavailable)
        XCTAssertTrue(first.admit())
        second.persisted(.conflict)
        second.finish()
        XCTAssertTrue(RepositoryEditRecoveryOrder.ready(in: [first, second]).isEmpty)
        first.finish()
        XCTAssertEqual(RepositoryEditRecoveryOrder.ready(in: [first, second]).map(ObjectIdentifier.init), [ObjectIdentifier(first), ObjectIdentifier(second)])
        first.recoveryQueued = true
        XCTAssertEqual(RepositoryEditRecoveryOrder.ready(in: [first, second]).map(ObjectIdentifier.init), [ObjectIdentifier(second)])
        second.resolveRecovery()
        XCTAssertTrue(RepositoryEditRecoveryOrder.ready(in: [first, second]).isEmpty)
    }

    func testEditorQueueNeverReplacesAnActiveSheetAndPreservesPendingOrder() {
        var queue = RepositoryPullRequestEditorQueue()
        let first = UUID(), second = UUID(), third = UUID()
        queue.enqueue(first)
        queue.enqueue(second)
        queue.enqueue(second)
        XCTAssertNil(queue.takeNext(parentAvailable: false))
        XCTAssertEqual(queue.takeNext(parentAvailable: true), first)
        queue.enqueue(third)
        XCTAssertNil(queue.takeNext(parentAvailable: true))
        queue.finish(first)
        XCTAssertEqual(queue.takeNext(parentAvailable: true), second)
        queue.finish(second)
        XCTAssertEqual(queue.takeNext(parentAvailable: true), third)
        queue.invalidate()
        XCTAssertNil(queue.active)
        XCTAssertTrue(queue.waiting.isEmpty)
    }

    func testFinalSubmissionRetriesVerifiedExpectationAfterAutosaveStorageRecovers() async throws {
        let fixture = try PullRequestAppFixture()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let drafts = CompletionDraftStore()
        let initial = ForgeDraftContent(title: "Initial", body: "Original")
        let submitted = ForgeDraftContent(title: "Submitted", body: "Final text")
        let original = try await drafts.saveSnapshot(identity: identity, content: initial, at: Date(timeIntervalSince1970: 100))
        let editor = RepositoryEditDraftSession(identity: identity, observed: original)
        await drafts.failSaves(true)
        await editor.autosave(submitted, drafts: drafts, at: Date(timeIntervalSince1970: 101))
        let afterFailure = try await drafts.load(identity: identity)
        XCTAssertEqual(afterFailure, original, "Failed autosave preserves the last verified stored snapshot")
        await drafts.failSaves(false)
        let saved = await editor.saveSubmissionResult(submitted, drafts: drafts, at: Date(timeIntervalSince1970: 102)).snapshot
        XCTAssertEqual(saved?.content, submitted)
        let stored = try await drafts.load(identity: identity)
        XCTAssertEqual(stored?.content, submitted)
        XCTAssertEqual(stored?.createdAt, original?.createdAt)
    }

    func testFinalSubmissionRetriesKnownAbsenceWithoutAdoptingAnotherDraft() async throws {
        let fixture = try PullRequestAppFixture()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let drafts = CompletionDraftStore()
        let content = ForgeDraftContent(title: "Submitted", body: "Keep this text")
        let editor = RepositoryEditDraftSession(identity: identity, observed: nil)
        await drafts.failSaves(true)
        await editor.autosave(content, drafts: drafts, at: Date(timeIntervalSince1970: 100))
        await drafts.failSaves(false)
        let saved = await editor.saveSubmissionResult(content, drafts: drafts, at: Date(timeIntervalSince1970: 101)).snapshot
        XCTAssertEqual(saved?.content, content)
    }

    func testUnsavedServerConflictRecoversExactTextAndRequiresAFreshNormalEdit() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Conflicting title", body: "Preserve the intended edit"), finalSaveFails: true, remoteFails: true, remoteConflict: true)
    }

    func testFailedUnsavedEditReopensRecoveryWithoutOverwritingStoredDraft() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Unsaved title", body: "Unsaved body"), finalSaveFails: true, remoteFails: true)
    }

    func testFinishedRecoveryBlocksReopeningWithoutClaimingRemoteWorkIsPending() async throws {
        try await exerciseRecovery(.reopenBeforeRecoverySave)
    }

    func testRecoveryCopyLeavesStoredDraftUntouched() async throws {
        try await exerciseRecovery(.copy)
    }

    func testRecoverySaveRequiresConfirmationAndKeepsExactSubmittedText() async throws {
        try await exerciseRecovery(.save)
    }

    func testRecoverySaveProtectsAConcurrentEditDuringConfirmation() async throws {
        try await exerciseRecovery(.conflict)
    }

    func testRecoverySaveRefusesDuplicateClicksWhileConfirmationIsPending() async throws {
        try await exerciseRecovery(.duplicate)
    }

    func testRecoverySaveCanInsertAfterVerifiedAbsence() async throws {
        try await exerciseRecovery(.insert)
    }

    func testRecoverySaveFailureKeepsBothDraftAndRecoveryText() async throws {
        try await exerciseRecovery(.unavailable)
    }

    func testRecoveryCloseWarnsBeforeDiscardingMemoryOnlyText() async throws {
        try await exerciseRecovery(.close)
    }

    func testFailedUnsavedEditCannotReopenAfterOwnerRevocation() async throws {
        try await exerciseEdit(ownerState: .revoked, finalContent: ForgeDraftContent(title: "Unsaved", body: "Revoked"), finalSaveFails: true, remoteFails: true)
    }

    func testFailedUnsavedEditCannotReopenAfterOwnerDeallocation() async throws {
        try await exerciseEdit(ownerState: .released, finalContent: ForgeDraftContent(title: "Unsaved", body: "Released"), finalSaveFails: true, remoteFails: true)
    }

    func testFinalSubmissionPersistenceDrainsBeforeLaterAutosavesDespiteMutationCancellation() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Final snapshot", body: "Persist before the next editor"), pauseFinalSave: true)
    }

    func testRejectedReplacementDoesNotCancelAnEditAwaitingFinalPersistence() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Still submitted", body: "A rejected new action does not replace this edit"), pauseFinalSave: true, rejectReplacement: true)
    }

    func testCancelledPushConfirmationLeavesThePendingEditEligible() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Still sent", body: "Confirmation was cancelled"), pauseFinalSave: true, pushReplacement: false)
    }

    func testAcceptedOrdinaryPushSupersedesAnEditAwaitingAdmission() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saved unsent", body: "Push began first"), pauseFinalSave: true, pushReplacement: true)
    }

    func testOwnerRevocationBeforeAdmissionDrainsPersistenceWithoutSending() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Durable", body: "Owner closed before admission"), pauseFinalSave: true, revokeBeforeAdmission: true)
    }

    func testRejectedRecoveryEnqueueCanBeRetriedByTheCurrentOwner() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Retained", body: "Enqueue must be acknowledged"), finalSaveFails: true, pauseFinalSave: true, rejectRecoveryEnqueue: true)
    }

    func testKeepEditingPreservesPendingPersistenceAndExplainsThePhase() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saving", body: "Keep pending text"), pauseFinalSave: true, keepEditingWhilePending: true)
    }

    func testStaleConflictReplacementDoesNotCancelAnotherEditAwaitingPersistence() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Conflict first", body: "Keep the newer pending edit eligible"), remoteFails: true, remoteConflict: true, rejectStaleReplacement: true)
    }

    func testSavedConflictShowsSpecificRefreshGuidanceAndRetiresItsRecord() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saved conflict", body: "Keep the durable draft"), remoteFails: true, remoteConflict: true)
    }

    func testPreAdmissionDraftConflictRetainsTheNotSentReasonAndNewerStoredText() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Not sent", body: "Keep both versions"), newerBeforeSubmission: true, pauseFinalSave: true)
    }

    func testAcceptedPreflightPreservesRecoveryAndRequiresConsentAgain() async throws {
        try await exerciseRecovery(.preflightWithoutClosing)
    }

    func testAcceptedPreflightPreservesAnAdmittedRecoverySave() async throws {
        try await exerciseRecovery(.preflightDuringWrite)
    }

    func testAcceptedPreflightPreservesRecoveryLoadingAndReplacementConsent() async throws {
        try await exerciseRecovery(.preflightDuringLoad)
        try await exerciseRecovery(.preflightDuringConsent)
    }

    func testDeferredUnsentNoticeStartsExpiryOnlyWhenDisplayed() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Queued", body: "Unsent"), pauseFinalSave: true, noticeTest: .queued)
    }

    func testNoticeTimerDoesNotRetainTheController() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saved", body: "Unsent"), pauseFinalSave: true, pushReplacement: true, noticeTest: .release)
    }

    func testUnsentNoticeExpiresAfterEightSeconds() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saved", body: "Unsent"), pauseFinalSave: true, pushReplacement: true, noticeTest: .expire)
    }

    func testOldNoticeExpiryCannotClearNewBusyActivity() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saved", body: "Unsent"), pauseFinalSave: true, pushReplacement: true, noticeTest: .replacement)
    }

    func testOwnerRevocationCancelsNoticeExpiry() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saved", body: "Unsent"), pauseFinalSave: true, pushReplacement: true, noticeTest: .revocation)
    }

    func testKeepEditingDuringRecoveryWriteRecordsTheCompletedSave() async throws {
        try await exerciseRecovery(.keepEditingDuringWrite)
    }

    func testKeepEditingAtWindowClosePreservesRecoveryLoadingAndThenSaves() async throws {
        try await exerciseRecovery(.windowKeepEditingDuringLoad)
    }

    func testKeepEditingAtWindowClosePreservesReplacementConsentAndThenSaves() async throws {
        try await exerciseRecovery(.windowKeepEditingDuringConsent)
    }

    func testKeepEditingAtWindowClosePreservesAnAdmittedRecoveryWrite() async throws {
        try await exerciseRecovery(.windowKeepEditingDuringWrite)
    }

    func testClosingConflictRecoveryDoesNotRemoveTheFreshSnapshotRequirement() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Conflict", body: "Keep this text"), finalSaveFails: true, remoteFails: true, recoveryAction: .closeConflictThenReopen, remoteConflict: true)
    }

    #if DEBUG
        func testAcceptedCreateWaitingForSheetSupersedesPendingEditBeforeAdmission() async throws {
            try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saved before replacement", body: "Do not publish this replaced edit"), pauseFinalSave: true, queuedCreateReplacement: true)
        }

        func testReadyCreateSheetCanAppearWhileAnotherEditorWaitsForRemoteCompletion() async throws {
            try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Waiting", body: "Unrelated sheets remain available"), reopenWhileAdmitted: true, unrelatedCreate: true)
        }
    #endif

    func testCancelledUnsavedFinalPersistenceRetainsRecoveryBeforeReopeningEdit() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Cancelled exact text", body: "Keep this unsaved content"), finalSaveFails: true, pauseFinalSave: true)
    }

    func testReopeningAdmittedEditWaitsForSuccessAndLoadsTheReturnedSnapshot() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Remote current title", body: "Remote current body"), reopenWhileAdmitted: true)
    }

    func testWaitingEditRequiresFreshSnapshotAfterAdmittedConflictWithSavedText() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Saved conflicting title", body: "Keep this durable draft while requiring refreshed server data"), remoteFails: true, remoteConflict: true, reopenWhileAdmitted: true)
    }

    func testRepeatedAcceptedReplacementDoesNotCancelAnAdmittedEdit() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Admitted", body: "Finish exactly once"), reopenWhileAdmitted: true, repeatReplacement: true)
    }

    func testReopeningFailedUnsavedAdmittedEditPresentsRecoveryFirst() async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Unsaved in-flight text", body: "Preserve after failure"), finalSaveFails: true, remoteFails: true, reopenWhileAdmitted: true)
    }

    func testClosingRecoveryDuringLoadDoesNotStrandLaterEditorPersistence() async throws {
        try await exerciseRecovery(.closeDuringLoad)
    }

    func testExplicitWindowCloseWarnsAboutMemoryOnlyRecoveryAndCanBeCancelled() async throws {
        try await exerciseRecovery(.windowClose)
    }

    func testOwnerRevocationAbortsRecoveryConfirmationWithoutSaving() async throws {
        try await exerciseRecovery(.revoke)
    }

    private enum NoticeTest: Sendable { case expire, replacement, revocation, release, queued }

    private actor NoticeDelay {
        let started: XCTestExpectation
        private(set) var durations: [Duration] = []
        private var continuation: CheckedContinuation<Void, Never>?
        init(started: XCTestExpectation) {
            self.started = started
        }

        func wait(_ duration: Duration) async {
            durations.append(duration)
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                started.fulfill()
            }
        }

        func fire() {
            continuation?.resume(); continuation = nil
        }
    }

    private enum RecoveryAction { case reopenBeforeRecoverySave, preflightWithoutClosing, preflightDuringWrite, preflightDuringLoad, preflightDuringConsent, inspect, copy, save, insert, conflict, unavailable, close, revoke, duplicate, closeDuringLoad, windowClose, keepEditingDuringWrite, windowKeepEditingDuringWrite, closeConflictThenReopen, windowKeepEditingDuringLoad, windowKeepEditingDuringConsent }

    private func exerciseRecovery(_ action: RecoveryAction) async throws {
        try await exerciseEdit(ownerState: .current, finalContent: ForgeDraftContent(title: "Unsaved title", body: "Unsaved body"), finalSaveFails: true, remoteFails: true, recoveryAction: action)
    }

    private func exerciseEdit(ownerState: OwnerState, finalContent: ForgeDraftContent? = nil, finalSaveFails: Bool = false, newerAfterAdmission: Bool = false, newerBeforeSubmission: Bool = false, remoteFails: Bool = false, recoveryAction: RecoveryAction = .inspect, pauseFinalSave: Bool = false, remoteConflict: Bool = false, reopenWhileAdmitted: Bool = false, repeatReplacement: Bool = false, rejectReplacement: Bool = false, unrelatedCreate: Bool = false, pushReplacement: Bool? = nil, revokeBeforeAdmission: Bool = false, rejectRecoveryEnqueue: Bool = false, keepEditingWhilePending: Bool = false, queuedCreateReplacement: Bool = false, rejectStaleReplacement: Bool = false, noticeTest: NoticeTest? = nil) async throws {
        let fixture = try PullRequestAppFixture()
        let local = try LocalPullRequestRepositoryFixture(remoteURL: "https://github.com/contributor/gitx.git")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450), styleMask: [.titled], backing: .buffered, defer: false)
        // Initialize the Swift superclass layout before allocating through its
        // Objective-C compatibility declaration, matching WindowControllerTests.
        let nativeClass: AnyClass = ForgeWindowFixtureTools.windowControllerClass()
        XCTAssertEqual(ObjectIdentifier(nativeClass), ObjectIdentifier(PBGitWindowController.self))
        var owner: PBGitWindowController? = PBRecoveryEnqueueWindow(window: window)
        var externalOwnerIsCurrent = true
        weak let weakOwner = owner
        let started = XCTestExpectation(description: "The edit reaches its captured service")
        let service = try CompletionMutationService(preparation: fixture.preparation(), started: started)
        await service.failEditAfterAdmission(remoteFails, conflict: remoteConflict)
        let drafts = CompletionDraftStore()
        let snapshot = try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: ForgeItemNumber(42), title: "Submitted edit", bodyMarkdown: "Submitted body", updatedAt: Date(timeIntervalSince1970: 100))
        let destination = ForgeDestination.pullRequest(fixture.repository, snapshot.number)
        let currentSnapshot = reopenWhileAdmitted ? try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: snapshot.number, title: finalContent?.title ?? snapshot.title,
                                                                                         bodyMarkdown: finalContent?.body ?? snapshot.bodyMarkdown, updatedAt: Date(timeIntervalSince1970: 101)) : snapshot
        let outcome = RepositoryPullRequestEditOutcome(snapshot: currentSnapshot, destination: destination)
        let identity = try RepositoryPullRequestDraftPolicy.editIdentity(accountID: fixture.accountID, snapshot: snapshot)
        let initialContent = ForgeDraftContent(title: snapshot.title, body: snapshot.bodyMarkdown)
        try await drafts.save(identity: identity, content: initialContent, at: snapshot.updatedAt)
        let delayStarted = XCTestExpectation(description: "The notice expiry is scheduled")
        let noticeDelay = NoticeDelay(started: delayStarted)
        var openings: [ForgeDestination] = []
        var controller: RepositoryPullRequestUIController? = try RepositoryPullRequestUIController(repository: local.repository, windowController: XCTUnwrap(owner),
                                                                                                   ownerIsCurrent: { externalOwnerIsCurrent }, remoteActions: RecordingRepositoryRemoteActions(events: pushReplacement == true ? [.began(createPullRequestSelected: false)] : [.cancelled]), service: service, drafts: drafts,
                                                                                                   destinationOpening: { openings.append($0); return true }, bindingResolving: { nil }, postPushBrowserFallback: { _ in XCTFail("An edit never opens push fallback") }, noticeDelay: { duration in
                                                                                                       if noticeTest != nil {
                                                                                                           await noticeDelay.wait(duration)
                                                                                                       } else {
                                                                                                           try await Task.sleep(for: duration)
                                                                                                       }
                                                                                                   })
        weak let weakController = controller
        var saveWait: Task<Void, Never>?
        let persistenceGate = IgnoringCancellationGate<Bool>()
        defer {
            saveWait?.cancel()
            Task {
                await noticeDelay.fire()
                await persistenceGate.release(true)
                await drafts.releaseSaveWaiters()
                await service.releaseEdit(outcome)
            }
            controller?.invalidateOwner()
            owner?.close()
            window.close()
            local.cleanup()
        }
        window.makeKeyAndOrderFront(nil)
        controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
        await fulfillment(of: [ready], timeout: 5)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let button = try XCTUnwrap(find("GitX.PullRequest.Submit", in: XCTUnwrap(sheet.contentView)) as? NSButton)
        let savesReady = expectation(description: "Initial editor autosave finishes")
        saveWait = Task {
            await drafts.waitForSaves(2)
            guard !Task.isCancelled else { return }
            savesReady.fulfill()
        }
        await fulfillment(of: [savesReady], timeout: 5)
        let newerContent = ForgeDraftContent(title: "Newer local title", body: "Keep the newer edit")
        if newerBeforeSubmission {
            try await drafts.save(identity: identity, content: newerContent, at: .distantFuture)
        }
        if finalSaveFails {
            await drafts.failSaves(true)
        }
        if let finalContent {
            let title = try XCTUnwrap(find("GitX.PullRequest.Title", in: XCTUnwrap(sheet.contentView)) as? NSTextField)
            let body = try XCTUnwrap(find("GitX.PullRequest.Body", in: XCTUnwrap(sheet.contentView)) as? NSTextView)
            title.stringValue = finalContent.title ?? ""
            body.string = finalContent.body
        }
        let finalSaveStarted = pauseFinalSave ? expectation(description: "Final conditional persistence starts") : nil
        if let finalSaveStarted {
            await drafts.holdNextConditionalSave(persistenceGate, started: finalSaveStarted)
        }
        button.performClick(nil)
        if let finalSaveStarted {
            await fulfillment(of: [finalSaveStarted], timeout: 5)
            let savingMutation = try XCTUnwrap(controller?.mutationTask)
            #if DEBUG
                if queuedCreateReplacement {
                    await waitForNoSheet(on: window)
                    let blockingSheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
                    blockingSheet.isReleasedWhenClosed = false
                    window.beginSheet(blockingSheet, completionHandler: nil)
                    defer {
                        if blockingSheet.sheetParent != nil {
                            window.endSheet(blockingSheet)
                        }
                        blockingSheet.close()
                    }
                    let preparation = try fixture.preparation()
                    try controller?.beginUITestCreateJourney(preparation: preparation, initialForm: XCTUnwrap(preparation.initialForms().forms.first), branch: nil, requiresPush: false)
                    XCTAssertTrue(window.attachedSheet === blockingSheet, "An accepted create must wait for the occupied sheet slot")
                    await service.releaseEdit(outcome)
                    await persistenceGate.release(true)
                    await savingMutation.value
                    let calls = await service.editCount
                    XCTAssertEqual(calls, 0, "The accepted replacement must supersede before its sheet can appear")
                    XCTAssertTrue(controller?.activity?.message.contains("saved as a draft") == true)
                    let stored = try await drafts.load(identity: identity)
                    XCTAssertEqual(stored?.content, finalContent)
                    window.endSheet(blockingSheet)
                    let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil && window.attachedSheet !== blockingSheet }, object: nil)
                    await fulfillment(of: [ready], timeout: 5)
                    XCTAssertEqual(try (find("GitX.PullRequest.Submit", in: XCTUnwrap(window.attachedSheet?.contentView)) as? NSButton)?.title, "Create Pull Request")
                    return
                }
            #endif
            if revokeBeforeAdmission {
                controller?.invalidateOwner()
                await persistenceGate.release(true)
                await savingMutation.value
                let calls = await service.editCount
                XCTAssertEqual(calls, 0)
                let stored = try await drafts.load(identity: identity)
                XCTAssertEqual(stored?.content, finalContent)
                XCTAssertNil(window.attachedSheet)
                return
            }
            if rejectReplacement || pushReplacement == false || keepEditingWhilePending {
                if rejectReplacement {
                    controller?.newPullRequest()
                }
                if pushReplacement == false {
                    controller?.performPush(branch: local.repository.headRef()?.ref(), remote: nil, requiresConfirmation: true)
                }
                if keepEditingWhilePending {
                    await waitForNoSheet(on: window)
                    let close = { controller?.invalidateOwner(); owner?.close() }
                    if controller?.confirmClosingIfNeeded(close) != true {
                        close()
                    }
                    let warning = try await attachedSheet(of: window, identifier: "GitX.PullRequest.Recovery.WindowCloseConfirmation")
                    let messages = try strings(in: XCTUnwrap(warning.contentView)).joined(separator: " ")
                    XCTAssertTrue(messages.contains("still being saved or sent"))
                    XCTAssertFalse(messages.contains("copy or save"))
                    try attachScreenshot(of: warning, named: "Close warning while final Pull Request persistence is pending")
                    try XCTUnwrap(self.button(titled: "Keep Editing", in: XCTUnwrap(warning.contentView))).performClick(nil)
                    await waitForNoSheet(on: window)
                    XCTAssertTrue(window.isVisible)
                }
                await persistenceGate.release(true)
                await fulfillment(of: [started], timeout: 5)
                await service.releaseEdit(outcome)
                await savingMutation.value
                let calls = await service.editCount
                XCTAssertEqual(calls, 1)
                return
            }
            if pushReplacement == true {
                controller?.performPush(branch: local.repository.headRef()?.ref(), remote: nil, requiresConfirmation: true)
                await service.releaseEdit(outcome)
                await persistenceGate.release(true)
                await savingMutation.value
                let calls = await service.editCount
                XCTAssertEqual(calls, 0, "The push's accepted execution must supersede the edit before admission")
                let stored = try await drafts.load(identity: identity)
                XCTAssertEqual(stored?.content, finalContent)
                XCTAssertTrue(controller?.activity?.message.contains("saved as a draft") == true)
                if let noticeTest {
                    await fulfillment(of: [delayStarted], timeout: 2)
                    let durations = await noticeDelay.durations
                    XCTAssertEqual(durations, [.seconds(8)])
                    let expiry = try XCTUnwrap(controller?.activityExpiryTask)
                    if noticeTest == .replacement {
                        let loading = expectation(description: "A new editor is waiting for persistence")
                        let loadGate = IgnoringCancellationGate<Bool>()
                        defer { Task { await loadGate.release(true) } }
                        await drafts.holdNextLoad(loadGate, started: loading)
                        controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
                        await fulfillment(of: [loading], timeout: 5)
                        let waiting = controller?.activity
                        XCTAssertTrue(waiting?.isBusy == true)
                        await noticeDelay.fire()
                        await expiry.value
                        XCTAssertEqual(controller?.activity, waiting)
                    } else {
                        if noticeTest == .revocation {
                            controller?.invalidateOwner()
                        }
                        if noticeTest == .release {
                            controller = nil
                            XCTAssertNil(weakController, "A suspended expiry must not retain its controller")
                        }
                        await noticeDelay.fire()
                        await expiry.value
                        XCTAssertNil(controller?.activity)
                        XCTAssertNil(controller?.activityExpiryTask)
                    }
                }
                return
            }
            controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
            await waitForNoSheet(on: window)
            XCTAssertNil(window.attachedSheet, "Reopening must wait for final persistence before loading and presenting restored text")
            let beforeRelease = await drafts.savedContents
            XCTAssertEqual(beforeRelease.count, newerBeforeSubmission ? 3 : 2, "A later autosave must wait behind admitted final persistence")
            if rejectRecoveryEnqueue {
                (owner as? PBRecoveryEnqueueWindow)?.onNextWindowRead = { externalOwnerIsCurrent = false }
            }
            let displayGate = IgnoringCancellationGate<Bool>()
            defer { Task { await displayGate.release(true) } }
            let displayStarted = XCTestExpectation(description: "Busy editor waits before the queued notice is visible")
            if noticeTest == .queued {
                await drafts.holdNextLoad(displayGate, started: displayStarted)
            }
            await persistenceGate.release(true)
            if noticeTest == .queued {
                await savingMutation.value
                await fulfillment(of: [displayStarted], timeout: 5)
                XCTAssertTrue(controller?.activity?.isBusy == true)
                let durations = await noticeDelay.durations
                XCTAssertTrue(durations.isEmpty)
                XCTAssertNil(controller?.activityExpiryTask)
                await displayGate.release(true)
            }
            if rejectRecoveryEnqueue {
                await savingMutation.value
                XCTAssertFalse(externalOwnerIsCurrent)
                XCTAssertNil(window.attachedSheet)
                externalOwnerIsCurrent = true
                controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
            }
            let replacement = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil && window.attachedSheet !== sheet }, object: nil)
            await fulfillment(of: [replacement], timeout: 5)
            let reopened = try XCTUnwrap(window.attachedSheet?.contentView)
            XCTAssertEqual((find("GitX.PullRequest.Title", in: reopened) as? NSTextField)?.stringValue, finalContent?.title)
            if finalSaveFails || newerBeforeSubmission {
                await savingMutation.value
                XCTAssertNotNil(find("GitX.PullRequest.Recovery.Copy", in: reopened))
                XCTAssertEqual((find("GitX.PullRequest.Recovery.Notice", in: reopened) as? NSTextField)?.stringValue,
                               "This edit was not sent because another action replaced it before submission. This recovered text has not been saved as a draft.")
                try attachScreenshot(of: XCTUnwrap(window.attachedSheet), named: "Unsent edit recovered before remote admission")
                let stored = try await drafts.load(identity: identity)
                XCTAssertEqual(stored?.content, newerBeforeSubmission ? newerContent : initialContent)
                let calls = await service.editCount
                XCTAssertEqual(calls, 0)
                return
            }
            let ordered = expectation(description: "Both persistence attempts drain")
            saveWait = Task {
                await drafts.waitForSaves(4)
                guard !Task.isCancelled else { return }
                ordered.fulfill()
            }
            await fulfillment(of: [ordered], timeout: 5)
            await savingMutation.value
            XCTAssertTrue(controller?.activity?.message.contains("saved as a draft") == true)
            XCTAssertEqual(controller?.retainedSubmissionCount, 0, "Durable unsent submissions must retire after settlement")
            let saved = await drafts.savedContents
            XCTAssertEqual(Array(saved.suffix(2)), try [XCTUnwrap(finalContent), XCTUnwrap(finalContent)])
            let calls = await service.editCount
            XCTAssertEqual(calls, 0, "Cancellation before remote admission must not submit the cancelled mutation")
            if noticeTest == .queued {
                await fulfillment(of: [delayStarted], timeout: 5)
                let durations = await noticeDelay.durations
                XCTAssertEqual(durations, [.seconds(8)])
                let expiry = try XCTUnwrap(controller?.activityExpiryTask)
                await noticeDelay.fire()
                await expiry.value
                XCTAssertNil(controller?.activity)
            }
            return
        }
        await fulfillment(of: [started], timeout: 5)
        if let finalContent {
            let submittedDraft = try await drafts.load(identity: identity)
            XCTAssertEqual(submittedDraft?.content, newerBeforeSubmission ? newerContent : finalSaveFails ? initialContent : finalContent, "Final persistence must preserve another editor's newer draft")
        }
        let admitted = try XCTUnwrap(controller?.mutationTask)
        if reopenWhileAdmitted {
            await waitForNoSheet(on: window)
            controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
            if repeatReplacement {
                controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
            }
            #if DEBUG
                if unrelatedCreate {
                    let preparation = try fixture.preparation()
                    try controller?.beginUITestCreateJourney(preparation: preparation, initialForm: XCTUnwrap(preparation.initialForms().forms.first), branch: nil, requiresPush: false)
                    let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
                    await fulfillment(of: [ready], timeout: 5)
                    let create = try XCTUnwrap(window.attachedSheet?.contentView)
                    XCTAssertEqual((find("GitX.PullRequest.Submit", in: create) as? NSButton)?.title, "Create Pull Request")
                    await service.releaseEdit(outcome)
                    await admitted.value
                    let cancelled = await service.editWasCancelled
                    XCTAssertFalse(cancelled)
                    return
                }
            #endif
            let premature = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
            premature.isInverted = true
            await fulfillment(of: [premature], timeout: 0.2)
            await service.releaseEdit(outcome)
            await admitted.value
            let cancelled = await service.editWasCancelled
            XCTAssertFalse(cancelled, "Accepted remote work must not be cancelled by repeated presentation replacement")
            let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
            await fulfillment(of: [shown], timeout: 5)
            let reopened = try XCTUnwrap(window.attachedSheet?.contentView)
            if remoteConflict, !finalSaveFails {
                XCTAssertTrue(strings(in: reopened).contains("Refresh the Pull Request"))
                XCTAssertNil(find("GitX.PullRequest.Submit", in: reopened))
                let stored = try await drafts.load(identity: identity)
                XCTAssertEqual(stored?.content, finalContent)
                let calls = await service.editCount
                XCTAssertEqual(calls, 1)
                XCTAssertTrue(openings.isEmpty)
                return
            }
            XCTAssertEqual((find("GitX.PullRequest.Title", in: reopened) as? NSTextField)?.stringValue, finalContent?.title)
            XCTAssertNotNil(find(remoteFails ? "GitX.PullRequest.Recovery.Copy" : "GitX.PullRequest.Submit", in: reopened))
            XCTAssertTrue(openings.isEmpty, "Superseded completion must not open a destination over the new editor")
            let calls = await service.editCount
            XCTAssertEqual(calls, 1)
            return
        }
        switch ownerState {
        case .current: break
        case .revoked: controller?.invalidateOwner()
        case .released:
            controller = nil
            owner = nil
            let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in weakController == nil && weakOwner == nil }, object: nil)
            await fulfillment(of: [released], timeout: 5)
        }
        if newerAfterAdmission {
            try await drafts.save(identity: identity, content: newerContent, at: .distantFuture)
        }
        await service.releaseEdit(outcome)
        let completed = expectation(description: "The admitted edit finishes cleanup")
        Task { await admitted.value; completed.fulfill() }
        await fulfillment(of: [completed], timeout: 5)
        let stored = try await drafts.load(identity: identity)
        if finalSaveFails {
            XCTAssertEqual(stored?.content, initialContent)
        } else if newerAfterAdmission || newerBeforeSubmission {
            XCTAssertEqual(stored?.content, newerContent)
        } else if remoteFails {
            XCTAssertEqual(stored?.content, finalContent ?? initialContent)
        } else {
            XCTAssertNil(stored)
        }
        XCTAssertEqual(openings, ownerState == .current && !remoteFails ? [destination] : [])
        if remoteFails, !finalSaveFails, ownerState == .current {
            let message = try XCTUnwrap(window.attachedSheet?.contentView)
            XCTAssertTrue(strings(in: message).contains("Pull Request Changed"))
            XCTAssertTrue(strings(in: message).joined(separator: " ").contains("Refresh the Pull Request"))
            XCTAssertEqual(controller?.retainedSubmissionCount, 0)
            try attachScreenshot(of: XCTUnwrap(window.attachedSheet), named: "Saved edit conflict requires refreshing server data")
            try XCTUnwrap(self.button(titled: "OK", in: message)).performClick(nil)
            await waitForNoSheet(on: window)
            if rejectStaleReplacement {
                await service.failEditAfterAdmission(false)
                let pendingSnapshot = try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: ForgeItemNumber(43), title: "Still eligible", bodyMarkdown: "This validated edit must be sent", updatedAt: snapshot.updatedAt)
                let pendingDestination = ForgeDestination.pullRequest(fixture.repository, pendingSnapshot.number)
                let pendingIdentity = try RepositoryPullRequestDraftPolicy.editIdentity(accountID: fixture.accountID, snapshot: pendingSnapshot)
                let priorSaves = await drafts.savedContents.count
                controller?.editPullRequest(accountID: fixture.accountID, snapshot: pendingSnapshot, destination: pendingDestination)
                let presented = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
                await fulfillment(of: [presented], timeout: 5)
                let pendingEditor = try XCTUnwrap(window.attachedSheet?.contentView)
                let autosaved = expectation(description: "The other Pull Request editor finishes its initial autosaves")
                saveWait = Task {
                    await drafts.waitForSaves(priorSaves + 1)
                    guard !Task.isCancelled else { return }
                    autosaved.fulfill()
                }
                await fulfillment(of: [autosaved], timeout: 5)
                let persisting = expectation(description: "The other Pull Request final save is held")
                await drafts.holdNextConditionalSave(persistenceGate, started: persisting)
                try XCTUnwrap(find("GitX.PullRequest.Submit", in: pendingEditor) as? NSButton).performClick(nil)
                await fulfillment(of: [persisting], timeout: 5)
                let pendingTask = try XCTUnwrap(controller?.mutationTask)
                await waitForNoSheet(on: window)
                controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
                let rejected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
                await fulfillment(of: [rejected], timeout: 5)
                let rejection = try XCTUnwrap(window.attachedSheet?.contentView)
                XCTAssertTrue(strings(in: rejection).contains("Refresh the Pull Request"))
                XCTAssertNil(find("GitX.PullRequest.Submit", in: rejection))
                try XCTUnwrap(self.button(titled: "OK", in: rejection)).performClick(nil)
                await waitForNoSheet(on: window)
                let published = try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: pendingSnapshot.number, title: pendingSnapshot.title, bodyMarkdown: pendingSnapshot.bodyMarkdown, updatedAt: snapshot.updatedAt.addingTimeInterval(1))
                await service.releaseEdit(RepositoryPullRequestEditOutcome(snapshot: published, destination: pendingDestination))
                await persistenceGate.release(true)
                await pendingTask.value
                let calls = await service.editCount
                XCTAssertEqual(calls, 2, "Rejecting a known stale snapshot must not supersede another pending edit")
                let pendingDraft = try await drafts.load(identity: pendingIdentity)
                XCTAssertNil(pendingDraft, "The eligible edit should publish and conditionally retire its own draft")
                XCTAssertEqual(openings, [pendingDestination])
                let submitted = await service.submittedEdit
                XCTAssertEqual(submitted?.title, pendingSnapshot.title)
                XCTAssertEqual(submitted?.bodyMarkdown, pendingSnapshot.bodyMarkdown)
                return
            }
        } else if remoteFails, ownerState == .current {
            let recovery = try XCTUnwrap(window.attachedSheet?.contentView)
            XCTAssertNotNil(find("GitX.PullRequest.Recovery.Copy", in: recovery))
            XCTAssertNotNil(find("GitX.PullRequest.Recovery.SaveDraft", in: recovery))
            XCTAssertEqual((find("GitX.PullRequest.Title", in: recovery) as? NSTextField)?.stringValue, finalContent?.title)
            XCTAssertEqual((find("GitX.PullRequest.Body", in: recovery) as? NSTextView)?.string, finalContent?.body)
            let notice = (find("GitX.PullRequest.Recovery.Notice", in: recovery) as? NSTextField)?.stringValue
            XCTAssertTrue(notice?.contains(remoteConflict ? "refresh the Pull Request and open a new edit" : "could not be confirmed") == true)
            if recoveryAction == .reopenBeforeRecoverySave {
                let originalRecovery = try XCTUnwrap(window.attachedSheet)
                controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
                XCTAssertEqual(controller?.activity?.message, "Loading Pull Request draft…")
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in controller?.activity == nil }, object: nil)
                await fulfillment(of: [ready], timeout: 5)
                XCTAssertTrue(window.attachedSheet === originalRecovery)
                try await exerciseRecoveryAction(.save, window: window, drafts: drafts, identity: identity, expected: XCTUnwrap(finalContent), original: initialContent,
                                                 invalidateOwner: { controller?.invalidateOwner() }, reopenEditor: {}, preflight: { _ in }, closeOwner: {})
                let durable = try await drafts.load(identity: identity)
                XCTAssertEqual(durable?.content, finalContent, "An obsolete editor request cannot overwrite the recovery the user just saved")
                return
            }
            try await exerciseRecoveryAction(recoveryAction, window: window, drafts: drafts, identity: identity, expected: XCTUnwrap(finalContent), original: initialContent, invalidateOwner: { controller?.invalidateOwner() }, reopenEditor: {
                controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: destination)
            }, preflight: { approved in
                _ = controller?.confirmClosingIfNeeded(approved)
            }, closeOwner: {
                let close = { controller?.invalidateOwner(); owner?.close() }
                if controller?.confirmClosingIfNeeded(close) != true {
                    close()
                }
            })
        } else if remoteFails {
            XCTAssertNil(window.attachedSheet, "Revoked owners cannot present recovery")
        }
        let calls = await service.editCount
        XCTAssertEqual(calls, 1)
        let submitted = await service.submittedEdit
        XCTAssertEqual(submitted?.title, finalContent?.title ?? snapshot.title)
        XCTAssertEqual(submitted?.bodyMarkdown, finalContent?.body ?? snapshot.bodyMarkdown)
    }

    private func exerciseRecoveryAction(_ action: RecoveryAction, window: NSWindow, drafts: CompletionDraftStore, identity: ForgeDraftIdentity, expected: ForgeDraftContent, original: ForgeDraftContent, invalidateOwner: () -> Void, reopenEditor: () -> Void, preflight: (@escaping () -> Void) -> Void, closeOwner: () -> Void) async throws {
        let panel = try XCTUnwrap(window.attachedSheet)
        let sheet = try XCTUnwrap(panel.windowController as? ForgePullRequestSheetController)
        let view = try XCTUnwrap(panel.contentView)
        try attachScreenshot(of: panel, named: "Memory-only edit recovery")
        switch action {
        case .inspect, .reopenBeforeRecoverySave: return
        case .preflightWithoutClosing:
            var approvals = 0
            preflight { approvals += 1 }
            let warning = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.WindowCloseConfirmation")
            try XCTUnwrap(button(titled: "Close Without Saving", in: XCTUnwrap(warning.contentView))).performClick(nil)
            await waitForNoSheet(on: panel)
            XCTAssertEqual(approvals, 1)
            XCTAssertTrue(window.attachedSheet === panel)
            XCTAssertEqual((find("GitX.PullRequest.Body", in: view) as? NSTextView)?.string, expected.body)
            preflight { approvals += 1 }
            let repeated = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.WindowCloseConfirmation")
            try attachScreenshot(of: panel, named: "Abandoned close preflight preserves recovered text and protection")
            try XCTUnwrap(button(titled: "Keep Editing", in: XCTUnwrap(repeated.contentView))).performClick(nil)
            await waitForNoSheet(on: panel)
            XCTAssertEqual(approvals, 1)
            return
        case .copy:
            var copied: ForgeDraftContent?
            sheet.onCopyRecovery = { copied = $0 }
            try XCTUnwrap(find("GitX.PullRequest.Recovery.Copy", in: view) as? NSButton).performClick(nil)
            XCTAssertEqual(copied, expected)
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("GitX.RecoveryCopyTest." + UUID().uuidString))
            defer { pasteboard.releaseGlobally() }
            sheet.recoveryPasteboard = pasteboard
            sheet.onCopyRecovery = nil
            try XCTUnwrap(find("GitX.PullRequest.Recovery.Copy", in: view) as? NSButton).performClick(nil)
            XCTAssertEqual(pasteboard.string(forType: .string), (expected.title ?? "") + "\n\n" + expected.body)
        case .close, .closeConflictThenReopen:
            let close = try XCTUnwrap(find("GitX.PullRequest.Recovery.Close", in: view) as? NSButton)
            close.performClick(nil)
            let warning = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.CloseConfirmation")
            try attachScreenshot(of: warning, named: "Recovery close warning before keeping text")
            try XCTUnwrap(button(titled: "Keep Editing", in: XCTUnwrap(warning.contentView))).performClick(nil)
            await waitForNoSheet(on: panel)
            XCTAssertTrue(window.attachedSheet === panel)
            close.performClick(nil)
            let repeated = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.CloseConfirmation")
            try XCTUnwrap(button(titled: "Close Without Saving", in: XCTUnwrap(repeated.contentView))).performClick(nil)
            await waitForNoSheet(on: window)
            if action == .closeConflictThenReopen {
                reopenEditor()
                let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
                await fulfillment(of: [shown], timeout: 5)
                let message = try XCTUnwrap(window.attachedSheet?.contentView)
                XCTAssertNil(find("GitX.PullRequest.Submit", in: message))
                func text(in view: NSView) -> [String] {
                    (view as? NSTextField).map { [$0.stringValue] } ?? view.subviews.flatMap { text(in: $0) }
                }
                XCTAssertTrue(text(in: message).contains("Refresh the Pull Request"))
                try XCTUnwrap(button(titled: "OK", in: message)).performClick(nil)
                await waitForNoSheet(on: window)
            }
        case .windowClose:
            closeOwner()
            let warning = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.WindowCloseConfirmation")
            try attachScreenshot(of: warning, named: "Repository window close warning with recovered text")
            try XCTUnwrap(button(titled: "Keep Editing", in: XCTUnwrap(warning.contentView))).performClick(nil)
            await waitForNoSheet(on: panel)
            XCTAssertTrue(window.isVisible)
            XCTAssertTrue(window.attachedSheet === panel)
            closeOwner()
            let confirmed = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.WindowCloseConfirmation")
            try XCTUnwrap(button(titled: "Close Without Saving", in: XCTUnwrap(confirmed.contentView))).performClick(nil)
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !window.isVisible }, object: nil)
            await fulfillment(of: [closed], timeout: 5)
            return
        case .closeDuringLoad, .windowKeepEditingDuringLoad, .preflightDuringLoad:
            let gate = IgnoringCancellationGate<Bool>()
            let started = expectation(description: "Recovery snapshot load starts")
            await drafts.holdNextLoad(gate, started: started)
            defer { Task { await gate.release(true) } }
            try XCTUnwrap(find("GitX.PullRequest.Recovery.SaveDraft", in: view) as? NSButton).performClick(nil)
            await fulfillment(of: [started], timeout: 5)
            if action == .windowKeepEditingDuringLoad || action == .preflightDuringLoad {
                if action == .preflightDuringLoad {
                    preflight {}
                } else {
                    closeOwner()
                }
                let warning = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.WindowCloseConfirmation")
                try XCTUnwrap(button(titled: action == .preflightDuringLoad ? "Close Without Saving" : "Keep Editing", in: XCTUnwrap(warning.contentView))).performClick(nil)
                await waitForNoSheet(on: panel)
                await drafts.failSaves(false)
                await gate.release(true)
                let consent = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.ReplaceConfirmation")
                try XCTUnwrap(button(titled: "Replace Draft", in: XCTUnwrap(consent.contentView))).performClick(nil)
                let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    (self.find("GitX.PullRequest.Recovery.Notice", in: view) as? NSTextField)?.stringValue.hasPrefix("Saved as a draft") == true
                }, object: nil)
                await fulfillment(of: [saved], timeout: 5)
                let stored = try await drafts.load(identity: identity)
                XCTAssertEqual(stored?.content, expected)
                return
            }
            try XCTUnwrap(find("GitX.PullRequest.Recovery.Close", in: view) as? NSButton).performClick(nil)
            let warning = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.CloseConfirmation")
            try XCTUnwrap(button(titled: "Close Without Saving", in: XCTUnwrap(warning.contentView))).performClick(nil)
            await waitForNoSheet(on: window)
            await drafts.failSaves(false)
            reopenEditor()
            await gate.release(true)
            let replacement = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil && window.attachedSheet !== panel }, object: nil)
            await fulfillment(of: [replacement], timeout: 5)
            XCTAssertNil(panel.attachedSheet, "A closed recovery cannot present its late Replace prompt")
            let restored = try XCTUnwrap(window.attachedSheet?.contentView)
            XCTAssertNotNil(find("GitX.PullRequest.Submit", in: restored))
            let saved = expectation(description: "Later editor persistence progresses without human confirmation")
            Task { await drafts.waitForSaves(3); saved.fulfill() }
            await fulfillment(of: [saved], timeout: 5)
            return
        case .preflightDuringWrite, .preflightDuringConsent, .save, .insert, .conflict, .unavailable, .revoke, .duplicate, .keepEditingDuringWrite, .windowKeepEditingDuringWrite, .windowKeepEditingDuringConsent:
            await drafts.failSaves(action == .unavailable)
            if action == .insert {
                try await drafts.delete(identity: identity)
            }
            let conditionalWritesBefore = await drafts.conditionalSaves
            let writeGate = IgnoringCancellationGate<Bool>()
            let writeStarted = action == .keepEditingDuringWrite || action == .windowKeepEditingDuringWrite || action == .preflightDuringWrite ? expectation(description: "Recovery conditional write is admitted") : nil
            defer { Task { await writeGate.release(true) } }
            if let writeStarted {
                await drafts.holdNextConditionalSave(writeGate, started: writeStarted)
            }
            let savedContentsBefore = await drafts.savedContents.count
            let snapshotGate = IgnoringCancellationGate<Bool>()
            defer { Task { await snapshotGate.release(true) } }
            let loadStarted = action == .duplicate ? expectation(description: "Recovery snapshot loading is held") : nil
            var saveCallbacks = 0
            let promptStarts = Mutex(0)
            var promptObservation: NSObjectProtocol?
            if let loadStarted {
                await drafts.holdNextLoad(snapshotGate, started: loadStarted)
                let originalSave = try XCTUnwrap(sheet.onSaveRecovery)
                sheet.onSaveRecovery = { content in
                    saveCallbacks += 1
                    originalSave(content)
                }
                promptObservation = NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: panel, queue: .main) { _ in
                    promptStarts.withLock { $0 += 1 }
                }
            }
            defer {
                if let promptObservation {
                    NotificationCenter.default.removeObserver(promptObservation)
                }
            }
            let saveButton = try XCTUnwrap(find("GitX.PullRequest.Recovery.SaveDraft", in: view) as? NSButton)
            saveButton.performClick(nil)
            if let loadStarted {
                await fulfillment(of: [loadStarted], timeout: 5)
                XCTAssertFalse(saveButton.isEnabled, "A save attempt must reserve its UI admission before asynchronous loading")
                try attachScreenshot(of: panel, named: "Recovery save disabled during snapshot loading")
                XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(saveButton.action), to: saveButton.target, from: saveButton))
                XCTAssertEqual(saveCallbacks, 1, "A direct action must reach the sheet guard without reaching the second write guard")
                await snapshotGate.release(true)
            }
            if action != .insert {
                let confirmation = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.ReplaceConfirmation")
                if action == .windowKeepEditingDuringConsent || action == .preflightDuringConsent {
                    if action == .preflightDuringConsent {
                        preflight {}
                    } else {
                        closeOwner()
                    }
                    let warning = try await attachedSheet(of: confirmation, identifier: "GitX.PullRequest.Recovery.WindowCloseConfirmation")
                    try attachScreenshot(of: warning, named: "Keep Editing preserves pending recovery replacement consent")
                    try XCTUnwrap(button(titled: action == .preflightDuringConsent ? "Close Without Saving" : "Keep Editing", in: XCTUnwrap(warning.contentView))).performClick(nil)
                    await waitForNoSheet(on: confirmation)
                    XCTAssertTrue(panel.attachedSheet === confirmation)
                }
                if action == .duplicate {
                    try attachScreenshot(of: confirmation, named: "Replacement confirmation while recovery save is reserved")
                    XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(saveButton.action), to: saveButton.target, from: saveButton))
                    XCTAssertEqual(saveCallbacks, 1, "Replacement consent must keep the same save admission")
                    XCTAssertEqual(promptStarts.withLock { $0 }, 1)
                }
                if action == .revoke {
                    invalidateOwner()
                    await waitForNoSheet(on: window)
                    await waitForNoSheet(on: panel)
                    let stored = try await drafts.load(identity: identity)
                    XCTAssertEqual(stored?.content, original)
                    return
                }
                if action == .conflict {
                    try await drafts.save(identity: identity, content: ForgeDraftContent(title: "Concurrent title", body: "Concurrent body"), at: .distantFuture)
                }
                try XCTUnwrap(button(titled: "Replace Draft", in: XCTUnwrap(confirmation.contentView))).performClick(nil)
            }
            if let writeStarted {
                await fulfillment(of: [writeStarted], timeout: 5)
                if action == .preflightDuringWrite {
                    preflight {}
                } else if action == .windowKeepEditingDuringWrite {
                    closeOwner()
                } else {
                    try XCTUnwrap(find("GitX.PullRequest.Recovery.Close", in: view) as? NSButton).performClick(nil)
                }
                let identifier = action == .windowKeepEditingDuringWrite || action == .preflightDuringWrite ? "GitX.PullRequest.Recovery.WindowCloseConfirmation" : "GitX.PullRequest.Recovery.CloseConfirmation"
                let warning = try await attachedSheet(of: panel, identifier: identifier)
                try attachScreenshot(of: warning, named: "Keep Editing while a recovery write is admitted")
                try XCTUnwrap(button(titled: action == .preflightDuringWrite ? "Close Without Saving" : "Keep Editing", in: XCTUnwrap(warning.contentView))).performClick(nil)
                await waitForNoSheet(on: panel)
                await writeGate.release(true)
            }
            if action == .conflict || action == .unavailable {
                let failure = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.SaveError")
                XCTAssertEqual((find("GitX.PullRequest.Title", in: view) as? NSTextField)?.stringValue, expected.title)
                try XCTUnwrap(button(titled: "OK", in: XCTUnwrap(failure.contentView))).performClick(nil)
                let stored = try await drafts.load(identity: identity)
                XCTAssertEqual(stored?.content, action == .conflict ? ForgeDraftContent(title: "Concurrent title", body: "Concurrent body") : original)
                return
            }
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (self.find("GitX.PullRequest.Recovery.Notice", in: view) as? NSTextField)?.stringValue.hasPrefix("Saved as a draft") == true
            }, object: nil)
            await fulfillment(of: [saved], timeout: 5)
            let stored = try await drafts.load(identity: identity)
            XCTAssertEqual(stored?.content, expected)
            if action == .duplicate {
                XCTAssertTrue(saveButton.isEnabled)
                let writes = await drafts.conditionalSaves
                let savedContents = await drafts.savedContents.count
                XCTAssertEqual(writes - conditionalWritesBefore, 1)
                XCTAssertEqual(savedContents - savedContentsBefore, 1)
                XCTAssertEqual(saveCallbacks, 1)
                saveButton.performClick(nil)
                let confirmation = try await attachedSheet(of: panel, identifier: "GitX.PullRequest.Recovery.ReplaceConfirmation")
                XCTAssertEqual(saveCallbacks, 2, "A completed attempt must permit a new explicit save")
                XCTAssertEqual(promptStarts.withLock { $0 }, 2)
                try XCTUnwrap(button(titled: "Replace Draft", in: XCTUnwrap(confirmation.contentView))).performClick(nil)
                let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in saveButton.isEnabled }, object: nil)
                await fulfillment(of: [finished], timeout: 5)
                let repeatedWrites = await drafts.conditionalSaves
                XCTAssertEqual(repeatedWrites - conditionalWritesBefore, 2)
                let savedContentsAgain = await drafts.savedContents.count
                XCTAssertEqual(savedContentsAgain - savedContentsBefore, 2)
                XCTAssertNil(panel.attachedSheet)
                let savedAgain = try await drafts.load(identity: identity)
                XCTAssertEqual(savedAgain?.content, expected)
            }
            try XCTUnwrap(find("GitX.PullRequest.Recovery.Close", in: view) as? NSButton).performClick(nil)
            await waitForNoSheet(on: window)
            return
        }
        let stored = try await drafts.load(identity: identity)
        XCTAssertEqual(stored?.content, original)
    }

    private func attachedSheet(of parent: NSWindow, identifier: String) async throws -> NSWindow {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in parent.attachedSheet?.accessibilityIdentifier() == identifier }, object: nil)
        await fulfillment(of: [ready], timeout: 5)
        return try XCTUnwrap(parent.attachedSheet)
    }

    private func waitForNoSheet(on parent: NSWindow) async {
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in parent.attachedSheet == nil }, object: nil)
        await fulfillment(of: [ended], timeout: 5)
    }

    private func button(titled title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title {
            return button
        }
        return view.subviews.lazy.compactMap { [self] in button(titled: title, in: $0) }.first
    }

    private func characterizeSuccessfulCreation(existing: Bool, ownerState: OwnerState = .current, newerDraft: Bool = false, cancelAfterAdmission: Bool = false, revokeDuringOutcome: Bool = false, supersedeWithEdit: Bool = false) async throws {
        let fixture = try PullRequestAppFixture()
        let local = try LocalPullRequestRepositoryFixture(remoteURL: "https://github.com/contributor/gitx.git")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450), styleMask: [.titled], backing: .buffered, defer: false)
        var owner: PBGitWindowController? = PBGitWindowController(window: window)
        weak let weakOwner = owner
        let preparation = try fixture.preparation()
        let form = try XCTUnwrap(preparation.initialForms().forms.first)
        let destination = try ForgeDestination.pullRequest(fixture.repository, ForgeItemNumber(42))
        let outcome: RepositoryPullRequestCreationOutcome = existing ? .existing(destination) : .created(destination)
        let started = expectation(description: "The submitted mutation reaches its service")
        let service = CompletionMutationService(preparation: preparation, started: started)
        let drafts = CompletionDraftStore()
        let binding = try ForgeRepositoryBinding(localRemoteName: "origin", primaryRepository: fixture.repository, preferredAccount: fixture.accountID)
        var outcomes: [RepositoryPullRequestCreationOutcome] = []
        var openings: [ForgeDestination] = []
        var controller: RepositoryPullRequestUIController? = try RepositoryPullRequestUIController(
            repository: local.repository, windowController: XCTUnwrap(owner),
            remoteActions: RecordingRepositoryRemoteActions(events: []), service: service, drafts: drafts,
            destinationOpening: { value in openings.append(value); return true },
            bindingResolving: { binding }, postPushBrowserFallback: { _ in XCTFail("Creation does not open a push fallback") }
        )
        defer {
            Task { await service.release(outcome) }
            controller?.invalidateOwner()
            owner?.close()
            window.close()
            local.cleanup()
        }
        weak let weakController = controller
        controller?.onCreationOutcome = { [weak controller] outcome in
            outcomes.append(outcome)
            if revokeDuringOutcome {
                controller?.invalidateOwner()
            }
        }
        var destinationCallbacks = 0
        controller?.onCreationDestinationOpened = { _, _ in destinationCallbacks += 1 }
        window.makeKeyAndOrderFront(nil)
        controller?.newPullRequest()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
        await fulfillment(of: [ready], timeout: 5)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let submit = try XCTUnwrap(find("GitX.PullRequest.Submit", in: XCTUnwrap(sheet.contentView)) as? NSButton)
        submit.performClick(nil)
        await fulfillment(of: [started], timeout: 5)
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        let pending = try await drafts.load(identity: identity)
        XCTAssertEqual(pending?.content, ForgeDraftContent(title: form.title, body: form.bodyMarkdown))
        let admittedTask = try XCTUnwrap(controller?.mutationTask)
        if supersedeWithEdit {
            await waitForNoSheet(on: window)
            let snapshot = try ForgePullRequestEditableSnapshot(repository: fixture.repository, number: ForgeItemNumber(24), title: "Another edit", bodyMarkdown: "Independent editor", updatedAt: Date(timeIntervalSince1970: 100))
            controller?.editPullRequest(accountID: fixture.accountID, snapshot: snapshot, destination: .pullRequest(fixture.repository, snapshot.number))
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet != nil }, object: nil)
            await fulfillment(of: [ready], timeout: 5)
        }
        if cancelAfterAdmission {
            admittedTask.cancel()
        }
        if newerDraft {
            try await drafts.save(identity: identity, content: ForgeDraftContent(title: "Newer edit", body: "Keep this text"), at: Date().addingTimeInterval(10))
        }
        switch ownerState {
        case .current: break
        case .revoked: controller?.invalidateOwner()
        case .released:
            controller = nil
            owner = nil
            let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in weakController == nil && weakOwner == nil }, object: nil)
            await fulfillment(of: [released], timeout: 5)
        }
        await service.release(outcome)
        let completed = expectation(description: "The admitted mutation finishes its cleanup")
        Task { await admittedTask.value; completed.fulfill() }
        await fulfillment(of: [completed], timeout: 5)
        let saved = try await drafts.load(identity: identity)
        if newerDraft {
            XCTAssertEqual(saved?.content, ForgeDraftContent(title: "Newer edit", body: "Keep this text"))
        } else {
            XCTAssertNil(saved)
        }
        XCTAssertEqual(outcomes, ownerState == .current && !cancelAfterAdmission && !supersedeWithEdit ? [outcome] : [])
        XCTAssertEqual(openings, ownerState == .current && !cancelAfterAdmission && !revokeDuringOutcome && !supersedeWithEdit ? [destination] : [])
        XCTAssertEqual(destinationCallbacks, ownerState == .current && !cancelAfterAdmission && !revokeDuringOutcome && !supersedeWithEdit ? 1 : 0)
        let calls = await service.createCount
        XCTAssertEqual(calls, 1)
        if supersedeWithEdit {
            let cancel = try XCTUnwrap(find("GitX.PullRequest.Cancel", in: XCTUnwrap(window.attachedSheet?.contentView)) as? NSButton)
            cancel.performClick(nil)
            await waitForNoSheet(on: window)
            #if DEBUG
                XCTAssertNoThrow(try controller?.beginUITestCreateJourney(preparation: preparation, initialForm: form, branch: nil, requiresPush: false), "A settled superseded create must release its flow for a later request")
            #endif
        }
    }

    private func find(_ identifier: String, in view: NSView) -> NSView? {
        if view.accessibilityIdentifier() == identifier {
            return view
        }
        return view.subviews.lazy.compactMap { self.find(identifier, in: $0) }.first
    }

    private func strings(in view: NSView) -> [String] {
        if let text = view as? NSTextField {
            return [text.stringValue]
        }
        if let text = view as? NSTextView {
            return [text.string]
        }
        return view.subviews.flatMap { strings(in: $0) }
    }
}

@MainActor
final class RepositoryMutationPresentationTests: XCTestCase {
    func testStaleRetrySettlesOnceAndRevokedRetryDoesNotPresentRecovery() {
        let authority = RepositoryPullRequestPresentationAuthority(validation: { true })
        let identity = authority.beginMutation()
        var recoveries = 0
        var submissions = 0
        let stale = authority.retry(for: identity, onStale: { recoveries += 1 }) { submissions += 1 }
        _ = authority.beginMutation()
        stale(); stale()
        XCTAssertEqual(recoveries, 1)
        XCTAssertEqual(submissions, 0)
        let current = authority.beginMutation()
        let retry = authority.retry(for: current, onStale: { recoveries += 1 }) { submissions += 1 }
        retry(); retry()
        XCTAssertEqual(submissions, 1)
        let revoked = authority.retry(for: identity, onStale: { recoveries += 1 }) { submissions += 1 }
        authority.revoke()
        revoked()
        XCTAssertEqual(recoveries, 1)
        XCTAssertEqual(submissions, 1)
    }

    func testDeferredRetriesRequireTheCurrentMutationAndExternalOwner() {
        var externalOwnerIsCurrent = true
        let authority = RepositoryPullRequestPresentationAuthority(validation: { externalOwnerIsCurrent })
        XCTAssertFalse(authority.permitsMutation(UUID()))
        let first = authority.beginMutation()
        var deliveries: [String] = []
        let oldRetry = authority.retry(for: first) { deliveries.append("first") }
        oldRetry()
        XCTAssertEqual(deliveries, ["first"])
        let second = authority.beginMutation()
        let newRetry = authority.retry(for: second) { deliveries.append("second") }
        oldRetry()
        XCTAssertEqual(deliveries, ["first"], "An earlier recovery sheet cannot resubmit a superseded mutation")
        externalOwnerIsCurrent = false
        newRetry()
        XCTAssertEqual(deliveries, ["first"])
        externalOwnerIsCurrent = true
        newRetry()
        XCTAssertEqual(deliveries, ["first", "second"])
    }

    func testRevocationCannotBeUndoneByAnotherMutationOrAnUnchangedRawOwner() {
        let authority = RepositoryPullRequestPresentationAuthority(validation: { true })
        let submitted = authority.beginMutation()
        var calls = 0
        let retry = authority.retry(for: submitted) { calls += 1 }
        XCTAssertTrue(authority.permitsMutation(submitted))
        authority.revoke()
        retry()
        let later = authority.beginMutation()
        let laterRetry = authority.retry(for: later) { calls += 1 }
        laterRetry()
        XCTAssertFalse(authority.isCurrent)
        XCTAssertFalse(authority.permitsMutation(submitted))
        XCTAssertFalse(authority.permitsMutation(later))
        XCTAssertEqual(calls, 0)
    }
}

private enum CompletionFixtureError: Error, Equatable { case unavailable }

@MainActor
private struct DirectMutationFixture {
    let started: XCTestExpectation
    let app: PullRequestAppFixture
    let preparation: RepositoryPullRequestCreationPreparation
    let form: ForgePullRequestCreationForm
    let identity: ForgeDraftIdentity
    let outcome: RepositoryPullRequestCreationOutcome
    let service: CompletionMutationService
    let drafts: CompletionDraftStore
    var operation: RepositoryPullRequestMutationCompletion {
        .init(service: service, drafts: drafts)
    }

    init(started: XCTestExpectation) throws {
        self.started = started
        drafts = CompletionDraftStore()
        app = try PullRequestAppFixture()
        preparation = try app.preparation()
        form = try XCTUnwrap(preparation.initialForms().forms.first)
        identity = try RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        outcome = try .created(.pullRequest(app.repository, ForgeItemNumber(42)))
        service = CompletionMutationService(preparation: preparation, started: started)
    }

    func saveSubmittedDraft() async throws {
        try await drafts.save(identity: identity, content: ForgeDraftContent(title: form.title, body: form.bodyMarkdown), at: Date(timeIntervalSince1970: 100))
    }
}

/// Shared fixtures expose a Sendable value facade; the mutable store remains actor-owned.
nonisolated struct CompletionDraftStore: RepositoryPullRequestDraftPersisting {
    private let storage: CompletionDraftStorage
    init() {
        storage = CompletionDraftStorage()
    }

    var conditionalDeletes: Int {
        get async { await storage.conditionalDeletes }
    }

    var conditionalSaves: Int {
        get async { await storage.conditionalSaves }
    }

    var savedContents: [ForgeDraftContent] {
        get async { await storage.savedContents }
    }

    func holdNextLoad(_ gate: IgnoringCancellationGate<Bool>, started: XCTestExpectation) async {
        await storage.holdNextLoad(gate, started: started)
    }

    func holdNextConditionalSave(_ gate: IgnoringCancellationGate<Bool>, started: XCTestExpectation) async {
        await storage.holdNextConditionalSave(gate, started: started)
    }

    func waitForSaves(_ count: Int) async {
        await storage.waitForSaves(count)
    }

    func releaseSaveWaiters() async {
        await storage.releaseSaveWaiters()
    }

    func failLoads(_ value: Bool) async {
        await storage.failLoads(value)
    }

    func failDeletion(_ value: Bool) async {
        await storage.failDeletion(value)
    }

    func failSaves(_ value: Bool) async {
        await storage.failSaves(value)
    }

    func load(identity: ForgeDraftIdentity) async throws -> ForgeDraft? {
        try await storage.load(identity: identity)
    }

    func save(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date) async throws {
        try await storage.save(identity: identity, content: content, at: date)
    }

    func saveSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date) async throws -> ForgeDraft? {
        try await storage.saveSnapshot(identity: identity, content: content, at: date)
    }

    func saveSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date, matching snapshot: ForgeDraft?) async throws -> ForgeDraft? {
        try await storage.saveSnapshot(identity: identity, content: content, at: date, matching: snapshot)
    }

    func delete(identity: ForgeDraftIdentity, matching snapshot: ForgeDraft) async throws -> Bool {
        try await storage.delete(identity: identity, matching: snapshot)
    }

    func delete(identity: ForgeDraftIdentity) async throws {
        try await storage.delete(identity: identity)
    }
}

private actor CompletionDraftStorage {
    init() {}
    private var values: [ForgeDraftIdentity: ForgeDraft] = [:]
    private var loadsFail = false
    private var deletionFails = false
    private var savesFail = false
    private(set) var conditionalDeletes = 0
    private(set) var conditionalSaves = 0
    private var saveCount = 0
    private(set) var savedContents: [ForgeDraftContent] = []
    private var conditionalGate: IgnoringCancellationGate<Bool>?
    private var conditionalStarted: XCTestExpectation?
    private var loadGate: IgnoringCancellationGate<Bool>?
    private var loadStarted: XCTestExpectation?

    func holdNextLoad(_ gate: IgnoringCancellationGate<Bool>, started: XCTestExpectation) {
        loadGate = gate
        loadStarted = started
    }

    func holdNextConditionalSave(_ gate: IgnoringCancellationGate<Bool>, started: XCTestExpectation) {
        conditionalGate = gate
        conditionalStarted = started
    }

    private var saveWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func waitForSaves(_ count: Int) async {
        guard saveCount < count else { return }
        await withCheckedContinuation { saveWaiters.append((count, $0)) }
    }

    func releaseSaveWaiters() {
        let pending = saveWaiters
        saveWaiters.removeAll()
        pending.forEach { $0.1.resume() }
    }

    func failLoads(_ value: Bool) {
        loadsFail = value
    }

    func failDeletion(_ value: Bool) {
        deletionFails = value
    }

    func failSaves(_ value: Bool) {
        savesFail = value
    }

    func load(identity: ForgeDraftIdentity) async throws -> ForgeDraft? {
        if let gate = loadGate {
            loadGate = nil
            loadStarted?.fulfill()
            loadStarted = nil
            _ = await gate.wait()
        }
        if loadsFail {
            throw CompletionFixtureError.unavailable
        }
        return values[identity]
    }

    func save(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date) async throws {
        _ = try await saveSnapshot(identity: identity, content: content, at: date)
    }

    func saveSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date) async throws -> ForgeDraft? {
        if savesFail {
            throw CompletionFixtureError.unavailable
        }
        values[identity] = try ForgeDraft(identity: identity, content: content, createdAt: values[identity]?.createdAt ?? date, lastActivityAt: max(date, values[identity]?.lastActivityAt ?? date))
        let saved = values[identity]
        savedContents.append(content)
        saveCount += 1
        let ready = saveWaiters.filter { $0.0 <= saveCount }
        saveWaiters.removeAll { $0.0 <= saveCount }
        ready.forEach { $0.1.resume() }
        return saved
    }

    func saveSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date, matching snapshot: ForgeDraft?) async throws -> ForgeDraft? {
        conditionalSaves += 1
        if let gate = conditionalGate {
            conditionalGate = nil
            conditionalStarted?.fulfill()
            conditionalStarted = nil
            _ = await gate.wait()
        }
        guard snapshot?.identity == identity || snapshot == nil, values[identity] == snapshot else { return nil }
        return try await saveSnapshot(identity: identity, content: content, at: date)
    }

    func delete(identity: ForgeDraftIdentity, matching snapshot: ForgeDraft) async throws -> Bool {
        conditionalDeletes += 1
        try Task.checkCancellation()
        if deletionFails {
            throw CompletionFixtureError.unavailable
        }
        guard snapshot.identity == identity, values[identity] == snapshot else { return false }
        values[identity] = nil
        return true
    }

    func delete(identity: ForgeDraftIdentity) async throws {
        values[identity] = nil
    }
}

private actor CompletionMutationService: RepositoryPullRequestMutationServing {
    let preparation: RepositoryPullRequestCreationPreparation
    let started: XCTestExpectation
    let gate = IgnoringCancellationGate<RepositoryPullRequestCreationOutcome>()
    private(set) var createCount = 0
    private(set) var editCount = 0
    private(set) var submittedEdit: ForgePullRequestEdit?
    private(set) var editWasCancelled = false
    let editGate = IgnoringCancellationGate<RepositoryPullRequestEditOutcome>()
    private var rejectsMutation = false
    private var editFailsAfterAdmission = false
    private var editConflictsAfterAdmission = false

    func failEditAfterAdmission(_ value: Bool, conflict: Bool = false) {
        editFailsAfterAdmission = value
        editConflictsAfterAdmission = conflict
    }

    func rejectMutations() {
        rejectsMutation = true
    }

    init(preparation: RepositoryPullRequestCreationPreparation, started: XCTestExpectation) {
        self.preparation = preparation
        self.started = started
    }

    func release(_ outcome: RepositoryPullRequestCreationOutcome) async {
        await gate.release(outcome)
    }

    func capabilities(accountID _: ForgeAccountID, repository _: ForgeRepositoryIdentity, operations: Set<ForgeOperation>) async throws -> [ForgeOperation: ForgeOperationCapability] {
        Dictionary(uniqueKeysWithValues: operations.map { ($0, .verified(.knownAuthority)) })
    }

    func prepareCreation(repository _: ForgeRepositoryIdentity, localBranch _: ForgeRefName, localHead _: ForgeCommitID) async throws -> RepositoryPullRequestCreationPreparation {
        preparation
    }

    func createPullRequest(accountID _: ForgeAccountID, form _: ForgePullRequestCreationForm) async throws -> RepositoryPullRequestCreationOutcome {
        createCount += 1
        started.fulfill()
        if rejectsMutation {
            throw CompletionFixtureError.unavailable
        }
        return await gate.wait()
    }

    func editPullRequest(accountID _: ForgeAccountID, edit: ForgePullRequestEdit) async throws -> RepositoryPullRequestEditOutcome {
        editCount += 1
        submittedEdit = edit
        started.fulfill()
        if rejectsMutation {
            throw CompletionFixtureError.unavailable
        }
        let outcome = await editGate.wait()
        editWasCancelled = Task.isCancelled
        if editConflictsAfterAdmission {
            throw ForgePullRequestWorkflowError.editConflict
        }
        if editFailsAfterAdmission {
            throw CompletionFixtureError.unavailable
        }
        return outcome
    }

    func releaseEdit(_ outcome: RepositoryPullRequestEditOutcome) async {
        await editGate.release(outcome)
    }

    func syncFork(accountID _: ForgeAccountID, plan _: ForgeSyncForkPlan, onAdmission _: @Sendable () -> Void) async throws -> RepositorySyncForkOutcome {
        throw CompletionError.unexpected
    }

    private enum CompletionError: Error { case unexpected }
}

private final nonisolated class CloneProbeDeadlines: Sendable {
    private let actions = Mutex<[@Sendable () -> Void]>([])

    func schedule(_ action: @escaping @Sendable () -> Void) {
        actions.withLock { $0.append(action) }
    }

    func expireNext(file: StaticString = #filePath, line: UInt = #line) throws {
        let next = actions.withLock { pending in pending.isEmpty ? nil : pending.removeFirst() }
        let action = try XCTUnwrap(next, "Expected a scheduled deadline", file: file, line: line)
        action()
    }

    func expireAll() {
        let pending = actions.withLock { actions in
            defer { actions.removeAll() }
            return actions
        }
        for action in pending {
            action()
        }
    }
}

/// Records destination checks and can hold the next one, like an unresponsive volume.
private final nonisolated class CloneProbeCalls: Sendable {
    private struct State {
        var started = 0
        var running = 0
        var maximumConcurrent = 0
        var blocksNextCall = false
    }

    private let state = Mutex(State())
    private let blockedCall = DispatchSemaphore(value: 0)

    var started: Int {
        state.withLock { $0.started }
    }

    var maximumConcurrent: Int {
        state.withLock { $0.maximumConcurrent }
    }

    func blockNextCall() {
        state.withLock { $0.blocksNextCall = true }
    }

    func releaseBlockedCall() {
        blockedCall.signal()
    }

    func enter() {
        let blocks = state.withLock { state in
            state.started += 1
            state.running += 1
            state.maximumConcurrent = max(state.maximumConcurrent, state.running)
            defer { state.blocksNextCall = false }
            return state.blocksNextCall
        }
        if blocks {
            blockedCall.wait()
        }
        state.withLock { $0.running -= 1 }
    }
}

@MainActor
final class RepositoryPullRequestSheetAppTests: XCTestCase {
    func testPullRequestCooldownAlertShowsTheLocalDeadline() throws {
        let deadline = Date(timeIntervalSince1970: 1_800_000_000)
        let error = ForgeGitHubPullRequestCompositionError.rateLimited(until: deadline)
        let alert = NSAlert(error: error)
        alert.layout()
        let displayDeadline = deadline.formatted(date: .abbreviated, time: .shortened)
        XCTAssertEqual(alert.messageText, "GitHub mutations are paused for this Credential until \(displayDeadline).")
        try attachScreenshot(of: alert.window, named: "GitHub Mutation - Local Cooldown Deadline")
    }

    func testCloneDestinationNoLongerAvailableAlertNamesTheNextStep() throws {
        let alert = NSAlert(error: GitX.RepositoryForgeCloneError.destinationNoLongerAvailable)
        alert.layout()
        XCTAssertTrue(alert.messageText.contains("no longer available"), alert.messageText)
        XCTAssertTrue(alert.messageText.contains("Reconnect its volume or choose another folder"), alert.messageText)
        try attachScreenshot(of: alert.window, named: "GitHub Clone - Destination No Longer Available")
    }

    func testCloneRepositoryFolderSymlinkAlertNamesTheNextStep() throws {
        let alert = NSAlert(error: GitX.RepositoryForgeCloneError.destinationRepositoryFolderIsSymbolicLink)
        alert.layout()
        XCTAssertEqual(alert.messageText, "The repository folder is a symbolic link. Choose a different destination folder.")
        try attachScreenshot(of: alert.window, named: "GitHub Clone - Repository Folder Is a Symbolic Link")
    }

    func testCloneApprovedFolderSymlinkAlertNamesTheLink() throws {
        let alert = NSAlert(error: GitX.RepositoryForgeCloneError.destinationFolderIsSymbolicLink)
        alert.layout()
        XCTAssertEqual(
            alert.messageText,
            "The destination folder became a symbolic link. Choose a different destination folder, then clone again."
        )
        try attachScreenshot(of: alert.window, named: "GitHub Clone - Approved Folder Became a Symbolic Link")
    }

    func testCloneDestinationIsNotAFolderAlertNamesTheNextStep() throws {
        let alert = NSAlert(error: GitX.RepositoryForgeCloneError.destinationIsNotDirectory)
        alert.layout()
        XCTAssertEqual(alert.messageText, "The destination is not a folder. Enter or choose a folder.")
        try attachScreenshot(of: alert.window, named: "GitHub Clone - Approved Folder Became a File")
    }

    func testCloneRepositoryNameFileAlertNamesTheNextStep() throws {
        let alert = NSAlert(error: GitX.RepositoryForgeCloneError.destinationRepositoryFolderIsNotDirectory)
        alert.layout()
        XCTAssertEqual(
            alert.messageText,
            "The destination folder already has a file with the repository’s name. Choose a different destination folder."
        )
        try attachScreenshot(of: alert.window, named: "GitHub Clone - Repository Name Is a File")
    }

    func testClonePickerReportsARepositoryFolderLinkWhileItIsOpen() async throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let other = try ForgeRepositoryIdentity(forge: fixture.repository.forge, owner: "gitx", name: "other")
        let otherEntry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: other, relationship: .owned)
        let otherAccount = try ForgeAccountID(forge: other.forge, value: "second")
        let catalogs = try [
            GitX.RepositoryForgeCloneCatalog(
                accountID: fixture.accountID, accountDisplayName: "Personal",
                credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry, otherEntry]
            ),
            GitX.RepositoryForgeCloneCatalog(
                accountID: otherAccount, accountDisplayName: "Work",
                credentialSource: .fineGrainedPersonalAccessToken, repositories: [otherEntry]
            ),
        ]
        let files = FileManager.default
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Clone Picker Link \(UUID())", isDirectory: true)
        let outside = root.appendingPathComponent("Outside", isDirectory: true)
        let folder = root.appendingPathComponent("Projects", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: folder.appendingPathComponent(fixture.repository.name), withDestinationURL: outside)
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: catalogs)
        var announcements: [String] = []
        let post = GitX.AccessibilityAnnouncer.post
        GitX.AccessibilityAnnouncer.post = { message, _ in announcements.append(message) }
        let window = try XCTUnwrap(controller.window)
        defer {
            GitX.AccessibilityAnnouncer.post = post
            window.orderOut(nil)
            try? files.removeItem(at: root)
        }
        let view = try XCTUnwrap(window.contentView)
        let destination = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let destinationStatus = try XCTUnwrap(descendant("GitX.Clone.DestinationStatus", in: view) as? NSTextField)
        let rows = try XCTUnwrap(descendant("GitX.Clone.Repositories", in: view) as? NSTableView)
        let accounts = try XCTUnwrap(descendant("GitX.Clone.Account", in: view) as? NSPopUpButton)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        var submitted: [GitX.RepositoryForgeCloneExecutionPlan] = []
        controller.onClone = { submitted.append($0) }
        window.makeKeyAndOrderFront(nil)
        destination.stringValue = folder.path
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: destination))
        XCTAssertTrue(clone.isEnabled)

        clone.performClick(nil)
        let message = GitX.RepositoryForgeCloneError.destinationRepositoryFolderIsSymbolicLink.localizedDescription
        let refused = expectation(for: NSPredicate { _, _ in destinationStatus.stringValue == message }, evaluatedWith: nil)
        await fulfillment(of: [refused], timeout: 10)
        XCTAssertTrue(window.isVisible, "The picker stays open so another folder can be chosen")
        XCTAssertTrue(clone.isEnabled)
        XCTAssertTrue(submitted.isEmpty, "A repository folder link never reaches the write")
        XCTAssertEqual(announcements, [message])
        XCTAssertEqual(destination.accessibilityHelp(), message)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: outside.path).isEmpty)
        try attachScreenshot(of: window, named: "GitHub Clone - Repository Folder Link Refused in Picker")

        rows.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertTrue(destinationStatus.isHidden)
        XCTAssertNil(destination.accessibilityHelp())
        XCTAssertTrue(clone.isEnabled)

        rows.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        clone.performClick(nil)
        let refusedAgain = expectation(for: NSPredicate { _, _ in announcements.count == 2 }, evaluatedWith: nil)
        await fulfillment(of: [refusedAgain], timeout: 10)
        accounts.selectItem(at: 1)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)
        XCTAssertTrue(destinationStatus.isHidden)
        XCTAssertNil(destination.accessibilityHelp())
        XCTAssertEqual(announcements, [message, message])
        try attachScreenshot(of: window, named: "GitHub Clone - Refusal Cleared After Account Change")

        clone.performClick(nil)
        let accepted = expectation(for: NSPredicate { _, _ in submitted.count == 1 }, evaluatedWith: nil)
        await fulfillment(of: [accepted], timeout: 10)
        XCTAssertEqual(submitted.first?.request.repository, other)
        XCTAssertEqual(submitted.first?.request.accountID, otherAccount)
        XCTAssertEqual(submitted.first?.destinationDirectory.path, folder.path)
    }

    func testCreateSheetHasStableAccessibilityAndDraftDefaultsOffAfterRestore() throws {
        let fixture = try PullRequestAppFixture()
        let preparation = try fixture.preparation()
        let forms = try preparation.initialForms()
        let controller = ForgePullRequestSheetController(
            mode: .create(preparation: preparation, initialForms: forms),
            restoredContent: ForgeDraftContent(title: "Restored", body: "Body")
        )
        let view = try XCTUnwrap(controller.window?.contentView)

        let title = try XCTUnwrap(descendant("GitX.PullRequest.Title", in: view) as? NSTextField)
        let draft = try XCTUnwrap(descendant("GitX.PullRequest.Draft", in: view) as? NSButton)
        let body = try XCTUnwrap(descendant("GitX.PullRequest.Body", in: view) as? NSTextView)
        let submit = try XCTUnwrap(descendant("GitX.PullRequest.Submit", in: view) as? NSButton)
        XCTAssertNotNil(descendant("GitX.PullRequest.DiscardDraft", in: view))
        XCTAssertEqual(title.stringValue, "Restored")
        XCTAssertEqual(body.string, "Body")
        XCTAssertEqual(draft.state, .off)
        XCTAssertEqual(submit.accessibilityLabel(), "Create Pull Request")
        try attachScreenshot(
            of: XCTUnwrap(controller.window),
            named: "Milestone 2 Create Pull Request sheet"
        )

        var submitted: ForgePullRequestCreationForm?
        controller.onSubmit = { submission in
            guard case let .create(_, form) = submission else { return }
            submitted = form
        }
        submit.performClick(nil)
        XCTAssertEqual(submitted?.title, "Restored")
        XCTAssertFalse(try XCTUnwrap(submitted).isDraft)
    }

    func testCreateSheetTitleBarCloseCancelsOnceAndPreservesCurrentDraft() throws {
        let fixture = try PullRequestAppFixture()
        let preparation = try fixture.preparation()
        let controller = try ForgePullRequestSheetController(
            mode: .create(preparation: preparation, initialForms: preparation.initialForms()),
            restoredContent: ForgeDraftContent(title: "Preserved", body: "Current body")
        )
        let window = try XCTUnwrap(controller.window)
        var cancellations: [ForgeDraftContent] = []
        var discardCount = 0
        controller.onCancel = { cancellations.append($0) }
        controller.onDiscard = { discardCount += 1 }

        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertFalse(controller.windowShouldClose(window))

        XCTAssertEqual(cancellations, [ForgeDraftContent(title: "Preserved", body: "Current body")])
        XCTAssertEqual(discardCount, 0)
    }

    func testCreateSheetDiscardDraftFinishesOnceWithoutCancellation() throws {
        let fixture = try PullRequestAppFixture()
        let preparation = try fixture.preparation()
        let controller = try ForgePullRequestSheetController(
            mode: .create(preparation: preparation, initialForms: preparation.initialForms())
        )
        let view = try XCTUnwrap(controller.window?.contentView)
        let discard = try XCTUnwrap(descendant("GitX.PullRequest.DiscardDraft", in: view) as? NSButton)
        var cancellationCount = 0
        var discardCount = 0
        controller.onCancel = { _ in cancellationCount += 1 }
        controller.onDiscard = { discardCount += 1 }

        discard.performClick(nil)
        discard.performClick(nil)

        XCTAssertEqual(discardCount, 1)
        XCTAssertEqual(cancellationCount, 0)
    }

    func testEditSheetRestoresDraftAndRetainsServerConflictToken() throws {
        let fixture = try PullRequestAppFixture()
        let updatedAt = Date(timeIntervalSince1970: 10)
        let snapshot = try ForgePullRequestEditableSnapshot(
            repository: fixture.repository,
            number: ForgeItemNumber(42),
            title: "Server title",
            bodyMarkdown: "Server body",
            updatedAt: updatedAt
        )
        let destination = try ForgeDestination.pullRequest(fixture.repository, snapshot.number)
        let controller = ForgePullRequestSheetController(
            mode: .edit(
                accountID: fixture.accountID,
                snapshot: snapshot,
                destination: destination
            ),
            restoredContent: ForgeDraftContent(title: "Draft title", body: "Draft body")
        )
        let view = try XCTUnwrap(controller.window?.contentView)
        let title = try XCTUnwrap(descendant("GitX.PullRequest.Title", in: view) as? NSTextField)
        let body = try XCTUnwrap(descendant("GitX.PullRequest.Body", in: view) as? NSTextView)
        let submit = try XCTUnwrap(descendant("GitX.PullRequest.Submit", in: view) as? NSButton)
        let writePreview = try XCTUnwrap(
            descendant("GitX.PullRequest.WritePreview", in: view) as? NSSegmentedControl
        )
        let preview = try XCTUnwrap(descendant("GitX.PullRequest.Preview", in: view))
        XCTAssertEqual(title.stringValue, "Draft title")
        XCTAssertEqual(body.string, "Draft body")
        writePreview.selectedSegment = 1
        writePreview.sendAction(writePreview.action, to: writePreview.target)
        XCTAssertFalse(preview.isHidden)
        XCTAssertEqual(preview.subviews.count, 1)
        try attachScreenshot(
            of: XCTUnwrap(controller.window),
            named: "Milestone 2 Edit Pull Request sheet"
        )

        var submittedEdit: ForgePullRequestEdit?
        controller.onSubmit = { submission in
            guard case let .edit(_, edit, _) = submission else { return }
            submittedEdit = edit
        }
        submit.performClick(nil)
        XCTAssertEqual(submittedEdit?.title, "Draft title")
        XCTAssertEqual(submittedEdit?.bodyMarkdown, "Draft body")
        XCTAssertEqual(submittedEdit?.expectedUpdatedAt, updatedAt)
    }

    func testCloneSheetRequiresExplicitAccountRepositoryDestinationAndSSHChoice() async throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID,
            accountDisplayName: "account",
            credentialSource: .fineGrainedPersonalAccessToken,
            repositories: [entry]
        )
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: [catalog])
        let window = try XCTUnwrap(controller.window)
        let previousKeyWindow = NSApp.keyWindow
        defer {
            window.close()
            if let previousKeyWindow, previousKeyWindow.isVisible, NSApp.isActive {
                previousKeyWindow.makeKey()
            }
        }
        let view = try XCTUnwrap(window.contentView)
        XCTAssertNotNil(descendant("GitX.Clone.Account", in: view))
        XCTAssertNotNil(descendant("GitX.Clone.Repositories", in: view))
        let ssh = try XCTUnwrap(descendant("GitX.Clone.UseSSH", in: view) as? NSButton)
        XCTAssertEqual(ssh.state, .on)
        try attachScreenshot(
            of: XCTUnwrap(controller.window),
            named: "Milestone 2 GitHub clone sheet"
        )

        let destination = URL(fileURLWithPath: GitXTestGitEnvironment.temporaryDirectoryPath, isDirectory: true)
        let sshChoice = try controller.selectedSubmission(destinationDirectory: destination)
        XCTAssertEqual(sshChoice.request.transport, .ssh)
        XCTAssertEqual(sshChoice.request.relationship, .owned)
        ssh.performClick(nil)
        XCTAssertEqual(try controller.selectedSubmission(destinationDirectory: destination).request.transport, .https)

        let field = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        field.stringValue = destination.path
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        window.makeKeyAndOrderFront(nil)
        let submitted = expectation(description: "An existing destination is submitted directly")
        controller.onClone = {
            XCTAssertEqual($0.request.transport, .https)
            XCTAssertEqual($0.destinationDirectory, destination.standardizedFileURL)
            XCTAssertNil(window.attachedSheet)
            submitted.fulfill()
        }
        clone.performClick(nil)
        await fulfillment(of: [submitted], timeout: 10)
    }

    func testPartialCloneCatalogShowsAvailableRowsAndMarksIncompleteAccounts() throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let partialRepository = try ForgeRepositoryIdentity(
            forge: fixture.repository.forge, owner: "partial", name: "catalog-repository"
        )
        let partialEntry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: partialRepository, relationship: .organization)
        let otherID = try ForgeAccountID(forge: fixture.repository.forge, value: "other-account")
        let completeID = try ForgeAccountID(forge: fixture.repository.forge, value: "complete-account")
        let catalogs = try [
            GitX.RepositoryForgeCloneCatalog(accountID: completeID, accountDisplayName: "Complete", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]),
            GitX.RepositoryForgeCloneCatalog(
                accountID: otherID, accountDisplayName: "Paused", credentialSource: .fineGrainedPersonalAccessToken, repositories: [], completeness: .rateLimited(until: nil)
            ),
            GitX.RepositoryForgeCloneCatalog(
                accountID: fixture.accountID, accountDisplayName: "Partial", credentialSource: .fineGrainedPersonalAccessToken, repositories: [partialEntry],
                completeness: .rateLimited(until: Date(timeIntervalSince1970: 4_100_000_000))
            ),
        ]
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: catalogs)
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        let accounts = try XCTUnwrap(descendant("GitX.Clone.Account", in: view) as? NSPopUpButton)
        let status = try XCTUnwrap(descendant("GitX.Clone.CatalogStatus", in: view) as? NSTextField)
        let rows = try XCTUnwrap(descendant("GitX.Clone.Repositories", in: view) as? NSTableView)
        let destination = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        destination.stringValue = GitXTestGitEnvironment.temporaryDirectoryPath
        XCTAssertEqual(accounts.itemTitles, ["Complete", "Paused (Incomplete)", "Partial (Incomplete)"])
        XCTAssertEqual(accounts.indexOfSelectedItem, 0)
        XCTAssertTrue(status.isHidden)
        let completeChoice = try controller.selectedSubmission()
        XCTAssertEqual(completeChoice.request.accountID, completeID)
        XCTAssertEqual(completeChoice.request.repository, fixture.repository)
        accounts.selectItem(at: 2)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(status.isHidden)
        XCTAssertGreaterThan(status.frame.width, 500)
        XCTAssertGreaterThanOrEqual(status.frame.height, status.fittingSize.height)
        XCTAssertEqual(rows.numberOfRows, 1)
        XCTAssertTrue(clone.isEnabled)
        XCTAssertTrue(status.stringValue.contains("Reopen the clone picker after"))
        let partialChoice = try controller.selectedSubmission()
        XCTAssertEqual(partialChoice.request.accountID, fixture.accountID)
        XCTAssertEqual(partialChoice.request.repository, partialRepository)
        XCTAssertEqual(partialChoice.request.relationship, .organization)
        try attachScreenshot(of: window, named: "GitHub Clone - Partial Catalog")

        accounts.selectItem(at: 1)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)
        XCTAssertEqual(rows.numberOfRows, 0)
        XCTAssertEqual(rows.selectedRow, -1)
        XCTAssertFalse(clone.isEnabled)
        XCTAssertThrowsError(try controller.selectedSubmission()) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .repositoryRequired)
            XCTAssertEqual($0.localizedDescription, "Choose a repository to clone.")
        }
        XCTAssertTrue(status.stringValue.contains("Reopen the clone picker to try again."))
    }

    func testClonePickerKeepsDistinctAccountsWithTheSameTitle() throws {
        let fixture = try PullRequestAppFixture()
        let forge = fixture.repository.forge
        let catalogs = try ["first", "other", "second", "cli"].map { name in
            let id = try ForgeAccountID(forge: forge, value: name)
            let repository = try ForgeRepositoryIdentity(forge: forge, owner: "example", name: name)
            return try GitX.RepositoryForgeCloneCatalog(
                accountID: id,
                accountDisplayName: name == "other" ? "Work" : "Personal",
                credentialSource: name == "cli" ? .commandLineBroker : .forgeApplicationDeviceFlow,
                repositories: [GitX.RepositoryForgeCloneCatalog.Entry(repository: repository, relationship: .owned)]
            )
        }
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: catalogs)
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        let popup = try XCTUnwrap(descendant("GitX.Clone.Account", in: view) as? NSPopUpButton)
        let destination = URL(fileURLWithPath: GitXTestGitEnvironment.temporaryDirectoryPath, isDirectory: true)
        XCTAssertEqual(popup.numberOfItems, catalogs.count)
        XCTAssertEqual(popup.itemTitles, [
            "Personal — GitHub App (account first)", "Work", "Personal — GitHub App (account second)", "Personal — GitHub CLI",
        ])
        guard popup.numberOfItems == catalogs.count else { return }

        for (index, catalog) in catalogs.enumerated() {
            popup.selectItem(at: index)
            try NSApp.sendAction(XCTUnwrap(popup.action), to: popup.target, from: popup)
            let choice = try controller.selectedSubmission(destinationDirectory: destination)
            XCTAssertEqual(choice.request.accountID, catalog.accountID)
            XCTAssertEqual(choice.request.repository, catalog.repositories.first?.repository)
            if catalog.accountID.value == "second" {
                try attachScreenshot(of: window, named: "GitHub Clone - Distinct Account IDs")
            }
        }
        try attachScreenshot(of: window, named: "GitHub Clone - Credential Source in Account Title")

        let replaced = try [
            ("app", ForgeCredentialSource.forgeApplicationDeviceFlow, GitX.RepositoryForgeCloneCatalog.Completeness.credentialChanged),
            ("token", .fineGrainedPersonalAccessToken, .credentialChanged),
            ("current", .commandLineBroker, .complete),
            ("removed", .classicPersonalAccessToken, .credentialRemoved),
        ].map { name, source, completeness in
            try GitX.RepositoryForgeCloneCatalog(
                accountID: ForgeAccountID(forge: forge, value: name),
                accountDisplayName: "Personal",
                credentialSource: source,
                repositories: [],
                completeness: completeness
            )
        }
        XCTAssertNil(replaced[0].knownCredentialSource)
        XCTAssertEqual(replaced[2].knownCredentialSource, .commandLineBroker)
        XCTAssertEqual(GitX.RepositoryForgeCloneCatalogPresenter.accountTitles(in: replaced), [
            "Personal (Credential Changed) (account app)", "Personal (Credential Changed) (account token)",
            "Personal", "Personal (Credential Removed)",
        ])
        XCTAssertEqual(GitX.RepositoryForgeCloneCatalogPresenter.accountNames(in: replaced), [
            "Personal (account app)", "Personal (account token)", "Personal — GitHub CLI", "Personal (account removed)",
        ])
    }

    func testTypingAndClearingACloneDestinationUpdatesSubmitEligibility() throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]
        )
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: [catalog])
        let window = try XCTUnwrap(controller.window)
        defer { window.orderOut(nil) }
        let view = try XCTUnwrap(window.contentView)
        let destination = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let destinationStatus = try XCTUnwrap(descendant("GitX.Clone.DestinationStatus", in: view) as? NSTextField)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        XCTAssertTrue(destinationStatus.isHidden)
        XCTAssertFalse(clone.isEnabled)
        XCTAssertThrowsError(try controller.selectedSubmission()) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationRequired)
            XCTAssertEqual($0.localizedDescription, "Enter or choose a destination folder.")
        }
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(destination))
        let editor = try XCTUnwrap(destination.currentEditor() as? NSTextView)
        let path = GitXTestGitEnvironment.temporaryDirectoryPath
        editor.insertText(path, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(clone.isEnabled)
        XCTAssertEqual(try controller.selectedSubmission().path.value, path)
        try attachScreenshot(of: window, named: "GitHub Clone - Typed Destination")
        editor.insertText("~/GitX Clone ", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(clone.isEnabled)
        XCTAssertEqual(try controller.selectedSubmission().path.value, "~/GitX Clone ")

        for invalid in ["", "   ", "Projects", " /tmp/Projects", "/tmp/Projects\n", "/tmp/Pro\tjects"] {
            editor.insertText(invalid, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertFalse(clone.isEnabled, "Unexpectedly enabled Clone for \(invalid.debugDescription)")
            XCTAssertThrowsError(try controller.selectedSubmission())
        }
        XCTAssertFalse(destinationStatus.isHidden)
        XCTAssertEqual(destinationStatus.stringValue, GitX.RepositoryForgeCloneError.unsupportedPathCharacters.localizedDescription)
        try attachScreenshot(of: window, named: "GitHub Clone - Invalid Destination")
        editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(destinationStatus.isHidden)
        window.makeFirstResponder(nil)
        try attachScreenshot(of: window, named: "GitHub Clone - Destination Path Hint")
        destination.stringValue = "/tmp/GitX\0Clone"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: destination))
        XCTAssertFalse(clone.isEnabled)
        XCTAssertThrowsError(try controller.selectedSubmission())
    }

    func testClonePickerRequiresConfirmationBeforeCreatingAFolder() async throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]
        )
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: [catalog])
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        let destination = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let destinationStatus = try XCTUnwrap(descendant("GitX.Clone.DestinationStatus", in: view) as? NSTextField)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitX Clone \(UUID())", isDirectory: true)
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        parent.isReleasedWhenClosed = false
        let previousKeyWindow = NSApp.keyWindow
        var announcements: [String] = []
        let post = GitX.AccessibilityAnnouncer.post
        GitX.AccessibilityAnnouncer.post = { message, _ in announcements.append(message) }
        defer {
            GitX.AccessibilityAnnouncer.post = post
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .abort)
            }
            if parent.attachedSheet === window {
                parent.endSheet(window)
            }
            window.close()
            parent.close()
            if let previousKeyWindow, previousKeyWindow.isVisible, NSApp.isActive {
                previousKeyWindow.makeKey()
            }
            try? FileManager.default.removeItem(at: directory)
        }
        parent.makeKeyAndOrderFront(nil)
        controller.beginSheet(for: parent)
        let presented = expectation(for: NSPredicate { _, _ in
            parent.attachedSheet === window && window.isVisible
        }, evaluatedWith: nil)
        await fulfillment(of: [presented], timeout: 10)
        var submitted: [GitX.RepositoryForgeCloneExecutionPlan] = []
        controller.onClone = { submitted.append($0) }
        destination.stringValue = directory.appendingPathComponent("child", isDirectory: true).path
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: destination))
        clone.performClick(nil)
        let invalidParent = expectation(for: NSPredicate { _, _ in
            destinationStatus.stringValue.contains("The parent folder doesn’t exist or isn’t a folder.")
        }, evaluatedWith: nil)
        await fulfillment(of: [invalidParent], timeout: 10)
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(announcements, [GitX.RepositoryForgeCloneError.destinationParentRequired.localizedDescription])

        destination.stringValue = directory.path
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: destination))
        XCTAssertTrue(clone.isEnabled)
        clone.performClick(nil)
        XCTAssertTrue(submitted.isEmpty, "A missing folder requires consent before submission")
        let pending = expectation(for: NSPredicate { _, _ in window.attachedSheet != nil }, evaluatedWith: nil)
        await fulfillment(of: [pending], timeout: 10)
        let confirmation = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        try attachScreenshot(of: confirmation, named: "GitHub Clone - Create Destination Folder")
        let cancel = try XCTUnwrap(descendant("GitX.Clone.CancelCreateDestination", in: XCTUnwrap(confirmation.contentView)) as? NSButton)
        let create = try XCTUnwrap(descendant("GitX.Clone.ConfirmDestination", in: XCTUnwrap(confirmation.contentView)) as? NSButton)
        // AppKit restores the default button's Return key equivalent only while the alert is key,
        // so assert the default button cell rather than the transient key equivalent.
        XCTAssertTrue(confirmation.defaultButtonCell === create.cell, "Return creates the folder, like a standard alert")
        XCTAssertEqual(cancel.keyEquivalent, "\u{1b}", "Esc cancels the confirmation")
        try await sendCloneConfirmationKey(.escape, to: confirmation)
        let cancelled = expectation(for: NSPredicate { _, _ in clone.isEnabled }, evaluatedWith: nil)
        await fulfillment(of: [cancelled], timeout: 10)
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(destination.stringValue, directory.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        clone.performClick(nil)
        let pendingRetry = expectation(for: NSPredicate { _, _ in window.attachedSheet != nil }, evaluatedWith: nil)
        await fulfillment(of: [pendingRetry], timeout: 10)
        let retry = try XCTUnwrap(window.attachedSheet)
        XCTAssertFalse(clone.isEnabled)
        try NSApp.sendAction(XCTUnwrap(clone.action), to: clone.target, from: clone)
        XCTAssertTrue(window.attachedSheet === retry)
        try await sendCloneConfirmationKey(.approve, to: retry)
        let approved = expectation(for: NSPredicate { _, _ in !submitted.isEmpty }, evaluatedWith: nil)
        await fulfillment(of: [approved], timeout: 10)
        XCTAssertEqual(submitted.count, 1)
        let choice = try XCTUnwrap(submitted.first)
        XCTAssertEqual(choice.request.accountID, fixture.accountID)
        XCTAssertEqual(choice.request.repository, fixture.repository)
        XCTAssertEqual(choice.destinationDirectory, directory.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertThrowsError(try GitX.RepositoryForgeCloneExecutor(runner: FailingCloneRunner()).clone(choice)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeProcessError, .commandFailed(exitCode: 128))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
    }

    private enum CloneConfirmationKey {
        case escape
        case approve
    }

    private func sendCloneConfirmationKey(_ key: CloneConfirmationKey, to window: NSWindow) async throws {
        _ = try XCTUnwrap(window.sheetParent, "The confirmation must still be attached")
        if !NSApp.isActive || !window.isKeyWindow {
            try await activateTestHost(focusing: window)
        }
        _ = try XCTUnwrap(window.isKeyWindow ? window : nil, "The confirmation must own keyboard focus")
        let characters = key == .escape ? "\u{1b}" : "\r"
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: key == .escape ? 53 : 36
        ))
        NSApp.sendEvent(event)
    }

    func testClonePickerStopsWaitingForAStalledDestinationCheck() async throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]
        )
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: [catalog])
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 1)
        let release = DispatchSemaphore(value: 0)
        let entered = expectation(description: "Destination worker entered before its deadline")
        let deadlines = CloneProbeDeadlines()
        controller.destinationProbe = GitX.RepositoryForgeCloneDestinationProbe(
            timeout: 15, gate: gate, scheduleDeadline: { _, action in deadlines.schedule(action) }
        ) { _ in
            entered.fulfill()
            release.wait()
            return .existingDirectory
        }
        var announcements: [String] = []
        let post = GitX.AccessibilityAnnouncer.post
        GitX.AccessibilityAnnouncer.post = { message, _ in announcements.append(message) }
        let window = try XCTUnwrap(controller.window)
        defer {
            GitX.AccessibilityAnnouncer.post = post
            release.signal()
            window.orderOut(nil)
        }
        let view = try XCTUnwrap(window.contentView)
        let destination = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let destinationStatus = try XCTUnwrap(descendant("GitX.Clone.DestinationStatus", in: view) as? NSTextField)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        var submitted: [GitX.RepositoryForgeCloneExecutionPlan] = []
        controller.onClone = { submitted.append($0) }
        window.makeKeyAndOrderFront(nil)
        destination.stringValue = GitXTestGitEnvironment.temporaryDirectoryPath
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: destination))
        XCTAssertTrue(clone.isEnabled)

        clone.performClick(nil)
        XCTAssertEqual(destinationStatus.stringValue, GitX.RepositoryForgeCloneDestinationPresenter.checkingMessage)
        XCTAssertFalse(destinationStatus.isHidden)
        XCTAssertFalse(clone.isEnabled)
        try attachScreenshot(of: window, named: "GitHub Clone - Checking Destination")
        await fulfillment(of: [entered], timeout: 10)
        deadlines.expireAll()
        let timedOut = GitX.RepositoryForgeCloneError.destinationCheckTimedOut.localizedDescription
        let stopped = expectation(for: NSPredicate { _, _ in destinationStatus.stringValue == timedOut }, evaluatedWith: nil)
        await fulfillment(of: [stopped], timeout: 10)
        XCTAssertTrue(clone.isEnabled)
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertEqual(announcements, [timedOut])
        XCTAssertEqual(gate.outstandingCount, 1)
        try attachScreenshot(of: window, named: "GitHub Clone - Destination Check Timed Out")

        // Retrying while the first call is still blocked fails at once instead of pinning another thread.
        clone.performClick(nil)
        let refusedAgain = expectation(for: NSPredicate { _, _ in announcements.count == 2 }, evaluatedWith: nil)
        await fulfillment(of: [refusedAgain], timeout: 10)
        let busy = GitX.RepositoryForgeCloneError.destinationCheckBusy.localizedDescription
        XCTAssertEqual(destinationStatus.stringValue, busy)
        XCTAssertEqual(announcements, [timedOut, busy])
        XCTAssertTrue(clone.isEnabled)
        try attachScreenshot(of: window, named: "GitHub Clone - Destination Checks Busy")

        release.signal()
        let drained = expectation(for: NSPredicate { _, _ in gate.outstandingCount == 0 }, evaluatedWith: nil)
        await fulfillment(of: [drained], timeout: 10)
        XCTAssertTrue(submitted.isEmpty, "A late result from an abandoned check never submits")
    }

    func testClonePickerRetryAfterTogglingTransportWaitsForTheRunningCheck() async throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]
        )
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: [catalog])
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 1)
        let calls = CloneProbeCalls()
        calls.blockNextCall()
        controller.destinationProbe = GitX.RepositoryForgeCloneDestinationProbe(timeout: 15, gate: gate, scheduleDeadline: { _, _ in }) { _ in
            calls.enter()
            return .existingDirectory
        }
        var announcements: [String] = []
        let post = GitX.AccessibilityAnnouncer.post
        GitX.AccessibilityAnnouncer.post = { message, _ in announcements.append(message) }
        let window = try XCTUnwrap(controller.window)
        defer {
            GitX.AccessibilityAnnouncer.post = post
            calls.releaseBlockedCall()
            window.orderOut(nil)
        }
        let view = try XCTUnwrap(window.contentView)
        let destination = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let destinationStatus = try XCTUnwrap(descendant("GitX.Clone.DestinationStatus", in: view) as? NSTextField)
        let ssh = try XCTUnwrap(descendant("GitX.Clone.UseSSH", in: view) as? NSButton)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        var submitted: [GitX.RepositoryForgeCloneExecutionPlan] = []
        controller.onClone = { submitted.append($0) }
        window.makeKeyAndOrderFront(nil)
        destination.stringValue = GitXTestGitEnvironment.temporaryDirectoryPath
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: destination))

        clone.performClick(nil)
        let entered = expectation(for: NSPredicate { _, _ in calls.started == 1 }, evaluatedWith: nil)
        await fulfillment(of: [entered], timeout: 10)
        // Changing the transport abandons the running check without waiting for the slow volume.
        ssh.performClick(nil)
        XCTAssertEqual(ssh.state, .off)
        XCTAssertTrue(clone.isEnabled)
        XCTAssertEqual(destinationStatus.stringValue, "")

        clone.performClick(nil)
        let queued = expectation(for: NSPredicate { _, _ in gate.queuedCount == 1 }, evaluatedWith: nil)
        await fulfillment(of: [queued], timeout: 10)
        XCTAssertEqual(destinationStatus.stringValue, GitX.RepositoryForgeCloneDestinationPresenter.checkingMessage)
        XCTAssertFalse(clone.isEnabled)
        XCTAssertTrue(announcements.isEmpty, "Waiting for the earlier check is not a refusal")
        try attachScreenshot(of: window, named: "GitHub Clone - Retry Waits For Running Check")

        calls.releaseBlockedCall()
        let handedOff = expectation(for: NSPredicate { _, _ in !submitted.isEmpty }, evaluatedWith: nil)
        await fulfillment(of: [handedOff], timeout: 10)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted.first?.request.transport, .https)
        XCTAssertEqual(calls.maximumConcurrent, 1)
        XCTAssertTrue(announcements.isEmpty)
        let drained = expectation(for: NSPredicate { _, _ in gate.outstandingCount == 0 }, evaluatedWith: nil)
        await fulfillment(of: [drained], timeout: 10)
    }

    func testClonePickerKeepsTheSheetOpenIfTheApprovedDestinationRecheckStalls() async throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]
        )
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: [catalog])
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        let destination = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let status = try XCTUnwrap(descendant("GitX.Clone.DestinationStatus", in: view) as? NSTextField)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        let folder = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitX Recheck \(UUID())", isDirectory: true)
        let gate = GitX.RepositoryForgeCloneProbeGate(capacity: 2)
        let deadlines = CloneProbeDeadlines()
        let checks = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let rechecking = expectation(description: "The approved path is independently rechecked")
        controller.destinationProbe = GitX.RepositoryForgeCloneDestinationProbe(
            timeout: 15, gate: gate, scheduleDeadline: { _, action in deadlines.schedule(action) }
        ) { path in
            guard path.url.lastPathComponent == folder.lastPathComponent else { return .existingDirectory }
            let call = checks.withLock { count in
                count += 1
                return count
            }
            if call == 2 {
                rechecking.fulfill()
                release.wait()
            }
            return .missingFinalFolder
        }
        let announcementPost = GitX.AccessibilityAnnouncer.post
        var announcements: [String] = []
        GitX.AccessibilityAnnouncer.post = { message, _ in announcements.append(message) }
        defer {
            release.signal()
            GitX.AccessibilityAnnouncer.post = announcementPost
            window.orderOut(nil)
            try? FileManager.default.removeItem(at: folder)
        }
        var submissions: [URL] = []
        controller.onClone = { submissions.append($0.destinationDirectory) }
        window.makeKeyAndOrderFront(nil)
        destination.stringValue = folder.path
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: destination))
        clone.performClick(nil)
        let confirmation = expectation(for: NSPredicate { _, _ in window.attachedSheet != nil }, evaluatedWith: nil)
        await fulfillment(of: [confirmation], timeout: 10)
        let alertView = try XCTUnwrap(window.attachedSheet?.contentView)
        let approve = try XCTUnwrap(descendant("GitX.Clone.ConfirmDestination", in: alertView) as? NSButton)
        approve.performClick(nil)
        await fulfillment(of: [rechecking], timeout: 10)
        XCTAssertEqual(status.stringValue, GitX.RepositoryForgeCloneDestinationPresenter.checkingMessage)
        XCTAssertFalse(clone.isEnabled)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(submissions.isEmpty)

        deadlines.expireAll()
        let timeout = GitX.RepositoryForgeCloneError.destinationCheckTimedOut.localizedDescription
        let refused = expectation(for: NSPredicate { _, _ in status.stringValue == timeout }, evaluatedWith: nil)
        await fulfillment(of: [refused], timeout: 10)
        XCTAssertEqual(announcements, [timeout])
        XCTAssertTrue(clone.isEnabled)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try attachScreenshot(of: window, named: "GitHub Clone - Approved Destination Recheck Timed Out")

        let healthy = GitXTestGitEnvironment.temporaryDirectory
        destination.stringValue = healthy.path
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: destination))
        clone.performClick(nil)
        let submitted = expectation(for: NSPredicate { _, _ in !submissions.isEmpty }, evaluatedWith: nil)
        await fulfillment(of: [submitted], timeout: 10)
        release.signal()
        let drained = expectation(for: NSPredicate { _, _ in gate.outstandingCount == 0 }, evaluatedWith: nil)
        await fulfillment(of: [drained], timeout: 10)
        XCTAssertEqual(submissions, [healthy.standardizedFileURL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testStartedCloneRetainsItsResultWhileAnotherTargetCompletes() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let firstFolder = root.appendingPathComponent("one", isDirectory: true)
        let secondFolder = root.appendingPathComponent("two", isDirectory: true)
        try FileManager.default.createDirectory(at: firstFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: false)
        let first = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: firstFolder)
            .executionPlan(after: .existingDirectory)
        let second = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: secondFolder)
            .executionPlan(after: .existingDirectory)
        let started = expectation(description: "The first write is already running")
        let secondResult = expectation(description: "The other destination can finish")
        let firstResult = expectation(description: "The original observed failure still reaches its owner")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var outcomes: [URL] = []
        let controller = GitX.ForgeRepositoryCloneApplicationController { plan in
            if plan.destinationDirectory == first.destinationDirectory {
                started.fulfill()
                release.wait()
                throw GitX.RepositoryForgeProcessError.commandFailed(exitCode: 128)
            }
            return GitX.RepositoryForgeCloneReceipt(
                repository: plan.request.repository, destinationURL: plan.repositoryDirectory, transport: plan.request.transport
            )
        } completeClone: { result in
            switch result {
            case let .success(receipt):
                outcomes.append(receipt.destinationURL)
                secondResult.fulfill()
            case let .failure(error):
                XCTAssertEqual(error as? GitX.RepositoryForgeProcessError, .commandFailed(exitCode: 128))
                firstResult.fulfill()
            }
        }
        try controller.clone(first)
        await fulfillment(of: [started], timeout: 10)
        XCTAssertThrowsError(try controller.clone(first)) {
            XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationCloneInProgress)
        }
        try controller.clone(second)
        await fulfillment(of: [secondResult], timeout: 10)
        release.signal()
        await fulfillment(of: [firstResult], timeout: 10)
        XCTAssertEqual(outcomes, [second.repositoryDirectory])
    }

    func testCloneWriteGuardTreatsCaseAndNormalizationVariantsAsOneFolder() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("Café Projects", isDirectory: true)
        let alias = root.appendingPathComponent("Linked Projects", isDirectory: true)
        let otherFolder = root.appendingPathComponent("Other Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        func plan(_ directory: URL) throws -> GitX.RepositoryForgeCloneExecutionPlan {
            try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: directory)
                .executionPlan(after: .existingDirectory)
        }
        let running = try plan(folder)
        let started = expectation(description: "The first write is running")
        var deliveries = 0
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let controller = GitX.ForgeRepositoryCloneApplicationController { plan in
            if plan.destinationDirectory == running.destinationDirectory {
                started.fulfill()
                release.wait()
            }
            return GitX.RepositoryForgeCloneReceipt(
                repository: plan.request.repository, destinationURL: plan.repositoryDirectory, transport: plan.request.transport
            )
        } completeClone: { _ in
            deliveries += 1
        }
        try controller.clone(running)
        await fulfillment(of: [started], timeout: 10)
        let alternateNames = ["CAFÉ PROJECTS", "Cafe\u{0301} Projects"]
        let aliases = [alias] + alternateNames.map { root.appendingPathComponent($0, isDirectory: true) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        for variant in aliases {
            XCTAssertThrowsError(try controller.clone(plan(variant)), variant.lastPathComponent) {
                XCTAssertEqual($0 as? GitX.RepositoryForgeCloneError, .destinationCloneInProgress)
            }
        }
        try controller.clone(plan(otherFolder))
        release.signal()
        let delivered = expectation(for: NSPredicate { _, _ in deliveries == 2 }, evaluatedWith: nil)
        await fulfillment(of: [delivered], timeout: 10)
        // The finished write frees its folder under every spelling.
        try controller.clone(plan(alias))
        let reused = expectation(for: NSPredicate { _, _ in deliveries == 3 }, evaluatedWith: nil)
        await fulfillment(of: [reused], timeout: 10)
    }

    func testCloneWriteReservationUsesTheVolumeCasePolicy() throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let root = GitXTestGitEnvironment.temporaryDirectory
        let upper = try GitX.RepositoryForgeCloneChoice(
            request: request, destinationDirectory: root.appendingPathComponent("Work-\(UUID())", isDirectory: true)
        ).approvingDestinationCreation()
        let lower = try GitX.RepositoryForgeCloneChoice(
            request: request,
            destinationDirectory: root.appendingPathComponent(upper.destinationDirectory.lastPathComponent.lowercased(), isDirectory: true)
        ).approvingDestinationCreation()

        for (caseSensitive, separate) in [(true as Bool?, true), (false, false), (nil, false)] {
            let upperPlan = try upper.executionPlan(after: .missingFinalFolder, caseSensitiveNames: { _ in caseSensitive })
            let lowerPlan = try lower.executionPlan(after: .missingFinalFolder, caseSensitiveNames: { _ in caseSensitive })
            XCTAssertEqual(upperPlan.writeKeys.isDisjoint(with: lowerPlan.writeKeys), separate)
        }
        // A failed lookup for one clone must still collide with a successful lookup for the same folder.
        for known in [true, false] {
            let unknownPlan = try upper.executionPlan(after: .missingFinalFolder, caseSensitiveNames: { _ in nil })
            let knownPlan = try upper.executionPlan(after: .missingFinalFolder, caseSensitiveNames: { _ in known })
            XCTAssertFalse(unknownPlan.writeKeys.isDisjoint(with: knownPlan.writeKeys), "unknown and case-sensitive=\(known)")
        }
    }

    func testCloneWriteReservationSurvivesApprovedFolderCreation() async throws {
        let fixture = try PullRequestAppFixture()
        let request = try ForgeCloneRequest(accountID: fixture.accountID, repository: fixture.repository, relationship: .owned, transport: .https)
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("Projects", isDirectory: true)
        let alias = root.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let choice = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: folder).approvingDestinationCreation()
        let approved = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(choice)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        for directory in [folder, alias] {
            let existing = try GitX.RepositoryForgeCloneChoice(request: request, destinationDirectory: directory)
            let checked = try await GitX.RepositoryForgeCloneDestinationProbe.live.recheck(existing)
            XCTAssertFalse(approved.writeKeys.isDisjoint(with: checked.writeKeys), directory.lastPathComponent)
        }
    }

    func testClonePickerDistinguishesUnavailableCredentialsFromPausedLoading() throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let deadline = Date(timeIntervalSince1970: 4_100_000_000)
        let readOnly = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry],
            completeness: .rateLimited(until: deadline), credentialReadFailure: .interactionNotAllowed(operation: .read)
        )
        let unavailable = try [
            GitX.RepositoryForgeCloneCatalog(
                accountID: ForgeAccountID(forge: fixture.repository.forge, value: "removed"),
                accountDisplayName: "Old", credentialSource: .fineGrainedPersonalAccessToken, repositories: [], completeness: .credentialRemoved
            ),
            GitX.RepositoryForgeCloneCatalog(
                accountID: ForgeAccountID(forge: fixture.repository.forge, value: "invalid"),
                accountDisplayName: "Work", credentialSource: .fineGrainedPersonalAccessToken, repositories: [], completeness: .invalidStoredCredential
            ),
            GitX.RepositoryForgeCloneCatalog(
                accountID: ForgeAccountID(forge: fixture.repository.forge, value: "rejected"),
                accountDisplayName: "Restricted", credentialSource: .fineGrainedPersonalAccessToken, repositories: [], completeness: .accessRejected
            ),
            GitX.RepositoryForgeCloneCatalog(
                accountID: ForgeAccountID(forge: fixture.repository.forge, value: "changed"),
                accountDisplayName: "Changed", credentialSource: .commandLineBroker, repositories: [], completeness: .credentialChanged
            ),
        ]
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: [readOnly] + unavailable)
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        let accounts = try XCTUnwrap(descendant("GitX.Clone.Account", in: view) as? NSPopUpButton)
        let status = try XCTUnwrap(descendant("GitX.Clone.CatalogStatus", in: view) as? NSTextField)
        XCTAssertEqual(accounts.itemTitles, [
            "Personal (Read Only)", "Old (Credential Removed)", "Work (Invalid Credential)",
            "Restricted (Access Denied)", "Changed (Credential Changed)",
        ])
        XCTAssertTrue(status.stringValue.contains("Loading paused because of the Credential’s GitHub rate limit."))
        XCTAssertTrue(status.stringValue.contains(deadline.formatted(date: .abbreviated, time: .shortened)))
        try attachScreenshot(of: window, named: "GitHub Clone - Read Only During Credential Cooldown")
        accounts.selectItem(at: 2)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)
        XCTAssertTrue(status.stringValue.contains("stored Credential is invalid"))
        try attachScreenshot(of: window, named: "GitHub Clone - Invalid Credential")
        accounts.selectItem(at: 3)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)
        XCTAssertTrue(status.stringValue.contains("Check its Credential and repository access in Settings"))
        accounts.selectItem(at: 4)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)
        XCTAssertTrue(status.stringValue.contains("Credential changed while the repository list was loading"))
    }

    func testClonePickerKeepsUnverifiedRowsReadOnlyAndShowsTheRetryDeadlineForFailedPages() throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let otherID = try ForgeAccountID(forge: fixture.repository.forge, value: "verified-account")
        let deadline = Date(timeIntervalSince1970: 4_100_000_000)
        let catalogs = try [
            GitX.RepositoryForgeCloneCatalog(
                accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry],
                completeness: .connectionLost, credentialReadFailure: .interactionNotAllowed(operation: .read),
                retryNotBefore: deadline
            ),
            GitX.RepositoryForgeCloneCatalog(
                accountID: otherID, accountDisplayName: "Work", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry],
                completeness: .loadFailed, retryNotBefore: deadline
            ),
        ]
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: catalogs)
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        let accounts = try XCTUnwrap(descendant("GitX.Clone.Account", in: view) as? NSPopUpButton)
        let status = try XCTUnwrap(descendant("GitX.Clone.CatalogStatus", in: view) as? NSTextField)
        let rows = try XCTUnwrap(descendant("GitX.Clone.Repositories", in: view) as? NSTableView)
        let destination = try XCTUnwrap(descendant("GitX.Clone.Destination", in: view) as? NSTextField)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        XCTAssertEqual(accounts.indexOfSelectedItem, 1)
        destination.stringValue = GitXTestGitEnvironment.temporaryDirectoryPath
        let destinationURL = URL(fileURLWithPath: destination.stringValue, isDirectory: true)
        accounts.selectItem(at: 0)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)

        XCTAssertEqual(accounts.itemTitle(at: 0), "Personal (Read Only)")
        XCTAssertEqual(rows.numberOfRows, 1)
        XCTAssertEqual(rows.selectedRow, 0)
        XCTAssertTrue(status.stringValue.contains("Keychain"))
        XCTAssertTrue(status.stringValue.contains("connection was lost"))
        XCTAssertTrue(status.stringValue.contains("Reopen the clone picker after"))
        XCTAssertFalse(clone.isEnabled)
        XCTAssertThrowsError(try controller.selectedSubmission(destinationDirectory: destinationURL))
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(status.frame.height, status.fittingSize.height)
        try attachScreenshot(of: window, named: "GitHub Clone - Keychain Recheck Required")

        accounts.selectItem(at: 1)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)
        XCTAssertTrue(clone.isEnabled)
        XCTAssertEqual(try controller.selectedSubmission(destinationDirectory: destinationURL).request.accountID, otherID)
        XCTAssertTrue(status.stringValue.contains("couldn’t load the full repository list"))
        XCTAssertTrue(status.stringValue.contains("Reopen the clone picker after"))
        try attachScreenshot(of: window, named: "GitHub Clone - Failed Page Retry Deadline")
        let expired = GitX.RepositoryForgeCloneCatalogPresenter.notice(for: catalogs[1], at: deadline)
        XCTAssertTrue(expired?.contains("Reopen the clone picker to try again") == true)
        XCTAssertEqual(GitX.RepositoryForgeCloneCatalogPresenter.initialCatalogIndex(in: [catalogs[0]]), 0)
    }

    func testKeychainReadFailureKeepsAnAccessRejectionExplanation() throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let rejectedID = try ForgeAccountID(forge: fixture.repository.forge, value: "rejected-account")
        let rejected = try GitX.RepositoryForgeCloneCatalog(
            accountID: rejectedID, accountDisplayName: "Restricted", credentialSource: .fineGrainedPersonalAccessToken, repositories: [],
            completeness: .accessRejected, credentialReadFailure: .authorizationFailed(operation: .read)
        )
        let accessAdvice = "Check its Credential and repository access in Settings"
        let notice = try XCTUnwrap(GitX.RepositoryForgeCloneCatalogPresenter.notice(for: rejected, at: Date()))
        XCTAssertTrue(notice.contains("could not read the Credential"), notice)
        XCTAssertTrue(notice.contains("GitX couldn’t access repositories for this account"), notice)
        XCTAssertTrue(notice.contains(accessAdvice), notice)
        let unavailable = GitX.RepositoryForgeCloneCatalogUnavailable(catalogs: [rejected], evaluatedAt: Date())
        XCTAssertTrue(unavailable.recoverySuggestion?.contains("Restricted — ") == true)
        XCTAssertTrue(unavailable.recoverySuggestion?.contains("GitX couldn’t access repositories for this account") == true)
        XCTAssertTrue(unavailable.recoverySuggestion?.contains(accessAdvice) == true)

        let personal = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]
        )
        let controller = GitX.ForgeRepositoryCloneSheetController(catalogs: [personal, rejected])
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        let accounts = try XCTUnwrap(descendant("GitX.Clone.Account", in: view) as? NSPopUpButton)
        let status = try XCTUnwrap(descendant("GitX.Clone.CatalogStatus", in: view) as? NSTextField)
        let clone = try XCTUnwrap(descendant("GitX.Clone.Submit", in: view) as? NSButton)
        XCTAssertEqual(accounts.itemTitles, ["Personal", "Restricted (Access Denied)"], "Rejection discarded the rows, so none are read-only")
        accounts.selectItem(at: 1)
        try NSApp.sendAction(XCTUnwrap(accounts.action), to: accounts.target, from: accounts)
        XCTAssertTrue(status.stringValue.contains("Keychain"))
        XCTAssertTrue(status.stringValue.contains(accessAdvice))
        XCTAssertFalse(clone.isEnabled)
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(status.frame.height, status.fittingSize.height)
        try attachScreenshot(of: window, named: "GitHub Clone - Access Denied With Keychain Failure")
    }

    func testEmptyCloneCatalogExplainsEachAccountsNextStep() async throws {
        let fixture = try PullRequestAppFixture()
        let otherID = try ForgeAccountID(forge: fixture.repository.forge, value: "other-account")
        let now = Date(timeIntervalSince1970: 1000)
        let deadline = now.addingTimeInterval(60)
        let catalogs = try [
            RepositoryForgeCloneCatalog(
                accountID: fixture.accountID, accountDisplayName: "Paused", credentialSource: .fineGrainedPersonalAccessToken, repositories: [], completeness: .rateLimited(until: deadline)
            ),
            RepositoryForgeCloneCatalog(
                accountID: otherID, accountDisplayName: "Work", credentialSource: .fineGrainedPersonalAccessToken, repositories: [], completeness: .accessRejected
            ),
        ]
        let error = RepositoryForgeCloneCatalogUnavailable(catalogs: catalogs, evaluatedAt: now)
        let presented = expectation(description: "The picker reports the account failures")
        let controller = ForgeRepositoryCloneApplicationController()
        var presentedError: Error?
        controller.present(using: CloneCatalogPresentationFixture(result: .failure(error))) { failure in
            presentedError = failure
            presented.fulfill()
        }
        await fulfillment(of: [presented], timeout: 1)
        let displayedError = try XCTUnwrap(presentedError as? RepositoryForgeCloneCatalogUnavailable)
        let reason = try XCTUnwrap(displayedError.recoverySuggestion)
        XCTAssertTrue(reason.contains("Paused — Repository list incomplete. Reopen the clone picker after"))
        XCTAssertTrue(reason.contains("Work — GitX couldn’t access repositories"))
        XCTAssertTrue(reason.contains("in Settings"))
        let alert = NSAlert(error: displayedError)
        alert.layout()
        XCTAssertEqual(alert.informativeText, reason)
        try attachScreenshot(of: alert.window, named: "GitHub Clone - Account Failures")
        XCTAssertEqual(
            RepositoryForgeCloneCatalogPresenter.notice(for: .rateLimited(until: deadline), at: deadline),
            RepositoryForgeCloneCatalogPresenter.notice(for: .rateLimited(until: nil), at: now)
        )
        let offline = try XCTUnwrap(RepositoryForgeCloneCatalogPresenter.notice(for: .offline, at: now))
        XCTAssertTrue(offline.contains("Reconnect"))
        let failed = try XCTUnwrap(RepositoryForgeCloneCatalogPresenter.notice(for: .loadFailed, at: now))
        XCTAssertTrue(failed.contains("Reopen the clone picker to try again"))
        let changed = try XCTUnwrap(RepositoryForgeCloneCatalogPresenter.notice(for: .credentialChanged, at: now))
        XCTAssertTrue(changed.contains("Credential changed"))
        let lost = try XCTUnwrap(RepositoryForgeCloneCatalogPresenter.notice(for: .connectionLost, at: now))
        XCTAssertTrue(lost.contains("connection was lost"))

        let sameName = try [
            RepositoryForgeCloneCatalog(
                accountID: ForgeAccountID(forge: fixture.repository.forge, value: "cli"), accountDisplayName: "Personal",
                credentialSource: .commandLineBroker, repositories: [], completeness: .accessRejected
            ),
            RepositoryForgeCloneCatalog(
                accountID: ForgeAccountID(forge: fixture.repository.forge, value: "app"), accountDisplayName: "Personal",
                credentialSource: .forgeApplicationDeviceFlow, repositories: [], completeness: .offline
            ),
            RepositoryForgeCloneCatalog(
                accountID: ForgeAccountID(forge: fixture.repository.forge, value: "empty"), accountDisplayName: "Personal",
                credentialSource: .forgeApplicationDeviceFlow, repositories: []
            ),
        ]
        let sameNameReason = try XCTUnwrap(
            RepositoryForgeCloneCatalogUnavailable(catalogs: sameName, evaluatedAt: now).recoverySuggestion
        )
        let paragraphs = sameNameReason.components(separatedBy: "\n\n")
        XCTAssertEqual(paragraphs.count, 2, "A complete empty account has no next step")
        XCTAssertTrue(paragraphs.first?.hasPrefix("Personal — GitHub CLI — GitX couldn’t access repositories") == true)
        XCTAssertTrue(paragraphs.last?.hasPrefix("Personal — GitHub App (account app) — ") == true)
        let sameNameAlert = NSAlert(error: RepositoryForgeCloneCatalogUnavailable(catalogs: sameName, evaluatedAt: now))
        sameNameAlert.layout()
        try attachScreenshot(of: sameNameAlert.window, named: "GitHub Clone - Same-Name Account Failures")
    }

    func testCompleteEmptyCloneCatalogReportsTheExistingUnavailableError() async {
        let presented = expectation(description: "The picker reports that there are no repositories")
        let controller = ForgeRepositoryCloneApplicationController()
        controller.present(using: CloneCatalogPresentationFixture(result: .success([]))) { error in
            XCTAssertEqual(error as? RepositoryPullRequestServiceError, .repositoryUnavailable)
            presented.fulfill()
        }
        await fulfillment(of: [presented], timeout: 1)
    }

    func testReopeningTheClonePickerFocusesTheOpenPicker() async throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]
        )
        let service = CountingCloneCatalogService(catalogs: [catalog])
        let controller = GitX.ForgeRepositoryCloneApplicationController()
        let parent = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 680, height: 550),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let other = NSWindow(
            contentRect: NSRect(x: 140, y: 140, width: 700, height: 570),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        parent.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        func pickers() -> [NSWindow] {
            NSApp.windows.filter { $0.title == "Clone GitHub Repository" && $0.isVisible }
        }
        defer {
            for window in pickers() {
                window.sheetParent?.endSheet(window)
                window.orderOut(nil)
            }
            other.close()
            parent.close()
        }
        try await activateTestHost(focusing: parent)
        controller.present(using: service) { XCTFail("Unexpected clone catalog error: \($0)") }
        let presented = expectation(for: NSPredicate { _, _ in pickers().count == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([presented])
        let picker = try XCTUnwrap(pickers().first)
        XCTAssertTrue(picker.sheetParent === parent)
        // Only setup can restore the host. Reopening must restore focus on its own.
        let initiallyFocused = await waitForWorktreeTestCondition(
            { NSApp.isActive && picker.isKeyWindow && picker.sheetParent === parent }, restoreForegroundFor: parent, timeout: .seconds(10)
        )
        _ = try XCTUnwrap(initiallyFocused ? picker : nil, "The original clone picker must have focus before switching windows")

        func parentIsFrontmost() -> Bool {
            NSApp.orderedWindows.first { $0 === parent || $0 === other } === parent
        }

        other.makeKeyAndOrderFront(nil)
        let focusMoved = await waitForWorktreeTestCondition(
            { NSApp.isActive && other.isKeyWindow && !picker.isKeyWindow && !parentIsFrontmost() },
            restoreForegroundFor: other, timeout: .seconds(10)
        )
        _ = try XCTUnwrap(focusMoved ? other : nil, "The other window must be frontmost before reopening the picker")
        controller.present(using: service) { XCTFail("Unexpected clone catalog error: \($0)") }
        let focused = await waitForWorktreeTestCondition(
            { NSApp.isActive && picker.isKeyWindow && parentIsFrontmost() }, timeout: .seconds(10)
        )
        guard focused else {
            XCTFail("Reopening did not focus the picker. Active=\(NSApp.isActive), hidden=\(NSApp.isHidden), pickerKey=\(picker.isKeyWindow), parentFront=\(parentIsFrontmost()), otherKey=\(other.isKeyWindow)")
            return
        }
        try attachScreenshot(of: picker, named: "GitHub Clone - Picker Focus Restored")
        XCTAssertEqual(pickers().map(ObjectIdentifier.init), [ObjectIdentifier(picker)])
        // The open picker stays owned, so its buttons still work.
        let cancel = try XCTUnwrap(descendant("GitX.Clone.Cancel", in: XCTUnwrap(picker.contentView)) as? NSButton)
        cancel.performClick(nil)
        let closed = expectation(for: NSPredicate { _, _ in pickers().isEmpty && parent.attachedSheet == nil }, evaluatedWith: nil)
        try await waitForBoundedExpectations([closed])
        XCTAssertEqual(service.calls, 1, "Reopening focuses the open picker without loading catalogs again")

        controller.present(using: service) { XCTFail("Unexpected clone catalog error: \($0)") }
        let reopened = expectation(for: NSPredicate { _, _ in pickers().count == 1 && pickers().first !== picker }, evaluatedWith: nil)
        try await waitForBoundedExpectations([reopened])
        XCTAssertEqual(service.calls, 2, "A closed picker no longer blocks a new one")
    }

    func testClonePickerReuseFocusesOnlyAPickerStillOnScreen() {
        typealias Reuse = GitX.RepositoryForgeClonePickerReuse
        XCTAssertEqual(Reuse.decision(isFinished: false, isOnScreen: true, sheetParentIsOnScreen: nil), .focus)
        XCTAssertEqual(Reuse.decision(isFinished: false, isOnScreen: false, sheetParentIsOnScreen: nil), .replace)
        XCTAssertEqual(
            Reuse.decision(isFinished: false, isOnScreen: false, sheetParentIsOnScreen: true), .focus,
            "An attached picker follows its window, which may be minimized"
        )
        XCTAssertEqual(
            Reuse.decision(isFinished: false, isOnScreen: true, sheetParentIsOnScreen: false), .replace,
            "An attached picker whose window closed is stale"
        )
        XCTAssertEqual(Reuse.decision(isFinished: true, isOnScreen: true, sheetParentIsOnScreen: true), .replace)
        XCTAssertEqual(Reuse.decision(isFinished: true, isOnScreen: true, sheetParentIsOnScreen: nil), .replace)
    }

    func testClosingThePickersWindowLetsTheMenuOpenANewPicker() async throws {
        let fixture = try PullRequestAppFixture()
        let entry = try GitX.RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
        let catalog = try GitX.RepositoryForgeCloneCatalog(
            accountID: fixture.accountID, accountDisplayName: "Personal", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry]
        )
        let service = CountingCloneCatalogService(catalogs: [catalog])
        let controller = GitX.ForgeRepositoryCloneApplicationController()
        let parent = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 680, height: 550),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let replacementParent = NSWindow(
            contentRect: NSRect(x: 140, y: 140, width: 700, height: 570),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let laterParent = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 720, height: 590),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        parent.isReleasedWhenClosed = false
        replacementParent.isReleasedWhenClosed = false
        laterParent.isReleasedWhenClosed = false
        func pickers() -> [NSWindow] {
            NSApp.windows.filter { $0.title == "Clone GitHub Repository" && $0.isVisible }
        }
        defer {
            for window in pickers() {
                window.sheetParent?.endSheet(window)
                window.orderOut(nil)
            }
            laterParent.close()
            replacementParent.close()
            parent.close()
        }
        try await activateTestHost(focusing: parent)
        controller.present(using: service) { XCTFail("Unexpected clone catalog error: \($0)") }
        let presented = expectation(for: NSPredicate { _, _ in pickers().count == 1 }, evaluatedWith: nil)
        try await waitForBoundedExpectations([presented])
        let picker = try XCTUnwrap(pickers().first)
        XCTAssertTrue(picker.sheetParent === parent)

        // The repository window closes in code, as when its folder is moved or deleted.
        parent.close()
        XCTAssertNil(picker.sheetParent, "Closing the parent detaches the picker before another presentation")
        XCTAssertNil(parent.attachedSheet, "Closing the parent clears its sheet before another presentation")
        let appKitState = "picker visible=\(picker.isVisible), picker attached=\(picker.sheetParent != nil), "
            + "parent attached sheet=\(parent.attachedSheet != nil), parent visible=\(parent.isVisible)"
        print("CLONE_PICKER_PARENT_CLOSED \(appKitState)")
        let state = XCTAttachment(string: appKitState)
        state.name = "AppKit sheet state after its parent closed"
        state.lifetime = .keepAlways
        add(state)

        try await activateTestHost(focusing: replacementParent)
        controller.present(using: service) { XCTFail("Unexpected clone catalog error: \($0)") }
        let reopened = expectation(for: NSPredicate { _, _ in pickers().count == 1 && pickers().first !== picker }, evaluatedWith: nil)
        try await waitForBoundedExpectations([reopened])
        let replacement = try XCTUnwrap(pickers().first)
        XCTAssertTrue(replacement.sheetParent === replacementParent)
        XCTAssertFalse(parent.isVisible, "The closed window stays closed")
        XCTAssertFalse(picker.isVisible)
        XCTAssertEqual(service.calls, 2, "A picker whose window closed no longer blocks a new one")
        try attachScreenshot(of: replacement, named: "GitHub Clone - New Picker After Its Window Closed")

        // A window hidden without closing leaves its picker unfinished; reopening replaces it
        // instead of showing the hidden window again.
        replacementParent.orderOut(nil)
        try await activateTestHost(focusing: laterParent)
        controller.present(using: service) { XCTFail("Unexpected clone catalog error: \($0)") }
        let replacedAgain = expectation(for: NSPredicate { _, _ in
            pickers().count == 1 && pickers().first !== replacement && pickers().first?.sheetParent === laterParent
        }, evaluatedWith: nil)
        try await waitForBoundedExpectations([replacedAgain])
        XCTAssertFalse(replacementParent.isVisible, "The hidden window stays hidden")
        XCTAssertNil(replacementParent.attachedSheet, "The stale picker is detached from its hidden window")
        XCTAssertEqual(service.calls, 3)
    }

    @MainActor
    func testPartialPatchCopyWarningUsesDismissibleMessageSheet() throws {
        let result = CommitPatchCopyResult(patches: ["first", nil, "last"])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        let controller = PBGitWindowController(window: window)
        window.makeKeyAndOrderFront(nil)
        try controller.showMessageSheet(XCTUnwrap(result.warningMessage), infoText: result.warningInfo)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.attachedSheet?.isVisible == true
        }, object: nil)
        wait(for: [ready], timeout: 5)
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.contentView?.displayIfNeeded()
        window.endSheet(sheet)
        window.close()
    }

    @MainActor
    func testFrozenLeaseRetryAlertShowsSourceDestinationAndProtection() {
        let alert = RepositoryPushConfirmationPresenter.retryAlert(branch: "feature/rewrite", remote: "origin", destinationRef: "refs/heads/review/rewrite",
                                                                   sourceOID: "7b1c2a9a638c04110f0ec4fcb4de55a3c7901728", fetchedOID: "b2ee9100ca63e8c1a65766cb5dbf5ec33041a9bf")
        XCTAssertEqual(alert.messageText, "Replace remote branch 'review/rewrite'?")
        XCTAssertTrue(alert.informativeText.contains("local branch 'feature/rewrite'"))
        XCTAssertFalse(alert.showsSuppressionButton)
        XCTAssertEqual(alert.buttons.map(\.title), ["Push with Lease", "Cancel"])
        XCTAssertEqual(alert.buttons.first?.accessibilityIdentifier(), "GitX.Push.RetryWithLease")
        XCTAssertTrue(alert.informativeText.contains("newer remote work"))
        alert.layout()
        alert.window.makeKeyAndOrderFront(nil)
        alert.window.contentView?.displayIfNeeded()
        alert.window.close()
    }

    func testPushAndDeepLinkPresentersKeepDiagnosticScreenshots() throws {
        let checkbox = RepositoryPushConfirmationPresenter.createPullRequestButton(
            initiallySelected: true
        )
        let pushAlert = RepositoryPushConfirmationPresenter.alert(
            description: "Push branch 'feature/milestone-2' to default remote",
            accessoryView: checkbox
        )
        XCTAssertEqual(checkbox.state, .on)
        XCTAssertEqual(checkbox.accessibilityIdentifier(), "GitX.Push.CreatePullRequest")
        try attachScreenshot(
            of: pushAlert.window,
            named: "Milestone 2 Push confirmation and Create Pull Request checkbox"
        )

        let chooser = ForgeDeepLinkAlertFactory.checkoutChooser(candidates: [
            (title: "GitX — primary checkout", identifier: "checkout-1"),
            (title: "GitX — review checkout", identifier: "checkout-2"),
        ])
        XCTAssertEqual(chooser.popup.numberOfItems, 2)
        try attachScreenshot(
            of: chooser.alert.window,
            named: "Milestone 2 x-gitx checkout chooser"
        )

        let missing = ForgeDeepLinkAlertFactory.missingObject(
            actions: ForgeDeepLinkMissingObjectAction.allCases
        )
        try attachScreenshot(
            of: missing.window,
            named: "Milestone 2 x-gitx missing object error"
        )

        let invalid = ForgeDeepLinkAlertFactory.error(ForgeDeepLinkError.invalidURL)
        try attachScreenshot(
            of: invalid.window,
            named: "Milestone 2 x-gitx malformed link error"
        )
    }

    func testMissingObjectPresenterPreservesSuppliedActionOrderAndAccessibility() {
        let reversed = ForgeDeepLinkAlertFactory.missingObject(actions: [.openInBrowser, .fetch])
        XCTAssertEqual(reversed.buttons.map(\.title), ["Open in Browser", "Fetch", "Cancel"])
        XCTAssertEqual(reversed.buttons[0].accessibilityIdentifier(), "GitX.DeepLink.OpenInBrowser")
        XCTAssertEqual(reversed.buttons[1].accessibilityIdentifier(), "GitX.DeepLink.Fetch")

        let browserOnly = ForgeDeepLinkAlertFactory.missingObject(actions: [.openInBrowser])
        XCTAssertEqual(browserOnly.buttons.map(\.title), ["Open in Browser", "Cancel"])
        XCTAssertEqual(browserOnly.buttons[0].accessibilityIdentifier(), "GitX.DeepLink.OpenInBrowser")
    }

    func testReviewReanchorsUsingExactBlobForRangeLikePath() async throws {
        let fixture = try PullRequestAppFixture()
        let context = try ForgeReviewContext(
            repository: fixture.repository,
            pullRequest: ForgeItemNumber(42),
            displayedHead: fixture.baseCommit,
            path: ForgeFilePath("New..swift"),
            lines: ["let value = 1"],
            isTruncated: false
        )
        let runner = ScriptedPullRequestGitRunner(responses: [
            ["-c", "core.precomposeUnicode=false", "cat-file", "blob", "\(fixture.headCommit.value):New..swift"]: "// Header\nlet value = 1\n",
        ])
        let service = RepositoryPullRequestLocalReviewService(runner: runner, workingDirectory: nil)
        let candidates = try await service.reanchorCandidates(for: context, currentHead: fixture.headCommit)
        XCTAssertEqual(candidates.map(\.anchor.line), [2])
    }

    func testLocalPreparationUsesExactTrackingRemoteBaseObjectsTemplatesAndCommitOrder() async throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "upstream",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let templatePath = ".github/PULL_REQUEST_TEMPLATE/New..md"
        let runner = ScriptedPullRequestGitRunner(responses: [
            ["for-each-ref", "--format=%(upstream:short)", "refs/heads/feature/native"]: "fork/feature/native\n",
            ["remote", "get-url", "--push", "--all", "fork"]: "git@github.com:contributor/repo.git\n",
            ["rev-parse", "--verify", "refs/remotes/fork/feature/native"]: fixture.headCommit.value,
            ["rev-parse", "--verify", "refs/remotes/upstream/main"]: fixture.baseCommit.value,
            ["ls-tree", "-r", "--name-only", fixture.baseCommit.value, "--"]: "\(templatePath)\nREADME.md\n",
            ["-c", "core.precomposeUnicode=false", "cat-file", "blob", "\(fixture.baseCommit.value):\(templatePath)"]: "## Summary\n",
            [
                "log", "--reverse", "--format=%H%x00%s%x00%b%x00",
                "\(fixture.baseCommit.value)..\(fixture.headCommit.value)",
            ]: "\(fixture.headCommit.value)\0Native preparation\0Uses local Git objects\0",
        ])
        let source = RepositoryPullRequestLocalPreparationSource(runner: runner)

        let preparation = try await source.preparation(
            accountID: fixture.accountID,
            binding: binding,
            localBranch: ForgeRefName("feature/native"),
            localHead: fixture.headCommit,
            defaultBranch: ForgeRefName("main")
        )

        XCTAssertEqual(preparation.repository, fixture.repository)
        XCTAssertEqual(preparation.base.commit, fixture.baseCommit)
        XCTAssertEqual(preparation.head.repository.owner, "contributor")
        XCTAssertTrue(preparation.branchAlreadyPushed)
        XCTAssertEqual(preparation.templates.map(\.path), try [ForgeFilePath(templatePath)])
        XCTAssertEqual(preparation.commitsOldestFirst.map(\.subject), ["Native preparation"])
        XCTAssertEqual(try preparation.initialForms().forms.first?.bodyMarkdown, "## Summary\n")
    }

    func testLocalPreparationPrefersBranchPushRemoteThenDefaultPushRemote() async throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "upstream",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let branchPushRunner = ScriptedPullRequestGitRunner(responses: [
            ["for-each-ref", "--format=%(upstream:short)", "refs/heads/feature/native"]: "tracking/feature/native\n",
            ["config", "--get", "branch.feature/native.pushRemote"]: "branch-push\n",
            ["config", "--get", "remote.pushDefault"]: "default-push\n",
            ["remote", "get-url", "--push", "--all", "branch-push"]: "git@github.com:branch-contributor/repo.git\n",
            ["rev-parse", "--verify", "refs/remotes/upstream/main"]: fixture.baseCommit.value,
        ])
        let branchPreparation = try await RepositoryPullRequestLocalPreparationSource(
            runner: branchPushRunner
        ).preparation(
            accountID: fixture.accountID,
            binding: binding,
            localBranch: ForgeRefName("feature/native"),
            localHead: fixture.headCommit,
            defaultBranch: ForgeRefName("main")
        )
        XCTAssertEqual(branchPreparation.head.repository.owner, "branch-contributor")

        let defaultPushRunner = ScriptedPullRequestGitRunner(responses: [
            ["for-each-ref", "--format=%(upstream:short)", "refs/heads/feature/native"]: "tracking/feature/native\n",
            ["config", "--get", "remote.pushDefault"]: "default-push\n",
            ["remote", "get-url", "--push", "--all", "default-push"]: "git@github.com:default-contributor/repo.git\n",
            ["rev-parse", "--verify", "refs/remotes/upstream/main"]: fixture.baseCommit.value,
        ])
        let defaultPreparation = try await RepositoryPullRequestLocalPreparationSource(
            runner: defaultPushRunner
        ).preparation(
            accountID: fixture.accountID,
            binding: binding,
            localBranch: ForgeRefName("feature/native"),
            localHead: fixture.headCommit,
            defaultBranch: ForgeRefName("main")
        )
        XCTAssertEqual(defaultPreparation.head.repository.owner, "default-contributor")
    }

    func testLocalPreparationRejectsDivergentAndDifferentForgePushTargets() async throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "upstream",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let divergentRunner = ScriptedPullRequestGitRunner(responses: [
            ["for-each-ref", "--format=%(upstream:short)", "refs/heads/feature/native"]: "fork/feature/native\n",
            ["remote", "get-url", "--push", "--all", "fork"]:
                "git@github.com:contributor/repo.git\ngit@github.com:other/repo.git\n",
        ])
        do {
            _ = try await RepositoryPullRequestLocalPreparationSource(runner: divergentRunner).preparation(
                accountID: fixture.accountID,
                binding: binding,
                localBranch: ForgeRefName("feature/native"),
                localHead: fixture.headCommit,
                defaultBranch: ForgeRefName("main")
            )
            XCTFail("Divergent push targets must fail closed")
        } catch {
            XCTAssertEqual(error as? ForgePullRequestWorkflowError, .invalidRemoteURL)
        }

        let differentForgeRunner = ScriptedPullRequestGitRunner(responses: [
            ["for-each-ref", "--format=%(upstream:short)", "refs/heads/feature/native"]: "fork/feature/native\n",
            ["remote", "get-url", "--push", "--all", "fork"]: "https://gitlab.com/contributor/repo.git\n",
        ])
        do {
            _ = try await RepositoryPullRequestLocalPreparationSource(runner: differentForgeRunner).preparation(
                accountID: fixture.accountID,
                binding: binding,
                localBranch: ForgeRefName("feature/native"),
                localHead: fixture.headCommit,
                defaultBranch: ForgeRefName("main")
            )
            XCTFail("A different Forge push target must fail closed")
        } catch {
            XCTAssertEqual(error as? ForgePullRequestWorkflowError, .mismatchedForge)
        }
    }

    func testCancellingLocalPreparationStopsAfterTheCurrentGitCommand() async throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "upstream",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let runner = BlockingPullRequestGitRunner()
        let source = RepositoryPullRequestLocalPreparationSource(runner: runner)
        let accountID = fixture.accountID
        let localHead = fixture.headCommit
        let task = Task.detached {
            try await source.preparation(
                accountID: accountID,
                binding: binding,
                localBranch: ForgeRefName("feature/native"),
                localHead: localHead,
                defaultBranch: ForgeRefName("main")
            )
        }
        defer {
            task.cancel()
            runner.releaseFirstCommand()
        }

        guard runner.waitUntilFirstCommandStarts(timeout: 2) else {
            task.cancel()
            runner.releaseFirstCommand()
            _ = try? await task.value
            XCTFail("Local Git preparation did not enter the controlled command")
            return
        }
        task.cancel()
        runner.releaseFirstCommand()
        do {
            _ = try await task.value
            XCTFail("Cancellation must stop local Git preparation")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertEqual(runner.commands, [[
            "for-each-ref", "--format=%(upstream:short)", "refs/heads/feature/native",
        ]])
    }

    func testCancelledOwnershipCancelsATaskInstalledAfterCancellation() async throws {
        let ownership = RepositoryPullRequestPreparationTaskOwnership()
        let cancellation = PullRequestPreparationCancellationProbe()
        let task = Task.detached { () throws -> RepositoryPullRequestCreationPreparation in
            try await cancellation.wait()
            throw CancellationError()
        }
        let cancellationProbeStarted = await cancellation.waitUntilStarted()
        XCTAssertTrue(cancellationProbeStarted)

        ownership.cancel()
        ownership.install(task)
        let cancellationWasObserved = await cancellation.waitForCancellation()
        XCTAssertTrue(cancellationWasObserved, "Installing into cancelled ownership must cancel immediately")
        if !cancellationWasObserved {
            await cancellation.releaseForCleanup()
        }
        do {
            _ = try await task.value
            XCTFail("A task installed after parent cancellation must be cancelled immediately")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testPreCancelledLocalPreparationDoesNotStartAGitCommand() async throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "upstream",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let runner = BlockingPullRequestGitRunner()
        let source = RepositoryPullRequestLocalPreparationSource(runner: runner)
        let accountID = fixture.accountID
        let localHead = fixture.headCommit
        let gate = PullRequestPreparationGate()
        let task = Task.detached {
            await gate.wait()
            return try await source.preparation(
                accountID: accountID,
                binding: binding,
                localBranch: ForgeRefName("feature/native"),
                localHead: localHead,
                defaultBranch: ForgeRefName("main")
            )
        }

        task.cancel()
        runner.releaseFirstCommand()
        await gate.open()
        do {
            _ = try await task.value
            XCTFail("Pre-cancelled preparation must fail before launching Git")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testCancelledLateProviderResultDoesNotProducePreparationCache() async throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "upstream",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let key = try XCTUnwrap(RepositoryPullRequestPreparationCacheKey(
            binding: binding,
            branch: fixture.head.name,
            localHead: fixture.head.commit,
            effectiveRemoteName: "fork",
            effectiveRemoteRepository: fixture.head.repository
        ))
        let providerGate = IgnoringCancellationGate<RepositoryPullRequestCreationPreparation>()
        let drafts = CountingPullRequestDraftStore()
        let task = Task.detached {
            try await RepositoryPullRequestPreparationCacheLoader().load(
                key: key,
                service: GatedPreparationMutationService(gate: providerGate),
                drafts: drafts,
                expiresAfter: 60,
                now: { Date(timeIntervalSince1970: 100) }
            )
        }

        await providerGate.awaitStarted()
        task.cancel()
        try await providerGate.release(fixture.preparation())
        do {
            _ = try await task.value
            XCTFail("A late provider result must not produce a cache")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        let draftLoadCount = await drafts.loadCount
        XCTAssertEqual(draftLoadCount, 0)
    }

    func testCancelledLateDraftResultDoesNotProducePreparationCache() async throws {
        let fixture = try PullRequestAppFixture()
        let binding = try ForgeRepositoryBinding(
            localRemoteName: "upstream",
            primaryRepository: fixture.repository,
            preferredAccount: fixture.accountID
        )
        let key = try XCTUnwrap(RepositoryPullRequestPreparationCacheKey(
            binding: binding,
            branch: fixture.head.name,
            localHead: fixture.head.commit,
            effectiveRemoteName: "fork",
            effectiveRemoteRepository: fixture.head.repository
        ))
        let draftGate = IgnoringCancellationGate<ForgeDraft?>()
        let task = Task.detached {
            try await RepositoryPullRequestPreparationCacheLoader().load(
                key: key,
                service: ImmediatePreparationMutationService(preparation: fixture.preparation()),
                drafts: GatedPullRequestDraftStore(gate: draftGate),
                expiresAfter: 60,
                now: { Date(timeIntervalSince1970: 100) }
            )
        }

        await draftGate.awaitStarted()
        task.cancel()
        await draftGate.release(nil)
        do {
            _ = try await task.value
            XCTFail("A late draft result must not produce a cache")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testSQLitePullRequestDraftStorePersistsAndDeletesExactIdentity() async throws {
        let fixture = try PullRequestAppFixture()
        let root = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try ForgeSQLiteStore(configuration: ForgeSQLiteConfiguration(
            databaseURL: root.appendingPathComponent("Forge.sqlite3"),
            recoveryDirectoryURL: root.appendingPathComponent("Recovery", isDirectory: true)
        ))
        let store = ForgeSQLitePullRequestDraftStore(database: database)
        let identity = try ForgeDraftIdentity(
            accountID: fixture.accountID,
            destination: .createPullRequest(
                repository: fixture.repository,
                base: ForgeRefName("main"),
                head: ForgeRefName("feature/native")
            )
        )
        let savedAt = Date(timeIntervalSince1970: 100)
        try await store.save(
            identity: identity,
            content: ForgeDraftContent(title: "Durable title", body: "Durable body"),
            at: savedAt
        )

        let loadedValue = try await store.load(identity: identity)
        let loaded = try XCTUnwrap(loadedValue)
        XCTAssertEqual(loaded.identity, identity)
        XCTAssertEqual(loaded.content.title, "Durable title")
        XCTAssertEqual(loaded.content.body, "Durable body")

        try await store.delete(identity: identity)
        let deleted = try await store.load(identity: identity)
        XCTAssertNil(deleted)
    }

    func testMutationCooldownIsScopedToExactCredentialAndExpires() async throws {
        let fixture = try PullRequestAppFixture()
        let state = ForgeGitHubMutationStateStore()
        let reference = try ForgeCredentialReference(
            accountID: fixture.accountID,
            credentialID: ForgeCredentialID("credential-a"),
            generation: ForgeCredentialGeneration(1)
        )
        let other = try ForgeCredentialReference(
            accountID: fixture.accountID,
            credentialID: ForgeCredentialID("credential-b"),
            generation: ForgeCredentialGeneration(1)
        )
        let now = Date(timeIntervalSince1970: 1000)
        let deadline = now.addingTimeInterval(120)
        await state.record(
            response: GitHubResponseMetadata(
                statusCode: 429,
                rateLimit: GitHubRateLimitParser.parse(
                    statusCode: 429,
                    headers: ["retry-after": "120"],
                    receivedAt: now
                )
            ),
            credential: reference,
            now: now
        )

        let exactEnvironment = await state.environment(for: reference, now: now)
        let otherEnvironment = await state.environment(for: other, now: now)
        let expiredEnvironment = await state.environment(for: reference, now: deadline)
        XCTAssertEqual(exactEnvironment, .rateLimited(until: deadline))
        XCTAssertEqual(otherEnvironment, .available)
        XCTAssertEqual(expiredEnvironment, .available)
    }

    func testNormalNativeSubmissionConfirmsOnlyTheExactUnverifiedWriteAttempt() throws {
        let fixture = try PullRequestAppFixture()
        let credential = try ForgeCredentialReference(
            accountID: fixture.accountID,
            credentialID: ForgeCredentialID("fine-grained"),
            generation: ForgeCredentialGeneration(1)
        )
        let key = ForgeCapabilityKey(
            credential: credential,
            repository: fixture.repository,
            operation: .createPullRequest
        )
        let account = try ForgeAccount(
            id: fixture.accountID,
            login: "octocat",
            currentCredential: ForgeCredentialMetadata(
                reference: credential,
                source: .fineGrainedPersonalAccessToken
            )
        )
        let permissionEvidence = try ForgePermissionEvidence(
            credential: credential,
            repository: fixture.repository,
            freshness: .current,
            grants: ForgeRepositoryPermission.allCases.map {
                ForgePermissionGrant(permission: $0, authority: .unknown)
            }
        )
        let accessEvidence = ForgeRepositoryAccessEvidence(
            credential: credential,
            repository: fixture.repository,
            freshness: .current,
            status: .granted,
            role: .known(.write)
        )
        let capability = ForgeCapabilityEvaluator.capability(
            account: account,
            repository: fixture.repository,
            operation: .createPullRequest,
            operationSupported: true,
            credentialAvailability: .available,
            now: Date(timeIntervalSince1970: 1),
            permissionEvidence: permissionEvidence,
            accessEvidence: accessEvidence,
            promotions: ForgeCapabilityPromotionLedger()
        )
        guard case let .unverifiedWrite(attempt) = capability else {
            return XCTFail("Expected an evaluator-issued Unverified Write")
        }

        XCTAssertThrowsError(try ForgeGitHubPullRequestDependencyProvider.authorization(
            key: key,
            capability: capability,
            operationWasConfirmed: false
        )) {
            XCTAssertEqual(
                $0 as? ForgeGitHubPullRequestCompositionError,
                .explicitConfirmationRequired(.createPullRequest)
            )
        }

        let authorization = try ForgeGitHubPullRequestDependencyProvider.authorization(
            key: key,
            capability: capability,
            operationWasConfirmed: true
        )
        XCTAssertEqual(authorization.key, key)
        XCTAssertEqual(authorization.explicitConfirmation?.attempt, attempt)
        let otherKey = ForgeCapabilityKey(
            credential: credential,
            repository: fixture.repository,
            operation: .editPullRequest
        )
        XCTAssertThrowsError(try GitHubMutationAuthorization(
            key: otherKey,
            capability: capability,
            explicitConfirmation: authorization.explicitConfirmation
        ))
    }

    func testClassicScopeMappingMatchesTheGitHubAdapterForEveryPermissionScopeAndVisibility() throws {
        let fixture = try PullRequestAppFixture()
        let credential = try ForgeCredentialReference(
            accountID: fixture.accountID,
            credentialID: ForgeCredentialID("classic"),
            generation: ForgeCredentialGeneration(1)
        )
        let scopeSets: [Set<String>] = [[], ["repo"], ["RePo"], ["public_repo"], ["PUBLIC_REPO"], ["repo:status"], ["read:org"], ["public_repo", "repo:status"]]
        for scopes in scopeSets {
            for isPublic in [false, true] {
                for source in [ForgeCredentialSource.classicPersonalAccessToken, .commandLineBroker] {
                    let authority: GitHubCredentialAuthority = source == .classicPersonalAccessToken
                        ? .classicPersonalAccessToken(credential: credential, repository: fixture.repository, scopes: scopes, repositoryIsPublic: isPublic)
                        : .commandLineBroker(credential: credential, repository: fixture.repository, scopes: scopes, repositoryIsPublic: isPublic)
                    let evidence = try GitHubCapabilityMapper.permissionEvidence(
                        credentialMetadata: ForgeCredentialMetadata(reference: credential, source: source),
                        repository: fixture.repository,
                        authority: authority
                    )
                    for permission in ForgeRepositoryPermission.allCases {
                        XCTAssertEqual(
                            GitHubCapabilityMapper.classicAuthority(permission: permission, scopes: scopes, repositoryIsPublic: isPublic),
                            evidence.authority(for: permission),
                            "\(source) \(scopes.sorted()) public=\(isPublic) \(permission)"
                        )
                    }
                }
            }
        }
    }

    func testClassicScopeMappingUsesKnownScopeAndRepositoryVisibilityWithoutGuessing() {
        XCTAssertEqual(
            GitHubCapabilityMapper.classicAuthority(
                permission: .pullRequests,
                scopes: ["repo"],
                repositoryIsPublic: false
            ),
            .known(.write)
        )
        XCTAssertEqual(
            GitHubCapabilityMapper.classicAuthority(
                permission: .contents,
                scopes: ["public_repo"],
                repositoryIsPublic: true
            ),
            .known(.write)
        )
        XCTAssertEqual(
            GitHubCapabilityMapper.classicAuthority(
                permission: .contents,
                scopes: ["public_repo"],
                repositoryIsPublic: false
            ),
            .unknown
        )
        XCTAssertEqual(
            GitHubCapabilityMapper.classicAuthority(
                permission: .pullRequests,
                scopes: [],
                repositoryIsPublic: true
            ),
            .known(.read)
        )
    }

    private func descendant(_ identifier: String, in view: NSView) -> NSView? {
        if view.accessibilityIdentifier() == identifier {
            return view
        }
        for child in view.subviews {
            if let match = descendant(identifier, in: child) {
                return match
            }
        }
        return nil
    }
}

private nonisolated struct FailingCloneRunner: GitX.RepositoryPullRequestGitCommandRunning {
    func run(_: [String]) throws -> String {
        throw GitX.RepositoryForgeProcessError.commandFailed(exitCode: 128)
    }
}

// swift6-safety-justification: the only mutable command log is serialized by `lock`, and tests read it after calls return.
private final class RecordingPullRequestGitRunner: RepositoryPullRequestGitCommandRunning, GitX.RepositoryPullRequestGitCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let head: String
    private let status: String
    private let activeOperation: String?
    private let failsFetch: Bool
    private(set) var commands: [[String]] = []

    init(
        head: String,
        status: String = "",
        activeOperation: String? = nil,
        failsFetch: Bool = false
    ) {
        self.head = head
        self.status = status
        self.activeOperation = activeOperation
        self.failsFetch = failsFetch
    }

    func run(_ arguments: [String]) throws -> String {
        lock.lock()
        commands.append(arguments)
        lock.unlock()
        if arguments == ["status", "--porcelain=v2", "--untracked-files=normal"] {
            return status
        }
        if arguments.first == "fetch", failsFetch {
            throw RecordingError.fetchFailed
        }
        if arguments.starts(with: ["rev-parse", "--verify", "--quiet"]), arguments.last == activeOperation {
            return head
        }
        if arguments.starts(with: ["rev-parse", "--verify", "--quiet"]) {
            throw RecordingError.missingReference
        }
        if arguments.count == 3,
           Array(arguments.prefix(2)) == ["rev-parse", "--verify"],
           arguments[2].hasPrefix("refs/remotes/")
        {
            return head
        }
        return ""
    }

    private enum RecordingError: Error { case missingReference, fetchFailed }
}

private actor PullRequestPreparationGate {
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private actor PullRequestPreparationCancellationProbe {
    private var started = false
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Error>?

    func wait() async throws {
        try await withTaskCancellationHandler {
            let _: Void = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                started = true
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    self.continuation = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func waitUntilStarted() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !started {
            guard clock.now < deadline else {
                releaseForCleanup()
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func waitForCancellation() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !cancelled {
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func releaseForCleanup() {
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }

    private func cancel() {
        guard !cancelled else { return }
        cancelled = true
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}

actor IgnoringCancellationGate<Value: Sendable> {
    private enum ReleaseState {
        case pending
        case released(Value)
    }

    private var isStarted = false
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var resultContinuation: CheckedContinuation<Value, Never>?
    private var releaseState = ReleaseState.pending

    func awaitStarted() async {
        guard !isStarted else { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func wait() async -> Value {
        isStarted = true
        startedContinuation?.resume()
        startedContinuation = nil
        if case let .released(value) = releaseState {
            return value
        }
        return await withCheckedContinuation { resultContinuation = $0 }
    }

    func release(_ value: Value) {
        if let resultContinuation {
            self.resultContinuation = nil
            resultContinuation.resume(returning: value)
        } else {
            releaseState = .released(value)
        }
    }
}

private actor CapabilityOnlyMutationService: RepositoryPullRequestMutationServing {
    struct Request: Equatable, Sendable {
        let accountID: ForgeAccountID
        let repository: ForgeRepositoryIdentity
        let operations: Set<ForgeOperation>
    }

    let capability: ForgeOperationCapability
    private(set) var requests: [Request] = []

    init(capability: ForgeOperationCapability) {
        self.capability = capability
    }

    func capabilities(
        accountID: ForgeAccountID,
        repository: ForgeRepositoryIdentity,
        operations: Set<ForgeOperation>
    ) async throws -> [ForgeOperation: ForgeOperationCapability] {
        requests.append(Request(
            accountID: accountID,
            repository: repository,
            operations: operations
        ))
        return Dictionary(uniqueKeysWithValues: operations.map { ($0, capability) })
    }

    func prepareCreation(
        repository _: ForgeRepositoryIdentity,
        localBranch _: ForgeRefName,
        localHead _: ForgeCommitID
    ) async throws -> RepositoryPullRequestCreationPreparation {
        throw CapabilityOnlyError.unexpectedPreparation
    }

    func createPullRequest(
        accountID _: ForgeAccountID,
        form _: ForgePullRequestCreationForm
    ) async throws -> RepositoryPullRequestCreationOutcome {
        throw CapabilityOnlyError.unexpectedMutation
    }

    func editPullRequest(
        accountID _: ForgeAccountID,
        edit _: ForgePullRequestEdit
    ) async throws -> RepositoryPullRequestEditOutcome {
        throw CapabilityOnlyError.unexpectedMutation
    }

    func syncFork(
        accountID _: ForgeAccountID,
        plan _: ForgeSyncForkPlan,
        onAdmission _: @Sendable () -> Void
    ) async throws -> RepositorySyncForkOutcome {
        throw CapabilityOnlyError.unexpectedMutation
    }

    private enum CapabilityOnlyError: Error {
        case unexpectedPreparation
        case unexpectedMutation
    }
}

private struct GatedPreparationMutationService: RepositoryPullRequestMutationServing {
    let gate: IgnoringCancellationGate<RepositoryPullRequestCreationPreparation>

    func capabilities(
        accountID _: ForgeAccountID,
        repository _: ForgeRepositoryIdentity,
        operations: Set<ForgeOperation>
    ) async throws -> [ForgeOperation: ForgeOperationCapability] {
        Dictionary(uniqueKeysWithValues: operations.map { ($0, .verified(.knownAuthority)) })
    }

    func prepareCreation(
        repository _: ForgeRepositoryIdentity,
        localBranch _: ForgeRefName,
        localHead _: ForgeCommitID
    ) async throws -> RepositoryPullRequestCreationPreparation {
        await gate.wait()
    }

    func createPullRequest(
        accountID _: ForgeAccountID,
        form _: ForgePullRequestCreationForm
    ) async throws -> RepositoryPullRequestCreationOutcome {
        throw GatedError.unexpectedCall
    }

    func editPullRequest(
        accountID _: ForgeAccountID,
        edit _: ForgePullRequestEdit
    ) async throws -> RepositoryPullRequestEditOutcome {
        throw GatedError.unexpectedCall
    }

    func syncFork(
        accountID _: ForgeAccountID,
        plan _: ForgeSyncForkPlan,
        onAdmission _: @Sendable () -> Void
    ) async throws -> RepositorySyncForkOutcome {
        throw GatedError.unexpectedCall
    }

    private enum GatedError: Error { case unexpectedCall }
}

private struct ImmediatePreparationMutationService: RepositoryPullRequestMutationServing {
    let preparation: RepositoryPullRequestCreationPreparation

    func capabilities(
        accountID _: ForgeAccountID,
        repository _: ForgeRepositoryIdentity,
        operations: Set<ForgeOperation>
    ) async throws -> [ForgeOperation: ForgeOperationCapability] {
        Dictionary(uniqueKeysWithValues: operations.map { ($0, .verified(.knownAuthority)) })
    }

    func prepareCreation(
        repository _: ForgeRepositoryIdentity,
        localBranch _: ForgeRefName,
        localHead _: ForgeCommitID
    ) async throws -> RepositoryPullRequestCreationPreparation {
        preparation
    }

    func createPullRequest(
        accountID _: ForgeAccountID,
        form _: ForgePullRequestCreationForm
    ) async throws -> RepositoryPullRequestCreationOutcome {
        throw ImmediateError.unexpectedCall
    }

    func editPullRequest(
        accountID _: ForgeAccountID,
        edit _: ForgePullRequestEdit
    ) async throws -> RepositoryPullRequestEditOutcome {
        throw ImmediateError.unexpectedCall
    }

    func syncFork(
        accountID _: ForgeAccountID,
        plan _: ForgeSyncForkPlan,
        onAdmission _: @Sendable () -> Void
    ) async throws -> RepositorySyncForkOutcome {
        throw ImmediateError.unexpectedCall
    }

    private enum ImmediateError: Error { case unexpectedCall }
}

private struct FailingPreparationMutationService: RepositoryPullRequestMutationServing {
    func capabilities(
        accountID _: ForgeAccountID,
        repository _: ForgeRepositoryIdentity,
        operations: Set<ForgeOperation>
    ) async throws -> [ForgeOperation: ForgeOperationCapability] {
        Dictionary(uniqueKeysWithValues: operations.map {
            ($0, .unavailable(.knownOperationRestriction))
        })
    }

    func prepareCreation(
        repository _: ForgeRepositoryIdentity,
        localBranch _: ForgeRefName,
        localHead _: ForgeCommitID
    ) async throws -> RepositoryPullRequestCreationPreparation {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func createPullRequest(
        accountID _: ForgeAccountID,
        form _: ForgePullRequestCreationForm
    ) async throws -> RepositoryPullRequestCreationOutcome {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func editPullRequest(
        accountID _: ForgeAccountID,
        edit _: ForgePullRequestEdit
    ) async throws -> RepositoryPullRequestEditOutcome {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func syncFork(
        accountID _: ForgeAccountID,
        plan _: ForgeSyncForkPlan,
        onAdmission _: @Sendable () -> Void
    ) async throws -> RepositorySyncForkOutcome {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }
}

private actor CountingPullRequestDraftStore: RepositoryPullRequestDraftPersisting {
    private(set) var loadCount = 0

    func load(identity _: ForgeDraftIdentity) async throws -> ForgeDraft? {
        loadCount += 1
        return nil
    }

    func save(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date) async throws {}
    func saveSnapshot(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date) async throws -> ForgeDraft? {
        nil
    }

    func saveSnapshot(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date, matching _: ForgeDraft?) async throws -> ForgeDraft? {
        nil
    }

    func delete(identity _: ForgeDraftIdentity, matching _: ForgeDraft) async throws -> Bool {
        false
    }

    func delete(identity _: ForgeDraftIdentity) async throws {}
}

private struct GatedPullRequestDraftStore: RepositoryPullRequestDraftPersisting {
    let gate: IgnoringCancellationGate<ForgeDraft?>

    func load(identity _: ForgeDraftIdentity) async throws -> ForgeDraft? {
        await gate.wait()
    }

    func save(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date) async throws {}
    func saveSnapshot(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date) async throws -> ForgeDraft? {
        nil
    }

    func saveSnapshot(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date, matching _: ForgeDraft?) async throws -> ForgeDraft? {
        nil
    }

    func delete(identity _: ForgeDraftIdentity, matching _: ForgeDraft) async throws -> Bool {
        false
    }

    func delete(identity _: ForgeDraftIdentity) async throws {}
}

@MainActor
private final class PullRequestBindingBox {
    var binding: ForgeRepositoryBinding?
}

@MainActor
private final class RecordingRepositoryRemoteActions: RepositoryRemoteActionCoordinating {
    struct Invocation {
        let branch: PBGitRef?
        let remote: PBGitRef?
        let requiresConfirmation: Bool
        let option: RepositoryPullRequestPushOption?
        let offer: RepositoryPullRequestPushOffer?
        let suppressesPostPushBrowserSuggestion: Bool
    }

    private(set) var invocations: [Invocation] = []
    private let events: [RepositoryPushEvent]

    init(events: [RepositoryPushEvent]) {
        self.events = events
    }

    func performPush(
        branch: PBGitRef?,
        remote: PBGitRef?,
        requiresConfirmation: Bool,
        pullRequestOption: RepositoryPullRequestPushOption?,
        pullRequestOffer: RepositoryPullRequestPushOffer?,
        suppressesPostPushBrowserSuggestion: Bool,
        completion: ((RepositoryPushEvent) -> Void)?
    ) {
        invocations.append(Invocation(
            branch: branch,
            remote: remote,
            requiresConfirmation: requiresConfirmation,
            option: pullRequestOption,
            offer: pullRequestOffer,
            suppressesPostPushBrowserSuggestion: suppressesPostPushBrowserSuggestion
        ))
        events.forEach { completion?($0) }
    }
}

private final nonisolated class CountingCloneCatalogService: GitX.RepositoryForgeCloneCatalogServing {
    private let catalogs: [GitX.RepositoryForgeCloneCatalog]
    private let count = Mutex(0)

    init(catalogs: [GitX.RepositoryForgeCloneCatalog]) {
        self.catalogs = catalogs
    }

    var calls: Int {
        count.withLock { $0 }
    }

    func cloneCatalogs() async throws -> [GitX.RepositoryForgeCloneCatalog] {
        count.withLock { $0 += 1 }
        return catalogs
    }
}

private nonisolated struct CloneCatalogPresentationFixture: RepositoryForgeCloneCatalogServing {
    let result: Result<[RepositoryForgeCloneCatalog], any Error>

    func cloneCatalogs() async throws -> [RepositoryForgeCloneCatalog] {
        try result.get()
    }
}

@MainActor
final class LocalPullRequestRepositoryFixture {
    let directory: URL
    let repository: PBGitRepository

    init(remoteURL: String, inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment) throws {
        directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitX-PullRequest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try Self.runGit(["init", "--quiet", "--initial-branch=main"], in: directory, inheritedEnvironment: inheritedEnvironment)
            try Self.runGit(["config", "user.name", "GitX Tests"], in: directory, inheritedEnvironment: inheritedEnvironment)
            try Self.runGit(["config", "user.email", "gitx-tests@example.invalid"], in: directory, inheritedEnvironment: inheritedEnvironment)
            try "fixture\n".write(
                to: directory.appendingPathComponent("tracked.txt"),
                atomically: true,
                encoding: .utf8
            )
            try Self.runGit(["add", "tracked.txt"], in: directory, inheritedEnvironment: inheritedEnvironment)
            try Self.runGit(["commit", "--quiet", "-m", "Fixture"], in: directory, inheritedEnvironment: inheritedEnvironment)
            try Self.runGit(["remote", "add", "origin", remoteURL], in: directory, inheritedEnvironment: inheritedEnvironment)
            repository = try GitXTestGitRepository(url: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func cleanup() {
        repository.revisionList?.cleanup()
        try? FileManager.default.removeItem(at: directory)
    }

    private static func runGit(_ arguments: [String], in directory: URL, inheritedEnvironment: [String: String]) throws {
        try GitXTestGitFixture.run(arguments, in: directory, inheritedEnvironment: inheritedEnvironment)
    }
}

// swift6-safety-justification: immutable responses are safe for concurrent reads.
private final class ScriptedPullRequestGitRunner: RepositoryPullRequestGitCommandRunning, @unchecked Sendable {
    private let responses: [[String]: String]

    init(responses: [[String]: String]) {
        self.responses = responses
    }

    func run(_ arguments: [String]) throws -> String {
        guard let response = responses[arguments] else {
            throw ScriptedError.unexpected(arguments)
        }
        return response
    }

    private enum ScriptedError: Error { case unexpected([String]) }
}

// swift6-safety-justification: the condition guards the command log and the one-shot blocking gate.
private final class BlockingPullRequestGitRunner: RepositoryPullRequestGitCommandRunning, @unchecked Sendable {
    private let condition = NSCondition()
    private var firstCommandStarted = false
    private var firstCommandReleased = false
    private var recordedCommands: [[String]] = []

    var commands: [[String]] {
        condition.withLock { recordedCommands }
    }

    func run(_ arguments: [String]) throws -> String {
        condition.lock()
        recordedCommands.append(arguments)
        if recordedCommands.count == 1 {
            firstCommandStarted = true
            condition.broadcast()
            while !firstCommandReleased {
                condition.wait()
            }
        }
        condition.unlock()
        return ""
    }

    func waitUntilFirstCommandStarts(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !firstCommandStarted, condition.wait(until: deadline) {}
        return firstCommandStarted
    }

    func releaseFirstCommand() {
        condition.withLock {
            firstCommandReleased = true
            condition.broadcast()
        }
    }
}

private struct StubPullRequestMutationService: RepositoryPullRequestMutationServing {
    func capabilities(
        accountID _: ForgeAccountID,
        repository _: ForgeRepositoryIdentity,
        operations: Set<ForgeOperation>
    ) async throws -> [ForgeOperation: ForgeOperationCapability] {
        Dictionary(uniqueKeysWithValues: operations.map { ($0, .verified(.knownAuthority)) })
    }

    func prepareCreation(
        repository _: ForgeRepositoryIdentity,
        localBranch _: ForgeRefName,
        localHead _: ForgeCommitID
    ) async throws -> RepositoryPullRequestCreationPreparation {
        throw StubError.unexpectedCall
    }

    func createPullRequest(
        accountID _: ForgeAccountID,
        form _: ForgePullRequestCreationForm
    ) async throws -> RepositoryPullRequestCreationOutcome {
        throw StubError.unexpectedCall
    }

    func editPullRequest(
        accountID _: ForgeAccountID,
        edit _: ForgePullRequestEdit
    ) async throws -> RepositoryPullRequestEditOutcome {
        throw StubError.unexpectedCall
    }

    func syncFork(
        accountID _: ForgeAccountID,
        plan: ForgeSyncForkPlan,
        onAdmission: @Sendable () -> Void
    ) async throws -> RepositorySyncForkOutcome {
        onAdmission()
        return RepositorySyncForkOutcome(plan: plan, serverSummary: "Fork updated")
    }

    private enum StubError: Error { case unexpectedCall }
}

struct PullRequestAppFixture {
    let repository: ForgeRepositoryIdentity
    let fork: ForgeRepositoryIdentity
    let accountID: ForgeAccountID
    let baseCommit: ForgeCommitID
    let headCommit: ForgeCommitID
    let base: ForgeBranchReference
    let head: ForgeBranchReference

    init() throws {
        let forge = try ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com"))
        repository = try ForgeRepositoryIdentity(forge: forge, owner: "gitx", name: "gitx")
        fork = try ForgeRepositoryIdentity(forge: forge, owner: "contributor", name: "gitx")
        accountID = try ForgeAccountID(forge: forge, value: "account")
        baseCommit = try ForgeCommitID(String(repeating: "1", count: 40))
        headCommit = try ForgeCommitID(String(repeating: "2", count: 40))
        base = try ForgeBranchReference(repository: repository, name: ForgeRefName("main"), commit: baseCommit)
        head = try ForgeBranchReference(repository: fork, name: ForgeRefName("feature"), commit: headCommit)
    }

    func preparation(branchAlreadyPushed: Bool = true) throws -> RepositoryPullRequestCreationPreparation {
        try RepositoryPullRequestCreationPreparation(
            accountID: accountID,
            repository: repository,
            base: base,
            head: head,
            branchAlreadyPushed: branchAlreadyPushed,
            commitsOldestFirst: [ForgePullRequestCommitSummary(id: headCommit, subject: "Native PR")]
        )
    }

    func checkoutPlan(addsRemote: Bool) throws -> ForgePullRequestCheckoutPlan {
        guard let fetchURL = URL(string: "https://github.com/contributor/gitx.git") else {
            throw FixtureError.invalidURL
        }
        let remote = try ForgeGitRemote(
            name: "github-contributor",
            repository: fork,
            fetchURL: fetchURL
        )
        return try ForgePullRequestCheckoutPlan(
            repository: repository,
            pullRequest: ForgeItemNumber(42),
            remote: remote,
            fetchRefspec: "+refs/heads/feature:refs/remotes/github-contributor/feature",
            localBranch: ForgeRefName("pr-42-contributor"),
            expectedHead: headCommit,
            addsRemote: addsRemote
        )
    }

    private enum FixtureError: Error { case invalidURL }
}

private actor AuthorizationSyncMutationService: RepositoryPullRequestMutationServing {
    private(set) var calls = 0
    func capabilities(accountID: ForgeAccountID, repository: ForgeRepositoryIdentity, operations: Set<ForgeOperation>) async throws -> [ForgeOperation: ForgeOperationCapability] {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func prepareCreation(repository: ForgeRepositoryIdentity, localBranch: ForgeRefName, localHead: ForgeCommitID) async throws -> RepositoryPullRequestCreationPreparation {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func createPullRequest(accountID: ForgeAccountID, form: ForgePullRequestCreationForm) async throws -> RepositoryPullRequestCreationOutcome {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func editPullRequest(accountID: ForgeAccountID, edit: ForgePullRequestEdit) async throws -> RepositoryPullRequestEditOutcome {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func syncFork(accountID: ForgeAccountID, plan: ForgeSyncForkPlan, onAdmission _: @Sendable () -> Void) async throws -> RepositorySyncForkOutcome {
        calls += 1
        let metadata = GitHubResponseMetadata(statusCode: 403,
                                              rateLimit: GitHubRateLimitParser.parse(statusCode: 403, headers: [:], receivedAt: .distantPast),
                                              saml: GitHubSAMLMetadata(authorizationURL: URL(string: "https://github.com/orgs/example/sso")))
        throw GitHubMutationError.samlAuthorizationRequired(metadata)
    }
}

@MainActor
final class RepositoryOperationFailureTests: XCTestCase {
    func testCompletedFailureQueueKeepsCompletionOrderAndRejectsAnOldDismissal() {
        let first = RepositoryOperationFailure(operation: "First edit", disposition: .rejected, details: "First exact diagnostic")
        let second = RepositoryOperationFailure(operation: "Second edit", disposition: .uncertain, details: "Second exact diagnostic")
        var queue = RepositoryOperationFailureQueue()
        XCTAssertNil(queue.first)
        queue.append(first); queue.append(second)
        XCTAssertEqual(queue.first, first)
        XCTAssertFalse(queue.dismiss(second.id))
        XCTAssertTrue(queue.dismiss(first.id))
        XCTAssertEqual(queue.first, second)
        XCTAssertFalse(queue.dismiss(first.id))
        XCTAssertEqual(queue.first, second)
        queue.removeAll()
        XCTAssertNil(queue.first)
        XCTAssertFalse(queue.dismiss(second.id))
        XCTAssertEqual(first.message, "First edit was rejected.")
        XCTAssertEqual(second.message, "Second edit could not be confirmed.")
        XCTAssertEqual(RepositoryOperationFailure(operation: "Unsent edit", disposition: .notSent, details: "Draft saved").message, "Unsent edit was not sent.")
    }

    func testFailureClassificationDistinguishesAuthoritativeRejectionAndUncertainty() {
        XCTAssertEqual(RepositoryOperationFailure.disposition(for: ForgePullRequestWorkflowError.editConflict), .rejected)
        XCTAssertEqual(RepositoryOperationFailure.disposition(for: ForgeGitHubPullRequestCompositionError.authoritative("Rejected")), .rejected)
        XCTAssertEqual(RepositoryOperationFailure.disposition(for: CancellationError()), .uncertain)
        XCTAssertEqual(RepositoryOperationFailure.disposition(for: CompletionFixtureError.unavailable), .uncertain)
    }
}

@MainActor
final class RepositoryEditPreparationFeedbackTests: XCTestCase {
    func testFeedbackDistinguishesPendingWorkFromFinishedUnresolvedRecovery() throws {
        let fixture = try PullRequestAppFixture()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: fixture.preparation())
        let record = RepositoryEditSubmissionLifetime(identity: identity, destination: .repository(fixture.repository), content: ForgeDraftContent(title: "Retained", body: "Exact text"))
        XCTAssertEqual(RepositoryEditRecoveryOrder.preparationMessage(for: []), "Loading Pull Request draft…")
        XCTAssertEqual(RepositoryEditRecoveryOrder.preparationMessage(for: [record]), "Waiting for the preceding Pull Request edit…")
        record.persisted(.unavailable)
        XCTAssertTrue(record.admit())
        record.finish(error: CompletionFixtureError.unavailable)
        XCTAssertTrue(record.needsRecovery)
        XCTAssertEqual(RepositoryEditRecoveryOrder.preparationMessage(for: [record]), "Loading Pull Request draft…")
        XCTAssertTrue(RepositoryEditRecoveryOrder.ready(in: [record]).first === record)
        let failure = try XCTUnwrap(record.failure)
        XCTAssertEqual(failure.disposition, .uncertain)
        XCTAssertFalse(record.finish(error: ForgePullRequestWorkflowError.editConflict))
        XCTAssertEqual(record.failure, failure, "An immutable completion cannot be replaced by a late failure")
    }
}
