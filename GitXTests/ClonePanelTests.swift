import AppKit
@testable import GitX
import XCTest

/// Drives the Clone panel end to end against local fixture repositories. The
/// panel's progress window runs app-modal, so `clone(_:)` returns only after
/// the clone has finished and the panel has handled its result. Clones start
/// from the run loop, as a click does: a modal loop entered from inside a
/// main-queue job (an async test's body) cannot run the main queue, where the
/// panel learns that Git finished.
@MainActor
final class ClonePanelTests: XCTestCase {
    private var recentLists: RecentListsSnapshot?
    private var scratch: URL!
    private var source: ReflogGitFixture!

    override func setUp() async throws {
        try await super.setUp()
        // First, before anything that can throw: tearDown restores the
        // user's recent lists only from a snapshot taken here.
        recentLists = RecentListsSnapshot()
        scratch = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXClone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        source = try ReflogGitFixture()
        // Opening a clone waits for Git discovery, so finish it first.
        let gitPath = try await PBGitBinary.whenAvailable()
        XCTAssertFalse(gitPath.isEmpty)
    }

    override func tearDown() async throws {
        if let scratch {
            for document in documents(under: scratch) {
                close(document)
            }
        }
        // App-hosted tests share the real defaults domain and recent lists
        // with the user's copy of the app, so take out what the clones added.
        recentLists?.restore(removingEntriesUnder: [scratch, source?.url].compactMap(\.self))
        if let scratch {
            try? FileManager.default.removeItem(at: scratch)
        }
        source?.remove()
        try await super.tearDown()
    }

    func testRestoringRecentListsKeepsOthersEntriesAndPutsBackWhatATestPushedOut() {
        let restored = RecentListsSnapshot.restored(
            current: ["/fixture/clone", "/user/new", "/user/a"],
            saved: ["/user/a", "/user/b", "/fixture/old"],
            isFixture: { $0.hasPrefix("/fixture/") },
            same: ==
        )

        XCTAssertEqual(restored, ["/user/new", "/user/a", "/user/b"])
    }

    /// An entry missing now was removed on purpose unless a fixture's entry
    /// pushed it out of a full list, which drops its oldest entries.
    func testRestoringRecentListsPutsBackOnlyWhatFixturesPushedOut() {
        func restored(current: [String], saved: [String]) -> [String] {
            RecentListsSnapshot.restored(current: current, saved: saved, isFixture: { $0.hasPrefix("/fixture/") }, same: ==)
        }

        XCTAssertEqual(restored(current: ["/user/new", "/user/a"], saved: ["/user/a", "/user/b"]), ["/user/new", "/user/a"],
                       "With no fixture entry, nothing was pushed out")
        XCTAssertEqual(
            restored(current: ["/fixture/clone", "/user/a", "/user/c"], saved: ["/user/a", "/user/b", "/user/c", "/user/d"]),
            ["/user/a", "/user/c", "/user/d"],
            "One fixture entry pushes out only the oldest entry; one removed before a listed entry stays out"
        )
    }

    /// The wrapper Git runs the real Git by its path, which may hold any
    /// character, a quote included.
    func testTheWrappersGitPathIsOneShellWord() throws {
        for path in ["/usr/bin/git", "/Users/o'brien/My Git/bin/git", "'", "$HOME/`id`/git"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "printf '%s' " + Self.shellQuoted(path)]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), path)
        }
    }

    func testCloneRequiresASourceAndADestination() throws {
        let panel = try makePanel()
        defer { panel.close() }

        try XCTUnwrap(panel.repositoryURL).stringValue = ""
        try XCTUnwrap(panel.destinationPath).stringValue = scratch.appendingPathComponent("clone").path
        panel.clone(nil)
        XCTAssertEqual(panel.errorMessage?.stringValue, "Repository URL is required")

        try XCTUnwrap(panel.repositoryURL).stringValue = source.url.path
        try XCTUnwrap(panel.destinationPath).stringValue = ""
        panel.clone(nil)
        XCTAssertEqual(panel.errorMessage?.stringValue, "Destination path is required")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
    }

    /// The panel suggests the folder the last clone went into.
    func testThePanelStartsInTheLastClonesFolder() throws {
        PBGitDefaults.setRecentCloneDestination(scratch.path)

        let panel = try makePanel()
        defer { panel.close() }

        XCTAssertEqual(panel.destinationPath?.stringValue, scratch.path)
        XCTAssertEqual(panel.errorMessage?.stringValue, "")
    }

    /// Browse… beside the address opens a sheet for choosing one folder
    /// that holds a repository, with "Show hidden files" beneath it; Cancel
    /// leaves the address alone.
    func testBrowsingForTheRepositoryChoosesOneFolder() throws {
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        let window = try XCTUnwrap(panel.window)
        let field = try XCTUnwrap(panel.repositoryURL)
        field.stringValue = source.url.path

        panel.browseRepository(nil)

        let sheet = try XCTUnwrap(window.attachedSheet as? NSOpenPanel)
        XCTAssertEqual(sheet.title, "Browse for git repository")
        XCTAssertEqual(sheet.message, "Select a folder with a git repository")
        XCTAssertEqual(sheet.prompt, "Select")
        XCTAssertFalse(sheet.canChooseFiles)
        XCTAssertTrue(sheet.canChooseDirectories)
        XCTAssertFalse(sheet.allowsMultipleSelection)
        XCTAssertFalse(sheet.canCreateDirectories)
        XCTAssertTrue(sheet.accessoryView === panel.repositoryAccessoryView, "Show hidden files sits under the browser")
        try attachScreenshot(of: sheet, named: "Clone-Browse-Repository-Sheet")
        end(sheet, on: window)
        XCTAssertEqual(field.stringValue, source.url.path, "Cancel keeps the address")
    }

    /// "Show hidden files" under the repository browser shows them there and
    /// hides them again when cleared.
    func testShowHiddenFilesShowsThemInTheRepositoryBrowser() throws {
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        let window = try XCTUnwrap(panel.window)
        let checkbox = try XCTUnwrap(Self.buttons(in: panel.repositoryAccessoryView).first { $0.title == "Show hidden files" })
        panel.browseRepository(nil)
        let sheet = try XCTUnwrap(window.attachedSheet as? NSOpenPanel)
        defer { end(sheet, on: window) }
        XCTAssertFalse(sheet.showsHiddenFiles)

        checkbox.performClick(nil)
        XCTAssertTrue(sheet.showsHiddenFiles, "Ticking it shows hidden files")
        checkbox.performClick(nil)
        XCTAssertFalse(sheet.showsHiddenFiles, "Clearing it hides them again")
    }

    /// Browse… beside the destination opens a sheet for choosing, or making,
    /// the one folder to clone into; Cancel leaves the destination alone.
    func testBrowsingForTheDestinationChoosesOrMakesOneFolder() throws {
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        let window = try XCTUnwrap(panel.window)
        let field = try XCTUnwrap(panel.destinationPath)
        field.stringValue = scratch.path

        panel.browseDestination(nil)

        let sheet = try XCTUnwrap(window.attachedSheet as? NSOpenPanel)
        XCTAssertEqual(sheet.title, "Browse clone destination")
        XCTAssertEqual(sheet.message, "Select a folder to clone the git repository into")
        XCTAssertEqual(sheet.prompt, "Select")
        XCTAssertFalse(sheet.canChooseFiles)
        XCTAssertTrue(sheet.canChooseDirectories)
        XCTAssertFalse(sheet.allowsMultipleSelection)
        XCTAssertTrue(sheet.canCreateDirectories)
        XCTAssertNil(sheet.accessoryView)
        end(sheet, on: window)
        XCTAssertEqual(field.stringValue, scratch.path, "Cancel keeps the destination")
    }

    /// AppleScript and `gitx --clone` without an address or a destination
    /// show no panel and clone nothing.
    func testAScriptedCloneNeedsAnAddressAndADestination() {
        let destination = scratch.appendingPathComponent("clone")

        PBCloneRepositoryPanel.beginCloneRepository(nil, to: destination, isBare: false)
        PBCloneRepositoryPanel.beginCloneRepository("", to: destination, isBare: false)
        PBCloneRepositoryPanel.beginCloneRepository(source.url.path, to: nil, isBare: false)
        PBCloneRepositoryPanel.beginCloneRepository(source.url.path, to: URL(string: "file://"), isBare: false)

        XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0.title == "Clone Git Repository" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCloningALocalRepositoryOpensItAndRemembersItsFolder() async throws {
        let destination = scratch.appendingPathComponent("clone")

        try await runClone {
            PBCloneRepositoryPanel.beginCloneRepository(self.source.url.path, to: destination, isBare: false)
        }

        let document = try await openedDocument(under: destination)
        defer { close(document) }
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: destination), try source.git(["rev-parse", "HEAD"]))
        XCTAssertEqual(try git(["rev-parse", "--is-bare-repository"], in: destination), "false")
        try await waitUntil("the panel remembers the clone's folder") {
            PBGitDefaults.recentCloneDestination() == self.scratch.path
        }
    }

    func testTheBareOptionClonesABareRepository() async throws {
        let destination = scratch.appendingPathComponent("bare.git")

        try await runClone {
            PBCloneRepositoryPanel.beginCloneRepository(self.source.url.path, to: destination, isBare: true)
        }

        let document = try await openedDocument(under: destination)
        defer { close(document) }
        XCTAssertEqual(try git(["rev-parse", "--is-bare-repository"], in: destination), "true")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("tracked.txt").path))
    }

    func testTickingCreateBareRepositoryMakesABareClone() async throws {
        let destination = scratch.appendingPathComponent("ticked.git")
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        let checkbox = try XCTUnwrap(
            Self.buttons(in: panel.window?.contentView).first { $0.title == "Create bare repository" }
        )
        XCTAssertEqual(checkbox.state, .off)
        XCTAssertFalse(panel.isBare)

        checkbox.performClick(nil)
        XCTAssertTrue(panel.isBare, "The checkbox sets the panel's bare option")
        panel.isBare = false
        XCTAssertEqual(checkbox.state, .off, "The checkbox follows the bare option")
        checkbox.performClick(nil)

        try XCTUnwrap(panel.repositoryURL).stringValue = source.url.path
        try XCTUnwrap(panel.destinationPath).stringValue = destination.path
        try await runClone { panel.clone(nil) }

        let document = try await openedDocument(under: destination)
        defer { close(document) }
        XCTAssertEqual(try git(["rev-parse", "--is-bare-repository"], in: destination), "true")
    }

    func testANonEmptyDestinationIsReportedAndLeftAlone() async throws {
        let destination = scratch.appendingPathComponent("occupied")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try "keep\n".write(to: destination.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        try XCTUnwrap(panel.repositoryURL).stringValue = source.url.path
        try XCTUnwrap(panel.destinationPath).stringValue = destination.path

        try await runClone { panel.clone(nil) }

        let window = try XCTUnwrap(panel.window)
        try await waitUntil("the clone's error is presented") { window.attachedSheet != nil }
        let alert = try XCTUnwrap(window.attachedSheet)
        let text = Self.texts(in: alert.contentView).joined(separator: "\n")
        XCTAssertTrue(text.localizedCaseInsensitiveContains("clone"), text)
        window.endSheet(alert)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["keep.txt"])
        XCTAssertTrue(documents(under: destination).isEmpty)
    }

    func testASourcePathWithSpacesClones() async throws {
        let spaced = scratch.appendingPathComponent("source repo")
        try FileManager.default.copyItem(at: source.url, to: spaced)
        let destination = scratch.appendingPathComponent("clone")
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        try XCTUnwrap(panel.repositoryURL).stringValue = spaced.path
        try XCTUnwrap(panel.destinationPath).stringValue = destination.path

        try await runClone { panel.clone(nil) }

        XCTAssertNil(panel.window?.attachedSheet, Self.texts(in: panel.window?.attachedSheet?.contentView).joined(separator: "\n"))
        let document = try await openedDocument(under: destination)
        defer { close(document) }
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: destination), try source.git(["rev-parse", "HEAD"]))
    }

    /// The selected Git here is a wrapper that reports progress, waits until
    /// the test has seen it in the sheet, and then runs the real Git.
    func testTheSheetShowsTheSelectedGitsProgress() async throws {
        let original = try XCTUnwrap(PBGitBinary.path())
        let wrapper = try makePausingGit(realGit: original)
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))
        defer {
            FileManager.default.createFile(atPath: wrapper.path + ".release", contents: nil)
            XCTAssertTrue(PBGitBinary.accept(original) && PBGitBinary.path() == original)
        }
        let destination = scratch.appendingPathComponent("clone")
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        try XCTUnwrap(panel.repositoryURL).stringValue = source.url.path
        try XCTUnwrap(panel.destinationPath).stringValue = destination.path
        let observation = SheetObservation()
        let release = wrapper.path + ".release"
        // The progress window runs app-modal; a common-mode timer still fires.
        let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
            // swift6-safety-justification: timers on the main run loop fire on the main thread.
            guard MainActor.assumeIsolated({ observation.record() }) else { return }
            FileManager.default.createFile(atPath: release, contents: nil)
            timer.invalidate()
        }
        RunLoop.main.add(timer, forMode: .common)

        try await runClone { panel.clone(nil) }
        timer.invalidate()

        XCTAssertEqual(observation.status, "Receiving objects:  50% (1/2)")
        XCTAssertEqual(observation.barValue, 50)
        let image = try XCTUnwrap(observation.image, "The progress window is captured mid-clone")
        let imageView = NSImageView(frame: NSRect(origin: .zero, size: image.size))
        imageView.image = image
        try attachScreenshot(of: imageView, named: "Clone-Progress-Sheet")
        let document = try await openedDocument(under: destination)
        defer { close(document) }
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: destination), try source.git(["rev-parse", "HEAD"]))
    }

    /// Right after launch, Git discovery can still be running when a clone
    /// starts. The panel waits for it rather than failing for want of a Git,
    /// then clones with the Git it found.
    func testACloneWaitsForGitDiscoveryToFinish() async throws {
        let held = try makeHeldClone(recording: false)
        defer { held.release.signal() }
        defer { held.panel.close() }
        let (panel, destination) = (held.panel, held.destination)
        let clonedAtOnce = Flag()

        try await runAppModal("the clone action returns") {
            panel.clone(nil)
            clonedAtOnce.value = FileManager.default.fileExists(atPath: destination.path)
        }

        XCTAssertFalse(clonedAtOnce.value, "The clone waits for Git discovery")
        XCTAssertNil(panel.window?.attachedSheet, "Nothing is reported while discovery runs")
        held.release.signal()
        let document = try await openedDocument(under: destination)
        defer { close(document) }
        XCTAssertEqual(held.discovery.path, held.git.path)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: destination), try source.git(["rev-parse", "HEAD"]))
        try await waitUntil("the progress window closes") {
            !NSApp.windows.contains { $0.windowController is PBRemoteProgressSheet && $0.isVisible }
        }
    }

    /// When discovery finds no Git at all, the panel says so instead of cloning.
    func testACloneWithoutAnyGitSaysWhy() async throws {
        let discovery = GitBinaryDiscovery(preference: { "/nonexistent/git" }, environment: [:], output: { _, _ in nil }, locations: [])
        let (panel, destination) = try makeShownPanel(discovery: discovery)
        defer { panel.close() }

        try await runAppModal("the clone action returns") { panel.clone(nil) }

        let window = try XCTUnwrap(panel.window)
        try await waitUntil("the missing Git is reported") { window.attachedSheet != nil }
        let alert = try XCTUnwrap(window.attachedSheet)
        let text = Self.texts(in: alert.contentView).joined(separator: "\n")
        window.endSheet(alert)
        XCTAssertTrue(text.contains(GitBinaryDiscoveryPolicy.failureDescription), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(documents(under: destination).isEmpty)
    }

    /// Cancel drops a clone that is still waiting for Git discovery: the
    /// app keeps its panel, so a forgotten request would still start Git.
    func testCancellingACloneThatWaitsForGitDiscoveryClonesNothing() async throws {
        let held = try makeHeldClone(recording: true)
        defer { held.release.signal() }
        defer { held.panel.close() }
        let panel = held.panel

        try await runAppModal("the clone action returns") { panel.clone(nil) }
        XCTAssertEqual(panel.cloneButton?.isEnabled, false, "Clone is off while its clone waits")
        try await runAppModal("Cancel returns") { panel.closeCloneRepositoryPanel(nil) }
        XCTAssertEqual(panel.cloneButton?.isEnabled, true, "Cancel drops the waiting clone")
        held.release.signal()
        try await waitForDiscoveryCallbacks(of: held.discovery)

        XCTAssertEqual(try cloneRuns(of: held.git), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.destination.path))
        XCTAssertTrue(documents(under: held.destination).isEmpty)
    }

    /// A second click while the first clone waits for Git discovery adds no
    /// second clone into the same folder.
    func testCloningTwiceWhileGitDiscoveryRunsClonesOnce() async throws {
        let held = try makeHeldClone(recording: true)
        defer { held.release.signal() }
        defer { held.panel.close() }
        let panel = held.panel

        try await runAppModal("both clone actions return") {
            panel.clone(nil)
            panel.clone(nil)
        }
        held.release.signal()
        let document = try await openedDocument(under: held.destination)
        defer { close(document) }
        try await waitForDiscoveryCallbacks(of: held.discovery)

        XCTAssertEqual(try cloneRuns(of: held.git), 1)
        XCTAssertNil(panel.window?.attachedSheet, "No second clone fails into the first one's folder")
        XCTAssertEqual(panel.cloneButton?.isEnabled, true)
    }

    /// `gitx --clone` and AppleScript start a clone right after launch, while
    /// Git discovery runs, from a panel nothing else holds; the clone still
    /// happens once discovery finishes.
    func testAScriptedCloneDuringGitDiscoveryStillClones() async throws {
        let realGit = try XCTUnwrap(PBGitBinary.path())
        let release = DispatchSemaphore(value: 0)
        let discovery = heldDiscovery(of: URL(fileURLWithPath: realGit), until: release)
        defer { release.signal() }
        defer { closeClonePanels() }
        let destination = scratch.appendingPathComponent("clone")

        try await runAppModal("the scripted clone returns") {
            PBCloneRepositoryPanel.beginCloneRepository(self.source.url.path, to: destination, isBare: false, gitDiscovery: discovery)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "The clone waits for Git discovery")
        release.signal()

        let document = try await openedDocument(under: destination)
        defer { close(document) }
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: destination), try source.git(["rev-parse", "HEAD"]))
        try await waitUntil("the progress window closes") {
            !NSApp.windows.contains { $0.windowController is PBRemoteProgressSheet && $0.isVisible }
        }
    }

    /// Half Dark can't open SHA-256 repositories, but Git can clone them; the
    /// clone stays for Terminal and the open explains why it failed.
    func testASha256RepositoryIsClonedAndItsFormatExplained() async throws {
        try GitXTestGitCapabilities.require(objectFormat: "sha256", refFormat: "files")
        let sha256 = scratch.appendingPathComponent("sha256-source")
        try FileManager.default.createDirectory(at: sha256, withIntermediateDirectories: true)
        _ = try git(["init", "--quiet", "--object-format=sha256", "--initial-branch=main"], in: sha256)
        _ = try git(["-c", "user.name=Clone Tests", "-c", "user.email=clone@example.invalid", "commit", "--quiet", "--allow-empty", "-m", "initial"], in: sha256)
        let destination = scratch.appendingPathComponent("clone")
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        try XCTUnwrap(panel.repositoryURL).stringValue = sha256.path
        try XCTUnwrap(panel.destinationPath).stringValue = destination.path

        try await runClone { panel.clone(nil) }

        let window = try XCTUnwrap(panel.window)
        try await waitUntil("the open's error is presented") { window.attachedSheet != nil }
        let alert = try XCTUnwrap(window.attachedSheet)
        let text = Self.texts(in: alert.contentView).joined(separator: "\n")
        window.endSheet(alert)
        XCTAssertTrue(text.contains("Half Dark doesn’t support yet"), text)
        XCTAssertEqual(try git(["rev-parse", "--show-object-format"], in: destination), "sha256")
        XCTAssertTrue(documents(under: destination).isEmpty)
    }

    // MARK: - Progress helpers

    @MainActor
    private final class Flag {
        var value = false
    }

    @MainActor
    private final class SheetObservation {
        var status: String?
        var barValue: Double?
        var image: NSImage?
        private var firstSeen: Date?

        /// Records the progress window once it shows the wrapper's progress,
        /// and releases the clone half a second later, so the window outlasts
        /// the events of its own appearance. An offscreen capture does not
        /// draw the bar's fill; the assertions read its value instead.
        func record() -> Bool {
            guard let sheet = NSApp.windows.first(where: { $0.windowController is PBRemoteProgressSheet && $0.isVisible }),
                  let contentView = sheet.contentView,
                  let bar = ClonePanelTests.progressIndicators(in: contentView).first,
                  let status = ClonePanelTests.texts(in: contentView).first(where: { $0.hasPrefix("Receiving objects") })
            else { return false }
            self.status = status
            barValue = bar.isIndeterminate ? nil : bar.doubleValue
            let firstSeen = firstSeen ?? Date()
            self.firstSeen = firstSeen
            guard Date().timeIntervalSince(firstSeen) >= 0.5 else { return false }
            if let representation = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) {
                contentView.cacheDisplay(in: contentView.bounds, to: representation)
                let image = NSImage(size: contentView.bounds.size)
                image.addRepresentation(representation)
                self.image = image
            }
            return true
        }
    }

    private static func buttons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        return ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons(in: $0) }
    }

    private static func progressIndicators(in view: NSView?) -> [NSProgressIndicator] {
        guard let view else { return [] }
        return ((view as? NSProgressIndicator).map { [$0] } ?? []) + view.subviews.flatMap { progressIndicators(in: $0) }
    }

    /// A clone of the source into `scratch/clone`, filled in on a shown
    /// panel whose Git discovery waits for `release`. Its Git notes each
    /// command it runs when `recording`; otherwise it is the real Git.
    private struct HeldClone {
        let panel: PBCloneRepositoryPanel
        let discovery: GitBinaryDiscovery
        let release: DispatchSemaphore
        let git: URL
        let destination: URL
    }

    private func makeHeldClone(recording: Bool) throws -> HeldClone {
        let realGit = try XCTUnwrap(PBGitBinary.path())
        let git = try recording ? makeRecordingGit(realGit: realGit) : URL(fileURLWithPath: realGit)
        let release = DispatchSemaphore(value: 0)
        let discovery = heldDiscovery(of: git, until: release)
        let (panel, destination) = try makeShownPanel(discovery: discovery)
        return HeldClone(panel: panel, discovery: discovery, release: release, git: git, destination: destination)
    }

    /// A shown panel that waits for `discovery`, filled in to clone the
    /// source into `scratch/clone`. The caller closes it.
    private func makeShownPanel(discovery: GitBinaryDiscovery) throws -> (panel: PBCloneRepositoryPanel, destination: URL) {
        let destination = scratch.appendingPathComponent("clone")
        let panel = try makePanel()
        panel.gitDiscovery = discovery
        panel.showWindow(nil)
        try XCTUnwrap(panel.repositoryURL).stringValue = source.url.path
        try XCTUnwrap(panel.destinationPath).stringValue = destination.path
        return (panel, destination)
    }

    /// A discovery of `git` whose version probe waits for `release`, as
    /// discovery right after launch can.
    private func heldDiscovery(of git: URL, until release: DispatchSemaphore) -> GitBinaryDiscovery {
        GitBinaryDiscovery(preference: { git.path }, environment: [:], output: { _, _ in
            _ = release.wait(timeout: .now() + 30)
            return "git version 2.54.0"
        }, locations: [])
    }

    /// Waits until discovery has called back everything registered before
    /// this, and until any clone that started has finished: the panel starts
    /// its clone from the run loop once discovery calls back.
    private func waitForDiscoveryCallbacks(of discovery: GitBinaryDiscovery) async throws {
        let calledBack = Flag()
        discovery.whenSelectionAvailable { _, _ in
            RunLoop.main.perform(inModes: [.common]) {
                // swift6-safety-justification: RunLoop.main performs its blocks on the main thread.
                MainActor.assumeIsolated { calledBack.value = true }
            }
        }
        try await waitUntil("discovery's callbacks have run") {
            calledBack.value && !NSApp.windows.contains { $0.windowController is PBRemoteProgressSheet && $0.isVisible }
        }
    }

    /// A Git that notes each command it runs in `<git>.log`, then runs the
    /// real Git.
    private func makeRecordingGit(realGit: String) throws -> URL {
        let directory = scratch.appendingPathComponent("recording-git")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let wrapper = directory.appendingPathComponent("git")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$1" >> "$0.log"
        exec \(Self.shellQuoted(realGit)) "$@"

        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return wrapper
    }

    /// How many clones the recording Git `git` has run.
    private func cloneRuns(of git: URL) throws -> Int {
        let log = git.appendingPathExtension("log")
        guard FileManager.default.fileExists(atPath: log.path) else { return 0 }
        return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0 == "clone" }.count
    }

    /// Closes any Clone panel a scripted clone left open.
    private func closeClonePanels() {
        for window in NSApp.windows where window.isVisible && window.title == "Clone Git Repository" {
            window.close()
        }
    }

    /// A Git that reports one progress line for a clone, waits for the test to
    /// release it, then runs the real Git for everything.
    private func makePausingGit(realGit: String) throws -> URL {
        let directory = scratch.appendingPathComponent("pausing-git")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let wrapper = directory.appendingPathComponent("git")
        let script = """
        #!/bin/sh
        if [ "$1" = clone ]; then
          printf 'Receiving objects:  50%% (1/2)\\r' >&2
          i=0
          while [ ! -e "$0.release" ] && [ "$i" -lt 600 ]; do sleep 0.05; i=$((i + 1)); done
        fi
        exec \(Self.shellQuoted(realGit)) "$@"

        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return wrapper
    }

    // MARK: - Helpers

    /// `text` as one POSIX shell word: single-quoted, with each quote it
    /// holds closed, escaped and reopened.
    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Cancels a Browse… sheet and waits until it has gone.
    private func end(_ sheet: NSOpenPanel, on window: NSWindow) {
        window.endSheet(sheet, returnCode: .cancel)
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.attachedSheet == nil }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, "The Browse… sheet closes")
    }

    private func makePanel() throws -> PBCloneRepositoryPanel {
        let panel = PBCloneRepositoryPanel.panel()
        _ = panel.window
        return panel
    }

    /// Runs a clone as a click would and checks that its progress window
    /// closed with it.
    private func runClone(_ body: @escaping @MainActor () -> Void) async throws {
        try await runAppModal("the clone and its progress window finish", body)
        XCTAssertFalse(
            NSApp.windows.contains { $0.windowController is PBRemoteProgressSheet && $0.isVisible },
            "The progress window closes with the clone"
        )
    }

    private func git(_ arguments: [String], in directory: URL) throws -> String {
        try GitXTestGitFixture.run(arguments, in: directory).standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func documents(under url: URL) -> [NSDocument] {
        let root = url.resolvingSymlinksInPath().path
        return NSDocumentController.shared.documents.filter { document in
            guard let path = document.fileURL?.resolvingSymlinksInPath().path else { return false }
            return path == root || path.hasPrefix(root + "/")
        }
    }

    private func openedDocument(under url: URL) async throws -> NSDocument {
        try await waitUntil("a repository document opens for \(url.lastPathComponent)", timeout: 30) {
            !self.documents(under: url).isEmpty
        }
        return try XCTUnwrap(documents(under: url).first)
    }

    private func close(_ document: NSDocument) {
        if let repositoryDocument = document as? PBGitRepositoryDocument {
            repositoryDocument.repository.revisionList?.cleanup()
            repositoryDocument.repository.revisionList = nil
        }
        document.close()
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 15,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting until \(description)")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func texts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
        return own + view.subviews.flatMap { texts(in: $0) }
    }
}

/// The recent lists a Clone panel test changes, which the test host shares
/// with the user's own copy of the app: the recent clone folder, AppKit's
/// recent documents and Half Dark's recent repositories, which keeps 20.
/// Restoring takes out only what a test added under its own folders and puts
/// back what a test pushed out of a full list, so an entry the user's app
/// adds meanwhile stays, and one the user removes stays out.
@MainActor
private struct RecentListsSnapshot {
    private static let recentDestinationKey = "PBRecentCloneDestination"
    private static let recentRepositoriesKey = "PBRecentRepositories"

    private let recentDestination: String?
    private let recentDocuments: [URL]
    private let recentRepositories: [[String: Any]]?

    init() {
        recentDestination = PBGitDefaults.recentCloneDestination()
        recentDocuments = NSDocumentController.shared.recentDocumentURLs
        recentRepositories = UserDefaults.standard.array(forKey: Self.recentRepositoriesKey) as? [[String: Any]]
    }

    /// `current` without what `isFixture` claims, then the saved entries the
    /// fixture's entries pushed out. A full list drops its oldest entry for
    /// each one added, so only saved entries past the last one still listed
    /// can have been pushed out, at most one for each fixture entry. Any other
    /// missing entry was removed on purpose.
    static func restored<Entry>(
        current: [Entry],
        saved: [Entry],
        isFixture: (Entry) -> Bool,
        same: (Entry, Entry) -> Bool
    ) -> [Entry] {
        let added = current.count(where: isFixture)
        var result = current.filter { !isFixture($0) }
        let lastListed = saved.lastIndex { entry in result.contains { same($0, entry) } }
        let pushedOut = saved[(lastListed.map { $0 + 1 } ?? saved.startIndex)...].filter { entry in
            !isFixture(entry) && !result.contains { same($0, entry) }
        }
        result.append(contentsOf: pushedOut.prefix(added))
        return result
    }

    func restore(removingEntriesUnder roots: [URL]) {
        let rootPaths = roots.map(\.standardizedFileURL.path)
        func isFixture(_ path: String) -> Bool {
            let path = URL(fileURLWithPath: path).standardizedFileURL.path
            return rootPaths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }

        if let current = PBGitDefaults.recentCloneDestination(), isFixture(current) {
            PBApplicationComposition.shared().applicationPreferences.setObject(recentDestination, forKey: Self.recentDestinationKey)
        }

        let controller = NSDocumentController.shared
        let currentDocuments = controller.recentDocumentURLs
        let documents = Self.restored(current: currentDocuments, saved: recentDocuments, isFixture: { isFixture($0.path) }, same: ==)
        if documents != currentDocuments {
            NSLog("[ClonePanelTests] Restoring %ld recent documents", documents.count)
            controller.clearRecentDocuments(nil)
            for url in documents.reversed() {
                controller.noteNewRecentDocumentURL(url)
            }
        }

        let defaults = UserDefaults.standard
        let currentRepositories = defaults.array(forKey: Self.recentRepositoriesKey) as? [[String: Any]]
        func path(_ entry: [String: Any]) -> String {
            entry["path"] as? String ?? ""
        }
        let repositories = Self.restored(
            current: currentRepositories ?? [],
            saved: recentRepositories ?? [],
            isFixture: { isFixture(path($0)) },
            same: { path($0) == path($1) }
        )
        guard repositories.map(path) != (currentRepositories ?? []).map(path) else { return }
        NSLog("[ClonePanelTests] Restoring %ld recent repositories", repositories.count)
        if repositories.isEmpty, recentRepositories == nil {
            defaults.removeObject(forKey: Self.recentRepositoriesKey)
        } else {
            defaults.set(repositories, forKey: Self.recentRepositoriesKey)
        }
    }
}
