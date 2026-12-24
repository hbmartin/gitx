import AppKit
@testable import GitX
import GitXCore
import Synchronization
import XCTest

/// What each read surface shows for a Git LFS pointer: a placeholder or nothing while its object is not downloaded,
/// and the object itself once the local store holds it. `git show` and `git cat-file` never run the smudge filter,
/// so none of this contacts a remote.
@MainActor
// swift6-safety-justification: XCTest's nonisolated setup and teardown enter MainActor synchronously; every fixture access stays on main.
final class LFSPointerPresentationTests: XCTestCase, @unchecked Sendable {
    private static let pointerText = FilePreparationFixture.missingPointer
    private static let placeholder = "Git LFS object not downloaded — 12.4 MB (sha256 28720365…)"
    private static let storedText = "Stored Git LFS content\nsecond line\n"
    private static let storedImage = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02])

    private var directory: URL!
    private var repository: GitXTestGitRepository!

    override nonisolated func setUpWithError() throws {
        try super.setUpWithError()
        // swift6-safety-justification: App-hosted XCTest invokes setup on the main thread, where the repository fixture is MainActor-isolated.
        try MainActor.assumeIsolated { try prepareFixture() }
    }

    override nonisolated func tearDownWithError() throws {
        // swift6-safety-justification: App-hosted XCTest invokes teardown on the main thread, where the repository fixture is MainActor-isolated.
        MainActor.assumeIsolated { removeFixture() }
        try super.tearDownWithError()
    }

    private func prepareFixture() throws {
        directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXLFSPointer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"])
        try ".gitattributes".write(to: directory, contents: "*.bin filter=lfs diff=lfs merge=lfs -text\n*.png filter=lfs diff=lfs merge=lfs -text\n")
        try "model.bin".write(to: directory, contents: Self.pointerText)
        try "assets/logo.png".write(to: directory, contents: Self.pointerText)
        try "notes.txt".write(to: directory, contents: Self.pointerText)
        try "stored/content.bin".write(to: directory, contents: store(Data(Self.storedText.utf8)))
        try "stored/image.png".write(to: directory, contents: store(Self.storedImage))
        // With no filter.lfs configured, Git stores these files as written: the pointer text.
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", "Track LFS pointers"])
        repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
    }

    private func removeFixture() {
        repository?.revisionList?.cleanup()
        repository = nil
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @discardableResult
    private func git(_ arguments: [String]) throws -> String {
        try GitXTestGitFixture.run(arguments, in: directory).standardOutput
    }

    private func store(_ content: Data) throws -> String {
        try FilePreparationFixture.storeLFS(content, in: directory)
    }

    private func headCommit() throws -> PBGitCommit {
        let gitRepository = try XCTUnwrap(repository.gtRepo)
        let object = try XCTUnwrap(try gitRepository.lookUpObject(byRevParse: "HEAD") as? GTCommit)
        return PBGitCommit(repository: repository, andCommit: object)
    }

    private func committedNode(_ path: String) throws -> PBGitTree {
        let root = try PBHistoryTreePresentation(repository: repository).tree(for: headCommit())
        var nodes = try XCTUnwrap(root.children as? [PBGitTree])
        var found: PBGitTree?
        while found == nil, !nodes.isEmpty {
            found = nodes.first { $0.fullPath == path }
            nodes = nodes.flatMap { ($0.children as? [PBGitTree]) ?? [] }
        }
        return try XCTUnwrap(found, path)
    }

    private func exporter() throws -> (QuickLookGitRepositoryDescriptor, String) {
        let descriptor = QuickLookGitRepositoryDescriptor(
            executablePath: "/usr/bin/git",
            gitDirectoryPath: directory.appendingPathComponent(".git").path,
            workingDirectoryPath: directory.path
        )
        return try (descriptor, git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var imageSource: [String: Any] {
        [
            PBNativeImageSourceGitLaunchPathKey: "/usr/bin/git",
            PBNativeImageSourceGitDirectoryKey: directory.appendingPathComponent(".git").path,
            PBNativeImageSourceTaskDirectoryKey: directory.path,
            PBNativeImageSourceRevisionsKey: ["HEAD"],
        ]
    }

    func testHistoryTreeShowsAPlaceholderAndTheContentSizeUntilTheObjectIsDownloaded() throws {
        let model = try committedNode("model.bin")
        XCTAssertEqual(model.contents, Self.placeholder)
        XCTAssertEqual(model.textContents(), Self.placeholder)
        XCTAssertEqual(model.fileSize(), 12_400_000, "The size is the content's, not the pointer's")
        XCTAssertNil(model.tmpFileNameForContents(), "There is nothing to preview")

        let logo = try committedNode("assets/logo.png")
        XCTAssertEqual(logo.textContents(), Self.placeholder, "A placeholder replaces the binary-file message")
    }

    func testHistoryTreeKeepsPointerTextThatGitLFSDoesNotTrack() throws {
        let notes = try committedNode("notes.txt")
        XCTAssertEqual(notes.contents, String(Self.pointerText.dropLast()))
        XCTAssertEqual(notes.textContents(), String(Self.pointerText.dropLast()))
        XCTAssertEqual(notes.fileSize(), Int64(Self.pointerText.utf8.count))
    }

    func testHistoryTreeShowsAndPreviewsAStoredObject() throws {
        let content = try committedNode("stored/content.bin")
        XCTAssertEqual(content.contents, String(Self.storedText.dropLast()))
        XCTAssertEqual(content.textContents(), String(Self.storedText.dropLast()))
        XCTAssertEqual(content.fileSize(), Int64(Self.storedText.utf8.count))
        let preview = try XCTUnwrap(content.tmpFileNameForContents())
        XCTAssertEqual(try String(contentsOfFile: preview, encoding: .utf8), Self.storedText)
    }

    func testFullTreeQuickLookShowsCommittedUntrackedPointerText() throws {
        let previous = PBApplicationSettings.changedFilesOnly
        PBApplicationSettings.changedFilesOnly = false
        defer { PBApplicationSettings.changedFilesOnly = previous }

        let root = try PBHistoryTreePresentation(repository: repository).tree(for: headCommit())
        let nodes = try XCTUnwrap(root.children as? [PBGitTree])
        let notes = try XCTUnwrap(nodes.first { $0.path == "notes.txt" })
        let coordinator = GitX.HistoryExternalPreviews()
        defer { coordinator.close() }
        coordinator.updateSelection([notes], reload: nil)
        var item = coordinator.previewItem(at: 0)
        waitForPreview {
            item = coordinator.previewItem(at: 0)
            return item?.previewItemURL?.lastPathComponent == "notes.txt"
        }
        let url = try XCTUnwrap(item?.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: url), Data(Self.pointerText.utf8))
        withExtendedLifetime(root) {}
    }

    func testHistoryQuickLookShowsALoadingItemBeforeAStoredFile() throws {
        let previous = PBApplicationSettings.changedFilesOnly
        PBApplicationSettings.changedFilesOnly = true
        defer { PBApplicationSettings.changedFilesOnly = previous }
        let controller = try XCTUnwrap(PBGitHistoryController(repository: repository, superController: nil))
        _ = controller.view
        let fileView = try XCTUnwrap(controller.value(forKey: "fileView") as? NSObject)
        let fileLoadQueue = try XCTUnwrap(fileView.value(forKey: "fileLoadQueue") as? DispatchQueue)
        defer {
            controller.closeView()
            // The inline view also responds to selection. Drain its readers while the fixture still owns the repository.
            fileLoadQueue.sync(flags: .barrier) {}
        }
        controller.treeController.content = try [committedNode("stored/content.bin")]
        controller.treeController.setSelectionIndexPath(IndexPath(index: 0))
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        let previousSource = panel.dataSource
        let previousDelegate = panel.delegate
        controller.perform(NSSelectorFromString("beginPreviewPanelControl:"), with: panel)
        defer {
            controller.perform(NSSelectorFromString("endPreviewPanelControl:"), with: panel)
            panel.dataSource = previousSource
            panel.delegate = previousDelegate
        }
        XCTAssertEqual(controller.treeController.selectedObjects.count, 1)
        XCTAssertEqual(controller.numberOfPreviewItems(inPreviewPanel: panel), 1)
        let loading = try XCTUnwrap(controller.previewPanel(panel, previewItemAt: 0))
        XCTAssertEqual(loading.previewItemTitle, "Loading content.bin…")
        let deadline = Date().addingTimeInterval(5)
        var item = loading
        while item.previewItemTitle == "Loading content.bin…", Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            item = try XCTUnwrap(controller.previewPanel(panel, previewItemAt: 0))
        }
        let verified = try XCTUnwrap(item.previewItemURL)
        XCTAssertEqual(verified.lastPathComponent, "content.bin")
        XCTAssertEqual(try Data(contentsOf: verified), Data(Self.storedText.utf8))
        controller.perform(
            NSSelectorFromString("windowWillClose:"),
            with: Notification(name: NSWindow.willCloseNotification, object: panel)
        )
        XCTAssertEqual(controller.numberOfPreviewItems(inPreviewPanel: panel), 0)
    }

    func testVisibleHistoryQuickLookReloadsAndClosesWithItsOwner() async throws {
        let previous = PBApplicationSettings.changedFilesOnly
        let detailKey = "PBHistorySelectedDetailIndex"
        let previousDetail = UserDefaults.standard.object(forKey: detailKey)
        PBApplicationSettings.changedFilesOnly = true
        defer {
            PBApplicationSettings.changedFilesOnly = previous
            UserDefaults.standard.set(previousDetail, forKey: detailKey)
        }
        let submoduleCommit = String(repeating: "1", count: 40)
        try git(["update-index", "--add", "--cacheinfo", "160000,\(submoduleCommit),dependency"])
        try git(["commit", "-q", "--amend", "--no-edit"])
        let controller = try XCTUnwrap(PBGitHistoryController(repository: repository, superController: nil))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        var fileLoadQueue: DispatchQueue?
        var openedPanel: QLPreviewPanel?
        var closedController = false
        var hidAppForRecovery = false
        defer {
            if !closedController {
                controller.closeView()
            }
            openedPanel?.close()
            window.close()
            if hidAppForRecovery, NSApp.isHidden {
                NSApp.unhideWithoutActivation()
            }
            fileLoadQueue?.sync(flags: .barrier) {}
        }
        window.contentViewController = controller
        let fileView = try XCTUnwrap(controller.value(forKey: "fileView") as? NSObject)
        fileLoadQueue = try XCTUnwrap(fileView.value(forKey: "fileLoadQueue") as? DispatchQueue)
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        guard !panel.isVisible else { return XCTFail("Expected the shared Quick Look panel to start hidden") }
        let head = try headCommit().sha
        window.orderFront(nil)
        try await waitForPanel {
            let commits = controller.commitController.arrangedObjects as? [PBGitCommit]
            return self.repository.revisionList?.isUpdating != true && commits?.contains { $0.sha == head } == true
        }
        let commits = try XCTUnwrap(controller.commitController.arrangedObjects as? [PBGitCommit])
        let commit = try XCTUnwrap(commits.first { $0.sha == head })
        XCTAssertTrue(controller.commitController.setSelectedObjects([commit]))
        controller.selectedCommitDetailsIndex = 1
        controller.updateKeys()
        func node(at path: String) -> NSTreeNode? {
            controller.treeController.arrangedObjects.children?.first {
                ($0.representedObject as? PBGitTree)?.fullPath == path
            }
        }
        try await waitForPanel { node(at: "stored/content.bin") != nil }
        try controller.treeController.setSelectionIndexPath(XCTUnwrap(node(at: "stored/content.bin")).indexPath)

        func returnToOwner(for phase: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            if !NSApp.isHidden {
                window.orderFront(nil)
            }
            let foreground = await waitForWorktreeTestCondition({
                worktreeTestOwnerHasForeground(window) && window.isKeyWindow
            }, restoreForegroundFor: window, file: file, line: line)
            _ = try XCTUnwrap(foreground ? true : nil, "Expected the active History window for \(phase)", file: file, line: line)
            XCTAssertTrue(window.makeFirstResponder(controller.commitList), "Restore the History responder for \(phase)", file: file, line: line)
        }

        func recoverAfterFocusLoss() async throws {
            try await returnToOwner(for: "restoring the Quick Look preview after focus loss")
            if !panel.isVisible {
                controller.toggleQLPreviewPanel(self)
            }
        }

        func openFromOwner(_ phase: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            try await returnToOwner(for: phase, file: file, line: line)
            _ = try XCTUnwrap(panel.isVisible ? nil : true, "Expected Quick Look to be hidden before \(phase)", file: file, line: line)
            openedPanel = panel
            controller.toggleQLPreviewPanel(self)
            try await waitForPanel("History to own the visible panel after \(phase)", file: file, line: line, recoverAfterFocusLoss: recoverAfterFocusLoss) {
                panel.isVisible && panel.currentController as? PBGitHistoryController === controller
            }
        }

        try await openFromOwner("the initial Quick Look open")
        hidAppForRecovery = true
        NSApp.hide(nil)
        try await waitForPanel("Quick Look to hide with its application") { NSApp.isHidden && !panel.isVisible }
        try await waitForPanel("content.bin after returning to Quick Look", recoverAfterFocusLoss: recoverAfterFocusLoss) {
            panel.isVisible && panel.currentPreviewItem?.previewItemURL?.lastPathComponent == "content.bin"
        }
        hidAppForRecovery = false
        let verified = try XCTUnwrap(panel.currentPreviewItem?.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: verified), Data(Self.storedText.utf8))

        try await returnToOwner(for: "the Quick Look close toggle")
        try await waitForPanel("History to own the visible panel before the close toggle", recoverAfterFocusLoss: recoverAfterFocusLoss) {
            NSApp.isActive && window.isKeyWindow && panel.isVisible && panel.currentController as? PBGitHistoryController === controller
        }
        let didClose = XCTNSNotificationExpectation(name: NSWindow.willCloseNotification, object: panel)
        controller.toggleQLPreviewPanel(self)
        let closeResult = await XCTWaiter.fulfillment(of: [didClose], timeout: 5)
        _ = try XCTUnwrap(closeResult == .completed ? true : nil, "Expected the Quick Look close toggle to post a close notification")
        try await waitForPanel("the Quick Look panel to be hidden after closing") { !panel.isVisible }

        try await openFromOwner("the Quick Look reopen")
        try await waitForPanel("content.bin after reopening", recoverAfterFocusLoss: recoverAfterFocusLoss) {
            panel.isVisible && panel.currentPreviewItem?.previewItemURL?.lastPathComponent == "content.bin"
        }
        try controller.treeController.setSelectionIndexPath(XCTUnwrap(node(at: "dependency")).indexPath)
        try await waitForPanel("the selected submodule", recoverAfterFocusLoss: recoverAfterFocusLoss) {
            panel.currentPreviewItem?.previewItemTitle == "Submodule: dependency"
        }
        let summary = try String(contentsOf: XCTUnwrap(panel.currentPreviewItem?.previewItemURL), encoding: .utf8)
        XCTAssertTrue(summary.contains("Recorded commit: \(submoduleCommit)"))
        try await attachQuickLookScreenshot(of: panel, named: "History Quick Look - Recorded Submodule Commit", text: summary,
                                            recoverAfterFocusLoss: recoverAfterFocusLoss)

        let releasedNode = try XCTUnwrap(node(at: "stored/content.bin"))
        let releasedTree = try XCTUnwrap(releasedNode.representedObject as? PBGitTree)
        releasedTree.repository = nil
        defer { releasedTree.repository = repository }
        XCTAssertTrue(controller.treeController.setSelectionIndexPath(releasedNode.indexPath))
        try await waitForPanel("the unavailable repository status in Quick Look", recoverAfterFocusLoss: recoverAfterFocusLoss) {
            guard let url = panel.currentPreviewItem?.previewItemURL,
                  let text = try? String(contentsOf: url, encoding: .utf8)
            else { return false }
            return text.contains("The repository is no longer available.")
        }
        let unavailable = try String(contentsOf: XCTUnwrap(panel.currentPreviewItem?.previewItemURL), encoding: .utf8)
        try await attachQuickLookScreenshot(of: panel, named: "History Quick Look - Repository Unavailable", text: unavailable,
                                            recoverAfterFocusLoss: recoverAfterFocusLoss)
        controller.closeView()
        closedController = true
        try await waitForPanel { !panel.isVisible }
        XCTAssertFalse(panel.dataSource as AnyObject? === controller)
        XCTAssertFalse(panel.delegate as AnyObject? === controller)
        XCTAssertEqual(controller.numberOfPreviewItems(inPreviewPanel: panel), 0)
        window.contentView = controller.view
        XCTAssertIdentical(controller.view.window, window)
        XCTAssertFalse(controller.acceptsPreviewPanelControl(panel))
    }

    private func attachQuickLookScreenshot(of panel: QLPreviewPanel, named name: String, text: String,
                                           recoverAfterFocusLoss: @escaping () async throws -> Void) async throws
    {
        let possibleTitle = panel.currentPreviewItem?.previewItemTitle
        let title: String = try XCTUnwrap(possibleTitle.flatMap { $0 })
        func showsTitle(_ view: NSView?) -> Bool {
            guard let view else { return false }
            if let label = view as? NSTextField, label.stringValue == title {
                return true
            }
            return view.subviews.contains(where: showsTitle)
        }
        try await waitForPanel("the rendered Quick Look title \(title)", recoverAfterFocusLoss: recoverAfterFocusLoss) {
            panel.isVisible && NSApp.isActive && (panel.title == title || showsTitle(panel.contentView?.superview))
        }
        try attachScreenshot(of: panel, named: name)
        attachDiagnosticText(text, named: name + " - Preview Text")
    }

    private func waitForPanel(
        _ state: String = "the Quick Look fixture", file: StaticString = #filePath, line: UInt = #line,
        recoverAfterFocusLoss: (() async throws -> Void)? = nil, until condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(recoverAfterFocusLoss == nil ? 5 : 15)
        while !condition(), ContinuousClock.now < deadline {
            if !NSApp.isActive || NSApp.isHidden {
                try await recoverAfterFocusLoss?()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for \(state)", file: file, line: line)
    }

    func testHistoryFileReaderHandlesAReleasedRepository() throws {
        let node = try committedNode("stored/content.bin")
        node.repository = nil
        XCTAssertNil(node.contents)
        XCTAssertNil(node.textContents())
        XCTAssertNil(node.blame())
        XCTAssertNil(node.log("%s"))
        XCTAssertNil(node.tmpFileNameForContents())
        XCTAssertEqual(node.fileSize(), -1)
    }

    func testHistoryTreeShowsThePointerWhenItsStoredObjectDisappears() throws {
        let content = try committedNode("stored/content.bin")
        XCTAssertEqual(content.contents, String(Self.storedText.dropLast()))
        try FileManager.default.removeItem(at: directory.appendingPathComponent(".git/lfs/objects"))
        XCTAssertTrue(try XCTUnwrap(content.contents).hasPrefix("version https://git-lfs.github.com/spec/v1"), "The blob is shown as it is")
    }

    func testQuickLookExportOfAWorkingFileWritesItsStoredObjectAndRefusesOneNotDownloaded() throws {
        let (descriptor, _) = try exporter()
        let parent = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXLFSExport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        func working(_ path: String) -> QuickLookExportDescriptor {
            let name = (path as NSString).lastPathComponent
            return QuickLookExportDescriptor(fileName: name, isDirectory: false, source: .workingFile(
                repository: descriptor,
                entry: QuickLookWorkingTreeEntry(relativePath: name, repositoryPath: path, fileURL: directory.appendingPathComponent(path))
            ))
        }

        let stored = parent.appendingPathComponent("content.bin")
        try QuickLookFilePromiseExporter().export(working("stored/content.bin"), to: stored)
        XCTAssertEqual(try Data(contentsOf: stored), Data(Self.storedText.utf8), "The working file's pointer exports as its stored object")

        XCTAssertThrowsError(try QuickLookFilePromiseExporter().export(working("model.bin"), to: parent.appendingPathComponent("model.bin"))) { error in
            guard case let .lfsObjectNotDownloaded(path, size) = error as? QuickLookExportError else {
                return XCTFail("Unexpected error \(error)")
            }
            XCTAssertEqual(path, "model.bin")
            XCTAssertEqual(size, 12_400_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("model.bin").path), "No pointer text is written")
    }

    func testQuickLookExportRefusesContentThatIsNotDownloaded() throws {
        let (descriptor, revision) = try exporter()
        let parent = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXLFSExport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let file = parent.appendingPathComponent("model.bin")
        XCTAssertThrowsError(try QuickLookFilePromiseExporter().export(
            QuickLookExportDescriptor(fileName: "model.bin", isDirectory: false, source: .committedFile(repository: descriptor, revision: revision, path: "model.bin")),
            to: file
        )) { error in
            guard case let .lfsObjectNotDownloaded(path, size) = error as? QuickLookExportError else {
                return XCTFail("Unexpected error \(error)")
            }
            XCTAssertEqual(path, "model.bin")
            XCTAssertEqual(size, 12_400_000)
            XCTAssertEqual(
                error.localizedDescription,
                "Half Dark cannot export model.bin because its Git LFS content (12.4 MB) is not downloaded. Download it, then try again."
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "No pointer text is written")

        XCTAssertThrowsError(try QuickLookFilePromiseExporter().export(
            QuickLookExportDescriptor(fileName: "assets", isDirectory: true, source: .committedDirectory(repository: descriptor, revision: revision, path: "assets")),
            to: parent.appendingPathComponent("assets", isDirectory: true)
        ), "A folder holding content that is not downloaded is refused too")
    }

    func testQuickLookExportWritesStoredObjectsAndUntrackedPointerText() throws {
        let (descriptor, revision) = try exporter()
        let parent = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXLFSExport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let folder = parent.appendingPathComponent("stored", isDirectory: true)
        try QuickLookFilePromiseExporter().export(
            QuickLookExportDescriptor(fileName: "stored", isDirectory: true, source: .committedDirectory(repository: descriptor, revision: revision, path: "stored")),
            to: folder
        )
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("content.bin")), Data(Self.storedText.utf8))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("image.png")), Self.storedImage)

        let notes = parent.appendingPathComponent("notes.txt")
        try QuickLookFilePromiseExporter().export(
            QuickLookExportDescriptor(fileName: "notes.txt", isDirectory: false, source: .committedFile(repository: descriptor, revision: revision, path: "notes.txt")),
            to: notes
        )
        XCTAssertEqual(try Data(contentsOf: notes), Data(Self.pointerText.utf8))
    }

    func testLargeStoredObjectCanBePreviewedAsAFileAndExportedWithoutInlineLoading() async throws {
        let size = 64 * 1024 * 1024 + 1
        let pointer = try store(Data(repeating: 0, count: size))
        try "stored/large.bin".write(to: directory, contents: pointer)
        try git(["-c", "filter.lfs.process=", "-c", "filter.lfs.clean=", "-c", "filter.lfs.required=false", "add", "--", "stored/large.bin"])
        try git(["commit", "-q", "-m", "Add a large LFS object"])
        let node = try committedNode("stored/large.bin")
        XCTAssertTrue(node.contents.contains("too large"))
        let preview = try XCTUnwrap(node.tmpFileNameForContents())
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: preview)[.size] as? NSNumber, NSNumber(value: size))
        XCTAssertTrue(node.contents.contains("too large"), "Opening a file preview does not bypass the inline preview limit")

        let (descriptor, revision) = try exporter()
        let destination = directory.appendingPathComponent("exported-large.bin")
        try QuickLookFilePromiseExporter().export(
            QuickLookExportDescriptor(
                fileName: "large.bin", isDirectory: false,
                source: .committedFile(repository: descriptor, revision: revision, path: "stored/large.bin")
            ),
            to: destination
        )
        XCTAssertEqual(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize, size)

        let request = try GitX.HistoryFilePreview.externalRequest(for: node)
        let worker = GitX.HistoryExternalPreviewWorker()
        let external = try await worker.prepare(request, cancellation: GitX.StagingReadCancellation())
        XCTAssertEqual(try external.url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size)
        let expected = try XCTUnwrap(GitXCore.LFSPointer.parse(Data(pointer.utf8)))
        XCTAssertEqual(GitX.LFSPointerInspector.digest(of: external.url), expected.oid)
        let inspector = try XCTUnwrap(GitX.LFSPointerInspector(repository: repository))
        let object = try FileHandle(forWritingTo: XCTUnwrap(inspector.objectURL(for: expected)))
        try object.write(contentsOf: Data([0x01]))
        try object.close()
        do {
            _ = try await worker.prepare(request, cancellation: GitX.StagingReadCancellation())
            XCTFail("Quick Look must not publish a stored file with an incorrect digest")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("incomplete or corrupt"))
        }
    }

    @MainActor
    private final class PreviewGate {
        struct Pending {
            let cancellation: GitX.StagingReadCancellation
            let completion: CheckedContinuation<GitX.HistoryExternalPreviewFile, Error>
        }

        private(set) var pending: [Pending] = []

        func load(cancellation: GitX.StagingReadCancellation) async throws -> GitX.HistoryExternalPreviewFile {
            try await withCheckedThrowingContinuation {
                pending.append(Pending(cancellation: cancellation, completion: $0))
            }
        }

        func deliver(url: URL, at index: Int = 0, ownedDirectory: URL? = nil) {
            pending.remove(at: index).completion.resume(returning: GitX.HistoryExternalPreviewFile(url: url, ownedDirectory: ownedDirectory))
        }

        func drain() {
            for item in pending {
                item.completion.resume(throwing: CancellationError())
            }
            pending.removeAll()
        }
    }

    private func waitForPreview(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition())
    }

    func testPreviewSharesPreparationButAnExplicitOpenKeepsTheOriginalSelection() throws {
        let first = try committedNode("stored/content.bin")
        let second = try committedNode("notes.txt")
        let gate = PreviewGate()
        let coordinator = GitX.HistoryExternalPreviews { _, cancellation in
            try await gate.load(cancellation: cancellation)
        }
        defer {
            coordinator.close()
            gate.drain()
        }
        var reloads = 0
        coordinator.updateSelection([first], reload: { reloads += 1 })
        let loading = try XCTUnwrap(coordinator.previewItem(at: 0))
        XCTAssertIdentical(coordinator.previewItem(at: 0), loading)
        var opened: [URL] = []
        XCTAssertTrue(coordinator.open(tree: first, opener: { opened.append($0); return true }, onError: { XCTFail($0.localizedDescription) }))
        waitForPreview { gate.pending.count == 1 }

        coordinator.updateSelection([second], reload: { reloads += 1 })
        let firstLoad = try XCTUnwrap(gate.pending.first)
        XCTAssertFalse(firstLoad.cancellation.isCancelled)
        XCTAssertNotNil(coordinator.previewItem(at: 0))
        waitForPreview { gate.pending.count == 2 }
        let firstFile = directory.appendingPathComponent("first.bin")
        try Data(Self.storedText.utf8).write(to: firstFile)
        gate.deliver(url: firstFile)
        waitForPreview { opened == [firstFile] }
        XCTAssertEqual(reloads, 0)

        let previewOnly = try XCTUnwrap(gate.pending.first)
        coordinator.endPreviewing()
        XCTAssertTrue(previewOnly.cancellation.isCancelled)
        XCTAssertNil(coordinator.previewItem(at: 0))
        XCTAssertEqual(reloads, 0)
    }

    func testReopeningAnEditedTemporaryFileReplacesTheQuickLookItem() throws {
        let tree = try committedNode("stored/content.bin")
        let gate = PreviewGate()
        let previews = GitX.HistoryExternalPreviews { _, cancellation in
            try await gate.load(cancellation: cancellation)
        }
        defer {
            previews.close()
            gate.drain()
        }
        let originalURL = directory.appendingPathComponent("original.txt")
        let replacementURL = directory.appendingPathComponent("replacement.txt")
        try Data(Self.storedText.utf8).write(to: originalURL)
        try Data(Self.storedText.utf8).write(to: replacementURL)
        var reloads = 0
        var opened: [URL] = []
        previews.updateSelection([tree], reload: { reloads += 1 })
        let opener: (URL) -> Bool = { opened.append($0); return true }
        let onError: (Error) -> Void = { XCTFail($0.localizedDescription) }
        XCTAssertTrue(previews.open(tree: tree, opener: opener, onError: onError))
        waitForPreview { gate.pending.count == 1 }
        guard gate.pending.count == 1 else { return }
        gate.deliver(url: originalURL)
        waitForPreview { opened == [originalURL] }
        XCTAssertEqual(previews.previewItem(at: 0)?.previewItemURL, originalURL)

        try Data("External edit".utf8).write(to: originalURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: originalURL.path)
        XCTAssertTrue(previews.open(tree: tree, opener: opener, onError: onError))
        XCTAssertEqual(reloads, 2, "Reload Quick Look as soon as the displayed file is invalidated")
        let loading = try XCTUnwrap(previews.previewItem(at: 0))
        XCTAssertEqual(loading.previewItemTitle, "Loading content.bin…")
        XCTAssertNotEqual(loading.previewItemURL, originalURL)
        XCTAssertIdentical(previews.previewItem(at: 0), loading)

        waitForPreview { gate.pending.count == 1 }
        guard gate.pending.count == 1 else { return }
        gate.deliver(url: replacementURL)
        waitForPreview { opened == [originalURL, replacementURL] }
        XCTAssertEqual(reloads, 3)
        let verified = try XCTUnwrap(previews.previewItem(at: 0)?.previewItemURL)
        XCTAssertEqual(verified, replacementURL)
        XCTAssertEqual(try Data(contentsOf: verified), Data(Self.storedText.utf8))
    }

    func testQueuedOpenCanShareThePreviewSlotWhileAnotherOpenIsPreparing() throws {
        let first = try committedNode("stored/content.bin")
        let selected = try committedNode("notes.txt")
        let gate = PreviewGate()
        let previews = GitX.HistoryExternalPreviews { _, cancellation in
            try await gate.load(cancellation: cancellation)
        }
        defer {
            previews.close()
            gate.drain()
        }
        var opened: [URL] = []
        let open: (URL) -> Bool = { opened.append($0); return true }
        let fail: (Error) -> Void = { XCTFail($0.localizedDescription) }
        XCTAssertTrue(previews.open(tree: first, opener: open, onError: fail))
        waitForPreview { gate.pending.count == 1 }
        XCTAssertTrue(previews.open(tree: selected, opener: open, onError: fail))
        previews.updateSelection([selected], reload: nil)
        XCTAssertNotNil(previews.previewItem(at: 0))
        waitForPreview { gate.pending.count == 2 }
        guard gate.pending.count == 2 else { return }
        let file = directory.appendingPathComponent("second.txt")
        try Data("Other file".utf8).write(to: file)
        gate.deliver(url: file, at: 1)
        waitForPreview { opened == [file] }
        XCTAssertEqual(previews.previewItem(at: 0)?.previewItemURL, file)
        XCTAssertFalse(try XCTUnwrap(gate.pending.first).cancellation.isCancelled)

        previews.close()
        XCTAssertTrue(try XCTUnwrap(gate.pending.first).cancellation.isCancelled)
        let retired = directory.appendingPathComponent("retired", isDirectory: true)
        try FileManager.default.createDirectory(at: retired, withIntermediateDirectories: true)
        let retiredFile = retired.appendingPathComponent("unused.txt")
        try Data("Late result".utf8).write(to: retiredFile)
        gate.deliver(url: retiredFile, ownedDirectory: retired)
        waitForPreview { !FileManager.default.fileExists(atPath: retired.path) }
        XCTAssertEqual(opened, [file])
        XCTAssertNil(previews.previewItem(at: 0))
    }

    func testAnActiveOpenCanShareThePreviewSlotAndAdmitAnotherOpen() throws {
        let first = try committedNode("stored/content.bin")
        let second = try committedNode("notes.txt")
        let gate = PreviewGate()
        let previews = GitX.HistoryExternalPreviews { _, cancellation in
            try await gate.load(cancellation: cancellation)
        }
        defer {
            previews.close()
            gate.drain()
        }
        let open: (URL) -> Bool = { _ in true }
        let fail: (Error) -> Void = { XCTFail($0.localizedDescription) }
        XCTAssertTrue(previews.open(tree: first, opener: open, onError: fail))
        waitForPreview { gate.pending.count == 1 }
        let original = try XCTUnwrap(gate.pending.first).cancellation

        previews.updateSelection([first], reload: nil)
        XCTAssertEqual(previews.previewItem(at: 0)?.previewItemTitle, "Loading content.bin…")
        XCTAssertTrue(previews.open(tree: second, opener: open, onError: fail))
        waitForPreview { gate.pending.count == 2 }
        XCTAssertTrue(gate.pending.first?.cancellation === original)
        XCTAssertFalse(original.isCancelled)
    }

    func testAReselectedPendingOpenRegainsItsPreviewSlot() throws {
        let opening = try committedNode("stored/content.bin")
        let oldPreview = try committedNode("model.bin")
        let selected = try committedNode("notes.txt")
        let gate = PreviewGate()
        let previews = GitX.HistoryExternalPreviews { _, cancellation in
            try await gate.load(cancellation: cancellation)
        }
        defer {
            previews.close()
            gate.drain()
        }
        let open: (URL) -> Bool = { _ in true }
        let fail: (Error) -> Void = { XCTFail($0.localizedDescription) }
        XCTAssertTrue(previews.open(tree: opening, opener: open, onError: fail))
        waitForPreview { gate.pending.count == 1 }
        previews.updateSelection([oldPreview], reload: nil)
        XCTAssertNotNil(previews.previewItem(at: 0))
        waitForPreview { gate.pending.count == 2 }
        let old = try XCTUnwrap(gate.pending.last).cancellation

        previews.updateSelection([selected], reload: nil)
        let item = try XCTUnwrap(previews.previewItem(at: 0))
        XCTAssertTrue(previews.open(tree: selected, opener: open, onError: fail))
        previews.endPreviewing()
        previews.updateSelection([selected], reload: nil)
        XCTAssertIdentical(previews.previewItem(at: 0), item)
        XCTAssertTrue(old.isCancelled)
        guard gate.pending.count == 2 else { return XCTFail("Expected both slots to be occupied") }

        gate.deliver(url: directory, at: 1)
        waitForPreview { gate.pending.count == 2 }
        XCTAssertFalse(try XCTUnwrap(gate.pending.last).cancellation.isCancelled)
    }

    func testHistoryPreviewsTheRecordedSubmoduleCommitWithoutOpeningAFile() throws {
        let previous = PBApplicationSettings.changedFilesOnly
        defer { PBApplicationSettings.changedFilesOnly = previous }
        let commit = String(repeating: "1", count: 40)
        try git(["update-index", "--add", "--cacheinfo", "160000,\(commit),dependency"])
        try git(["commit", "-q", "-m", "Record a submodule"])
        for changedFilesOnly in [true, false] {
            PBApplicationSettings.changedFilesOnly = changedFilesOnly
            let root = try PBHistoryTreePresentation(repository: repository).tree(for: headCommit())
            let nodes = try XCTUnwrap(root.children as? [PBGitTree])
            let tree = try XCTUnwrap(nodes.first { $0.path == "dependency" })
            let previews = GitX.HistoryExternalPreviews()
            defer { previews.close() }
            previews.updateSelection([tree], reload: nil)
            XCTAssertNotNil(previews.previewItem(at: 0))
            var error: Error?
            XCTAssertTrue(previews.open(tree: tree, opener: { _ in XCTFail("A gitlink cannot be opened as a file"); return false }, onError: { error = $0 }))
            waitForPreview { error != nil }
            XCTAssertTrue(error?.localizedDescription.contains("is a submodule entry") == true)
            let item = try XCTUnwrap(previews.previewItem(at: 0))
            XCTAssertEqual(item.previewItemTitle, "Submodule: dependency")
            let summary = try String(contentsOf: XCTUnwrap(item.previewItemURL), encoding: .utf8)
            XCTAssertTrue(summary.contains("Recorded commit: \(commit)"))
            withExtendedLifetime(root) {}
        }
    }

    func testFullTreeOpenAndQuickLookSharePreparationAndKeepTheOriginalRequest() throws {
        let previous = PBApplicationSettings.changedFilesOnly
        PBApplicationSettings.changedFilesOnly = false
        defer { PBApplicationSettings.changedFilesOnly = previous }
        let root = try PBHistoryTreePresentation(repository: repository).tree(for: headCommit())
        let nodes = try XCTUnwrap(root.children as? [PBGitTree])
        let folder = try XCTUnwrap(nodes.first { $0.path == "stored" })
        let leaves = try XCTUnwrap(folder.children as? [PBGitTree])
        let stored = try XCTUnwrap(leaves.first { $0.path == "content.bin" })
        let notes = try XCTUnwrap(nodes.first { $0.path == "notes.txt" })
        let coordinator = GitX.HistoryExternalPreviews()
        defer { coordinator.close() }
        var opened: [Data] = []
        var openedURL: URL?
        defer {
            if let openedURL {
                try? FileManager.default.removeItem(at: openedURL.deletingLastPathComponent())
            }
        }
        var reloads = 0
        coordinator.updateSelection([stored], reload: { reloads += 1 })
        XCTAssertEqual(coordinator.previewItem(at: 0)?.previewItemTitle, "Loading content.bin…")
        guard coordinator.open(tree: stored, opener: { url in
            openedURL = url
            do { try opened.append(Data(contentsOf: url)) } catch { XCTFail(error.localizedDescription) }
            return true
        }, onError: { XCTFail($0.localizedDescription) }) else {
            XCTFail("The coordinator must own Open for a full-tree committed file")
            return
        }

        coordinator.updateSelection([notes], reload: { reloads += 1 })
        XCTAssertEqual(coordinator.previewItem(at: 0)?.previewItemTitle, "Loading notes.txt…")
        waitForPreview { opened.count == 1 && reloads == 1 }
        XCTAssertEqual(opened, [Data(Self.storedText.utf8)])
        let url = try XCTUnwrap(coordinator.previewItem(at: 0)?.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: url), Data(Self.pointerText.utf8))
        withExtendedLifetime(root) {}
    }

    func testExternalPreviewStreamsAnOrdinaryBlobAndPreservesUntrackedPointerText() async throws {
        let ordinary = Data(repeating: 0x62, count: 256 * 1024)
        try ordinary.write(to: directory.appendingPathComponent("ordinary.txt"))
        try "more-notes.txt".write(to: directory, contents: Self.pointerText)
        try "custom-filter.txt".write(to: directory, contents: Self.pointerText)
        let attributes = directory.appendingPathComponent(".gitattributes")
        let previous = try String(contentsOf: attributes, encoding: .utf8)
        try (previous + "custom-filter.txt filter=\(String(repeating: "a", count: 100))\n").write(to: attributes, atomically: true, encoding: .utf8)
        try git(["add", "--", "ordinary.txt", "more-notes.txt", "custom-filter.txt", ".gitattributes"])
        try git(["commit", "-q", "-m", "Preview ordinary committed blobs"])
        let worker = GitX.HistoryExternalPreviewWorker()
        for (name, expected) in [("ordinary.txt", ordinary), ("more-notes.txt", Data(Self.pointerText.utf8)), ("custom-filter.txt", Data(Self.pointerText.utf8))] {
            let request = try GitX.HistoryFilePreview.externalRequest(for: committedNode(name))
            let file = try await worker.prepare(request, cancellation: GitX.StagingReadCancellation())
            XCTAssertEqual(try Data(contentsOf: file.url), expected)
        }
    }

    func testAnUnavailableObjectReplacesTheLoadingItemAndRefusesOpen() throws {
        let node = try committedNode("model.bin")
        let previews = GitX.HistoryExternalPreviews()
        defer { previews.close() }
        var reloads = 0
        previews.updateSelection([node], reload: { reloads += 1 })
        let loading = try XCTUnwrap(previews.previewItem(at: 0))
        XCTAssertEqual(loading.previewItemTitle, "Loading model.bin…")
        var error: Error?
        XCTAssertTrue(previews.open(tree: node, opener: { _ in
            XCTFail("An unavailable object must not be opened")
            return false
        }, onError: { error = $0 }))
        waitForPreview { reloads == 1 && error != nil }
        let failed = try XCTUnwrap(previews.previewItem(at: 0))
        XCTAssertEqual(failed.previewItemTitle, "Couldn’t preview model.bin")
        let explanation = try String(contentsOf: XCTUnwrap(failed.previewItemURL), encoding: .utf8)
        XCTAssertTrue(explanation.contains("Download the Git LFS content"))
        XCTAssertEqual(error?.localizedDescription, "Download the Git LFS content (12.4 MB), then try again.")
    }

    func testAReleasedRepositoryKeepsOneQuickLookStatusItemAndExplainsWhyOpenFailed() throws {
        let node = try committedNode("stored/content.bin")
        node.repository = nil
        let previews = GitX.HistoryExternalPreviews()
        defer { previews.close() }
        var reloads = 0
        previews.updateSelection([node], reload: { reloads += 1 })
        let pending = try XCTUnwrap(previews.previewItem(at: 0))
        XCTAssertIdentical(previews.previewItem(at: 0), pending)
        waitForPreview { reloads == 1 }
        let status = try XCTUnwrap(previews.previewItem(at: 0))
        previews.updateSelection([node], reload: { reloads += 1 })
        XCTAssertIdentical(previews.previewItem(at: 0), status)
        let message = try String(contentsOf: XCTUnwrap(status.previewItemURL), encoding: .utf8)
        XCTAssertTrue(message.contains("The repository is no longer available."))
        var failure: Error?
        XCTAssertTrue(previews.open(tree: node, opener: { _ in XCTFail("Open needs an available repository"); return false }, onError: { failure = $0 }))
        XCTAssertEqual(failure?.localizedDescription, "The repository is no longer available.")
    }

    func testFailedStatusFileLeavesAStableItemWithoutRestartingThePreview() throws {
        let node = try committedNode("stored/content.bin")
        let reads = Mutex(0)
        let previews = GitX.HistoryExternalPreviews(makeStatusFile: { _, _ in throw GitX.HistoryExternalPreviewError.invalidBlob }) { _, _ in
            reads.withLock { $0 += 1 }
            throw GitX.HistoryExternalPreviewError.unavailableFile
        }
        defer { previews.close() }
        var reloads = 0
        previews.updateSelection([node], reload: { reloads += 1 })
        XCTAssertNotNil(previews.previewItem(at: 0))
        waitForPreview { reloads == 1 }
        let failure = try XCTUnwrap(previews.previewItem(at: 0))
        XCTAssertEqual(failure.previewItemTitle, "Couldn’t preview content.bin")
        XCTAssertNil(failure.previewItemURL)
        XCTAssertIdentical(previews.previewItem(at: 0), failure)
        XCTAssertEqual(reads.withLock { $0 }, 1)
    }

    func testFilterParsingKeepsTheExactBytesOfASlicedPath() async throws {
        let original = try GitX.HistoryFilePreview.externalRequest(for: committedNode("stored/content.bin"))
        var prefixed = Data([0])
        prefixed.append(original.rawPath)
        let sliced = prefixed.dropFirst()
        XCTAssertNotEqual(sliced.startIndex, 0)
        let request = GitX.HistoryExternalPreviewRequest(repository: original.repository, revision: original.revision,
                                                         rawPath: sliced, path: original.path)
        let file = try await GitX.HistoryExternalPreviewWorker().prepare(request, cancellation: GitX.StagingReadCancellation())
        XCTAssertEqual(try Data(contentsOf: file.url), Data(Self.storedText.utf8))
    }

    func testHistoryUsesTheConfiguredLFSStoragePath() async throws {
        let gitDirectory = directory.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.moveItem(at: gitDirectory.appendingPathComponent("lfs"), to: gitDirectory.appendingPathComponent("custom LFS"))
        try git(["config", "lfs.storage", "custom LFS"])
        let request = try GitX.HistoryFilePreview.externalRequest(for: committedNode("stored/content.bin"))
        let worker = GitX.HistoryExternalPreviewWorker()
        let file = try await worker.prepare(request, cancellation: GitX.StagingReadCancellation())
        XCTAssertEqual(try Data(contentsOf: file.url), Data(Self.storedText.utf8))
    }

    func testHistoryRejectsMalformedLFSStorageOutput() async throws {
        let config = try FileHandle(forWritingTo: directory.appendingPathComponent(".git/config"))
        try config.seekToEnd()
        try config.write(contentsOf: Data("[lfs]\n\tstorage = ".utf8) + Data([0xFF, 0x0A]))
        try config.close()
        let request = try GitX.HistoryFilePreview.externalRequest(for: committedNode("stored/content.bin"))
        do {
            _ = try await GitX.HistoryExternalPreviewWorker().prepare(request, cancellation: GitX.StagingReadCancellation())
            XCTFail("An invalid storage value must not fall back to the default store")
        } catch GitX.HistoryExternalPreviewError.invalidLFSStorage {
            try await captureHistoryErrorSheet(GitX.HistoryExternalPreviewError.invalidLFSStorage, named: "History Open - Invalid LFS Storage")
        }
    }

    func testStreamingBlobProgressMovesTheIdleDeadline() {
        let clock = BlobStreamClock()
        let timeouts = Mutex(0)
        let watchdog = GitX.HistoryBlobStreamWatchdog(timing: clock.timing) { timeouts.withLock { $0 += 1 } }
        watchdog.start()
        clock.advance(to: 1)
        watchdog.receivedProgress()
        clock.advance(to: 120)
        XCTAssertEqual(timeouts.withLock { $0 }, 0)
        clock.advance(to: 121)
        XCTAssertEqual(timeouts.withLock { $0 }, 1, "An early first chunk replaces the startup budget with the idle budget")
        XCTAssertEqual(watchdog.finish(), .inactivity)

        let renewed = GitX.HistoryBlobStreamWatchdog(timing: clock.timing) { timeouts.withLock { $0 += 1 } }
        renewed.start()
        renewed.receivedProgress()
        clock.advance(to: 240)
        renewed.receivedProgress()
        clock.advance(to: 241)
        clock.advance(to: 359)
        XCTAssertEqual(timeouts.withLock { $0 }, 1)
        clock.advance(to: 360)
        XCTAssertEqual(timeouts.withLock { $0 }, 2)
        XCTAssertEqual(renewed.finish(), .inactivity)

        let completed = GitX.HistoryBlobStreamWatchdog(timing: clock.timing) { timeouts.withLock { $0 += 1 } }
        completed.start()
        XCTAssertNil(completed.finish())
        clock.advance(to: 660)
        XCTAssertEqual(timeouts.withLock { $0 }, 2)
    }

    func testStreamingBlobHasFiveMinutesToProduceItsFirstChunk() {
        let clock = BlobStreamClock()
        let timeouts = Mutex(0)
        let watchdog = GitX.HistoryBlobStreamWatchdog(timing: clock.timing) { timeouts.withLock { $0 += 1 } }
        watchdog.start()
        clock.advance(to: 120)
        clock.advance(to: 240)
        clock.advance(to: 299)
        XCTAssertEqual(timeouts.withLock { $0 }, 0)
        clock.advance(to: 300, runChecks: false)
        watchdog.receivedProgress()
        clock.advance(to: 300)
        XCTAssertEqual(timeouts.withLock { $0 }, 1)
        XCTAssertEqual(watchdog.finish(), .startup)
    }

    func testSuccessfulGitReadOutranksLateWatchdogExpiry() {
        func expiredWatchdog() -> GitX.HistoryBlobStreamWatchdog {
            let clock = BlobStreamClock()
            let watchdog = GitX.HistoryBlobStreamWatchdog(timing: clock.timing) {}
            watchdog.start()
            watchdog.receivedProgress()
            clock.advance(to: 120)
            XCTAssertEqual(watchdog.finish(), .inactivity)
            return watchdog
        }

        XCTAssertNoThrow(try expiredWatchdog().complete(.success(()), cancelled: false))
        XCTAssertThrowsError(try expiredWatchdog().complete(.success(()), cancelled: true)) { error in
            XCTAssertTrue(error is CancellationError)
        }
        let writeFailure = CocoaError(.fileWriteOutOfSpace)
        XCTAssertThrowsError(try expiredWatchdog().complete(.failure(writeFailure), consumerError: writeFailure, cancelled: false)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
    }

    func testGitExitFailureOutranksLateWatchdogExpiry() {
        let clock = BlobStreamClock()
        let watchdog = GitX.HistoryBlobStreamWatchdog(timing: clock.timing) {}
        let git = PBTask(launchPath: "/usr/bin/git", arguments: ["cat-file", "blob", "missing-object"], inDirectory: directory.path)
        git.separatesStandardError = true
        watchdog.start()
        let result = Result { try git.launch() }
        clock.advance(to: 300)
        XCTAssertThrowsError(try watchdog.complete(result, cancelled: false)) { error in
            let gitError = error as NSError
            XCTAssertEqual(gitError.domain, PBTaskErrorDomain)
            XCTAssertEqual(gitError.code, Int(PBTaskErrorCode.nonZeroExitCodeError.rawValue))
            XCTAssertNotNil(gitError.userInfo[PBTaskTerminationOutputKey])
        }
    }

    func testStreamingOpenCompletesWhenTheFirstChunkArrivesAfterTheIdleLimit() async throws {
        let fixture = try makeStreamingFixture()
        let tree = try committedNode("large.txt")
        let expected = try Data(contentsOf: directory.appendingPathComponent("large.txt"))
        let clock = BlobStreamClock()
        let worker = GitX.HistoryExternalPreviewWorker(streamTiming: clock.timing)
        let previews = GitX.HistoryExternalPreviews { _, cancellation in
            try await worker.prepare(fixture.request, cancellation: cancellation)
        }
        defer {
            previews.close()
            _ = FileManager.default.createFile(atPath: fixture.release.path, contents: nil)
        }
        let completed = expectation(description: "Open completes with the original file after delayed Git output")
        XCTAssertTrue(previews.open(tree: tree, opener: { url in
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                completed.fulfill()
            }
            XCTAssertEqual(try? Data(contentsOf: url), expected)
            return true
        }, onError: { error in
            XCTFail("A slow first chunk must still open: \(error.localizedDescription)")
            completed.fulfill()
        }))
        try await waitForPanel { FileManager.default.fileExists(atPath: fixture.started.path) }
        clock.advance(to: 180)
        XCTAssertTrue(FileManager.default.createFile(atPath: fixture.release.path, contents: nil))
        await fulfillment(of: [completed], timeout: 10)
    }

    func testStalledStreamingOpenFailsAndLetsTheNextOpenFinish() async throws {
        let next = try committedNode("stored/content.bin")
        let fixture = try makeStreamingFixture()
        let first = try committedNode("large.txt")
        let clock = BlobStreamClock()
        let worker = GitX.HistoryExternalPreviewWorker(streamTiming: clock.timing)
        let previews = GitX.HistoryExternalPreviews { request, cancellation in
            let selected = request.path == fixture.request.path ? fixture.request : request
            return try await worker.prepare(selected, cancellation: cancellation)
        }
        defer {
            previews.close()
            _ = FileManager.default.createFile(atPath: fixture.release.path, contents: nil)
        }
        var deliveredURL: URL?
        defer {
            if let deliveredURL {
                try? FileManager.default.removeItem(at: deliveredURL.deletingLastPathComponent())
            }
        }
        let stalled = expectation(description: "stalled Open reports its own error")
        let opened = expectation(description: "next Open receives its own file")
        XCTAssertTrue(previews.open(tree: first, opener: { _ in XCTFail("The stalled file should never open"); return false }, onError: { error in
            XCTAssertEqual(error.localizedDescription, GitX.HistoryExternalPreviewError.gitReadStartupTimedOut.localizedDescription)
            stalled.fulfill()
        }))
        try await waitForPanel { FileManager.default.fileExists(atPath: fixture.started.path) }
        XCTAssertTrue(previews.open(tree: next, opener: { url in
            XCTAssertEqual(try? Data(contentsOf: url), Data(Self.storedText.utf8))
            deliveredURL = url
            opened.fulfill()
            return true
        }, onError: { error in XCTFail(error.localizedDescription) }))
        clock.advance(to: 300)
        await fulfillment(of: [stalled, opened], timeout: 10, enforceOrder: true)
    }

    func testTreeLookupSharesThePreparationDeadlineWithBothBlobSizes() async throws {
        for size in [500, 2048] {
            let fixture = try makeStreamingFixture(size: size, gatesTree: true)
            let clock = BlobStreamClock()
            let worker = GitX.HistoryExternalPreviewWorker(streamTiming: clock.timing)
            let cancellation = GitX.StagingReadCancellation()
            let finished = expectation(description: "The \(size)-byte blob uses the tree lookup’s remaining startup budget")
            let pending = Task {
                defer { finished.fulfill() }
                do {
                    _ = try await worker.prepare(fixture.request, cancellation: cancellation)
                    XCTFail("The held blob must time out without its gate opening")
                } catch {
                    guard case GitX.HistoryExternalPreviewError.gitReadStartupTimedOut = error else {
                        return XCTFail("Expected startup timeout, received \(error)")
                    }
                }
            }
            defer {
                cancellation.cancel()
                pending.cancel()
                _ = FileManager.default.createFile(atPath: fixture.releaseTree.path, contents: nil)
                _ = FileManager.default.createFile(atPath: fixture.release.path, contents: nil)
            }
            try await waitForPanel { FileManager.default.fileExists(atPath: fixture.treeStarted.path) }
            clock.advance(to: 250)
            XCTAssertTrue(FileManager.default.createFile(atPath: fixture.releaseTree.path, contents: nil))
            try await waitForPanel { FileManager.default.fileExists(atPath: fixture.started.path) }
            clock.advance(to: 300)
            await fulfillment(of: [finished], timeout: 5)
            cancellation.cancel()
            await pending.value
        }
    }

    func testSlowTreeLookupLeavesTimeForTheSmallBlob() async throws {
        let fixture = try makeStreamingFixture(size: 500, gatesTree: true)
        let clock = BlobStreamClock()
        let worker = GitX.HistoryExternalPreviewWorker(streamTiming: clock.timing)
        let cancellation = GitX.StagingReadCancellation()
        let pending = Task { try await worker.prepare(fixture.request, cancellation: cancellation) }
        defer {
            cancellation.cancel()
            pending.cancel()
            _ = FileManager.default.createFile(atPath: fixture.releaseTree.path, contents: nil)
            _ = FileManager.default.createFile(atPath: fixture.release.path, contents: nil)
        }
        try await waitForPanel { FileManager.default.fileExists(atPath: fixture.treeStarted.path) }
        clock.advance(to: 250)
        XCTAssertTrue(FileManager.default.createFile(atPath: fixture.releaseTree.path, contents: nil))
        try await waitForPanel { FileManager.default.fileExists(atPath: fixture.started.path) }
        clock.advance(to: 270)
        XCTAssertTrue(FileManager.default.createFile(atPath: fixture.release.path, contents: nil))
        let prepared = try await pending.value
        XCTAssertEqual(try Data(contentsOf: prepared.url), Data(repeating: 0x68, count: 500))
    }

    func testLFSStorageLookupHonorsTheRemainingStartupBudgetAndOwnerCancellation() async throws {
        let original = try GitX.HistoryFilePreview.externalRequest(for: committedNode("stored/content.bin"))
        for cancels in [false, true] {
            let fixture = try makeGatedGitFixture(original, gatesTree: true, gatesConfig: true)
            let clock = BlobStreamClock()
            let worker = GitX.HistoryExternalPreviewWorker(streamTiming: clock.timing)
            let cancellation = GitX.StagingReadCancellation()
            let finished = expectation(description: "History ends the gated LFS config read (cancel: \(cancels))")
            let pending = Task {
                defer { finished.fulfill() }
                return try await worker.prepare(fixture.request, cancellation: cancellation)
            }
            defer {
                cancellation.cancel()
                _ = FileManager.default.createFile(atPath: fixture.releaseTree.path, contents: nil)
                _ = FileManager.default.createFile(atPath: fixture.release.path, contents: nil)
            }
            try await waitForPanel { FileManager.default.fileExists(atPath: fixture.treeStarted.path) }
            clock.advance(to: 290)
            XCTAssertTrue(FileManager.default.createFile(atPath: fixture.releaseTree.path, contents: nil))
            try await waitForPanel { FileManager.default.fileExists(atPath: fixture.started.path) }
            if cancels {
                cancellation.cancel()
            } else {
                clock.advance(to: 300)
            }
            await fulfillment(of: [finished], timeout: 4)
            _ = FileManager.default.createFile(atPath: fixture.release.path, contents: nil)
            do {
                _ = try await pending.value
                XCTFail("The LFS object must not be published after the read is stopped")
            } catch {
                if cancels {
                    XCTAssertTrue(error is CancellationError)
                } else {
                    guard case GitX.HistoryExternalPreviewError.gitReadStartupTimedOut = error else {
                        XCTFail("Expected History startup timeout, received \(error)")
                        continue
                    }
                }
            }
        }
    }

    func testHistoryReadDeadlineErrorSheetsExplainTheFailedPhase() async throws {
        for (inactivity, attachment, message) in [
            (false, "History Open - Git Startup Timeout", "Git took too long to prepare this file. Try opening it again."),
            (true, "History Open - Git Read Stalled", "Git stopped making progress while reading this file. Try opening it again."),
        ] {
            let clock = BlobStreamClock()
            let watchdog = GitX.HistoryBlobStreamWatchdog(timing: clock.timing) {}
            watchdog.start()
            if inactivity {
                watchdog.receivedProgress()
            }
            clock.advance(to: inactivity ? 120 : 300)
            do {
                // Startup can expire before launch; an idle stream has already been launched and is terminated by signal.
                let termination: any Error = inactivity
                    ? NSError(domain: PBTaskErrorDomain, code: Int(PBTaskErrorCode.caughtSignalError.rawValue))
                    : CocoaError(.userCancelled)
                try watchdog.complete(.failure(termination), cancelled: false)
                XCTFail("Expected expiration before presenting an error")
            } catch {
                XCTAssertEqual(error.localizedDescription, message)
                try await captureHistoryErrorSheet(error, named: attachment)
            }
        }
    }

    private func captureHistoryErrorSheet(_ error: any Error, named attachment: String) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 360), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let owner = GitX.PBGitWindowController(window: window)
        defer {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .cancel)
            }
            window.close()
        }
        window.orderFront(nil)
        owner.showErrorSheet(error)
        try await waitForPanel { window.attachedSheet != nil }
        try attachScreenshot(of: XCTUnwrap(window.attachedSheet), named: attachment)
    }

    func testCancellingAStreamingBlobReadStopsItsGitProcess() async throws {
        let fixture = try makeStreamingFixture()
        let cancellation = GitX.StagingReadCancellation()
        let worker = GitX.HistoryExternalPreviewWorker()
        let finished = expectation(description: "cancelled worker returns")
        let pending = Task {
            defer { finished.fulfill() }
            do {
                _ = try await worker.prepare(fixture.request, cancellation: cancellation)
                XCTFail("A retired blob read must cancel without releasing the Git command")
            } catch is CancellationError {} catch {
                XCTFail("Unexpected stream failure: \(error)")
            }
        }
        defer {
            cancellation.cancel()
            pending.cancel()
            _ = FileManager.default.createFile(atPath: fixture.release.path, contents: nil)
        }
        try await waitForPanel { FileManager.default.fileExists(atPath: fixture.started.path) }
        let pid = try XCTUnwrap(Int32(String(contentsOf: fixture.started, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertGreaterThan(pid, 0)
        cancellation.cancel()
        let result = await XCTWaiter.fulfillment(of: [finished], timeout: 10)
        XCTAssertEqual(result, .completed)
        if result == .completed, pid > 0 {
            let status = kill(pid, 0)
            let failure = errno
            XCTAssertEqual(status, -1)
            XCTAssertEqual(failure, ESRCH, "The wrapper process must have exited")
        }
    }

    private struct StreamingFixture {
        let request: GitX.HistoryExternalPreviewRequest
        let started: URL
        let release: URL
        let treeStarted: URL
        let releaseTree: URL
    }

    private func makeStreamingFixture(size: Int = 256 * 1024, gatesTree: Bool = false) throws -> StreamingFixture {
        try Data(repeating: 0x68, count: size).write(to: directory.appendingPathComponent("large.txt"))
        try git(["add", "--", "large.txt"])
        try git(["commit", "-q", "-m", "Add a regular blob to stream"])
        let original = try GitX.HistoryFilePreview.externalRequest(for: committedNode("large.txt"))
        return try makeGatedGitFixture(original, gatesTree: gatesTree)
    }

    private func makeGatedGitFixture(
        _ original: GitX.HistoryExternalPreviewRequest, gatesTree: Bool, gatesConfig: Bool = false
    ) throws -> StreamingFixture {
        let gateDirectory = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: gateDirectory, withIntermediateDirectories: false)
        let executable = gateDirectory.appendingPathComponent("preview-git")
        let started = gateDirectory.appendingPathComponent("stream-started")
        let release = gateDirectory.appendingPathComponent("allow-stream")
        let treeStarted = gateDirectory.appendingPathComponent("tree-started")
        let releaseTree = gateDirectory.appendingPathComponent("allow-tree")
        if gatesTree {
            try Data().write(to: gateDirectory.appendingPathComponent("hold-tree"))
        }
        if gatesConfig {
            try Data().write(to: gateDirectory.appendingPathComponent("hold-config"))
        }
        let script = #"""
        #!/bin/sh
        fixture=$(dirname "$0")
        wait_for_gate() {
            printf '%s\n' "$$" > "$fixture/$1-started.tmp"
            mv "$fixture/$1-started.tmp" "$fixture/$1-started"
            attempts=0
            until [ -f "$fixture/allow-$1" ]; do
                attempts=$((attempts + 1))
                [ "$attempts" -lt 300 ] || exit 124
                sleep 0.05
            done
        }
        if [ -f "$fixture/hold-config" ]; then
            if [ "$4" = config ] || [ "$2" = config ]; then
                wait_for_gate stream
            fi
        elif [ "$4" = cat-file ] && [ "$5" = blob ]; then
            wait_for_gate stream
        fi
        if [ "$4" = ls-tree ] && [ -f "$fixture/hold-tree" ]; then
            wait_for_gate tree
        fi
        exec /usr/bin/git "$@"
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let request = GitX.HistoryExternalPreviewRequest(
            repository: GitX.QuickLookGitRepositoryDescriptor(
                executablePath: executable.path, gitDirectoryPath: original.repository.gitDirectoryPath,
                workingDirectoryPath: original.repository.workingDirectoryPath
            ),
            revision: original.revision, rawPath: original.rawPath, path: original.path
        )
        return StreamingFixture(request: request, started: started, release: release, treeStarted: treeStarted, releaseTree: releaseTree)
    }

    private final nonisolated class BlobStreamClock: Sendable {
        private typealias Action = @Sendable () -> Void
        private struct State {
            var now: TimeInterval = 0
            var pending: [(deadline: TimeInterval, action: Action)] = []
        }

        private let state = Mutex(State())

        var timing: GitX.HistoryBlobStreamTiming {
            GitX.HistoryBlobStreamTiming(startupLimit: 300, inactivityLimit: 120, now: { self.state.withLock { $0.now } }) { delay, action in
                self.state.withLock { $0.pending.append(($0.now + delay, action)) }
            }
        }

        func advance(to now: TimeInterval, runChecks: Bool = true) {
            let due = state.withLock { state -> [Action] in
                state.now = now
                guard runChecks else { return [] }
                let due = state.pending.filter { $0.deadline <= now }
                state.pending.removeAll { $0.deadline <= now }
                return due.map(\.action)
            }
            due.forEach { $0() }
        }
    }

    func testQuickLookCanReadThePreviewItemOffTheMainActor() async {
        let item = GitX.HistoryExternalPreviewFile(url: directory).quickLookItem(title: "Loading…")
        let (url, title) = await Task.detached {
            let preview: any QLPreviewItem = item
            return (preview.previewItemURL, preview.previewItemTitle)
        }.value
        XCTAssertEqual(url, directory)
        XCTAssertEqual(title, "Loading…")
    }

    func testSizeLimitedLFSReadsSkipDigestButFileReadsStillVerify() throws {
        let pointerText = try store(Data(repeating: 0, count: 513))
        let bytes = Data(pointerText.utf8)
        let pointer = try XCTUnwrap(GitXCore.LFSPointer.parse(bytes))
        let inspector = try XCTUnwrap(GitX.LFSPointerInspector(repository: repository))
        try Data(repeating: 1, count: 513).write(to: XCTUnwrap(inspector.objectURL(for: pointer)))
        XCTAssertEqual(inspector.resolve(bytes, path: "model.bin", maximumObjectBytes: 512), .pointer(pointer, .tooLargeToPreview))
        XCTAssertEqual(inspector.resolve(bytes, path: "model.bin"), .pointer(pointer, .incomplete))
    }

    func testFlowReportsMissingAndOversizedLFSFilesAlongsideRegularSource() async throws {
        try ".gitattributes".write(to: directory, contents: "*.swift filter=lfs -text\nplain.swift -filter\n")
        try "missing.swift".write(to: directory, contents: Self.pointerText)
        try "large.swift".write(to: directory, contents: store(Data(repeating: 0x20, count: 513)))
        try "plain.swift".write(to: directory, contents: "func plain() {}\n")
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", "Add sources with LFS objects"])
        let result = try await GitX.HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .comparisonWithDiagnostics(repositoryURL: directory, base: "HEAD^", target: "HEAD", limits: .init(maximumBlobBytes: 512))
        XCTAssertEqual(result.comparison.files.count, 1)
        XCTAssertEqual(result.diagnostics.map(\.path), ["large.swift", "missing.swift"])
        XCTAssertEqual(result.diagnostics.map(\.severity), [.warning, .warning])
        XCTAssertEqual(result.diagnostics.first?.code, .resourceLimit)
        let warning = try XCTUnwrap(result.diagnostics.first)
        XCTAssertEqual(
            "large.swift: \(warning.message)",
            GitX.HistoryFlowRevisionProviderError.lfsObjectExceedsBlobLimit(path: "large.swift", limit: 512, size: 513).description
        )
    }

    func testHistoryImageReadsExactBlobWhenBothRangeEndpointsResolve() throws {
        let path = "New..swift"
        try "New".write(to: directory, contents: "range endpoint")
        try Self.storedImage.write(to: directory.appendingPathComponent(path))
        try git(["add", "--", "New", path])
        try git(["commit", "-q", "-m", "Add ambiguous image path"])
        try git(["branch", "swift"])

        let controller = GitX.PBWebHistoryController()
        let view = PBNativeContentView(frame: .zero)
        var source = imageSource
        source[PBNativeImageSourceRevisionsKey] = try [exporter().1]
        XCTAssertEqual(controller.nativeContentView(view, imageDataForPath: path, section: 0, imageSource: source), Self.storedImage)

        let stagedPath = "1:foo"
        try Self.storedImage.write(to: directory.appendingPathComponent(stagedPath))
        try git(["add", "--", stagedPath])
        source[PBNativeImageSourceRevisionsKey] = [":"]
        XCTAssertEqual(controller.nativeContentView(view, imageDataForPath: stagedPath, section: 0, imageSource: source), Self.storedImage)
    }

    func testRawHistoryImageRequiresAPathAndPreservesColonsInIndexNames() throws {
        let controller = GitX.PBWebHistoryController()
        XCTAssertNil(controller.data(forGitObject: "HEAD", imageSource: imageSource))
        XCTAssertNil(controller.data(forGitObject: "HEAD:../outside", imageSource: imageSource))
        XCTAssertNil(controller.data(forGitObject: "HEAD^:notes.txt", imageSource: imageSource))
        try Self.storedImage.write(to: directory.appendingPathComponent("3:raw"))
        try git(["add", "--", "3:raw"])
        XCTAssertEqual(controller.data(forGitObject: ":3:raw", imageSource: imageSource), Self.storedImage)
    }

    func testHistoryImageCallbackShowsNoImageUntilTheObjectIsDownloaded() {
        let controller = GitX.PBWebHistoryController()
        let view = PBNativeContentView(frame: .zero)
        XCTAssertNil(controller.nativeContentView(view, imageDataForPath: "assets/logo.png", section: 0, imageSource: imageSource))
        XCTAssertEqual(
            controller.nativeContentView(view, imageDataForPath: "stored/image.png", section: 0, imageSource: imageSource),
            Self.storedImage
        )
        XCTAssertEqual(controller.data(forGitObject: "HEAD:assets/logo.png", imageSource: imageSource), Data(Self.pointerText.utf8),
                       "The raw object reader keeps returning the blob")
        let workingTree: [String: Any] = [PBNativeImageSourceWorkingTreeKey: true, PBNativeImageSourceWorkingTreeURLKey: directory as URL]
        XCTAssertEqual(
            controller.nativeContentView(view, imageDataForPath: "assets/logo.png", section: 0, imageSource: workingTree),
            Data(Self.pointerText.utf8),
            "Without Git to ask, the working file is shown as it is"
        )
    }
}

private extension String {
    func write(to directory: URL, contents: String) throws {
        let url = directory.appendingPathComponent(self)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }
}
