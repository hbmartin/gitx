import AppKit
import ObjectiveC.runtime
import XCTest

@MainActor
final class GitXSwiftFeatureTests: XCTestCase {
    func testApplicationBundleIdentityAndName() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "me.haroldmartin.HalfDark")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String, "Half Dark")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "Half Dark")
        XCTAssertEqual(URL(fileURLWithPath: Bundle.main.bundlePath).lastPathComponent, "Half Dark.app")
    }

    private final class ForgeWindowControllerFixture: PBGitWindowController {
        private var fixedRepository: PBGitRepository?
        private(set) var shownErrors: [NSError] = []
        private(set) var shownMessages: [(message: String, info: String)] = []
        var onError: ((NSError) -> Void)?

        init(repository: PBGitRepository) {
            fixedRepository = repository
            super.init(window: nil)
        }

        override init(window: NSWindow?) {
            super.init(window: window)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var repository: PBGitRepository? {
            get { fixedRepository }
            set { fixedRepository = newValue }
        }

        override func showErrorSheet(_ error: Error) {
            let error = error as NSError
            shownErrors.append(error)
            onError?(error)
        }

        override func showMessageSheet(_ messageText: String, infoText: String) {
            shownMessages.append((messageText, infoText))
        }
    }

    private final class TreeFixture: NSObject {
        @objc dynamic let fullPath: String
        @objc dynamic let path: String
        @objc dynamic let children: [TreeFixture]?

        init(fullPath: String, path: String, children: [TreeFixture]? = nil) {
            self.fullPath = fullPath
            self.path = path
            self.children = children
        }
    }

    private func preservePersistentDefault(forKey key: String) -> () -> Void {
        let defaults = UserDefaults.standard
        let originalValue = Bundle.main.bundleIdentifier
            .flatMap { defaults.persistentDomain(forName: $0)?[key] }
        return {
            if let originalValue {
                defaults.set(originalValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }

    private func preserveEnvironmentVariable(_ key: String) -> () -> Void {
        let originalValue = ProcessInfo.processInfo.environment[key]
        return {
            if let originalValue {
                _ = setenv(key, originalValue, 1)
            } else {
                _ = unsetenv(key)
            }
        }
    }

    func testAttentionUnseenPresenterKeepsToolbarSidebarAndAccessibilityInSync() {
        let empty = RepositoryAttentionUnseenPresenter.present(count: -1)
        XCTAssertEqual(empty.count, 0)
        XCTAssertNil(empty.badgeText)
        XCTAssertEqual(empty.toolbarLabel, "Attention")
        XCTAssertTrue(empty.toolbarAccessibilityLabel.contains("No unseen"))

        let visible = RepositoryAttentionUnseenPresenter.present(count: 7)
        XCTAssertEqual(visible.badgeText, "7")
        XCTAssertEqual(visible.sidebarBadgeText, "7")
        XCTAssertEqual(visible.toolbarLabel, "Attention (7)")
        XCTAssertTrue(visible.toolbarToolTip.contains("7 unseen Attention items"))
        XCTAssertTrue(visible.sidebarAccessibilityLabel.contains("7 unseen Attention items"))

        let capped = RepositoryAttentionUnseenPresenter.present(count: 125)
        XCTAssertEqual(capped.badgeText, "99+")
        XCTAssertEqual(capped.toolbarLabel, "Attention (99+)")
        XCTAssertTrue(capped.toolbarAccessibilityLabel.contains("125 unseen Attention items"))
    }

    func testBasicHistorySearchPolicyCompatibilityPlan() {
        let plan = PBHistorySearchPolicy.plan(query: " subject ", mode: PBHistorySearchMode.basic.rawValue)

        XCTAssertEqual(plan.kind, .basic)
        XCTAssertEqual(plan.query, " subject ")
        XCTAssertTrue(plan.arguments.isEmpty)
    }

    func testRawAndPathHistorySearchPlansPreviewArgumentsAndExplainMalformedQueries() {
        let path = PBHistorySearchPolicy.plan(query: #" "dir name/it's.txt" "#, mode: PBHistorySearchMode.path.rawValue)
        XCTAssertEqual(path.kind, .background)
        XCTAssertEqual(path.query, #""dir name/it's.txt""#)
        XCTAssertEqual(path.arguments, ["log", "--pretty=format:%H", "--no-textconv", "--", "dir name/it's.txt"])
        XCTAssertEqual(path.summary, "")
        XCTAssertEqual(path.message, "Git arguments: [--] [dir name/it's.txt]")
        XCTAssertEqual(
            PBHistorySearchPolicy.plan(query: "needle", mode: PBHistorySearchMode.pickaxe.rawValue).message,
            "Git arguments: [-Sneedle]"
        )

        let invalid = PBHistorySearchPolicy.plan(query: " don't ", mode: PBHistorySearchMode.raw.rawValue)
        XCTAssertEqual(invalid.kind, .invalid)
        XCTAssertEqual(invalid.query, "don't")
        XCTAssertTrue(invalid.arguments.isEmpty)
        XCTAssertEqual(invalid.summary, "Unclosed quote")
        XCTAssertEqual(invalid.message, "Close the single quote or escape it with a backslash.")

        XCTAssertEqual(
            PBHistorySearchArgumentSyntax.joinedArguments(["plain", "dir name/it's.txt"]),
            #"plain 'dir name/it'\''s.txt'"#
        )
    }

    func testCommandLineRepositoryScanStopsBeforeSearchTermsAndDiffPaths() {
        XCTAssertEqual(GitXCommandLineRepositoryScanLimit(["--diff", "-p", "/repo/B"]), 3)
        XCTAssertEqual(GitXCommandLineRepositoryScanLimit(["/repo/B", "-d", "-p", "--", "file"]), 3)
        XCTAssertEqual(GitXCommandLineRepositoryScanLimit(["-p", "/repo/B"]), 0)
        XCTAssertEqual(GitXCommandLineRepositoryScanLimit(["/repo/B", "--saved-search=Release", "notes"]), 1)
        XCTAssertEqual(GitXCommandLineRepositoryScanLimit(["--raw-search=--since=1.week", "src"]), 0)
    }

    /// `gitx --clone ./source ./destination` names folders that exist, but
    /// they are the clone's source and destination, not the repository to
    /// open: the scan for one stops at `--clone`, so both reach the clone.
    /// A repository named before `--clone` is still where the clone goes.
    func testCommandLineRepositoryScanLeavesTheCloneSourceAndDestination() throws {
        let folder = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXCloneArguments-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source-repo")
        let destination = folder.appendingPathComponent("new-dest")
        try FileManager.default.createDirectory(at: source.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        XCTAssertEqual(GitXCommandLineRepositoryScanLimit(["--clone", source.path, destination.path]), 0)
        XCTAssertEqual(GitXCommandLineRepositoryScanLimit(["--clone", source.path]), 0)
        XCTAssertEqual(GitXCommandLineRepositoryScanLimit([destination.path, "--clone", source.path]), 1)
        XCTAssertEqual(GitXCommandLineCloneSource("source-repo", folder.path), source.path)
    }

    /// `gitx --clone` sends a relative local source made absolute against
    /// the shell's folder, where it was typed; GitX itself would read it
    /// against the home folder. Addresses and other paths go as typed.
    func testCommandLineCloneSourcesAreReadFromTheShellsFolder() {
        let folder = "/Users/ada/work"
        XCTAssertEqual(GitXCommandLineCloneSource("source.bundle", folder), "/Users/ada/work/source.bundle")
        XCTAssertEqual(GitXCommandLineCloneSource("../other/repo", folder), "/Users/ada/work/../other/repo")
        XCTAssertEqual(GitXCommandLineCloneSource("name ", folder), "/Users/ada/work/name", "Only an existing name keeps its spaces")
        XCTAssertEqual(GitXCommandLineCloneSource("sub/dir:with-colon", folder), "/Users/ada/work/sub/dir:with-colon")
        XCTAssertEqual(GitXCommandLineCloneSource("/abs/repo", folder), "/abs/repo")
        XCTAssertEqual(GitXCommandLineCloneSource("~/repo", folder), "~/repo")
        XCTAssertEqual(GitXCommandLineCloneSource("host:path/repo.git", folder), "host:path/repo.git")
        XCTAssertEqual(GitXCommandLineCloneSource("git@host:repo.git", folder), "git@host:repo.git")
        XCTAssertEqual(GitXCommandLineCloneSource("https://host/repo.git", folder), "https://host/repo.git")
        XCTAssertEqual(GitXCommandLineCloneSource("file:///abs/repo", folder), "file:///abs/repo")
        XCTAssertEqual(GitXCommandLineCloneSource("", folder), "")
    }

    /// The CLI keeps a source's exact spelling only when it names something
    /// that exists, as GitX does; otherwise it trims surrounding whitespace
    /// before deciding whether the source is a relative path to make
    /// absolute, so a quoted absolute, "~" or address source keeps working.
    func testCommandLineCloneSourcesTrimWhitespaceUnlessTheExactNameExists() throws {
        let folder = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXCloneSources-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("name "), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(" lead"), withIntermediateDirectories: true)

        XCTAssertEqual(GitXCommandLineCloneSource("name ", folder.path), folder.path + "/name ")
        XCTAssertEqual(GitXCommandLineCloneSource(" lead", folder.path), folder.path + "/ lead")
        XCTAssertEqual(GitXCommandLineCloneSource(" other ", folder.path), folder.path + "/other")
        XCTAssertEqual(GitXCommandLineCloneSource(" /tmp/source.bundle ", folder.path), "/tmp/source.bundle")
        XCTAssertEqual(GitXCommandLineCloneSource("\t~/repo\n", folder.path), "~/repo")
        XCTAssertEqual(GitXCommandLineCloneSource(" https://host/repo.git ", folder.path), "https://host/repo.git")
        XCTAssertEqual(GitXCommandLineCloneSource(" git@host:repo.git", folder.path), "git@host:repo.git")
        XCTAssertEqual(GitXCommandLineCloneSource("   ", folder.path), "")
    }

    func testCommandLineSearchFlagsSelectModesAndQuotePathAndRawArguments() {
        XCTAssertEqual(
            GitXCommandLineSearchPrefixes(),
            ["-s", "--search=", "-S", "--Search=", "-r", "--regex=", "-p", "--path=", "--raw-search="]
        )
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("-sneedle"), .basic)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("--search=needle"), .basic)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("-Sneedle"), .pickaxe)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("--Search=needle"), .pickaxe)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("-r"), .regex)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("--regex=a.b"), .regex)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("-p"), .path)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("--path=a"), .path)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("--raw-search=--all"), .raw)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("--all").rawValue, 0)
        XCTAssertEqual(GitXCommandLineSearchModeForArgument("--saved-search=Ada").rawValue, 0)
        XCTAssertEqual(GitXCommandLineSearchQuery(["--raw-search=--author=GitX Tests", "--grep=fix"], .raw), "'--author=GitX Tests' --grep=fix")
        XCTAssertEqual(GitXCommandLineSearchQuery(["--raw-search="], .raw), "")

        XCTAssertEqual(GitXCommandLineSavedSearchName(["--saved-search=Ada"]), "Ada")
        XCTAssertEqual(GitXCommandLineSavedSearchName(["--saved-search=Ada’s", "release", "work "]), "Ada’s release work")
        XCTAssertEqual(GitXCommandLineSavedSearchName(["--saved-search="]), "")
        XCTAssertNil(GitXCommandLineSavedSearchName(["--search=Ada"]))
        XCTAssertNil(GitXCommandLineSavedSearchName([]))

        XCTAssertEqual(GitXCommandLineSearchQuotedArgument("plain/file.txt"), "plain/file.txt")
        XCTAssertEqual(GitXCommandLineSearchQuotedArgument(""), "''")
        XCTAssertEqual(GitXCommandLineSearchQuotedArgument("a b"), "'a b'")
        XCTAssertEqual(GitXCommandLineSearchQuotedArgument("tab\there"), "'tab\there'")
        XCTAssertEqual(GitXCommandLineSearchQuotedArgument("it's"), #"'it'\''s'"#)
        XCTAssertEqual(GitXCommandLineSearchQuotedArgument(#"say"hi""#), #"'say"hi"'"#)
        XCTAssertEqual(GitXCommandLineSearchQuotedArgument(#"back\slash"#), #"'back\slash'"#)
        // A quote followed by a combining mark is still a quote to the search tokenizer.
        XCTAssertEqual(GitXCommandLineSearchQuotedArgument("it'\u{0301}s"), "'it'\\''\u{0301}s'")

        XCTAssertEqual(GitXCommandLineSearchQuery(["-p", "dir name/it's.txt", "plain"], .path), #"'dir name/it'\''s.txt' plain"#)
        XCTAssertEqual(GitXCommandLineSearchQuery(["--path=dir name/a.txt"], .path), "'dir name/a.txt'")
        XCTAssertEqual(GitXCommandLineSearchQuery(["--grep=two words"], .raw), "'--grep=two words'")
        XCTAssertEqual(GitXCommandLineSearchQuery([], .path), "")
        XCTAssertEqual(GitXCommandLineSearchQuery(["-s", "two", "words"], .basic), "two words")
        XCTAssertEqual(GitXCommandLineLiteralPathQuery(["-setup.sh", "", "two words"]), "-setup.sh 'two words'")
        XCTAssertEqual(GitXCommandLineSearchQuery(["--raw-search=--grep", ""], .raw), "--grep ''")
        XCTAssertEqual(GitXCommandLineSearchQuery(["--Search=needle"], .pickaxe), "needle")

        let roundTrip = PBHistorySearchPolicy.plan(
            query: GitXCommandLineSearchQuery(["-p", "dir name/it's.txt", "back\\slash"], .path),
            mode: PBHistorySearchMode.path.rawValue
        )
        XCTAssertEqual(roundTrip.kind, .background)
        XCTAssertEqual(Array(roundTrip.arguments.dropFirst(3)), ["--", "dir name/it's.txt", "back\\slash"])
    }

    func testRepositoryMenuNamesRepositoryConfiguration() throws {
        let repositoryMenu = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "Repository")?.submenu)
        let item = try XCTUnwrap(repositoryMenu.items.first { $0.action == NSSelectorFromString("showRepositorySettings:") })
        XCTAssertEqual(item.title, "Repository Configuration…")
    }

    func testWindowControllerObjectiveCCompatibilitySurfaceBeforeConversion() {
        let controller = PBGitWindowController()

        XCTAssertEqual(NSStringFromClass(type(of: controller)), "PBGitWindowController")
        XCTAssertEqual(controller.windowNibName, "RepositoryWindow")
        XCTAssertNil(controller.document)
        XCTAssertNil(controller.repository)
        controller.repository = nil
        XCTAssertNil(controller.repository)

        let selectors = [
            "changeContentController:",
            "showCommitHookFailedSheet:infoText:retryHandler:",
            "showMessageSheet:infoText:",
            "showErrorSheet:",
            "confirmDialog:suppressionIdentifier:forAction:",
            "confirmDialog:suppressionIdentifier:onCancel:forAction:",
            "showUncommittedChanges:",
            "showHistoryView:",
            "refresh:",
            "viewRemote:",
            "toolbarFetch:",
            "toolbarPull:",
            "toolbarPush:",
        ].map(NSSelectorFromString)
        for selector in selectors {
            XCTAssertTrue(controller.responds(to: selector), "Missing Objective-C selector \(selector)")
        }

        controller.changeContentController(nil)
        controller.open(nil)
        controller.revealURLs(inFinder: nil)

        let programmatic = PBGitWindowController(window: nil)
        XCTAssertNil(programmatic.window)
        XCTAssertNil(programmatic.document)
        XCTAssertNil(programmatic.repository)
    }

    func testWindowControllerAcceptsPreferenceNotificationPostedOffMainThread() async {
        let controller = PBGitWindowController(window: nil)
        controller.windowDidLoad()
        defer { NotificationCenter.default.removeObserver(controller) }

        let posted = expectation(description: "Background defaults notification returned")
        DispatchQueue.global(qos: .userInitiated).async {
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            posted.fulfill()
        }

        await fulfillment(of: [posted], timeout: 2)
        await Task.yield()
    }

    func testCommitRenderInputFreezesPlainMetadataAndImageRevisions() {
        let input = PBCommitRenderInput(
            sha: "abcdef0123456789",
            parentSHA: "1234567890abcdef",
            shortName: "abcdef0",
            subject: "Render safely",
            author: "Ada",
            authorDate: "Today"
        )

        XCTAssertEqual(input.sha, "abcdef0123456789")
        XCTAssertEqual(input.parentSHA, "1234567890abcdef")
        XCTAssertEqual(input.shortName, "abcdef0")
        XCTAssertEqual(input.title, "abcdef0  Render safely\nAda — Today")
        XCTAssertEqual(input.imageRevisions, ["abcdef0123456789", "1234567890abcdef"])
    }

    func testCommitRenderInputOmitsMissingRootParentFromImageRevisions() {
        let input = PBCommitRenderInput(
            sha: "abcdef0123456789",
            parentSHA: nil,
            shortName: "abcdef0",
            subject: "Root",
            author: "Ada",
            authorDate: "Today"
        )

        XCTAssertEqual(input.imageRevisions, ["abcdef0123456789"])
    }

    func testImageRevisionPolicyFallsBackFromCommitToParent() {
        XCTAssertEqual(
            PBImageRevisionPolicy.revisions(
                commitSHA: "abcdef0123456789",
                parentSHA: "1234567890abcdef",
                workingState: false
            ),
            ["abcdef0123456789", "1234567890abcdef"]
        )
    }

    func testImageRevisionPolicyOmitsUnavailableRepositoryObjects() {
        XCTAssertEqual(
            PBImageRevisionPolicy.revisions(
                commitSHA: "abcdef0123456789",
                parentSHA: nil,
                workingState: false
            ),
            ["abcdef0123456789"]
        )
        XCTAssertEqual(
            PBImageRevisionPolicy.revisions(
                commitSHA: "abcdef0123456789",
                parentSHA: "1234567890abcdef",
                workingState: true
            ),
            []
        )
        XCTAssertEqual(
            PBImageRevisionPolicy.revisions(
                commitSHA: "",
                parentSHA: "1234567890abcdef",
                workingState: false
            ),
            []
        )
    }

    func testRecentRepositoryActivationRoutesMissingEntriesToLocate() {
        XCTAssertEqual(PBRecentRepositoryActivationPolicy.action(forReachable: true), .open)
        XCTAssertEqual(PBRecentRepositoryActivationPolicy.action(forReachable: false), .locate)
    }

    func testRecentRepositoryKeyNavigationMovesOneRowAtATime() {
        // Moving down advances exactly one row and stops at the last row.
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 0, rowCount: 5, movingDown: true), 1)
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 3, rowCount: 5, movingDown: true), 4)
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 4, rowCount: 5, movingDown: true), 4)

        // Moving up retreats exactly one row — regression guard against the double-decrement that skipped a row.
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 3, rowCount: 5, movingDown: false), 2)
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 1, rowCount: 5, movingDown: false), 0)
    }

    func testRecentRepositoryKeyNavigationClampsAtTopRowWithoutUnderflow() {
        // Regression guard: pressing Up on the first row must clamp to 0, not underflow NSUInteger and crash.
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 0, rowCount: 5, movingDown: false), 0)
        // A not-found selection bridges from NSNotFound to -1; it must be treated as the nearest valid row.
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: -1, rowCount: 5, movingDown: false), 0)
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: -1, rowCount: 5, movingDown: true), 1)
    }

    func testUnavailableITermFallsBackToTerminalWithoutSendingACommand() throws {
        let scriptingApplication: AnyClass = try XCTUnwrap(NSClassFromString("SBApplication"))
        let factory = try XCTUnwrap(class_getClassMethod(scriptingApplication, NSSelectorFromString("applicationWithBundleIdentifier:")))
        let handler = try XCTUnwrap(class_getClassMethod(PBGitDefaults.self, NSSelectorFromString("terminalHandler")))
        var lookedUp: [String] = []
        let lookup: @convention(block) (AnyObject, NSString) -> AnyObject? = { _, bundle in
            lookedUp.append(bundle as String)
            return nil
        }
        let chooseITerm: @convention(block) (AnyObject) -> NSString = { _ in "com.googlecode.iterm2" }
        let replacementFactory = imp_implementationWithBlock(lookup)
        let replacementHandler = imp_implementationWithBlock(chooseITerm)
        let originalFactory = method_setImplementation(factory, replacementFactory)
        let originalHandler = method_setImplementation(handler, replacementHandler)
        defer {
            method_setImplementation(handler, originalHandler)
            method_setImplementation(factory, originalFactory)
            imp_removeBlock(replacementHandler)
            imp_removeBlock(replacementFactory)
        }

        PBTerminalUtil.runCommand("", inDirectory: GitXTestGitEnvironment.temporaryDirectory)

        XCTAssertEqual(lookedUp, ["com.googlecode.iterm2", "com.apple.Terminal"])
    }

    func testTerminalShellQuoteNeutralizesCommandSubstitution() {
        // A repository path containing $(...) or backticks must be fully literal inside single quotes so it
        // cannot execute arbitrary shell when the repo is opened in Terminal/iTerm.
        XCTAssertEqual(PBTerminalUtil.shellQuote("/repo/normal"), "'/repo/normal'")
        XCTAssertEqual(PBTerminalUtil.shellQuote("/repo/$(whoami)"), "'/repo/$(whoami)'")
        XCTAssertEqual(PBTerminalUtil.shellQuote("/repo/`id`"), "'/repo/`id`'")
        // An embedded single quote is escaped so it cannot terminate the quoting and break out.
        XCTAssertEqual(PBTerminalUtil.shellQuote("/repo/it's mine"), "'/repo/it'\\''s mine'")
    }

    func testTerminalAndRaycastQuoteEveryLiteralApostrophe() {
        let path = "/Volumes/Editors'\u{0301} Disk/Half Dark.app"
        let quoted = "'/Volumes/Editors'\\''\u{0301} Disk/Half Dark.app'"
        XCTAssertEqual(Array(PBTerminalUtil.shellQuote(path).utf8), Array(quoted.utf8))
        XCTAssertEqual(Array(PBRaycastScriptCatalog.shellQuoted(path).utf8), Array(quoted.utf8))
    }

    func testRecentRepositoryKeyNavigationReportsNoSelectableRowWhenEmpty() {
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 0, rowCount: 0, movingDown: true), -1)
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 0, rowCount: 0, movingDown: false), -1)
        // Single-row list: both directions stay put.
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 0, rowCount: 1, movingDown: true), 0)
        XCTAssertEqual(PBRecentRepositoryKeyNavigation.nextRow(fromRow: 0, rowCount: 1, movingDown: false), 0)
    }

    func testRewindOverlayUsesOneLayerBackedSurface() throws {
        let overlay = PBRewindOverlayView(frame: NSRect(x: 0, y: 0, width: 125, height: 125))

        XCTAssertFalse(overlay.isKind(of: NSBox.self))
        let layer = try XCTUnwrap(overlay.layer)
        XCTAssertEqual(layer.borderWidth, 1)
        XCTAssertEqual(layer.cornerRadius, 12)
        XCTAssertNotNil(layer.backgroundColor)
        XCTAssertNotNil(layer.borderColor)
    }

    func testRepositoryToolbarInsertedStatusItemReceivesLiveUpdates() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let windowController = PBGitWindowController(window: window)
        let toolbarController = PBRepositoryToolbarController(windowController: windowController)
        let toolbar = NSToolbar(identifier: "GitX.Repository.HistoryToolbar")
        toolbarController.update(
            withStatus: "Preparing fetch",
            busy: true,
            baseWindowTitle: "Repository"
        )
        let item = try XCTUnwrap(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: NSToolbarItem.Identifier("GitX.Toolbar.RefreshStatus"),
            willBeInsertedIntoToolbar: true
        ))
        let stack = try XCTUnwrap(item.view as? NSStackView)
        let labels: [NSTextField] = stack.arrangedSubviews.compactMap { $0 as? NSTextField }
        let spinners: [NSProgressIndicator] = stack.arrangedSubviews.compactMap { $0 as? NSProgressIndicator }
        let label = try XCTUnwrap(labels.first)
        let spinner = try XCTUnwrap(spinners.first)

        toolbarController.update(
            withStatus: "Fetching updates",
            busy: true,
            baseWindowTitle: "Repository"
        )

        XCTAssertEqual(label.stringValue, "Fetching updates")
        XCTAssertFalse(spinner.isHidden)
        XCTAssertEqual(window.title, "Repository — Fetching updates")
    }

    func testRepositoryToolbarDefaultOrderKeepsNavigationBeforeRemoteOperations() {
        let windowController = PBGitWindowController(window: nil)
        let toolbarController = PBRepositoryToolbarController(windowController: windowController)
        let toolbar = NSToolbar(identifier: "GitX.Repository.HistoryToolbar")

        XCTAssertEqual(
            toolbarController.toolbarDefaultItemIdentifiers(toolbar).map { $0.rawValue },
            [
                "GitX.Toolbar.Commit",
                NSToolbarItem.Identifier.flexibleSpace.rawValue,
                "GitX.Toolbar.Actions",
                "GitX.Toolbar.ForgeAccount",
                "GitX.Toolbar.Attention",
                "GitX.Toolbar.Jump",
                "GitX.Toolbar.ViewRemote",
                "GitX.Toolbar.AddRemote",
                "GitX.Toolbar.Fetch",
                "GitX.Toolbar.Pull",
                "GitX.Toolbar.Push",
                "GitX.Toolbar.NewPullRequest",
                NSToolbarItem.Identifier.flexibleSpace.rawValue,
                "GitX.Toolbar.Reveal",
                "GitX.Toolbar.Terminal",
                "GitX.Toolbar.RefreshStatus",
                "GitX.Toolbar.RepositorySettings",
            ]
        )
    }

    func testRepositoryToolbarPaletteStatusItemDoesNotReplaceInsertedStatusViews() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let windowController = PBGitWindowController(window: window)
        let toolbarController = PBRepositoryToolbarController(windowController: windowController)
        let toolbar = NSToolbar(identifier: "GitX.Repository.HistoryToolbar")
        let identifier = NSToolbarItem.Identifier("GitX.Toolbar.RefreshStatus")
        let insertedItem = try XCTUnwrap(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: identifier,
            willBeInsertedIntoToolbar: true
        ))
        let insertedStack = try XCTUnwrap(insertedItem.view as? NSStackView)
        let insertedLabels: [NSTextField] = insertedStack.arrangedSubviews.compactMap { $0 as? NSTextField }
        let insertedLabel = try XCTUnwrap(insertedLabels.first)
        let paletteItem = try XCTUnwrap(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: identifier,
            willBeInsertedIntoToolbar: false
        ))
        let paletteStack = try XCTUnwrap(paletteItem.view as? NSStackView)
        let paletteLabels: [NSTextField] = paletteStack.arrangedSubviews.compactMap { $0 as? NSTextField }
        let paletteLabel = try XCTUnwrap(paletteLabels.first)

        toolbarController.update(
            withStatus: "Fetching updates",
            busy: false,
            baseWindowTitle: "Repository"
        )

        XCTAssertEqual(insertedLabel.stringValue, "Fetching updates")
        XCTAssertEqual(paletteLabel.stringValue, "Ready")

        insertedStack.frame = NSRect(origin: .zero, size: insertedStack.fittingSize)
        insertedStack.layoutSubtreeIfNeeded()
        let representation = try XCTUnwrap(
            insertedStack.bitmapImageRepForCachingDisplay(in: insertedStack.bounds)
        )
        insertedStack.cacheDisplay(in: insertedStack.bounds, to: representation)
        let screenshot = NSImage(size: insertedStack.bounds.size)
        screenshot.addRepresentation(representation)
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = "Active repository status after toolbar palette request"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testViewRemoteToolbarItemIsContextualPullDownWithPreservedPrimaryAction() throws {
        let windowController = PBGitWindowController(window: nil)
        let toolbarController = PBRepositoryToolbarController(windowController: windowController)
        let toolbar = NSToolbar(identifier: "GitX.Repository.HistoryToolbar")

        let item = try XCTUnwrap(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: NSToolbarItem.Identifier("GitX.Toolbar.ViewRemote"),
            willBeInsertedIntoToolbar: true
        ) as? NSMenuToolbarItem)
        let menu = item.menu

        XCTAssertEqual(item.itemIdentifier.rawValue, "GitX.Toolbar.ViewRemote")
        XCTAssertEqual(item.label, "View Remote")
        XCTAssertEqual(item.paletteLabel, "View Remote")
        XCTAssertNotNil(item.image)
        XCTAssertEqual(item.action, NSSelectorFromString("viewRemote:"))
        XCTAssertTrue(item.target === windowController)
        XCTAssertNil(item.view)
        XCTAssertEqual(menu.identifier?.rawValue, "GitX.Toolbar.ViewRemote.Menu")
        XCTAssertEqual(menu.accessibilityIdentifier(), "GitX.Toolbar.ViewRemote")
        XCTAssertEqual(menu.accessibilityLabel(), "View Remote menu")
        XCTAssertTrue(menu.delegate === toolbarController)
        XCTAssertTrue(item.menuFormRepresentation?.submenu === menu)
        XCTAssertEqual(item.menuFormRepresentation?.accessibilityIdentifier(), "GitX.Toolbar.ViewRemote")
        XCTAssertEqual(item.menuFormRepresentation?.accessibilityLabel(), "View Remote menu")
        XCTAssertEqual(
            menu.items.filter { !$0.isSeparatorItem }.compactMap(\.identifier?.rawValue),
            [
                "GitX.Toolbar.ViewRemote.Primary",
                "GitX.Repository.ForgeLinks.Repository",
                "GitX.Repository.ForgeLinks.PullRequestOrIssue",
            ]
        )
        let primaryItem = try XCTUnwrap(menu.item(withTitle: "View Remote"))
        XCTAssertEqual(primaryItem.action, NSSelectorFromString("viewRemote:"))
        XCTAssertTrue(primaryItem.target === windowController)
        XCTAssertEqual(primaryItem.accessibilityIdentifier(), "GitX.Toolbar.ViewRemote.Primary")

        let originalItems = menu.items
        let repositoryItem = try XCTUnwrap(
            originalItems.first { $0.identifier?.rawValue == "GitX.Repository.ForgeLinks.Repository" }
        )
        let staleTarget = NSObject()
        repositoryItem.title = "Stale repository title"
        repositoryItem.action = NSSelectorFromString("copy:")
        repositoryItem.target = staleTarget
        repositoryItem.keyEquivalent = "x"
        repositoryItem.representedObject = "stale represented object"
        repositoryItem.isEnabled = true
        repositoryItem.isHidden = true
        repositoryItem.setAccessibilityIdentifier("Stale.Accessibility.Identifier")
        repositoryItem.setAccessibilityLabel("Stale accessibility label")
        toolbarController.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.count, originalItems.count)
        XCTAssertTrue(zip(menu.items, originalItems).allSatisfy { $0 === $1 })
        XCTAssertEqual(repositoryItem.title, "View Repository")
        XCTAssertEqual(repositoryItem.action, NSSelectorFromString("viewForgeRepository:"))
        XCTAssertNil(repositoryItem.target)
        XCTAssertEqual(repositoryItem.keyEquivalent, "")
        XCTAssertNil(repositoryItem.representedObject)
        XCTAssertFalse(repositoryItem.isEnabled)
        XCTAssertFalse(repositoryItem.isHidden)
        XCTAssertEqual(repositoryItem.identifier?.rawValue, "GitX.Repository.ForgeLinks.Repository")
        XCTAssertEqual(repositoryItem.accessibilityIdentifier(), "GitX.Repository.ForgeLinks.Repository")
        XCTAssertEqual(repositoryItem.accessibilityLabel(), "View repository")
        XCTAssertFalse(toolbarController.responds(to: NSSelectorFromString("performViewRemoteMenuAction:")))

        let replacementRepresentation = NSMenuItem(title: "Replacement", action: nil, keyEquivalent: "")
        item.menuFormRepresentation = replacementRepresentation
        XCTAssertEqual(item.menuFormRepresentation?.title, "View Remote")
    }

    func testForgeMenuValidationAndOrphanToolbarFallback() throws {
        let windowController = PBGitWindowController(window: nil)
        let menuItem = NSMenuItem(
            title: "Stale",
            action: NSSelectorFromString("viewForgeRepository:"),
            keyEquivalent: ""
        )

        XCTAssertFalse(windowController.validateMenuItem(menuItem))
        XCTAssertEqual(menuItem.title, "View Repository")
        XCTAssertFalse(menuItem.isEnabled)

        var toolbarController: PBRepositoryToolbarController?
        weak var releasedWindowController: PBGitWindowController?
        autoreleasepool {
            let transientWindowController = PBGitWindowController(window: nil)
            releasedWindowController = transientWindowController
            toolbarController = PBRepositoryToolbarController(windowController: transientWindowController)
        }
        XCTAssertNil(releasedWindowController)

        let menu = NSMenu(title: "View Remote")
        try XCTUnwrap(toolbarController).menuNeedsUpdate(menu)
        XCTAssertEqual(
            menu.items.filter { !$0.isSeparatorItem }.map(\.title),
            ["View Remote", "View Repository", "Pull Request or Issue…"]
        )
        XCTAssertTrue(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { !$0.isEnabled })
    }

    func testOrphanToolbarAccountsActionPreservesItsUnavailablePreferencesFallback() {
        let key = "PBGitXPreferenceViewIdentifier"
        let restore = preservePersistentDefault(forKey: key)
        defer { restore() }
        let previousDelegate = NSApp.delegate
        NSApp.delegate = nil
        defer { NSApp.delegate = previousDelegate }
        var toolbar: PBRepositoryToolbarController?
        weak var releasedOwner: PBGitWindowController?
        autoreleasepool {
            let owner = PBGitWindowController(window: nil)
            releasedOwner = owner
            toolbar = PBRepositoryToolbarController(windowController: owner)
        }
        XCTAssertNil(releasedOwner, "An orphaned toolbar must not retain its presentation owner")
        let action = NSSelectorFromString("openForgeAccountsPreferences:")
        XCTAssertTrue(toolbar?.responds(to: action) == true)
        XCTAssertNil(NSApp.target(forAction: NSSelectorFromString("openPreferencesWindow:")))
        _ = toolbar?.perform(action, with: nil)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "Accounts")
        XCTAssertNil(releasedOwner)
    }

    func testForgeLinkPresenterUsesProviderFamilyAndOneSelectedCommit() {
        for provider in ["GitHub", "GitLab", "Bitbucket"] {
            let items = PBRepositoryForgeLinkMenuPresenter.menuItems(
                forProviderName: provider,
                forgeAvailable: true,
                currentBranchName: "feature/forge-links",
                checkedOutCommitIdentifier: nil,
                selectedCommitIdentifiers: ["0123456789abcdef"]
            )
            let actionable = items.filter { !$0.isSeparatorItem }

            XCTAssertEqual(actionable.map(\.title), [
                "View Repository on \(provider)",
                "View Checked-Out Branch “feature/forge-links” on \(provider)",
                "View Selected Commit on \(provider)",
                "Pull Request or Issue…",
            ])
            XCTAssertEqual(actionable.map { $0.identifier?.rawValue }, [
                "GitX.Repository.ForgeLinks.Repository",
                "GitX.Repository.ForgeLinks.CheckedOutRevision",
                "GitX.Repository.ForgeLinks.SelectedCommit",
                "GitX.Repository.ForgeLinks.PullRequestOrIssue",
            ])
            XCTAssertTrue(actionable.allSatisfy(\.isEnabled))
            XCTAssertFalse(actionable.contains { $0.action == NSSelectorFromString("viewForgeSelectedComparison:") })
        }
    }

    func testForgeLinkPresenterShowsDetachedCommitAndExactlyTwoCommitComparison() {
        let items = PBRepositoryForgeLinkMenuPresenter.menuItems(
            forProviderName: "GitHub",
            forgeAvailable: true,
            currentBranchName: nil,
            checkedOutCommitIdentifier: "fedcba9876543210",
            selectedCommitIdentifiers: ["aaaaaaaa", "bbbbbbbb"]
        ).filter { !$0.isSeparatorItem }

        XCTAssertEqual(items.map(\.title), [
            "View Repository on GitHub",
            "View Checked-Out Commit on GitHub",
            "Compare Selected Commits on GitHub",
            "Pull Request or Issue…",
        ])
        XCTAssertFalse(items.contains { $0.action == NSSelectorFromString("viewForgeSelectedCommit:") })
        XCTAssertEqual(
            items.first { $0.action == NSSelectorFromString("viewForgeSelectedComparison:") }?.identifier?.rawValue,
            "GitX.Repository.ForgeLinks.CompareSelectedCommits"
        )
    }

    func testForgeLinkPresenterHidesUnavailableContextRowsAndDisablesDestinations() {
        let items = PBRepositoryForgeLinkMenuPresenter.menuItems(
            forProviderName: nil,
            forgeAvailable: false,
            currentBranchName: nil,
            checkedOutCommitIdentifier: nil,
            selectedCommitIdentifiers: []
        ).filter { !$0.isSeparatorItem }

        XCTAssertEqual(items.map(\.title), ["View Repository", "Pull Request or Issue…"])
        XCTAssertTrue(items.allSatisfy { !$0.isEnabled })
    }

    func testWindowControllerExposesForgeLinkResponderChainActions() {
        let controller = PBGitWindowController(window: nil)

        for selectorName in [
            "viewForgeRepository:",
            "viewForgeCheckedOutRevision:",
            "viewForgeSelectedCommit:",
            "viewForgeSelectedComparison:",
            "showForgePullRequestOrIssue:",
        ] {
            XCTAssertTrue(controller.responds(to: NSSelectorFromString(selectorName)), selectorName)
        }
    }

    private func largeDiff(
        lineCount: Int,
        path: String = "Large.swift",
        startingAt firstIndex: Int = 0
    ) -> String {
        var diff = """
        diff --git a/\(path) b/\(path)
        --- a/\(path)
        +++ b/\(path)
        @@ -1,\(lineCount) +1,\(lineCount) @@

        """
        for index in firstIndex ..< firstIndex + lineCount {
            diff += "-let oldValue\(index) = \(index)\n"
            diff += "+let newValue\(index) = \(index + 1)\n"
        }
        return diff
    }

    private func waitForDiff(_ tail: String, in view: PBNativeContentView) {
        let rendered = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in view.textView.string.contains(tail) },
            object: view.textView
        )
        wait(for: [rendered], timeout: 10)
    }

    private func assertLightweightColoring(
        of lineText: String,
        in view: PBNativeContentView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let storage = try XCTUnwrap(view.textView.textStorage, file: file, line: line)
        let range = try XCTUnwrap(storage.string.range(of: lineText), file: file, line: line)
        let lineRange = NSRange(range, in: storage.string)
        let prefixColor = storage.attribute(
            .foregroundColor,
            at: lineRange.location,
            effectiveRange: nil
        ) as? NSColor
        let bodyColor = storage.attribute(
            .foregroundColor,
            at: lineRange.location + 1,
            effectiveRange: nil
        ) as? NSColor

        XCTAssertEqual(prefixColor, bodyColor, file: file, line: line)
        XCTAssertNotNil(
            storage.attribute(.backgroundColor, at: lineRange.location + 1, effectiveRange: nil),
            file: file,
            line: line
        )
    }

    private func runGit(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = RepositoryTestGitEnvironment.isolated()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " ")) failed")
    }

    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    func testRepositoryBridgePreservesInitializationAndPathMetadata() throws {
        try withTemporaryDirectory { repositoryURL in
            try runGit(["init", "--quiet", "--initial-branch=main"], in: repositoryURL)
            try runGit(["config", "user.name", "GitX Test"], in: repositoryURL)
            try runGit(["config", "user.email", "gitx-tests@example.invalid"], in: repositoryURL)
            try "tracked\n".write(
                to: repositoryURL.appendingPathComponent("tracked.txt"),
                atomically: true,
                encoding: .utf8
            )
            try runGit(["add", "--all"], in: repositoryURL)
            try runGit(["commit", "--quiet", "-m", "initial"], in: repositoryURL)

            let repository = try PBGitRepository(url: repositoryURL)

            XCTAssertEqual(
                repository.workingDirectory().map {
                    URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
                },
                repositoryURL.resolvingSymlinksInPath().path
            )
            XCTAssertEqual(repository.projectName(), repositoryURL.lastPathComponent)
            XCTAssertEqual(repository.indexURL?.lastPathComponent, "index")
            XCTAssertEqual(repository.headRef()?.ref()?.branchName, "main")
            XCTAssertTrue(repository.revisionExists("HEAD"))
            XCTAssertFalse(repository.hasRemotes())
        }
    }

    func testWindowControllerOpensOnlyLocallyResolvableForgeRevisionsAndComparisons() throws {
        try withTemporaryDirectory { repositoryURL in
            try runGit(["init", "--quiet", "--initial-branch=main"], in: repositoryURL)
            try runGit(["config", "user.name", "GitX Test"], in: repositoryURL)
            try runGit(["config", "user.email", "gitx-tests@example.invalid"], in: repositoryURL)
            let trackedFile = repositoryURL.appendingPathComponent("tracked.txt")
            try "first\n".write(to: trackedFile, atomically: true, encoding: .utf8)
            try runGit(["add", "--all"], in: repositoryURL)
            try runGit(["commit", "--quiet", "-m", "first"], in: repositoryURL)
            try "second\n".write(to: trackedFile, atomically: true, encoding: .utf8)
            try runGit(["commit", "--quiet", "--all", "-m", "second"], in: repositoryURL)

            let repository = try PBGitRepository(url: repositoryURL)
            let controller = ForgeWindowControllerFixture(repository: repository)
            let existingWindows = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
            defer {
                NSApplication.shared.windows
                    .filter { !existingWindows.contains(ObjectIdentifier($0)) }
                    .forEach { $0.close() }
            }

            XCTAssertFalse(controller.openForgeRevision("refs/heads/does-not-exist"))
            XCTAssertTrue(controller.openForgeRevision("HEAD"))
            XCTAssertFalse(controller.openForgeComparison(base: "does-not-exist", head: "HEAD"))
            XCTAssertTrue(controller.openForgeComparison(base: "HEAD^", head: "HEAD"))
        }
    }

    func testWindowlessConfirmationOverloadCancelsWithoutActing() {
        let controller = PBGitWindowController(window: nil)
        var cancellationCount = 0
        var actionCount = 0

        let didAct = controller.confirmDialog(
            NSAlert(),
            suppressionIdentifier: nil,
            onCancel: { cancellationCount += 1 },
            forAction: { actionCount += 1 }
        )

        XCTAssertFalse(didAct)
        XCTAssertEqual(cancellationCount, 1)
        XCTAssertEqual(actionCount, 0)
    }

    func testMilestone2UITestModeSuppressesRepositoryForgeOverlaySession() throws {
        let restoreEnvironment = preserveEnvironmentVariable("GITX_M2_UITEST")
        defer { restoreEnvironment() }
        _ = setenv("GITX_M2_UITEST", "1", 1)

        try withTemporaryDirectory { repositoryURL in
            try runGit(["init", "--quiet", "--initial-branch=main"], in: repositoryURL)
            try runGit(["config", "user.name", "GitX Test"], in: repositoryURL)
            try runGit(["config", "user.email", "gitx-tests@example.invalid"], in: repositoryURL)
            try "tracked\n".write(
                to: repositoryURL.appendingPathComponent("tracked.txt"),
                atomically: true,
                encoding: .utf8
            )
            try runGit(["add", "--all"], in: repositoryURL)
            try runGit(["commit", "--quiet", "-m", "initial"], in: repositoryURL)

            let controller = try ForgeWindowControllerFixture(repository: PBGitRepository(url: repositoryURL))
            controller.windowDidLoad()

            XCTAssertEqual(
                controller.value(forKey: "hasRepositoryForgeOverlaySessionForDiagnostics") as? Bool,
                false
            )
            NotificationCenter.default.removeObserver(controller)
        }
    }

    func testLanguageNameClassification() {
        XCTAssertEqual(PBHighlighting.languageName(forPath: "Dockerfile"), "dockerfile")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "GNUmakefile"), "makefile")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "Sources/EXAMPLE.SWIFT"), "swift")
        XCTAssertEqual(PBHighlighting.languageName(forPath: ".clang-format"), "yaml")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "Sources/API.d.ts"), "typescript")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "schema.graphql"), "graphql")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "schema.proto"), "protobuf")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "main.tf"), "terraform")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "build.zig"), "zig")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "mix.exs"), "elixir")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "config.fish"), "fish")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "shell.zsh"), "bash")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "data.json5"), "json")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "Legacy.h"), "objectivec")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "Legacy.m"), "objectivec")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "rules.pro"), "prolog")
        XCTAssertEqual(PBHighlighting.languageName(forPath: "app.properties"), "properties")
        XCTAssertNil(PBHighlighting.languageName(forPath: "archive.unknown"))
    }

    func testRelativeDateFormatterHandlesCommonRanges() {
        let formatter = GitXRelativeDateFormatter()
        let now = Date()

        XCTAssertNil(formatter.string(for: "not a date"))
        XCTAssertEqual(formatter.string(for: now.addingTimeInterval(3600)), "In the future!")
        XCTAssertEqual(formatter.string(for: now.addingTimeInterval(-10)), "seconds ago")
        XCTAssertEqual(formatter.string(for: now.addingTimeInterval(-80)), "1 minute ago")
        XCTAssertEqual(formatter.string(for: now.addingTimeInterval(-600)), "10 minutes ago")
        XCTAssertEqual(formatter.string(for: now.addingTimeInterval(-5400)), "1 hour ago")
        XCTAssertEqual(formatter.string(for: now.addingTimeInterval(-10800)), "3 hours ago")
    }

    func testAutoFetchScopeSetterStoresAValidatedValue() throws {
        let restoreDefault = preservePersistentDefault(forKey: "PBAutoFetchScope")
        defer { restoreDefault() }
        let invalidScope = try XCTUnwrap(PBAutoFetchScope(rawValue: .max))
        PBGitDefaults.setAutoFetchScope(invalidScope)

        XCTAssertEqual(UserDefaults.standard.integer(forKey: "PBAutoFetchScope"), PBAutoFetchScope.none.rawValue)
        XCTAssertEqual(PBGitDefaults.autoFetchScope(), .none)
    }

    func testRepositoryNotificationDefaultsTreatSymlinksAsTheSameRepository() throws {
        let restoreDefault = preservePersistentDefault(forKey: "PBAutoFetchRepositoryNotifications")
        defer { restoreDefault() }
        try withTemporaryDirectory { root in
            let repository = root.appendingPathComponent("repository", isDirectory: true)
            let symlink = root.appendingPathComponent("repository-link", isDirectory: true)
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: repository)

            PBGitDefaults.setNotifyAboutFetchedCommits(false, forRepositoryURL: repository)
            PBGitDefaults.setNotifyAboutFetchedCommits(false, forRepositoryURL: symlink)

            PBGitDefaults.setNotifyAboutFetchedCommits(true, forRepositoryURL: symlink)

            XCTAssertTrue(PBGitDefaults.notifyAboutFetchedCommits(forRepositoryURL: repository))
        }
    }

    func testRepositoryNotificationDefaultsIgnoreNilRepositoryURLs() {
        let restoreDefault = preservePersistentDefault(forKey: "PBAutoFetchRepositoryNotifications")
        defer { restoreDefault() }
        let existing = ["existing-repository": true]
        UserDefaults.standard.set(existing, forKey: "PBAutoFetchRepositoryNotifications")

        XCTAssertFalse(PBGitDefaults.notifyAboutFetchedCommits(forRepositoryURL: nil))
        PBGitDefaults.setNotifyAboutFetchedCommits(false, forRepositoryURL: nil)

        XCTAssertEqual(
            UserDefaults.standard.dictionary(forKey: "PBAutoFetchRepositoryNotifications") as? [String: Bool],
            existing
        )
    }

    func testRepositoryFinderDiscoversWorktreesNestedPathsAndBareRepositories() throws {
        try withTemporaryDirectory { root in
            let worktree = root.appendingPathComponent("unicode-ü", isDirectory: true)
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            try runGit(["init", "--quiet"], in: worktree)

            let nested = worktree.appendingPathComponent("Sources/Nested", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let expectedWorktree = worktree.standardizedFileURL
            let expectedGitDirectory = worktree.appendingPathComponent(".git", isDirectory: true).standardizedFileURL

            XCTAssertEqual(PBRepositoryFinder.workDir(for: nested)?.standardizedFileURL, expectedWorktree)
            XCTAssertEqual(PBRepositoryFinder.gitDir(for: nested)?.standardizedFileURL, expectedGitDirectory)
            XCTAssertEqual(PBRepositoryFinder.fileURL(for: nested)?.standardizedFileURL, expectedWorktree)

            let bare = root.appendingPathComponent("bare.git", isDirectory: true)
            try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
            try runGit(["init", "--bare", "--quiet"], in: bare)
            XCTAssertNil(PBRepositoryFinder.workDir(for: bare))
            XCTAssertEqual(PBRepositoryFinder.gitDir(for: bare)?.standardizedFileURL, bare.standardizedFileURL)
            XCTAssertEqual(PBRepositoryFinder.fileURL(for: bare)?.standardizedFileURL, bare.standardizedFileURL)
        }
    }

    func testRepositoryFinderRejectsNonRepositoriesAndNonFileURLs() throws {
        try withTemporaryDirectory { directory in
            XCTAssertNil(PBRepositoryFinder.workDir(for: directory))
            XCTAssertNil(PBRepositoryFinder.gitDir(for: directory))
            XCTAssertNil(PBRepositoryFinder.fileURL(for: directory))
        }

        let webURL = try XCTUnwrap(URL(string: "https://example.invalid/repository"))
        XCTAssertNil(PBRepositoryFinder.workDir(for: webURL))
        XCTAssertNil(PBRepositoryFinder.gitDir(for: webURL))
        XCTAssertNil(PBRepositoryFinder.fileURL(for: webURL))

        for pathlessURLString in ["file:", "file://", "file:?query=repository", "file://?query=repository"] {
            let pathlessURL = try XCTUnwrap(URL(string: pathlessURLString))
            XCTAssertTrue(pathlessURL.isFileURL)
            XCTAssertTrue(pathlessURL.path.isEmpty)
            XCTAssertNil(PBRepositoryFinder.workDir(for: pathlessURL))
            XCTAssertNil(PBRepositoryFinder.gitDir(for: pathlessURL))
            XCTAssertNil(PBRepositoryFinder.fileURL(for: pathlessURL))
        }
    }

    func testCommandLineToolDoesNotCrashWhenLibgitRejectsRepositoryFormat() throws {
        try withTemporaryDirectory { worktree in
            try runGit(["init", "--quiet"], in: worktree)
            try runGit(["config", "core.repositoryformatversion", "1"], in: worktree)
            try runGit(["config", "extensions.gitxUnsupported", "true"], in: worktree)

            XCTAssertNil(PBRepositoryFinder.workDir(for: worktree))
            XCTAssertNil(PBRepositoryFinder.fileURL(for: worktree))

            let cliURL = try XCTUnwrap(Bundle.main.url(forResource: "gitx", withExtension: nil))
            let process = Process()
            process.executableURL = cliURL
            process.currentDirectoryURL = worktree
            process.arguments = ["--git-dir=\(worktree.path)"]
            var environment = ProcessInfo.processInfo.environment
            environment["PWD"] = worktree.path
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            try process.run()
            process.waitUntilExit()

            XCTAssertEqual(process.terminationReason, .exit)
            XCTAssertEqual(process.terminationStatus, 2)
        }
    }

    /// `gitx --clone` dispatches before looking for a repository to open, so a
    /// shell without PWD still clones: to its destination, or by default the
    /// shell's own folder, even inside a repository. A repository selector
    /// before `--clone` still names the destination. A folder that cannot be
    /// found fails with status 1.
    func testCommandLineCloneDispatchesWithoutPWD() throws {
        #if DEBUG
            try withTemporaryDirectory { folder in
                try runGit(["init", "--quiet"], in: folder)
                let here = folder.resolvingSymlinksInPath().path
                let source = "https://example.invalid/shop.git"
                /// The folder a dry-run clone names, with symbolic links resolved as `here` has them.
                func clonedInto(_ output: String) -> String? {
                    guard output.hasPrefix("clone \(source) -> "), output.hasSuffix("\n") else { return nil }
                    let path = output.dropFirst("clone \(source) -> ".count).dropLast()
                    return URL(fileURLWithPath: String(path)).resolvingSymlinksInPath().path
                }
                func run(_ arguments: [String], pwd: String?, in directory: URL? = nil) throws -> (status: Int32, output: String) {
                    let process = Process()
                    process.executableURL = try XCTUnwrap(Bundle.main.url(forResource: "gitx", withExtension: nil))
                    process.currentDirectoryURL = directory ?? folder
                    process.arguments = arguments
                    var environment = ProcessInfo.processInfo.environment
                    environment["PWD"] = pwd
                    // The Debug tool prints the clone it would ask GitX for instead of sending it.
                    environment["GITX_COMMAND_LINE_DRY_RUN"] = "1"
                    process.environment = environment
                    process.standardInput = FileHandle.nullDevice
                    let output = Pipe()
                    process.standardOutput = output
                    process.standardError = FileHandle.nullDevice
                    try process.run()
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    XCTAssertEqual(process.terminationReason, .exit)
                    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
                }

                let destination = try run(["--clone", source, "/Volumes/Shop Clone"], pwd: nil)
                XCTAssertEqual(destination.status, 0)
                XCTAssertEqual(destination.output, "clone \(source) -> /Volumes/Shop Clone\n", "A destination needs no working folder")

                let defaulted = try run(["--clone", source], pwd: nil)
                XCTAssertEqual(defaulted.status, 0)
                XCTAssertEqual(clonedInto(defaulted.output), here, "Without PWD, the folder the tool runs in: \(defaulted.output)")

                let withPWD = try run(["--clone", source], pwd: here)
                XCTAssertEqual(withPWD.status, 0)
                XCTAssertEqual(clonedInto(withPWD.output), here, withPWD.output)

                let nested = folder.appendingPathComponent("nested", isDirectory: true)
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                let nestedPath = nested.resolvingSymlinksInPath().path
                for pwd in [nil, nestedPath] {
                    let inside = try run(["--clone", source], pwd: pwd, in: nested)
                    XCTAssertEqual(inside.status, 0)
                    XCTAssertEqual(
                        clonedInto(inside.output), nestedPath,
                        "The shell's own folder, not the repository it is in (PWD \(pwd ?? "unset")): \(inside.output)"
                    )
                }

                for selector in [[here], ["--git-dir=\(here)"], ["--git-dir", here]] {
                    let selected = try run(selector + ["--clone", source], pwd: nil, in: nested)
                    XCTAssertEqual(selected.status, 0)
                    XCTAssertEqual(clonedInto(selected.output), here, "\(selector) names the destination: \(selected.output)")
                }

                let missing = try run([], pwd: folder.appendingPathComponent("missing").path)
                XCTAssertEqual(missing.status, 1, "No working folder is an error")
                XCTAssertEqual(missing.output, "Could not find a git working directory.\n")
            }
        #else
            throw XCTSkip("The dry run exists only in the Debug tool.")
        #endif
    }

    func testCommandLineToolOpensCurrentRepositoryBeforeReturningFromTest() throws {
        try withTemporaryDirectory { worktree in
            try runGit(["init", "--quiet"], in: worktree)

            let normalizedWorktree = worktree.standardizedFileURL
            let documentController = NSDocumentController.shared
            defer {
                for document in documentController.documents
                    where document.fileURL?.standardizedFileURL == normalizedWorktree
                {
                    let controllers = document.windowControllers
                    let windows = controllers.compactMap { $0.isWindowLoaded ? $0.window : nil }
                    // Close while the document is retained so window delegates
                    // and repository presenters receive their normal teardown.
                    document.close()
                    for controller in controllers {
                        document.removeWindowController(controller)
                        XCTAssertNil(controller.document, "CLI fixture controllers must release their document association")
                    }
                    for window in windows {
                        window.windowController = nil
                        XCTAssertNil(window.windowController, "Closed CLI fixture windows must not retain a controller association")
                        XCTAssertFalse(window.isVisible)
                    }
                    XCTAssertTrue(document.windowControllers.isEmpty)
                    XCTAssertFalse(documentController.documents.contains { $0 === document })
                }
                PBRecentRepositoryStore.shared.remove(normalizedWorktree)
            }

            let cliURL = try XCTUnwrap(Bundle.main.url(forResource: "gitx", withExtension: nil))
            let process = Process()
            process.executableURL = cliURL
            process.currentDirectoryURL = worktree
            var environment = ProcessInfo.processInfo.environment
            environment["PWD"] = worktree.path
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            try process.run()
            process.waitUntilExit()

            XCTAssertEqual(process.terminationReason, .exit)
            XCTAssertEqual(process.terminationStatus, 0)

            let repositoryOpened = NSPredicate { _, _ in
                documentController.documents.contains {
                    $0.fileURL?.standardizedFileURL == normalizedWorktree
                }
            }
            expectation(for: repositoryOpened, evaluatedWith: nil)
            waitForExpectations(timeout: 20)
        }
    }

    func testTaskAppliesCallerEnvironmentOverridesAtLaunch() {
        let task = PBTask(launchPath: "/usr/bin/env", arguments: [], inDirectory: nil)
        task.additionalEnvironment = ["GITX_ENVIRONMENT_OVERRIDE": "configured-after-initialization"]
        let completed = expectation(description: "environment task completed")

        task.perform(on: .main) { data, error in
            XCTAssertNil(error)
            let output = data.flatMap { String(data: $0, encoding: .utf8) }
            XCTAssertTrue(output?.contains(
                "GITX_ENVIRONMENT_OVERRIDE=configured-after-initialization"
            ) == true)
            completed.fulfill()
        }

        wait(for: [completed], timeout: 5)
    }

    func testProcessEnvironmentPreservesPathOrderAndDeduplicatesEntries() {
        let prepared = PBProcessEnvironment.preparedEnvironment(
            [
                "PATH": "/custom/bin:/usr/bin:/custom/bin",
                "KEEP": "yes",
            ],
            homeDirectory: "/Users/example"
        )

        XCTAssertEqual(prepared["KEEP"], "yes")
        XCTAssertEqual(pathEntries(in: prepared), [
            "/custom/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/opt/local/bin",
            "/sw/bin",
            "/Users/example/.local/bin",
            "/Users/example/bin",
        ])
    }

    func testProcessEnvironmentBuildsPathWhenMissingOrEmpty() {
        let expected = [
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/opt/local/bin",
            "/sw/bin",
            "/Users/example/.local/bin",
            "/Users/example/bin",
        ]

        XCTAssertEqual(
            pathEntries(in: PBProcessEnvironment.preparedEnvironment(
                [:],
                homeDirectory: "/Users/example"
            )),
            expected
        )
        XCTAssertEqual(
            pathEntries(in: PBProcessEnvironment.preparedEnvironment(
                ["PATH": ""],
                homeDirectory: "/Users/example"
            )),
            expected
        )
    }

    func testProcessEnvironmentExpandsAndDeduplicatesHomeDirectories() {
        let prepared = PBProcessEnvironment.preparedEnvironment(
            ["PATH": "/Users/example/bin::/Users/example/.local/bin:/Users/example/bin"],
            homeDirectory: "/Users/example"
        )
        let entries = pathEntries(in: prepared)

        XCTAssertEqual(entries.first, "/Users/example/bin")
        XCTAssertEqual(entries.filter { $0 == "/Users/example/bin" }.count, 1)
        XCTAssertEqual(entries.filter { $0 == "/Users/example/.local/bin" }.count, 1)
        XCTAssertFalse(entries.contains(""))
    }

    private func pathEntries(in environment: [String: String]) -> [String] {
        environment["PATH"]?.split(separator: ":").map(String.init) ?? []
    }

    func testReferenceActionPolicyAllowsBranchesAndTagsToPush() {
        XCTAssertTrue(PBReferenceActionPolicy.canPush(refishType: "branch"))
        XCTAssertTrue(PBReferenceActionPolicy.canPush(refishType: "tag"))
        XCTAssertFalse(PBReferenceActionPolicy.canPush(refishType: "remote branch"))
    }

    func testReferenceActionPolicyAllowsRemoteTrackingBranchRemoval() {
        XCTAssertTrue(PBReferenceActionPolicy.canDelete(refishType: "branch"))
        XCTAssertTrue(PBReferenceActionPolicy.canDelete(refishType: "remote"))
        XCTAssertTrue(PBReferenceActionPolicy.canDelete(refishType: "tag"))
        XCTAssertTrue(PBReferenceActionPolicy.canDelete(refishType: "remote branch"))
    }

    func testReferenceActionPolicyDistinguishesDeleteFromLocalRemoval() {
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionMenuTitle(refName: "origin/topic", isRemote: true),
            "Remove “origin/topic”…"
        )
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionMenuTitle(refName: "topic", isRemote: false),
            "Delete “topic”…"
        )
    }

    func testRemoteTrackingBranchConfirmationExplainsLocalRemoval() {
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationTitle(
                refishType: "remote branch",
                shortName: "origin/topic"
            ),
            "Remove remote branch 'origin/topic'?"
        )
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationMessage(
                refishType: "remote branch",
                shortName: "origin/topic"
            ),
            "This removes only the local remote-tracking branch. "
                + "The branch on the remote server is left unchanged."
        )
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationButtonTitle(refishType: "remote branch"),
            "Remove"
        )
    }

    func testRemoteConfigurationConfirmationUsesRemovalTerminology() {
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationTitle(
                refishType: "remote",
                shortName: "origin"
            ),
            "Remove remote 'origin'?"
        )
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationMessage(
                refishType: "remote",
                shortName: "origin"
            ),
            "This removes the remote configuration and its local remote-tracking branches. "
                + "Branches on the remote server are left unchanged."
        )
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationButtonTitle(refishType: "remote"),
            "Remove"
        )
    }

    func testLocalBranchConfirmationUsesDeletionTerminology() {
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationTitle(
                refishType: "branch",
                shortName: "topic"
            ),
            "Delete branch 'topic'?"
        )
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationMessage(
                refishType: "branch",
                shortName: "topic"
            ),
            "Are you sure you want to delete the branch 'topic'?"
        )
        XCTAssertEqual(
            PBReferenceActionPolicy.deletionConfirmationButtonTitle(refishType: "branch"),
            "Delete"
        )
    }

    func testRemoteSidebarSyncAddsConfiguredOnlyRemote() {
        let plan = PBRemoteSidebarSyncPlan.plan(
            configuredRemoteNames: ["origin"],
            existingRemoteNames: [],
            nonEmptyRemoteNames: []
        )

        XCTAssertEqual(plan.namesToAdd, ["origin"])
        XCTAssertEqual(plan.namesToRemove, [])
    }

    func testRemoteSidebarSyncPreservesTrackingOnlyRemote() {
        let plan = PBRemoteSidebarSyncPlan.plan(
            configuredRemoteNames: [],
            existingRemoteNames: ["archived"],
            nonEmptyRemoteNames: ["archived"]
        )

        XCTAssertEqual(plan.namesToAdd, [])
        XCTAssertEqual(plan.namesToRemove, [])
    }

    func testRemoteSidebarSyncRemovesOnlyEmptyUnconfiguredRemotes() {
        let plan = PBRemoteSidebarSyncPlan.plan(
            configuredRemoteNames: ["zulu", "alpha", "origin", "zulu"],
            existingRemoteNames: ["upstream", "origin", "stale", "unused"],
            nonEmptyRemoteNames: ["upstream"]
        )

        XCTAssertEqual(plan.namesToAdd, ["alpha", "zulu"])
        XCTAssertEqual(plan.namesToRemove, ["stale", "unused"])
    }

    func testLargeNativeDiffProducesScrollableDocument() throws {
        let view = PBNativeContentView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        view.layoutSubtreeIfNeeded()
        let diff = largeDiff(lineCount: 600)

        view.showDiffSections([
            [
                PBNativeSectionTextKey: diff,
                PBNativeSectionPathKey: "Large.swift",
                PBNativeSectionContextKey: "readOnly",
            ],
        ])
        waitForDiff("+let newValue599 = 600", in: view)
        view.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(view.textView.enclosingScrollView)
        let documentView = try XCTUnwrap(scrollView.documentView)
        XCTAssertGreaterThan(documentView.frame.height, scrollView.contentView.bounds.height)

        let clipView = scrollView.contentView
        let maximumY = max(0, documentView.frame.height - clipView.bounds.height)
        clipView.scroll(to: NSPoint(x: 0, y: maximumY))
        scrollView.reflectScrolledClipView(clipView)

        XCTAssertEqual(clipView.bounds.origin.y, maximumY, accuracy: 0.5)
    }

    func testLargeNativeDiffUsesLightweightColoring() throws {
        let view = PBNativeContentView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let diff = largeDiff(lineCount: 4500)

        view.showDiffSections([
            [
                PBNativeSectionTextKey: diff,
                PBNativeSectionPathKey: "Large.swift",
                PBNativeSectionContextKey: "readOnly",
            ],
        ])
        waitForDiff("+let newValue4499 = 4500", in: view)
        try assertLightweightColoring(of: "+let newValue4499 = 4500", in: view)
    }

    func testCombinedLargeNativeDiffUsesLightweightColoring() throws {
        let view = PBNativeContentView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let firstDiff = largeDiff(lineCount: 2500, path: "First.swift")
        let secondDiff = largeDiff(lineCount: 2500, path: "Second.swift", startingAt: 2500)
        let byteBudget = 200 * 1024

        XCTAssertLessThan(firstDiff.utf8.count, byteBudget)
        XCTAssertLessThan(secondDiff.utf8.count, byteBudget)
        XCTAssertGreaterThan(firstDiff.utf8.count + secondDiff.utf8.count, byteBudget)

        view.showDiffSections([
            [
                PBNativeSectionTextKey: firstDiff,
                PBNativeSectionPathKey: "First.swift",
                PBNativeSectionContextKey: "readOnly",
            ],
            [
                PBNativeSectionTextKey: secondDiff,
                PBNativeSectionPathKey: "Second.swift",
                PBNativeSectionContextKey: "readOnly",
            ],
        ])
        waitForDiff("+let newValue4999 = 5000", in: view)
        try assertLightweightColoring(of: "+let newValue2499 = 2500", in: view)
        try assertLightweightColoring(of: "+let newValue4999 = 5000", in: view)
    }

    func testDiffSyntaxHighlightingByteBudgetIncludesItsBoundary() {
        XCTAssertTrue(PBHighlighting.shouldHighlightDiff(withByteCount: 0))
        XCTAssertTrue(PBHighlighting.shouldHighlightDiff(withByteCount: 200 * 1024))
        XCTAssertFalse(PBHighlighting.shouldHighlightDiff(withByteCount: 200 * 1024 + 1))
        XCTAssertTrue(PBHighlighting.shouldHighlightSource(withByteCount: 0))
        XCTAssertTrue(PBHighlighting.shouldHighlightSource(withByteCount: 200 * 1024))
        XCTAssertFalse(PBHighlighting.shouldHighlightSource(withByteCount: 200 * 1024 + 1))
    }

    func testApplicationSettingsRoundTripAndPaneActions() throws {
        let keys = [
            "PBOpenDisposition", "PBWindowRestorePolicy", "PBHistoryChangedFilesOnly",
            "PBHistoryChangedFilesSort", "PBHistoryGroupIncomingBranchCommits",
            "PBBranchSortMode", "PBDiffLayout",
            "PBDiffAlgorithm", "PBDiffContextLines", "PBSyntaxTheme", "PBDiffFontName",
            "PBDiffFontSize", "PBDiffAddedTextColor", "PBDiffRemovedTextColor",
            "PBDiffAddedBackgroundColor", "PBDiffRemovedBackgroundColor",
            "PBTerminalBundleIdentifier", "PBTerminalInitialCommand",
            "PBCustomTerminalExecutable", "PBCustomTerminalArguments",
            "PBRaycastScriptsDirectory", "PBPatchExportMode", "PBShowWhitespaceDifferences",
        ]
        let restorers = keys.map { preservePersistentDefault(forKey: $0) }
        defer { restorers.reversed().forEach { $0() } }

        UserDefaults.standard.removeObject(forKey: "PBHistoryGroupIncomingBranchCommits")
        XCTAssertTrue(PBApplicationSettings.groupIncomingBranchCommits)
        PBApplicationSettings.openDisposition = .preferTab
        PBApplicationSettings.restorePolicy = .never
        PBApplicationSettings.changedFilesOnly = false
        PBApplicationSettings.changedFilesSort = .status
        PBApplicationSettings.groupIncomingBranchCommits = false
        PBApplicationSettings.branchSort = .recentCommit
        PBApplicationSettings.diffLayout = .unified
        PBApplicationSettings.diffAlgorithm = .histogram
        PBApplicationSettings.diffContextLines = 50
        PBApplicationSettings.syntaxTheme = .github
        PBApplicationSettings.diffFontName = "Menlo"
        PBApplicationSettings.diffFontSize = 40
        PBApplicationSettings.addedTextColor = .systemGreen
        PBApplicationSettings.removedTextColor = .systemRed
        PBApplicationSettings.addedBackgroundColor = .systemMint
        PBApplicationSettings.removedBackgroundColor = .systemPink
        PBApplicationSettings.terminalBundleIdentifier = "custom"
        PBApplicationSettings.terminalInitialCommand = "git log -1"
        PBApplicationSettings.customTerminalExecutable = "/usr/bin/true"
        PBApplicationSettings.customTerminalArguments = "--working-directory {directory}"
        PBApplicationSettings.raycastScriptsDirectory = "/tmp/raycast"
        PBApplicationSettings.patchExportMode = 1
        UserDefaults.standard.set(true, forKey: "PBShowWhitespaceDifferences")

        XCTAssertEqual(PBApplicationSettings.openDisposition, .preferTab)
        XCTAssertEqual(PBApplicationSettings.restorePolicy, .never)
        XCTAssertFalse(PBApplicationSettings.changedFilesOnly)
        XCTAssertEqual(PBApplicationSettings.changedFilesSort, .status)
        XCTAssertFalse(PBApplicationSettings.groupIncomingBranchCommits)
        XCTAssertEqual(PBApplicationSettings.branchSort, .recentCommit)
        XCTAssertEqual(PBApplicationSettings.diffLayout, .unified)
        XCTAssertEqual(PBApplicationSettings.diffAlgorithm, .histogram)
        XCTAssertEqual(PBApplicationSettings.diffContextLines, 20)
        XCTAssertEqual(PBApplicationSettings.syntaxTheme, .github)
        XCTAssertEqual(PBApplicationSettings.diffFontName, "Menlo")
        XCTAssertEqual(PBApplicationSettings.diffFontSize, 36)
        XCTAssertEqual(PBApplicationSettings.addedTextColor, .systemGreen)
        XCTAssertEqual(PBApplicationSettings.removedTextColor, .systemRed)
        XCTAssertEqual(PBApplicationSettings.addedBackgroundColor, .systemMint)
        XCTAssertEqual(PBApplicationSettings.removedBackgroundColor, .systemPink)
        XCTAssertEqual(PBApplicationSettings.terminalBundleIdentifier, "custom")
        XCTAssertEqual(PBApplicationSettings.terminalInitialCommand, "git log -1")
        XCTAssertEqual(PBApplicationSettings.customTerminalExecutable, "/usr/bin/true")
        XCTAssertEqual(PBApplicationSettings.customTerminalArguments, "--working-directory {directory}")
        XCTAssertEqual(PBApplicationSettings.raycastScriptsDirectory, "/tmp/raycast")
        XCTAssertEqual(PBApplicationSettings.patchExportMode, 1)

        for algorithm in [PBDiffAlgorithm.myers, .minimal, .patience, .histogram] {
            PBApplicationSettings.diffAlgorithm = algorithm
            XCTAssertEqual(PBDiffCommandOptions.arguments.count, 2)
        }

        let general = PBSettingsViewFactory.generalView(legacyView: NSView())
        let windows = PBSettingsViewFactory.windowsView()
        let diff = PBSettingsViewFactory.diffAndTextView()
        let terminal = PBSettingsViewFactory.terminalView()
        let traversalNotification = expectation(description: "history traversal setting changed")
        traversalNotification.assertForOverFulfill = true
        let traversalToken = NotificationCenter.default.addObserver(
            forName: Notification.Name("PBHistoryTraversalSettingsDidChangeNotification"),
            object: nil,
            queue: nil
        ) { _ in
            traversalNotification.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(traversalToken) }
        try triggerSettingsAction("changedOnlyChanged:", in: general) {
            ($0 as? NSButton)?.state = .on
        }
        try triggerSettingsAction("changedFilesSortChanged:", in: general) {
            ($0 as? NSPopUpButton)?.selectItem(withTag: PBChangedFilesSortMode.gitOrder.rawValue)
        }
        try triggerSettingsAction("groupIncomingBranchCommitsChanged:", in: general) {
            ($0 as? NSButton)?.state = .on
        }
        try triggerSettingsAction("branchSortChanged:", in: general) {
            ($0 as? NSPopUpButton)?.selectItem(withTag: PBBranchSortMode.alphabetical.rawValue)
        }
        try triggerSettingsAction("openDispositionChanged:", in: windows) {
            ($0 as? NSPopUpButton)?.selectItem(withTag: PBOpenDisposition.alwaysNewWindow.rawValue)
        }
        try triggerSettingsAction("restorePolicyChanged:", in: windows) {
            ($0 as? NSPopUpButton)?.selectItem(withTag: PBWindowRestorePolicy.always.rawValue)
        }
        try triggerSettingsAction("diffLayoutChanged:", in: diff) {
            ($0 as? NSPopUpButton)?.selectItem(withTag: PBDiffLayout.sideBySide.rawValue)
        }
        try triggerSettingsAction("diffAlgorithmChanged:", in: diff) {
            ($0 as? NSPopUpButton)?.selectItem(withTag: PBDiffAlgorithm.patience.rawValue)
        }
        try triggerSettingsAction("syntaxThemeChanged:", in: diff) {
            ($0 as? NSPopUpButton)?.selectItem(withTag: PBSyntaxTheme.xcode.rawValue)
        }
        try triggerSettingsAction("contextChanged:", in: diff) {
            ($0 as? NSStepper)?.integerValue = 7
        }
        try triggerSettingsAction("fontSizeChanged:", in: diff) {
            ($0 as? NSStepper)?.doubleValue = 15
        }
        try triggerSettingsAction("fontChanged:", in: diff) { _ in }
        for control in controls(in: diff).filter({ $0.action == NSSelectorFromString("diffColorChanged:") }) {
            (control as? NSColorWell)?.color = .systemOrange
            _ = control.target?.perform(control.action, with: control)
        }
        try triggerSettingsAction("terminalChanged:", in: terminal) { _ in }
        try triggerSettingsAction("terminalCommandChanged:", in: terminal) {
            ($0 as? NSTextField)?.stringValue = "git status --short"
        }
        try triggerSettingsAction("customExecutableChanged:", in: terminal) {
            ($0 as? NSTextField)?.stringValue = "/usr/bin/true"
        }
        try triggerSettingsAction("customArgumentsChanged:", in: terminal) {
            ($0 as? NSTextField)?.stringValue = "--cwd {directory}"
        }

        XCTAssertTrue(PBApplicationSettings.changedFilesOnly)
        XCTAssertEqual(PBApplicationSettings.changedFilesSort, .gitOrder)
        XCTAssertTrue(PBApplicationSettings.groupIncomingBranchCommits)
        wait(for: [traversalNotification], timeout: 0.1)
        XCTAssertEqual(PBApplicationSettings.branchSort, .alphabetical)
        XCTAssertEqual(PBApplicationSettings.openDisposition, .alwaysNewWindow)
        XCTAssertEqual(PBApplicationSettings.restorePolicy, .always)
        XCTAssertEqual(PBApplicationSettings.diffLayout, .sideBySide)
        XCTAssertEqual(PBApplicationSettings.diffAlgorithm, .patience)
        XCTAssertEqual(PBApplicationSettings.diffContextLines, 7)
        XCTAssertEqual(PBApplicationSettings.diffFontSize, 15)
        XCTAssertEqual(
            controls(in: diff).compactMap { $0 as? NSTextField }
                .first { $0.accessibilityIdentifier() == "DiffContextValue" }?.stringValue,
            "7 lines"
        )
        XCTAssertEqual(
            controls(in: diff).compactMap { $0 as? NSTextField }
                .first { $0.accessibilityIdentifier() == "DiffFontSizeValue" }?.stringValue,
            "15 pt"
        )
    }

    func testDiffCommandOptionsHonorWhitespacePreference() {
        let restoreWhitespacePreference = preservePersistentDefault(forKey: "PBShowWhitespaceDifferences")
        defer { restoreWhitespacePreference() }

        UserDefaults.standard.set(true, forKey: "PBShowWhitespaceDifferences")
        XCTAssertFalse(PBDiffCommandOptions.arguments.contains("--ignore-all-space"))

        UserDefaults.standard.set(false, forKey: "PBShowWhitespaceDifferences")
        XCTAssertTrue(PBDiffCommandOptions.arguments.contains("--ignore-all-space"))
    }

    func testReadOnlyWhitespacePreferencePreservesApplicableStagingPatches() throws {
        let restore = preservePersistentDefault(forKey: "PBShowWhitespaceDifferences")
        defer { restore() }
        try withTemporaryDirectory { directory in
            try runGit(["init", "--quiet", "--initial-branch=main"], in: directory)
            try runGit(["config", "user.name", "GitX Test"], in: directory)
            try runGit(["config", "user.email", "gitx-tests@example.invalid"], in: directory)
            try runGit(["config", "commit.gpgsign", "false"], in: directory)
            try runGit(["config", "core.hooksPath", "/dev/null"], in: directory)
            let file = directory.appendingPathComponent("tracked.txt")
            try "let value = 1\nlet second = 2\n".write(to: file, atomically: true, encoding: .utf8)
            try runGit(["add", "--all"], in: directory)
            try runGit(["commit", "--quiet", "-m", "initial"], in: directory)
            let repository = try PBGitRepository(url: directory)
            let service = PBIndexMutationService(repository: repository)
            try "let value  = 1\nlet second = 2\n".write(to: file, atomically: true, encoding: .utf8)
            for showWhitespace in [true, false] {
                UserDefaults.standard.set(showWhitespace, forKey: "PBShowWhitespaceDifferences")
                let readOnly = try capturedGit(["diff"] + PBDiffCommandOptions.arguments + ["--", "tracked.txt"], in: directory)
                XCTAssertEqual(readOnly.isEmpty, !showWhitespace)
                var error: NSError?
                let patch = try XCTUnwrap(service.diff(
                    forPath: "tracked.txt", status: 1, hasStagedChanges: false,
                    staged: false, parentTree: "HEAD", contextLines: 3, error: &error
                ))
                XCTAssertNil(error)
                XCTAssertTrue(patch.contains("+let value  = 1"))
                XCTAssertTrue(service.applyPatch(patch, stage: true, reverse: false, error: &error))
                XCTAssertNil(error)
                XCTAssertTrue(try capturedGit(["diff", "--cached"], in: directory).contains("+let value  = 1"))
                try runGit(["reset", "--quiet", "HEAD", "--", "tracked.txt"], in: directory)
            }
            try "let value  = 1\nlet second = 3\n".write(to: file, atomically: true, encoding: .utf8)
            let mixed = try capturedGit(["diff"] + PBDiffCommandOptions.arguments + ["--", "tracked.txt"], in: directory)
            XCTAssertTrue(mixed.contains("+let second = 3"))
        }
    }

    private func capturedGit(_ arguments: [String], in directory: URL) throws -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.arguments = arguments
        task.currentDirectoryURL = directory
        task.environment = RepositoryTestGitEnvironment.isolated()
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw NSError(domain: "GitXRecoveryGit", code: Int(task.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self),
            ])
        }
        return String(decoding: data, as: UTF8.self)
    }

    func testDockIconChoicesRenderAndApplyImmediately() throws {
        let restoreIconStyle = preservePersistentDefault(forKey: "PBApplicationIconStyle")
        let originalApplicationIcon = NSApplication.shared.applicationIconImage
        defer {
            restoreIconStyle()
            NSApplication.shared.applicationIconImage = originalApplicationIcon
        }

        PBApplicationSettings.applicationIconStyle = .plusEyes
        PBApplicationIconController.applySelectedIcon()
        let plusEyesDockImage = NSApplication.shared.applicationIconImage?.tiffRepresentation
        let pane = PBSettingsViewFactory.dockIconView()
        let buttons = controls(in: pane).compactMap { $0 as? NSButton }
            .filter { $0.action == NSSelectorFromString("applicationIconChanged:") }
        XCTAssertEqual(buttons.count, 4)
        XCTAssertEqual(
            Set(buttons.map(\.tag)),
            Set(PBApplicationIconStyle.plusEyes.rawValue ... PBApplicationIconStyle.mixedDiff.rawValue)
        )

        let styles: [PBApplicationIconStyle] = [.plusEyes, .bracketed, .cursor, .mixedDiff]
        let renderedIcons = try styles.map { style -> Data in
            let image = PBApplicationIconController.image(for: style)
            XCTAssertEqual(image.size, NSSize(width: 512, height: 512))
            return try XCTUnwrap(image.tiffRepresentation)
        }
        XCTAssertEqual(Set(renderedIcons).count, styles.count, "Each choice should render a distinct robot face")

        let mixedDiffButton = try XCTUnwrap(
            buttons.first { $0.tag == PBApplicationIconStyle.mixedDiff.rawValue }
        )
        mixedDiffButton.performClick(nil)

        XCTAssertEqual(PBApplicationSettings.applicationIconStyle, .mixedDiff)
        XCTAssertEqual(buttons.filter { $0.state == .on }, [mixedDiffButton])
        XCTAssertNotEqual(
            NSApplication.shared.applicationIconImage?.tiffRepresentation,
            plusEyesDockImage,
            "Selecting another robot face should replace the current Dock image"
        )
    }

    func testTerminalLaunchArgumentsTokenizationAndCustomExecution() throws {
        let keys = [
            "PBTerminalBundleIdentifier", "PBTerminalInitialCommand",
            "PBCustomTerminalExecutable", "PBCustomTerminalArguments",
        ]
        let restorers = keys.map { preservePersistentDefault(forKey: $0) }
        defer { restorers.reversed().forEach { $0() } }
        let launcher = PBTerminalLauncher.shared

        XCTAssertEqual(
            launcher.argumentTokens("alpha 'two words' \"three words\" escaped\\ value trailing\\"),
            ["alpha", "two words", "three words", "escaped value", "trailing\\"]
        )
        XCTAssertEqual(
            launcher.launchArguments(identifier: "com.mitchellh.ghostty", directory: "/tmp/repo", command: "git status"),
            ["--working-directory=/tmp/repo", "-e", "/bin/zsh", "-lc", "git status"]
        )
        XCTAssertEqual(
            launcher.launchArguments(identifier: "dev.warp.Warp-Stable", directory: "/tmp/repo", command: ""),
            ["--new-window", "--cwd", "/tmp/repo"]
        )
        XCTAssertEqual(
            launcher.launchArguments(identifier: "com.github.wez.wezterm", directory: "/tmp/repo", command: ""),
            ["start", "--cwd", "/tmp/repo", "--always-new-process"]
        )
        XCTAssertEqual(
            launcher.launchArguments(identifier: "net.kovidgoyal.kitty", directory: "/tmp/repo", command: ""),
            ["--directory", "/tmp/repo"]
        )
        XCTAssertEqual(
            launcher.launchArguments(identifier: "org.alacritty", directory: "/tmp/repo", command: ""),
            ["--working-directory", "/tmp/repo"]
        )
        XCTAssertTrue(launcher.launchArguments(identifier: "unknown", directory: "/tmp/repo", command: "").isEmpty)
        XCTAssertEqual(
            launcher.customArguments(
                template: "--cwd '{directory}' --command \"{command}\"",
                directory: "/tmp/repository with spaces",
                command: "git status --short"
            ),
            ["--cwd", "/tmp/repository with spaces", "--command", "git status --short"]
        )

        PBApplicationSettings.terminalBundleIdentifier = "custom"
        PBApplicationSettings.terminalInitialCommand = "git status"
        PBApplicationSettings.customTerminalExecutable = "/usr/bin/true"
        PBApplicationSettings.customTerminalArguments = "--cwd '{directory}' --command \"{command}\""
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitX terminal repository \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        launcher.open(directory: directory, presenting: nil)

        let parentWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        launcher.completeApplicationLaunch(
            error: NSError(
                domain: "TerminalLauncherTests",
                code: 42,
                userInfo: [NSLocalizedDescriptionKey: "launch failed"]
            ),
            presenting: parentWindow
        )
        XCTAssertNotNil(parentWindow.attachedSheet)
        dismissAttachedSheet(from: parentWindow)
        launcher.completeApplicationLaunch(error: nil, presenting: nil)

        PBApplicationSettings.customTerminalExecutable = "relative/path"
        launcher.open(directory: directory, presenting: parentWindow)
        XCTAssertNotNil(parentWindow.attachedSheet)
        dismissAttachedSheet(from: parentWindow)
    }

    func testKittyNonEmptyCommandUsesPositionalArguments() {
        XCTAssertEqual(
            PBTerminalLauncher.shared.launchArguments(
                identifier: "net.kovidgoyal.kitty",
                directory: "/tmp/repo",
                command: "git status"
            ),
            ["--directory", "/tmp/repo", "/bin/zsh", "-lc", "git status"]
        )
    }

    func testRaycastManagedScriptsInstallUpdateAndRemove() throws {
        let restoreDirectory = preservePersistentDefault(forKey: "PBRaycastScriptsDirectory")
        defer { restoreDirectory() }
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitXRaycast-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        PBApplicationSettings.raycastScriptsDirectory = directory.path
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 240), styleMask: .titled, backing: .buffered, defer: false)

        PBIntegrationManager.shared.installRaycastScripts(presenting: window)
        dismissAttachedSheet(from: window)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.lastPathComponent.hasPrefix("gitx-raycast-") }.count, 4)
        for file in files {
            let contents = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(contents.contains("# GitX checksum:"))
            let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(permissions?.intValue, 0o755)
        }

        PBIntegrationManager.shared.installRaycastScripts(presenting: window)
        dismissAttachedSheet(from: window)
        let modifiedScript = directory.appendingPathComponent("gitx-raycast-open-repository.sh")
        try (String(contentsOf: modifiedScript, encoding: .utf8) + "\n# user customization\n")
            .write(to: modifiedScript, atomically: true, encoding: .utf8)
        let malformedScript = directory.appendingPathComponent("gitx-raycast-start-clone.sh")
        try "#!/bin/zsh\n# GitX checksum: malformed\nopen -b me.haroldmartin.HalfDark\n"
            .write(to: malformedScript, atomically: true, encoding: .utf8)
        let alteredChecksumScript = directory.appendingPathComponent("gitx-raycast-show-recents.sh")
        let alteredChecksum = try String(contentsOf: alteredChecksumScript, encoding: .utf8)
            .replacingOccurrences(of: "# GitX checksum: ", with: "# GitX checksum: 0")
        try alteredChecksum.write(to: alteredChecksumScript, atomically: true, encoding: .utf8)
        let userScript = directory.appendingPathComponent("gitx-raycast-personal-command.sh")
        try "#!/bin/zsh\necho personal\n".write(to: userScript, atomically: true, encoding: .utf8)
        PBIntegrationManager.shared.removeRaycastScripts(presenting: window)
        dismissAttachedSheet(from: window)
        XCTAssertEqual(
            try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)),
            Set([
                "gitx-raycast-open-repository.sh",
                "gitx-raycast-personal-command.sh",
                "gitx-raycast-show-recents.sh",
                "gitx-raycast-start-clone.sh",
            ])
        )

        PBApplicationSettings.raycastScriptsDirectory = ""
        PBIntegrationManager.shared.removeRaycastScripts(presenting: window)
    }

    func testRaycastScriptCatalogTargetsAnApplicationPathInsteadOfABundleIdentifier() throws {
        let scripts = PBRaycastScriptCatalog.scriptContents(forApplicationPath: "/Applications/Half Dark.app")

        XCTAssertEqual(
            Set(scripts.keys),
            ["open-repository.sh", "open-finder.sh", "show-recents.sh", "start-clone.sh"]
        )
        for (filename, contents) in scripts {
            XCTAssertTrue(contents.contains("APP='/Applications/Half Dark.app'"), filename)
            XCTAssertFalse(
                contents.contains("open -b "),
                "\(filename) must not launch GitX by an identifier another bundle can claim"
            )
            XCTAssertFalse(
                contents.contains("\\\""),
                "\(filename) must not emit backslash-escaped quotes, which the shell reads literally"
            )
            XCTAssertTrue(
                contents.contains("[ -x \"$candidate/Contents/Resources/gitx\" ] || continue"),
                "\(filename) must reject a Spotlight match that does not contain the gitx tool"
            )
            XCTAssertTrue(
                contents.contains(
                    "The embedded Half Dark command-line tool could not be found or is not executable. " +
                        "Reinstall the Raycast commands from Half Dark Settings."
                ),
                "\(filename) must describe every route to the missing-tool failure"
            )
        }
        let openRepository = try XCTUnwrap(scripts["open-repository.sh"])
        let openFinder = try XCTUnwrap(scripts["open-finder.sh"])
        let showRecents = try XCTUnwrap(scripts["show-recents.sh"])
        let startClone = try XCTUnwrap(scripts["start-clone.sh"])
        XCTAssertTrue(openRepository.contains("\"$APP/Contents/Resources/gitx\" \"$1\""))
        XCTAssertTrue(openRepository.contains("# @raycast.argument1 { \"type\": \"text\", \"placeholder\": \"Repository path\" }"))
        XCTAssertTrue(openFinder.contains("tell application \"Finder\" to POSIX path"))
        XCTAssertTrue(showRecents.contains("open -a \"$APP\" --args --welcome"))
        XCTAssertTrue(startClone.contains("open -a \"$APP\" --args --clone"))
    }

    func testRaycastScriptCatalogQuotesApplicationPathsContainingShellMetacharacters() throws {
        let scripts = PBRaycastScriptCatalog.scriptContents(forApplicationPath: "/Volumes/Ben's Disk/Git X.app")

        let openRepository = try XCTUnwrap(scripts["open-repository.sh"])
        XCTAssertTrue(openRepository.contains("APP='/Volumes/Ben'\\''s Disk/Git X.app'"))
        XCTAssertEqual(PBRaycastScriptCatalog.shellQuoted("$(rm -rf ~)"), "'$(rm -rf ~)'")
        XCTAssertEqual(PBRaycastScriptCatalog.shellQuoted("it's"), "'it'\\''s'")
    }

    func testManagedRaycastScriptPreservesCarriageReturnInTheApplicationPath() throws {
        let scripts = PBRaycastScriptCatalog.scriptContents(forApplicationPath: "/Applications/Half\rDark.app")
        let script = try XCTUnwrap(scripts["open-repository.sh"])
        XCTAssertTrue(script.contains(#"APP='/Applications/Half'$'\r''Dark.app'"#))
    }

    func testRaycastScriptsAreValidZshPrograms() throws {
        try withTemporaryDirectory { directory in
            for (filename, contents) in PBRaycastScriptCatalog.scriptContents(
                forApplicationPath: "/Volumes/Ben's Disk/Git X.app"
            ) {
                let script = directory.appendingPathComponent(filename)
                try contents.write(to: script, atomically: true, encoding: .utf8)

                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-n", script.path]
                let errors = Pipe()
                process.standardError = errors
                try process.run()
                let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()

                XCTAssertEqual(process.terminationStatus, 0, "\(filename) is not valid zsh: \(message)")
            }
        }
    }

    func testRaycastRepositoryScriptForwardsItsArgumentToTheEmbeddedCommandLineTool() throws {
        try withTemporaryDirectory { directory in
            let application = directory.appendingPathComponent("Ben's Git X.app", isDirectory: true)
            let resources = application.appendingPathComponent("Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let tool = resources.appendingPathComponent("gitx")
            try "#!/bin/sh\nprintf 'gitx:%s' \"$1\"\n".write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

            let scripts = PBRaycastScriptCatalog.scriptContents(forApplicationPath: application.path)
            let contents = try XCTUnwrap(scripts["open-repository.sh"])
            let script = directory.appendingPathComponent("open-repository.sh")
            try contents.write(to: script, atomically: true, encoding: .utf8)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [script.path, "/tmp/some repository"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "gitx:/tmp/some repository")
        }
    }

    func testManagedScriptChecksumPolicyGeneratesAndValidatesManagedScripts() {
        let body = "#!/bin/zsh\n# @raycast.title Open GitX\necho ready\n"

        let managed = PBManagedScriptChecksumPolicy.managedScript(for: body)

        XCTAssertTrue(managed.hasPrefix("#!/bin/zsh\n# GitX checksum: "))
        XCTAssertTrue(PBManagedScriptChecksumPolicy.hasValidChecksum(for: managed))
    }

    func testManagedScriptChecksumPolicyCanonicalizesSupportedLineEndings() {
        let body = "#!/bin/zsh\n# @raycast.title Open GitX\necho ready\n"
        let managed = PBManagedScriptChecksumPolicy.managedScript(for: body)
        let lineEndingVariants = [
            managed,
            managed.replacingOccurrences(of: "\n", with: "\r\n"),
            managed.replacingOccurrences(of: "\n", with: "\r"),
        ]

        for variant in lineEndingVariants {
            XCTAssertTrue(PBManagedScriptChecksumPolicy.hasValidChecksum(for: variant))
        }
        XCTAssertEqual(
            PBManagedScriptChecksumPolicy.managedScript(
                for: body.replacingOccurrences(of: "\n", with: "\r\n")
            ),
            managed
        )
        XCTAssertEqual(
            PBManagedScriptChecksumPolicy.managedScript(
                for: body.replacingOccurrences(of: "\n", with: "\r")
            ),
            managed
        )
    }

    func testManagedScriptChecksumPolicyRejectsTamperedAndMalformedScripts() {
        let body = "#!/bin/zsh\n# @raycast.title Open GitX\necho ready\n"
        let managed = PBManagedScriptChecksumPolicy.managedScript(for: body)
        let tamperedBody = managed.replacingOccurrences(of: "echo ready", with: "echo changed")
        let tamperedChecksum = managed.replacingOccurrences(
            of: "# GitX checksum: ",
            with: "# GitX checksum: 0"
        )

        XCTAssertFalse(PBManagedScriptChecksumPolicy.hasValidChecksum(for: tamperedBody))
        XCTAssertFalse(PBManagedScriptChecksumPolicy.hasValidChecksum(for: tamperedChecksum))
        XCTAssertFalse(PBManagedScriptChecksumPolicy.hasValidChecksum(for: ""))
        XCTAssertFalse(PBManagedScriptChecksumPolicy.hasValidChecksum(for: "#!/bin/zsh\necho unmanaged\n"))
        XCTAssertFalse(
            PBManagedScriptChecksumPolicy.hasValidChecksum(
                for: "#!/bin/zsh\n# GitX checksum: missing-body"
            )
        )
    }

    func testRaycastManagedScriptRemovalAcceptsLineEndingOnlyChanges() throws {
        let restoreDirectory = preservePersistentDefault(forKey: "PBRaycastScriptsDirectory")
        defer { restoreDirectory() }
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitXRaycast-LineEndings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        PBApplicationSettings.raycastScriptsDirectory = directory.path
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )

        PBIntegrationManager.shared.installRaycastScripts(presenting: window)
        dismissAttachedSheet(from: window)
        let crlfScript = directory.appendingPathComponent("gitx-raycast-open-repository.sh")
        let classicMacScript = directory.appendingPathComponent("gitx-raycast-open-finder.sh")
        let crlfContents = try String(contentsOf: crlfScript, encoding: .utf8)
            .replacingOccurrences(of: "\n", with: "\r\n")
        let classicMacContents = try String(contentsOf: classicMacScript, encoding: .utf8)
            .replacingOccurrences(of: "\n", with: "\r")
        try crlfContents.write(to: crlfScript, atomically: true, encoding: .utf8)
        try classicMacContents.write(to: classicMacScript, atomically: true, encoding: .utf8)

        PBIntegrationManager.shared.removeRaycastScripts(presenting: window)
        dismissAttachedSheet(from: window)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testRecentRepositoryStorePersistsReplacesAndRemovesEntries() {
        let restore = preservePersistentDefault(forKey: "PBRecentRepositories")
        defer { restore() }
        UserDefaults.standard.set([], forKey: "PBRecentRepositories")
        let first = URL(fileURLWithPath: "/tmp/GitX-Recent-First")
        let second = URL(fileURLWithPath: "/tmp/GitX-Recent-Second")
        let store = PBRecentRepositoryStore.shared

        store.record(first)
        XCTAssertTrue(recentRepositoryPaths().contains(first.path))
        store.replace(first, with: second)
        XCTAssertFalse(recentRepositoryPaths().contains(first.path))
        XCTAssertTrue(recentRepositoryPaths().contains(second.path))
        store.remove(second)
        XCTAssertFalse(recentRepositoryPaths().contains(second.path))
    }

    func testRecentRepositoryStoreSortsTiedDatesByPath() {
        let restore = preservePersistentDefault(forKey: "PBRecentRepositories")
        defer { restore() }
        let tiedDate = Date(timeIntervalSince1970: 1000)
        let first = URL(fileURLWithPath: "/tmp/GitX-Recent-A")
        let second = URL(fileURLWithPath: "/tmp/GitX-Recent-B")
        let newest = URL(fileURLWithPath: "/tmp/GitX-Recent-Newest")
        UserDefaults.standard.set(
            [
                ["path": second.path, "lastOpened": tiedDate],
                ["path": first.path, "lastOpened": tiedDate],
            ],
            forKey: "PBRecentRepositories"
        )

        PBRecentRepositoryStore.shared.record(newest)
        let expectedPaths = [newest.path, first.path, second.path]
        let paths = recentRepositoryPaths()
        XCTAssertEqual(paths.first, newest.path)
        XCTAssertEqual(paths.filter(Set(expectedPaths).contains), expectedPaths)
    }

    func testHighlightingThemesAndPlainFallbackFont() {
        let restoreTheme = preservePersistentDefault(forKey: "PBSyntaxTheme")
        let restoreFont = preservePersistentDefault(forKey: "PBDiffFontName")
        let restoreSize = preservePersistentDefault(forKey: "PBDiffFontSize")
        defer {
            restoreSize()
            restoreFont()
            restoreTheme()
        }
        for theme in [PBSyntaxTheme.xcode, .github] {
            PBApplicationSettings.syntaxTheme = theme
            XCTAssertEqual(PBHighlighting.highlightedString(forText: "let value = 1", path: "File.swift").string, "let value = 1")
        }
        PBApplicationSettings.syntaxTheme = .plain
        PBApplicationSettings.diffFontName = "Definitely Not A Font"
        PBApplicationSettings.diffFontSize = 13
        let plain = PBHighlighting.highlightedString(forText: "plain", path: "File.swift")
        XCTAssertEqual(plain.string, "plain")
        XCTAssertNotNil(plain.attribute(.font, at: 0, effectiveRange: nil))
        XCTAssertNotNil(PBNativeContentView(frame: NSRect(x: 0, y: 0, width: 320, height: 200)).textView.font)
    }

    func testPatchExportNamingRevisionAndSeriesPolicies() {
        XCTAssertEqual(
            PBCommitPatchExportPolicy.filenames(forSubjects: ["Add Café / Toolbar", "!!!"]),
            ["0001-add-cafe-toolbar.patch", "0002-commit.patch"]
        )
        XCTAssertEqual(PBCommitPatchExportPolicy.safeFilename(forSubject: String(repeating: "A", count: 100)).count, 80)
        XCTAssertEqual(
            PBCommitPatchExportPolicy.revision(forOldestSHA: "old", newestSHA: "new", oldestIsRoot: false),
            "old^..new"
        )
        XCTAssertEqual(
            PBCommitPatchExportPolicy.revision(forOldestSHA: "old", newestSHA: "new", oldestIsRoot: true),
            "new"
        )
        XCTAssertTrue(PBCommitPatchExportPolicy.series(output: "old\nnew\n", matchesSHAs: ["old", "new"]))
        XCTAssertFalse(PBCommitPatchExportPolicy.series(output: "new\nold\n", matchesSHAs: ["old", "new"]))
    }

    func testHistoryStateNestedSelectionAndOverflowBoundaries() {
        let coordinator = PBHistoryStateCoordinator()
        let repository = PBGitRepository()
        let working = PBUncommittedChanges(repository: repository)
        XCTAssertTrue(coordinator.normalizedSelection([working, working]).first === working)
        XCTAssertEqual(coordinator.detailMode(current: .tree, selectionCount: 2), .details)
        XCTAssertEqual(coordinator.detailMode(current: .tree, selectionCount: 1), .tree)
        XCTAssertEqual(coordinator.detailMode(current: .flow, selectionCount: 2), .flow)
        XCTAssertEqual(coordinator.detailMode(persistedIndex: 2), .flow)
        XCTAssertEqual(coordinator.detailMode(persistedIndex: 7), .details)
        XCTAssertEqual(coordinator.detailMode(persistedIndex: -1), .details)

        let presentation = coordinator.branchFilterPresentation(
            simpleBranch: true,
            filter: 1,
            selectedTitle: "origin/main",
            remote: true
        )
        XCTAssertEqual(presentation.localTitle, "Remote")
        XCTAssertTrue(presentation.allEnabled)

        let leaf = TreeFixture(fullPath: "Sources/App.swift", path: "App.swift")
        let folder = TreeFixture(fullPath: "Sources", path: "Sources", children: [leaf])
        coordinator.saveFileBrowserSelection(selectedObjects: [leaf], hasContent: true)
        XCTAssertEqual(coordinator.treeSelectionIndexPath(children: [folder], treeMode: true), IndexPath(indexes: [0, 0]))
        XCTAssertEqual(
            coordinator.adjustedScrollRow(selectionRow: Int.max - 1, oldRow: 0, visibleRows: 3, contentCount: 4),
            3
        )
        XCTAssertEqual(coordinator.adjustedScrollRow(selectionRow: 4, oldRow: 1, visibleRows: 3, contentCount: 10), 6)
    }

    func testHistoryTreeSelectionFallsBackWhenARememberedPathDisappears() {
        let coordinator = PBHistoryStateCoordinator()
        let leaf = TreeFixture(fullPath: "Sources/App.swift", path: "App.swift")
        coordinator.saveFileBrowserSelection(selectedObjects: [leaf], hasContent: true)
        let replacement = TreeFixture(fullPath: "README.md", path: "README.md")
        XCTAssertEqual(coordinator.treeSelectionIndexPath(children: [replacement], treeMode: true), IndexPath(index: 0))
        let emptyFolder = TreeFixture(fullPath: "Sources", path: "Sources")
        XCTAssertEqual(coordinator.treeSelectionIndexPath(children: [emptyFolder, replacement], treeMode: true), IndexPath(index: 0))
        XCTAssertNil(coordinator.treeSelectionIndexPath(children: [], treeMode: true))
        XCTAssertNil(coordinator.treeSelectionIndexPath(children: [replacement], treeMode: false))
    }

    private func controls(in view: NSView) -> [NSControl] {
        var result = view.subviews.compactMap { $0 as? NSControl }
        for child in view.subviews {
            result.append(contentsOf: controls(in: child))
        }
        return result
    }

    private func recentRepositoryPaths() -> [String] {
        (UserDefaults.standard.array(forKey: "PBRecentRepositories") as? [[String: Any]] ?? [])
            .compactMap { $0["path"] as? String }
    }

    private func triggerSettingsAction(
        _ actionName: String,
        in view: NSView,
        configure: (NSControl) -> Void
    ) throws {
        let selector = NSSelectorFromString(actionName)
        let control = try XCTUnwrap(controls(in: view).first { $0.action == selector })
        configure(control)
        _ = control.target?.perform(selector, with: control)
    }

    private func dismissAttachedSheet(from window: NSWindow) {
        guard let sheet = window.attachedSheet else { return }
        window.endSheet(sheet)
        sheet.orderOut(nil)
    }
}
