import AppKit
import XCTest

@MainActor
// swift6-safety-justification: XCTest owns the test-case lifetime, while all mutable application and fixture state is confined to the main actor.
final class Milestone2WorkflowUITests: XCTestCase, @unchecked Sendable {
    private let fixtureWorkspace = GitXUITestFixtureWorkspace(prefix: "gitx-m2")
    private var activeApplication: XCUIApplication?

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testActionRequiresCompleteVisibleBoundsInAccessibilityCoordinates() {
        let viewport = InspectorActionViewport(
            visibleFrame: CGRect(x: 0, y: 90, width: 2880, height: 1500), primaryDisplayTop: 1620
        )
        XCTAssertEqual(viewport.frame, CGRect(x: 0, y: 30, width: 2880, height: 1500))
        XCTAssertTrue(viewport.contains(CGRect(x: 880.5, y: 781.5, width: 100.5, height: 26)))
        XCTAssertTrue(viewport.contains(CGRect(x: 0, y: 30, width: 100, height: 26)))
        XCTAssertFalse(viewport.contains(CGRect(x: -2, y: 30, width: 100, height: 26)))
        XCTAssertFalse(viewport.contains(CGRect(x: 2800, y: 30, width: 100, height: 26)))
        XCTAssertFalse(viewport.contains(CGRect(x: 0, y: 1520, width: 100, height: 26)))
        XCTAssertFalse(viewport.contains(.zero))
    }

    func testActionPositioningCorrectsOnlyClippedAxes() throws {
        let viewport = InspectorActionViewport(visibleFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), primaryDisplayTop: 800)
        let cases: [(CGRect, CGVector)] = [
            (CGRect(x: 100, y: 100, width: 100, height: 25), .zero),
            (CGRect(x: -2, y: 100, width: 100, height: 25), CGVector(dx: 10, dy: 0)),
            (CGRect(x: 950, y: 100, width: 100, height: 25), CGVector(dx: -58, dy: 0)),
            (CGRect(x: 100, y: -5, width: 100, height: 25), CGVector(dx: 0, dy: 13)),
            (CGRect(x: 100, y: 790, width: 100, height: 25), CGVector(dx: 0, dy: -23)),
            (CGRect(x: -2, y: 790, width: 100, height: 25), CGVector(dx: 10, dy: -23)),
            (CGRect(x: -2.25, y: 790.5, width: 100, height: 25), CGVector(dx: 10.25, dy: -23.5)),
            (CGRect(x: 950.25, y: -5.5, width: 100, height: 25), CGVector(dx: -58.25, dy: 13.5)),
            (CGRect(x: 0, y: 0, width: 100, height: 25), .zero),
            (CGRect(x: -2, y: -2, width: 995, height: 795), CGVector(dx: 4.5, dy: 4.5)),
            (CGRect(x: -2, y: -2, width: 1000, height: 800), CGVector(dx: 2, dy: 2)),
        ]
        for (action, expected) in cases {
            let actual = try XCTUnwrap(viewport.displacement(toContain: action))
            XCTAssertEqual(actual.dx, expected.dx)
            XCTAssertEqual(actual.dy, expected.dy)
            XCTAssertTrue(viewport.contains(action.offsetBy(dx: actual.dx, dy: actual.dy)))
        }
    }

    override nonisolated func tearDown() {
        // swift6-safety-justification: XCUITest invokes teardown on the main thread, where application automation and fixture cleanup are confined.
        MainActor.assumeIsolated {
            if testRun?.hasSucceeded == false, let app = activeApplication {
                let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                screenshot.name = "M2-Failure-Screen"
                screenshot.lifetime = .keepAlways
                add(screenshot)
                let hierarchy = XCTAttachment(string: app.debugDescription)
                hierarchy.name = "M2-Failure-Accessibility-Hierarchy"
                hierarchy.lifetime = .keepAlways
                add(hierarchy)
            }
            activeApplication?.terminate()
            activeApplication = nil
            removeTemporaryDirectories()
        }
        super.tearDown()
    }

    func testRejectedPushRetryShowsFrozenLeaseAndCancellationPreservesRemote() throws {
        let fixture = try makePushFixture()
        // Keep the forge identity while resolving both transport endpoints to the same isolated bare repository.
        _ = try git(["config", "url.\(fixture.remote.path).insteadOf", "https://github.com/contributor/gitx.git"], in: fixture.repository)
        _ = try git(["push", "--quiet", "origin", "feature/milestone-2"], in: fixture.repository)
        _ = try git(["fetch", "--quiet", "origin"], in: fixture.repository)
        _ = try git(["commit", "--amend", "--quiet", "-m", "Rewritten UI fixture"], in: fixture.repository)
        let replacement = try git(["rev-parse", "HEAD"], in: fixture.repository).trimmingCharacters(in: .whitespacesAndNewlines)
        let app = try launch(repository: fixture.repository, scenario: "push-create")
        try click(app.sheets.buttons["Push"], timeout: 15)
        let retry = app.buttons["GitX.Push.RetryWithLease"]
        try requireHittable(retry, timeout: 20)
        let sheet = app.sheets.firstMatch
        let text = sheet.staticTexts.allElementsBoundByIndex.map(elementText).joined(separator: "\n")
        XCTAssertTrue(text.contains(replacement), text)
        XCTAssertTrue(text.contains(fixture.expectedHead), text)
        XCTAssertEqual(sheet.checkBoxes.count, 0)
        retainDiagnosticScreenshot(named: "Review-Fixes-Frozen-Lease-Retry", of: sheet, in: app)
        try click(app.buttons["GitX.Push.SaveOutput"], timeout: 5)
        let savePanel = app.sheets["save-panel"]
        try requireExists(savePanel, timeout: 10)
        retainDiagnosticScreenshot(named: "Push-Followup-Native-Output-Save-Panel", of: savePanel, in: app)
        try click(savePanel.buttons["Cancel"], timeout: 5)
        let saveCancelled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !savePanel.exists }, object: nil)
        wait(for: [saveCancelled], timeout: 10)
        try requireHittable(retry, timeout: 5)
        try click(sheet.buttons["Cancel"], timeout: 5)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !retry.exists }, object: nil)
        wait(for: [dismissed], timeout: 10)
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !app.sheets.firstMatch.exists }, object: nil)
        wait(for: [completed], timeout: 10)
        retainDiagnosticScreenshot(named: "Review-Fixes-Retry-Cancelled-Workflow-Released", of: app.windows.firstMatch, in: app)
        XCTAssertEqual(try git(["rev-parse", "refs/heads/feature/milestone-2"], in: fixture.remote).trimmingCharacters(in: .whitespacesAndNewlines), fixture.expectedHead)
    }

    func testRejectedPushRetryRequiresFreshPushWhenSettingsChange() throws {
        let fixture = try makePushFixture()
        _ = try git(["config", "url.\(fixture.remote.path).insteadOf", "https://github.com/contributor/gitx.git"], in: fixture.repository)
        _ = try git(["push", "--quiet", "origin", "feature/milestone-2"], in: fixture.repository)
        _ = try git(["fetch", "--quiet", "origin"], in: fixture.repository)
        _ = try git(["commit", "--amend", "--quiet", "-m", "Rewritten UI fixture"], in: fixture.repository)
        let replacement = try git(["rev-parse", "HEAD"], in: fixture.repository).trimmingCharacters(in: .whitespacesAndNewlines)
        let app = try launch(repository: fixture.repository, scenario: "push-create")
        try click(app.sheets.buttons["Push"], timeout: 15)
        let retry = app.buttons["GitX.Push.RetryWithLease"]
        try requireHittable(retry, timeout: 20)
        let confirmationText = app.sheets.firstMatch.staticTexts.allElementsBoundByIndex.map(elementText).joined(separator: "\n")
        XCTAssertTrue(confirmationText.contains(replacement), confirmationText)
        XCTAssertTrue(confirmationText.contains(fixture.expectedHead), confirmationText)
        _ = try git(["config", "remote.origin.receivepack", "gitx-fixture-command-must-not-run"], in: fixture.repository)
        try click(retry, timeout: 5)
        let message = app.staticTexts["Push settings changed"].firstMatch
        try requireExists(message, timeout: 15)
        let errorSheet = app.sheets.firstMatch
        let detail = errorSheet.textViews.allElementsBoundByIndex.map(elementText).joined(separator: "\n")
            + errorSheet.staticTexts.allElementsBoundByIndex.map(elementText).joined(separator: "\n")
        XCTAssertTrue(detail.contains("Start a fresh push"), detail)
        retainDiagnosticScreenshot(named: "Review-Fixes-Push-Settings-Changed", of: errorSheet, in: app)
        XCTAssertEqual(try git(["rev-parse", "refs/heads/feature/milestone-2"], in: fixture.remote).trimmingCharacters(in: .whitespacesAndNewlines), fixture.expectedHead)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: fixture.repository).trimmingCharacters(in: .whitespacesAndNewlines), replacement)
        try click(errorSheet.buttons["OK"], timeout: 5)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !app.sheets.firstMatch.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 10), .completed)
        XCTAssertFalse(app.staticTexts["Pull Request Created"].exists)
    }

    func testNativeMenuQuitClosesAnUnchangedPullRequestEditor() throws {
        let repository = try makeWorkingRepository(name: "quit-unchanged-editor")
        let app = try launch(repository: repository, scenario: "recovery-quit")
        try requireExists(app.buttons["GitX.PullRequest.Submit"], timeout: 10)
        XCTAssertFalse(app.buttons["GitX.PullRequest.Recovery.Copy"].exists)
        try quitFromApplicationMenu(in: app)
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 10), .completed)
    }

    func testNativeMenuQuitClosesAnUnprotectedRepository() throws {
        let repository = try makeWorkingRepository(name: "quit-unprotected")
        let app = try launch(repository: repository, scenario: "partial-patch-copy")
        try click(app.buttons["OK"], timeout: 10)
        try quitFromApplicationMenu(in: app)
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 10), .completed)
    }

    func testNativeQuitRevalidatesAllRecoveredDocumentsAfterKeepEditing() throws {
        let first = try makeWorkingRepository(name: "quit-multiple-first")
        let second = try makeWorkingRepository(name: "quit-multiple-second")
        let app = try launch(repository: first, scenario: "recovery-quit")
        try submitEditForQuitRecovery(in: app)
        app.typeKey("o", modifierFlags: .command)
        let open = app.windows["open-panel"]
        try requireExists(open, timeout: 10)
        open.typeKey("g", modifierFlags: [.command, .shift])
        let go = app.sheets["GoToWindow"]
        try requireExists(go, timeout: 10)
        let pathField = go.textFields["PathTextField"]
        try requireExists(pathField, timeout: 10)
        pathField.click()
        pathField.typeKey("a", modifierFlags: .command)
        pathField.typeText(second.path)
        pathField.typeKey(.return, modifierFlags: [])
        let chosen = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !go.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [chosen], timeout: 10), .completed)
        open.typeKey(.return, modifierFlags: [])
        try submitEditForQuitRecovery(in: app)
        let recovered = app.buttons.matching(identifier: "GitX.PullRequest.Recovery.Copy")
        let both = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in recovered.count == 2 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [both], timeout: 15), .completed)
        let consent = recoveryQuitConfirmations(in: app).firstMatch
        try quitFromApplicationMenu(in: app)
        try click(consent.buttons["Close Without Saving"], timeout: 10)
        try click(consent.buttons["Keep Editing"], timeout: 10)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertEqual(recovered.count, 2, "Preflight approval must not discard either document's text")
        retainDiagnosticScreenshot(named: "Cancel Quit preserves both recovered documents", of: app.windows.firstMatch, in: app)
        try retryQuitAfterKeepingEditing(in: app)
        try click(consent.buttons["Close Without Saving"], timeout: 10)
        try click(consent.buttons["Close Without Saving"], timeout: 10)
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 10), .completed)
    }

    func testNativeQuitProtectsDetachedRecoveryAfterARealCoordinatedMove() throws {
        let repository = try makeWorkingRepository(name: "quit-detached-recovery")
        let app = try launch(repository: repository, scenario: "recovery-quit")
        try submitEditForQuitRecovery(in: app)
        let moved = repository.appendingPathExtension("moved")
        defer { try? FileManager.default.removeItem(at: moved) }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var moveError: Error?
        coordinator.coordinate(writingItemAt: repository, options: .forMoving, error: &coordinationError) { source in
            do {
                try FileManager.default.moveItem(at: source, to: moved)
                coordinator.item(at: source, didMoveTo: moved)
            } catch { moveError = error }
        }
        if let coordinationError {
            throw coordinationError
        }
        if let moveError {
            throw moveError
        }
        let standalone = app.dialogs["GitX.PullRequest.DetachedRecovery"]
        try requireExists(standalone, timeout: 15)
        XCTAssertEqual(standalone.textViews["GitX.PullRequest.Body"].value as? String, "Exact unsaved recovery body")
        let consent = recoveryQuitConfirmations(in: app).firstMatch
        try quitFromApplicationMenu(in: app)
        try requireExists(consent.buttons["Keep Editing"], timeout: 10)
        retainDiagnosticScreenshot(named: "Detached recovery participates in native Quit", of: standalone, in: app)
        try click(consent.buttons["Keep Editing"], timeout: 5)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(standalone.exists)
        XCTAssertEqual(standalone.textViews["GitX.PullRequest.Body"].value as? String, "Exact unsaved recovery body")
        try retryQuitAfterKeepingEditing(in: app)
        try click(consent.buttons["Close Without Saving"], timeout: 10)
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 10), .completed)
    }

    func testNativeQuitWaitsForRealLocalBranchCreationAndCancelQuitKeepsItRunning() throws {
        for cancelFirst in [false, true] {
            let repository = try makeWorkingRepository(name: "quit-local-mutation-\(cancelFirst)")
            let app = try launch(repository: repository, scenario: "local-mutation-quit")
            let started = repository.appendingPathComponent(".git/quit-local-started")
            let release = repository.appendingPathComponent(".git/quit-local-release")
            let completed = repository.appendingPathComponent(".git/quit-local-completed")
            defer {
                try? Data().write(to: release)
                if FileManager.default.fileExists(atPath: started.path) {
                    let drained = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: completed.path) }, object: nil)
                    XCTAssertEqual(XCTWaiter.wait(for: [drained], timeout: 10), .completed)
                }
            }
            let held = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: started.path) }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [held], timeout: 15), .completed)
            let waiting = app.descendants(matching: .any).matching(identifier: "GitX.Quit.WaitingForLocalMutations").firstMatch
            func requestQuitWhileGitIsRunning() throws {
                try activateForQuitInteraction(app)
                app.typeKey("q", modifierFlags: .command)
                try requireExists(waiting, timeout: 10)
                try activateForQuitInteraction(app)
            }
            try requestQuitWhileGitIsRunning()
            retainDiagnosticScreenshot(named: "Native Quit waits for an admitted Git mutation", of: waiting, in: app)
            if cancelFirst {
                try click(waiting.buttons["GitX.Quit.Cancel"], timeout: 5)
                let cancelled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !waiting.exists }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [cancelled], timeout: 10), .completed)
                XCTAssertEqual(app.state, .runningForeground)
                XCTAssertFalse(try references(in: repository).contains { $0.hasPrefix("refs/heads/recovery/quit-local:") })
                try requestQuitWhileGitIsRunning()
            }
            try Data().write(to: release)
            let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 15), .completed)
            let head = try git(["rev-parse", "HEAD"], in: repository).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(try git(["rev-parse", "refs/heads/recovery/quit-local"], in: repository).trimmingCharacters(in: .whitespacesAndNewlines), head)
        }
    }

    func testNativeQuitProtectsRecoveredTextAndKeepEditingCancelsTermination() throws {
        let repository = try makeWorkingRepository(name: "quit-recovery")
        let app = try launch(repository: repository, scenario: "recovery-quit")
        try submitEditForQuitRecovery(in: app)
        let confirmations = recoveryQuitConfirmations(in: app)
        let consent = confirmations.firstMatch
        try quitFromApplicationMenu(in: app)
        try requireExists(consent.buttons["Keep Editing"], timeout: 10)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertEqual(confirmations.count, 1)
        retainDiagnosticScreenshot(named: "Quit protects exact recovered text", of: app.windows.firstMatch, in: app)
        try click(consent.buttons["Keep Editing"], timeout: 5)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertEqual(app.textFields["GitX.PullRequest.Title"].value as? String, "Recovery Quit title")
        XCTAssertEqual(app.textViews["GitX.PullRequest.Body"].value as? String, "Exact unsaved recovery body")
        try retryQuitAfterKeepingEditing(in: app)
        try click(consent.buttons["Close Without Saving"], timeout: 10)
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 10), .completed)
    }

    func testPartialPatchCopyWarningCanBeDismissed() throws {
        let repository = try makeWorkingRepository(name: "partial-copy")
        let app = try launch(repository: repository, scenario: "partial-patch-copy")
        let message = app.staticTexts["Some patches could not be copied"].firstMatch
        try requireExists(message, timeout: 10)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.textViews.allElementsBoundByIndex.map(elementText).joined().contains("Copied 1 patch; skipped 1 commit"))
        retainDiagnosticScreenshot(named: "Review-Fixes-Partial-Copy-Warning", of: sheet, in: app)
        try click(sheet.buttons["OK"], timeout: 5)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !message.exists }, object: nil)
        wait(for: [dismissed], timeout: 10)
    }

    func testPushThenCreatePullRequestJourneyUsesExactPersistedIntent() throws {
        let fixture = try makePushFixture()
        let app = try launch(repository: fixture.repository, scenario: "push-create")

        let createAfterPush = app.checkBoxes["GitX.Push.CreatePullRequest"]
        try requireHittable(createAfterPush, timeout: 15)
        XCTAssertTrue(isChecked(createAfterPush))
        retainDiagnosticScreenshot(
            named: "M2-01-Push-Confirmation",
            of: app.sheets.firstMatch,
            in: app
        )
        try click(app.sheets.buttons["Push"], timeout: 5)

        let title = app.textFields["GitX.PullRequest.Title"]
        try requireHittable(title, timeout: 20)
        XCTAssertEqual(title.value as? String, "Milestone 2 deterministic Pull Request")
        let body = app.textViews["GitX.PullRequest.Body"]
        try requireExists(body, timeout: 5)
        XCTAssertEqual(body.value as? String, "Offline XCUITest journey")
        retainDiagnosticScreenshot(
            named: "M2-02-Pull-Request-Exact-Intent",
            of: app.sheets.firstMatch,
            in: app
        )
        try click(app.buttons["GitX.PullRequest.Submit"], timeout: 5)

        try requireHarnessState("Destination.Created", in: app, timeout: 15)
        let nativeDestination = app.descendants(matching: .any)["GitX.M2.NativePullRequestDestination"]
        try requireExists(nativeDestination, timeout: 15)
        let inspectorTitle = app.staticTexts["ForgeInspectorTitle"]
        try requireExists(inspectorTitle, timeout: 15)
        XCTAssertEqual(elementText(inspectorTitle), "Milestone 2 deterministic Pull Request")
        retainDiagnosticScreenshot(
            named: "M2-03-Pull-Request-Created-Native-Destination",
            of: app.windows.firstMatch,
            in: app
        )
        XCTAssertEqual(
            try git(["rev-parse", "--verify", "refs/heads/feature/milestone-2"], in: fixture.remote)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            fixture.expectedHead
        )
    }

    func testExistingPullRequestJourneyOpensExactExistingDestination() throws {
        let repository = try makeWorkingRepository(name: "existing-pull-request")
        let app = try launch(repository: repository, scenario: "existing-pull-request")

        try requireExists(app.textFields["GitX.PullRequest.Title"], timeout: 15)
        try click(app.buttons["GitX.PullRequest.Submit"], timeout: 5)
        try requireHarnessState("Destination.Existing", in: app, timeout: 15)
        let nativeDestination = app.descendants(matching: .any)["GitX.M2.NativePullRequestDestination"]
        try requireExists(nativeDestination, timeout: 15)
        let inspectorTitle = app.staticTexts["ForgeInspectorTitle"]
        try requireExists(inspectorTitle, timeout: 15)
        XCTAssertEqual(elementText(inspectorTitle), "Milestone 2 deterministic Pull Request")
        retainDiagnosticScreenshot(
            named: "M2-04-Existing-Pull-Request-Native-Destination",
            of: app.windows.firstMatch,
            in: app
        )
    }

    func testExactCheckoutFetchesOnlyApprovedRefAndSwitchesToNamedBranch() throws {
        let fixture = try makeCheckoutFixture()
        let app = try launch(
            repository: fixture.repository,
            scenario: "exact-checkout",
            additionalEnvironment: [
                "GITX_M2_EXPECTED_HEAD": fixture.expectedHead,
                "GITX_M2_CHECKOUT_REMOTE": "contributor",
                "GITX_M2_CHECKOUT_REMOTE_PATH": fixture.remote.path,
                // macOS does not permit the app under test to execute a helper directly
                // from the UI test runner's container. Let the system shell read it.
                "GIT_SSH_COMMAND": "/bin/sh \(fixture.sshCommand.path)",
            ]
        )

        let inspectorTitle = app.staticTexts["ForgeInspectorTitle"]
        try requireExists(inspectorTitle, timeout: 15)
        XCTAssertEqual(
            elementText(inspectorTitle),
            "Contributor checkout through the native Pull Request inspector"
        )
        let checkout = app.buttons["GitX.PullRequest.Checkout"]
        try positionWindowForInspectorAction(checkout, in: app)
        try requireHittable(checkout, timeout: 5)
        retainDiagnosticScreenshot(
            named: "M2-05-Pull-Request-Overview-And-Checkout",
            of: app.windows.firstMatch,
            in: app
        )
        try click(checkout, timeout: 5)

        let confirm = app.buttons["GitX.PullRequest.CheckoutConfirm"]
        try requireHittable(confirm, timeout: 15)
        retainDiagnosticScreenshot(
            named: "M2-06-Exact-Pull-Request-Checkout-Confirmation",
            of: app.sheets.firstMatch,
            in: app
        )
        try click(confirm, timeout: 5)

        try requireExists(app.staticTexts["Pull Request Checked Out"], timeout: 20)
        retainDiagnosticScreenshot(
            named: "M2-07-Exact-Pull-Request-Checkout-Completed",
            of: app.sheets.firstMatch,
            in: app
        )
        XCTAssertEqual(
            try git(["rev-parse", "--verify", "HEAD"], in: fixture.repository)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            fixture.expectedHead
        )
        XCTAssertEqual(
            try git(["branch", "--show-current"], in: fixture.repository)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            "pr/42"
        )
        XCTAssertEqual(
            try git([
                "for-each-ref", "--format=%(refname)", "refs/remotes/contributor",
            ], in: fixture.repository).split(whereSeparator: \.isNewline).map(String.init),
            ["refs/remotes/contributor/feature"]
        )
        XCTAssertThrowsError(
            try git(["rev-parse", "--verify", "refs/remotes/contributor/decoy-branch"], in: fixture.repository)
        )
        XCTAssertThrowsError(
            try git(["rev-parse", "--verify", "refs/tags/decoy-tag"], in: fixture.repository)
        )
    }

    func testXGitXDeepLinkShowsExplicitMissingObjectChoicesWithoutFetching() throws {
        let repository = try makeWorkingRepository(name: "deep-link")
        try installLocalCanaryRemote(in: repository)
        let missingCommit = String(repeating: "a", count: 40)
        let refsBefore = try references(in: repository)
        let app = try launch(
            repository: repository,
            scenario: "deep-link",
            additionalEnvironment: [
                "GITX_M2_DEEP_LINK": "x-gitx://github.com/gitx/gitx/commit/\(missingCommit)",
            ]
        )

        try requireExists(app.staticTexts["Git Object Is Not Available Locally"], timeout: 15)
        try requireHittable(app.buttons["GitX.DeepLink.Fetch"], timeout: 5)
        try requireHittable(app.buttons["GitX.DeepLink.OpenInBrowser"], timeout: 5)
        retainDiagnosticScreenshot(
            named: "M2-08-Deep-Link-Missing-Object-Choices",
            of: app.sheets.firstMatch,
            in: app
        )
        XCTAssertThrowsError(try git(["cat-file", "-e", "\(missingCommit)^{commit}"], in: repository))
        XCTAssertEqual(try references(in: repository), refsBefore)
        XCTAssertThrowsError(
            try git(["rev-parse", "--verify", "refs/remotes/origin/network-canary"], in: repository)
        )
    }

    func testXGitXDeepLinkWithoutMatchingCheckoutOffersBrowserWithoutCloning() throws {
        let repository = try makeWorkingRepository(name: "deep-link-no-checkout")
        let refsBefore = try references(in: repository)
        let app = try launch(
            repository: repository,
            scenario: "deep-link-no-checkout",
            additionalEnvironment: [
                "GITX_M2_DEEP_LINK": "x-gitx://github.com/gitx/gitx/pull-request/42",
            ]
        )

        try requireExists(app.staticTexts["No Matching Checkout Is Open"], timeout: 15)
        try requireHittable(app.buttons["GitX.DeepLink.OpenInBrowser"], timeout: 5)
        retainDiagnosticScreenshot(
            named: "M2-09-Deep-Link-No-Matching-Checkout",
            of: app.sheets.firstMatch,
            in: app
        )
        XCTAssertEqual(try references(in: repository), refsBefore)
        XCTAssertEqual(try git(["remote"], in: repository), "")
    }

    func testStagingOffersOneShotCreatePullRequestAfterPushControl() throws {
        let repository = try makeStagingFixture()
        let app = try launch(repository: repository, scenario: "staging-create")

        let createPullRequest = app.checkBoxes["GitX.Staging.CreatePullRequestAfterPush"]
        try openStagingView(in: app, waitingFor: createPullRequest)
        try requireHittable(createPullRequest, timeout: 15)
        XCTAssertFalse(isChecked(createPullRequest))
        try click(createPullRequest, timeout: 5)
        XCTAssertTrue(isChecked(createPullRequest))
        let push = app.checkBoxes["PushAfterCommit"]
        try requireExists(push, timeout: 5)
        XCTAssertTrue(isChecked(push))
        retainDiagnosticScreenshot(
            named: "M2-10-Staging-One-Shot-Create-Pull-Request",
            of: app.windows.firstMatch,
            in: app
        )
    }

    func testSyncForkConfirmsFetchesExactBoundBranchAndLeavesCheckoutUntouched() throws {
        let fixture = try makeSyncForkFixture()
        XCTAssertNotEqual(
            try git(["rev-parse", "--verify", "refs/remotes/origin/main"], in: fixture.repository)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            fixture.expectedRemoteHead
        )
        let app = try launch(repository: fixture.repository, scenario: "sync-fork")

        try requireExists(app.staticTexts["Sync Fork from Parent?"], timeout: 15)
        try requireExists(
            app.staticTexts[
                "GitHub will update main on the fork, then Half Dark will fetch origin/main. Your checkout will not be changed."
            ],
            timeout: 5
        )
        let confirm = app.buttons["GitX.SyncFork.Confirm"]
        try requireHittable(confirm, timeout: 5)
        retainDiagnosticScreenshot(
            named: "M2-11-Sync-Fork-Confirmation",
            of: app.sheets.firstMatch,
            in: app
        )
        try click(confirm, timeout: 5)

        try requireExists(app.staticTexts["Fork Synchronized"], timeout: 20)
        let resultDetails = app.sheets.textViews.firstMatch
        try requireExists(resultDetails, timeout: 5)
        XCTAssertEqual(
            elementText(resultDetails),
            "GitHub synchronized the fork from its parent. Fetched origin/main."
        )
        retainDiagnosticScreenshot(
            named: "M2-12-Sync-Fork-Completed",
            of: app.sheets.firstMatch,
            in: app
        )

        XCTAssertEqual(
            try git(["rev-parse", "--verify", "refs/remotes/origin/main"], in: fixture.repository)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            fixture.expectedRemoteHead
        )
        XCTAssertEqual(
            try git(["rev-parse", "--verify", "HEAD"], in: fixture.repository)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            fixture.localHead
        )
        XCTAssertEqual(
            try git(["branch", "--show-current"], in: fixture.repository)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            fixture.localBranch
        )
        XCTAssertEqual(
            try git(["status", "--porcelain"], in: fixture.repository),
            fixture.workingState
        )
    }

    private func launch(
        repository: URL,
        scenario: String,
        additionalEnvironment: [String: String] = [:]
    ) throws -> XCUIApplication {
        let isolatedHome = try fixtureWorkspace.makeIsolatedHome()
        let app = XCUIApplication()
        app.launchArguments = [
            "-ApplePersistenceIgnoreState", "YES",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US_POSIX",
            "-NSAutomaticWindowAnimationsEnabled", "NO",
            "-PBAutoFetchScope", "0",
            "-Suppressed Dialog Warnings", "()",
        ]
        app.launchEnvironment = GitXTestGitEnvironment.isolated(app.launchEnvironment).merging([
            "CFFIXED_USER_HOME": isolatedHome.path,
            "CFPREFERENCES_AVOID_DAEMON": "1",
            "GITX_UITEST_REPO": repository.path,
            "GITX_UITEST_FORGE_STORAGE_ROOT": isolatedHome
                .appendingPathComponent("Library/Application Support/GitX/Forge", isDirectory: true).path,
            "GITX_M2_UITEST": "1",
            "GITX_M2_SCENARIO": scenario,
        ]) { _, value in value }.merging(additionalEnvironment) { _, value in value }
        activeApplication = app
        app.launch()
        try requireHarnessState("Ready.\(scenario)", in: app, timeout: 15)
        return app
    }

    private func positionWindowForInspectorAction(_ action: XCUIElement, in app: XCUIApplication) throws {
        let window = app.windows.firstMatch
        let viewport = try InspectorActionViewport(
            visibleFrame: XCTUnwrap(NSScreen.main).visibleFrame,
            primaryDisplayTop: XCTUnwrap(NSScreen.screens.first).frame.maxY
        )
        func geometry(afterDragFrom initial: CGRect? = nil) throws -> CGRect {
            var policy = InspectorActionGeometryWait(viewport: viewport, startedAt: ProcessInfo.processInfo.systemUptime,
                                                     afterDragFrom: initial)
            var observation = InspectorActionGeometryWait.Observation.waiting
            var frame = CGRect.zero
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let exists = action.exists
                frame = exists ? action.frame : .zero
                observation = policy.observe(exists: exists, frame: frame, at: ProcessInfo.processInfo.systemUptime)
                return observation != .waiting
            }, object: nil)
            let result = XCTWaiter.wait(for: [ready], timeout: max(0, policy.deadline - ProcessInfo.processInfo.systemUptime))
            observation = policy.finish(timedOut: result == .timedOut, at: ProcessInfo.processInfo.systemUptime)
            guard result == .completed, observation == .ready else {
                retainDiagnosticScreenshot(named: "M2-Inspector-Geometry-Failure", of: action, in: app)
                XCTFail("Inspector geometry did not become ready: \(observation), waiter: \(result), reason: \(policy.lastReason.rawValue), last frame: \(policy.lastFrame), action: \(frame), viewport: \(viewport.frame)")
                throw Milestone2UIError.elementUnavailable
            }
            return frame
        }
        var frame = try geometry()
        for _ in 0 ..< 2 {
            guard !viewport.contains(frame) else { break }
            let displacement = try XCTUnwrap(viewport.displacement(toContain: frame))
            let titlebar = window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0))
                .withOffset(CGVector(dx: 0, dy: 12))
            titlebar.click(forDuration: 0.2, thenDragTo: titlebar.withOffset(displacement))
            frame = try geometry(afterDragFrom: frame)
        }
        let positioned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            action.exists && viewport.contains(action.frame) && action.isHittable
        }, object: nil)
        let result = XCTWaiter.wait(for: [positioned], timeout: InspectorActionGeometryWait.timeout)
        if result != .completed {
            retainDiagnosticScreenshot(named: "M2-Inspector-Containment-Failure", of: action, in: app)
        }
        XCTAssertEqual(result, .completed)
    }

    private func openStagingView(in app: XCUIApplication, waitingFor element: XCUIElement) throws {
        if element.waitForExistence(timeout: 2) {
            return
        }
        app.activate()
        app.windows.firstMatch.typeKey("2", modifierFlags: .command)
        if element.waitForExistence(timeout: 3) {
            return
        }
        app.activate()
        try click(app.buttons["Uncommitted Changes"], timeout: 5)
    }

    private func makePushFixture() throws -> (repository: URL, remote: URL, expectedHead: String) {
        let remote = try makeDirectory(name: "push-remote.git")
        _ = try git(["init", "--bare", "--quiet"], in: remote)
        let repository = try makeWorkingRepository(name: "push-source")
        _ = try git([
            "remote", "add", "origin", "https://github.com/contributor/gitx.git",
        ], in: repository)
        _ = try git(["config", "remote.origin.pushurl", remote.path], in: repository)
        _ = try git(["push", "--quiet", "--set-upstream", "origin", "HEAD"], in: repository)
        _ = try git(["switch", "--quiet", "-c", "feature/milestone-2"], in: repository)
        try "second\n".write(
            to: repository.appendingPathComponent("second.txt"),
            atomically: true,
            encoding: .utf8
        )
        _ = try git(["add", "second.txt"], in: repository)
        _ = try git(["commit", "--quiet", "-m", "Push journey"], in: repository)
        let expectedHead = try git(["rev-parse", "HEAD"], in: repository)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (repository, remote, expectedHead)
    }

    private func makeCheckoutFixture() throws -> (
        repository: URL,
        remote: URL,
        sshCommand: URL,
        expectedHead: String
    ) {
        let contributorRemote = try makeDirectory(name: "contributor.git")
        _ = try git(["init", "--bare", "--quiet"], in: contributorRemote)
        let contributor = try makeWorkingRepository(name: "contributor-source", branch: "feature")
        let expectedHead = try git(["rev-parse", "HEAD"], in: contributor)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["branch", "decoy-branch"], in: contributor)
        _ = try git(["tag", "decoy-tag"], in: contributor)
        _ = try git(["remote", "add", "publish", contributorRemote.path], in: contributor)
        _ = try git([
            "push", "--quiet", "publish", "feature", "decoy-branch", "refs/tags/decoy-tag",
        ], in: contributor)

        let repository = try makeWorkingRepository(name: "checkout-source")
        _ = try git([
            "remote", "add", "contributor", "ssh://git@github.com/contributor/gitx.git",
        ], in: repository)
        let shimDirectory = try makeDirectory(name: "checkout-ssh-shim")
        let sshCommand = shimDirectory.appendingPathComponent("gitx-m2-ssh")
        try """
        #!/bin/sh
        exec /usr/bin/git-upload-pack "$GITX_M2_CHECKOUT_REMOTE_PATH"
        """.write(to: sshCommand, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: sshCommand.path
        )
        return (repository, contributorRemote, sshCommand, expectedHead)
    }

    private func makeSyncForkFixture() throws -> (
        repository: URL,
        expectedRemoteHead: String,
        localHead: String,
        localBranch: String,
        workingState: String
    ) {
        let remote = try makeDirectory(name: "sync-fork-origin.git")
        _ = try git(["init", "--bare", "--quiet"], in: remote)
        let repository = try makeWorkingRepository(name: "sync-fork-source")
        _ = try git(["remote", "add", "origin", remote.path], in: repository)
        _ = try git(["push", "--quiet", "--set-upstream", "origin", "main"], in: repository)
        _ = try git(["symbolic-ref", "HEAD", "refs/heads/main"], in: remote)

        try "local only\n".write(
            to: repository.appendingPathComponent("local-only.txt"),
            atomically: true,
            encoding: .utf8
        )
        _ = try git(["add", "local-only.txt"], in: repository)
        _ = try git(["commit", "--quiet", "-m", "Local fork work"], in: repository)
        try "uncommitted\n".write(
            to: repository.appendingPathComponent("dirty.txt"),
            atomically: true,
            encoding: .utf8
        )

        let updaterParent = try makeDirectory(name: "sync-fork-updater")
        let updater = updaterParent.appendingPathComponent("source", isDirectory: true)
        _ = try git(["clone", "--quiet", remote.path, updater.path], in: updaterParent)
        _ = try git(["config", "user.name", "GitX UI Tests"], in: updater)
        _ = try git(["config", "user.email", "ui-tests@gitx.invalid"], in: updater)
        try "server synchronized\n".write(
            to: updater.appendingPathComponent("server.txt"),
            atomically: true,
            encoding: .utf8
        )
        _ = try git(["add", "server.txt"], in: updater)
        _ = try git(["commit", "--quiet", "-m", "Server-side fork synchronization"], in: updater)
        _ = try git(["push", "--quiet", "origin", "main"], in: updater)

        return try (
            repository,
            git(["rev-parse", "HEAD"], in: updater).trimmingCharacters(in: .whitespacesAndNewlines),
            git(["rev-parse", "HEAD"], in: repository).trimmingCharacters(in: .whitespacesAndNewlines),
            git(["branch", "--show-current"], in: repository)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            git(["status", "--porcelain"], in: repository)
        )
    }

    private func makeStagingFixture() throws -> URL {
        let remote = try makeDirectory(name: "staging-remote.git")
        _ = try git(["init", "--bare", "--quiet"], in: remote)
        let repository = try makeWorkingRepository(name: "staging-source")
        _ = try git(["remote", "add", "origin", remote.path], in: repository)
        try "pending\n".write(
            to: repository.appendingPathComponent("pending.txt"),
            atomically: true,
            encoding: .utf8
        )
        return repository
    }

    private func installLocalCanaryRemote(in repository: URL) throws {
        let remote = try makeDirectory(name: "deep-link-canary.git")
        _ = try git(["init", "--bare", "--quiet"], in: remote)
        let source = try makeWorkingRepository(name: "deep-link-canary-source", branch: "network-canary")
        _ = try git(["remote", "add", "publish", remote.path], in: source)
        _ = try git(["push", "--quiet", "publish", "network-canary"], in: source)
        _ = try git(["remote", "add", "origin", remote.path], in: repository)
    }

    private func makeWorkingRepository(name: String, branch: String = "main") throws -> URL {
        let repository = try makeDirectory(name: name)
        _ = try git(["init", "--quiet", "--initial-branch", branch], in: repository)
        _ = try git(["config", "user.name", "GitX UI Tests"], in: repository)
        _ = try git(["config", "user.email", "ui-tests@gitx.invalid"], in: repository)
        try "fixture\n".write(
            to: repository.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        _ = try git(["add", "README.md"], in: repository)
        _ = try git(["commit", "--quiet", "-m", "Fixture"], in: repository)
        return repository
    }

    private func makeDirectory(name: String) throws -> URL {
        try fixtureWorkspace.makeDirectory(named: name)
    }

    private func removeTemporaryDirectories() {
        fixtureWorkspace.removeAll()
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        try fixtureWorkspace.git(arguments, in: directory)
    }

    private func references(in repository: URL) throws -> [String] {
        try git(["for-each-ref", "--format=%(refname):%(objectname)"], in: repository)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .sorted()
    }

    private func activateForQuitInteraction(_ app: XCUIApplication) throws {
        guard app.state != .runningForeground else {
            return
        }
        app.activate()
        if app.state == .runningForeground {
            return
        }
        let foreground = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .runningForeground }, object: nil)
        guard XCTWaiter.wait(for: [foreground], timeout: 10) == .completed else {
            XCTFail("GitX did not become the foreground application for the Quit journey")
            throw Milestone2UIError.elementUnavailable
        }
    }

    private func submitEditForQuitRecovery(in app: XCUIApplication) throws {
        try requireExists(app.buttons["GitX.PullRequest.Submit"], timeout: 15)
        try activateForQuitInteraction(app)
        // Return invokes the native sheet's default Save action without pointer hit testing.
        app.typeKey(.return, modifierFlags: [])
        try requireExists(app.buttons["GitX.PullRequest.Recovery.Copy"].firstMatch, timeout: 10)
    }

    private func quitFromApplicationMenu(in app: XCUIApplication) throws {
        try activateForQuitInteraction(app)
        app.menuBars.menuBarItems["Half Dark"].click()
        app.menuBars.menuItems["Quit Half Dark"].click()
    }

    private func retryQuitAfterKeepingEditing(in app: XCUIApplication) throws {
        let consent = recoveryQuitConfirmations(in: app).firstMatch
        guard consent.waitForNonExistence(timeout: 10) else {
            XCTFail("The prior Quit consent sheet did not dismiss")
            throw Milestone2UIError.elementUnavailable
        }
        try activateForQuitInteraction(app)
        // The menu command's key equivalent avoids moving the pointer while the sheet closes.
        app.typeKey("q", modifierFlags: .command)
    }

    private func recoveryQuitConfirmations(in app: XCUIApplication) -> XCUIElementQuery {
        // AppKit also exposes the alert actions in Touch Bar, outside the interactive sheet.
        app.descendants(matching: .sheet).matching(identifier: "GitX.PullRequest.Recovery.WindowCloseConfirmation")
    }

    private func requireExists(
        _ element: XCUIElement,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        guard element.waitForExistence(timeout: timeout) else {
            XCTFail("Expected UI element to exist: \(element)", file: file, line: line)
            throw Milestone2UIError.elementUnavailable
        }
    }

    private func requireHarnessState(
        _ state: String,
        in app: XCUIApplication,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let expected = app.descendants(matching: .any)["GitX.M2.Harness.\(state)"]
        let failure = app.descendants(matching: .any)["GitX.M2.Harness.Failure"]
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in expected.exists || failure.exists },
            object: app
        )
        guard XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed else {
            XCTFail("Milestone 2 UI harness did not reach state \(state)", file: file, line: line)
            throw Milestone2UIError.harnessUnavailable
        }
        guard !failure.exists else {
            XCTFail("Milestone 2 UI harness failed: \(failure.label)", file: file, line: line)
            throw Milestone2UIError.harnessUnavailable
        }
    }

    private func requireHittable(
        _ element: XCUIElement,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                return element.exists && element.isHittable
            },
            object: element
        )
        guard XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed else {
            XCTFail("Expected UI element to become hittable: \(element)", file: file, line: line)
            throw Milestone2UIError.elementUnavailable
        }
    }

    private func click(_ element: XCUIElement, timeout: TimeInterval) throws {
        try requireHittable(element, timeout: timeout)
        element.click()
    }

    private func retainDiagnosticScreenshot(
        named name: String,
        of target: XCUIElement,
        in app: XCUIApplication
    ) {
        let screenshot: XCUIScreenshot
        if target.exists {
            screenshot = target.screenshot()
        } else if app.windows.firstMatch.exists {
            screenshot = app.windows.firstMatch.screenshot()
        } else {
            screenshot = XCUIScreen.main.screenshot()
        }
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func isChecked(_ element: XCUIElement) -> Bool {
        if let number = element.value as? NSNumber {
            return number.boolValue
        }
        return element.value as? String == "1"
    }

    private func elementText(_ element: XCUIElement) -> String {
        (element.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? element.label
    }

    private enum Milestone2UIError: Error {
        case elementUnavailable
        case harnessUnavailable
    }
}
