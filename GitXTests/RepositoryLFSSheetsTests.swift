import CryptoKit
@testable import GitX
import GitXCore
import XCTest

/// The Git LFS Details, confirmation and progress sheets, and the window's download menu eligibility.
@MainActor
final class RepositoryLFSSheetsTests: XCTestCase {
    private typealias Snapshot = GitX.RepositoryLFSStatusSnapshot
    private static let checkoutPayload = Data("content".utf8)
    private let available = LFSToolStatus.available(version: "3.8.1")

    private func summary(_ paths: [String], truncated: Bool = false) -> LFSWorktreeSummary {
        LFSWorktreeSummary(pointerCount: paths.count + 1, notDownloadedPaths: paths, notDownloadedBytes: 4000 * Int64(paths.count), isTruncated: truncated)
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    // MARK: Details

    func testDetailsOffersDownloadAllAndListsTheFilesNotDownloaded() throws {
        let sheet = GitX.RepositoryLFSDetailsSheet(snapshot: Snapshot(tool: available, summary: summary(["a.bin", "assets/b c.png"])))
        XCTAssertTrue(sheet.canDownloadAll)
        XCTAssertEqual(sheet.alert.messageText, "Git LFS")
        XCTAssertEqual(sheet.alert.buttons.map(\.title), ["Download All…", "Close"])
        XCTAssertEqual(sheet.alert.buttons.map { $0.accessibilityIdentifier() }, ["GitX.LFS.Details.DownloadAll", "GitX.LFS.Details.Close"])
        XCTAssertEqual(sheet.pathList.string, "a.bin\nassets/b c.png")
        XCTAssertFalse(sheet.pathList.isEditable)
        XCTAssertEqual(sheet.pathList.accessibilityIdentifier(), "GitX.LFS.Details.Paths")
        XCTAssertNotNil(sheet.alert.accessoryView)

        let host = window()
        var choices: [Bool] = []
        sheet.present(for: host) { choices.append($0) }
        XCTAssertTrue(host.attachedSheet === sheet.alert.window)
        try attachScreenshot(of: XCTUnwrap(sheet.alert.window.contentView), named: "Git LFS - Details")
        host.endSheet(sheet.alert.window, returnCode: .alertFirstButtonReturn)
        XCTAssertEqual(choices, [true])
    }

    func testDetailsWithoutAUsableToolOnlyExplains() {
        for tool in [LFSToolStatus.missing, .unsupported(version: "2.13.3"), .unrecognized] {
            let sheet = GitX.RepositoryLFSDetailsSheet(snapshot: Snapshot(tool: tool, summary: summary(["a.bin"])))
            XCTAssertFalse(sheet.canDownloadAll, "\(tool)")
            XCTAssertEqual(sheet.alert.buttons.map(\.title), ["Close"])
            XCTAssertEqual(sheet.alert.informativeText, LFSPresentation.detailsText(summary: summary(["a.bin"]), tool: tool))
            let host = window()
            var choices: [Bool] = []
            sheet.present(for: host) { choices.append($0) }
            host.endSheet(sheet.alert.window, returnCode: .alertFirstButtonReturn)
            XCTAssertEqual(choices, [false], "Close is the first button when there is nothing to download")
        }
        let downloaded = GitX.RepositoryLFSDetailsSheet(snapshot: Snapshot(tool: available, summary: summary([])))
        XCTAssertFalse(downloaded.canDownloadAll)
        XCTAssertNil(downloaded.alert.accessoryView)
        XCTAssertEqual(downloaded.alert.informativeText, "Every Git LFS file in this checkout is downloaded.")
    }

    func testDetailsListsAtMostTheVisibleLimit() {
        let paths = (0 ... GitX.RepositoryLFSDetailsSheet.visiblePathLimit).map { "file\($0).bin" }
        let sheet = GitX.RepositoryLFSDetailsSheet(snapshot: Snapshot(tool: available, summary: summary(paths)))
        let lines = sheet.pathList.string.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, GitX.RepositoryLFSDetailsSheet.visiblePathLimit + 1)
        XCTAssertEqual(lines.last, "…and 1 more")
    }

    // MARK: Confirmation

    func testConfirmationNamesHowManyFilesItWillDownload() throws {
        let one = try GitX.RepositoryLFSDownloadConfirmation.alert(for: LFSDownloadPlan.make(.paths(["a.bin"])).get(), summary: summary(["a.bin", "b.bin"]))
        XCTAssertEqual(one.messageText, "Download Git LFS content for 1 file?")
        XCTAssertEqual(one.buttons.map(\.title), ["Download", "Cancel"])
        XCTAssertEqual(one.buttons.map { $0.accessibilityIdentifier() }, ["GitX.LFS.Confirm.Download", "GitX.LFS.Confirm.Cancel"])
        let all = try GitX.RepositoryLFSDownloadConfirmation.alert(for: LFSDownloadPlan.make(.all).get(), summary: summary(["a.bin", "b.bin"]))
        XCTAssertEqual(all.messageText, "Download Git LFS content for 2 files?")
        XCTAssertTrue(all.informativeText.contains("writing the files cannot be interrupted"))
    }

    // MARK: Progress

    func testProgressSheetIsDeterminateWhileFetchingAndCannotCancelWhileFinishing() throws {
        let sheet = GitX.RepositoryLFSDownloadSheet()
        XCTAssertEqual(sheet.panel.accessibilityIdentifier(), "GitX.LFS.Download")
        sheet.show(.fetching(fraction: nil, detail: nil))
        XCTAssertEqual(sheet.titleLabel.stringValue, "Downloading Git LFS content…")
        XCTAssertEqual(sheet.detailLabel.stringValue, "Contacting the remote…")
        XCTAssertTrue(sheet.progress.isIndeterminate)
        XCTAssertTrue(sheet.cancelButton.isEnabled)

        sheet.show(.fetching(fraction: 0.4, detail: "2 of 5 files — 4 MB of 10 MB"))
        XCTAssertFalse(sheet.progress.isIndeterminate)
        XCTAssertEqual(sheet.progress.doubleValue, 40, accuracy: 0.001)
        XCTAssertEqual(sheet.detailLabel.stringValue, "2 of 5 files — 4 MB of 10 MB")
        sheet.panel.contentView?.layoutSubtreeIfNeeded()
        try attachScreenshot(of: XCTUnwrap(sheet.panel.contentView), named: "Git LFS - Download - Fetching")

        sheet.show(.finishing)
        XCTAssertEqual(sheet.titleLabel.stringValue, "Finishing…")
        XCTAssertTrue(sheet.progress.isIndeterminate)
        XCTAssertFalse(sheet.cancelButton.isEnabled)
        try attachScreenshot(of: XCTUnwrap(sheet.panel.contentView), named: "Git LFS - Download - Finishing")
    }

    func testProgressSheetRunsTheOperationAndClosesWithItsFinalPhase() throws {
        let fake = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXLFSSheet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fake) }
        let executable = fake.appendingPathComponent("git")
        try "#!/bin/sh\n[ \"$2\" = fetch ] && sleep 30\nexit 0\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let plan = try LFSDownloadPlan.make(.all).get()
        let host = window()
        let sheet = GitX.RepositoryLFSDownloadSheet()
        let closed = expectation(description: "the sheet closes")
        var final: GitX.RepositoryLFSDownloadOperation.Phase?
        sheet.run(for: host, operation: { update in
            GitX.RepositoryLFSDownloadOperation(plan: plan, writer: nil, makeTask: { arguments in
                PBTask(launchPath: executable.path, arguments: arguments, inDirectory: fake.path)
            }, update: update)
        }) { phase in
            final = phase
            closed.fulfill()
        }
        XCTAssertTrue(host.attachedSheet === sheet.panel)
        sheet.cancelButton.performClick(nil)
        wait(for: [closed], timeout: 10)
        XCTAssertEqual(final, .cancelled)
        XCTAssertNil(host.attachedSheet)
    }

    // MARK: Window eligibility

    func testWindowHidesDownloadOutsideCheckoutsThatUseGitLFS() {
        let controller = GitX.PBGitWindowController(window: NSWindow())
        let item = NSMenuItem(title: "Download LFS Content", action: #selector(GitX.PBGitWindowController.downloadLFSContent(_:)), keyEquivalent: "")
        item.representedObject = ["a.bin"]
        XCTAssertEqual(controller.lfsStatusSnapshot, Snapshot.none)
        XCTAssertFalse(controller.validateLFSDownload(item))
        XCTAssertTrue(item.isHidden)
        XCTAssertFalse(controller.validateMenuItem(item))
        controller.downloadLFSContent(item)
        XCTAssertNil(controller.window?.attachedSheet, "Without a repository nothing is downloaded")
    }

    func testFlowNamesContentThatIsNotDownloaded() {
        XCTAssertEqual(
            GitX.HistoryFlowRevisionProviderError.lfsObjectNotDownloaded("Generated.swift").description,
            "Generated.swift: \(LFSPresentation.flowSkipReason)."
        )
    }

    // MARK: Window downloads

    /// A repository window whose downloads run a fake git-lfs; `fetch` waits until `release()` unless told otherwise.
    @MainActor
    private struct RepositoryWindow {
        let document: GitX.PBGitRepositoryDocument
        let controller: GitX.PBGitWindowController
        let window: NSWindow
        let directory: URL

        var invocations: [String] {
            let log = (try? String(contentsOf: directory.appendingPathComponent("invocations"), encoding: .utf8)) ?? ""
            return log.split(separator: "\n").map(String.init)
        }

        func release() throws {
            try Data().write(to: directory.appendingPathComponent("release"))
        }

        func close() {
            controller.close()
            document.repository.revisionList?.cleanup()
            document.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func repositoryWindow(
        fetch: String = "while [ ! -f release ]; do sleep 0.05; done",
        checkout: String = "exit 0",
        trackedPaths: [String] = [],
        mutations: GitX.RepositoryLocalMutationRegistry = .shared
    ) throws -> RepositoryWindow {
        let ready = expectation(description: "Git is available")
        PBGitBinary.whenAvailable { _, _ in ready.fulfill() }
        wait(for: [ready], timeout: 10)
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXLFSWindow-\(UUID().uuidString)")
        let checkoutURL = directory.appendingPathComponent("checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: checkoutURL, withIntermediateDirectories: true)
        try GitXTestGitFixture.run(["init", "-q", "-b", "main"], in: checkoutURL)
        if !trackedPaths.isEmpty {
            try "*.bin filter=lfs\n".write(to: checkoutURL.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
            let payload = Self.checkoutPayload
            try payload.write(to: directory.appendingPathComponent("checkout-payload"))
            let oid = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(oid)\nsize \(payload.count)\n"
            for path in trackedPaths {
                try pointer.write(to: checkoutURL.appendingPathComponent(path), atomically: true, encoding: .utf8)
            }
            try GitXTestGitFixture.run(["-c", "filter.lfs.process=", "-c", "filter.lfs.clean=", "-c", "filter.lfs.required=false", "add", "-A"], in: checkoutURL)
        }
        try GitXTestGitFixture.run(["commit", "-q", "--allow-empty", "-m", "fixture"], in: checkoutURL)
        let executable = directory.appendingPathComponent("git")
        try """
        #!/bin/sh
        fixture=$(dirname "$0")
        case "$1 $2" in
        "lfs version") printf '%s\\n' 'git-lfs/3.8.1 (GitX fixture)' ;;
        "lfs fetch"|"lfs checkout")
            cd "$fixture" || exit 1
            echo "$2" >> invocations
            case "$2" in
            fetch) \(fetch) ;;
            checkout) \(checkout) ;;
            esac
            ;;
        *) exec /usr/bin/git "$@" ;;
        esac
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let document = try GitX.PBGitRepositoryDocument(contentsOf: checkoutURL, ofType: PBGitRepositoryDocumentType)
        let host = window()
        let controller = GitX.PBGitWindowController(window: host)
        controller.lfsStatusExecutableOverride = executable.path
        document.addWindowController(controller)
        XCTAssertNotNil(controller.repository)
        controller.makeLFSDownloadOperation = { _, plan, update in
            GitX.RepositoryLFSDownloadOperation(plan: plan, writer: nil, mutations: mutations, makeTask: { arguments in
                PBTask(launchPath: executable.path, arguments: arguments, inDirectory: directory.path)
            }, update: update)
        }
        return RepositoryWindow(document: document, controller: controller, window: host, directory: directory)
    }

    private func spin(until description: String, in window: NSWindow? = nil, _ condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 10)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
        let sheet = window?.attachedSheet
        XCTAssertTrue(
            condition(),
            "Timed out waiting for \(description); sheet \(String(describing: sheet?.accessibilityIdentifier())) has \(texts(in: sheet)) and \(buttons(in: sheet))"
        )
    }

    /// True when `sheet` is the download confirmation; AppKit reorders an alert's buttons once it lays them out.
    private func isConfirmation(_ sheet: NSWindow?) -> Bool {
        descendants(of: sheet?.contentView, as: NSButton.self).contains { $0.accessibilityIdentifier() == "GitX.LFS.Confirm.Download" }
    }

    private func descendants<T: NSView>(of view: NSView?, as type: T.Type) -> [T] {
        guard let view else { return [] }
        return view.subviews.flatMap { subview -> [T] in
            ((subview as? T).map { [$0] } ?? []) + descendants(of: subview, as: type)
        }
    }

    private func texts(in sheet: NSWindow?) -> [String] {
        descendants(of: sheet?.contentView, as: NSTextField.self).map(\.stringValue)
    }

    private func buttons(in sheet: NSWindow?) -> [String] {
        descendants(of: sheet?.contentView, as: NSButton.self).map(\.title).filter { !$0.isEmpty }
    }

    func testARefusedSelectionExplainsWhyAndCanDownloadEverythingInstead() throws {
        let repository = try repositoryWindow()
        defer { repository.close() }

        repository.controller.downloadLFS(.paths(["a, b.bin"]))
        let refusal = try XCTUnwrap(repository.window.attachedSheet)
        XCTAssertTrue(texts(in: refusal).contains("The Git LFS content cannot be downloaded"))
        XCTAssertTrue(texts(in: refusal).contains(LFSDownloadPlanIssue.inexpressiblePath("a, b.bin").message))
        XCTAssertEqual(Set(buttons(in: refusal)), ["Download All…", "Cancel"])
        XCTAssertEqual(
            descendants(of: refusal.contentView, as: NSButton.self).first { $0.title == "Download All…" }?.accessibilityIdentifier(),
            "GitX.LFS.Refused.DownloadAll"
        )
        try attachScreenshot(of: XCTUnwrap(refusal.contentView), named: "Git LFS - Download refused")

        repository.window.endSheet(refusal, returnCode: .alertFirstButtonReturn)
        spin(until: "the Download All confirmation", in: repository.window) { isConfirmation(repository.window.attachedSheet) }
        let confirmation = try XCTUnwrap(repository.window.attachedSheet)
        repository.window.endSheet(confirmation, returnCode: .alertSecondButtonReturn)
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        XCTAssertNil(repository.window.attachedSheet, "Cancel downloads nothing")
        XCTAssertNil(repository.controller.activeLFSDownload)
        XCTAssertEqual(repository.invocations, [])
    }

    func testASelectionWithNothingToDownloadOnlyExplains() throws {
        let repository = try repositoryWindow()
        defer { repository.close() }

        repository.controller.downloadLFSContent(forSelectedPaths: ["a.bin"])
        let refusal = try XCTUnwrap(repository.window.attachedSheet, "Nothing in the selection is not downloaded")
        XCTAssertTrue(texts(in: refusal).contains(LFSDownloadPlanIssue.noPaths.message))
        XCTAssertEqual(buttons(in: refusal), ["OK"])
        repository.window.endSheet(refusal, returnCode: .alertFirstButtonReturn)
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        XCTAssertNil(repository.window.attachedSheet, "OK offers nothing more")
    }

    func testDownloadAllFromDetailsConfirmsShowsProgressAndRefreshesTheWindow() throws {
        let paths = ["a.bin", "b.bin"]
        let repository = try repositoryWindow(checkout: "tee checkout/a.bin < checkout-payload > checkout/b.bin", trackedPaths: paths)
        defer { repository.close() }
        spin(until: "the LFS status") { repository.controller.lfsStatusSnapshot.summary.notDownloadedPaths == paths }
        let snapshot = repository.controller.lfsStatusSnapshot
        XCTAssertTrue(snapshot.tool.isAvailable, "The fixture executable provides the tool version")
        var announcements: [String] = []
        let post = GitX.AccessibilityAnnouncer.post
        GitX.AccessibilityAnnouncer.post = { message, _ in announcements.append(message) }
        defer { GitX.AccessibilityAnnouncer.post = post }

        repository.controller.showLFSDetails(snapshot)
        let details = try XCTUnwrap(repository.window.attachedSheet)
        repository.window.endSheet(details, returnCode: .alertFirstButtonReturn)
        spin(until: "the confirmation", in: repository.window) { isConfirmation(repository.window.attachedSheet) }
        let confirmation = try XCTUnwrap(repository.window.attachedSheet)
        repository.window.endSheet(confirmation, returnCode: .alertFirstButtonReturn)

        spin(until: "the fetch") { repository.invocations == ["fetch"] }
        let progress = try XCTUnwrap(repository.window.attachedSheet)
        XCTAssertEqual(progress.accessibilityIdentifier(), "GitX.LFS.Download")
        let active = try XCTUnwrap(repository.controller.activeLFSDownload)
        repository.controller.downloadLFS(.all)
        XCTAssertTrue(repository.window.attachedSheet === progress, "A second request waits for the running download")
        XCTAssertTrue(repository.controller.activeLFSDownload === active)

        try repository.release()
        spin(until: "the download to finish", in: repository.window) {
            repository.controller.activeLFSDownload == nil && repository.window.attachedSheet == nil
        }
        XCTAssertEqual(repository.invocations, ["fetch", "checkout"])
        XCTAssertEqual(active.phase, .finished(.checkedOut))
        XCTAssertTrue(announcements.contains("Git LFS content downloaded"))
        spin(until: "the refreshed LFS status", in: repository.window) {
            let summary = repository.controller.lfsStatusSnapshot.summary
            return summary.pointerCount == paths.count && summary.notDownloadedPaths.isEmpty
        }
        for path in paths {
            let file = repository.directory.appendingPathComponent("checkout", isDirectory: true).appendingPathComponent(path)
            XCTAssertEqual(try Data(contentsOf: file), Self.checkoutPayload, path)
        }
    }

    func testAFailedFetchExplainsTheFailure() throws {
        let repository = try repositoryWindow(fetch: "echo 'batch request: missing protocol' >&2; exit 2")
        defer { repository.close() }

        repository.controller.downloadLFS(.all)
        try XCTUnwrap(repository.window.attachedSheet).endSheetIn(repository.window, returnCode: .alertFirstButtonReturn)
        spin(until: "the failure") { texts(in: repository.window.attachedSheet).contains("The Git LFS download failed") }
        XCTAssertEqual(repository.invocations, ["fetch"], "A failed fetch never checks out")
        XCTAssertNil(repository.controller.activeLFSDownload)
        let failure = try XCTUnwrap(repository.window.attachedSheet)
        XCTAssertEqual(buttons(in: failure), ["OK"])
        try attachScreenshot(of: XCTUnwrap(failure.contentView), named: "Git LFS - Download failed")
        repository.window.endSheet(failure, returnCode: .alertFirstButtonReturn)
    }

    func testACheckoutDeferredByQuittingSaysHowToFinish() throws {
        let mutations = GitX.RepositoryLocalMutationRegistry()
        mutations.sealAdmission()
        let repository = try repositoryWindow(fetch: "exit 0", mutations: mutations)
        defer { repository.close() }

        repository.controller.downloadLFS(.all)
        try XCTUnwrap(repository.window.attachedSheet).endSheetIn(repository.window, returnCode: .alertFirstButtonReturn)
        spin(until: "the deferral") { texts(in: repository.window.attachedSheet).contains("Downloaded; checkout deferred") }
        XCTAssertEqual(repository.invocations, ["fetch"], "A sealed checkout never runs")
        try repository.window.endSheet(XCTUnwrap(repository.window.attachedSheet), returnCode: .alertFirstButtonReturn)
    }

    func testAClosedWindowSkipsTheRefreshAfterADownload() throws {
        let repository = try repositoryWindow(fetch: "exit 0", checkout: "while [ ! -f release ]; do sleep 0.05; done")
        defer { repository.close() }
        var refreshes = 0
        repository.controller.refreshLFSCheckout = { _ in refreshes += 1 }
        repository.controller.downloadLFS(.all)
        try XCTUnwrap(repository.window.attachedSheet).endSheetIn(repository.window, returnCode: .alertFirstButtonReturn)
        spin(until: "checkout starts") { repository.invocations == ["fetch", "checkout"] }
        let operation = try XCTUnwrap(repository.controller.activeLFSDownload)
        repository.controller.close()
        try repository.release()
        spin(until: "checkout completes") { operation.phase.isFinal }
        XCTAssertEqual(operation.phase, .finished(.checkedOut))
        XCTAssertEqual(refreshes, 0)
    }

    func testTheStatusBarShowsTheCheckoutsLFSStatusAndItsDetailsOpenTheSheet() throws {
        let ready = expectation(description: "Git is available")
        PBGitBinary.whenAvailable { _, _ in ready.fulfill() }
        wait(for: [ready], timeout: 10)
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXLFSStatusBar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try GitXTestGitFixture.run(["init", "-q", "-b", "main"], in: directory)
        try "*.bin filter=lfs\n".write(to: directory.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        let oid = String(repeating: "a", count: 64)
        try "version https://git-lfs.github.com/spec/v1\noid sha256:\(oid)\nsize 4000\n"
            .write(to: directory.appendingPathComponent("model.bin"), atomically: true, encoding: .utf8)
        try GitXTestGitFixture.run(["add", "-A"], in: directory)
        try GitXTestGitFixture.run(["commit", "-q", "-m", "LFS"], in: directory)
        let previousVisibility = GitX.ApplicationSettings.repositoryStatusBarVisible
        GitX.ApplicationSettings.repositoryStatusBarVisible = true
        defer { GitX.ApplicationSettings.repositoryStatusBarVisible = previousVisibility }

        let document = try GitX.PBGitRepositoryDocument(contentsOf: directory, ofType: PBGitRepositoryDocumentType)
        document.makeWindowControllers()
        let controller = try XCTUnwrap(document.windowControllers.first as? GitX.PBGitWindowController)
        let host = try XCTUnwrap(controller.window)
        defer {
            if let sheet = host.attachedSheet {
                host.endSheet(sheet)
            }
            controller.close()
            document.repository.revisionList?.cleanup()
            document.close()
        }
        func statusBar(in view: NSView?) -> GitX.RepositoryStatusBarView? {
            guard let view else { return nil }
            return (view as? GitX.RepositoryStatusBarView) ?? view.subviews.lazy.compactMap { statusBar(in: $0) }.first
        }
        let bar = try XCTUnwrap(statusBar(in: host.contentView), "The repository window installs its status bar")

        // The window's own scan finds the pointer that isn't downloaded, so the status bar offers Details.
        spin(until: "the Git LFS status") { !bar.lfsDetailsButton.isHidden }
        XCTAssertFalse(bar.lfsLabel.isHidden)
        bar.lfsDetailsButton.performClick(nil)
        let details = try XCTUnwrap(host.attachedSheet, "Details opens the window's Git LFS sheet")
        XCTAssertEqual(details.accessibilityIdentifier(), "GitX.LFS.Details")
    }
}

private extension NSWindow {
    /// Ends this sheet on `parent`, as clicking the button with `returnCode` does.
    func endSheetIn(_ parent: NSWindow, returnCode: NSApplication.ModalResponse) {
        parent.endSheet(self, returnCode: returnCode)
    }
}
