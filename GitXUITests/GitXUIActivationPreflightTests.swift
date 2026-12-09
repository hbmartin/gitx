import XCTest

@MainActor
// swift6-safety-justification: XCTest owns the test-case lifetime, while all mutable application and fixture state is confined to the main actor.
final class GitXUIActivationPreflightTests: XCTestCase, @unchecked Sendable {
    private let fixtureWorkspace = GitXUITestFixtureWorkspace(prefix: "gitx-ui-preflight")
    private var activeApplication: XCUIApplication?

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    override nonisolated func tearDown() {
        // swift6-safety-justification: XCUITest invokes teardown on the main thread, where application automation and fixture cleanup are confined.
        MainActor.assumeIsolated {
            if testRun?.hasSucceeded == false, let app = activeApplication {
                retainScreenshot(named: "UI-Activation-Preflight-Failure")
                let hierarchy = XCTAttachment(string: app.debugDescription)
                hierarchy.name = "UI-Activation-Preflight-Accessibility-Hierarchy"
                hierarchy.lifetime = .keepAlways
                add(hierarchy)
                let state = XCTAttachment(
                    string: "applicationState=\(app.state.rawValue)\nfixtures=\(fixtureWorkspace.directories.map(\.path).joined(separator: "\n"))"
                )
                state.name = "UI-Activation-Preflight-State"
                state.lifetime = .keepAlways
                add(state)
            }
            activeApplication?.terminate()
            activeApplication = nil
            fixtureWorkspace.removeAll()
        }
        super.tearDown()
    }

    func testFixtureStorageUsesTheSandboxFallbackForMissingOrEmptyScratch() {
        let fallback = "/private/tmp/gitx-ui-fixtures"
        XCTAssertEqual(GitXUITestFixtureStorage.root(configuredScratch: nil), fallback)
        XCTAssertEqual(GitXUITestFixtureStorage.root(configuredScratch: ""), fallback)
        let configured = "/Volumes/Test Volume's Scratch/Fixtures"
        XCTAssertEqual(GitXUITestFixtureStorage.root(configuredScratch: configured), configured)
    }

    func testManagedObserverRegistersBeforeUIBundleStartup() throws {
        GitXManagedTestObserver.install()
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["GITX_TEST_PROGRESS_DIRECTORY"],
              let invocation = environment["GITX_TEST_INVOCATION_ID"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: directory), includingPropertiesForKeys: nil)
        let records = try files.filter { $0.lastPathComponent.hasPrefix("startup-") }
            .compactMap { try JSONSerialization.jsonObject(with: Data(contentsOf: $0)) as? [String: Any] }
        XCTAssertTrue(records.contains {
            $0["event"] as? String == "bundle-start" && $0["invocationID"] as? String == invocation
                && $0["bundleID"] as? String == "net.phere.GitXUITests"
        })
    }

    func testRepositoryWindowActivates() throws {
        try testManagedObserverRegistersBeforeUIBundleStartup()
        NSLog("[GitXUIActivationPreflightTests] preparing deterministic repository fixture")
        let repository = try makeRepositoryFixture()
        let isolatedHome = try fixtureWorkspace.makeIsolatedHome(named: "home")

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
        ]) { _, value in value }
        activeApplication = app

        NSLog("[GitXUIActivationPreflightTests] launching GitX for %@", repository.path)
        app.launch()
        app.activate()
        let foreground = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "state == %d", XCUIApplication.State.runningForeground.rawValue),
            object: app
        )
        XCTAssertEqual(XCTWaiter.wait(for: [foreground], timeout: 15), .completed)
        let repositoryWindow = app.windows.firstMatch
        XCTAssertTrue(repositoryWindow.waitForExistence(timeout: 20))
        let uncommittedChanges = repositoryWindow.buttons["Uncommitted Changes"]
        XCTAssertTrue(uncommittedChanges.waitForExistence(timeout: 15))
        XCTAssertTrue(uncommittedChanges.isHittable)
        let commitList = repositoryWindow.tables["CommitList"]
        XCTAssertTrue(commitList.waitForExistence(timeout: 15))
        let fixtureCommit = commitList.tableRows.containing(.staticText, identifier: "Fixture").firstMatch
        XCTAssertTrue(fixtureCommit.waitForExistence(timeout: 15))
        XCTAssertTrue(fixtureCommit.isHittable)
        NSLog("[GitXUIActivationPreflightTests] repository window is active and ready")
        retainScreenshot(named: "UI-Activation-Preflight")
    }

    private func makeRepositoryFixture() throws -> URL {
        let repository = try makeDirectory(named: "repository")
        _ = try git(["init", "--quiet", "--initial-branch", "main"], in: repository)
        _ = try git(["config", "user.name", "GitX UI Preflight"], in: repository)
        _ = try git(["config", "user.email", "ui-preflight@gitx.invalid"], in: repository)
        try "fixture\n".write(
            to: repository.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        _ = try git(["add", "README.md"], in: repository)
        _ = try git(["commit", "--quiet", "-m", "Fixture"], in: repository)
        return repository
    }

    private func makeDirectory(named name: String) throws -> URL {
        try fixtureWorkspace.makeDirectory(named: name)
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        try fixtureWorkspace.git(arguments, in: directory)
    }

    private func retainScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
