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
    private static let recentDestinationKey = "PBRecentCloneDestination"

    private var savedRecentDestination: String?
    private var scratch: URL!
    private var source: ReflogGitFixture!

    override func setUp() async throws {
        try await super.setUp()
        // Opening a clone waits for Git discovery, so finish it first.
        let gitPath = try await PBGitBinary.whenAvailable()
        XCTAssertFalse(gitPath.isEmpty)
        savedRecentDestination = PBGitDefaults.recentCloneDestination()
        scratch = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXClone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        source = try ReflogGitFixture()
    }

    override func tearDown() async throws {
        if let scratch {
            for document in documents(under: scratch) {
                close(document)
            }
            try? FileManager.default.removeItem(at: scratch)
        }
        source?.remove()
        // App-hosted tests share the real defaults domain, so put the user's value back.
        PBApplicationComposition.shared().applicationPreferences.setObject(savedRecentDestination, forKey: Self.recentDestinationKey)
        try await super.tearDown()
    }

    func testCloneRequiresASourceAndADestination() throws {
        let panel = try makePanel()
        defer { panel.close() }

        panel.repositoryURL.stringValue = ""
        panel.destinationPath.stringValue = scratch.appendingPathComponent("clone").path
        panel.clone(nil)
        XCTAssertEqual(panel.errorMessage.stringValue, "Repository URL is required")

        panel.repositoryURL.stringValue = source.url.path
        panel.destinationPath.stringValue = ""
        panel.clone(nil)
        XCTAssertEqual(panel.errorMessage.stringValue, "Destination path is required")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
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

    func testANonEmptyDestinationIsReportedAndLeftAlone() async throws {
        let destination = scratch.appendingPathComponent("occupied")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try "keep\n".write(to: destination.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)
        let panel = try makePanel()
        defer { panel.close() }
        panel.showWindow(nil)
        panel.repositoryURL.stringValue = source.url.path
        panel.destinationPath.stringValue = destination.path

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

    // MARK: - Helpers

    private func makePanel() throws -> PBCloneRepositoryPanel {
        let panel = try XCTUnwrap(PBCloneRepositoryPanel.panel() as? PBCloneRepositoryPanel)
        _ = panel.window
        return panel
    }

    @MainActor
    private final class CloneRun {
        var finished = false
        var neededAnEvent = false
    }

    /// Starts `body` from a run-loop timer and waits until it returns. A window
    /// still modal 10 s later gets one event, so the test can finish, and fails
    /// it: the progress window must not wait for the user to move the mouse.
    private func runClone(_ body: @escaping @MainActor () -> Void) async throws {
        let run = CloneRun()
        let start = Timer(timeInterval: 0, repeats: false) { _ in
            // swift6-safety-justification: timers on the main run loop fire on the main thread.
            MainActor.assumeIsolated {
                body()
                run.finished = true
            }
        }
        let watchdog = Timer(timeInterval: 10, repeats: false) { _ in
            // swift6-safety-justification: timers on the main run loop fire on the main thread.
            MainActor.assumeIsolated {
                guard !run.finished else { return }
                run.neededAnEvent = true
                Self.postWakeEvent()
            }
        }
        RunLoop.main.add(start, forMode: .common)
        RunLoop.main.add(watchdog, forMode: .common)
        defer { watchdog.invalidate() }
        try await waitUntil("the clone and its progress window finish", timeout: 60) { run.finished }
        XCTAssertFalse(run.neededAnEvent, "The progress window stayed up until another event arrived")
        XCTAssertFalse(
            NSApp.windows.contains { $0.windowController is PBRemoteProgressSheet && $0.isVisible },
            "The progress window closes with the clone"
        )
    }

    private static func postWakeEvent() {
        guard let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
            subtype: 0, data1: 0, data2: 0
        ) else { return }
        NSApp.postEvent(event, atStart: false)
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
