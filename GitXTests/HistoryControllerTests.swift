import AppKit
import CryptoKit
import Darwin
import ForgeKit
import ObjectiveC.runtime
import XCTest

@MainActor
// swift6-safety-justification: XCTest owns the test case lifetime, while every mutable access is confined to the main actor.
final class HistoryControllerTests: XCTestCase, @unchecked Sendable {
    private var completedBackgroundSearches = 0

    // swift6-safety-justification: The fixture stores an immutable reference and confines its use to the caller's queue.
    private final class UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value

        init(_ value: Value) {
            self.value = value
        }
    }

    func testStagingListRestoresRawSelectionAcrossPresentationChanges() throws {
        try fixture.write("indexed\n", to: "selection-staged.txt")
        try fixture.git(["add", "selection-staged.txt"])
        try fixture.write("working\n", to: "selection-unstaged.txt")
        let pane = try openStagingPane()
        let list = pane.fileListController
        let path = Data("selection-unstaged.txt".utf8)
        for layout in [PBStagingListLayout.splitTables, .sectionedList] {
            list.setListLayout(layout)
            let files = try XCTUnwrap(list.unstagedFilesController.arrangedObjects as? [PBChangedFile])
            try list.unstagedFilesController.setSelectedObjects([XCTUnwrap(files.first { $0.rawPath == path })])
            for sort in [PBStagingFileSortOrder.path, .status] {
                list.viewModel.sortOrder = sort
                list.viewModel.searchText = "selection"
                list.applyFilterAndSort()
                XCTAssertEqual(list.selectedFiles(forStagedContext: false).map(\.rawPath), [path])
                waitForIndexUpdate { repository.index.refresh() }
                XCTAssertEqual(list.selectedFiles(forStagedContext: false).map(\.rawPath), [path])
            }
            list.viewModel.searchText = "selection-staged"
            list.applyFilterAndSort()
            XCTAssertTrue(list.selectedFiles(forStagedContext: false).isEmpty)
            list.viewModel.searchText = ""
            list.applyFilterAndSort()
        }
    }

    func testStagingListCallbacksPublishCompleteSelectionsInBothLayouts() throws {
        try fixture.write("indexed\n", to: "callback-staged.txt")
        try fixture.git(["add", "callback-staged.txt"])
        try fixture.write("working\n", to: "callback-unstaged.txt")
        let pane = try openStagingPane()
        let list = pane.fileListController
        struct Entry: Equatable {
            let path: Data
            let staged: Bool
        }
        func identity() -> [Entry] {
            list.currentDiffRequests.map { Entry(path: $0.file.rawPath, staged: $0.staged) }
        }
        let original = list.onSelectionChange
        var callbacks: [[Entry]] = []
        list.onSelectionChange = {
            callbacks.append(identity())
            original?()
        }
        defer { list.onSelectionChange = original }
        let unstaged = Entry(path: Data("callback-unstaged.txt".utf8), staged: false)
        let staged = Entry(path: Data("callback-staged.txt".utf8), staged: true)
        for layout in [PBStagingListLayout.splitTables, .sectionedList] {
            list.setListLayout(layout)
            list.stagedFilesController.setSelectedObjects([])
            let file = try XCTUnwrap((list.unstagedFilesController.arrangedObjects as? [PBChangedFile])?.first { $0.rawPath == unstaged.path })
            list.unstagedFilesController.setSelectedObjects([file])
            for sort in [PBStagingFileSortOrder.path, .status] {
                list.viewModel.sortOrder = sort
                list.viewModel.searchText = "callback"
                callbacks = []
                list.applyFilterAndSort()
                XCTAssertEqual(callbacks, [[unstaged]], "One complete selection after presentation replacement")
                callbacks = []
                waitForIndexUpdate { repository.index.refresh() }
                XCTAssertFalse(callbacks.isEmpty)
                XCTAssertTrue(callbacks.allSatisfy { $0 == [unstaged] }, "Refresh must not expose transient deselection")
            }
            callbacks = []
            list.viewModel.searchText = "callback-staged"
            list.applyFilterAndSort()
            XCTAssertEqual(callbacks, [[]])
            list.viewModel.searchText = ""
            list.applyFilterAndSort()
            let restored = try XCTUnwrap((list.unstagedFilesController.arrangedObjects as? [PBChangedFile])?.first { $0.rawPath == unstaged.path })
            list.unstagedFilesController.setSelectedObjects([restored])
            callbacks = []
            if layout == .sectionedList {
                let table = list.sectionedTable
                let rows = (0 ..< table.numberOfRows).filter { row in
                    let path = (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? PBStagingFileCellView)?.pathField.stringValue
                    return path == "callback-staged.txt" || path == "callback-unstaged.txt"
                }
                XCTAssertEqual(rows.count, 2)
                table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
                XCTAssertEqual(callbacks, [[staged, unstaged]], "Both section controllers are synchronized before notification")
                XCTAssertTrue(waitForCondition {
                    let text = pane.diffPaneController.contentView.textView.string
                    return text.contains("+indexed") && text.contains("+working")
                })
                try attachScreenshot(of: pane.view, named: "Staging-Complete-Selection-Sectioned")
                callbacks = []
                list.setListLayout(.splitTables)
                XCTAssertEqual(callbacks, [[staged]], "Layout switch enforces exclusivity before notification")
            } else {
                let file = try XCTUnwrap((list.stagedFilesController.arrangedObjects as? [PBChangedFile])?.first { $0.rawPath == staged.path })
                list.stagedFilesController.setSelectedObjects([file])
                XCTAssertFalse(callbacks.isEmpty)
                XCTAssertTrue(callbacks.allSatisfy { $0 == [staged] }, "Split-table callbacks cannot expose both sides")
            }
            XCTAssertTrue(waitForCondition {
                let text = pane.diffPaneController.contentView.textView.string
                return text.contains("+indexed") && !text.contains("+working")
            })
            try attachScreenshot(of: pane.view, named: "Staging-Complete-Selection-Split")
        }
    }

    func testStagingLayoutMenuActionsPreserveSelectionAndCheckedState() throws {
        let previousLayout = PBApplicationSettings.stagingListLayout
        defer { PBApplicationSettings.stagingListLayout = previousLayout }
        try fixture.write("menu selection\n", to: "menu-layout-selected.txt")
        let pane = try openStagingPane()
        let list = pane.fileListController
        list.setListLayout(.splitTables)
        let path = Data("menu-layout-selected.txt".utf8)
        let file = try XCTUnwrap((list.unstagedFilesController.arrangedObjects as? [PBChangedFile])?.first { $0.rawPath == path })
        list.unstagedFilesController.setSelectedObjects([file])
        let original = list.onSelectionChange
        var callbacks: [[Data]] = []
        list.onSelectionChange = {
            callbacks.append(list.currentDiffRequests.map { $0.file.rawPath })
            original?()
        }
        defer { list.onSelectionChange = original }
        let action = NSSelectorFromString("changeListLayout:")
        for layout in [PBStagingListLayout.sectionedList, .splitTables] {
            let item = NSMenuItem(title: "Layout", action: action, keyEquivalent: "")
            item.target = pane
            item.tag = layout.rawValue
            callbacks = []
            XCTAssertTrue(NSApp.sendAction(action, to: pane, from: item))
            XCTAssertEqual(list.layout, layout)
            XCTAssertEqual(callbacks, [[path]])
            XCTAssertEqual(list.currentDiffRequests.map(\.staged), [false])
            XCTAssertTrue(pane.validate(item))
            XCTAssertEqual(item.state, .on)
            item.tag = layout == .sectionedList ? PBStagingListLayout.splitTables.rawValue : PBStagingListLayout.sectionedList.rawValue
            XCTAssertTrue(pane.validate(item))
            XCTAssertEqual(item.state, .off)
            item.tag = Int.max
            callbacks = []
            XCTAssertTrue(NSApp.sendAction(action, to: pane, from: item))
            XCTAssertEqual(list.layout, layout)
            XCTAssertTrue(callbacks.isEmpty)
            XCTAssertEqual(list.currentDiffRequests.map { $0.file.rawPath }, [path])
        }
        XCTAssertTrue(waitForCondition { pane.diffPaneController.contentView.textView.string.contains("+menu selection") })
    }

    func testSectionedCheckboxesAndMixedDoubleClickUsePublishedFiles() throws {
        try fixture.write("indexed\n", to: "control-staged.txt")
        try fixture.git(["add", "control-staged.txt"])
        try fixture.write("working\n", to: "control-unstaged.txt")
        let pane = try openStagingPane()
        let list = pane.fileListController
        list.setListLayout(.sectionedList)
        let table = list.sectionedTable
        func fileRow(_ path: String) throws -> Int {
            try XCTUnwrap((0 ..< table.numberOfRows).first { row in
                (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? PBStagingFileCellView)?.pathField.stringValue == path
            })
        }
        try table.selectRowIndexes(IndexSet([fileRow("control-staged.txt"), fileRow("control-unstaged.txt")]), byExtendingSelection: false)
        waitForIndexUpdate { list.perform(NSSelectorFromString("didDoubleClickTable:"), with: table) }
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .newlines), "control-unstaged.txt")
        let stagedCell = try XCTUnwrap(table.view(atColumn: 0, row: fileRow("control-unstaged.txt"), makeIfNecessary: true) as? PBStagingFileCellView)
        waitForIndexUpdate { stagedCell.checkbox.performClick(nil) }
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        let unstagedCell = try XCTUnwrap(table.view(atColumn: 0, row: fileRow("control-staged.txt"), makeIfNecessary: true) as? PBStagingFileCellView)
        waitForIndexUpdate { unstagedCell.checkbox.performClick(nil) }
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .newlines), "control-staged.txt")
        func header(_ title: String) throws -> PBStagingSectionHeaderView {
            let headers: [PBStagingSectionHeaderView] = (0 ..< table.numberOfRows).compactMap {
                table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? PBStagingSectionHeaderView
            }
            return try XCTUnwrap(headers.first { $0.masterCheckbox.tag == (title == "Staged files" ? 1 : 0) })
        }
        let stagedHeader = try header("Staged files")
        waitForIndexUpdate { stagedHeader.masterCheckbox.performClick(nil) }
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        let unstagedHeader = try header("Unstaged files")
        waitForIndexUpdate { unstagedHeader.masterCheckbox.performClick(nil) }
        XCTAssertEqual(try Set(fixture.git(["diff", "--cached", "--name-only"]).split(separator: "\n").map(String.init)), ["control-staged.txt", "control-unstaged.txt"])
        XCTAssertTrue(try fixture.git(["ls-files", "--others", "--exclude-standard"]).isEmpty)
    }

    func testHistoryWorkingPreviewCapturesBothSidesAndRoutesCommitLinks() throws {
        let path = "selected-preview.txt"
        try fixture.write("indexed snapshot\n", to: path)
        try fixture.git(["add", "--", path])
        try fixture.write("working snapshot\n", to: path)
        _ = try openStagingPane()
        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        let node = try XCTUnwrap(waitForTreeNode(fullPath: path))
        historyController.treeController.setSelectionIndexPath(node.indexPath)
        let fileView = try XCTUnwrap(historyController.value(forKey: "fileView") as? NSObject)
        let mode = try XCTUnwrap(fileView.value(forKey: "modeControl") as? NSSegmentedControl)
        let native = try XCTUnwrap(fileView.value(forKey: "nativeView") as? PBNativeContentView)
        mode.selectedSegment = 3
        fileView.perform(NSSelectorFromString("showFile"))
        XCTAssertTrue(waitForCondition { native.textView.string.contains("+indexed snapshot") && native.textView.string.contains("+working snapshot") })
        let sections = try XCTUnwrap(native.value(forKey: "currentDiffSections") as? [[String: Any]])
        XCTAssertEqual(sections.count, 2)
        let staged = try XCTUnwrap(sections[0][PBNativeSectionImageSourceKey] as? [String: Any])
        let unstaged = try XCTUnwrap(sections[1][PBNativeSectionImageSourceKey] as? [String: Any])
        XCTAssertEqual(staged[PBNativeImageSourceWorkingTreeKey] as? Bool, false)
        XCTAssertEqual(staged[PBNativeImageSourceRevisionsKey] as? [String], [":"])
        XCTAssertEqual(unstaged[PBNativeImageSourceWorkingTreeKey] as? Bool, true)
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "History-Selected-Working-Preview-Both-Sides")
        let head = try XCTUnwrap(repository.headCommit())
        native.delegate?.nativeContentView?(native, selectCommit: head.sha)
        XCTAssertTrue(waitForCondition { (self.historyController.commitController.selectedObjects.first as? PBGitCommit)?.sha == head.sha })
    }

    func testInteractiveMutationAdmissionCompletesOnMainAndReconcilesActualResults() throws {
        try fixture.write("asynchronous mutation fixture\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        let index = repository.index
        let file = try XCTUnwrap(index.indexChanges.first { $0.path == "nested/tracked.txt" })
        var completions = 0
        let staged = expectation(description: "asynchronous staging completes")
        XCTAssertTrue(index.stageFiles([file], completion: { success, error in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(success)
            XCTAssertNil(error)
            XCTAssertTrue(index.mutationReconciliationPending)
            completions += 1
            staged.fulfill()
        }))
        XCTAssertTrue(index.mutationReconciliationPending)
        XCTAssertEqual(completions, 0)
        wait(for: [staged], timeout: 10)
        XCTAssertTrue(waitForCondition { self.indexIsQuiescent(index) })
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try fixture.git(["show", ":nested/tracked.txt"]), "asynchronous mutation fixture\n")
        let unstaged = expectation(description: "asynchronous unstaging completes")
        XCTAssertTrue(index.unstageFiles([file], completion: { success, error in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(success)
            XCTAssertNil(error)
            unstaged.fulfill()
        }))
        wait(for: [unstaged], timeout: 10)
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        let discarded = expectation(description: "asynchronous discard completes")
        XCTAssertTrue(index.discardChanges(for: [file], completion: { success, error in
            XCTAssertTrue(success)
            XCTAssertNil(error)
            discarded.fulfill()
        }))
        wait(for: [discarded], timeout: 10)
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        XCTAssertEqual(try fixture.git(["diff", "--name-only"]), "")
        for action in [0, 1] {
            let empty = expectation(description: "empty operation completes")
            let completion: (Bool, Error?) -> Void = { success, error in XCTAssertTrue(Thread.isMainThread); XCTAssertTrue(success); XCTAssertNil(error); empty.fulfill() }
            XCTAssertTrue(action == 0 ? index.stageFiles([], completion: completion) : index.discardChanges(for: [], completion: completion))
            wait(for: [empty], timeout: 3)
        }
        let coordinator = try XCTUnwrap(index.value(forKey: "mutationCoordinator") as? PBIndexMutationCoordinator)
        coordinator.close()
        XCTAssertFalse(index.applyPatch("not admitted", stage: true, reverse: false, completion: { _, _ in XCTFail("Rejected operation completed") }))
        XCTAssertFalse(index.mutationReconciliationPending)
        XCTAssertEqual((index.value(forKey: "postMutationStatCacheRefreshesPending") as? NSNumber)?.uintValue, 0)
        index.close()
        let closedWorktree = try fixture.git(["diff", "--binary"])
        let closedIndex = try fixture.git(["write-tree"])
        XCTAssertFalse(index.stageFiles([file]))
        XCTAssertFalse(index.unstageFiles([file]))
        index.discardChanges(for: [file])
        XCTAssertFalse(index.discardChanges(for: [file], completion: { _, _ in XCTFail("Closed discard was admitted") }))
        XCTAssertEqual(try fixture.git(["diff", "--binary"]), closedWorktree)
        XCTAssertEqual(try fixture.git(["write-tree"]), closedIndex)
        XCTAssertFalse(index.applyPatch("closed", stage: true, reverse: false))
        index.applyRefreshResult(PBIndexRefreshResult(staged: nil, unstaged: nil, untracked: nil, mutationGeneration: 0))
        XCTAssertFalse(index.stageFiles([], completion: { _, _ in XCTFail("Closed operation was admitted") }))
        XCTAssertFalse(index.discardChanges(for: [], completion: { _, _ in XCTFail("Closed operation was admitted") }))
        XCTAssertFalse(index.applyPatch("patch", stage: true, reverse: false, completion: { _, _ in XCTFail("Closed operation was admitted") }))
        index.refresh()
        index.refreshStatCache()
        withExtendedLifetime(pane) {}
    }

    func testStagingHeadersAndCountsReuseThePublishedPresentation() throws {
        try fixture.write("staged\n", to: "summary-staged.txt")
        try fixture.git(["add", "summary-staged.txt"])
        try fixture.write("unstaged\n", to: "summary-unstaged.txt")
        let pane = try openStagingPane()
        let list = pane.fileListController
        list.setListLayout(.sectionedList)
        let table = list.sectionedTable
        let sorts = list.viewModel.sortPassCount
        for _ in 0 ..< 2 {
            XCTAssertEqual(list.stagedFileCount, 1)
            for row in 0 ..< table.numberOfRows {
                let view = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true))
                let expected: CGFloat = view is PBStagingSectionHeaderView ? 22 : 20
                XCTAssertEqual(table.delegate?.tableView?(table, heightOfRow: row), expected)
            }
        }
        XCTAssertEqual(list.viewModel.sortPassCount, sorts, "Headers and commit eligibility share the prepared lists")
        list.rearrange()
        XCTAssertEqual(list.viewModel.sortPassCount, sorts, "An unchanged publication reuses both section orders")
    }

    func testCachedHunkLinksCannotActAfterAnotherIndexPublication() throws {
        try fixture.write("obsolete patch fixture\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        let native = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition { native.textView.string.contains("Stage hunk") })
        let range = (native.textView.string as NSString).range(of: "Stage hunk")
        let link = try XCTUnwrap(native.textView.textStorage?.attribute(.link, at: range.location, effectiveRange: nil))
        let cachedPayloads = try XCTUnwrap(native.value(forKey: "linkPayloads") as? NSDictionary)
        try fixture.write("changed after cached action\n", to: "nested/tracked.txt")
        waitForIndexUpdate { repository.index.refresh() }
        waitForFreshDiffAuthority(in: pane, containing: "+changed after cached action")
        // Replay the cached render's immutable payload, even if a newer render replaced the text.
        native.setValue(cachedPayloads, forKey: "linkPayloads")
        XCTAssertTrue(native.textView(native.textView, clickedOnLink: link, at: UInt(range.location)))
        XCTAssertFalse(repository.index.mutationReconciliationPending)
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
    }

    func testImageDeviceLinkHasReadOnlyControlsAndKeepsItsDiff() throws {
        let path = "device-preview.png"
        try FileManager.default.createSymbolicLink(atPath: fixture.path + "/" + path, withDestinationPath: "/dev/zero")
        let pane = try openStagingPane()
        try selectUnstagedFile(path, in: pane)
        let native = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition { native.textView.string.contains("Actions unavailable") })
        XCTAssertTrue(native.textView.string.contains("/dev/zero"))
        XCTAssertFalse(native.textView.string.contains("Stage hunk"))
        XCTAssertFalse(native.textView.string.contains("Discard hunk"))
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Staging-Unsafe-Image-Read-Only")
    }

    func testRepeatHunkClickWhileFinishingDoesNotReportAnError() throws {
        try fixture.write("repeat click fixture\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        waitForFreshDiffAuthority(in: pane, containing: "+repeat click fixture")
        let native = pane.diffPaneController.contentView
        let range = (native.textView.string as NSString).range(of: "Stage hunk")
        let link = try XCTUnwrap(native.textView.textStorage?.attribute(.link, at: range.location, effectiveRange: nil))
        let failures = UncheckedSendableBox(NSMutableArray())
        let observer = NotificationCenter.default.addObserver(forName: Notification.Name(PBGitIndexOperationFailed), object: repository.index, queue: .main) { _ in
            // swift6-safety-justification: NotificationCenter delivers this observer on the main queue, matching the test's AppKit actor.
            MainActor.assumeIsolated { failures.value.add("failure") }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertTrue(native.textView(native.textView, clickedOnLink: link, at: UInt(range.location)))
        XCTAssertTrue(repository.index.mutationReconciliationPending)
        XCTAssertTrue(native.textView(native.textView, clickedOnLink: link, at: UInt(range.location)))
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
        XCTAssertEqual(failures.value.count, 0)
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .newlines), "nested/tracked.txt")
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Staging-Repeat-Click-Reconciled")
    }

    func testDecomposedUnicodeHunkCanBeDiscarded() throws {
        let path = "cafe\u{301}.txt"
        try fixture.git(["config", "core.precomposeUnicode", "false"])
        try fixture.write("original unicode\n", to: path)
        try fixture.git(["add", "--", path])
        try fixture.git(["commit", "-qm", "decomposed unicode fixture"])
        try fixture.write("changed unicode\n", to: path)
        let pane = try openStagingPane()
        try selectUnstagedFile(path, in: pane)
        waitForFreshDiffAuthority(in: pane, containing: "+changed unicode")
        try activateNativeDiffAction("Discard hunk", in: pane)
        let window = try XCTUnwrap(windowController.window)
        XCTAssertTrue(waitForCondition { window.attachedSheet != nil })
        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        XCTAssertTrue(waitForCondition(timeout: 20) {
            self.indexIsQuiescent(self.repository.index) &&
                (try? String(contentsOf: URL(fileURLWithPath: self.fixture.path).appendingPathComponent(path), encoding: .utf8)) == "original unicode\n"
        })
    }

    func testWriterRevalidatesCachedHunkAgainstUnpublishedContentChanges() throws {
        try fixture.write("rendered hunk\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        waitForFreshDiffAuthority(in: pane, containing: "+rendered hunk")
        let replacement = "changed without a publication\n"
        try fixture.write(replacement, to: "nested/tracked.txt")
        let rejected = expectation(forNotification: Notification.Name(PBGitIndexOperationFailed), object: repository.index)
        try activateNativeDiffAction("Stage hunk", in: pane)
        wait(for: [rejected], timeout: 10)
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8), replacement)
    }

    func testWriterRejectsDiscardAfterAnUntrackedFileWasStagedExternally() throws {
        let path = "external-staging.txt"
        let contents = "external staging fixture\n"
        try fixture.write(contents, to: path)
        let pane = try openStagingPane()
        try selectUnstagedFile(path, in: pane)
        waitForFreshDiffAuthority(in: pane, containing: "+external staging fixture")
        try activateNativeDiffAction("Discard hunk", in: pane)
        let window = try XCTUnwrap(windowController.window)
        let sheet = try XCTUnwrap(window.attachedSheet)
        try fixture.git(["add", "--", path])
        let rejected = expectation(forNotification: Notification.Name(PBGitIndexOperationFailed), object: repository.index)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        wait(for: [rejected], timeout: 10)
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
        XCTAssertEqual(try fixture.git(["show", ":" + path]), contents)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(path), encoding: .utf8), contents)
    }

    func testWholeFileDiscardKeepsUnchangedConfirmationAndRejectsChangedContent() throws {
        let original = try fixture.git(["show", "HEAD:nested/tracked.txt"])
        let controller = try XCTUnwrap(windowController as? HistoryWindowController)
        controller.automaticallyConfirms = false
        try fixture.write("whole-file confirmation initial\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        for changedAfterConfirmation in [false, true] {
            let selected = "whole-file confirmation \(changedAfterConfirmation)\n"
            try fixture.write(selected, to: "nested/tracked.txt")
            waitForIndexUpdate { repository.index.refresh() }
            try selectUnstagedFile("nested/tracked.txt", in: pane)
            let previousConfirmations = controller.confirmationCount
            pane.perform(NSSelectorFromString("discardFiles:"), with: self)
            XCTAssertTrue(waitForCondition { controller.confirmationCount > previousConfirmations })
            if changedAfterConfirmation {
                try fixture.write(selected + "unpublished new content\n", to: "nested/tracked.txt")
            } else {
                waitForIndexUpdate { repository.index.refresh() }
                try attachScreenshot(of: pane.view, named: "Staging-Whole-Discard-Through-Refresh")
            }
            let rejected = changedAfterConfirmation ? expectation(forNotification: Notification.Name(PBGitIndexOperationFailed), object: repository.index) : nil
            controller.confirmPendingAction()
            if let rejected {
                wait(for: [rejected], timeout: 10)
                XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
                XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8), selected + "unpublished new content\n")
            } else {
                XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending && (try? String(contentsOf: URL(fileURLWithPath: self.fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8)) == original })
                try attachScreenshot(of: pane.view, named: "Staging-Whole-Discard-After-Refresh")
            }
        }
    }

    func testWholeFileDiscardRejectsExpandedPathsWhenAnUntrackedRowBecomesTracked() throws {
        let controller = try XCTUnwrap(windowController as? HistoryWindowController)
        controller.automaticallyConfirms = false
        let tracked = "nested/tracked.txt"
        try fixture.write("discard this tracked edit\n", to: tracked)
        try fixture.write("initial untracked bytes\n", to: "newly-tracked.txt")
        let pane = try openStagingPane()
        let selected = repository.index.indexChanges.filter { $0.path == tracked || $0.path == "newly-tracked.txt" }
        XCTAssertEqual(selected.count, 2)
        pane.fileListController.unstagedFilesController.setSelectedObjects(selected)
        let confirmations = controller.confirmationCount
        pane.perform(NSSelectorFromString("discardFiles:"), with: self)
        XCTAssertTrue(waitForCondition { controller.confirmationCount > confirmations })
        try fixture.git(["add", "newly-tracked.txt"])
        try fixture.write("preserve uncaptured edit\n", to: "newly-tracked.txt")
        waitForIndexUpdate { repository.index.refresh() }
        let rejected = expectation(forNotification: Notification.Name(PBGitIndexOperationFailed), object: repository.index)
        controller.confirmPendingAction()
        wait(for: [rejected], timeout: 10)
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(tracked), encoding: .utf8), "discard this tracked edit\n")
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent("newly-tracked.txt"), encoding: .utf8), "preserve uncaptured edit\n")
    }

    func testWholeFileDiscardAuthorizesOnlyTrackedFilesInAMixedBinarySelection() throws {
        let path = "nested/tracked.txt"
        let original = try fixture.git(["show", "HEAD:" + path])
        try fixture.write("modified tracked\n", to: path)
        let untracked = URL(fileURLWithPath: fixture.path).appendingPathComponent("untracked.bin")
        let bytes = Data([0, 255, 1, 0])
        try bytes.write(to: untracked)
        let pane = try openStagingPane()
        let selected = repository.index.indexChanges.filter { $0.path == path || $0.path == "untracked.bin" }
        XCTAssertEqual(selected.count, 2)
        pane.fileListController.unstagedFilesController.setSelectedObjects(selected)
        waitForIndexUpdate { pane.perform(NSSelectorFromString("discardFiles:"), with: self) }
        XCTAssertTrue(waitForCondition {
            !self.repository.index.mutationReconciliationPending &&
                (try? String(contentsOf: URL(fileURLWithPath: self.fixture.path).appendingPathComponent(path), encoding: .utf8)) == original
        })
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(path), encoding: .utf8), original)
        XCTAssertEqual(try Data(contentsOf: untracked), bytes)
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Staging-Mixed-Selection-Tracked-Discard")
    }

    #if DEBUG
        func testWholeFileDiscardAuthorizesDeletedNonUTF8FilenameWithoutTextDecoding() async throws {
            let rawPath = Data(Array("tracked-".utf8) + [255] + Array(".txt".utf8))
            let directory = URL(fileURLWithPath: fixture.path)
            // APFS rejects creation of non-UTF-8 names. A deleted tracked index
            // entry still exercises real Git's byte protocol and authorization.
            let original = Data("original raw filename\n".utf8)
            let oid = try GitXTestGitFixture.run(["hash-object", "-w", "--stdin"], in: directory, standardInput: original).standardOutput.trimmingCharacters(in: .newlines)
            var input = Data("100644 \(oid)\t".utf8); input.append(rawPath); input.append(0)
            try GitXTestGitFixture.run(["update-index", "-z", "--index-info"], in: directory, standardInput: input)
            try fixture.git(["commit", "-qm", "raw tracked path"])
            // update-index --refresh also rejects this name on APFS, so capture
            // the tracked deletion directly rather than requiring a UI refresh.
            let file = PBChangedFile(path: "tracked-\\xFF.txt", rawPath: rawPath)
            file.status = .DELETED
            file.hasUnstagedChanges = true
            try await PBStagingDiffRevalidationTestHarness.prepareAndValidate(repository: repository, runner: IndexRepositoryCommandRunner(repository: repository), files: [file])
        }
    #endif

    func testWholeFileDiscardRejectsChangedStateBeforeShowingConfirmation() throws {
        let controller = try XCTUnwrap(windowController as? HistoryWindowController)
        controller.automaticallyConfirms = false
        try fixture.write("selected before removal\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        let confirmations = controller.confirmationCount
        let indexTree = try fixture.git(["write-tree"])
        let url = URL(fileURLWithPath: fixture.path).appendingPathComponent("nested/tracked.txt")
        try FileManager.default.removeItem(at: url)
        let rejected = expectation(forNotification: Notification.Name(PBGitIndexOperationFailed), object: repository.index)
        pane.perform(NSSelectorFromString("discardFiles:"), with: self)
        wait(for: [rejected], timeout: 10)
        XCTAssertEqual(controller.confirmationCount, confirmations)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try fixture.git(["write-tree"]), indexTree)
    }

    func testWholeFileDiscardRejectsChangedSelectionWhileConfirmationIsOpen() throws {
        let controller = try XCTUnwrap(windowController as? HistoryWindowController)
        controller.automaticallyConfirms = false
        let selected = "keep the originally selected content\n"
        try fixture.write(selected, to: "nested/tracked.txt")
        try fixture.write("a different selected file\n", to: "discard-other.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        let confirmations = controller.confirmationCount
        pane.perform(NSSelectorFromString("discardFiles:"), with: self)
        XCTAssertTrue(waitForCondition { controller.confirmationCount > confirmations })
        try selectUnstagedFile("discard-other.txt", in: pane)
        let rejected = expectation(forNotification: Notification.Name(PBGitIndexOperationFailed), object: repository.index)
        controller.confirmPendingAction()
        wait(for: [rejected], timeout: 10)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8), selected)
        XCTAssertFalse(repository.index.mutationReconciliationPending)
    }

    func testAcceptedPublicationRefreshesAnUnchangedSelectedDiff() throws {
        try fixture.write("first selected version\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        let native = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition { native.textView.string.contains("+first selected version") })
        try fixture.write("second selected version\n", to: "nested/tracked.txt")
        waitForIndexUpdate { repository.index.refresh() }
        XCTAssertTrue(waitForCondition { native.textView.string.contains("+second selected version") })
        XCTAssertFalse(native.textView.string.contains("+first selected version"))
    }

    func testStagedImagePreviewUsesIndexBytesWhileWorktreePreviewUsesWorktreeBytes() throws {
        let path = "preview-sides.png"
        let indexed = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAS0lEQVR4nO3OsQ0AIAwDwYxDzQYMxpLU7BI2SApkufnC5csXY5+sdtcs99sHAAAA7AD1QdcDAADAD1AfdD0AAAD8APVB1wMAAMAOeNzXiIjVk5LGAAAAAElFTkSuQmCC"))
        let worktree = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let worktreeBytes = try XCTUnwrap(worktree.representation(using: .png, properties: [:]))
        let url = URL(fileURLWithPath: fixture.path).appendingPathComponent(path)
        try indexed.write(to: url)
        try fixture.git(["add", "--", path])
        try worktreeBytes.write(to: url)
        let pane = try openStagingPane()
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.path == path })
        for (staged, expectedBytes) in [(true, indexed), (false, worktreeBytes)] {
            try selectDiffFile(file, staged: staged, in: pane)
            let native = pane.diffPaneController.contentView
            XCTAssertTrue(waitForCondition { native.textView.string.contains((staged ? "Staged" : "Unstaged") + " — " + path) })
            let bytes = native.delegate?.nativeContentView?(native, imageDataForPath: path, section: 0, imageSource: [:])
            XCTAssertEqual(bytes, expectedBytes)
        }
    }

    func testDeletedWorktreeImagePreviewReadsItsIndexedBytes() throws {
        let path = "deleted-preview.png"
        let bytes = Data("indexed image bytes".utf8)
        let url = URL(fileURLWithPath: fixture.path).appendingPathComponent(path)
        try bytes.write(to: url)
        try fixture.git(["add", "--", path])
        try fixture.git(["commit", "-qm", "Track image"])
        try FileManager.default.removeItem(at: url)
        let pane = try openStagingPane()
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.path == path })
        try selectDiffFile(file, staged: false, in: pane)
        let native = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition { native.textView.string.contains("Unstaged — " + path) })
        XCTAssertEqual(native.delegate?.nativeContentView?(native, imageDataForPath: path, section: 0, imageSource: [:]), bytes)
    }

    func testModifiedImagePreviewFallsBackWhenItsWorktreePathDisappears() throws {
        let (_, native, url, indexed) = try prepareImageLookupFixture(path: "vanished-preview.png", deleted: false)
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(native.delegate?.nativeContentView?(native, imageDataForPath: "vanished-preview.png", section: 0, imageSource: [:]), indexed)
    }

    func testDeletedImagePreviewReadsRecreatedWorktreeBytesAndRefusesUnreadableFiles() throws {
        let (pane, native, url, _) = try prepareImageLookupFixture(path: "recreated-preview.png", deleted: true)
        let recreated = Data("recreated worktree image".utf8)
        try recreated.write(to: url)
        XCTAssertEqual(native.delegate?.nativeContentView?(native, imageDataForPath: "recreated-preview.png", section: 0, imageSource: [:]), recreated)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        XCTAssertEqual(access(url.path, R_OK), -1, "The fixture must be unreadable before testing fallback refusal")
        XCTAssertNil(native.delegate?.nativeContentView?(native, imageDataForPath: "recreated-preview.png", section: 0, imageSource: [:]))
        withExtendedLifetime(pane) {}
    }

    func testImageIndexFallbackRefusesDanglingLinksAndNonRegularPaths() throws {
        let path = "image-parent/preview.png"
        let (pane, native, url, indexed) = try prepareImageLookupFixture(path: path, deleted: false)
        func image() -> Data? {
            native.delegate?.nativeContentView?(native, imageDataForPath: path, section: 0, imageSource: [:])
        }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: url.appendingPathExtension("missing"))
        XCTAssertNil(image(), "An existing dangling final symlink must not display old index bytes")
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        XCTAssertNil(image(), "An existing FIFO must not display old index bytes")
        let parent = url.deletingLastPathComponent()
        try FileManager.default.removeItem(at: parent)
        try Data("blocking ancestor".utf8).write(to: parent)
        XCTAssertNil(image(), "A non-directory ancestor must not be interpreted as an absent image")
        try FileManager.default.removeItem(at: parent)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: parent.appendingPathExtension("missing"))
        XCTAssertNil(image(), "A dangling parent symlink must not be interpreted as an absent image")
        try FileManager.default.removeItem(at: parent)
        let existingDirectory = URL(fileURLWithPath: fixture.path).appendingPathComponent("valid-image-parent")
        try FileManager.default.createDirectory(at: existingDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: existingDirectory)
        XCTAssertEqual(image(), indexed, "A valid parent symlink with a missing child still identifies an absent image")
        withExtendedLifetime(pane) {}
    }

    func testCancelledImagePreviewDoesNotFallBackAfterItsWorktreePathDisappears() throws {
        let (pane, native, url, _) = try prepareImageLookupFixture(path: "cancelled-preview.png", deleted: false)
        try FileManager.default.removeItem(at: url)
        pane.closeView()
        XCTAssertNil(native.delegate?.nativeContentView?(native, imageDataForPath: "cancelled-preview.png", section: 0, imageSource: [:]))
    }

    #if DEBUG
        func testImageReadsRejectAnEarlierRenderAndSurviveUnchangedSelectionUpdates() throws {
            let path = "refresh-preview.png"
            let (pane, native, _, _) = try prepareImageLookupFixture(path: path, deleted: false)
            let file = try XCTUnwrap(repository.index.indexChanges.first { $0.path == path })
            let requests = [PBStagingDiffRequest(file: file, staged: false)]
            let expected = Data("modified worktree image".utf8)
            XCTAssertEqual(PBStagingDiffRevalidationTestHarness.imageData(pane: pane.diffPaneController, path: path, beforeReading: {
                PBStagingDiffRevalidationTestHarness.updateSelection(pane: pane.diffPaneController, requests: requests)
            }), expected)
            XCTAssertNil(PBStagingDiffRevalidationTestHarness.imageData(pane: pane.diffPaneController, path: path, beforeReading: {
                pane.diffPaneController.rerenderCurrentRequests()
            }), "An unchanged render must still invalidate a read from its predecessor")
            XCTAssertTrue(waitForCondition { native.textView.string.contains("Unstaged — " + path) })
            XCTAssertEqual(native.delegate?.nativeContentView?(native, imageDataForPath: path, section: 0, imageSource: [:]), expected)
            XCTAssertNil(PBStagingDiffRevalidationTestHarness.imageData(pane: pane.diffPaneController, path: path, beforeReading: {
                PBStagingDiffRevalidationTestHarness.updateSelection(pane: pane.diffPaneController, requests: [])
            }))
            XCTAssertNil(PBStagingDiffRevalidationTestHarness.imageData(pane: pane.diffPaneController, path: "wrong-path", beforeReading: {}))
        }
    #endif

    private func prepareImageLookupFixture(path: String, deleted: Bool) throws -> (PBStagingViewController, PBNativeContentView, URL, Data) {
        let indexed = Data("indexed image bytes".utf8)
        let url = URL(fileURLWithPath: fixture.path).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try indexed.write(to: url)
        try fixture.git(["add", "--", path])
        try fixture.git(["commit", "-qm", "Track image lookup fixture"])
        if deleted {
            try FileManager.default.removeItem(at: url)
        } else {
            try Data("modified worktree image".utf8).write(to: url)
        }
        let pane = try openStagingPane()
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.path == path })
        XCTAssertEqual(file.worktreeStatus, deleted ? .DELETED : .MODIFIED)
        try selectDiffFile(file, staged: false, in: pane)
        let native = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition { native.textView.string.contains("Unstaged — " + path) })
        return (pane, native, url, indexed)
    }

    func testUnmergedAndDanglingSymlinkImagesRetainUsableDiffSections() throws {
        let conflict = "conflict-preview.png"
        let blob = try fixture.git(["rev-parse", "HEAD:nested/tracked.txt"]).trimmingCharacters(in: .newlines)
        let records = (1 ... 3).map { "100644 \(blob) \($0)\t\(conflict)\n" }.joined()
        try GitXTestGitFixture.run(["update-index", "--index-info"], in: URL(fileURLWithPath: fixture.path), standardInput: Data(records.utf8))
        try fixture.write("conflicted image contents\n", to: conflict)
        let link = "dangling-preview.png"
        try FileManager.default.createSymbolicLink(atPath: fixture.path + "/" + link, withDestinationPath: "missing-image-target")
        let pane = try openStagingPane()
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.path == conflict })
        try selectDiffFile(file, staged: true, in: pane)
        let native = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition(timeout: 20) { native.textView.string.contains("Actions unavailable — " + conflict) })
        let conflictSections = try XCTUnwrap(native.value(forKey: "currentDiffSections") as? [[String: Any]])
        XCTAssertEqual(conflictSections.first?[PBNativeSectionTitleKey] as? String, "Actions unavailable — " + conflict)
        XCTAssertEqual(conflictSections.first?[PBNativeSectionStagingChromeKey] as? Bool, false)
        XCTAssertTrue((conflictSections.first?[PBNativeSectionActionContextKey] as? [String: Any])?.isEmpty == true)
        let expected = try fixture.git(["diff-index", "-U3", "--cached", "HEAD", "--", conflict])
        XCTAssertEqual(conflictSections.first?[PBNativeSectionTextKey] as? String, expected)
        try attachScreenshot(of: native, named: "Staging-Unmerged-Image-Diff")
        let untracked = try XCTUnwrap(repository.index.indexChanges.first { $0.path == link })
        try selectDiffFile(untracked, staged: false, in: pane)
        XCTAssertTrue(waitForCondition(timeout: 20) { native.textView.string.contains("missing-image-target") })
        let linkSections = try XCTUnwrap(native.value(forKey: "currentDiffSections") as? [[String: Any]])
        XCTAssertTrue((linkSections.first?[PBNativeSectionTextKey] as? String)?.contains("120000") == true)
        try attachScreenshot(of: native, named: "Staging-Dangling-Image-Symlink-Diff")
    }

    func testDiscardConfirmationRevalidatesItsSnapshotBeforeApplyingThePatch() throws {
        let original = try fixture.git(["show", "HEAD:nested/tracked.txt"])
        try fixture.write("initial discard fixture\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        for invalidate in [false, true] {
            let changed = "confirmation fixture \(invalidate)\n"
            try fixture.write(changed, to: "nested/tracked.txt")
            waitForIndexUpdate { repository.index.refresh() }
            try selectUnstagedFile("nested/tracked.txt", in: pane)
            waitForFreshDiffAuthority(in: pane, containing: "+" + changed.trimmingCharacters(in: .newlines))
            try activateNativeDiffAction("Discard hunk", in: pane)
            let window = try XCTUnwrap(windowController.window)
            let sheet = try XCTUnwrap(window.attachedSheet)
            if invalidate {
                try fixture.write(changed + "new content after confirmation\n", to: "nested/tracked.txt")
                waitForIndexUpdate { repository.index.refresh() }
                waitForFreshDiffAuthority(in: pane, containing: "+new content after confirmation")
            }
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            if invalidate {
                pumpRunLoop()
                XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8), changed + "new content after confirmation\n")
                XCTAssertFalse(repository.index.mutationReconciliationPending)
            } else {
                XCTAssertTrue(waitForCondition {
                    (try? String(contentsOf: URL(fileURLWithPath: self.fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8)) == original && !self.repository.index.mutationReconciliationPending
                })
            }
        }
    }

    private final class PausedIndexRefresh: NSObject {
        /// PBGitIndex invokes these selectors on the coordinator injected through KVC.
        @objc(refreshBareRepository:parentTree:mutationGeneration:)
        // swiftlint:disable:next unused_declaration
        func refresh(bareRepository _: Bool, parentTree _: String, mutationGeneration _: UInt) {}

        @objc(refreshStatCacheForBareRepository:completion:)
        // swiftlint:disable:next unused_declaration
        func refreshStatCache(bareRepository _: Bool, completion: @escaping () -> Void) {
            completion()
        }
    }

    func testDelayedSelectionAdvanceDoesNotReplaceANewerUserSelection() throws {
        for name in ["selection-a.txt", "selection-b.txt", "selection-c.txt"] {
            try fixture.write("selection fixture\n", to: name)
        }
        let pane = try openStagingPane()
        let list = pane.fileListController
        list.setListLayout(.splitTables)
        let index = repository.index
        let controller = list.unstagedFilesController
        let files = try XCTUnwrap(controller.arrangedObjects as? [PBChangedFile])
        let first = try XCTUnwrap(files.first { $0.path == "selection-a.txt" })
        let chosen = try XCTUnwrap(files.first { $0.path == "selection-c.txt" })
        controller.setSelectedObjects([first])
        let coordinator = try XCTUnwrap(index.value(forKey: "refreshCoordinator") as? NSObject)
        index.setValue(PausedIndexRefresh(), forKey: "refreshCoordinator")
        defer { index.setValue(coordinator, forKey: "refreshCoordinator"); index.refresh() }
        list.interactionCoordinator.stageSelectedFiles()
        XCTAssertTrue(index.mutationReconciliationPending)
        controller.setSelectedObjects([chosen])
        XCTAssertTrue(waitForCondition { (index.value(forKey: "postMutationStatCacheRefreshesPending") as? NSNumber)?.uintValue == 0 })
        let generation = try XCTUnwrap(index.value(forKey: "mutationGeneration") as? NSNumber).uintValue
        let updated = expectation(forNotification: Notification.Name(PBGitIndexIndexUpdated), object: index)
        index.applyRefreshResult(PBIndexRefreshResult(staged: nil, unstaged: nil, untracked: nil, mutationGeneration: generation))
        index.postIndexRefreshFinished()
        wait(for: [updated], timeout: 3)
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        pumpRunLoop()
        XCTAssertEqual((controller.selectedObjects as? [PBChangedFile])?.map(\.rawPath), [chosen.rawPath])
    }

    func testPullRequestReviewPatchRetainsWhitespaceOnlyAnchors() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "PBShowWhitespaceDifferences")
        defaults.set(false, forKey: "PBShowWhitespaceDifferences")
        defer {
            if let previous {
                defaults.set(previous, forKey: "PBShowWhitespaceDifferences")
            } else {
                defaults.removeObject(forKey: "PBShowWhitespaceDifferences")
            }
        }
        let baseSHA = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
        let existing = try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8)
        try fixture.write(" " + existing, to: "nested/tracked.txt")
        try fixture.git(["add", "nested/tracked.txt"])
        try fixture.git(["commit", "-m", "Whitespace review fixture"])
        let headSHA = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
        let forge = try ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com"))
        let identity = try ForgeRepositoryIdentity(forge: forge, owner: "gitx-tests", name: "gitx-tests")
        let base = try ForgeBranchReference(repository: identity, name: ForgeRefName("base"), commit: ForgeCommitID(baseSHA))
        let head = try ForgeBranchReference(repository: identity, name: ForgeRefName("head"), commit: ForgeCommitID(headSHA))
        let diff = try await RepositoryLocalPullRequestChangesProvider(repository: repository).changes(repository: identity, base: base, head: head)
        XCTAssertTrue(diff.patch.contains("@@"))
        XCTAssertTrue(diff.patch.contains("+ " + existing.trimmingCharacters(in: .newlines)))
    }

    func testHunkLinksRejectIncorrectAuthorityAndSupersededLoads() throws {
        try fixture.write("authority fixture\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        let native = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition { native.textView.string.contains("Stage hunk") })
        let range = (native.textView.string as NSString).range(of: "Stage hunk")
        let link = try XCTUnwrap(native.textView.textStorage?.attribute(.link, at: range.location, effectiveRange: nil) as? URL)
        let payloads = try XCTUnwrap(native.value(forKey: "linkPayloads") as? [String: [String: Any]])
        let payload = try XCTUnwrap(payloads[link.absoluteString])
        let context = try XCTUnwrap(payload["actionContext"] as? [String: Any])
        native.delegate?.nativeContentView?(native, performDiffAction: "stage", patch: "missing context")
        native.delegate?.nativeContentView?(native, performDiffAction: "unknown", patch: "rejected", actionContext: context)
        for (key, invalid) in [("rawPath", Data("different.txt".utf8) as Any),
                               ("contentIdentity", String(repeating: "0", count: 64)),
                               ("parentTree", "changed-tree"),
                               ("staged", true)]
        {
            var alteredContext = context
            alteredContext[key] = invalid
            var alteredPayload = payload
            alteredPayload["actionContext"] = alteredContext
            var alteredPayloads = payloads
            alteredPayloads[link.absoluteString] = alteredPayload
            native.setValue(alteredPayloads, forKey: "linkPayloads")
            XCTAssertTrue(native.textView(native.textView, clickedOnLink: link, at: UInt(range.location)))
            XCTAssertFalse(repository.index.mutationReconciliationPending)
        }
        pane.diffPaneController.renderRequests([])
        native.setValue(payloads, forKey: "linkPayloads")
        XCTAssertTrue(native.textView(native.textView, clickedOnLink: link, at: UInt(range.location)))
        XCTAssertFalse(repository.index.mutationReconciliationPending)
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
    }

    func testNormalSelectionAdvanceKeepsTheNextPositionAfterStaging() throws {
        for name in ["selection-a.txt", "selection-b.txt", "selection-c.txt"] {
            try fixture.write("selection fixture\n", to: name)
        }
        let pane = try openStagingPane()
        let list = pane.fileListController
        list.setListLayout(.splitTables)
        let controller = list.unstagedFilesController
        let files = try XCTUnwrap(controller.arrangedObjects as? [PBChangedFile])
        let middle = try XCTUnwrap(files.first { $0.path == "selection-b.txt" })
        controller.setSelectedObjects([middle])
        waitForIndexUpdate { list.interactionCoordinator.stageSelectedFiles() }
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
        pumpRunLoop()
        XCTAssertEqual((controller.selectedObjects as? [PBChangedFile])?.map(\.path), ["selection-c.txt"])
        XCTAssertFalse(repository.index.publishingSnapshot)
    }

    private var indexPublicationEvents: [String] = []

    @objc private func recordIndexPublication(_ notification: Notification) {
        guard let index = notification.object as? PBGitIndex else { return }
        if notification.name == Notification.Name(PBGitIndexIndexUpdated) {
            XCTAssertTrue(index.mutationReconciliationPending, "Pending clears after the matching publication")
        }
        indexPublicationEvents.append(notification.name == Notification.Name(PBGitIndexIndexUpdated) ? "updated" : "finished")
    }

    @objc private func assertPendingAtCommitCompletion(_ notification: Notification) {
        guard let index = notification.object as? PBGitIndex else { return }
        XCTAssertTrue(index.mutationReconciliationPending, "A created commit awaits authoritative index reconciliation")
        guard let pane = historyController.value(forKey: "stagingViewController") as? PBStagingViewController else { return }
        let buttons = controls(in: pane.view).compactMap { $0 as? NSButton }
        XCTAssertFalse(buttons.first { $0.accessibilityIdentifier() == "CommitButton" }?.isEnabled ?? true)
        XCTAssertFalse(buttons.first { $0.title == "Amend" }?.isEnabled ?? true)
    }

    @objc(gitx_testFailingGitExecutablePath)
    private nonisolated class func failingGitExecutablePath() -> String {
        "/usr/bin/false"
    }

    private func withFailingGitExecutable(_ body: () -> Void) throws {
        let original = try XCTUnwrap(class_getClassMethod(PBGitBinary.self, NSSelectorFromString("path")))
        let replacement = try XCTUnwrap(
            class_getClassMethod(Self.self, #selector(Self.failingGitExecutablePath))
        )
        method_exchangeImplementations(original, replacement)
        defer { method_exchangeImplementations(original, replacement) }
        body()
    }

    /// AppKit creates KVO notifying subclasses while presenting sheets. The
    /// Objective-C test base keeps the compatibility mirror and runtime Swift
    /// superclass layouts separated, while this name keeps KVO identity stable.
    @objc(PBHistoryWindowControllerTestDouble)
    private final class HistoryWindowController: PBHistoryWindowControllerTestBase {
        private var fixedRepository: PBGitRepository!
        private(set) var shownErrors: [NSError] = []
        private(set) var confirmationCount = 0
        private(set) var openedURLs: [URL] = []
        private(set) var revealedURLs: [URL] = []
        var automaticallyConfirms = true
        private var pendingConfirmation: (() -> Void)?

        init(repository: PBGitRepository) {
            fixedRepository = repository
            super.init(window: NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            ))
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
            shownErrors.append(error as NSError)
        }

        override func open(_ fileURLs: [URL]?) {
            openedURLs = fileURLs ?? []
        }

        override func revealURLs(inFinder fileURLs: [URL]?) {
            revealedURLs = fileURLs ?? []
        }

        private(set) var shownMessages: [(message: String, info: String)] = []
        private(set) var hookFailureRetryHandlers: [() -> Void] = []
        private(set) var hookFailureCancelHandlers: [() -> Void] = []
        private(set) var performedPushes = 0

        override func showMessageSheet(_ messageText: String, infoText: String) {
            shownMessages.append((messageText, infoText))
        }

        override func showCommitHookFailedSheet(
            _ messageText: String,
            infoText: String,
            retryHandler: (() -> Void)?
        ) {
            shownMessages.append((messageText, infoText))
            if let retryHandler {
                hookFailureRetryHandlers.append(retryHandler)
            }
        }

        override func showCommitHookFailedSheet(_ messageText: String, infoText: String,
                                                retryHandler: (() -> Void)?, cancelHandler: (() -> Void)?)
        {
            showCommitHookFailedSheet(messageText, infoText: infoText, retryHandler: retryHandler)
            if let cancelHandler {
                hookFailureCancelHandlers.append(cancelHandler)
            }
        }

        override func performPush(
            forBranch branchRef: PBGitRef?,
            toRemote remoteRef: PBGitRef?,
            requiresConfirmation: Bool
        ) {
            performedPushes += 1
        }

        override func performPush(
            forBranch branchRef: PBGitRef?,
            toRemote remoteRef: PBGitRef?,
            requiresConfirmation: Bool,
            initiallyCreatePullRequest: Bool
        ) {
            performedPushes += 1
        }

        override func confirmDialog(
            _ alert: NSAlert,
            suppressionIdentifier identifier: String?,
            forAction actionBlock: @escaping () -> Void
        ) -> Bool {
            confirmationCount += 1
            if automaticallyConfirms {
                actionBlock()
            } else {
                pendingConfirmation = actionBlock
            }
            return true
        }

        func confirmPendingAction() {
            let action = pendingConfirmation
            pendingConfirmation = nil
            action?()
        }
    }

    @MainActor
    private final class WorkspaceOpenRecorder: NSObject {
        static var openedURLs: [URL] = []

        @objc(gitx_recordOpenedURL:)
        func recordOpenedURL(_ url: URL) -> Bool {
            WorkspaceOpenRecorder.openedURLs.append(url)
            return true
        }
    }

    private final class RevisionCellFake: NSTableCellView {
        var referenceIndex: Int32 = -1

        @objc(indexAtX:)
        // swiftlint:disable:next unused_declaration
        func referenceIndex(atX x: CGFloat) -> Int32 {
            referenceIndex
        }
    }

    private final class CommitListFake: NSTableView {
        var testRow = 0
        var testColumn = 0
        var testMouseDownPoint = NSPoint(x: 5, y: 5)
        let revisionCell = RevisionCellFake()

        @objc var mouseDownPoint: NSPoint {
            testMouseDownPoint
        }

        override func row(at point: NSPoint) -> Int {
            testRow
        }

        override func column(at point: NSPoint) -> Int {
            testColumn
        }

        override func view(atColumn column: Int, row: Int, makeIfNecessary: Bool) -> NSView? {
            revisionCell
        }

        override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
            NSRect(x: 0, y: 0, width: 300, height: 20)
        }
    }

    private final class ExistingRowTable: NSTableView {
        let existingRow = NSTableRowView()
        private(set) var creationRequests: [Bool] = []

        override func rowView(atRow row: Int, makeIfNecessary: Bool) -> NSTableRowView? {
            creationRequests.append(makeIfNecessary)
            return row == 0 ? existingRow : nil
        }
    }

    private final class CommitListDataSource: NSObject, NSTableViewDataSource {
        let rowCount: Int

        init(rowCount: Int) {
            self.rowCount = rowCount
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            rowCount
        }
    }

    private final class QLTextViewFake: PBQLTextView {
        private(set) var findActionCount = 0

        override func performFindPanelAction(_ sender: Any?) {
            findActionCount += 1
        }
    }

    private final class QuickLookHistoryControllerSpy: PBGitHistoryController {
        var detailIndex = 0
        private(set) var toggleCount = 0

        override var selectedCommitDetailsIndex: Int {
            get { detailIndex }
            set { detailIndex = newValue }
        }

        override func toggleQLPreviewPanel(_: Any) {
            toggleCount += 1
        }
    }

    @MainActor
    private final class DraggingInfoFake: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        var draggingDestinationWindow: NSWindow?
        var draggingSourceOperationMask: NSDragOperation = .move
        var draggingLocation = NSPoint.zero
        var draggedImageLocation = NSPoint.zero
        var draggedImage: NSImage?
        var draggingSource: Any?
        var draggingSequenceNumber = 1
        var draggingFormation: NSDraggingFormation = .none
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1

        init(pasteboard: NSPasteboard) {
            draggingPasteboard = pasteboard
        }

        func slideDraggedImage(to screenPoint: NSPoint) {}

        override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? {
            nil
        }

        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions = [],
            for view: NSView?,
            classes classArray: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
            using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}

        var springLoadingHighlight: NSSpringLoadingHighlight {
            .none
        }

        func resetSpringLoading() {}
    }

    private final class GitFixture {
        let path: String
        let remotePath: String
        private var auxiliaryDirectories: [URL] = []

        func makeAuxiliaryDirectory(suffix: String) throws -> URL {
            let directory = URL(fileURLWithPath: path).appendingPathExtension("\(suffix)-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            auxiliaryDirectories.append(directory)
            return directory
        }

        func removeAuxiliaryDirectory(_ directory: URL) throws {
            try FileManager.default.removeItem(at: directory)
            auxiliaryDirectories.removeAll { $0 == directory }
        }

        init() throws {
            let root = GitXTestGitEnvironment.temporaryDirectory
                .appendingPathComponent("GitXHistoryController-\(UUID().uuidString)")
            path = root.path
            remotePath = root.appendingPathExtension("remote.git").path
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try git(["init", "--quiet", "--initial-branch=main"])
            try git(["config", "user.name", "GitX Tests"])
            try git(["config", "user.email", "gitx-tests@example.invalid"])
            try write("initial\n", to: "nested/tracked.txt")
            try write(
                """
                func flowValue(_ enabled: Bool) -> Int {
                    if enabled {
                        return 1
                    }
                    return 0
                }

                """,
                to: "FlowSample.swift"
            )
            try git(["add", "--all"])
            try git(["commit", "--quiet", "-m", "initial commit"])
            try write("second\n", to: "nested/tracked.txt")
            try write(
                """
                func flowValue(_ enabled: Bool) -> Int {
                    guard enabled else {
                        return -1
                    }
                    return 2
                }

                """,
                to: "FlowSample.swift"
            )
            try git(["commit", "--quiet", "-am", "second main commit"])
            try git(["branch", "feature", "HEAD^"])
            try git(["checkout", "--quiet", "feature"])
            try write("feature\n", to: "feature.txt")
            try git(["add", "--all"])
            try git(["commit", "--quiet", "-m", "feature commit"])
            try git(["checkout", "--quiet", "main"])
            try git(["tag", "v1"])
            try git(["init", "--bare", "--quiet", remotePath])
            try git(["remote", "add", "origin", remotePath])
            try git(["push", "--quiet", "--set-upstream", "origin", "main"])
            try write("stash\n", to: "stash.txt")
            try git(["add", "stash.txt"])
            try git(["stash", "push", "--quiet", "-m", "history fixture stash"])
        }

        deinit {
            for directory in auxiliaryDirectories {
                try? FileManager.default.removeItem(at: directory)
            }
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: remotePath)
        }

        func write(_ contents: String, to relativePath: String) throws {
            let url = URL(fileURLWithPath: path).appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }

        @discardableResult
        func git(_ arguments: [String]) throws -> String {
            let process = Process()
            let output = Pipe()
            let errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.environment = RepositoryTestGitEnvironment.isolated()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            let outputText = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard process.terminationStatus == 0 else {
                let errorText = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                throw NSError(
                    domain: "HistoryControllerTests",
                    code: Int(process.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: errorText]
                )
            }
            return outputText
        }
    }

    private static let detailIndexKey = "PBHistorySelectedDetailIndex"

    private var fixture: GitFixture!
    private var repository: PBGitRepository!
    private var historyController: PBGitHistoryController!
    private var windowController: PBGitWindowController!
    private var testArtifactDirectory: URL!
    private var previousDetailIndex: Any?
    private var didCapturePreviousDetailIndex = false

    override nonisolated func setUpWithError() throws {
        try super.setUpWithError()
        // swift6-safety-justification: App-hosted XCTest invokes setup on the main thread, where all AppKit fixtures must be created.
        try MainActor.assumeIsolated {
            // Capture the developer's real preference before any throwing
            // fixture work so teardown never mistakes a partial setup for an
            // intentionally absent value.
            previousDetailIndex = UserDefaults.standard.object(forKey: Self.detailIndexKey)
            didCapturePreviousDetailIndex = true
            testArtifactDirectory = GitXTestGitEnvironment.temporaryDirectory
                .appendingPathComponent("GitXHistoryControllerArtifacts-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: testArtifactDirectory, withIntermediateDirectories: true)
            // Focused runs can be the first to allocate the Objective-C test
            // subclass. Resolve its Swift superclass before using the mirror.
            let nativeClass: AnyClass = ForgeWindowFixtureTools.windowControllerClass()
            XCTAssertEqual(ObjectIdentifier(nativeClass), ObjectIdentifier(PBGitWindowController.self))
            for window in NSApp.windows where window.windowController is PBGitWindowController {
                window.orderOut(nil)
                window.close()
            }
            fixture = try GitFixture()
            repository = try RepositoryTestGitRepository(url: URL(fileURLWithPath: fixture.path))
            repository.currentBranchFilter = 0
            repository.readCurrentBranch()
            waitForHistory()
            UserDefaults.standard.set(0, forKey: Self.detailIndexKey)
            windowController = HistoryWindowController(repository: repository)
            historyController = PBGitHistoryController(
                repository: repository,
                superController: windowController
            )
            _ = historyController.view
            windowController.window?.contentView = historyController.view
            waitForHistory()
            pumpRunLoop()
        }
    }

    override nonisolated func tearDown() {
        // swift6-safety-justification: App-hosted XCTest invokes teardown on the main thread, where all AppKit fixtures must be released.
        MainActor.assumeIsolated {
            waitForHistory()
            historyController?.closeView()
            repository?.revisionList?.cleanup()
            historyController = nil
            windowController = nil
            repository = nil
            fixture = nil
            if let testArtifactDirectory {
                try? FileManager.default.removeItem(at: testArtifactDirectory)
            }
            testArtifactDirectory = nil
            if didCapturePreviousDetailIndex {
                if let previousDetailIndex {
                    UserDefaults.standard.set(previousDetailIndex, forKey: Self.detailIndexKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: Self.detailIndexKey)
                }
            }
        }
        super.tearDown()
    }

    func testRealNibLifecycleModesFiltersAndValidation() throws {
        XCTAssertEqual(historyController.commitList.accessibilityIdentifier(), "CommitList")
        XCTAssertTrue(historyController.commitList.allowsMultipleSelection)
        XCTAssertTrue(historyController.commitList.delegate is PBHistoryTableInteractionCoordinator)
        XCTAssertTrue(historyController.commitList.delegate === historyController.commitList.dataSource)
        XCTAssertNotNil(PBGitRevisionCell.shadowColor())
        XCTAssertNotNil(PBGitRevisionCell.lineShadowColor())
        _ = historyController.searchController.hasSearchResults()
        XCTAssertTrue(PBTask(launchPath: "/usr/bin/true", arguments: [], inDirectory: nil).description.contains("command:"))
        XCTAssertTrue(historyController.firstResponder() === historyController.commitList)
        XCTAssertEqual(historyController.tableColumnMenu().items.count, historyController.commitList.tableColumns.count)

        let treeItem = NSMenuItem(title: "Tree", action: #selector(PBGitHistoryController.setTreeView(_:)), keyEquivalent: "")
        historyController.setTreeView(treeItem)
        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 1)
        XCTAssertTrue(historyController.validateMenuItem(treeItem))
        XCTAssertEqual(treeItem.state, .on)

        let flowItem = NSMenuItem(title: "Flow", action: #selector(PBGitHistoryController.setFlowView(_:)), keyEquivalent: "")
        historyController.setFlowView(flowItem)
        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 2)
        XCTAssertTrue(historyController.validateMenuItem(flowItem))
        XCTAssertEqual(flowItem.state, .on)
        XCTAssertTrue(historyController.validateMenuItem(treeItem))
        XCTAssertEqual(treeItem.state, .off)

        let detailItem = NSMenuItem(title: "Detail", action: #selector(PBGitHistoryController.setDetailedView(_:)), keyEquivalent: "")
        historyController.setDetailedView(detailItem)
        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 0)
        XCTAssertTrue(historyController.validateMenuItem(detailItem))
        XCTAssertEqual(detailItem.state, .on)
        XCTAssertTrue(historyController.validateMenuItem(flowItem))
        XCTAssertEqual(flowItem.state, .off)

        let patchItem = NSMenuItem(title: "Create Patch…", action: #selector(PBGitHistoryController.createPatch(_:)), keyEquivalent: "")
        XCTAssertTrue(historyController.validateMenuItem(patchItem))
        let selectedForPatch = historyController.commitController.selectedObjects ?? []
        historyController.commitController.setSelectedObjects([])
        historyController.createPatch(self)
        historyController.commitController.setSelectedObjects(selectedForPatch)

        let localButton = try XCTUnwrap(historyController.value(forKey: "localRemoteBranchesFilterItem") as? NSButton)
        localButton.tag = 1
        historyController.setBranchFilter(localButton)
        XCTAssertEqual(repository.currentBranchFilter, 1)
        let selectedButton = try XCTUnwrap(historyController.value(forKey: "selectedBranchFilterItem") as? NSButton)
        XCTAssertEqual(selectedButton.title, repository.currentBranch?.title())

        repository.currentBranch = PBGitRevSpecifier(parameters: ["HEAD~0"])
        historyController.updateBranchFilterMatrix()
        let allButton = try XCTUnwrap(historyController.value(forKey: "allBranchesFilterItem") as? NSButton)
        XCTAssertFalse(allButton.isEnabled)
        XCTAssertFalse(localButton.isEnabled)
        XCTAssertEqual(selectedButton.state, .on)

        historyController.commitController.filterPredicate = NSPredicate(value: true)
        XCTAssertTrue(historyController.hasNonlinearPath())
        historyController.commitController.filterPredicate = nil
        historyController.commitController.sortDescriptors = [NSSortDescriptor(key: "subject", ascending: true)]
        XCTAssertTrue(historyController.hasNonlinearPath())
        historyController.commitController.sortDescriptors = []
        XCTAssertFalse(historyController.hasNonlinearPath())

        historyController.refresh(self)
        waitForHistory()
        historyController.updateView()
        XCTAssertEqual(historyController.status?.isEmpty, false)
        XCTAssertEqual(
            tableCoordinator.numberOfRows(in: historyController.commitList),
            (historyController.commitController.arrangedObjects as? [Any])?.count
        )
        XCTAssertNotNil(tableCoordinator.tableView(historyController.commitList, rowViewForRow: 0))
    }

    func testHistoryTablePreservesExistingRowIdentityAndAssignsNewRowOwner() throws {
        let table = ExistingRowTable()
        XCTAssertTrue(tableCoordinator.tableView(table, rowViewForRow: 0) === table.existingRow)
        let newRow = try XCTUnwrap(tableCoordinator.tableView(table, rowViewForRow: 1))
        XCTAssertFalse(newRow === table.existingRow)
        XCTAssertTrue(newRow.value(forKey: "controller") as AnyObject === historyController)
        XCTAssertEqual(table.creationRequests, [false, false])
    }

    func testHistoryNibContainsNativeFlowTabAndPersistsItsSelection() throws {
        historyController.selectedCommitDetailsIndex = 2
        pumpRunLoop()

        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        XCTAssertEqual(flowView.accessibilityLabel(), "Commit flow delta")

        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 2)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "PBHistorySelectedDetailIndex"), 2)

        historyController.selectedCommitDetailsIndex = 0
        historyController.commitController.setSelectedObjects([])
        pumpRunLoop()
        historyController.selectedCommitDetailsIndex = 2
        pumpRunLoop()

        let statusLabels = controls(in: flowView).compactMap { $0 as? NSTextField }
        XCTAssertTrue(
            statusLabels.contains { $0.stringValue == "Select one commit to review its flow delta." },
            "Flow status labels: \(statusLabels.map(\.stringValue))"
        )
    }

    func testHistoryFlowRendersSuccessfulRevisionAnalysis() throws {
        selectCommitForFlowAnalysis()
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains {
                    $0.contains("1 file (Swift)") && $0.contains("function delta")
                }
            },
            "Flow labels after analysis: \(flowLabels(in: flowView))"
        )
    }

    func testFlowReviewCommandsRouteFromTheCommitListToTheVisibleFlowTab() throws {
        let presentationKey = "PBHistoryFlowPresentation"
        let keys = [
            presentationKey,
            "PBHistoryFlowSliceDirection",
            "PBHistoryFlowNoiseLevel",
            "PBHistoryFlowGroupsByConcern",
            "PBHistoryFlowExportFormat",
        ]
        let savedPreferences = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer {
            for (key, value) in savedPreferences {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
        UserDefaults.standard.removeObject(forKey: presentationKey)
        let action = NSSelectorFromString("performHistoryFlowCommand:")
        let hiddenTarget = try XCTUnwrap(
            historyController.supplementalTarget(forAction: action, sender: nil) as? NSMenuItemValidation
        )
        XCTAssertFalse(
            hiddenTarget.validateMenuItem(flowMenuItem(tag: 102, action: action)),
            "Flow Review commands are disabled while Details is shown"
        )

        selectCommitForFlowAnalysis()
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.contains("function delta") } },
            "Flow labels after analysis: \(flowLabels(in: flowView))"
        )

        var responder: NSResponder? = historyController.commitList
        while let current = responder, current !== historyController {
            responder = current.nextResponder
        }
        XCTAssertTrue(responder === historyController, "The commit list's responder chain reaches the History controller")
        let target = try XCTUnwrap(historyController.supplementalTarget(forAction: action, sender: nil) as? NSView)
        XCTAssertTrue(target === flowView, "History routes Flow Review commands to its Flow tab")
        XCTAssertNil(historyController.supplementalTarget(forAction: NSSelectorFromString("gitxUnknownAction:"), sender: nil))

        let calls = flowMenuItem(tag: 102, action: action)
        XCTAssertTrue(try XCTUnwrap(target as? NSMenuItemValidation).validateMenuItem(calls))
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: calls))
        let presentation = try XCTUnwrap(
            descendant(identifier: "FlowDelta.Review.Presentation", in: flowView) as? NSSegmentedControl
        )
        XCTAssertEqual(presentation.selectedSegment, 2)
        XCTAssertEqual(UserDefaults.standard.string(forKey: presentationKey), "calls")
        try attachScreenshot(of: flowView, named: "History-Flow-Calls-From-Menu")
    }

    /// The Uncommitted Changes row reviews HEAD against the working tree in
    /// the Flow tab, and the index refresh after an edit reloads the review.
    func testHistoryFlowReviewsUncommittedChangesAndReloadsAfterAnEdit() throws {
        let scopeKey = "PBHistoryFlowUncommittedScope"
        let savedScope = UserDefaults.standard.object(forKey: scopeKey)
        defer { UserDefaults.standard.set(savedScope, forKey: scopeKey) }
        UserDefaults.standard.removeObject(forKey: scopeKey)
        try fixture.write(
            """
            func flowValue(_ enabled: Bool) -> Int {
                guard enabled else {
                    return -2
                }
                return 2
            }

            """,
            to: "FlowSample.swift"
        )
        refreshIndex()
        historyController.updateUncommittedChanges()
        let workingState = try XCTUnwrap(
            historyController.commitController.value(forKey: "pinnedObject") as? PBUncommittedChanges
        )
        historyController.commitController.setSelectedObjects([workingState])
        historyController.updateKeys()
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.hasPrefix("1 file (Swift)") && $0.contains("1 function delta") }
            },
            "Flow labels for uncommitted changes: \(flowLabels(in: flowView))"
        )

        try fixture.write("func added() -> Int {\n    1\n}\n", to: "Added.swift")
        refreshIndex()

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.hasPrefix("2 files (Swift)") }
            },
            "The review reloads after the index refresh: \(flowLabels(in: flowView))"
        )
        try attachScreenshot(of: flowView, named: "History-Flow-Uncommitted-Changes")

        // A refresh that changes no analyzable file keeps the review, and the
        // walkthrough running in it, on screen.
        let action = NSSelectorFromString("performHistoryFlowCommand:")
        let target = try XCTUnwrap(historyController.supplementalTarget(forAction: action, sender: nil) as? NSView)
        let validation = try XCTUnwrap(target as? NSMenuItemValidation)
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: flowMenuItem(tag: 140, action: action)))
        let walkthrough = try XCTUnwrap(descendant(identifier: "FlowDelta.Review.WalkthroughBar", in: flowView))
        XCTAssertFalse(walkthrough.isHiddenOrHasHiddenAncestor, "The walkthrough started")
        try fixture.write("notes\n", to: "notes.txt")
        refreshIndex()
        XCTAssertTrue(
            waitForCondition(timeout: 10) { (target.value(forKey: "unchangedReloadCountForTesting") as? Int) == 1 },
            "The reload after editing notes.txt finished"
        )
        XCTAssertFalse(walkthrough.isHiddenOrHasHiddenAncestor, "The unchanged review kept its walkthrough")

        // View ▸ Flow Review ▸ Uncommitted Changes chooses the scope, which
        // stays available while the row shows a message instead of a review.
        let all = flowMenuItem(tag: 190, action: action)
        XCTAssertTrue(validation.validateMenuItem(all))
        XCTAssertEqual(all.state, .on)
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: flowMenuItem(tag: 191, action: action)))
        XCTAssertEqual(UserDefaults.standard.string(forKey: scopeKey), "staged")
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.hasPrefix("There are no staged changes to files Flow can analyze.") }
            },
            "Nothing is staged: \(flowLabels(in: flowView))"
        )
        let unstaged = flowMenuItem(tag: 192, action: action)
        XCTAssertTrue(validation.validateMenuItem(unstaged), "The scope applies while the row shows a message")
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: unstaged))
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.hasPrefix("1 file (Swift)") }
            },
            "Unstaged changes leave out the untracked file: \(flowLabels(in: flowView))"
        )
        try attachScreenshot(of: flowView, named: "History-Flow-Unstaged-Changes")
    }

    /// A review of uncommitted changes that fails, as on a file that is not
    /// UTF-8, stays represented: once the file is fixed, choosing the review
    /// again or the next index refresh loads it again, without leaving the row.
    func testHistoryFlowRetriesAFailedReviewOfUncommittedChangesAfterAnIndexRefresh() throws {
        let scopeKey = "PBHistoryFlowUncommittedScope"
        let savedScope = UserDefaults.standard.object(forKey: scopeKey)
        defer { UserDefaults.standard.set(savedScope, forKey: scopeKey) }
        UserDefaults.standard.removeObject(forKey: scopeKey)
        let source = "func flowValue(_ enabled: Bool) -> Int {\n    enabled ? 2 : -2\n}\n"
        try fixture.write(source, to: "FlowSample.swift")
        refreshIndex()
        try showUncommittedChangesInFlow()
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.hasPrefix("1 file (Swift)") } },
            "Flow labels for uncommitted changes: \(flowLabels(in: flowView))"
        )

        let sample = URL(fileURLWithPath: fixture.path).appendingPathComponent("FlowSample.swift")
        try (Data(source.utf8) + Data([0xFF, 0xFE, 0x0A])).write(to: sample)
        refreshIndex()
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.hasPrefix("Flow analysis failed.\n") } },
            "A file that is not UTF-8 fails the review: \(flowLabels(in: flowView))"
        )
        try attachScreenshot(of: flowView, named: "History-Flow-Uncommitted-Failure")

        try fixture.write(source, to: "FlowSample.swift")
        historyController.selectedCommitDetailsIndex = 2
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.hasPrefix("1 file (Swift)") } },
            "Choosing the failed review again retries it: \(flowLabels(in: flowView))"
        )

        try (Data(source.utf8) + Data([0xFF, 0xFE, 0x0A])).write(to: sample)
        refreshIndex()
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.hasPrefix("Flow analysis failed.\n") } },
            "The index refresh finds the file broken again: \(flowLabels(in: flowView))"
        )
        try fixture.write(source, to: "FlowSample.swift")
        refreshIndex()
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.hasPrefix("1 file (Swift)") } },
            "The index refresh after the fix retries the review: \(flowLabels(in: flowView))"
        )
    }

    /// The Flow Review menu checks the uncommitted scope on screen, and a
    /// scope another History window chose is shown here too.
    func testHistoryFlowFollowsTheUncommittedScopeAnotherWindowChooses() throws {
        let scopeKey = "PBHistoryFlowUncommittedScope"
        let savedScope = UserDefaults.standard.object(forKey: scopeKey)
        defer { UserDefaults.standard.set(savedScope, forKey: scopeKey) }
        UserDefaults.standard.removeObject(forKey: scopeKey)
        try fixture.write("func flowValue() -> Int {\n    3\n}\n", to: "FlowSample.swift")
        refreshIndex()
        try showUncommittedChangesInFlow()
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.hasPrefix("1 file (Swift)") } },
            "Flow labels for uncommitted changes: \(flowLabels(in: flowView))"
        )
        let action = NSSelectorFromString("performHistoryFlowCommand:")
        let target = try XCTUnwrap(historyController.supplementalTarget(forAction: action, sender: nil) as? NSView)
        let validation = try XCTUnwrap(target as? NSMenuItemValidation)
        let all = flowMenuItem(tag: 190, action: action)
        let staged = flowMenuItem(tag: 191, action: action)

        // Another window's menu saves Staged and announces it.
        UserDefaults.standard.set("staged", forKey: scopeKey)
        XCTAssertTrue(validation.validateMenuItem(all))
        XCTAssertTrue(validation.validateMenuItem(staged))
        XCTAssertEqual(all.state, .on, "The menu checks the scope this window shows")
        XCTAssertEqual(staged.state, .off)
        NotificationCenter.default.post(name: Notification.Name("HistoryFlowUncommittedScopeDidChange"), object: NSObject())

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.hasPrefix("There are no staged changes to files Flow can analyze.") }
            },
            "This window shows the scope the other chose: \(flowLabels(in: flowView))"
        )
        XCTAssertTrue(validation.validateMenuItem(staged))
        XCTAssertEqual(staged.state, .on)
    }

    /// Coverage loaded into the History window applies to a changed file only
    /// where its text is the one the coverage was loaded for: the working
    /// tree the tests ran, not the staged text of a file edited since, and not
    /// once the file is edited again.
    func testHistoryFlowAppliesLoadedCoverageOnlyToTheTextItDescribes() throws {
        let coverageKey = "PBHistoryFlowShowsCoverage"
        let scopeKey = "PBHistoryFlowUncommittedScope"
        let savedCoverage = UserDefaults.standard.object(forKey: coverageKey)
        let savedScope = UserDefaults.standard.object(forKey: scopeKey)
        defer {
            UserDefaults.standard.set(savedCoverage, forKey: coverageKey)
            UserDefaults.standard.set(savedScope, forKey: scopeKey)
        }
        UserDefaults.standard.set(false, forKey: coverageKey)
        UserDefaults.standard.removeObject(forKey: scopeKey)
        let shipped = "func shipped(_ flag: Bool) -> Int {\n    if flag {\n        return 1\n    }\n    return 0\n}\n"
        try fixture.write(shipped, to: "Shipped.swift")
        try fixture.git(["add", "Shipped.swift"])
        try commitAndReloadHistory("ship")
        // Staged text A, then the working tree text B that the tests ran.
        let staged = shipped.replacingOccurrences(of: "return 1", with: "return 2")
        try fixture.write(staged, to: "Shipped.swift")
        try fixture.git(["add", "Shipped.swift"])
        let tested = staged.replacingOccurrences(of: "return 0", with: "return -1")
        try fixture.write(tested, to: "Shipped.swift")
        let root = try XCTUnwrap(repository.workingDirectoryURL()).standardizedFileURL.path
        // The branch on line 3 never ran.
        let lines = (1 ... 6).map { "DA:\($0),\($0 == 3 ? 0 : 1)" }.joined(separator: "\n")
        let tracefile = testArtifactDirectory.appendingPathComponent("coverage.info")
        try "SF:\(root)/Shipped.swift\n\(lines)\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)
        refreshIndex()
        try showUncommittedChangesInFlow()
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.hasPrefix("1 file (Swift)") } },
            "Flow labels for uncommitted changes: \(flowLabels(in: flowView))"
        )
        let action = NSSelectorFromString("performHistoryFlowCommand:")
        let target = try XCTUnwrap(historyController.supplementalTarget(forAction: action, sender: nil) as? NSView)
        let validation = try XCTUnwrap(target as? NSMenuItemValidation)
        let showCoverage = flowMenuItem(tag: 132, action: action)
        let clearCoverage = flowMenuItem(tag: 181, action: action)
        let toggle = try XCTUnwrap(descendant(identifier: "FlowDelta.Review.Coverage", in: flowView) as? NSButton)
        let unknown = "Shipped.swift: its text differs from the file the coverage was loaded for."

        target.perform(NSSelectorFromString("loadCoverageForTestingAt:"), with: tracefile)

        XCTAssertTrue(
            waitForCondition(timeout: 10) { validation.validateMenuItem(showCoverage) && toggle.isEnabled },
            "The working tree the tests ran takes the coverage"
        )
        XCTAssertTrue(validation.validateMenuItem(clearCoverage))
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: showCoverage))
        XCTAssertTrue(waitForCondition(timeout: 10) { toggle.title.contains("untested") }, "Coverage: \(toggle.title)")
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains {
                    $0.contains("is unverified for 1 changed file: it does not identify the whole source its tests ran")
                }
            },
            "The banner says the applied coverage is unverified: \(flowLabels(in: flowView))"
        )
        try attachScreenshot(of: flowView, named: "History-Flow-Coverage-Working-Tree")

        // The staged text is not what the tests ran.
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: flowMenuItem(tag: 191, action: action)))
        XCTAssertTrue(
            waitForCondition(timeout: 10) { self.flowLabels(in: flowView).contains { $0.contains(unknown) } },
            "The staged review explains its unknown coverage: \(flowLabels(in: flowView))"
        )
        XCTAssertFalse(validation.validateMenuItem(showCoverage), "No staged file matches the coverage")
        XCTAssertFalse(toggle.isEnabled)
        try attachScreenshot(of: flowView, named: "History-Flow-Coverage-Unknown-For-Staged")

        // Nor is the working tree once it is edited again.
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: flowMenuItem(tag: 190, action: action)))
        XCTAssertTrue(waitForCondition(timeout: 10) { toggle.isEnabled }, "The working tree takes the coverage again")
        try fixture.write(tested + "\nlet edited = 1\n", to: "Shipped.swift")
        refreshIndex()
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                !toggle.isEnabled && self.flowLabels(in: flowView).contains { $0.contains(unknown) }
            },
            "An edit after loading makes the coverage unknown: \(flowLabels(in: flowView))"
        )

        XCTAssertTrue(NSApp.sendAction(action, to: target, from: clearCoverage))
        XCTAssertFalse(validation.validateMenuItem(clearCoverage))
        XCTAssertTrue(
            waitForCondition(timeout: 10) { !self.flowLabels(in: flowView).contains { $0.contains(unknown) } },
            "Clearing the coverage removes its explanation: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryFlowReportsRevisionAnalysisFailure() throws {
        selectCommitForFlowAnalysis()
        let repositoryURL = URL(fileURLWithPath: fixture.path)
        let unavailableURL = repositoryURL.appendingPathExtension("unavailable")
        try FileManager.default.moveItem(at: repositoryURL, to: unavailableURL)
        defer {
            try? FileManager.default.moveItem(at: unavailableURL, to: repositoryURL)
        }

        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.hasPrefix("Flow analysis failed.\n") }
            },
            "Flow labels after analysis failure: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryFlowReportsGitExitFailure() throws {
        selectCommitForFlowAnalysis()
        try withFailingGitExecutable {
            historyController.selectedCommitDetailsIndex = 2
        }
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains {
                    $0.contains("failed with status 1")
                }
            },
            "Flow labels after git failure: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryFlowReloadsSameCommitAfterLeavingWhileAnalysisIsPending() throws {
        selectCommitForFlowAnalysis()
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        historyController.selectedCommitDetailsIndex = 0
        historyController.selectedCommitDetailsIndex = 2

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains {
                    $0.contains("1 file (Swift)") && $0.contains("function delta")
                }
            },
            "Flow labels after returning to the pending revision: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryFlowExplainsCommitsWithoutAnalyzableFiles() throws {
        selectCommitForFlowAnalysis()
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.contains("1 file (Swift)") }
            },
            "Flow labels after analysis: \(flowLabels(in: flowView))"
        )

        try fixture.write("notes\n", to: "notes.md")
        try fixture.git(["add", "notes.md"])
        try commitAndReloadHistory("add notes")
        selectCommitForFlowAnalysis(revision: "HEAD")

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.hasPrefix("This commit changes no files Flow can analyze.") }
            },
            "Flow labels for a commit without analyzable files: \(flowLabels(in: flowView))"
        )
        // The previous commit's review must not linger under the message.
        let reviewView = try XCTUnwrap(descendant(identifier: "History.Flow.Review", in: flowView))
        XCTAssertTrue(reviewView.isHiddenOrHasHiddenAncestor, "The review view stayed visible for a commit without analyzable files")

        try fixture.write("Missing.swift filter=lfs -text\n", to: ".gitattributes")
        try fixture.write(
            "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "0", count: 64))\nsize 300\n",
            to: "Missing.swift"
        )
        try fixture.git(["add", ".gitattributes", "Missing.swift"])
        try commitAndReloadHistory("add a missing LFS source")
        selectCommitForFlowAnalysis(revision: "HEAD")
        let banner = try XCTUnwrap(descendant(identifier: "History.Flow.EmptyDiagnostics", in: flowView) as? NSTextView)
        XCTAssertTrue(waitForCondition(timeout: 10) {
            !banner.isHiddenOrHasHiddenAncestor && banner.string.contains("Missing.swift:")
        })
        let container = try XCTUnwrap(banner.superview)
        XCTAssertNotNil(sequence(first: container, next: { $0.superview }).first { $0 is NSVisualEffectView },
                        "The omission warning belongs to the visible empty-state overlay")
        XCTAssertTrue(banner.accessibilityLabel()?.contains("Missing.swift:") == true)
        try attachScreenshot(of: flowView, named: "History-Flow-All-Files-Omitted")
        XCTAssertTrue(reviewView.isHiddenOrHasHiddenAncestor)
    }

    func testHistoryFlowAnalyzesRenamesAcrossTheSupportedLanguageBoundary() throws {
        // FlowDelta's own provider traps on a rename whose other side is not a
        // supported language; GitX's provider reduces it to the loadable side.
        try fixture.git(["mv", "FlowSample.swift", "FlowSample.swift.bak"])
        let retiredSHA = try commitAndReloadHistory("retire the flow sample")
        selectCommitForFlowAnalysis(revision: "HEAD")
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                let labels = self.flowLabels(in: flowView)
                return labels.contains { $0.contains("1 file (Swift)") }
                    && labels.contains { $0.contains(String(retiredSHA.prefix(7))) }
            },
            "Flow labels after analyzing a rename to an unsupported extension: \(flowLabels(in: flowView))"
        )

        try fixture.git(["mv", "FlowSample.swift.bak", "FlowSample.swift"])
        let restoredSHA = try commitAndReloadHistory("restore the flow sample")
        selectCommitForFlowAnalysis(revision: "HEAD")

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                let labels = self.flowLabels(in: flowView)
                return labels.contains { $0.contains("1 file (Swift)") }
                    && labels.contains { $0.contains(String(restoredSHA.prefix(7))) }
            },
            "Flow labels after analyzing a rename from an unsupported extension: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryFlowSurfacesPartialParseDiagnostics() throws {
        try fixture.write(
            """
            func flowValue(_ enabled: Bool) -> Int {
                if enabled {
                    return 1
                }
                return 0 )))
            }

            """,
            to: "FlowSample.swift"
        )
        try fixture.git(["add", "FlowSample.swift"])
        try commitAndReloadHistory("break the flow sample")
        selectCommitForFlowAnalysis(revision: "HEAD")
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        let banner = try XCTUnwrap(descendant(identifier: "History.Flow.Diagnostics", in: flowView) as? NSTextField)

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                !banner.isHiddenOrHasHiddenAncestor
                    && banner.stringValue.hasPrefix("Flow analysis is incomplete:")
            },
            "Flow diagnostics banner: \(banner.stringValue) hidden=\(banner.isHiddenOrHasHiddenAncestor)"
        )
        XCTAssertTrue(
            banner.stringValue.contains("FlowSample.swift: Swift parsed with"),
            "Flow diagnostics banner: \(banner.stringValue)"
        )
        XCTAssertEqual(banner.maximumNumberOfLines, 0, "The overflow summary must not be clipped")
        try attachScreenshot(of: flowView, named: "History-Flow-Diagnostics")

        // A clean analysis takes the banner down again.
        let mainSHA = try fixture.git(["rev-parse", "main~1"]).trimmingCharacters(in: .whitespacesAndNewlines)
        selectCommitForFlowAnalysis(revision: "main~1")
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains { $0.contains(String(mainSHA.prefix(7))) }
            },
            "Flow labels after re-analyzing the clean revision: \(flowLabels(in: flowView))"
        )
        XCTAssertTrue(banner.isHiddenOrHasHiddenAncestor, "The diagnostics banner outlived a clean analysis")
    }

    func testHistoryFlowReportsProviderFailuresInPlainLanguage() throws {
        // A source file git cannot hand back as UTF-8 fails the load with the
        // provider's own description rather than a generic NSError sentence.
        let brokenURL = URL(fileURLWithPath: fixture.path).appendingPathComponent("Broken.swift")
        try Data([0x66, 0x75, 0x6E, 0x63, 0x20, 0xFF, 0xFE, 0x0A]).write(to: brokenURL)
        try fixture.git(["add", "Broken.swift"])
        try commitAndReloadHistory("add a file git cannot decode")
        selectCommitForFlowAnalysis(revision: "HEAD")
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains {
                    $0.hasPrefix("Flow analysis failed.\n") && $0.contains("Git returned non-UTF-8 data for Broken.swift")
                }
            },
            "Flow labels after a provider failure: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryFlowRejectsABlobBeyondTheAnalysisLimit() throws {
        // Keep the fixture itself small so AppKit never has to lay out a
        // multi-megabyte diff. The configured git shim reports the committed
        // blob's production-sized object length at the preflight boundary.
        try fixture.write("let oversized = 0\n", to: "Oversized.swift")
        try fixture.git(["add", "Oversized.swift"])
        try commitAndReloadHistory("add an oversized source file")
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let commandLog = testArtifactDirectory.appendingPathComponent("flow-git-commands")
        let wrapper = try installLoggingGitWrapper(log: commandLog, oversizedBlobPath: "Oversized.swift")
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))
        selectCommitForFlowAnalysis(revision: "HEAD")
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 15) {
                self.flowLabels(in: flowView).contains {
                    $0.contains("Oversized.swift is") && $0.contains("exceeding the limit")
                }
            },
            "Flow labels after exceeding the blob limit: \(flowLabels(in: flowView))"
        )
        let commands = try String(contentsOf: commandLog, encoding: .utf8)
        XCTAssertTrue(commands.contains("cat-file -s"), "Flow commands: \(commands)")
        XCTAssertFalse(commands.contains("show ") && commands.contains(":Oversized.swift"), "Flow commands: \(commands)")
    }

    func testHistoryFlowTerminatesGitWhenTheChangedFileListExceedsTheByteLimit() throws {
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let wrapper = try installOversizedNameStatusGitWrapper()
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))
        selectCommitForFlowAnalysis(revision: "HEAD")
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains {
                    $0.contains("more than 25165824 bytes for changed-file list")
                }
            },
            "Flow labels after oversized name-status output: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryFlowReportsExcessiveStderrWithoutMislabelingTheBlob() throws {
        try fixture.write("let stderrFixture = true\n", to: "Stderr.swift")
        try fixture.git(["add", "Stderr.swift"])
        try commitAndReloadHistory("add stderr fixture")
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let wrapper = testArtifactDirectory.appendingPathComponent("git-flow-excessive-stderr")
        let script = """
        #!/bin/bash
        if [[ "$*" == *" cat-file blob "* && "$*" == *":Stderr.swift"* ]]; then
            exec /usr/bin/head -c 65537 /dev/zero >&2
        fi
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))
        selectCommitForFlowAnalysis(revision: "HEAD")
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains {
                    $0.contains("more than 65536 bytes of error output") && $0.contains("blob Stderr.swift")
                }
            },
            "Flow labels after excessive stderr: \(flowLabels(in: flowView))"
        )
        XCTAssertFalse(
            flowLabels(in: flowView).contains { $0.contains("Stderr.swift is") && $0.contains("exceeding the limit") }
        )
        try attachScreenshot(of: flowView, named: "History-Flow-Stderr-Limit")
    }

    func testHistoryFlowRefusesRevisionsBeyondTheChangedFileLimit() throws {
        let limit = 500
        for index in 0 ... limit {
            try fixture.write("let value\(index) = \(index)\n", to: "Bulk/File\(index).swift")
        }
        try fixture.git(["add", "Bulk"])
        try commitAndReloadHistory("add more files than Flow will analyze")
        selectCommitForFlowAnalysis(revision: "HEAD")
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))

        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.flowLabels(in: flowView).contains {
                    $0.contains("Revision changes \(limit + 1) files, exceeding the limit of \(limit).")
                }
            },
            "Flow labels after exceeding the changed-file limit: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryFlowCancelsRunningGitWorkWhenTheSelectionMoves() throws {
        let restoreWatcher = try disableRepositoryWatcher()
        defer { restoreWatcher() }
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let processStarted = testArtifactDirectory.appendingPathComponent("flow-git-started")
        let processTerminated = testArtifactDirectory.appendingPathComponent("flow-git-terminated")
        for marker in [processStarted, processTerminated] {
            try? FileManager.default.removeItem(at: marker)
        }
        let wrapper = try installCancellableGitWrapper(started: processStarted, terminated: processTerminated)
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))

        try fixture.write("let cancelled = true\n", to: "Cancelled.swift")
        try fixture.git(["add", "Cancelled.swift"])
        let bulkSHA = try commitAndReloadHistory("add a cancellable source file")
        let mainSHA = try fixture.git(["rev-parse", "main~1"]).trimmingCharacters(in: .whitespacesAndNewlines)
        selectCommitForFlowAnalysis(revision: "HEAD")
        historyController.selectedCommitDetailsIndex = 2
        let flowView = try XCTUnwrap(descendant(identifier: "History.Flow.View", in: historyController.view))
        XCTAssertTrue(
            waitForCondition(timeout: 10) { FileManager.default.fileExists(atPath: processStarted.path) },
            "The configured git wrapper never began loading a source snapshot"
        )

        selectCommitForFlowAnalysis(revision: "main~1")

        XCTAssertTrue(
            waitForCondition(timeout: 10) { FileManager.default.fileExists(atPath: processTerminated.path) },
            "The running configured git process did not receive SIGTERM"
        )
        XCTAssertTrue(
            waitForCondition(timeout: 15) {
                self.flowLabels(in: flowView).contains { $0.contains(String(mainSHA.prefix(7))) }
            },
            "Flow labels after moving the selection away from \(bulkSHA): \(flowLabels(in: flowView))"
        )
        XCTAssertFalse(
            flowLabels(in: flowView).contains { $0.contains(String(bulkSHA.prefix(7))) },
            "The cancelled revision must not be displayed: \(flowLabels(in: flowView))"
        )
    }

    func testHistoryTreeExplainsASelectedDirectoryWithoutRelyingOnIncidentalCoverage() throws {
        let previousChangedFilesOnly = PBApplicationSettings.changedFilesOnly
        PBApplicationSettings.changedFilesOnly = false
        defer { PBApplicationSettings.changedFilesOnly = previousChangedFilesOnly }
        let mainSHA = try fixture.git(["rev-parse", "main"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let commit = try XCTUnwrap(loadedCommits().first { $0.sha == mainSHA })
        historyController.commitController.setSelectedObjects([commit])
        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        let directory = try XCTUnwrap(waitForTreeNode(fullPath: "nested"))
        XCTAssertFalse((directory.representedObject as? PBGitTree)?.leaf ?? true)
        historyController.treeController.setSelectionIndexPath(directory.indexPath)
        let fileView = try XCTUnwrap(historyController.value(forKey: "fileView") as? NSObject)
        let modeControl = try XCTUnwrap(fileView.value(forKey: "modeControl") as? NSSegmentedControl)
        let nativeView = try XCTUnwrap(fileView.value(forKey: "nativeView") as? PBNativeContentView)
        modeControl.selectedSegment = 0
        fileView.perform(NSSelectorFromString("showFile"))

        XCTAssertTrue(
            waitForCondition {
                nativeView.textView.string == "Select one or more files to view this mode."
            },
            "Unexpected empty directory presentation: \(nativeView.textView.string)"
        )
    }

    func testFlowAdapterWithoutAHistoryControllerExplainsItself() throws {
        let adapterClass = try XCTUnwrap(NSClassFromString("PBFlowDeltaAdapterView") as? NSView.Type)
        let adapter = adapterClass.init(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        adapter.awakeFromNib()

        XCTAssertTrue(
            controls(in: adapter).contains { ($0 as? NSTextField)?.stringValue == "The History controller is unavailable." },
            "Adapter labels: \(controls(in: adapter).compactMap { ($0 as? NSTextField)?.stringValue })"
        )
    }

    func testHistoryForgeColumnsDiagnosticScreenshot() throws {
        let checkColumn = try XCTUnwrap(historyController.commitList.tableColumn(
            withIdentifier: NSUserInterfaceItemIdentifier("ForgeCheckRollupColumn")
        ))
        let pullRequestColumn = try XCTUnwrap(historyController.commitList.tableColumn(
            withIdentifier: NSUserInterfaceItemIdentifier("ForgePullRequestBadgeColumn")
        ))
        checkColumn.isHidden = false
        pullRequestColumn.isHidden = false
        historyController.commitList.reloadData()
        pumpRunLoop()

        let contentView = try XCTUnwrap(windowController.window?.contentView)
        try attachScreenshot(
            of: contentView,
            named: "M1-History-01-Forge-Check-and-Pull-Request-Columns"
        )
    }

    func testCurrentBranchChangeClearsCommitSortDescriptors() {
        historyController.commitController.sortDescriptors = [
            NSSortDescriptor(key: "subject", ascending: true),
        ]
        XCTAssertFalse(historyController.commitController.sortDescriptors.isEmpty)

        repository.currentBranch = PBGitRevSpecifier(parameters: ["HEAD~0"])

        XCTAssertTrue(historyController.commitController.sortDescriptors.isEmpty)
    }

    func testRepositoryToolbarCreatesBranchAndTagItemsAndRejectsUnknownItems() throws {
        let toolbarController = PBRepositoryToolbarController(windowController: windowController)
        let toolbar = NSToolbar(identifier: "GitX.Repository.HistoryToolbar")

        let branchItem = try XCTUnwrap(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: NSToolbarItem.Identifier("GitX.Toolbar.CreateBranch"),
            willBeInsertedIntoToolbar: false
        ))
        XCTAssertEqual(branchItem.label, "New Branch")
        XCTAssertEqual(branchItem.action, #selector(PBGitWindowController.createBranch(_:)))

        let tagItem = try XCTUnwrap(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: NSToolbarItem.Identifier("GitX.Toolbar.CreateTag"),
            willBeInsertedIntoToolbar: false
        ))
        XCTAssertEqual(tagItem.label, "New Tag")
        XCTAssertEqual(tagItem.action, #selector(PBGitWindowController.createTag(_:)))

        let attentionItem = try XCTUnwrap(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: NSToolbarItem.Identifier("GitX.Toolbar.Attention"),
            willBeInsertedIntoToolbar: true
        ))
        NotificationCenter.default.post(
            name: .repositoryAttentionUnseenDidChange,
            object: repository,
            userInfo: nil
        )
        let attentionContainer = try XCTUnwrap(attentionItem.view)
        let attentionButton = try XCTUnwrap(attentionContainer.subviews.compactMap { $0 as? NSButton }.first)
        let attentionBadge = try XCTUnwrap(attentionContainer.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(attentionButton.accessibilityLabel(), "Attention Inbox, No unseen Attention items")
        XCTAssertTrue(attentionBadge.isHidden)

        let accountItem = try XCTUnwrap(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: NSToolbarItem.Identifier("GitX.Toolbar.ForgeAccount"),
            willBeInsertedIntoToolbar: true
        ))
        let forge = try ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com"))
        let accountID = try ForgeAccountID(forge: forge, value: "toolbar-account")
        let otherAccountID = try ForgeAccountID(forge: forge, value: "toolbar-other-account")
        let accountChoice = RepositoryForgeAccountChoice(id: accountID, login: "hbmartin")
        let otherAccountChoice = RepositoryForgeAccountChoice(id: otherAccountID, login: "octocat")
        NotificationCenter.default.post(
            name: .repositoryForgeAccountDidChange,
            object: repository,
            userInfo: [
                RepositoryForgeAccountNotificationKey.providerName: "GitHub",
                RepositoryForgeAccountNotificationKey.login: "octocat",
                RepositoryForgeAccountNotificationKey.isPublic: false,
                RepositoryForgeAccountNotificationKey.accountID: otherAccountID,
                RepositoryForgeAccountNotificationKey.accounts: [
                    accountChoice.notificationValue,
                    otherAccountChoice.notificationValue,
                ],
            ]
        )
        let accountStack = try XCTUnwrap(accountItem.view as? NSStackView)
        let accountPopup = try XCTUnwrap(accountStack.arrangedSubviews.compactMap { $0 as? NSPopUpButton }.first {
            $0.accessibilityIdentifier() == "GitX.Toolbar.ForgeAccount"
        })
        XCTAssertEqual(accountPopup.item(at: 0)?.title, "@octocat")
        XCTAssertEqual(accountPopup.accessibilityLabel(), "GitHub account, octocat")
        let choice = try XCTUnwrap(accountPopup.menu?.items.first {
            $0.accessibilityIdentifier() == "GitX.Toolbar.ForgeAccount.Choice.toolbar-account"
        })
        XCTAssertEqual(choice.state, .off)
        XCTAssertEqual(choice.representedObject as? ForgeAccountID, accountID)
        let manage = try XCTUnwrap(accountPopup.menu?.items.first {
            $0.accessibilityIdentifier() == "GitX.Toolbar.ForgeAccount.Manage"
        })
        XCTAssertEqual(manage.action, NSSelectorFromString("openForgeAccountsPreferences:"))
        let toolbarAvatar = try XCTUnwrap(accountStack.arrangedSubviews.first {
            $0.accessibilityIdentifier() == "GitX.Toolbar.ForgeAccountAvatarContainer"
        }?.subviews.first)
        XCTAssertEqual(toolbarAvatar.accessibilityIdentifier(), "GitX.Toolbar.ForgeAccountAvatar")
        XCTAssertEqual(toolbarAvatar.accessibilityLabel(), "octocat, initials O")
        XCTAssertEqual(accountChoice.avatarURL?.host, "avatars.githubusercontent.com")
        XCTAssertNoThrow(try ForgeAvatarURL(XCTUnwrap(accountChoice.avatarURL)))
        XCTAssertNotNil(choice.action)

        let cooldownDeadline = Date().addingTimeInterval(60)
        NotificationCenter.default.post(
            name: .repositoryForgeAccountDidChange,
            object: repository,
            userInfo: [
                RepositoryForgeAccountNotificationKey.providerName: "GitHub",
                RepositoryForgeAccountNotificationKey.login: "octocat",
                RepositoryForgeAccountNotificationKey.isPublic: false,
                RepositoryForgeAccountNotificationKey.accountID: otherAccountID,
                RepositoryForgeAccountNotificationKey.accounts: [
                    accountChoice.notificationValue,
                    otherAccountChoice.notificationValue,
                ],
                RepositoryForgeAccountNotificationKey.accountRebindingEnabled: false,
                RepositoryForgeAccountNotificationKey.accountRebindingCooldownDeadline: cooldownDeadline,
            ]
        )
        XCTAssertTrue(accountPopup.isEnabled, "Account management remains available while account changes are paused")
        XCTAssertTrue(accountPopup.itemArray.first { $0.title == "Manage Accounts…" }?.isEnabled == true)
        XCTAssertEqual(
            accountPopup.accessibilityHelp(),
            "Account changes are paused until GitHub’s rate-limit window ends."
        )
        XCTAssertFalse(try XCTUnwrap(accountPopup.menu?.items.first {
            $0.accessibilityIdentifier() == "GitX.Toolbar.ForgeAccount.Choice.toolbar-account"
        }).isEnabled)

        XCTAssertNil(toolbarController.toolbar(
            toolbar,
            itemForItemIdentifier: NSToolbarItem.Identifier("GitX.Toolbar.Unknown"),
            willBeInsertedIntoToolbar: false
        ))
    }

    func testControllerWithoutCurrentBranchReloadsHeadDuringNibAwakening() throws {
        let coldRepository = try RepositoryTestGitRepository(url: URL(fileURLWithPath: fixture.path))
        XCTAssertNil(coldRepository.currentBranch)
        let coldWindowController = HistoryWindowController(repository: coldRepository)
        let coldHistoryController = try XCTUnwrap(
            PBGitHistoryController(
                repository: coldRepository,
                superController: coldWindowController
            )
        )
        defer {
            XCTAssertTrue(waitForCondition(timeout: 10) {
                coldRepository.revisionList?.isUpdating != true
            })
            coldHistoryController.closeView()
            coldRepository.revisionList?.cleanup()
            coldWindowController.window?.orderOut(nil)
            coldWindowController.window?.close()
        }

        _ = coldHistoryController.view

        XCTAssertEqual(coldRepository.currentBranch?.simpleRef(), "refs/heads/main")
    }

    func testPendingUncommittedSelectionForcesDetailsForNewAndRefreshedWorkingState() throws {
        XCTAssertNil(historyController.commitController.value(forKey: "pinnedObject"))
        historyController.selectedCommitDetailsIndex = 1
        try fixture.write("pending selection\n", to: "pending-selection.txt")

        waitForIndexUpdate {
            historyController.selectUncommittedChanges()
        }

        let workingState = try XCTUnwrap(
            historyController.commitController.value(forKey: "pinnedObject") as? PBUncommittedChanges
        )
        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 0)
        XCTAssertTrue(historyController.commitController.selectedObjects.first as AnyObject === workingState)

        let regularCommit = try XCTUnwrap(loadedCommits().first)
        historyController.commitController.setSelectedObjects([regularCommit])
        historyController.selectedCommitDetailsIndex = 1
        historyController.setValue(true, forKey: "pendingUncommittedSelection")

        historyController.updateUncommittedChanges()

        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 0)
        XCTAssertTrue(historyController.commitController.selectedObjects.first as AnyObject === workingState)
    }

    func testSelectionReconciliationWorkingStateStatusAndTreeRestoration() throws {
        let previousChangedFilesOnly = PBApplicationSettings.changedFilesOnly
        PBApplicationSettings.changedFilesOnly = false
        defer { PBApplicationSettings.changedFilesOnly = previousChangedFilesOnly }

        let commits = loadedCommits()
        XCTAssertGreaterThanOrEqual(commits.count, 3)
        let tree = commits[0].tree
        let files = flattenedTree(tree).filter(\.leaf)
        let file = try XCTUnwrap(files.first { $0.fullPath == "nested/tracked.txt" })
        XCTAssertFalse(file.contents.isEmpty)
        XCTAssertNotNil(file.textContents())
        XCTAssertFalse(file.blame().isEmpty)
        XCTAssertFalse(file.log("%H").isEmpty)
        XCTAssertGreaterThan(file.fileSize(), 0)
        XCTAssertFalse(file.fullPath.isEmpty)
        XCTAssertFalse(file.displayPath.isEmpty)
        XCTAssertFalse(file.tmpFileNameForContents().isEmpty)
        historyController.commitController.setSelectedObjects([commits[0]])
        historyController.updateKeys()
        XCTAssertEqual(historyController.selectedCommits, [commits[0]])
        XCTAssertTrue(historyController.singleCommitSelected)

        historyController.selectedCommitDetailsIndex = 1
        historyController.commitController.setSelectedObjects(Array(commits.prefix(2)))
        historyController.updateKeys()
        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 0)
        XCTAssertEqual(historyController.webCommits.count, 2)

        let replacement = PBGitCommit(repository: repository, andCommit: commits[0].gtCommit)
        historyController.selectedCommits = [commits[0]]
        historyController.commitController.content = [replacement]
        historyController.commitController.rearrangeObjects()
        historyController.reselectCommitAfterUpdate()
        XCTAssertTrue(historyController.commitController.selectedObjects.first as AnyObject === replacement)

        let stateCoordinator = PBHistoryStateCoordinator()
        let decisionWorkingState = PBUncommittedChanges(repository: repository)
        let stagingDecisionSelector = NSSelectorFromString("shouldShowStagingForSelection:")
        XCTAssertTrue(stateCoordinator.responds(to: stagingDecisionSelector))
        if stateCoordinator.responds(to: stagingDecisionSelector) {
            XCTAssertTrue(stateCoordinator.shouldShowStaging(for: [decisionWorkingState]))
            XCTAssertFalse(stateCoordinator.shouldShowStaging(for: []))
            XCTAssertFalse(stateCoordinator.shouldShowStaging(for: [commits[0]]))
            XCTAssertFalse(stateCoordinator.shouldShowStaging(for: [decisionWorkingState, commits[0]]))
            XCTAssertFalse(stateCoordinator.shouldShowStaging(for: [decisionWorkingState, decisionWorkingState]))
        }
        let secondReplacement = PBGitCommit(repository: repository, andCommit: commits[1].gtCommit)
        let duplicateSecondReplacement = PBGitCommit(repository: repository, andCommit: commits[1].gtCommit)
        let preserved = try XCTUnwrap(
            stateCoordinator.preservedSelection(
                [commits[1], commits[0], commits[1]],
                inContent: [secondReplacement, duplicateSecondReplacement, replacement]
            )
        )
        XCTAssertTrue(preserved[0] === secondReplacement)
        XCTAssertTrue(preserved[1] === replacement)
        XCTAssertTrue(preserved[2] === secondReplacement)
        XCTAssertNil(stateCoordinator.preservedSelection([commits[2]], inContent: [replacement]))
        XCTAssertNil(stateCoordinator.preservedSelection([decisionWorkingState], inContent: [replacement]))
        XCTAssertEqual(stateCoordinator.preservedSelection([commits[0]], inContent: [decisionWorkingState, replacement]), [replacement])

        historyController.commitController.content = commits
        historyController.commitController.rearrangeObjects()
        historyController.commitController.setSelectedObjects([commits[0]])
        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        XCTAssertNotNil(historyController.gitTree)
        XCTAssertFalse(historyController.gitTree?.children.isEmpty ?? true)
        XCTAssertFalse((historyController.treeController.content as? [Any])?.isEmpty ?? true)
        let leafNode = try XCTUnwrap(waitForTreeLeaf())
        let fileBrowser = try XCTUnwrap(historyController.value(forKey: "fileBrowser") as? NSOutlineView)
        let cell = NSTextFieldCell()
        historyController.outlineView(
            fileBrowser,
            willDisplay: cell,
            for: fileBrowser.tableColumns.first,
            item: leafNode
        )
        XCTAssertEqual(cell.lineBreakMode, .byTruncatingHead)
        XCTAssertNotNil(historyController.outlineView(
            fileBrowser,
            toolTipFor: cell,
            rect: nil,
            tableColumn: fileBrowser.tableColumns.first,
            item: leafNode,
            mouseLocation: .zero
        ))
        historyController.treeController.setSelectionIndexPath(leafNode.indexPath)
        let fileView = try XCTUnwrap(historyController.value(forKey: "fileView") as? NSObject)
        let modeControl = try XCTUnwrap(fileView.value(forKey: "modeControl") as? NSSegmentedControl)
        let nativeView = try XCTUnwrap(fileView.value(forKey: "nativeView") as? PBNativeContentView)
        for mode in 0 ... 3 {
            modeControl.selectedSegment = mode
            nativeView.showMessage("")
            fileView.perform(NSSelectorFromString("modeChanged:"), with: modeControl)
            XCTAssertTrue(waitForCondition {
                !nativeView.textView.string.isEmpty
            })
        }
        try fixture.git(["config", "--local", "gitx.diffSuppressionPatterns", "# ignored\n^generated/"])
        let selectionLeaf = try XCTUnwrap(waitForTreeNode(fullPath: "nested/tracked.txt"))
        historyController.treeController.setSelectionIndexPath(selectionLeaf.indexPath)
        XCTAssertFalse(historyController.treeController.selectionIndexPaths.isEmpty)
        historyController.saveFileBrowserSelection()
        historyController.treeController.setSelectionIndexPaths([])
        historyController.restoreFileBrowserSelection()
        pumpRunLoop()
        XCTAssertFalse(historyController.treeController.selectionIndexPaths.isEmpty)
        historyController.historyTreeSettingsDidChange(
            Notification(name: Notification.Name("PBHistoryTreeSettingsDidChangeNotification"))
        )

        try fixture.write("working state\n", to: "uncommitted.txt")
        refreshIndex()
        historyController.updateUncommittedChanges()
        let workingState = historyController.commitController.value(forKey: "pinnedObject") as? PBUncommittedChanges
        XCTAssertNotNil(workingState)
        XCTAssertTrue(workingState?.isWorkingState == true)
        PBApplicationSettings.changedFilesOnly = true
        let workingPresentation = PBHistoryTreePresentation(repository: repository)
        let flatWorkingTree = try workingPresentation.tree(for: XCTUnwrap(workingState))
        let flatWorkingPaths = try XCTUnwrap(flatWorkingTree.children as? [PBGitTree]).map(\.fullPath)
        XCTAssertEqual(flatWorkingPaths, ["uncommitted.txt"])
        try historyController.commitController.setSelectedObjects([XCTUnwrap(workingState)])
        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        let workingLeaf = try XCTUnwrap(waitForTreeNode(fullPath: "uncommitted.txt"))
        historyController.treeController.setSelectionIndexPath(workingLeaf.indexPath)
        XCTAssertEqual((historyController.treeController.selectedObjects.first as? PBGitTree)?.fullPath, "uncommitted.txt")
        modeControl.selectedSegment = 3
        fileView.perform(NSSelectorFromString("showFile"))
        let expectedSyntheticDiff =
            "diff --git a/uncommitted.txt b/uncommitted.txt\n" +
            "new file mode 100644\n" +
            "--- /dev/null\n" +
            "+++ b/uncommitted.txt\n" +
            "@@ -0,0 +1,1 @@\n" +
            "+working state\n"
        XCTAssertEqual(
            PBSyntheticUntrackedDiffFormatter.diff(forPath: "uncommitted.txt", contents: "working state\n"),
            expectedSyntheticDiff
        )
        XCTAssertTrue(
            waitForCondition { nativeView.textView.string.contains("+working state") },
            "Rendered split diff did not contain the synthetic addition:\n\(nativeView.textView.string)"
        )
        let selectedWorkingState = try XCTUnwrap(workingState)
        historyController.commitController.setSelectedObjects([selectedWorkingState])
        historyController.updateKeys()
        historyController.selectedCommits = [selectedWorkingState]
        historyController.reselectCommitAfterUpdate()
        XCTAssertTrue(historyController.commitController.selectedObjects.first as AnyObject === workingState)
        historyController.updateUncommittedChanges()
        XCTAssertTrue(historyController.commitController.selectedObjects.first as AnyObject === workingState)
        let proposed = IndexSet(integersIn: 0 ... 1)
        XCTAssertEqual(
            tableCoordinator.tableView(historyController.commitList, selectionIndexesForProposedSelection: proposed),
            IndexSet(integer: 0)
        )
        let regularCommit = try XCTUnwrap(loadedCommits().first)
        try historyController.commitController.setSelectedObjects([XCTUnwrap(workingState), regularCommit])
        historyController.updateKeys()
        XCTAssertEqual(historyController.commitController.selectedObjects.count, 1)
        XCTAssertTrue(historyController.commitController.selectedObjects.first as AnyObject === workingState)

        try fixture.git(["clean", "-fd"])
        refreshIndex()
        XCTAssertTrue(waitForCondition(timeout: 10) {
            repository.index.indexChanges.isEmpty
        })
        historyController.updateUncommittedChanges()
        XCTAssertNil(historyController.commitController.value(forKey: "pinnedObject"))
        XCTAssertFalse(historyController.commitController.selectedObjects.isEmpty)
        historyController.updateStatus()
        XCTAssertEqual(historyController.status?.contains("commits loaded"), true)
    }

    func testHistoryTraversalRefreshPreservesExplicitColumnSortOverride() {
        let descriptor = NSSortDescriptor(key: "subject", ascending: true)
        historyController.commitController.sortDescriptors = [descriptor]

        historyController.historyTraversalSettingsDidChange(
            Notification(name: Notification.Name("PBHistoryTraversalSettingsDidChangeNotification"))
        )

        XCTAssertEqual(historyController.commitController.sortDescriptors, [descriptor])
        XCTAssertTrue(historyController.hasNonlinearPath())
        waitForHistory()
    }

    func testGitTreeFileSizeSupportsConcurrentPreviewLoads() throws {
        let commits = loadedCommits()
        let file = try XCTUnwrap(
            flattenedTree(commits[0].tree).first {
                $0.leaf && $0.fullPath == "nested/tracked.txt"
            }
        )
        let previewCount = 8
        let startGate = DispatchSemaphore(value: 0)
        let completion = DispatchGroup()
        let fileBox = UncheckedSendableBox(file)

        for _ in 0 ..< previewCount {
            completion.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                startGate.wait()
                _ = fileBox.value.fileSize()
                completion.leave()
            }
        }
        for _ in 0 ..< previewCount {
            startGate.signal()
        }

        XCTAssertEqual(completion.wait(timeout: .now() + 10), .success)
        XCTAssertGreaterThan(file.fileSize(), 0)
    }

    func testHistoryListPublishesUniqueBatchesAndFinishesEmptyLoads() throws {
        let historyList = try XCTUnwrap(repository.revisionList)
        let commits = loadedCommits()
        let addCommits = NSSelectorFromString("addCommitsFromArray:")

        historyList.setValue(true, forKey: "resetCommits")
        historyList.setValue(NSMutableSet(), forKey: "publishedCommitSHAs")
        _ = historyList.perform(addCommits, with: [commits[0], commits[0]])
        XCTAssertEqual(historyList.commits.count, 1)

        _ = historyList.perform(addCommits, with: [commits[0]])
        XCTAssertEqual(historyList.commits.count, 1)

        _ = historyList.perform(addCommits, with: [commits[1]])
        XCTAssertEqual(historyList.commits.count, 2)

        let currentRevList = try XCTUnwrap(
            historyList.value(forKey: "currentRevList") as? NSObject
        )
        let graphQueue = try XCTUnwrap(
            historyList.value(forKey: "graphQueue") as? OperationQueue
        )
        XCTAssertTrue(waitForCondition(timeout: 10) {
            currentRevList.value(forKey: "parsing") as? Bool == false && graphQueue.operationCount == 0
        })
        let currentCommits = currentRevList.value(forKey: "commits")
        let publishedCount = historyList.commits.count
        currentRevList.setValue(nil, forKey: "commits")
        XCTAssertEqual(historyList.commits.count, publishedCount)
        currentRevList.setValue(NSNull(), forKey: "commits")
        XCTAssertEqual(historyList.commits.count, publishedCount)
        currentRevList.setValue("invalid payload", forKey: "commits")
        XCTAssertEqual(historyList.commits.count, publishedCount)
        currentRevList.setValue(NSMutableArray(), forKey: "commits")
        historyList.commits = [commits[0]]
        historyList.setValue(true, forKey: "resetCommits")
        historyList.isUpdating = true
        _ = historyList.perform(
            NSSelectorFromString("finishGraphingForQueue:revisionList:"),
            with: graphQueue,
            with: currentRevList
        )
        XCTAssertEqual(historyList.commits.count, 0)
        XCTAssertFalse(historyList.isUpdating)
        currentRevList.setValue(currentCommits, forKey: "commits")
        XCTAssertTrue(waitForCondition(timeout: 10) { graphQueue.operationCount == 0 })
    }

    func testBackgroundHistoryRefreshPreservesSelectionUntilAndAfterItsSnapshotArrives() throws {
        try assertSelectionAcrossHistorySnapshot(changesRevision: false)
    }

    func testForcedHistorySelectionWaitsForTheNewRevisionSnapshot() throws {
        try assertSelectionAcrossHistorySnapshot(changesRevision: true)
    }

    func testHistorySelectionUpdatePreservesBrowsingOrSelectsTheRequestedRevision() {
        let coordinator = PBHistoryStateCoordinator()
        let snapshot = NSObject()
        let cases: [(Bool, Bool, HistorySelectionUpdate)] = [
            (false, true, .preserve),
            (false, false, .selectRevision),
            (true, true, .selectRevision),
            (true, false, .selectRevision),
        ]
        for (forced, hasSelection, expected) in cases {
            for isUpdating in [false, true] {
                XCTAssertEqual(coordinator.selectionUpdate(forceSelection: forced, hasSelection: hasSelection,
                                                           isUpdating: isUpdating, snapshot: snapshot, hasCommits: true), expected)
            }
        }
    }

    func testForcedHistorySelectionUsesTheFirstNewNonemptySnapshotAndFinishesEmptyLoads() {
        let coordinator = PBHistoryStateCoordinator()
        let old = NSObject()
        let replacement = NSObject()
        coordinator.beginRevisionSelection(snapshot: old, isUpdating: true)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: true, hasSelection: true,
                                                   isUpdating: true, snapshot: old, hasCommits: true), .waitForSnapshot)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: true, hasSelection: true,
                                                   isUpdating: true, snapshot: replacement, hasCommits: false), .waitForSnapshot)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: true, hasSelection: true,
                                                   isUpdating: true, snapshot: replacement, hasCommits: true), .selectRevision)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: false, hasSelection: true,
                                                   isUpdating: true, snapshot: replacement, hasCommits: true), .preserve)

        coordinator.beginRevisionSelection(snapshot: nil, isUpdating: true)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: true, hasSelection: false,
                                                   isUpdating: true, snapshot: nil, hasCommits: false), .waitForSnapshot)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: true, hasSelection: false,
                                                   isUpdating: false, snapshot: nil, hasCommits: false), .selectRevision)

        coordinator.beginRevisionSelection(snapshot: old, isUpdating: false)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: true, hasSelection: true,
                                                   isUpdating: true, snapshot: old, hasCommits: true), .selectRevision)
        coordinator.beginRevisionSelection(snapshot: old, isUpdating: true)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: false, hasSelection: true,
                                                   isUpdating: true, snapshot: old, hasCommits: true), .preserve)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: true, hasSelection: true,
                                                   isUpdating: true, snapshot: old, hasCommits: true), .selectRevision)
    }

    func testPendingHistorySelectionDoesNotRetainItsPreviousSnapshot() {
        let coordinator = PBHistoryStateCoordinator()
        weak var previous: NSObject?
        autoreleasepool {
            let snapshot = NSObject()
            previous = snapshot
            coordinator.beginRevisionSelection(snapshot: snapshot, isUpdating: true)
        }
        XCTAssertNil(previous)
        XCTAssertEqual(coordinator.selectionUpdate(forceSelection: true, hasSelection: false,
                                                   isUpdating: true, snapshot: NSObject(), hasCommits: true), .selectRevision)
    }

    private func assertSelectionAcrossHistorySnapshot(changesRevision: Bool) throws {
        let historyList = try XCTUnwrap(repository.revisionList)
        XCTAssertTrue(waitForCondition(timeout: 20) { !historyList.isUpdating })
        let commits = loadedCommits()
        let latest = try XCTUnwrap(commits.first)
        let previous = try XCTUnwrap(commits.dropFirst().first)
        historyList.commits = [previous]
        historyController.commitController.rearrangeObjects()
        historyController.selectCommit(previous.oid)
        XCTAssertEqual(historyController.selectedCommits.first?.sha, previous.sha)
        XCTAssertEqual((historyController.commitController.arrangedObjects as? [PBGitCommit])?.map(\.sha), [previous.sha])
        defer {
            // Let any real load requested by currentBranch finish before teardown.
            XCTAssertTrue(waitForCondition(timeout: 20) {
                let parser = historyList.value(forKey: "currentRevList") as? NSObject
                let queue = historyList.value(forKey: "graphQueue") as? OperationQueue
                return parser?.value(forKey: "parsing") as? Bool != true && (queue?.operationCount ?? 0) == 0
            })
            historyList.isUpdating = false
        }

        historyList.isUpdating = true
        if changesRevision {
            repository.currentBranch = PBGitRevSpecifier(parameters: [latest.sha + "^{commit}"])
            // A load-start notification may arrive after the new revision's KVO.
            // Main-actor delivery is held here while the old snapshot is mounted.
            historyList.willChangeValue(forKey: "isUpdating")
            historyList.didChangeValue(forKey: "isUpdating")
        }
        historyList.commits = [latest, previous]
        historyController.commitController.rearrangeObjects()
        XCTAssertEqual(
            historyController.selectedCommits.first?.sha,
            changesRevision ? latest.sha : previous.sha,
            "The first replacement snapshot may select the requested tip before the full history load finishes"
        )
        historyList.isUpdating = false
        XCTAssertEqual(
            historyController.selectedCommits.first?.sha,
            changesRevision ? latest.sha : previous.sha,
            "Ordinary refresh preserves selection; explicit revision changes select the new snapshot's tip"
        )
    }

    func testHistoryFirstCommitAndScrollBoundaries() {
        let commits = loadedCommits()
        let workingState = PBUncommittedChanges(repository: repository)
        historyController.commitController.content = [workingState]
        historyController.commitController.rearrangeObjects()
        XCTAssertNil(historyController.value(forKey: "firstCommit"))

        historyController.commitController.content = [workingState] + Array(commits.prefix(3))
        historyController.commitController.sortDescriptors = []
        historyController.commitController.rearrangeObjects()
        XCTAssertTrue(historyController.value(forKey: "firstCommit") as AnyObject === commits[0])
        historyController.commitController.setSelectedObjects([commits[2]])

        let selector = NSSelectorFromString("scrollSelectionToTopOfViewFrom:")
        typealias ScrollImplementation = @convention(c) (AnyObject, Selector, Int) -> Void
        // swift6-safety-justification: This private Objective-C test seam has the declared id/SEL/NSInteger ABI.
        let scroll = unsafeBitCast(
            historyController.method(for: selector),
            to: ScrollImplementation.self
        )
        scroll(historyController, selector, NSNotFound)
        scroll(historyController, selector, 0)
    }

    func testCommitListAdjustScrollUsesDeterministicRowGeometry() throws {
        let commitListClass = try XCTUnwrap(NSClassFromString("GitX.PBCommitList") as? NSTableView.Type)
        let commitList = commitListClass.init(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let dataSource = CommitListDataSource(rowCount: 5)
        commitList.dataSource = dataSource
        commitList.rowHeight = 20
        commitList.intercellSpacing = .zero
        commitList.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SubjectColumn")))
        commitList.reloadData()
        commitList.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)

        let selectedRect = commitList.rect(ofRow: 2)
        XCTAssertGreaterThan(selectedRect.origin.y, 0)
        let lowerProposedRect = NSRect(
            x: 0,
            y: selectedRect.origin.y - 1,
            width: 300,
            height: 100
        )
        commitList.setValue(false, forKey: "useAdjustScroll")
        XCTAssertEqual(commitList.adjustScroll(lowerProposedRect), lowerProposedRect)

        commitList.setValue(true, forKey: "useAdjustScroll")
        let rowHeight = Int(commitList.rowHeight)
        let lowerRemainder = Int(lowerProposedRect.origin.y) % rowHeight
        let adjustedLowerRect = commitList.adjustScroll(lowerProposedRect)
        XCTAssertEqual(
            adjustedLowerRect.origin.y,
            lowerProposedRect.origin.y + CGFloat(rowHeight - lowerRemainder)
        )
        XCTAssertGreaterThan(adjustedLowerRect.origin.y, lowerProposedRect.origin.y)

        let upperProposedRect = NSRect(
            x: 0,
            y: selectedRect.origin.y + CGFloat(rowHeight) + 1,
            width: 300,
            height: 100
        )
        let upperRemainder = Int(upperProposedRect.origin.y) % rowHeight
        let adjustedUpperRect = commitList.adjustScroll(upperProposedRect)
        XCTAssertEqual(adjustedUpperRect.origin.y, upperProposedRect.origin.y - CGFloat(upperRemainder))
        XCTAssertLessThan(adjustedUpperRect.origin.y, upperProposedRect.origin.y)
    }

    func testCommitListUnmodifiedArrowKeysUseNativeRowNavigation() throws {
        let commitListClass = try XCTUnwrap(NSClassFromString("GitX.PBCommitList") as? NSTableView.Type)
        let frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        let commitList = commitListClass.init(frame: frame)
        let dataSource = CommitListDataSource(rowCount: 3)
        defer { withExtendedLifetime(dataSource) {} }
        commitList.dataSource = dataSource
        commitList.allowsMultipleSelection = false
        commitList.allowsEmptySelection = false
        commitList.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SubjectColumn")))
        commitList.reloadData()
        XCTAssertEqual(commitList.numberOfRows, 3)
        commitList.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertEqual(commitList.selectedRowIndexes, IndexSet(integer: 1))

        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = commitList
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(window.makeFirstResponder(commitList))

        for (characters, keyCode, expectedRow) in [("\u{F701}", UInt16(125), 2), ("\u{F700}", UInt16(126), 1)] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ))
            commitList.keyDown(with: event)
            XCTAssertEqual(commitList.selectedRow, expectedRow)
            XCTAssertEqual(commitList.selectedRowIndexes, IndexSet(integer: expectedRow))
        }
    }

    func testApplicationDelegateCoversActivationAndFileOpens() throws {
        // These app-delegate paths only run when the host application is
        // activated or receives file-open events, which never happens
        // deterministically in a headless suite; drive them directly.
        windowController.window?.orderOut(nil)
        _ = historyController.perform(
            NSSelectorFromString("applicationDidBecomeActive:"),
            with: NSNotification(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        )
        let delegate = try XCTUnwrap(NSApp.delegate as? NSObject)
        delegate.perform(
            NSSelectorFromString("applicationDidBecomeActive:"),
            with: NSNotification(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        )
        _ = delegate.perform(NSSelectorFromString("application:openFiles:"), with: NSApp, with: [fixture.path])
        pumpRunLoop(for: 1.0)
        for window in NSApp.windows
            where window.windowController is PBGitWindowController && window !== windowController.window
        {
            window.close()
        }
        for window in NSApp.windows where window.title.contains("Welcome") {
            window.close()
        }
    }

    func testCommitMessageTransformerAppliesRulesAndSurfacesRuleErrors() throws {
        try fixture.git(["config", "--local", "gitx.commitMessageReplacementRules", #"JIRA-(\d+) => ISSUE $1"#])
        var transformer = PBCommitMessageTransformer(repository: repository)
        XCTAssertEqual(try transformer.transformMessage("Fix JIRA-42 properly"), "Fix ISSUE 42 properly")

        try fixture.git(["config", "--local", "gitx.commitMessageReplacementRules", "rule-without-separator"])
        transformer = PBCommitMessageTransformer(repository: repository)
        XCTAssertThrowsError(try transformer.transformMessage("anything")) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("1"),
                "the missing-separator error names the offending line: \(error.localizedDescription)"
            )
        }

        try fixture.git(["config", "--local", "gitx.commitMessageReplacementRules", "([ => broken"])
        transformer = PBCommitMessageTransformer(repository: repository)
        XCTAssertThrowsError(try transformer.transformMessage("anything")) { error in
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }

        try fixture.git(["config", "--local", "--unset", "gitx.commitMessageReplacementRules"])
    }

    func testPushChoicesSurviveActiveRemoteRefreshFailureAndExplicitRetryChoice() async throws {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: "PBRepositoryUISettings")
        defer {
            if let original {
                defaults.set(original, forKey: "PBRepositoryUISettings")
            } else {
                defaults.removeObject(forKey: "PBRepositoryUISettings")
            }
        }
        let retainedHooksPath = fixture.path + ".retained hooks\nliteral "
        try fixture.git(["config", "core.hooksPath", retainedHooksPath])
        for choice in [true, false] {
            try await verifyPushChoiceDuringFailedSubmission(choice)
            XCTAssertEqual(try fixture.git(["config", "--null", "--get", "core.hooksPath"]), retainedHooksPath + "\0")
        }
    }

    func testFixtureOwnsAuxiliaryDirectoriesThroughNormalAndThrowingScopes() throws {
        enum FixtureFailure: Error { case expected }
        var owner: GitFixture? = try GitFixture()
        let normal = try XCTUnwrap(owner).makeAuxiliaryDirectory(suffix: "normal")
        XCTAssertFalse(try normal.path.hasPrefix(XCTUnwrap(owner).path + "/"))
        try XCTUnwrap(owner).removeAuxiliaryDirectory(normal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: normal.path))
        var retained: URL?
        do {
            retained = try XCTUnwrap(owner).makeAuxiliaryDirectory(suffix: "throwing")
            throw FixtureFailure.expected
        } catch FixtureFailure.expected {
            XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(retained).path))
        }
        weak let releasedOwner = owner
        owner = nil
        XCTAssertNil(releasedOwner)
        XCTAssertFalse(try FileManager.default.fileExists(atPath: XCTUnwrap(retained).path))
    }

    private func verifyPushChoiceDuringFailedSubmission(_ choice: Bool) async throws {
        let settings = PBRepositoryUISettings(repository: repository)
        settings.pushAfterCommit = !choice
        let committedPath = "push-recovery-\(choice).txt"
        try fixture.write("push recovery\n", to: committedPath)
        try fixture.git(["add", "--all"])
        let pane = try await openStagingPaneAwaitingSnapshot()
        let push = try XCTUnwrap(descendant(identifier: "PushAfterCommit", in: pane.view) as? NSButton)
        push.state = choice ? .on : .off

        // Hook controls are not user changes. Keep them outside the watched
        // checkout so the following choice cannot stage or render them.
        let hookDirectory = try fixture.makeAuxiliaryDirectory(suffix: "recovery-hooks-\(choice)")
        // Remove only Git's delimiter; whitespace belongs to the path.
        let originalHooksPath = (try? fixture.git(["config", "--null", "--get", "core.hooksPath"]))
            .map { String($0.dropLast()) }
        defer {
            if let originalHooksPath {
                _ = try? fixture.git(["config", "core.hooksPath", originalHooksPath])
            } else {
                _ = try? fixture.git(["config", "--unset", "core.hooksPath"])
            }
            try? fixture.removeAuxiliaryDirectory(hookDirectory)
        }
        let gate = hookDirectory.appendingPathComponent("release")
        let ready = hookDirectory.appendingPathComponent("ready")
        XCTAssertEqual(gate.path.withCString { Darwin.mkfifo($0, 0o600) }, 0)
        let hook = hookDirectory.appendingPathComponent("pre-commit")
        try """
        #!/bin/sh
        printf ready > '\(ready.path)'
        IFS= read -r release < '\(gate.path)'
        exit 1

        """.write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try fixture.git(["config", "core.hooksPath", hookDirectory.path])
        pane.commitMessageView.string = "Preserve exact push choice"
        let failed = expectation(forNotification: NSNotification.Name(PBGitIndexCommitHookFailed), object: repository.index)
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        await waitForPublishedState(timeout: 10) { FileManager.default.fileExists(atPath: ready.path) }
        var writer: Int32 = -1
        await waitForPublishedState(timeout: 10) {
            if writer >= 0 {
                return true
            }
            writer = gate.path.withCString { Darwin.open($0, O_WRONLY | O_NONBLOCK) }
            return writer >= 0
        }
        guard writer >= 0 else { return }
        var released = false
        func releaseHook() {
            guard !released else { return }
            released = true
            let bytes = Array("release\n".utf8)
            _ = bytes.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, $0.count) }
            Darwin.close(writer)
        }
        defer { releaseHook() }

        pane.perform(NSSelectorFromString("reloadPushRemotes"))
        try fixture.git(["remote", "remove", "origin"])
        pane.perform(NSSelectorFromString("reloadPushRemotes"))
        XCTAssertFalse(push.isEnabled)
        try fixture.git(["remote", "add", "origin", fixture.remotePath])
        pane.perform(NSSelectorFromString("reloadPushRemotes"))
        XCTAssertEqual(push.state, choice ? .on : .off, "Remote availability must not replace the submitted choice")
        releaseHook()
        await fulfillment(of: [failed], timeout: 10)
        XCTAssertEqual(push.state, choice ? .on : .off)
        XCTAssertEqual(settings.pushAfterCommit, !choice, "Failed commits do not persist a preference")

        XCTAssertFalse(push.isEnabled, "The captured submission stays disabled until the hook decision")
        pane.perform(NSSelectorFromString("reloadPushRemotes"))
        XCTAssertEqual(push.state, choice ? .on : .off)
        let completed = expectation(forNotification: NSNotification.Name(PBGitIndexFinishedCommit), object: repository.index)
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        let pushesBefore = stub.performedPushes
        let beforeRetry = repository.index.snapshotRevision
        try XCTUnwrap(stub.hookFailureRetryHandlers.last)()
        await fulfillment(of: [completed], timeout: 15)
        await waitForIndexPublication(after: beforeRetry)
        XCTAssertEqual(settings.pushAfterCommit, choice)
        XCTAssertEqual(stub.performedPushes, pushesBefore + (choice ? 1 : 0))
        XCTAssertEqual(try fixture.git(["diff-tree", "--no-commit-id", "--name-only", "-r", "-z", "HEAD"]), committedPath + "\0")
        XCTAssertEqual(try fixture.git(["status", "--porcelain", "-z"]), "", "Hook controls must not become repository changes")
        await refreshIndexAwaitingSnapshot()
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Staging-Push-Choice-Recovery")
    }

    func testRepositoryUISettingsPersistCommitAndSidebarChoices() {
        let defaultsKey = "PBRepositoryUISettings"
        let defaults = UserDefaults.standard
        let originalSettings = defaults.object(forKey: defaultsKey)
        defer {
            if let originalSettings {
                defaults.set(originalSettings, forKey: defaultsKey)
            } else {
                defaults.removeObject(forKey: defaultsKey)
            }
        }

        let settings = PBRepositoryUISettings(repository: repository)
        settings.pushAfterCommit = true
        settings.hideContainedBranches = true
        settings.historyRepositoryFactsInspectorVisible = true
        settings.sidebarVisibility = ["Stage": false]
        let reloaded = PBRepositoryUISettings(repository: repository)
        XCTAssertTrue(reloaded.pushAfterCommit)
        XCTAssertTrue(reloaded.hideContainedBranches)
        XCTAssertTrue(reloaded.historyRepositoryFactsInspectorVisible)
        XCTAssertFalse(reloaded.isSidebarGroupVisible("Stage"))
        XCTAssertTrue(reloaded.isSidebarGroupVisible("Remotes"))
    }

    @discardableResult
    private func openStagingPaneAwaitingSnapshot() async throws -> PBStagingViewController {
        historyController.selectedCommitDetailsIndex = 0
        await refreshIndexAwaitingSnapshot()
        historyController.updateUncommittedChanges()
        await waitForPublishedState(timeout: 5) {
            self.historyController.commitController.value(forKey: "pinnedObject") is PBUncommittedChanges
        }
        let workingState = try XCTUnwrap(historyController.commitController.value(forKey: "pinnedObject") as? PBUncommittedChanges)
        historyController.commitController.setSelectedObjects([workingState])
        historyController.updateKeys()
        await waitForPublishedState(timeout: 5) {
            self.historyController.value(forKey: "stagingViewController") is PBStagingViewController
        }
        return try XCTUnwrap(historyController.value(forKey: "stagingViewController") as? PBStagingViewController)
    }

    private func refreshIndexAwaitingSnapshot(until expected: (@MainActor () -> Bool)? = nil) async {
        let index = repository.index
        await waitForIndexPublication()
        let revision = index.snapshotRevision
        index.refresh()
        await waitForIndexPublication(after: revision, until: expected)
    }

    @MainActor private final class IndexPublicationWaitState {
        var active = true
        var fulfilled = false
    }

    private func waitForIndexPublication(after minimumRevision: UInt? = nil,
                                         until expected: (@MainActor () -> Bool)? = nil,
                                         timeout: TimeInterval = 10,
                                         file: StaticString = #filePath, line: UInt = #line) async
    {
        let index = repository.index
        let writer = HistoryIndexWriterObservation(repository: repository)
        let state = IndexPublicationWaitState()
        let published = expectation(description: "Index publication and reconciliation finish with no queued writer")
        let check: @MainActor @Sendable () -> Void = {
            guard state.active, !state.fulfilled,
                  minimumRevision.map({ index.snapshotRevision > $0 }) ?? true,
                  !index.mutationReconciliationPending, !index.submissionActive, !writer.isWriterBusy,
                  expected?() ?? true else { return }
            state.fulfilled = true
            published.fulfill()
        }
        // Observe the operation's real publication and admission state. Queue
        // checks after KVO setters finish rather than polling AppKit's run loop.
        let changed: @Sendable () -> Void = { DispatchQueue.main.async { check() } }
        let observations = [
            index.observe(\.snapshotRevision, options: []) { _, _ in changed() },
            index.observe(\.mutationReconciliationPending, options: []) { _, _ in changed() },
            index.observe(\.submissionActive, options: []) { _, _ in changed() },
        ]
        writer.observe { changed() }
        defer {
            state.active = false
            observations.forEach { $0.invalidate() }
            writer.close()
        }
        check()
        await fulfillment(of: [published], timeout: timeout)
        XCTAssertTrue(state.fulfilled,
                      "revision=\(index.snapshotRevision), expectedAfter=\(String(describing: minimumRevision)), reconciliation=\(index.mutationReconciliationPending), submission=\(index.submissionActive), writer=\(writer.isWriterBusy)",
                      file: file, line: line)
    }

    private func waitForPublishedState(timeout: TimeInterval, _ condition: @escaping @MainActor () -> Bool) async {
        let predicate = NSPredicate { _, _ in
            if Thread.isMainThread {
                // swift6-safety-justification: The main-thread check proves execution is on AppKit's main actor.
                return MainActor.assumeIsolated { condition() }
            }
            return DispatchQueue.main.sync { condition() }
        }
        let published = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        await fulfillment(of: [published], timeout: timeout)
    }

    @discardableResult
    private func openStagingPane() throws -> PBStagingViewController {
        historyController.selectedCommitDetailsIndex = 0
        refreshIndex()
        historyController.updateUncommittedChanges()
        XCTAssertTrue(
            waitForCondition {
                self.historyController.commitController.value(forKey: "pinnedObject") is PBUncommittedChanges
            },
            "the refreshed index publishes the uncommitted working state"
        )
        let workingState = try XCTUnwrap(
            historyController.commitController.value(forKey: "pinnedObject") as? PBUncommittedChanges
        )
        historyController.commitController.setSelectedObjects([workingState])
        historyController.updateKeys()
        pumpRunLoop()
        return try XCTUnwrap(
            historyController.value(forKey: "stagingViewController") as? PBStagingViewController
        )
    }

    private func indexIsQuiescent(_ index: PBGitIndex) -> Bool {
        guard !index.mutationReconciliationPending, !index.submissionActive else { return false }
        return !IndexRepositoryCommandRunner(repository: repository).isWriterBusy
    }

    private func waitForIndexUpdate(during block: () throws -> Void) rethrows {
        guard waitForCondition(timeout: 20, { self.indexIsQuiescent(self.repository.index) }) else {
            XCTFail("Index actions wait for reconciliation and all queued writers")
            return
        }
        let updated = expectation(forNotification: NSNotification.Name(PBGitIndexIndexUpdated), object: repository.index)
        try block()
        wait(for: [updated], timeout: 20)
        XCTAssertTrue(waitForCondition(timeout: 20) { self.indexIsQuiescent(self.repository.index) })
        pumpRunLoop()
    }

    private func selectUnstagedFile(_ path: String, in pane: PBStagingViewController) throws {
        let files = try XCTUnwrap(
            pane.fileListController.unstagedFilesController.arrangedObjects as? [PBChangedFile]
        )
        let file = try XCTUnwrap(files.first { $0.path == path })
        pane.fileListController.unstagedFilesController.setSelectedObjects([file])
        XCTAssertTrue(waitForCondition {
            pane.diffPaneController.contentView.textView.string.contains(path)
        })
    }

    private func selectDiffFile(_ file: PBChangedFile, staged: Bool, in pane: PBStagingViewController) throws {
        let lists = pane.fileListController
        let selected = staged ? lists.stagedFilesController : lists.unstagedFilesController
        let other = staged ? lists.unstagedFilesController : lists.stagedFilesController
        let arranged = try XCTUnwrap(selected.arrangedObjects as? [PBChangedFile])
        let selectedFile = try XCTUnwrap(arranged.first { $0.rawPath == file.rawPath })
        other.setSelectedObjects([])
        XCTAssertTrue(selected.setSelectedObjects([selectedFile]))
    }

    private func activateNativeDiffAction(_ title: String, in pane: PBStagingViewController) throws {
        let contentView = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition {
            contentView.textView.string.contains(title)
        })
        let range = (contentView.textView.string as NSString).range(of: title)
        XCTAssertNotEqual(range.location, NSNotFound)
        let link = try XCTUnwrap(
            contentView.textView.textStorage?.attribute(.link, at: range.location, effectiveRange: nil)
        )
        XCTAssertTrue(contentView.textView(contentView.textView, clickedOnLink: link, at: UInt(range.location)))
    }

    private func waitForFreshDiffAuthority(in pane: PBStagingViewController, containing text: String) {
        let native = pane.diffPaneController.contentView
        pane.diffPaneController.rerenderCurrentRequests()
        XCTAssertTrue(waitForCondition {
            guard native.textView.string.contains(text),
                  let sections = native.value(forKey: "currentDiffSections") as? [[String: Any]],
                  let current = sections.first?[PBNativeSectionActionContextKey] as? NSDictionary,
                  let payloads = native.value(forKey: "linkPayloads") as? [String: [String: Any]] else { return false }
            return payloads.values.contains { ($0["actionContext"] as? NSDictionary) == current }
        })
    }

    func testHunkDiscardAndCancellationPreserveCurrentConfirmationBehavior() throws {
        let original = try fixture.git(["show", "HEAD:nested/tracked.txt"])
        try fixture.write("initial discard fixture\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        for confirm in [true, false] {
            let changed = "discard characterization \(confirm)\n"
            try fixture.write(changed, to: "nested/tracked.txt")
            waitForIndexUpdate { repository.index.refresh() }
            try selectUnstagedFile("nested/tracked.txt", in: pane)
            waitForFreshDiffAuthority(in: pane, containing: "+" + changed.trimmingCharacters(in: .newlines))
            try activateNativeDiffAction("Discard hunk", in: pane)
            let window = try XCTUnwrap(windowController.window)
            let sheet = try XCTUnwrap(window.attachedSheet)
            window.endSheet(sheet, returnCode: confirm ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            if confirm {
                XCTAssertTrue(waitForCondition {
                    (try? String(contentsOf: URL(fileURLWithPath: self.fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8)) == original && !self.repository.index.mutationReconciliationPending
                })
            } else {
                pumpRunLoop()
                XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8), changed)
                XCTAssertFalse(repository.index.mutationReconciliationPending)
            }
        }
    }

    func testWorkingTreeFoldersRemainAvailableToOpeningAndQuickLook() throws {
        let previous = PBApplicationSettings.changedFilesOnly
        PBApplicationSettings.changedFilesOnly = false
        defer { PBApplicationSettings.changedFilesOnly = previous }
        let root = PBWorkingTree.root(for: repository)
        let folder = try XCTUnwrap(XCTUnwrap(root.children as? [PBGitTree]).first { $0.path == "nested" })
        XCTAssertFalse(folder.leaf)
        let expected = try XCTUnwrap(repository.workingDirectoryURL()).appendingPathComponent("nested").path
        XCTAssertEqual(folder.tmpFileNameForContents(), expected)
        let state = PBUncommittedChanges(repository: repository)
        historyController.commitController.content = [state]
        historyController.commitController.setSelectedObjects([state])
        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        historyController.gitTree = root
        let node = try XCTUnwrap(waitForTreeNode(fullPath: "nested"))
        historyController.treeController.setSelectionIndexPath(node.indexPath)
        XCTAssertEqual(historyController.previewPanel(nil, previewItemAt: 0)?.previewItemURL?.path, expected)
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "History-Working-Folder-Preview")
        try FileManager.default.removeItem(atPath: expected)
        XCTAssertNil(historyController.previewPanel(nil, previewItemAt: 0))
        historyController.openSelectedFile(self)
    }

    func testAutomaticTreeFallbackPreservesRememberedFileUntilUserSelectsAnother() throws {
        let previous = PBApplicationSettings.changedFilesOnly
        PBApplicationSettings.changedFilesOnly = false
        defer { PBApplicationSettings.changedFilesOnly = previous }
        let original = try XCTUnwrap(repository.headCommit())
        historyController.commitController.setSelectedObjects([original])
        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        let selected = try XCTUnwrap(waitForTreeNode(fullPath: "nested/tracked.txt"))
        historyController.treeController.setSelectionIndexPath(selected.indexPath)
        historyController.saveFileBrowserSelection()
        try fixture.git(["rm", "nested/tracked.txt"])
        try fixture.git(["commit", "-m", "temporarily absent"])
        let absentSHA = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
        historyController.refresh(self)
        XCTAssertTrue(waitForCondition { self.repository.revisionList?.commits.contains { ($0 as? PBGitCommit)?.sha == absentSHA } == true })
        let absent = try XCTUnwrap(loadedCommits().first { $0.sha == absentSHA })
        XCTAssertNotEqual(absent.sha, original.sha)
        historyController.commitController.content = [original, absent]
        historyController.commitController.setSelectedObjects([absent])
        historyController.updateKeys()
        XCTAssertFalse(try flattenedTree(XCTUnwrap(historyController.gitTree)).contains { $0.fullPath == "nested/tracked.txt" })
        historyController.commitController.setSelectedObjects([original])
        historyController.updateKeys()
        XCTAssertEqual((historyController.treeController.selectedObjects.first as? PBGitTree)?.fullPath, "nested/tracked.txt")
        let other = try XCTUnwrap(waitForTreeNode(fullPath: "FlowSample.swift"))
        historyController.treeController.setSelectionIndexPath(other.indexPath)
        let deliberatelySelected = (other.representedObject as? PBGitTree)?.fullPath
        historyController.commitController.setSelectedObjects([absent])
        historyController.updateKeys()
        historyController.commitController.setSelectedObjects([original])
        historyController.updateKeys()
        XCTAssertEqual((historyController.treeController.selectedObjects.first as? PBGitTree)?.fullPath, deliberatelySelected)
    }

    func testWorkingStateChangedTreeDeduplicatesTrackedDeletionAndUntrackedCopy() throws {
        let previous = PBApplicationSettings.changedFilesOnly
        defer { PBApplicationSettings.changedFilesOnly = previous }
        try fixture.git(["rm", "--cached", "nested/tracked.txt"])
        refreshIndex()
        PBApplicationSettings.changedFilesOnly = true
        let state = PBUncommittedChanges(repository: repository)
        let presentation = PBHistoryTreePresentation(repository: repository)
        let root = presentation.tree(for: state)
        let nodes = try XCTUnwrap(root.children as? [PBGitTree]).filter { $0.fullPath == "nested/tracked.txt" }
        XCTAssertEqual(nodes.count, 1)
        let node = try XCTUnwrap(nodes.first)
        XCTAssertEqual(presentation.displayTitle(for: node), "D  nested/tracked.txt")
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.rawPath == Data("nested/tracked.txt".utf8) })
        XCTAssertTrue(file.hasStagedChanges)
        XCTAssertTrue(file.hasUnstagedChanges)
        historyController.commitController.content = [state]
        historyController.commitController.setSelectedObjects([state])
        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "History-Deduplicated-Deletion-And-Untracked-Copy")
    }

    func testWorkingStateTreeAndDiffUseRawIdentityAcrossDisplayCollisionsAndDetachedParents() throws {
        let oldChangedFilesOnly = PBApplicationSettings.changedFilesOnly
        defer { PBApplicationSettings.changedFilesOnly = oldChangedFilesOnly }
        let label = "raw/nested/collision\\xFF.txt"
        try fixture.write("literal sentinel\n", to: label)
        _ = try openStagingPane()
        let index = repository.index
        let before = index.indexChanges
        let invalidBytes = Data(Array("raw/nested/collision".utf8) + [0xFF] + Array(".txt".utf8))
        let invalid = PBChangedFile(path: label, rawPath: invalidBytes)
        invalid.status = .DELETED
        invalid.hasStagedChanges = true
        invalid.hasUnstagedChanges = true
        invalid.worktreeStatus = .NEW
        index.willChangeValue(forKey: "indexChanges")
        index.setValue(NSMutableArray(array: [invalid] + before), forKey: "files")
        index.didChangeValue(forKey: "indexChanges")
        defer {
            index.willChangeValue(forKey: "indexChanges")
            index.setValue(NSMutableArray(array: before), forKey: "files")
            index.didChangeValue(forKey: "indexChanges")
        }
        func leaves(_ tree: PBGitTree) throws -> [PBWorkingTree] {
            try XCTUnwrap(tree.children as? [PBGitTree]).flatMap { child in
                child.leaf ? (child as? PBWorkingTree).map { [$0] } ?? [] : try leaves(child)
            }
        }
        var root: PBWorkingTree? = PBWorkingTree.root(for: repository)
        let leaf = try XCTUnwrap(leaves(XCTUnwrap(root)).first { $0.fullPath == label })
        XCTAssertEqual(leaf.rawPath, Data(label.utf8))
        root = nil
        XCTAssertEqual(leaf.fullPath, label, "A selected leaf retains its complete raw identity after weak parents disappear")
        XCTAssertEqual(leaf.textContents(), "literal sentinel\n")
        PBApplicationSettings.changedFilesOnly = true
        historyController.updateUncommittedChanges()
        let state = try XCTUnwrap(historyController.commitController.value(forKey: "pinnedObject") as? PBUncommittedChanges)
        let flat = PBHistoryTreePresentation(repository: repository).tree(for: state)
        let presented = try XCTUnwrap(XCTUnwrap(flat.children as? [PBGitTree]).first { $0.fullPath == label } as? PBWorkingTree)
        XCTAssertEqual(presented.rawPath, Data(label.utf8))
        historyController.commitController.setSelectedObjects([state])
        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        let selected = try XCTUnwrap(waitForTreeNode(fullPath: label))
        historyController.treeController.setSelectionIndexPath(selected.indexPath)
        let fileView = try XCTUnwrap(historyController.value(forKey: "fileView") as? NSObject)
        let mode = try XCTUnwrap(fileView.value(forKey: "modeControl") as? NSSegmentedControl)
        let nativeView = try XCTUnwrap(fileView.value(forKey: "nativeView") as? PBNativeContentView)
        mode.selectedSegment = 3
        fileView.perform(NSSelectorFromString("showFile"))
        XCTAssertTrue(waitForCondition { nativeView.textView.string.contains("+literal sentinel") })
        XCTAssertFalse(nativeView.textView.string.contains("Staged —"), "A display collision must not select the raw file's staged side")
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Working-State-Raw-Identity")
    }

    func testNulDelimitedMutationsPreserveNewlineFilenameAndDiscardPartiallyStagedAddition() async throws {
        let path = "newline\nname.txt"
        try fixture.write("indexed portion\n", to: path)
        _ = try await openStagingPaneAwaitingSnapshot()
        let index = repository.index
        let added = try XCTUnwrap(index.indexChanges.first { $0.rawPath == Data(path.utf8) })
        let staged = expectation(description: "The selected newline path finishes staging")
        let beforeStage = index.snapshotRevision
        XCTAssertTrue(index.stageFiles([added], completion: { success, error in
            XCTAssertTrue(success)
            XCTAssertNil(error)
            staged.fulfill()
        }))
        await fulfillment(of: [staged], timeout: 20)
        await waitForIndexPublication(after: beforeStage, until: {
            index.indexChanges.contains { $0.rawPath == Data(path.utf8) && $0.stagedStatus == .NEW && !$0.hasUnstagedChanges }
        }, timeout: 20)
        try fixture.write("worktree portion\n", to: path)
        await refreshIndexAwaitingSnapshot(until: {
            index.indexChanges.contains { $0.rawPath == Data(path.utf8) && $0.stagedStatus == .NEW && $0.worktreeStatus == .MODIFIED }
        })
        let partial = try XCTUnwrap(index.indexChanges.first { $0.rawPath == Data(path.utf8) })
        XCTAssertEqual(partial.stagedStatus, .NEW)
        XCTAssertEqual(partial.worktreeStatus, .MODIFIED)
        let discarded = expectation(description: "The selected newline path finishes discarding")
        let beforeDiscard = index.snapshotRevision
        XCTAssertTrue(index.discardChanges(for: [partial], completion: { success, error in
            XCTAssertTrue(success)
            XCTAssertNil(error)
            discarded.fulfill()
        }))
        await fulfillment(of: [discarded], timeout: 20)
        await waitForIndexPublication(after: beforeDiscard, until: {
            index.indexChanges.contains { $0.rawPath == Data(path.utf8) && $0.hasStagedChanges && !$0.hasUnstagedChanges }
        }, timeout: 20)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(path), encoding: .utf8),
                       "indexed portion\n")
        let reconciled = try XCTUnwrap(index.indexChanges.first { $0.rawPath == Data(path.utf8) })
        XCTAssertTrue(reconciled.hasStagedChanges)
        XCTAssertFalse(reconciled.hasUnstagedChanges)
    }

    func testWorkingTreeBlameAndHistoryPreserveOrdinaryPathsWithOlderGit() throws {
        let specialPath = "legacy*.txt"
        try fixture.write("tracked wildcard\n", to: specialPath)
        try fixture.git(["--literal-pathspecs", "add", "--", specialPath])
        try fixture.git(["commit", "--quiet", "-m", "tracked wildcard filename"])
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let wrapper = testArtifactDirectory.appendingPathComponent("git-without-literal-pathspecs")
        let script = """
        #!/bin/sh
        reset=0
        help=0
        for argument in "$@"; do
            case "$argument" in
                --literal-pathspecs)
                    echo "unknown option: --literal-pathspecs" >&2
                    exit 129 ;;
                reset) reset=1 ;;
                -h) help=1 ;;
            esac
        done
        if [ "$reset" = 1 ] && [ "$help" = 1 ]; then
            echo "usage: git reset [--quiet] [<commit>] [--] [<paths>...]" >&2
            exit 129
        fi
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))

        let root = PBWorkingTree.root(for: repository)
        let folder = try XCTUnwrap(XCTUnwrap(root.children as? [PBGitTree]).first { $0.path == "nested" })
        let tracked = try XCTUnwrap(XCTUnwrap(folder.children as? [PBGitTree]).first { $0.path == "tracked.txt" } as? PBWorkingTree)
        let expectedCommit = try fixture.git(["log", "-1", "--pretty=format:%H", "--", "nested/tracked.txt"])

        XCTAssertTrue(tracked.blame().contains("author GitX Tests"), "Ordinary tracked filenames retain real blame on older Git")
        XCTAssertFalse(tracked.blame().contains("author Not Committed Yet"))
        XCTAssertTrue(tracked.log("%H").contains(expectedCommit), "Ordinary tracked filenames retain history on older Git")
        let special = try XCTUnwrap(XCTUnwrap(root.children as? [PBGitTree]).first { $0.path == specialPath } as? PBWorkingTree)
        XCTAssertTrue(special.blame().isEmpty, "An unsupported tracked filename must not be mislabelled as uncommitted")
        XCTAssertTrue(special.log("%H").isEmpty, "An unsupported pathspec must not match other filenames")
    }

    func testWorkingTreeBlameAndHistoryUseLiteralWildcardIdentityWithModernGit() throws {
        let path = "wild*.txt"
        try fixture.write("literal wildcard contents\n", to: path)
        try fixture.write("sibling contents\n", to: "wild-other.txt")
        try fixture.git(["--literal-pathspecs", "add", "--", path, "wild-other.txt"])
        try fixture.git(["commit", "--quiet", "-m", "literal wildcard and sibling"])
        let root = PBWorkingTree.root(for: repository)
        let file = try XCTUnwrap(XCTUnwrap(root.children as? [PBGitTree]).first { $0.path == path } as? PBWorkingTree)

        let blame = try XCTUnwrap(file.blame())
        XCTAssertTrue(blame.contains("\tliteral wildcard contents"))
        XCTAssertFalse(blame.contains("\tsibling contents"))
        XCTAssertTrue(file.log("%s").contains("literal wildcard and sibling"))
    }

    func testWorkingTreeAndStagingImageFallbackUseExplicitStageZeroForColonFilename() throws {
        try assertIndexFallback(path: "1:foo")
    }

    func testStagedImageAndMissingWorkingFileReadLiteralRangeName() throws {
        try fixture.write("range endpoint", to: "New")
        try fixture.git(["add", "--", "New"])
        try fixture.git(["branch", "png"])
        try assertIndexFallback(path: "New..png")
    }

    private func assertIndexFallback(path: String) throws {
        let contents = "literal index filename\n"
        try fixture.write(contents, to: path)
        try fixture.git(["add", "--", path])
        try FileManager.default.removeItem(at: URL(fileURLWithPath: fixture.path).appendingPathComponent(path))
        let pane = try openStagingPane()
        let root = PBWorkingTree.root(for: repository)
        let leaf = try XCTUnwrap(XCTUnwrap(root.children as? [PBGitTree]).first { $0.fullPath == path } as? PBWorkingTree)
        XCTAssertEqual(leaf.contents, "literal index filename", "The existing text API trims the terminal LF while preserving the literal index filename")
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.rawPath == Data(path.utf8) })
        try selectDiffFile(file, staged: true, in: pane)
        let view = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition { view.textView.string.contains("+literal index filename") })
        XCTAssertTrue(view.textView.string.contains("Staged — " + path))
        let delegate = try XCTUnwrap(view.delegate)
        let image = delegate.nativeContentView?(view, imageDataForPath: path, section: 0, imageSource: [:])
        XCTAssertEqual(image, Data(contents.utf8))
    }

    func testStagingAsksItsWindowToDownloadGitLFSContentAndChecksTheContextLines() throws {
        try fixture.write("working\n", to: "lfs-download-unstaged.txt")
        let pane = try openStagingPane()
        let context = NSMenuItem(title: "Context", action: NSSelectorFromString("changeContextLines:"), keyEquivalent: "")
        context.tag = Int(pane.diffPaneController.contextLines)
        XCTAssertTrue(pane.validate(context))
        XCTAssertEqual(context.state, .on)
        context.tag += 1
        XCTAssertTrue(pane.validate(context))
        XCTAssertEqual(context.state, .off)

        let window = try XCTUnwrap(windowController.window)
        let download = NSMenuItem(title: "Download LFS Content", action: NSSelectorFromString("downloadLFSContent:"), keyEquivalent: "")
        pane.perform(NSSelectorFromString("downloadLFSContent:"), with: download)
        let refusal = try XCTUnwrap(window.attachedSheet, "The window explains that nothing selected needs downloading")
        window.endSheet(refusal, returnCode: .alertFirstButtonReturn)
    }

    func testStagingImageCallbackShowsAGitLFSImageOnlyOnceItsObjectIsStored() throws {
        let missing = "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "c", count: 64))\nsize 2048\n"
        let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x2A])
        let oid = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        let objects = URL(fileURLWithPath: fixture.path)
            .appendingPathComponent(".git/lfs/objects/\(oid.prefix(2))/\(oid.dropFirst(2).prefix(2))", isDirectory: true)
        try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
        try image.write(to: objects.appendingPathComponent(oid))
        try fixture.write("*.png filter=lfs diff=lfs merge=lfs -text\n", to: ".gitattributes")
        try fixture.write(missing, to: "lfs-logo.png")
        try fixture.write("version https://git-lfs.github.com/spec/v1\noid sha256:\(oid)\nsize \(image.count)\n", to: "lfs-stored.png")
        try fixture.git(["add", "--", ".gitattributes", "lfs-logo.png", "lfs-stored.png"])
        let pane = try openStagingPane()
        let view = pane.diffPaneController.contentView

        let logo = try XCTUnwrap(repository.index.indexChanges.first { $0.path == "lfs-logo.png" })
        try selectDiffFile(logo, staged: true, in: pane)
        XCTAssertTrue(waitForCondition { view.textView.string.contains("+oid sha256:\(String(repeating: "c", count: 64))") })
        let delegate = try XCTUnwrap(view.delegate)
        XCTAssertNil(
            delegate.nativeContentView?(view, imageDataForPath: "lfs-logo.png", section: 0, imageSource: [:]),
            "Pointer text is not an image"
        )

        let stored = try XCTUnwrap(repository.index.indexChanges.first { $0.path == "lfs-stored.png" })
        try selectDiffFile(stored, staged: true, in: pane)
        XCTAssertTrue(waitForCondition { view.textView.string.contains("+oid sha256:\(oid)") })
        XCTAssertEqual(delegate.nativeContentView?(view, imageDataForPath: "lfs-stored.png", section: 0, imageSource: [:]), image)
    }

    func testBOMFilesystemActionsAddressTheExactSelectedFilename() throws {
        let names = ["notes.txt", "\u{FEFF}notes.txt", "\u{FEFF}"]
        for name in names {
            try fixture.write(name, to: name)
        }
        let pane = try openStagingPane()
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        let files = repository.index.indexChanges.filter { names.contains($0.path) }
        XCTAssertEqual(files.count, names.count)
        let physicalPath = try XCTUnwrap(fixture.path.withCString { realpath($0, nil) })
        defer { free(physicalPath) }
        let root = URL(fileURLWithPath: String(cString: physicalPath))
        for file in files {
            let expected = root.appendingPathComponent(file.path)
            let open = NSMenuItem()
            open.representedObject = PBStagingActionSelection(action: .open, files: [file])
            pane.perform(NSSelectorFromString("openFiles:"), with: open)
            XCTAssertEqual(stub.openedURLs.last, expected)
            let reveal = NSMenuItem()
            reveal.representedObject = PBStagingActionSelection(action: .reveal, files: [file])
            pane.perform(NSSelectorFromString("revealInFinder:"), with: reveal)
            XCTAssertEqual(stub.revealedURLs.last, expected)
            var targets: [URL] = []
            pane.trashItemHandler = { targets.append($0); return true }
            let trash = NSMenuItem()
            trash.representedObject = PBStagingActionSelection(action: .trash, files: [file])
            waitForIndexUpdate { pane.perform(NSSelectorFromString("moveToTrash:"), with: trash) }
            XCTAssertEqual(targets, [expected])
            XCTAssertTrue(FileManager.default.fileExists(atPath: expected.path))
        }
    }

    func testSelectedIgnoreFilenamesAreRootAnchoredLiteralsAndLineBreaksAreRejectedAtomically() throws {
        let names = ["*.literal", "question?️⃣.md", "[bracket]", "#hash", "!bang", "back\\slash", " trailing space ", "nested/leaf"]
        for name in names {
            try fixture.write("literal", to: name)
        }
        try fixture.write("sibling", to: "other.literal")
        try fixture.write("sibling", to: "other/nested/leaf")
        let pane = try openStagingPane()
        let files = repository.index.indexChanges.filter { names.contains($0.path) }
        XCTAssertEqual(files.count, names.count)
        let item = NSMenuItem()
        item.representedObject = PBStagingActionSelection(action: .ignore, files: files)
        waitForIndexUpdate { pane.perform(NSSelectorFromString("ignoreFiles:"), with: item) }
        for name in names {
            XCTAssertNoThrow(try fixture.git(["check-ignore", "--quiet", "--", name]), name)
        }
        XCTAssertThrowsError(try fixture.git(["check-ignore", "--quiet", "--", "other.literal"]))
        XCTAssertThrowsError(try fixture.git(["check-ignore", "--quiet", "--", "other/nested/leaf"]))
        let ignoreURL = URL(fileURLWithPath: fixture.path).appendingPathComponent(".gitignore")
        let before = try Data(contentsOf: ignoreURL)
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        for name in ["newline\nname", "return\rname"] {
            let rejected = NSMenuItem()
            rejected.representedObject = PBStagingActionSelection(action: .ignore, files: [PBChangedFile(path: "ordinary"), PBChangedFile(path: name)])
            let count = stub.shownErrors.count
            pane.perform(NSSelectorFromString("ignoreFiles:"), with: rejected)
            XCTAssertEqual(stub.shownErrors.count, count + 1)
            XCTAssertEqual(try Data(contentsOf: ignoreURL), before)
        }
    }

    func testRootHEADFilenameDoesNotMakeRefreshOrResetAmbiguous() throws {
        try fixture.write("literal HEAD file", to: "HEAD")
        let pane = try openStagingPane()
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.rawPath == Data("HEAD".utf8) })
        waitForIndexUpdate { XCTAssertTrue(repository.index.stageFiles([file])) }
        XCTAssertTrue(repository.index.indexChanges.first { $0.rawPath == file.rawPath }?.hasStagedChanges == true)
        XCTAssertTrue(repository.index.diff(for: file, staged: true, contextLines: 3)?.contains("literal HEAD file") == true)
        waitForIndexUpdate { XCTAssertTrue(repository.index.unstageFiles([file])) }
        XCTAssertFalse(repository.index.indexChanges.first { $0.rawPath == file.rawPath }?.hasStagedChanges == true)
        withExtendedLifetime(pane) {}
    }

    func testRealGitIndexPreservesRawFilenameAndEscapedLiteralSiblingWhenUnstaging() throws {
        let label = "index-collision\\xFF.txt"
        let rawPath = Data(Array("index-collision".utf8) + [0xFF] + Array(".txt".utf8))
        try fixture.write("literal staged sentinel\n", to: label)
        try fixture.git(["add", "--", label])
        let blob = try fixture.git(["rev-parse", "HEAD:nested/tracked.txt"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let gitPath = try XCTUnwrap(PBGitBinary.path())
        func runRawGit(_ arguments: [String], input: Data? = nil) throws -> Data {
            let task = PBTask(launchPath: gitPath, arguments: arguments, inDirectory: fixture.path)
            task.additionalEnvironment = RepositoryTestGitEnvironment.isolated()
            task.standardInputData = input
            try task.launch()
            return task.standardOutputData
        }
        var record = Data("100644 \(blob)\t".utf8)
        record.append(rawPath)
        record.append(0)
        _ = try runRawGit(["update-index", "-z", "--index-info"], input: record)
        let before = try runRawGit(["ls-files", "-z"])
        XCTAssertNotNil(before.range(of: rawPath))
        _ = try openStagingPane()
        let index = repository.index
        let rawFile = try XCTUnwrap(index.indexChanges.first { $0.rawPath == rawPath })
        let literalFile = try XCTUnwrap(index.indexChanges.first { $0.rawPath == Data(label.utf8) })
        XCTAssertEqual(rawFile.path, literalFile.path)
        XCTAssertNil(rawFile.safePath)
        XCTAssertTrue(rawFile.hasStagedChanges)
        XCTAssertTrue(literalFile.hasStagedChanges)
        XCTAssertNil(index.diff(for: rawFile, staged: true, contextLines: 3), "An unsupported preview cannot read its escaped literal sibling")
        XCTAssertTrue(index.diff(for: literalFile, staged: true, contextLines: 3)?.contains("+literal staged sentinel") == true)
        waitForIndexUpdate { XCTAssertTrue(index.unstageFiles([rawFile])) }
        let after = try runRawGit(["ls-files", "-z"])
        XCTAssertNil(after.range(of: rawPath), "The modern reset command must preserve the raw path bytes")
        XCTAssertNotNil(after.range(of: Data(label.utf8)))
        XCTAssertFalse(index.indexChanges.contains { $0.rawPath == rawPath })
        XCTAssertTrue(index.indexChanges.first { $0.rawPath == Data(label.utf8) }?.hasStagedChanges == true)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(label), encoding: .utf8), "literal staged sentinel\n")
    }

    func testAmendComparisonChangeInvalidatesOlderRefreshAndKeepsControlsPending() throws {
        try fixture.write("amend pending\n", to: "amend-pending.txt")
        try fixture.git(["add", "amend-pending.txt"])
        let pane = try openStagingPane()
        let index = repository.index
        let oldGeneration = try XCTUnwrap(index.value(forKey: "mutationGeneration") as? NSNumber).uintValue
        let previousPaths = index.indexChanges.map(\.rawPath)

        index.isAmend = true

        XCTAssertEqual((index.value(forKey: "mutationGeneration") as? NSNumber)?.uintValue, oldGeneration + 1)
        XCTAssertTrue(index.mutationReconciliationPending, "Changing the comparison base awaits its authoritative refresh")
        let buttons = controls(in: pane.view).compactMap { $0 as? NSButton }
        XCTAssertFalse(buttons.first { $0.accessibilityIdentifier() == "CommitButton" }?.isEnabled ?? true)
        XCTAssertFalse(buttons.first { $0.title == "Amend" }?.isEnabled ?? true)
        index.applyRefreshResult(PBIndexRefreshResult(staged: [:], unstaged: [:], untracked: [:], mutationGeneration: oldGeneration))
        XCTAssertEqual(index.indexChanges.map(\.rawPath), previousPaths, "The older HEAD snapshot must not replace HEAD^ rows")
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        XCTAssertTrue(index.indexChanges.contains { $0.path == "nested/tracked.txt" && $0.hasStagedChanges })
        index.isAmend = true
        XCTAssertEqual((index.value(forKey: "mutationGeneration") as? NSNumber)?.uintValue, oldGeneration + 1)
        XCTAssertFalse(index.mutationReconciliationPending, "Repeating the current comparison does not start a refresh")
    }

    func testFailedTrackedDiscardPreservesContentsAndRowsUntilRefreshFinishes() throws {
        let path = "nested/tracked.txt"
        let contents = "keep this modified worktree after failed discard\n"
        try fixture.write(contents, to: path)
        _ = try openStagingPane()
        let index = repository.index
        let file = try XCTUnwrap(index.indexChanges.first { $0.path == path })
        XCTAssertTrue(file.hasUnstagedChanges)
        let failed = expectation(forNotification: Notification.Name(PBGitIndexOperationFailed), object: index) { notification in
            (notification.userInfo?["description"] as? String)?.contains("Discarding changes failed") == true
        }
        let finished = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)

        try withFailingGitExecutable {
            index.discardChanges(for: [file])
            XCTAssertTrue(index.mutationReconciliationPending)
            XCTAssertTrue(index.indexChanges.contains { $0 === file })
            wait(for: [failed, finished], timeout: 10)
            XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        }

        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(path), encoding: .utf8), contents)
        XCTAssertTrue(index.indexChanges.contains { $0 === file })
        XCTAssertTrue(file.hasUnstagedChanges)
        XCTAssertFalse(file.hasStagedChanges)
    }

    func testStagingImageExpansionResolvesTheIndexOnTheRendererQueue() throws {
        let path = "1:renderer.png"
        let image = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAS0lEQVR4nO3OsQ0AIAwDwYxDzQYMxpLU7BI2SApkufnC5csXY5+sdtcs99sHAAAA7AD1QdcDAADAD1AfdD0AAAD8APVB1wMAAMAOeNzXiIjVk5LGAAAAAElFTkSuQmCC"))
        let url = URL(fileURLWithPath: fixture.path).appendingPathComponent(path)
        try image.write(to: url)
        try fixture.git(["add", "--", path])
        try FileManager.default.removeItem(at: url)
        let pane = try openStagingPane()
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.rawPath == Data(path.utf8) })
        try selectDiffFile(file, staged: true, in: pane)

        try activateNativeDiffAction("Show image", in: pane)

        let view = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition {
            guard let storage = view.textView.textStorage else { return false }
            var attachmentFound = false
            storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, stop in
                if value is NSTextAttachment {
                    attachmentFound = true
                    stop.pointee = true
                }
            }
            return attachmentFound
        }, "The real background renderer must resolve the literal stage-zero image without crossing actor isolation")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testSecondStageChunkFailureReconcilesSuccessfullyStagedFirstChunk() throws {
        for number in 0 ... 1000 {
            try fixture.write("chunk \(number)\n", to: String(format: "chunks/%04d.txt", number))
        }
        _ = try openStagingPane()
        let index = repository.index
        let selected = index.indexChanges.filter { $0.path.hasPrefix("chunks/") }
        XCTAssertEqual(selected.count, 1001)
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let marker = shellSingleQuoted(testArtifactDirectory.appendingPathComponent("first-stage-chunk").path)
        let wrapper = testArtifactDirectory.appendingPathComponent("git-fails-second-stage-chunk")
        let script = """
        #!/bin/sh
        update=0
        add=0
        stdin=0
        for argument in "$@"; do
            case "$argument" in
                update-index) update=1 ;;
                --add) add=1 ;;
                --stdin) stdin=1 ;;
            esac
        done
        if [ "$update" = 1 ] && [ "$add" = 1 ] && [ "$stdin" = 1 ]; then
            if [ -f \(marker) ]; then
                cat >/dev/null
                echo "expected second chunk failure" >&2
                exit 1
            fi
            : > \(marker)
        fi
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))
        let finished = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)

        XCTAssertFalse(index.stageFiles(selected))
        XCTAssertTrue(index.mutationReconciliationPending)
        XCTAssertTrue(selected.allSatisfy { !$0.hasStagedChanges }, "Pending rows retain their last accepted state")
        wait(for: [finished], timeout: 20)
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })

        let accepted = index.indexChanges.filter { $0.path.hasPrefix("chunks/") }
        XCTAssertEqual(accepted.filter(\.hasStagedChanges).count, 1000)
        XCTAssertEqual(accepted.filter(\.hasUnstagedChanges).count, 1)
        XCTAssertTrue(selected[0].hasStagedChanges, "Retained rows reflect the accepted partial mutation")
        XCTAssertFalse(selected[1000].hasStagedChanges)
        XCTAssertTrue(selected[1000].hasUnstagedChanges)
        XCTAssertTrue(index.indexChanges.first { $0.rawPath == selected[1000].rawPath } === selected[1000])
    }

    func testUnbornRepositoryStagesAndUnstagesAgainstEmptyTree() throws {
        let url = testArtifactDirectory.appendingPathComponent("unborn-repository")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let gitPath = try XCTUnwrap(PBGitBinary.path())
        func git(_ arguments: [String]) throws -> Data {
            let task = PBTask(launchPath: gitPath, arguments: arguments, inDirectory: url.path)
            task.additionalEnvironment = RepositoryTestGitEnvironment.isolated()
            try task.launch()
            return task.standardOutputData
        }
        _ = try git(["init", "--quiet", "--initial-branch=main"])
        let path = "unborn\nfile.txt"
        try "first contents\n".write(to: url.appendingPathComponent(path), atomically: true, encoding: .utf8)
        let unborn = try RepositoryTestGitRepository(url: url)
        let index = unborn.index
        func reconcile(_ operation: () -> Void) {
            let finished = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)
            operation()
            wait(for: [finished], timeout: 10)
            XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        }
        reconcile { index.refresh() }
        let file = try XCTUnwrap(index.indexChanges.first { $0.rawPath == Data(path.utf8) })
        XCTAssertTrue(file.hasUnstagedChanges)
        reconcile { XCTAssertTrue(index.stageFiles([file])) }
        XCTAssertTrue(file.hasStagedChanges)
        XCTAssertFalse(file.hasUnstagedChanges)
        XCTAssertEqual(try git(["ls-files", "-z"]), Data((path + "\0").utf8))
        reconcile { XCTAssertTrue(index.unstageFiles([file])) }
        XCTAssertFalse(file.hasStagedChanges)
        XCTAssertTrue(file.hasUnstagedChanges)
        XCTAssertEqual(file.worktreeStatus, .NEW)
        XCTAssertTrue(try git(["ls-files", "-z"]).isEmpty)
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent(path), encoding: .utf8), "first contents\n")
    }

    func testIndexMutationKeepsRowsUntilAuthoritativeRefreshAndUntrackedCopiesAreNotDiscarded() throws {
        try fixture.git(["rm", "--cached", "--", "nested/tracked.txt"])
        let pane = try openStagingPane()
        let index = repository.index
        let deleted = try XCTUnwrap(index.indexChanges.first { $0.path == "nested/tracked.txt" })
        XCTAssertEqual(deleted.stagedStatus, .DELETED)
        XCTAssertEqual(deleted.worktreeStatus, .NEW)
        XCTAssertTrue(deleted.hasStagedChanges)
        XCTAssertTrue(deleted.hasUnstagedChanges)
        let contents = try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(XCTUnwrap(deleted.safePath)), encoding: .utf8)
        index.discardChanges(for: [deleted])
        XCTAssertFalse(index.mutationReconciliationPending, "An untracked worktree copy is ineligible for discard")
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(XCTUnwrap(deleted.safePath)), encoding: .utf8), contents)
        waitForIndexUpdate {
            XCTAssertTrue(index.unstageFiles([deleted]))
            XCTAssertTrue(index.mutationReconciliationPending)
            XCTAssertTrue(deleted.hasStagedChanges, "Synchronous Git completion must not guess the refreshed membership")
            XCTAssertEqual(deleted.stagedStatus, .DELETED)
        }
        XCTAssertFalse(index.mutationReconciliationPending)
        XCTAssertFalse(index.indexChanges.contains { $0.rawPath == deleted.rawPath })
        XCTAssertEqual(pane.fileListController.stagedFileCount, 0)
    }

    func testIndexRefreshRejectsOldMutationGenerationAndClearsPendingAfterFinishNotification() throws {
        try fixture.write("generation fixture\n", to: "generation.txt")
        // Window-owned refreshes have their own finished notifications. Keep
        // this synthetic publication cycle on a separate real index and drain
        // its one initial read before observing the exact event sequence.
        let index = PBGitIndex(repository: repository)
        let initial = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)
        index.refresh()
        wait(for: [initial], timeout: 10)
        let before = index.indexChanges
        XCTAssertEqual(before.map(\.rawPath), [Data("generation.txt".utf8)])
        let oldGeneration = try XCTUnwrap(index.value(forKey: "mutationGeneration") as? NSNumber)
        let oldReconciled = try XCTUnwrap(index.value(forKey: "reconciledMutationGeneration") as? NSNumber)
        index.setValue(100, forKey: "mutationGeneration")
        index.setValue(true, forKey: "mutationReconciliationPending")
        defer {
            index.setValue(oldGeneration, forKey: "mutationGeneration")
            index.setValue(oldReconciled, forKey: "reconciledMutationGeneration")
            index.setValue(false, forKey: "mutationReconciliationPending")
        }
        indexPublicationEvents = []
        let updated = expectation(forNotification: Notification.Name(PBGitIndexIndexUpdated), object: index)
        let finished = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)
        NotificationCenter.default.addObserver(self, selector: #selector(recordIndexPublication(_:)), name: Notification.Name(PBGitIndexIndexUpdated), object: index)
        NotificationCenter.default.addObserver(self, selector: #selector(recordIndexPublication(_:)), name: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)
        defer {
            NotificationCenter.default.removeObserver(self, name: Notification.Name(PBGitIndexIndexUpdated), object: index)
            NotificationCenter.default.removeObserver(self, name: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)
        }
        index.applyRefreshResult(PBIndexRefreshResult(staged: [:], unstaged: [:], untracked: [:], mutationGeneration: 99))
        XCTAssertEqual(index.indexChanges.map(\.rawPath), before.map(\.rawPath))
        index.applyRefreshResult(PBIndexRefreshResult(staged: nil, unstaged: nil, untracked: nil, mutationGeneration: 100))
        index.postIndexRefreshFinished()
        wait(for: [updated, finished], timeout: 3)
        XCTAssertEqual(indexPublicationEvents, ["updated", "finished"])
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        XCTAssertEqual(index.indexChanges.map(\.rawPath), before.map(\.rawPath), "Failed components retain the last known snapshot")
    }

    func testCommitCompletionReconcilesBeforeControlsReturnIncludingPostCommitHookFailure() throws {
        let hook = URL(fileURLWithPath: fixture.path).appendingPathComponent(".git/hooks/post-commit")
        for hookSucceeds in [true, false] {
            let path = hookSucceeds ? "commit-pending.txt" : "commit-posthook-failed.txt"
            try fixture.write("created commit\n", to: path)
            try fixture.git(["add", path])
            if !hookSucceeds {
                try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "#!/bin/sh\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
            }
            let pane = try openStagingPane()
            let index = repository.index
            let generation = try XCTUnwrap(index.value(forKey: "mutationGeneration") as? NSNumber).uintValue
            pane.commitMessageView.string = "Commit reconciliation \(hookSucceeds)"
            let completed = expectation(forNotification: Notification.Name(PBGitIndexFinishedCommit), object: index)
            NotificationCenter.default.addObserver(self, selector: #selector(assertPendingAtCommitCompletion(_:)), name: Notification.Name(PBGitIndexFinishedCommit), object: index)
            pane.perform(NSSelectorFromString("commit:"), with: nil)
            wait(for: [completed], timeout: 20)
            NotificationCenter.default.removeObserver(self, name: Notification.Name(PBGitIndexFinishedCommit), object: index)
            XCTAssertEqual((index.value(forKey: "mutationGeneration") as? NSNumber)?.uintValue, generation + 1)
            XCTAssertTrue(waitForCondition(timeout: 20) {
                self.indexIsQuiescent(index) && index.indexChanges.isEmpty
            })
            XCTAssertEqual(try fixture.git(["show", "HEAD:" + path]), "created commit\n")
        }
    }

    func testStagingRawDisplayCollisionDisablesStringActionsAndShowsUnavailablePreview() throws {
        let label = "collision\\xFF.txt"
        try fixture.write("literal sentinel\n", to: label)
        let pane = try openStagingPane()
        let fileList = pane.fileListController
        fileList.setListLayout(.sectionedList)
        let invalidBytes = Data(Array("collision".utf8) + [0xFF] + Array(".txt".utf8))
        let invalid = PBChangedFile(path: label, rawPath: invalidBytes)
        invalid.hasUnstagedChanges = true
        let before = repository.index.indexChanges
        repository.index.willChangeValue(forKey: "indexChanges")
        repository.index.setValue(NSMutableArray(array: before + [invalid]), forKey: "files")
        repository.index.didChangeValue(forKey: "indexChanges")
        defer {
            repository.index.willChangeValue(forKey: "indexChanges")
            repository.index.setValue(NSMutableArray(array: before), forKey: "files")
            repository.index.didChangeValue(forKey: "indexChanges")
        }
        fileList.applyFilterAndSort()
        fileList.unstagedFilesController.setSelectedObjects([invalid])
        pane.diffPaneController.renderRequests([PBStagingDiffRequest(file: invalid, staged: false)])
        XCTAssertTrue(waitForCondition {
            pane.diffPaneController.contentView.textView.string.contains("cannot be represented for preview")
        })
        XCTAssertFalse(pane.diffPaneController.contentView.textView.string.contains("literal sentinel"))
        for selector in ["openFiles:", "revealInFinder:", "ignoreFiles:", "moveToTrash:", "openExternalDiff:"] {
            let item = NSMenuItem(title: selector, action: NSSelectorFromString(selector), keyEquivalent: "")
            XCTAssertFalse(pane.validate(item), selector)
        }
        let stage = NSMenuItem(title: "Stage Changes", action: NSSelectorFromString("stageFiles:"), keyEquivalent: "")
        XCTAssertTrue(pane.validate(stage), "Raw byte filenames remain stageable")
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        let opened = stub.openedURLs
        let revealed = stub.revealedURLs
        pane.perform(NSSelectorFromString("openFiles:"), with: nil)
        pane.perform(NSSelectorFromString("revealInFinder:"), with: nil)
        XCTAssertEqual(stub.openedURLs, opened)
        XCTAssertEqual(stub.revealedURLs, revealed)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(label), encoding: .utf8),
                       "literal sentinel\n")
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Staging-Raw-Filename-Unavailable")
    }

    func testWriterActionsRejectStaleInvocationsDuringReconciliationAndRecoverAfterward() throws {
        try fixture.write("pending writer action\n", to: "nested/tracked.txt")
        _ = try openStagingPane()
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        let checkout = NSMenuItem(title: "Checkout", action: #selector(PBGitWindowController.checkout(_:)), keyEquivalent: "")
        checkout.representedObject = PBGitRef(string: "refs/heads/feature")
        XCTAssertTrue(waitForCondition(timeout: 20) { stub.validateMenuItem(checkout) })
        let beforeHead = try fixture.git(["rev-parse", "HEAD"])
        let beforeStatus = try fixture.git(["status", "--porcelain=v1"])
        let beforeStashes = try fixture.git(["stash", "list"])
        repository.index.setValue(true, forKey: "mutationReconciliationPending")
        defer { repository.index.setValue(false, forKey: "mutationReconciliationPending") }
        for selector in ["checkout:", "merge:", "rebase:", "rebaseHeadBranch:", "cherryPick:", "resetSoft:",
                         "stashSave:", "stashSaveWithKeepIndex:", "stashPop:", "stashApply:", "stashDrop:",
                         "pullRemote:", "pullDefaultRemote:", "pullRebaseRemote:", "pullRebaseDefaultRemote:", "toolbarPull:",
                         "deleteRef:", "createBranch:", "createTag:"]
        {
            XCTAssertFalse(stub.validateMenuItem(NSMenuItem(title: selector, action: NSSelectorFromString(selector), keyEquivalent: "")), selector)
        }
        // These invocations retain the context from a menu that was valid before
        // reconciliation started. They must revalidate before touching Git.
        stub.checkout(checkout)
        stub.merge(checkout)
        stub.resetSoft(checkout)
        stub.stashSave(nil)
        stub.stashSaveWithKeepIndex(nil)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), beforeHead)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), beforeStatus)
        XCTAssertEqual(try fixture.git(["stash", "list"]), beforeStashes)
        XCTAssertTrue(stub.shownErrors.isEmpty)

        repository.index.setValue(false, forKey: "mutationReconciliationPending")
        XCTAssertTrue(waitForCondition(timeout: 20) { stub.validateMenuItem(checkout) })
        checkout.representedObject = PBGitRef(string: "refs/heads/missing-writer-action-fixture")
        stub.checkout(checkout)
        XCTAssertEqual(stub.shownErrors.count, 1, "A real Git failure still reaches the error presenter")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), beforeHead)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), beforeStatus)
    }

    #if DEBUG
        func testConfirmedReferenceDeletionReportsBusyWriterAndCanBeRetriedAfterIdle() throws {
            let stub = try XCTUnwrap(windowController as? HistoryWindowController)
            stub.automaticallyConfirms = false
            let menu = NSMenuItem(title: "Delete Branch", action: NSSelectorFromString("deleteRef:"), keyEquivalent: "")
            menu.representedObject = PBGitRef(string: "refs/heads/feature")
            let original = try fixture.git(["rev-parse", "refs/heads/feature"])
            let confirmations = stub.confirmationCount
            stub.perform(NSSelectorFromString("deleteRef:"), with: menu)
            XCTAssertEqual(stub.confirmationCount, confirmations + 1)
            let errors = stub.shownErrors.count
            PBIndexWriterCommandTestHarness.holdWriter(repository: repository) {
                stub.confirmPendingAction()
                XCTAssertEqual(stub.shownErrors.count, errors + 1)
                XCTAssertEqual(stub.shownErrors.last?.code, 6)
            }
            XCTAssertEqual(try fixture.git(["rev-parse", "refs/heads/feature"]), original)
            let error = try XCTUnwrap(stub.shownErrors.last)
            XCTAssertTrue(error.localizedDescription.contains("Wait for it to finish, then try again."), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.localizedCaseInsensitiveContains("asynchronous"), "The retry message must describe an action available to the user")
            let alert = NSAlert(error: error)
            alert.layout()
            try attachScreenshot(of: alert.window, named: "Reference-Confirmed-Busy-Refusal")
            XCTAssertTrue(waitForCondition { self.indexIsQuiescent(self.repository.index) })
            XCTAssertTrue(stub.validateMenuItem(menu))
            stub.perform(NSSelectorFromString("deleteRef:"), with: menu)
            XCTAssertEqual(stub.confirmationCount, confirmations + 2)
            stub.confirmPendingAction()
            XCTAssertEqual(stub.shownErrors.count, errors + 1)
            XCTAssertThrowsError(try fixture.git(["show-ref", "--verify", "refs/heads/feature"]))
        }
    #endif

    func testTagInfoDoesNotPresentStaleDetailsAfterTheTagIsDeleted() throws {
        let tagName = "history-info-fixture"
        try fixture.git(["tag", "-a", tagName, "-m", "actual tag message"])
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        let menu = NSMenuItem(title: "Tag Info", action: NSSelectorFromString("showTagInfoSheet:"), keyEquivalent: "")
        menu.representedObject = PBGitRef(string: "refs/tags/" + tagName)
        stub.perform(NSSelectorFromString("showTagInfoSheet:"), with: menu)
        let message = try XCTUnwrap(stub.shownMessages.last)
        XCTAssertEqual(message.message, "Info for tag: " + tagName)
        XCTAssertTrue(message.info.contains("actual tag message"))
        let messages = stub.shownMessages.count
        let errors = stub.shownErrors.count
        let head = try fixture.git(["rev-parse", "HEAD"])
        let status = try fixture.git(["status", "--porcelain=v1"])
        try fixture.git(["tag", "-d", tagName])

        // A menu can retain a reference after an external Git command removes it.
        stub.perform(NSSelectorFromString("showTagInfoSheet:"), with: menu)
        XCTAssertEqual(stub.shownMessages.count, messages, "A missing tag must not produce successful information")
        XCTAssertEqual(stub.shownErrors.count, errors)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), status)
    }

    func testUnstageHunkPreservesOtherStagedHunksAndWorktree() throws {
        let path = "nested/tracked.txt"
        let original = (1 ... 40).map { "original line \($0)\n" }.joined()
        try fixture.write(original, to: path)
        try fixture.git(["commit", "--quiet", "-am", "Separated hunk fixture"])
        let working = original.replacingOccurrences(of: "original line 2\n", with: "changed line 2\n")
            .replacingOccurrences(of: "original line 38\n", with: "changed line 38\n")
        try fixture.write(working, to: path)
        try fixture.git(["add", "--", path])
        let pane = try openStagingPane()
        let file = try XCTUnwrap(repository.index.indexChanges.first { $0.path == path })
        try selectDiffFile(file, staged: true, in: pane)
        waitForFreshDiffAuthority(in: pane, containing: "+changed line 2")
        try waitForIndexUpdate { try activateNativeDiffAction("Unstage hunk", in: pane) }
        XCTAssertEqual(try fixture.git(["show", ":" + path]), original.replacingOccurrences(of: "original line 38\n", with: "changed line 38\n"))
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent(path), encoding: .utf8), working)
        XCTAssertTrue(try fixture.git(["diff", "--", path]).contains("+changed line 2"))
        XCTAssertFalse(try fixture.git(["diff", "--cached", "--", path]).contains("+changed line 2"))
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--", path]).contains("+changed line 38"))
    }

    func testPendingIndexReconciliationDisablesMutationAndCommitControlsWithoutClearingSelection() throws {
        try fixture.write("staged portion\n", to: "pending-controls.txt")
        try fixture.git(["add", "pending-controls.txt"])
        try fixture.write("staged portion\nworktree portion\n", to: "pending-controls.txt")
        let pane = try openStagingPane()
        let fileList = pane.fileListController
        fileList.setListLayout(.sectionedList)
        try selectUnstagedFile("pending-controls.txt", in: pane)
        waitForFreshDiffAuthority(in: pane, containing: "+worktree portion")
        let selected = try XCTUnwrap(fileList.unstagedFilesController.selectedObjects as? [PBChangedFile])
        let completedDiff = pane.diffPaneController.contentView.textView.string
        let buttons = Mirror(reflecting: pane).children.compactMap { $0.value as? NSButton }
        let commit = try XCTUnwrap(buttons.first { $0.accessibilityIdentifier() == "CommitButton" })
        let amend = try XCTUnwrap(buttons.first { $0.title == "Amend" })
        XCTAssertTrue(commit.isEnabled)
        let index = repository.index
        XCTAssertTrue(waitForCondition { self.indexIsQuiescent(index) })
        let coordinator = try XCTUnwrap(index.value(forKey: "refreshCoordinator") as? NSObject)
        let generation = try XCTUnwrap(index.value(forKey: "mutationGeneration") as? NSNumber)
        let revision = index.snapshotRevision
        // The synthetic pending interval must survive both new refresh
        // requests and callbacks from reads started before this interval.
        index.setValue(PausedIndexRefresh(), forKey: "refreshCoordinator")
        index.setValue(generation.uintValue + 1, forKey: "mutationGeneration")
        index.setValue(true, forKey: "mutationReconciliationPending")
        defer {
            index.setValue(false, forKey: "mutationReconciliationPending")
            index.setValue(generation, forKey: "mutationGeneration")
            index.setValue(coordinator, forKey: "refreshCoordinator")
        }
        index.applyRefreshResult(PBIndexRefreshResult(staged: [:], unstaged: [:], untracked: [:], mutationGeneration: generation.uintValue))
        index.refresh()
        pumpRunLoop()
        XCTAssertTrue(index.mutationReconciliationPending)
        XCTAssertEqual(index.snapshotRevision, revision, "An old result or a new refresh cannot finish the controlled pending interval")
        XCTAssertFalse(commit.isEnabled)
        XCTAssertFalse(amend.isEnabled)
        for selector in ["stageFiles:", "unstageFiles:", "discardFiles:", "discardFilesForcibly:", "ignoreFiles:", "moveToTrash:", "toggleAmendCommit:"] {
            XCTAssertFalse(pane.validate(NSMenuItem(title: selector, action: NSSelectorFromString(selector), keyEquivalent: "")), selector)
        }
        XCTAssertEqual((fileList.unstagedFilesController.selectedObjects as? [PBChangedFile])?.map(\.rawPath),
                       selected.map(\.rawPath))
        XCTAssertEqual(pane.diffPaneController.contentView.textView.string, completedDiff)
        for row in 0 ..< fileList.sectionedTable.numberOfRows {
            if let cell = fileList.sectionedTable.view(atColumn: 0, row: row, makeIfNecessary: true) as? PBStagingFileCellView {
                XCTAssertFalse(cell.checkbox.isEnabled)
            }
        }
        let indexBefore = try fixture.git(["show", ":pending-controls.txt"])
        XCTAssertTrue(index.mutationReconciliationPending)
        pane.perform(NSSelectorFromString("stageFiles:"), with: nil)
        XCTAssertTrue(index.mutationReconciliationPending)
        pane.perform(NSSelectorFromString("discardFilesForcibly:"), with: nil)
        XCTAssertTrue(index.mutationReconciliationPending)
        XCTAssertEqual(try fixture.git(["show", ":pending-controls.txt"]), indexBefore)
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: fixture.path).appendingPathComponent("pending-controls.txt"), encoding: .utf8),
                       "staged portion\nworktree portion\n")
        index.setValue(false, forKey: "mutationReconciliationPending")
        pumpRunLoop()
        XCTAssertTrue(commit.isEnabled)
        XCTAssertTrue(amend.isEnabled)
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Staging-Reconciled-Controls")
    }

    func testPartialStagingPreservesExecutableAndSymbolicLinkModes() throws {
        try fixture.write("first line\nsecond line\n", to: "executable.sh")
        let executableURL = URL(fileURLWithPath: fixture.path).appendingPathComponent("executable.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        let brokenLinkURL = URL(fileURLWithPath: fixture.path).appendingPathComponent("broken-link")
        try FileManager.default.createSymbolicLink(atPath: brokenLinkURL.path, withDestinationPath: "missing-target")

        let pane = try openStagingPane()
        try selectUnstagedFile("executable.sh", in: pane)
        try waitForIndexUpdate {
            try activateNativeDiffAction("Stage line", in: pane)
        }
        let executableEntry = try fixture.git(["ls-files", "--stage", "--", "executable.sh"])
        XCTAssertTrue(executableEntry.hasPrefix("100755 "), executableEntry)
        XCTAssertEqual(try fixture.git(["show", ":executable.sh"]), "first line\n")

        try selectUnstagedFile("broken-link", in: pane)
        try waitForIndexUpdate {
            try activateNativeDiffAction("Stage hunk", in: pane)
        }
        let linkEntry = try fixture.git(["ls-files", "--stage", "--", "broken-link"])
        XCTAssertTrue(linkEntry.hasPrefix("120000 "), linkEntry)
        XCTAssertEqual(try fixture.git(["show", ":broken-link"]), "missing-target")
    }

    func testFirstPatchReconciliationRefreshesStatCacheBeforePublishingRows() throws {
        let restoreWatcher = try disableRepositoryWatcher()
        defer { restoreWatcher() }
        try fixture.write(" second\n", to: "nested/tracked.txt")
        let patch = try fixture.git(["diff", "--unified=0", "--", "nested/tracked.txt"])
        let index = PBGitIndex(repository: repository)
        let initial = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)
        index.refresh()
        wait(for: [initial], timeout: 10)
        let tracked = try XCTUnwrap(index.indexChanges.first { $0.path == "nested/tracked.txt" })
        XCTAssertTrue(tracked.hasUnstagedChanges)
        XCTAssertFalse(tracked.hasStagedChanges)
        let pinnedIndex = UncheckedSendableBox(index)
        let firstPublication = expectation(
            forNotification: Notification.Name(PBGitIndexIndexUpdated), object: index
        ) { _ in
            XCTAssertTrue(Thread.isMainThread)
            let firstRows = pinnedIndex.value.indexChanges
            XCTAssertEqual(firstRows.count, 1)
            XCTAssertTrue(firstRows.first?.hasStagedChanges == true)
            XCTAssertFalse(
                firstRows.first?.hasUnstagedChanges == true,
                "The first accepted refresh must not publish a phantom unstaged row for the staged hunk"
            )
            return true
        }

        XCTAssertTrue(index.applyPatch(patch, stage: true, reverse: false))
        XCTAssertTrue(index.mutationReconciliationPending)
        index.refresh() // A watcher refresh may arrive before asynchronous stat-cache work finishes.
        wait(for: [firstPublication], timeout: 10)
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        XCTAssertTrue(tracked.hasStagedChanges)
        XCTAssertFalse(tracked.hasUnstagedChanges)
        XCTAssertEqual(try fixture.git(["diff-files", "-z"]), "")
        XCTAssertEqual(try fixture.git(["show", ":0:nested/tracked.txt"]), " second\n")
    }

    func testMutationReconciliationContinuesWhenStatCacheRefreshFails() throws {
        try fixture.write("stage despite stat refresh error\n", to: "nested/tracked.txt")
        let index = PBGitIndex(repository: repository)
        let initial = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)
        index.refresh()
        wait(for: [initial], timeout: 10)
        let tracked = try XCTUnwrap(index.indexChanges.first { $0.path == "nested/tracked.txt" })
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let marker = testArtifactDirectory.appendingPathComponent("failed-post-mutation-stat-refresh")
        let wrapper = testArtifactDirectory.appendingPathComponent("git-fails-stat-refresh")
        let script = """
        #!/bin/sh
        for argument in "$@"; do
            if [ "$argument" = --refresh ]; then
                : > \(shellSingleQuoted(marker.path))
                echo "expected stat-cache refresh failure" >&2
                exit 1
            fi
        done
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))
        let finished = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)

        XCTAssertTrue(index.stageFiles([tracked]))
        XCTAssertTrue(index.mutationReconciliationPending)
        wait(for: [finished], timeout: 10)
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "Post-mutation reconciliation attempted to refresh the stat cache")
        XCTAssertTrue(tracked.hasStagedChanges)
        XCTAssertFalse(tracked.hasUnstagedChanges)
    }

    func testBareMutationReconciliationCompletesWithoutAStatCacheCallback() throws {
        let bareRepository = try RepositoryTestGitRepository(url: URL(fileURLWithPath: fixture.remotePath))
        let index = PBGitIndex(repository: bareRepository)
        let finished = expectation(forNotification: Notification.Name(PBGitIndexFinishedIndexRefresh), object: index)

        XCTAssertFalse(index.applyPatch("", stage: true, reverse: false))
        XCTAssertTrue(index.mutationReconciliationPending)
        wait(for: [finished], timeout: 10)
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending })
        XCTAssertTrue(index.indexChanges.isEmpty)
        withExtendedLifetime(bareRepository) {}
    }

    func testStagingAlwaysDisplaysWhitespaceAndAppliesTheDisplayedPatch() throws {
        let defaults = UserDefaults.standard
        let obsoleteKey = "PBStagingIgnoreWhitespace"
        let previousValue = defaults.object(forKey: obsoleteKey)
        defer {
            if let previousValue {
                defaults.set(previousValue, forKey: obsoleteKey)
            } else {
                defaults.removeObject(forKey: obsoleteKey)
            }
        }
        defaults.set(true, forKey: obsoleteKey)
        try fixture.write(" second\nadded\n", to: "nested/tracked.txt")

        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        let rendered = pane.diffPaneController.contentView.textView.string
        XCTAssertTrue(rendered.contains("│ -second"), rendered)
        XCTAssertTrue(rendered.contains("│ + second"), rendered)
        XCTAssertFalse(pane.responds(to: NSSelectorFromString("changeWhitespaceVisibility:")))

        let optionsMenu = try XCTUnwrap(
            Mirror(reflecting: pane).children
                .compactMap { $0.value as? NSMenu }
                .first { $0.items.contains { $0.title == "External Diff" } }
        )
        XCTAssertNil(optionsMenu.item(withTitle: "Show whitespace"))
        XCTAssertNil(optionsMenu.item(withTitle: "Ignore whitespace"))

        try waitForIndexUpdate {
            try activateNativeDiffAction("Stage hunk", in: pane)
        }
        XCTAssertEqual(try fixture.git(["show", ":nested/tracked.txt"]), " second\nadded\n")
    }

    func testStagingDiffContextChangesRerenderTheCurrentSelection() throws {
        let defaults = UserDefaults.standard
        let contextKey = "PBStageDiffContextLines"
        let previousContext = defaults.object(forKey: contextKey)
        defer {
            if let previousContext {
                defaults.set(previousContext, forKey: contextKey)
            } else {
                defaults.removeObject(forKey: contextKey)
            }
        }

        let original = (1 ... 9).map { "context line \($0)" }.joined(separator: "\n") + "\n"
        try fixture.write(original, to: "context.txt")
        try fixture.git(["add", "context.txt"])
        try fixture.git(["commit", "--quiet", "-m", "add context fixture"])
        try fixture.write(
            original.replacingOccurrences(of: "context line 5", with: "changed context line 5"),
            to: "context.txt"
        )

        let pane = try openStagingPane()
        pane.diffPaneController.contextLines = 0
        try selectUnstagedFile("context.txt", in: pane)
        XCTAssertFalse(pane.diffPaneController.contentView.textView.string.contains("context line 1"))

        pane.diffPaneController.contextLines = 8
        XCTAssertTrue(waitForCondition {
            pane.diffPaneController.contentView.textView.string.contains("context line 1")
        })
    }

    func testEmptyStagingSelectionImmediatelyInvalidatesPendingDiffs() throws {
        try fixture.write("pending\n", to: "pending.txt")
        let pane = try openStagingPane()
        let pendingFile = try XCTUnwrap(
            (pane.fileListController.unstagedFilesController.arrangedObjects as? [PBChangedFile])?
                .first { $0.path == "pending.txt" }
        )
        pane.diffPaneController.renderRequests([
            PBStagingDiffRequest(file: pendingFile, staged: false),
        ])

        pane.diffPaneController.renderRequests([])

        XCTAssertTrue(pane.diffPaneController.contentView.textView.string.contains("No file selected"))
    }

    func testStagingDiffFailureShowsUnderlyingDetailWithoutControls() throws {
        let missingPath = "missing-diff.txt"
        try fixture.write("working state\n", to: "trigger.txt")
        let missingURL = URL(fileURLWithPath: fixture.path).appendingPathComponent(missingPath)
        let expectedDetail: String
        do {
            _ = try FileManager.default.attributesOfItem(atPath: missingURL.path)
            XCTFail("the missing-file fixture unexpectedly exists")
            return
        } catch {
            expectedDetail = error.localizedDescription
        }
        let missingFile = PBChangedFile(path: missingPath)
        missingFile.status = .NEW
        missingFile.hasStagedChanges = false
        missingFile.hasUnstagedChanges = true
        let pane = try openStagingPane()
        try selectUnstagedFile("trigger.txt", in: pane)

        pane.diffPaneController.renderRequests([
            PBStagingDiffRequest(file: missingFile, staged: false),
        ])

        XCTAssertTrue(waitForCondition {
            pane.diffPaneController.contentView.textView.string.contains("Diff unavailable — \(missingPath)")
        })
        let rendered = pane.diffPaneController.contentView.textView.string
        XCTAssertTrue(rendered.contains("Half Dark could not load the diff for \(missingPath)."), rendered)
        XCTAssertTrue(rendered.contains(expectedDetail), rendered)
        XCTAssertFalse(rendered.contains("Stage hunk"), rendered)
        XCTAssertFalse(rendered.contains("Stage line"), rendered)
    }

    func testTrackedStagingDiffFailureIncludesGitCommandDetail() throws {
        try fixture.write("modified for a failing diff\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        let trackedFile = try XCTUnwrap(
            (pane.fileListController.unstagedFilesController.arrangedObjects as? [PBChangedFile])?
                .first { $0.path == "nested/tracked.txt" }
        )
        let indexURL = URL(fileURLWithPath: fixture.path).appendingPathComponent(".git/index")
        let originalIndex = try Data(contentsOf: indexURL)
        defer { try? originalIndex.write(to: indexURL, options: .atomic) }
        try Data("invalid index".utf8).write(to: indexURL, options: .atomic)

        pane.diffPaneController.renderRequests([
            PBStagingDiffRequest(file: trackedFile, staged: false),
        ])

        XCTAssertTrue(waitForCondition {
            pane.diffPaneController.contentView.textView.string.contains(
                "Diff unavailable — nested/tracked.txt"
            )
        })
        let rendered = pane.diffPaneController.contentView.textView.string
        XCTAssertTrue(rendered.contains("Task exited unsuccessfully"), rendered)
        XCTAssertTrue(rendered.contains("returned a non-zero return code"), rendered)
        XCTAssertTrue(rendered.contains("Exit status:"), rendered)
        XCTAssertTrue(rendered.contains("index file"), rendered)
    }

    func testSectionedActionPolicyUsesOneSnapshotForMenusAndExecution() throws {
        try fixture.write("staged\n", to: "staged-only.txt")
        try fixture.write("staged portion\n", to: "partial.txt")
        try fixture.git(["add", "staged-only.txt", "partial.txt"])
        try fixture.write("staged portion\nworktree portion\n", to: "partial.txt")
        try fixture.write("unstaged\n", to: "unstaged-only.txt")

        let pane = try openStagingPane()
        let fileList = pane.fileListController
        fileList.setListLayout(.sectionedList)
        XCTAssertEqual(fileList.layout, .sectionedList)
        let stagedController = fileList.stagedFilesController
        let unstagedController = fileList.unstagedFilesController
        let stagedFiles = try XCTUnwrap(stagedController.arrangedObjects as? [PBChangedFile])
        let unstagedFiles = try XCTUnwrap(unstagedController.arrangedObjects as? [PBChangedFile])
        let stagedOnly = try XCTUnwrap(stagedFiles.first { $0.path == "staged-only.txt" })
        let stagedPartial = try XCTUnwrap(stagedFiles.first { $0.path == "partial.txt" })
        let unstagedPartial = try XCTUnwrap(unstagedFiles.first { $0.path == "partial.txt" })
        let unstagedOnly = try XCTUnwrap(unstagedFiles.first { $0.path == "unstaged-only.txt" })
        stagedController.setSelectedObjects([stagedOnly, stagedPartial])
        unstagedController.setSelectedObjects([unstagedPartial, unstagedOnly])

        let menu = try XCTUnwrap(fileList.sectionedTable.menu)
        func item(_ selectorName: String) throws -> NSMenuItem {
            try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString(selectorName) })
        }
        func snapshot(_ selectorName: String) throws -> (NSMenuItem, [String], Bool) {
            let menuItem = try item(selectorName)
            let enabled = pane.validate(menuItem)
            let selection = try XCTUnwrap(menuItem.representedObject as? PBStagingActionSelection)
            return (menuItem, selection.files.map(\.path), enabled)
        }

        let stage = try snapshot("stageFiles:")
        XCTAssertEqual(stage.1, ["partial.txt", "unstaged-only.txt"])
        XCTAssertEqual(stage.0.title, "Stage 2 Files")
        XCTAssertTrue(stage.2)
        let unstage = try snapshot("unstageFiles:")
        XCTAssertEqual(unstage.1, ["partial.txt", "staged-only.txt"])
        XCTAssertEqual(unstage.0.title, "Unstage 2 Files")
        XCTAssertTrue(unstage.2)

        for selector in ["discardFiles:", "discardFilesForcibly:", "ignoreFiles:", "moveToTrash:"] {
            XCTAssertEqual(try snapshot(selector).1, ["partial.txt", "unstaged-only.txt"], selector)
        }
        let open = try snapshot("openFiles:")
        let reveal = try snapshot("revealInFinder:")
        let union = ["partial.txt", "staged-only.txt", "unstaged-only.txt"]
        XCTAssertEqual(open.1, union)
        XCTAssertEqual(open.0.title, "Open 3 Files")
        XCTAssertEqual(reveal.1, union)
        XCTAssertEqual(reveal.0.title, "Reveal 3 Files in Finder")

        stagedController.setSelectedObjects([])
        unstagedController.setSelectedObjects([])
        pane.perform(NSSelectorFromString("openFiles:"), with: open.0)
        pane.perform(NSSelectorFromString("revealInFinder:"), with: reveal.0)
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        XCTAssertEqual(stub.openedURLs.map(\.lastPathComponent), union)
        XCTAssertEqual(stub.revealedURLs.map(\.lastPathComponent), union)
        XCTAssertNil(
            open.0.representedObject,
            "execution consumes the snapshot so menu items do not retain the last selection"
        )
        XCTAssertNil(reveal.0.representedObject)

        stagedController.setSelectedObjects([stagedOnly])
        unstagedController.setSelectedObjects([])
        for selector in ["discardFiles:", "discardFilesForcibly:", "ignoreFiles:", "moveToTrash:"] {
            let stagedOnlyResult = try snapshot(selector)
            XCTAssertTrue(stagedOnlyResult.1.isEmpty, selector)
            XCTAssertFalse(stagedOnlyResult.2, selector)
        }

        stagedController.setSelectedObjects([stagedOnly])
        unstagedController.setSelectedObjects([unstagedOnly])
        fileList.setListLayout(.splitTables)
        XCTAssertEqual(stagedController.selectedObjects.count, 1)
        XCTAssertTrue(unstagedController.selectedObjects.isEmpty)
        let splitMainItem = NSMenuItem(
            title: "Open Files",
            action: NSSelectorFromString("openFiles:"),
            keyEquivalent: ""
        )
        let splitMainMenu = NSMenu()
        splitMainMenu.addItem(splitMainItem)
        XCTAssertTrue(pane.validate(splitMainItem))
        XCTAssertEqual(
            (splitMainItem.representedObject as? PBStagingActionSelection)?.files.map(\.path),
            ["staged-only.txt"],
            "a non-contextual split command uses the sole active side"
        )

        waitForIndexUpdate {
            pane.perform(NSSelectorFromString("stageFiles:"), with: stage.0)
        }
        XCTAssertEqual(try fixture.git(["show", ":partial.txt"]), "staged portion\nworktree portion\n")
        XCTAssertEqual(try fixture.git(["show", ":unstaged-only.txt"]), "unstaged\n")
        XCTAssertNil(stage.0.representedObject)
    }

    func testCommitAndForceCommitMenusRecoverFromPreviouslyDisabledState() throws {
        try fixture.write("unstaged menu fixture\n", to: "menu-unstaged.txt")
        let pane = try openStagingPane()
        let items = ["commit:", "forceCommit:"].map { NSMenuItem(title: "Commit", action: NSSelectorFromString($0), keyEquivalent: "") }
        for item in items {
            item.isEnabled = false; XCTAssertFalse(pane.validate(item))
        }
        try fixture.write("menu eligibility\n", to: "menu-staged.txt")
        try fixture.git(["add", "menu-staged.txt"])
        waitForIndexUpdate { repository.index.refresh() }
        for item in items {
            XCTAssertTrue(pane.validate(item), "Eligibility must recover from the current staged state")
        }
        repository.index.setValue(true, forKey: "mutationReconciliationPending")
        for item in items {
            XCTAssertFalse(pane.validate(item))
        }
        repository.index.setValue(false, forKey: "mutationReconciliationPending")
        for item in items {
            item.isEnabled = false; XCTAssertTrue(pane.validate(item))
        }
        try fixture.git(["reset", "--quiet", "HEAD", "--", "menu-staged.txt"])
        waitForIndexUpdate { repository.index.refresh() }
        for item in items {
            item.isEnabled = true; XCTAssertFalse(pane.validate(item))
        }
    }

    func testUnchangedPublicationPreservesCachedHunkAuthority() throws {
        try fixture.write("unchanged hunk fixture\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        let native = pane.diffPaneController.contentView
        XCTAssertTrue(waitForCondition { native.textView.string.contains("Stage hunk") })
        let range = (native.textView.string as NSString).range(of: "Stage hunk")
        let link = try XCTUnwrap(native.textView.textStorage?.attribute(.link, at: range.location, effectiveRange: nil))
        let cachedPayloads = try XCTUnwrap(native.value(forKey: "linkPayloads") as? NSDictionary)
        waitForIndexUpdate { repository.index.refresh() }
        waitForFreshDiffAuthority(in: pane, containing: "+unchanged hunk fixture")
        native.setValue(cachedPayloads, forKey: "linkPayloads")
        XCTAssertTrue(native.textView(native.textView, clickedOnLink: link, at: UInt(range.location)))
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending && (try? self.fixture.git(["diff", "--cached", "--name-only"]))?.contains("nested/tracked.txt") == true })
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Staging-Unchanged-Hunk-Revalidated")
    }

    func testUnchangedRefreshKeepsDiscardConfirmationValid() throws {
        let original = try fixture.git(["show", "HEAD:nested/tracked.txt"])
        try fixture.write("unchanged confirmation fixture\n", to: "nested/tracked.txt")
        let pane = try openStagingPane()
        try selectUnstagedFile("nested/tracked.txt", in: pane)
        waitForFreshDiffAuthority(in: pane, containing: "+unchanged confirmation fixture")
        try activateNativeDiffAction("Discard hunk", in: pane)
        let window = try XCTUnwrap(windowController.window)
        let sheet = try XCTUnwrap(window.attachedSheet)
        waitForIndexUpdate { repository.index.refresh() }
        waitForFreshDiffAuthority(in: pane, containing: "+unchanged confirmation fixture")
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending && (try? String(contentsOf: URL(fileURLWithPath: self.fixture.path).appendingPathComponent("nested/tracked.txt"), encoding: .utf8)) == original })
    }

    func testFilteredStagedFileRemainsCommittable() throws {
        try fixture.write("hidden staged change\n", to: "hidden-staged.txt")
        try fixture.git(["add", "hidden-staged.txt"])
        let pane = try openStagingPane()
        let fileList = pane.fileListController

        pane.searchField.stringValue = "does-not-match"
        if let action = pane.searchField.action {
            _ = NSApp.sendAction(action, to: pane.searchField.target, from: pane.searchField)
        }
        XCTAssertTrue((fileList.stagedFilesController.arrangedObjects as? [PBChangedFile])?.isEmpty == true)
        XCTAssertEqual(fileList.stagedFileCount, 1)
        let commitButton = try XCTUnwrap(
            Mirror(reflecting: pane).children
                .compactMap { $0.value as? NSButton }
                .first { $0.accessibilityIdentifier() == "CommitButton" }
        )
        XCTAssertTrue(commitButton.isEnabled)

        let initialHead = try fixture.git(["rev-parse", "HEAD"])
        pane.commitMessageView.string = "Commit hidden staged file"
        let committed = expectation(
            forNotification: NSNotification.Name(PBGitIndexFinishedCommit),
            object: repository.index
        )
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        wait(for: [committed], timeout: 20)
        refreshIndex()
        XCTAssertNotEqual(try fixture.git(["rev-parse", "HEAD"]), initialHead)
        XCTAssertEqual(fileList.stagedFileCount, 0)
    }

    func testStagingLayoutsShareLocalizedFilteringAndOrdering() throws {
        for path in [
            "Alpha.txt",
            "alpha-lower.txt",
            "Café.swift",
            "CAFE-two.swift",
            "zeta.txt",
        ] {
            try fixture.write("\(path)\n", to: path)
        }
        refreshIndex()
        let pane = try openStagingPane()
        let fileList = pane.fileListController
        let model = fileList.viewModel

        func visibleSectionedPaths() -> [String] {
            fileList.setListLayout(.sectionedList)
            return (0 ..< fileList.sectionedTable.numberOfRows).compactMap { row in
                (fileList.sectionedTable.view(atColumn: 0, row: row, makeIfNecessary: true)
                    as? PBStagingFileCellView)?.pathField.stringValue
            }
        }

        for sortOrder in [PBStagingFileSortOrder.path, .status] {
            model.searchText = ""
            model.sortOrder = sortOrder
            fileList.applyFilterAndSort()
            let expected = model.files(in: .unstaged, fromChanges: repository.index.indexChanges).map(\.path)
            let split = (fileList.unstagedFilesController.arrangedObjects as? [PBChangedFile])?.map(\.path)
            XCTAssertEqual(split, expected, "split tables must use the view model's localized ordering")
            XCTAssertEqual(visibleSectionedPaths(), expected)
        }

        model.searchText = "cafe"
        model.sortOrder = .path
        fileList.applyFilterAndSort()
        let expectedFiltered = ["CAFE-two.swift", "Café.swift"]
        XCTAssertEqual(model.files(in: .unstaged, fromChanges: repository.index.indexChanges).map(\.path), expectedFiltered)
        XCTAssertEqual(
            (fileList.unstagedFilesController.arrangedObjects as? [PBChangedFile])?.map(\.path),
            expectedFiltered
        )
        XCTAssertEqual(visibleSectionedPaths(), expectedFiltered)
    }

    func testStagingDropsRejectOtherRepositoryWindowSources() throws {
        try fixture.write("keep unrelated repository file\n", to: "foreign-drag.txt")
        try fixture.write("staged anchor\n", to: "staged-anchor.txt")
        try fixture.git(["add", "staged-anchor.txt"])
        let pane = try openStagingPane()
        let list = pane.fileListController
        list.setListLayout(.splitTables)
        let files = try XCTUnwrap(list.unstagedFilesController.arrangedObjects as? [PBChangedFile])
        let row = try XCTUnwrap(files.firstIndex { $0.path == "foreign-drag.txt" })
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("GitXForeignStagingDrag"))
        XCTAssertTrue(list.interactionCoordinator.writeRows(with: IndexSet(integer: row), from: list.unstagedTable, to: pasteboard))
        let foreignInfo = DraggingInfoFake(pasteboard: pasteboard)
        foreignInfo.draggingSource = NSTableView()
        XCTAssertEqual(list.interactionCoordinator.validateDrop(foreignInfo, in: list.stagedTable), [])
        let accepted = list.interactionCoordinator.acceptDrop(foreignInfo, in: list.stagedTable)
        XCTAssertFalse(accepted, "A different repository window cannot address this repository by a coincidentally equal filename")
        if accepted {
            XCTAssertTrue(waitForCondition { !repository.index.mutationReconciliationPending })
            try fixture.git(["reset", "--quiet", "HEAD", "--", "foreign-drag.txt"])
            refreshIndex()
        }
        XCTAssertEqual(try fixture.git(["ls-files", "--", "foreign-drag.txt"]), "")
        list.setListLayout(.sectionedList)
        let dragType = NSPasteboard.PasteboardType("GitXStagingSectionedRows")
        pasteboard.declareTypes([dragType], owner: nil)
        pasteboard.setPropertyList([["rawPath": Data("foreign-drag.txt".utf8), "sourceSection": PBStagingListSection.unstaged.rawValue]], forType: dragType)
        let dataSource = try XCTUnwrap(list.sectionedTable.dataSource)
        XCTAssertEqual(dataSource.tableView?(list.sectionedTable, validateDrop: foreignInfo, proposedRow: 0, proposedDropOperation: .on), [])
        let acceptedSectioned = dataSource.tableView?(list.sectionedTable, acceptDrop: foreignInfo, row: 0, dropOperation: .on) ?? true
        XCTAssertFalse(acceptedSectioned)
        if acceptedSectioned {
            XCTAssertTrue(waitForCondition { !repository.index.mutationReconciliationPending })
        }
        XCTAssertEqual(try fixture.git(["ls-files", "--", "foreign-drag.txt"]), "")
    }

    func testSplitDragKeepsRawSelectionAndOmitsUnsafeExternalFilenameExport() throws {
        let label = "export\\xFF.txt"
        try fixture.write("literal external filename\n", to: label)
        let pane = try openStagingPane()
        let list = pane.fileListController
        list.setListLayout(.splitTables)
        let index = repository.index
        let before = index.indexChanges
        let invalid = PBChangedFile(path: label, rawPath: Data(Array("export".utf8) + [0xFF] + Array(".txt".utf8)))
        invalid.hasUnstagedChanges = true
        index.willChangeValue(forKey: "indexChanges")
        index.setValue(NSMutableArray(array: before + [invalid]), forKey: "files")
        index.didChangeValue(forKey: "indexChanges")
        defer {
            index.willChangeValue(forKey: "indexChanges")
            index.setValue(NSMutableArray(array: before), forKey: "files")
            index.didChangeValue(forKey: "indexChanges")
        }
        list.applyFilterAndSort()
        let files = try XCTUnwrap(list.unstagedFilesController.arrangedObjects as? [PBChangedFile])
        let validRow = try XCTUnwrap(files.firstIndex { $0.rawPath == Data(label.utf8) })
        let invalidRow = try XCTUnwrap(files.firstIndex { $0.rawPath == invalid.rawPath })
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("GitXUnsafeExternalFilenameDrag"))
        let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        XCTAssertTrue(list.interactionCoordinator.writeRows(with: IndexSet(integer: validRow), from: list.unstagedTable, to: pasteboard))
        XCTAssertEqual(pasteboard.propertyList(forType: filenamesType) as? [String],
                       try [XCTUnwrap(repository.workingDirectoryURL()).appendingPathComponent(label).path])
        XCTAssertTrue(list.interactionCoordinator.writeRows(with: IndexSet([validRow, invalidRow]), from: list.unstagedTable, to: pasteboard))
        let internalPayload = try XCTUnwrap(pasteboard.propertyList(forType: NSPasteboard.PasteboardType("GitFileChangedType")) as? [[String: Any]])
        XCTAssertEqual(Set(internalPayload.compactMap { $0["rawPath"] as? Data }), Set([Data(label.utf8), invalid.rawPath]))
        XCTAssertNil(pasteboard.propertyList(forType: filenamesType), "A mixed raw selection must not export only its literal display-name sibling")
    }

    func testCommitTableInteractionCoordinatorStagingDragAndFocusFlows() throws {
        try fixture.write("alpha.txt\n", to: "alpha.txt")
        try fixture.write("beta.txt\n", to: "beta.txt")
        let pane = try openStagingPane()
        let fileList = pane.fileListController
        fileList.setListLayout(.splitTables)
        let coordinator = fileList.interactionCoordinator

        let unstaged = fileList.unstagedFilesController
        let staged = fileList.stagedFilesController
        let alpha = try XCTUnwrap(
            (unstaged.arrangedObjects as? [PBChangedFile])?.first { $0.path == "alpha.txt" }
        )
        unstaged.setSelectedObjects([alpha])
        waitForIndexUpdate {
            _ = fileList.perform(
                NSSelectorFromString("fileChangesTableViewDidRequestStagingToggle:"),
                with: fileList.unstagedTable
            )
        }
        XCTAssertTrue(
            (staged.arrangedObjects as? [PBChangedFile])?.contains { $0.path == "alpha.txt" } == true,
            "stageSelectedFiles moves the selection into the staged list"
        )

        let stagedAlpha = try XCTUnwrap(
            (staged.arrangedObjects as? [PBChangedFile])?.first { $0.path == "alpha.txt" }
        )
        staged.setSelectedObjects([stagedAlpha])
        waitForIndexUpdate { coordinator.toggleStaging(for: fileList.stagedTable) }
        XCTAssertFalse(
            (staged.arrangedObjects as? [PBChangedFile])?.contains { $0.path == "alpha.txt" } == true
        )

        let beta = try XCTUnwrap(
            (unstaged.arrangedObjects as? [PBChangedFile])?.first { $0.path == "beta.txt" }
        )
        unstaged.setSelectedObjects([beta])
        let betaRow = try XCTUnwrap(
            (unstaged.arrangedObjects as? [PBChangedFile])?.firstIndex { $0.path == "beta.txt" }
        )
        pumpRunLoop()
        XCTAssertGreaterThan(fileList.unstagedTable.numberOfRows, 0)
        fileList.unstagedTable.selectRowIndexes(IndexSet(integer: betaRow), byExtendingSelection: false)
        pumpRunLoop()
        XCTAssertTrue(fileList.unstagedTable.selectedRowIndexes.contains(betaRow))
        waitForIndexUpdate { coordinator.didDoubleClick(fileList.unstagedTable) }
        XCTAssertTrue(
            (staged.arrangedObjects as? [PBChangedFile])?.contains { $0.path == "beta.txt" } == true,
            "double-click stages the clicked row"
        )

        coordinator.focusTable(fileList.unstagedTable)
        XCTAssertTrue(coordinator.handleCommand(#selector(NSResponder.insertTab(_:))))
        XCTAssertTrue(coordinator.handleCommand(#selector(NSResponder.insertBacktab(_:))))
        XCTAssertFalse(coordinator.handleCommand(#selector(NSResponder.insertNewline(_:))))
        let column = try XCTUnwrap(fileList.unstagedTable.tableColumns.first)
        coordinator.displayCell(NSCell(), for: column, row: 0, in: fileList.unstagedTable)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("GitXStagingCoordinatorTests"))
        pasteboard.clearContents()
        let unstagedRows = IndexSet(integer: 0)
        XCTAssertTrue(
            coordinator.writeRows(with: unstagedRows, from: fileList.unstagedTable, to: pasteboard)
        )
        let info = DraggingInfoFake(pasteboard: pasteboard)
        info.draggingSource = fileList.unstagedTable
        XCTAssertEqual(coordinator.validateDrop(info, in: fileList.stagedTable), .copy)
        waitForIndexUpdate {
            XCTAssertTrue(coordinator.acceptDrop(info, in: fileList.stagedTable))
        }
        XCTAssertTrue(
            waitForCondition { fileList.stagedFileCount == 2 },
            "the dragged unstaged file lands in the staged list"
        )

        let sameSource = DraggingInfoFake(pasteboard: pasteboard)
        sameSource.draggingSource = fileList.unstagedTable
        XCTAssertEqual(
            coordinator.validateDrop(sameSource, in: fileList.unstagedTable),
            [],
            "drags within the same table are rejected"
        )
        let emptyPasteboard = NSPasteboard(name: NSPasteboard.Name("GitXStagingCoordinatorTestsEmpty"))
        emptyPasteboard.clearContents()
        let emptyInfo = DraggingInfoFake(pasteboard: emptyPasteboard)
        emptyInfo.draggingSource = fileList.unstagedTable
        XCTAssertFalse(coordinator.acceptDrop(emptyInfo, in: fileList.stagedTable))

        XCTAssertFalse(
            coordinator.writeRows(with: IndexSet(integer: 99), from: fileList.unstagedTable, to: pasteboard),
            "out-of-range drag rows are rejected"
        )
        let fileChangesType = NSPasteboard.PasteboardType("GitFileChangedType")
        let corruptPasteboard = NSPasteboard(name: NSPasteboard.Name("GitXStagingCoordinatorTestsCorrupt"))
        corruptPasteboard.clearContents()
        corruptPasteboard.declareTypes([fileChangesType], owner: nil)
        corruptPasteboard.setData(Data([0x00, 0x01, 0x02]), forType: fileChangesType)
        let corruptInfo = DraggingInfoFake(pasteboard: corruptPasteboard)
        corruptInfo.draggingSource = fileList.unstagedTable
        XCTAssertFalse(
            coordinator.acceptDrop(corruptInfo, in: fileList.stagedTable),
            "corrupt drag payloads are rejected"
        )
        let staleRowsPasteboard = NSPasteboard(name: NSPasteboard.Name("GitXStagingCoordinatorTestsStale"))
        staleRowsPasteboard.clearContents()
        staleRowsPasteboard.declareTypes([fileChangesType], owner: nil)
        try staleRowsPasteboard.setData(
            NSKeyedArchiver.archivedData(withRootObject: NSIndexSet(index: 99), requiringSecureCoding: true),
            forType: fileChangesType
        )
        let staleInfo = DraggingInfoFake(pasteboard: staleRowsPasteboard)
        staleInfo.draggingSource = fileList.unstagedTable
        XCTAssertFalse(
            coordinator.acceptDrop(staleInfo, in: fileList.stagedTable),
            "drag rows that no longer exist are rejected"
        )

        pumpRunLoop()
        let stagedFiles = staged.arrangedObjects as? [PBChangedFile] ?? []
        staged.setSelectedObjects(stagedFiles)
        fileList.stagedTable.selectRowIndexes(
            IndexSet(integersIn: 0 ..< stagedFiles.count),
            byExtendingSelection: false
        )
        pumpRunLoop()
        XCTAssertTrue(
            coordinator.writeRows(
                with: IndexSet(integer: 0),
                from: fileList.stagedTable,
                to: pasteboard
            )
        )
        let unstageInfo = DraggingInfoFake(pasteboard: pasteboard)
        unstageInfo.draggingSource = fileList.stagedTable
        waitForIndexUpdate {
            XCTAssertTrue(coordinator.acceptDrop(unstageInfo, in: fileList.unstagedTable))
        }
        XCTAssertTrue(
            waitForCondition { fileList.stagedFileCount == 1 },
            "the dragged staged file lands in the unstaged list"
        )
        XCTAssertTrue(waitForCondition {
            fileList.unstagedTable.numberOfRows == 1
                && (unstaged.arrangedObjects as? [PBChangedFile])?.count == 1
        }, "the returned unstaged row is ready before focusing it")
        coordinator.focusTable(fileList.unstagedTable)
        XCTAssertTrue(waitForCondition {
            (unstaged.selectedObjects as? [PBChangedFile])?.count == 1
        }, "the staging toggle requires an observable unstaged selection")

        waitForIndexUpdate {
            coordinator.toggleStaging(for: fileList.unstagedTable)
        }
        let remainingStagedFiles = staged.arrangedObjects as? [PBChangedFile] ?? []
        staged.setSelectedObjects(remainingStagedFiles)
        fileList.stagedTable.selectRowIndexes(
            IndexSet(integersIn: 0 ..< remainingStagedFiles.count),
            byExtendingSelection: false
        )
        pumpRunLoop()
        waitForIndexUpdate { coordinator.didDoubleClick(fileList.stagedTable) }
        XCTAssertTrue(
            waitForCondition { fileList.stagedFileCount == 0 },
            "double-clicking staged rows unstages them"
        )
    }

    func testSectionedDragPayloadsOnlyMutateCurrentCrossSectionEntries() throws {
        try fixture.write("staged only\n", to: "staged-only.txt")
        try fixture.write("indexed portion\n", to: "partial.txt")
        try fixture.git(["add", "staged-only.txt", "partial.txt"])
        try fixture.write("indexed portion\nworktree portion\n", to: "partial.txt")
        try fixture.write("unstaged only\n", to: "unstaged-only.txt")

        let pane = try openStagingPane()
        let fileList = pane.fileListController
        fileList.setListLayout(.sectionedList)
        let table = fileList.sectionedTable
        let dataSource = try XCTUnwrap(table.dataSource)
        let dragType = NSPasteboard.PasteboardType("GitXStagingSectionedRows")

        func rows(for path: String) -> [Int] {
            (0 ..< table.numberOfRows).filter { row in
                (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? PBStagingFileCellView)?
                    .pathField.stringValue == path
            }
        }
        func writeDrag(row: Int, name: String) throws -> NSPasteboard {
            let pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
            pasteboard.clearContents()
            let selector = NSSelectorFromString("tableView:writeRowsWithIndexes:toPasteboard:")
            typealias WriteRows = @convention(c) (
                AnyObject,
                Selector,
                NSTableView,
                NSIndexSet,
                NSPasteboard
            ) -> Bool
            // swift6-safety-justification: The Objective-C NSTableView data-source selector has this exact object-only ABI.
            let writeRows = unsafeBitCast(fileList.method(for: selector), to: WriteRows.self)
            XCTAssertTrue(writeRows(fileList, selector, table, NSIndexSet(index: row), pasteboard))
            return pasteboard
        }
        func validate(_ pasteboard: NSPasteboard, targetRow: Int) -> NSDragOperation {
            let info = DraggingInfoFake(pasteboard: pasteboard)
            info.draggingSource = table
            return dataSource.tableView?(
                table,
                validateDrop: info,
                proposedRow: targetRow,
                proposedDropOperation: .above
            ) ?? []
        }
        func accept(_ pasteboard: NSPasteboard, targetRow: Int) -> Bool {
            let info = DraggingInfoFake(pasteboard: pasteboard)
            info.draggingSource = table
            return dataSource.tableView?(
                table,
                acceptDrop: info,
                row: targetRow,
                dropOperation: .above
            ) ?? false
        }

        let partialRows = rows(for: "partial.txt")
        XCTAssertEqual(partialRows.count, 2)
        let stagedPartialRow = try XCTUnwrap(partialRows.min())
        let unstagedPartialRow = try XCTUnwrap(partialRows.max())
        let sameSectionDrag = try writeDrag(row: stagedPartialRow, name: "GitXSectionedSameSection")
        let encoded = try XCTUnwrap(sameSectionDrag.propertyList(forType: dragType) as? [[String: Any]])
        XCTAssertEqual(encoded.first?["rawPath"] as? Data, Data("partial.txt".utf8))
        XCTAssertEqual(encoded.first?["sourceSection"] as? Int, PBStagingListSection.staged.rawValue)
        let indexedPartial = try fixture.git(["show", ":partial.txt"])
        XCTAssertEqual(validate(sameSectionDrag, targetRow: 0), [])
        XCTAssertFalse(accept(sameSectionDrag, targetRow: 0))
        XCTAssertEqual(try fixture.git(["show", ":partial.txt"]), indexedPartial)
        XCTAssertEqual(
            try fixture.git(["status", "--porcelain", "--", "partial.txt"])
                .trimmingCharacters(in: .whitespacesAndNewlines),
            "AM partial.txt"
        )

        let unstagedRow = try XCTUnwrap(rows(for: "unstaged-only.txt").first)
        let stageDrag = try writeDrag(row: unstagedRow, name: "GitXSectionedStage")
        XCTAssertEqual(validate(stageDrag, targetRow: 0), .copy)
        waitForIndexUpdate {
            XCTAssertTrue(accept(stageDrag, targetRow: 0))
        }
        XCTAssertFalse(try fixture.git(["ls-files", "--stage", "--", "unstaged-only.txt"]).isEmpty)

        let stagedOnlyRow = try XCTUnwrap(rows(for: "staged-only.txt").first)
        let unstageDrag = try writeDrag(row: stagedOnlyRow, name: "GitXSectionedUnstage")
        XCTAssertEqual(validate(unstageDrag, targetRow: unstagedPartialRow), .copy)
        waitForIndexUpdate {
            XCTAssertTrue(accept(unstageDrag, targetRow: unstagedPartialRow))
        }
        XCTAssertTrue(try fixture.git(["ls-files", "--stage", "--", "staged-only.txt"]).isEmpty)

        let mixedPasteboard = NSPasteboard(name: NSPasteboard.Name("GitXSectionedMixed"))
        mixedPasteboard.clearContents()
        mixedPasteboard.declareTypes([dragType], owner: nil)
        mixedPasteboard.setPropertyList(
            [
                ["rawPath": Data("unstaged-only.txt".utf8), "sourceSection": PBStagingListSection.staged.rawValue],
                ["rawPath": Data("staged-only.txt".utf8), "sourceSection": PBStagingListSection.unstaged.rawValue],
                ["rawPath": Data("staged-only.txt".utf8), "sourceSection": PBStagingListSection.unstaged.rawValue],
                ["rawPath": Data("stale.txt".utf8), "sourceSection": PBStagingListSection.unstaged.rawValue],
            ],
            forType: dragType
        )
        XCTAssertTrue(waitForCondition { validate(mixedPasteboard, targetRow: 0) == .copy })
        waitForIndexUpdate {
            XCTAssertTrue(accept(mixedPasteboard, targetRow: 0))
        }
        XCTAssertFalse(try fixture.git(["ls-files", "--stage", "--", "staged-only.txt"]).isEmpty)

        for (name, propertyList) in [
            ("Empty", [] as [[String: Any]]),
            ("Malformed", [["rawPath": Data("partial.txt".utf8), "sourceSection": 0, "extra": true]]),
        ] {
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("GitXSectioned\(name)"))
            pasteboard.clearContents()
            pasteboard.declareTypes([dragType], owner: nil)
            pasteboard.setPropertyList(propertyList, forType: dragType)
            XCTAssertEqual(validate(pasteboard, targetRow: 0), [])
            XCTAssertFalse(accept(pasteboard, targetRow: 0))
        }
    }

    func testMatchingCompletedRefreshReleasesMutationPendingWithoutWaitingForGlobalIdle() throws {
        refreshIndex()
        let index = repository.index
        let generation = try XCTUnwrap(index.value(forKey: "mutationGeneration") as? NSNumber).uintValue + 1
        index.setValue(generation, forKey: "mutationGeneration")
        index.setValue(true, forKey: "mutationReconciliationPending")
        let updated = expectation(forNotification: Notification.Name(PBGitIndexIndexUpdated), object: index)
        index.applyRefreshResult(PBIndexRefreshResult(staged: nil, unstaged: nil, untracked: nil, mutationGeneration: generation))
        wait(for: [updated], timeout: 3)
        XCTAssertTrue(waitForCondition { !index.mutationReconciliationPending }, "A settled failure publishes preserved snapshots and releases this mutation independently of global idle")
    }

    func testWindowAmendIsUnavailableWithoutARepository() {
        let controller = PBGitWindowController()
        let item = NSMenuItem(title: "Amend", action: NSSelectorFromString("toggleAmendCommit:"), keyEquivalent: "")
        XCTAssertFalse(controller.validateMenuItem(item))
        controller.toggleAmendCommit(self)
    }

    func testWindowAmendAndCommitShortcutsRejectAnActiveSubmission() throws {
        try fixture.write("submission fixture\n", to: "submission-fixture.txt")
        try fixture.git(["add", "submission-fixture.txt"])
        let pane = try openStagingPane()
        pane.commitMessageView.string = "Eligibility fixture"
        let finished = expectation(forNotification: Notification.Name(PBGitIndexFinishedCommit), object: repository.index)
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        let amend = NSMenuItem(title: "Amend", action: NSSelectorFromString("toggleAmendCommit:"), keyEquivalent: "")
        XCTAssertFalse(windowController.validateMenuItem(amend))
        for action in ["commit:", "forceCommit:"] {
            XCTAssertFalse(pane.validate(NSMenuItem(title: action, action: NSSelectorFromString(action), keyEquivalent: "")))
        }
        let originalAmend = repository.index.isAmend
        windowController.toggleAmendCommit(self)
        XCTAssertEqual(repository.index.isAmend, originalAmend)
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        repository.index.commit(withMessage: "Rejected late request", andVerify: false)
        XCTAssertTrue(historyController.status?.contains("already") == true)
        wait(for: [finished], timeout: 10)
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
    }

    func testHookRetryPreservesAmendModeParentsAndOriginalMessage() throws {
        let parents = try fixture.git(["show", "-s", "--format=%P", "HEAD"]).trimmingCharacters(in: .newlines)
        try fixture.write("amend fixture\n", to: "amend-retry.txt")
        try fixture.git(["add", "amend-retry.txt"])
        let pane = try openStagingPane()
        waitForIndexUpdate { repository.index.isAmend = true }
        let hook = URL(fileURLWithPath: fixture.path).appendingPathComponent(".git/hooks/pre-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        pane.commitMessageView.string = "Captured amend request"
        let rejected = expectation(forNotification: Notification.Name(PBGitIndexCommitHookFailed), object: repository.index)
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        wait(for: [rejected], timeout: 10)
        XCTAssertTrue(repository.index.submissionActive)
        XCTAssertTrue(repository.index.awaitingHookDecision)
        XCTAssertFalse(pane.commitMessageView.isEditable)
        windowController.toggleAmendCommit(self)
        XCTAssertTrue(repository.index.isAmend)
        pane.commitMessageView.string = "Programmatic composer replacement"
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Staging-Retained-Hook-Decision")
        let completed = expectation(forNotification: Notification.Name(PBGitIndexFinishedCommit), object: repository.index)
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        try XCTUnwrap(stub.hookFailureRetryHandlers.last)()
        wait(for: [completed], timeout: 10)
        XCTAssertEqual(try fixture.git(["log", "-1", "--pretty=%s"]).trimmingCharacters(in: .newlines), "Captured amend request")
        XCTAssertEqual(try fixture.git(["show", "-s", "--format=%P", "HEAD"]).trimmingCharacters(in: .newlines), parents)
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
        XCTAssertFalse(repository.index.submissionActive)
    }

    func testMixedStageUnstageUsesOneGenerationAndUnstageWinsForAnOverlappingFile() throws {
        try fixture.write("mixed first\n", to: "mixed.txt")
        let pane = try openStagingPane()
        let index = repository.index
        let file = try XCTUnwrap(index.indexChanges.first { $0.path == "mixed.txt" })
        let generation = try XCTUnwrap(index.value(forKey: "mutationGeneration") as? NSNumber).uintValue
        let revision = index.snapshotRevision
        waitForIndexUpdate { XCTAssertTrue(index.stageFiles([file], unstageFiles: [file])) }
        XCTAssertEqual(try XCTUnwrap(index.value(forKey: "mutationGeneration") as? NSNumber).uintValue, generation + 1)
        XCTAssertGreaterThan(index.snapshotRevision, revision)
        XCTAssertFalse(file.hasStagedChanges)
        XCTAssertTrue(file.hasUnstagedChanges)
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertEqual(pane.fileListController.stagedFileCount, 0)
    }

    func testHookFailureLeavesHEADUnchangedAndAllowsAFreshSubmissionAfterCancellation() throws {
        try fixture.write("hook fixture\n", to: "hook-fixture.txt")
        try fixture.git(["add", "hook-fixture.txt"])
        let pane = try openStagingPane()
        let hook = URL(fileURLWithPath: fixture.path).appendingPathComponent(".git/hooks/pre-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\necho rejected >&2\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let before = try fixture.git(["rev-parse", "HEAD"])
        pane.commitMessageView.string = "Original rejected request"
        let rejected = expectation(forNotification: Notification.Name(PBGitIndexCommitHookFailed), object: repository.index)
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        wait(for: [rejected], timeout: 10)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), before)
        XCTAssertFalse(pane.commitMessageView.isEditable)
        XCTAssertTrue(repository.index.awaitingHookDecision)
        try XCTUnwrap((windowController as? HistoryWindowController)?.hookFailureCancelHandlers.last)()
        XCTAssertFalse(repository.index.submissionActive)
        XCTAssertTrue(pane.commitMessageView.isEditable)
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
        try FileManager.default.removeItem(at: hook)
        pane.commitMessageView.string = "Fresh accepted request"
        let accepted = expectation(forNotification: Notification.Name(PBGitIndexFinishedCommit), object: repository.index)
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        wait(for: [accepted], timeout: 10)
        XCTAssertEqual(try fixture.git(["log", "-1", "--pretty=%s"]).trimmingCharacters(in: .newlines), "Fresh accepted request")
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
    }

    func testStagingPaneCommitWorkflowComposerAndNotifications() throws {
        try fixture.write("compose body\n", to: "compose.txt")
        try fixture.git(["add", "compose.txt"])
        let pane = try openStagingPane()
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        let messageView = pane.commitMessageView

        messageView.string = ""
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        XCTAssertEqual(stub.shownMessages.last?.message, "Missing commit message")

        messageView.string = "Subject line"
        pane.perform(NSSelectorFromString("signOff:"), with: nil)
        XCTAssertTrue(
            messageView.string.contains("Signed-off-by: GitX Tests <gitx-tests@example.invalid>"),
            "sign-off appends the configured author: \(messageView.string)"
        )

        let hooksDirectory = URL(fileURLWithPath: fixture.path).appendingPathComponent(".git/hooks")
        let prepareHook = hooksDirectory.appendingPathComponent("prepare-commit-msg")
        try FileManager.default.createDirectory(at: hooksDirectory, withIntermediateDirectories: true)
        try "#!/bin/sh\necho \"prepared subject\" > \"$1\"\n".write(to: prepareHook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: prepareHook.path)
        pane.perform(NSSelectorFromString("prepareCommitMessage:"), with: nil)
        XCTAssertTrue(messageView.string.contains("prepared subject"))
        try FileManager.default.removeItem(at: prepareHook)

        let initialHead = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        messageView.string = "Staging pane commit"
        let committed = expectation(
            forNotification: NSNotification.Name(PBGitIndexFinishedCommit),
            object: repository.index
        )
        pane.perform(NSSelectorFromString("commit:"), with: nil)
        wait(for: [committed], timeout: 20)
        XCTAssertTrue(
            waitForCondition(timeout: 20) {
                !self.repository.index.mutationReconciliationPending && self.repository.index.indexChanges.isEmpty
            },
            "commit retries await the accepted clean index and re-enabled controls"
        )
        let newHead = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertNotEqual(newHead, initialHead)
        XCTAssertEqual(messageView.string, "", "a successful commit clears the composer")
        XCTAssertEqual(
            try fixture.git(["log", "-1", "--pretty=%s"]).trimmingCharacters(in: .whitespacesAndNewlines),
            "Staging pane commit"
        )

        NotificationCenter.default.post(
            name: NSNotification.Name(PBGitIndexCommitFailed),
            object: repository.index,
            userInfo: ["description": "synthetic failure"]
        )
        XCTAssertEqual(stub.shownMessages.last?.message, "Commit failed")
        XCTAssertEqual(stub.shownMessages.last?.info, "synthetic failure")

        NotificationCenter.default.post(
            name: NSNotification.Name(PBGitIndexCommitHookFailed),
            object: repository.index,
            userInfo: ["description": "synthetic hook failure"]
        )
        XCTAssertEqual(stub.shownMessages.last?.message, "Commit hook failed")
        let retry = try XCTUnwrap(stub.hookFailureRetryHandlers.last)
        retry()
        XCTAssertEqual(
            stub.shownMessages.last?.message,
            "No changes to commit",
            "retrying with a clean tree walks the force-commit validation path"
        )

        historyController.selectUncommittedChanges()
        pumpRunLoop(for: 0.5)
        XCTAssertFalse(
            historyController.uncommittedChangesSelected,
            "selecting uncommitted changes on a clean repository degrades to plain history"
        )
        historyController.perform(
            NSSelectorFromString("applicationDidBecomeActive:"),
            with: NSNotification(name: NSApplication.didBecomeActiveNotification, object: nil)
        )

        let amendMenu = NSMenuItem(title: "Amend", action: NSSelectorFromString("toggleAmendCommit:"), keyEquivalent: "")
        XCTAssertTrue(waitForCondition(timeout: 20) { stub.validateMenuItem(amendMenu) })
        waitForIndexUpdate {
            stub.toggleAmendCommit(self)
        }
        XCTAssertTrue(repository.index.isAmend)
        XCTAssertTrue(
            messageView.string.contains("Staging pane commit"),
            "amend repopulates the composer with the last commit message"
        )
        XCTAssertTrue(historyController.uncommittedChangesSelected == false || pane.view.isHidden == false)
        XCTAssertTrue(waitForCondition(timeout: 20) { pane.validate(amendMenu) })
        waitForIndexUpdate {
            pane.perform(NSSelectorFromString("toggleAmendCommit:"), with: nil)
        }
        XCTAssertFalse(repository.index.isAmend)
    }

    #if DEBUG
        func testQueuedWriterObservationsDoNotRefreshClosedStagingControls() throws {
            try fixture.write("staged writer fixture\n", to: "nested/tracked.txt")
            try fixture.git(["add", "nested/tracked.txt"])
            try fixture.write("staged writer fixture\nworking edit\n", to: "nested/tracked.txt")
            let pane = try openStagingPane()
            pane.fileListController.setListLayout(.sectionedList)
            let table = pane.fileListController.sectionedTable
            let headers = (0 ..< table.numberOfRows).compactMap {
                table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? PBStagingSectionHeaderView
            }
            let unstaged = try XCTUnwrap(headers.first { $0.masterCheckbox.tag == 0 }).masterCheckbox
            let amend = try XCTUnwrap(controls(in: pane.view).compactMap { $0 as? NSButton }.first { $0.title == "Amend" })
            XCTAssertTrue(waitForCondition { amend.isEnabled && unstaged.isEnabled })
            PBIndexWriterCommandTestHarness.holdWriter(repository: repository) {
                // Scheduling has queued both pending and active observations,
                // but this main-thread closure has not delivered either yet.
                pane.closeView()
                XCTAssertTrue(amend.isEnabled)
                XCTAssertTrue(unstaged.isEnabled)
                self.pumpRunLoop()
                XCTAssertTrue(amend.isEnabled, "A queued delivery must not refresh the closed composer")
                XCTAssertTrue(unstaged.isEnabled, "A queued delivery must not refresh the closed file list")
            }
            XCTAssertTrue(waitForCondition { self.indexIsQuiescent(self.repository.index) })
        }

        func testStagingControlsRecoverAfterAWriterWithoutAnIndexPublication() throws {
            try fixture.write("staged writer fixture\n", to: "nested/tracked.txt")
            try fixture.git(["add", "nested/tracked.txt"])
            let pane = try openStagingPane()
            let controller = try XCTUnwrap(windowController as? HistoryWindowController)
            let message = "Preserve busy composer contents\n\nOriginal body"
            pane.commitMessageView.string = message
            let initialHead = try fixture.git(["rev-parse", "HEAD"])
            let buttons = controls(in: pane.view).compactMap { $0 as? NSButton }
            let amend = try XCTUnwrap(buttons.first { $0.title == "Amend" })
            let commit = try XCTUnwrap(buttons.first { $0.title == "Commit" })
            XCTAssertTrue(waitForCondition { amend.isEnabled && commit.isEnabled })
            XCTAssertTrue(PBIndexWriterCommandTestHarness.allowsMutation(index: repository.index), "Idle admission must agree with the enabled staging controls")
            PBIndexWriterCommandTestHarness.holdWriter(repository: repository) {
                XCTAssertFalse(self.indexIsQuiescent(self.repository.index), "Admission reads the writer directly, including before async KVO counts arrive")
                XCTAssertFalse(PBIndexWriterCommandTestHarness.allowsMutation(index: self.repository.index), "Admission must reject an owned writer before its queued UI observations arrive")
                XCTAssertTrue(self.waitForCondition { !amend.isEnabled && !commit.isEnabled })
                let previousMessages = controller.shownMessages.count
                self.repository.index.commit(withMessage: message, andVerify: false)
                XCTAssertTrue(self.waitForCondition(timeout: 3) { controller.shownMessages.count > previousMessages })
                XCTAssertEqual(controller.shownMessages.last?.message, "Commit failed")
                XCTAssertTrue(controller.shownMessages.last?.info.contains("Another operation owns the Git index") == true)
                XCTAssertEqual(pane.commitMessageView.string, message)
                XCTAssertFalse(commit.isEnabled)
                XCTAssertEqual(try? self.fixture.git(["rev-parse", "HEAD"]), initialHead)
                do { try self.attachScreenshot(of: pane.view, named: "Staging-Busy-Commit-Refused") }
                catch { XCTFail("Busy staging diagnostic capture failed: \(error)") }
            }
            XCTAssertTrue(waitForCondition { amend.isEnabled && commit.isEnabled })
            XCTAssertTrue(PBIndexWriterCommandTestHarness.allowsMutation(index: repository.index), "Writer release must restore admission without an index publication")
            XCTAssertEqual(pane.commitMessageView.string, message)
            try attachScreenshot(of: pane.view, named: "Staging-Busy-Commit-Recovered")
        }
    #endif

    func testStagingPaneTeardownUnbindsAmendAndSuccessfulCompletionClearsBusyState() throws {
        try fixture.write("lifecycle\n", to: "lifecycle.txt")
        let pane = try openStagingPane()
        let amendButton = try XCTUnwrap(
            controls(in: pane.view)
                .compactMap { $0 as? NSButton }
                .first { $0.title == "Amend" }
        )
        XCTAssertNotNil(amendButton.infoForBinding(.value))

        historyController.isBusy = true
        NotificationCenter.default.post(
            name: NSNotification.Name(PBGitIndexFinishedCommit),
            object: repository.index,
            userInfo: ["description": "Commit finished"]
        )
        XCTAssertFalse(historyController.isBusy)

        pane.closeView()
        XCTAssertNil(amendButton.infoForBinding(.value))
    }

    func testStagingPaneMenusAndViewOptions() throws {
        try fixture.write("modify me\n", to: "nested/tracked.txt")
        try fixture.write("junk\n", to: "junk.txt")
        try fixture.write("ignored candidate\n", to: "ignore-me.txt")
        try fixture.write("staged\n", to: "staged.txt")
        try fixture.git(["add", "staged.txt"])
        let pane = try openStagingPane()
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        let fileList = pane.fileListController
        fileList.setListLayout(.splitTables)
        let unstaged = fileList.unstagedFilesController
        let staged = fileList.stagedFilesController
        unstaged.setSelectedObjects(
            (unstaged.arrangedObjects as? [PBChangedFile])?.filter { $0.path == "nested/tracked.txt" } ?? []
        )
        staged.setSelectedObjects(staged.arrangedObjects as? [PBChangedFile] ?? [])

        for menu in [fileList.unstagedTable.menu, fileList.stagedTable.menu, fileList.sectionedTable.menu] {
            try pane.perform(NSSelectorFromString("menuNeedsUpdate:"), with: XCTUnwrap(menu))
        }

        let contextItem = NSMenuItem()
        contextItem.tag = 6
        pane.perform(NSSelectorFromString("changeContextLines:"), with: contextItem)
        XCTAssertEqual(pane.diffPaneController.contextLines, 6)
        contextItem.tag = 3
        pane.perform(NSSelectorFromString("changeContextLines:"), with: contextItem)

        let layoutItem = NSMenuItem()
        layoutItem.tag = PBStagingListLayout.sectionedList.rawValue
        pane.perform(NSSelectorFromString("changeListLayout:"), with: layoutItem)
        XCTAssertEqual(fileList.layout, .sectionedList)
        let delegate = try XCTUnwrap(pane.commitMessageView.delegate)
        _ = delegate.textView?(pane.commitMessageView, doCommandBy: #selector(NSResponder.insertTab(_:)))
        layoutItem.tag = PBStagingListLayout.splitTables.rawValue
        pane.perform(NSSelectorFromString("changeListLayout:"), with: layoutItem)
        _ = delegate.textView?(pane.commitMessageView, doCommandBy: #selector(NSResponder.insertBacktab(_:)))

        let sortPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        sortPopup.addItem(withTitle: "status")
        sortPopup.lastItem?.tag = PBStagingFileSortOrder.status.rawValue
        sortPopup.selectItem(withTag: PBStagingFileSortOrder.status.rawValue)
        pane.perform(NSSelectorFromString("sortOrderChanged:"), with: sortPopup)
        XCTAssertEqual(PBApplicationSettings.stagingFileSortOrder, .status)
        sortPopup.addItem(withTitle: "path")
        sortPopup.lastItem?.tag = PBStagingFileSortOrder.path.rawValue
        sortPopup.selectItem(withTag: PBStagingFileSortOrder.path.rawValue)
        pane.perform(NSSelectorFromString("sortOrderChanged:"), with: sortPopup)
        XCTAssertEqual(PBApplicationSettings.stagingFileSortOrder, .path)

        let amendItem = NSMenuItem(title: "Amend", action: NSSelectorFromString("toggleAmendCommit:"), keyEquivalent: "")
        _ = stub.validateMenuItem(amendItem)
        let uncommittedItem = NSMenuItem(title: "Uncommitted", action: NSSelectorFromString("showUncommittedChanges:"), keyEquivalent: "")
        _ = stub.validateMenuItem(uncommittedItem)
        let historyItem = NSMenuItem(title: "History", action: NSSelectorFromString("showHistoryView:"), keyEquivalent: "")
        _ = stub.validateMenuItem(historyItem)

        let webController = try XCTUnwrap(
            historyController.value(forKey: "webHistoryController") as? PBWebHistoryController
        )
        webController.refreshDisplayedContent()
        pumpRunLoop()

        webController.setValue(nil, forKey: "historyController")
        _ = webController.beginContentGeneration()
        let undecorated = webController.sections(
            [[PBNativeSectionTextKey: "diff"]],
            applyingDiffLayout: 0
        )
        XCTAssertEqual(undecorated.first?[PBNativeSectionSuppressionPatternsKey] as? [String], [])

        webController.setValue(historyController, forKey: "historyController")
        try fixture.git([
            "config",
            "gitx.diffSuppressionPatterns",
            " ^generated/ \n# note\n\n.*\\.lock$ ",
        ])
        _ = webController.beginContentGeneration()
        let configured = webController.sections(
            [[PBNativeSectionTextKey: "diff"]],
            applyingDiffLayout: 1
        )
        XCTAssertEqual(
            configured.first?[PBNativeSectionSuppressionPatternsKey] as? [String],
            ["^generated/", #".*\.lock$"#]
        )
    }

    func testStagingPaneFileActions() throws {
        try fixture.write("modify me\n", to: "nested/tracked.txt")
        try fixture.write("junk\n", to: "junk.txt")
        try fixture.write("ignored candidate\n", to: "ignore-me.txt")
        try fixture.write("staged\n", to: "staged.txt")
        try fixture.git(["add", "staged.txt"])
        let pane = try openStagingPane()
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)
        let fileList = pane.fileListController
        fileList.setListLayout(.splitTables)
        let unstaged = fileList.unstagedFilesController
        let staged = fileList.stagedFilesController

        // Selecting in the staged table above cleared the unstaged selection
        // (split-table selections are mutually exclusive); re-select before
        // staging.
        unstaged.setSelectedObjects(
            (unstaged.arrangedObjects as? [PBChangedFile])?.filter { $0.path == "nested/tracked.txt" } ?? []
        )
        waitForIndexUpdate { pane.perform(NSSelectorFromString("stageFiles:"), with: nil) }
        XCTAssertTrue(
            (staged.arrangedObjects as? [PBChangedFile])?.contains { $0.path == "nested/tracked.txt" } == true
        )
        staged.setSelectedObjects(
            (staged.arrangedObjects as? [PBChangedFile])?.filter { $0.path == "nested/tracked.txt" } ?? []
        )
        waitForIndexUpdate { pane.perform(NSSelectorFromString("unstageFiles:"), with: nil) }

        unstaged.setSelectedObjects(
            (unstaged.arrangedObjects as? [PBChangedFile])?.filter { $0.path == "nested/tracked.txt" } ?? []
        )
        waitForIndexUpdate { pane.perform(NSSelectorFromString("discardFilesForcibly:"), with: nil) }
        XCTAssertEqual(
            try fixture.git(["status", "--porcelain", "--", "nested/tracked.txt"]).trimmingCharacters(in: .whitespacesAndNewlines),
            "",
            "forcible discard restores the tracked file"
        )

        let confirmations = stub.confirmationCount
        try fixture.write("discard me\n", to: "nested/tracked.txt")
        refreshIndex()
        XCTAssertTrue(waitForCondition(timeout: 20) {
            (unstaged.arrangedObjects as? [PBChangedFile])?.contains { $0.path == "nested/tracked.txt" } == true
        }, "the refreshed staging presentation contains the newly modified file")
        let modified = try XCTUnwrap(
            (unstaged.arrangedObjects as? [PBChangedFile])?.first { $0.path == "nested/tracked.txt" }
        )
        XCTAssertTrue(unstaged.setSelectedObjects([modified]))
        waitForIndexUpdate { pane.perform(NSSelectorFromString("discardFiles:"), with: nil) }
        XCTAssertTrue(waitForCondition { stub.confirmationCount > confirmations }, "plain discard confirms first")
        XCTAssertTrue(waitForCondition { !self.repository.index.mutationReconciliationPending })
        XCTAssertEqual(
            try fixture.git(["status", "--porcelain", "--", "nested/tracked.txt"]).trimmingCharacters(in: .whitespacesAndNewlines),
            "",
            "plain discard restores the tracked file"
        )

        unstaged.setSelectedObjects(
            (unstaged.arrangedObjects as? [PBChangedFile])?.filter { $0.path == "ignore-me.txt" } ?? []
        )
        let ignoreItem = NSMenuItem()
        waitForIndexUpdate { pane.perform(NSSelectorFromString("ignoreFiles:"), with: ignoreItem) }
        let gitignore = URL(fileURLWithPath: fixture.path).appendingPathComponent(".gitignore")
        XCTAssertTrue(
            (try? String(contentsOf: gitignore, encoding: .utf8))?.contains("ignore-me.txt") == true
        )

        unstaged.setSelectedObjects(
            (unstaged.arrangedObjects as? [PBChangedFile])?.filter { $0.path == "junk.txt" } ?? []
        )
        let trashItem = NSMenuItem()
        waitForIndexUpdate { pane.perform(NSSelectorFromString("moveToTrash:"), with: trashItem) }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: URL(fileURLWithPath: fixture.path).appendingPathComponent("junk.txt").path),
            "move to trash removes the working-tree file"
        )
    }

    func testStagingPaneCommitMessageDropRewritesRepositoryPaths() throws {
        try fixture.write("staged\n", to: "staged.txt")
        try fixture.git(["add", "staged.txt"])
        let pane = try openStagingPane()
        XCTAssertTrue(pane.paneFirstResponder === pane.commitMessageView)

        let dragPasteboard = NSPasteboard(name: NSPasteboard.Name("GitXStagingMessageDrag"))
        dragPasteboard.clearContents()
        let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        dragPasteboard.declareTypes([filenamesType], owner: nil)
        let workingDirectory = repository.workingDirectory() ?? fixture.path
        let similarlyPrefixedDirectory = workingDirectory + "-backup"
        let externalPath = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("external.txt")
            .path
        dragPasteboard.setPropertyList(
            [
                (workingDirectory as NSString).appendingPathComponent("staged.txt"),
                workingDirectory,
                (similarlyPrefixedDirectory as NSString).appendingPathComponent("outside.txt"),
                externalPath,
            ],
            forType: filenamesType
        )
        pane.commitMessageView.string = ""
        _ = pane.commitMessageView.performDragOperation(DraggingInfoFake(pasteboard: dragPasteboard))
        let rewritten = dragPasteboard.readObjects(forClasses: [NSString.self], options: nil) as? [String]
        XCTAssertEqual(
            rewritten,
            [
                "staged.txt",
                workingDirectory,
                (similarlyPrefixedDirectory as NSString).appendingPathComponent("outside.txt"),
                externalPath,
            ],
            "only files contained by the repository are rewritten to relative paths"
        )

        pane.commitMessageView.repository = nil
        dragPasteboard.clearContents()
        dragPasteboard.declareTypes([filenamesType], owner: nil)
        dragPasteboard.setPropertyList([externalPath], forType: filenamesType)
        _ = pane.commitMessageView.performDragOperation(DraggingInfoFake(pasteboard: dragPasteboard))

        let remainingPaths = dragPasteboard.readObjects(forClasses: [NSString.self], options: nil) as? [String]
        XCTAssertEqual(remainingPaths, [], "a detached text view leaves the file drop to AppKit")
    }

    func testStagingPaneHistoryAndWindowMenuRouting() throws {
        try fixture.write("working tree\n", to: "menu-routing.txt")
        _ = try openStagingPane()
        let stub = try XCTUnwrap(windowController as? HistoryWindowController)

        let regularCommit = try XCTUnwrap(loadedCommits().first)
        historyController.commitController.setSelectedObjects([regularCommit])
        historyController.updateKeys()
        historyController.selectUncommittedChanges()
        pumpRunLoop()
        XCTAssertTrue(
            historyController.uncommittedChangesSelected,
            "selecting uncommitted changes with the row present selects it directly"
        )

        historyController.selectedCommitDetailsIndex = 1
        historyController.updateKeys()
        try fixture.write("tree refresh\n", to: "nested/tracked.txt")
        refreshIndex()
        historyController.updateUncommittedChanges()
        historyController.selectedCommitDetailsIndex = 0
        historyController.updateKeys()
        XCTAssertTrue(historyController.uncommittedChangesSelected)
        XCTAssertNotNil(stub.window)
    }

    func testStagingPaneReplacesDetailViewForWorkingStateRow() throws {
        let previousLayout = PBApplicationSettings.stagingListLayout
        PBApplicationSettings.stagingListLayout = .sectionedList
        defer { PBApplicationSettings.stagingListLayout = previousLayout }

        try fixture.write("staged addition\n", to: "staged-addition.txt")
        try fixture.git(["add", "staged-addition.txt"])
        try fixture.write("tracked modification\n", to: "nested/tracked.txt")
        try fixture.write("brand new\n", to: "untracked.txt")
        refreshIndex()
        historyController.updateUncommittedChanges()

        let workingState = try XCTUnwrap(
            historyController.commitController.value(forKey: "pinnedObject") as? PBUncommittedChanges
        )
        historyController.selectedCommitDetailsIndex = 0
        historyController.commitController.setSelectedObjects([workingState])
        historyController.updateKeys()
        pumpRunLoop()

        let pane = try XCTUnwrap(
            historyController.value(forKey: "stagingViewController") as? PBStagingViewController,
            "selecting the working-state row in Detail mode must create the staging pane"
        )
        XCTAssertNotNil(pane.view.superview)
        XCTAssertFalse(pane.view.isHidden)
        let webView = try XCTUnwrap(
            (historyController.value(forKey: "webHistoryController") as? NSObject)?.value(forKey: "view") as? NSView
        )
        XCTAssertTrue(webView.isHidden, "the detail web view hides while the staging pane is shown")

        let fileList = pane.fileListController
        XCTAssertEqual(fileList.unstagedTable.accessibilityIdentifier(), "UnstagedFiles")
        XCTAssertEqual(fileList.stagedTable.accessibilityIdentifier(), "StagedFiles")
        XCTAssertEqual(fileList.unstagedTable.tag, 0)
        XCTAssertEqual(fileList.stagedTable.tag, 1)
        XCTAssertEqual(pane.commitMessageView.accessibilityIdentifier(), "CommitMessage")
        XCTAssertEqual(fileList.stagedFileCount, 1)
        let unstagedPaths = (fileList.unstagedFilesController.arrangedObjects as? [PBChangedFile])?.map(\.path)
        XCTAssertEqual(unstagedPaths, ["nested/tracked.txt", "untracked.txt"])

        let untracked = try XCTUnwrap(
            (fileList.unstagedFilesController.arrangedObjects as? [PBChangedFile])?
                .first { $0.path == "untracked.txt" }
        )
        fileList.unstagedFilesController.setSelectedObjects([untracked])
        XCTAssertTrue(waitForCondition {
            let rendered = pane.diffPaneController.contentView.textView.string
            return rendered.contains("Hunk 1 : Line 1")
                && rendered.contains("\u{00A0}Stage hunk\u{00A0}")
                && rendered.contains("│ +brand new")
        })
        let renderedUntracked = pane.diffPaneController.contentView.textView.string
        XCTAssertTrue(
            renderedUntracked.contains("Hunk 1 : Line 1"),
            "untracked files render as stageable synthetic hunks:\n\(renderedUntracked)"
        )
        XCTAssertTrue(renderedUntracked.contains("\u{00A0}Stage hunk\u{00A0}"))
        XCTAssertTrue(renderedUntracked.contains("│ +brand new"))

        let staged = try XCTUnwrap(
            (fileList.stagedFilesController.arrangedObjects as? [PBChangedFile])?.first
        )
        fileList.unstagedFilesController.setSelectedObjects([])
        fileList.stagedFilesController.setSelectedObjects([staged])
        XCTAssertTrue(waitForCondition {
            pane.diffPaneController.contentView.textView.string.contains("\u{00A0}Unstage hunk\u{00A0}")
        })
        let renderedStaged = pane.diffPaneController.contentView.textView.string
        XCTAssertTrue(
            renderedStaged.contains("\u{00A0}Unstage hunk\u{00A0}"),
            "staged selections render unstage buttons:\n\(renderedStaged)"
        )

        pane.searchField.stringValue = "nested"
        if let action = pane.searchField.action {
            _ = NSApp.sendAction(action, to: pane.searchField.target, from: pane.searchField)
        }
        XCTAssertEqual(
            (fileList.unstagedFilesController.arrangedObjects as? [PBChangedFile])?.map(\.path),
            ["nested/tracked.txt"],
            "the header search filters both lists by path substring"
        )
        XCTAssertEqual(fileList.stagedFileCount, 1, "search filtering does not change commit eligibility")
        pane.searchField.stringValue = ""
        if let action = pane.searchField.action {
            _ = NSApp.sendAction(action, to: pane.searchField.target, from: pane.searchField)
        }
        XCTAssertEqual(fileList.stagedFileCount, 1)

        XCTAssertEqual(fileList.layout, .sectionedList, "the sectioned list is the default layout")
        XCTAssertEqual(fileList.sectionedTable.numberOfRows, 5, "two headers plus three pending files")
        let untrackedRow = try XCTUnwrap(
            (0 ..< fileList.sectionedTable.numberOfRows).first { row in
                (fileList.sectionedTable.view(atColumn: 0, row: row, makeIfNecessary: true) as? PBStagingFileCellView)?
                    .pathField.stringValue == "untracked.txt"
            }
        )
        fileList.sectionedTable.selectRowIndexes(IndexSet(integer: untrackedRow), byExtendingSelection: false)
        XCTAssertEqual(
            fileList.selectedFiles(forStagedContext: false).map(\.path),
            ["untracked.txt"],
            "sectioned selection mirrors into the unstaged array controller"
        )
        XCTAssertFalse(
            try XCTUnwrap(fileList.sectionedTable.delegate?.tableView?(fileList.sectionedTable, shouldSelectRow: 0)),
            "section headers are not selectable"
        )
        fileList.setListLayout(.splitTables)
        XCTAssertEqual(PBApplicationSettings.stagingListLayout, .splitTables)
        XCTAssertTrue(fileList.unstagedTable.superview != nil, "split tables install when toggled")
        fileList.setListLayout(.sectionedList)
        XCTAssertEqual(PBApplicationSettings.stagingListLayout, .sectionedList)
        XCTAssertTrue(fileList.sectionedTable.superview != nil, "the sectioned table reinstalls when toggled back")

        let previousContext = UserDefaults.standard.object(forKey: "PBStageDiffContextLines")
        pane.diffPaneController.contextLines = 6
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "PBStageDiffContextLines"), 6)
        if let previousContext = previousContext as? Int {
            pane.diffPaneController.contextLines = UInt(previousContext)
        } else {
            UserDefaults.standard.removeObject(forKey: "PBStageDiffContextLines")
        }

        let regularCommit = try XCTUnwrap(loadedCommits().first)
        historyController.commitController.setSelectedObjects([regularCommit])
        historyController.updateKeys()
        pumpRunLoop()
        XCTAssertTrue(pane.view.isHidden, "selecting a commit hides the staging pane again")
        XCTAssertFalse(webView.isHidden)
        XCTAssertEqual(historyController.webCommits.first, regularCommit)

        try fixture.git(["reset", "--quiet", "staged-addition.txt"])
        try fixture.git(["checkout", "--quiet", "--", "nested/tracked.txt"])
        try fixture.git(["clean", "-fdq"])
        refreshIndex()
        historyController.updateUncommittedChanges()
    }

    func testReferenceCommitStashAndPathMenuMatrices() throws {
        let pasteboard = NSPasteboard.general
        let originalItems: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        } ?? []
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(originalItems.map { $0 as NSPasteboardWriting })
        }
        repository.reloadRefs()
        let head = try XCTUnwrap(repository.headRef()?.ref())
        let feature = try XCTUnwrap(repository.ref(forName: "feature"))
        let tag = try XCTUnwrap(repository.ref(forName: "v1"))
        let remote = PBGitRef(string: "refs/remotes/origin")
        let remoteBranch = try XCTUnwrap(repository.ref(forName: "origin/main"))
        let stash = try XCTUnwrap(repository.stashes.first?.ref)

        XCTAssertNil(menuItems(selector: "menuItemsForRef:", argument: nil))
        XCTAssertEqual(menuItems(selector: "menuItemsForRef:", argument: PBGitRef(string: "refs/stash"))?.count, 0)
        assertMenu(menuItems(selector: "menuItemsForRef:", argument: stash), contains: ["Pop", "Apply", "View Diff", "Drop"])
        assertMenu(menuItems(selector: "menuItemsForRef:", argument: head), contains: ["Checkout", "Copy Branch Name", "Create Branch", "Fetch", "Push"])
        assertMenu(menuItems(selector: "menuItemsForRef:", argument: feature), contains: ["Checkout", "Copy Branch Name", "Merge", "Rebase", "Reset"])
        assertMenu(menuItems(selector: "menuItemsForRef:", argument: tag), contains: ["View Tag Info", "Push"], excludes: ["Copy Branch Name"])
        assertMenu(menuItems(selector: "menuItemsForRef:", argument: remoteBranch), contains: ["Copy Branch Name", "Push Updates", "Fetch", "Pull"])
        assertMenu(menuItems(selector: "menuItemsForRef:", argument: remote), contains: ["Push Updates", "Fetch", "Pull"], excludes: ["Copy Branch Name"])

        let featureItems = try XCTUnwrap(menuItems(selector: "menuItemsForRef:", argument: feature))
        let copyFeatureName = try XCTUnwrap(featureItems.first { $0.title == "Copy Branch Name" })
        let copyFeatureAction = try XCTUnwrap(copyFeatureName.action)
        XCTAssertTrue(NSApp.sendAction(copyFeatureAction, to: copyFeatureName.target, from: copyFeatureName))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "feature")

        let remoteBranchItems = try XCTUnwrap(menuItems(selector: "menuItemsForRef:", argument: remoteBranch))
        let copyRemoteBranchName = try XCTUnwrap(remoteBranchItems.first { $0.title == "Copy Branch Name" })
        let copyRemoteBranchAction = try XCTUnwrap(copyRemoteBranchName.action)
        XCTAssertTrue(NSApp.sendAction(copyRemoteBranchAction, to: copyRemoteBranchName.target, from: copyRemoteBranchName))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "origin/main")

        let invalidCopyItem = NSMenuItem(title: "Copy Branch Name", action: copyFeatureAction, keyEquivalent: "")
        invalidCopyItem.target = copyFeatureName.target
        invalidCopyItem.representedObject = tag
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSApp.sendAction(copyFeatureAction, to: invalidCopyItem.target, from: invalidCopyItem))
        XCTAssertNil(NSPasteboard.general.string(forType: .string))

        let commits = loadedCommits()
        let headCommit = try XCTUnwrap(commits.first { $0.oid == repository.headOID() })
        let featureCommit = try XCTUnwrap(commits.first { !$0.isOnHeadBranch() })
        assertMenu(menuItems(selector: "menuItemsForCommits:", argument: [headCommit]), contains: ["Checkout Commit", "Copy SHA-1", "Create Patch…", "Reset"])
        assertMenu(menuItems(selector: "menuItemsForCommits:", argument: [featureCommit]), contains: ["Merge Commit", "Cherry Pick", "Rebase"])
        let multiple = try XCTUnwrap(menuItems(selector: "menuItemsForCommits:", argument: [headCommit, featureCommit]))
        XCTAssertEqual(multiple.filter { $0.title == "Copy SHA-1" }.count, 1)
        XCTAssertFalse(multiple.contains { $0.title.contains("Checkout Commit") })

        historyController.selectedCommits = [featureCommit]
        let singlePaths = historyController.menuItems(forPaths: [" nested/tracked.txt "])
        XCTAssertEqual(singlePaths.count, 5)
        XCTAssertTrue(singlePaths.allSatisfy { $0.representedObject != nil })
        let featureDiff = try XCTUnwrap(singlePaths.first { $0.action == NSSelectorFromString("diffFilesAction:") })
        let featureCheckout = try XCTUnwrap(singlePaths.first { $0.action == NSSelectorFromString("checkoutFiles:") })
        XCTAssertTrue(featureDiff.isEnabled)
        XCTAssertTrue(featureCheckout.isEnabled)
        XCTAssertEqual(featureDiff.representedObject as? [String], [" nested/tracked.txt "])

        historyController.selectedCommits = [headCommit]
        let headPathItems = historyController.menuItems(forPaths: ["nested/tracked.txt"])
        let headDiff = try XCTUnwrap(headPathItems.first { $0.title.hasPrefix("Diff file") })
        let headCheckout = try XCTUnwrap(headPathItems.first { $0.action == NSSelectorFromString("checkoutFiles:") })
        XCTAssertFalse(headDiff.isEnabled)
        XCTAssertNil(headDiff.action)
        XCTAssertTrue(headCheckout.isEnabled)

        let multiplePaths = historyController.menuItems(forPaths: ["one", "two"])
        XCTAssertTrue(multiplePaths[0].title.contains("files"))
        let sender = NSMenuItem()
        sender.representedObject = ["nested/tracked.txt"]
        historyController.perform(NSSelectorFromString("showCommitsFromTree:"), with: sender)

        try fixture.git(["remote", "add", "backup", fixture.remotePath])
        let submenuItems = try XCTUnwrap(menuItems(selector: "menuItemsForRef:", argument: tag))
        XCTAssertTrue(submenuItems.contains { $0.hasSubmenu })

        try fixture.git(["checkout", "--quiet", "--detach", "HEAD"])
        repository.reloadRefs()
        repository.readCurrentBranch()
        waitForHistory()
        let detachedHead = try XCTUnwrap(repository.headRef()?.ref())
        assertMenu(menuItems(selector: "menuItemsForRef:", argument: detachedHead), contains: ["Push"])
    }

    func testOpeningDirectoryExpandsAndCollapsesWithoutInvokingWorkspace() throws {
        let commit = try XCTUnwrap(repository.headCommit())
        historyController.selectedCommitDetailsIndex = 1
        historyController.gitTree = commit.tree
        let node = try XCTUnwrap(waitForTreeNode(fullPath: "nested"))
        let outline = try XCTUnwrap(historyController.value(forKey: "fileBrowser") as? NSOutlineView)
        historyController.treeController.setSelectionIndexPath(node.indexPath)
        let original = try XCTUnwrap(class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("openURL:")))
        let replacement = try XCTUnwrap(class_getInstanceMethod(WorkspaceOpenRecorder.self, #selector(WorkspaceOpenRecorder.recordOpenedURL(_:))))
        WorkspaceOpenRecorder.openedURLs = []
        method_exchangeImplementations(original, replacement)
        defer { method_exchangeImplementations(original, replacement); WorkspaceOpenRecorder.openedURLs = [] }
        let row = outline.row(forItem: node)
        XCTAssertGreaterThanOrEqual(row, 0)
        let clickedRow = try XCTUnwrap(class_getInstanceMethod(NSOutlineView.self, NSSelectorFromString("clickedRow")))
        let click: @convention(block) (NSOutlineView) -> Int = { _ in row }
        let clickImplementation = imp_implementationWithBlock(click)
        let previousClick = method_setImplementation(clickedRow, clickImplementation)
        defer { method_setImplementation(clickedRow, previousClick); imp_removeBlock(clickImplementation) }
        outline.collapseItem(node)
        XCTAssertFalse(outline.isItemExpanded(node))
        historyController.openSelectedFile(outline)
        XCTAssertTrue(outline.isItemExpanded(node))
        XCTAssertTrue(WorkspaceOpenRecorder.openedURLs.isEmpty)
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "History-Directory-Opening-Expands-Outline")
        historyController.openSelectedFile(outline)
        XCTAssertFalse(outline.isItemExpanded(node))
        XCTAssertTrue(WorkspaceOpenRecorder.openedURLs.isEmpty)
    }

    func testWatcherFixtureRestoresAbsentAndStoredPreferencesAfterScopeAndFailure() throws {
        enum ScopeError: Error, Equatable { case injected }
        let defaults = UserDefaults.standard
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let initial = defaults.persistentDomain(forName: domain)?["PBUseRepositoryWatcher"]
        defer {
            if let initial {
                defaults.set(initial, forKey: "PBUseRepositoryWatcher")
            } else {
                defaults.removeObject(forKey: "PBUseRepositoryWatcher")
            }
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        }
        let expectedValues: [Bool?] = [nil, true, false]
        for expected in expectedValues {
            for fails in [false, true] {
                if let expected {
                    defaults.set(expected, forKey: "PBUseRepositoryWatcher")
                } else {
                    defaults.removeObject(forKey: "PBUseRepositoryWatcher")
                }
                let scope = {
                    let restore = try self.disableRepositoryWatcher()
                    defer { restore() }
                    XCTAssertEqual(defaults.persistentDomain(forName: domain)?["PBUseRepositoryWatcher"] as? Bool, false)
                    if fails {
                        throw ScopeError.injected
                    }
                }
                if fails {
                    XCTAssertThrowsError(try scope()) { XCTAssertEqual($0 as? ScopeError, .injected) }
                } else {
                    try scope()
                }
                XCTAssertEqual(defaults.persistentDomain(forName: domain)?["PBUseRepositoryWatcher"] as? Bool, expected)
            }
        }
    }

    private func disableRepositoryWatcher() throws -> () -> Void {
        let defaults = UserDefaults.standard
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let previous = defaults.persistentDomain(forName: domain)?["PBUseRepositoryWatcher"]
        defaults.set(false, forKey: "PBUseRepositoryWatcher")
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        return {
            if let previous {
                defaults.set(previous, forKey: "PBUseRepositoryWatcher")
            } else {
                defaults.removeObject(forKey: "PBUseRepositoryWatcher")
            }
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        }
    }

    func testWorkingDirectoryNotificationRefreshesActualIndexContents() throws {
        let restoreWatcher = try disableRepositoryWatcher()
        defer { restoreWatcher() }
        try fixture.write("notification refresh\n", to: "notification-untracked.txt")
        historyController._repositoryUpdatedNotification(Notification(
            name: .PBGitRepositoryEvent, object: repository,
            userInfo: [kPBGitRepositoryEventTypeUserInfoKey: NSNumber(value: PBGitRepositoryWatcherEventType.workingDirectory.rawValue | PBGitRepositoryWatcherEventType.index.rawValue)]
        ))
        XCTAssertTrue(waitForCondition(timeout: 10) {
            self.repository.index.indexChanges.contains { $0.path == "notification-untracked.txt" }
        })
        XCTAssertEqual(try String(contentsOfFile: fixture.path + "/notification-untracked.txt", encoding: .utf8), "notification refresh\n")
    }

    func testNavigationCopySearchQuickLookAndObserverCallbacks() throws {
        let commits = loadedCommits().filter { !$0.parents.isEmpty }
        XCTAssertFalse(commits.isEmpty)
        let child = commits[0]
        historyController.commitController.setSelectedObjects([child])
        historyController.updateKeys()
        historyController.selectParentCommit(self)
        XCTAssertEqual((historyController.commitController.selectedObjects.first as? PBGitCommit)?.oid, child.parents[0])

        historyController.commitController.setSelectedObjects([child])
        historyController.copy(self)
        historyController.copySHA(self)
        XCTAssertTrue(NSPasteboard.general.string(forType: .string)?.contains(child.sha) == true)
        historyController.copyShortName(self)
        historyController.commitController.setSelectedObjects([])
        historyController.copyPatch(self)
        historyController.commitController.setSelectedObjects([child])

        historyController.setHistorySearch("tracked.txt", mode: .path)
        historyController.selectNext(self)
        historyController.selectPrevious(self)
        historyController.performFindPanelAction(self)

        historyController.selectedCommitDetailsIndex = 1
        historyController.gitTree = child.tree
        pumpRunLoop()
        if let leafNode = firstLeafNode(in: historyController.treeController.arrangedObjects) {
            historyController.treeController.setSelectionIndexPath(leafNode.indexPath)
            pumpRunLoop(for: 0.5)
            let fileBrowser = try XCTUnwrap(historyController.value(forKey: "fileBrowser") as? NSOutlineView)
            fileBrowser.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            let original = try XCTUnwrap(class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("openURL:")))
            let replacement = try XCTUnwrap(class_getInstanceMethod(
                WorkspaceOpenRecorder.self, #selector(WorkspaceOpenRecorder.recordOpenedURL(_:))
            ))
            WorkspaceOpenRecorder.openedURLs = []
            method_exchangeImplementations(original, replacement)
            defer {
                method_exchangeImplementations(original, replacement)
                WorkspaceOpenRecorder.openedURLs = []
            }
            historyController.openSelectedFile(self)
            XCTAssertTrue(waitForCondition { !WorkspaceOpenRecorder.openedURLs.isEmpty }, "Open should deliver the prepared committed file")
            let opened = try XCTUnwrap(WorkspaceOpenRecorder.openedURLs.first)
            XCTAssertTrue(opened.isFileURL)
            XCTAssertTrue(FileManager.default.fileExists(atPath: opened.path))
            XCTAssertEqual(historyController.numberOfPreviewItems(inPreviewPanel: nil), 1)
            XCTAssertNotNil(historyController.previewPanel(nil, previewItemAt: 0))
            _ = historyController.previewPanel(nil, sourceFrameOnScreenFor: NSURL(fileURLWithPath: "/tmp"))
        }
        historyController.updateQuicklookForce(false)
        let event = try XCTUnwrap(NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        ))
        XCTAssertFalse(historyController.previewPanel(nil, handle: event))

        NotificationCenter.default.post(
            name: .PBGitHistorySortingPreferenceDidChange,
            object: nil
        )
        historyController._repositoryUpdatedNotification(
            Notification(
                name: .PBGitRepositoryEvent,
                object: repository,
                userInfo: [kPBGitRepositoryEventTypeUserInfoKey: NSNumber(value: 1 << 1)]
            )
        )
        waitForHistory()
        historyController.commitController.setSelectedObjects([])
        historyController.updateKeys()
        XCTAssertNil(historyController.gitTree)
        XCTAssertTrue(historyController.webCommits.isEmpty)
    }

    private func preservedPasteboardItems(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        pasteboard.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        } ?? []
    }

    func testWorkingStatePatchCopyIncludesStagedAndUnstagedChanges() throws {
        let pasteboard = NSPasteboard.general
        let saved = preservedPasteboardItems(pasteboard)
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(saved.map { $0 as NSPasteboardWriting })
        }
        try fixture.write("staged patch line\n", to: "nested/tracked.txt")
        try fixture.git(["add", "nested/tracked.txt"])
        try fixture.write("staged patch line\nunstaged patch line\n", to: "nested/tracked.txt")
        let working = PBUncommittedChanges(repository: repository)
        historyController.commitController.content = [working]
        historyController.commitController.setSelectedObjects([working])
        XCTAssertTrue(historyController.validateMenuItem(NSMenuItem(title: "Copy Patch", action: NSSelectorFromString("copyPatch:"), keyEquivalent: "")))
        historyController.copyPatch(self)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(copied.contains("+staged patch line"))
        XCTAssertTrue(copied.contains("+unstaged patch line"))
        XCTAssertTrue((windowController as? HistoryWindowController)?.shownMessages.isEmpty == true)
    }

    private final class SHAReadCountingCommit: PBGitCommit {
        private(set) var reads = 0
        override var sha: String {
            reads += 1
            return super.sha
        }
    }

    func testCopyMenuValidationUsesCachedOIDWithoutReadingSHA() throws {
        let real = try XCTUnwrap(loadedCommits().first)
        let counted = SHAReadCountingCommit(repository: repository, andCommit: real.gtCommit)
        historyController.commitController.content = [counted]
        historyController.commitController.setSelectedObjects([counted])
        let before = counted.reads
        for action in ["copy:", "copySHA:", "copyShortName:"] {
            let item = NSMenuItem(title: action, action: NSSelectorFromString(action), keyEquivalent: "")
            XCTAssertTrue(historyController.validateMenuItem(item))
        }
        XCTAssertEqual(counted.reads, before)
        XCTAssertFalse(GitXCommitCopier.canCopyImmutableCommits([PBGitCommit()]))
    }

    func testWorkingStateImmutableCopyActionsPreserveClipboard() throws {
        let pasteboard = NSPasteboard.general
        let saved = preservedPasteboardItems(pasteboard)
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(saved.map { $0 as NSPasteboardWriting })
        }
        let commit = try XCTUnwrap(loadedCommits().first)
        let working = PBUncommittedChanges(repository: repository)
        historyController.commitController.content = [commit, working]
        historyController.commitController.rearrangeObjects()
        for selection in [[working], [commit, working]] {
            historyController.commitController.setSelectedObjects(selection)
            for action in ["copy:", "copySHA:", "copyShortName:"] {
                let item = NSMenuItem(title: action, action: NSSelectorFromString(action), keyEquivalent: "")
                XCTAssertFalse(historyController.validateMenuItem(item))
                pasteboard.clearContents()
                pasteboard.setString("preserve clipboard", forType: .string)
                historyController.perform(item.action, with: self)
                XCTAssertEqual(pasteboard.string(forType: .string), "preserve clipboard")
            }
        }
        historyController.commitController.setSelectedObjects([working])
        historyController.updateKeys()
        historyController.commitList.reloadData()
        pumpRunLoop()
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "Working State immutable copy actions preserve the clipboard")
    }

    func testExportedRootOrdinaryAndMergePatchesRoundTripThroughApplyAndAm() throws {
        try fixture.git(["merge", "--quiet", "--no-ff", "feature", "-m", "merge export fixture"])
        let mergeSHA = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        historyController.refresh(self)
        XCTAssertTrue(waitForCondition { self.repository.revisionList?.commits.contains { ($0 as? PBGitCommit)?.sha == mergeSHA } == true })
        let commits = loadedCommits()
        let root = try XCTUnwrap(commits.first { $0.parents.isEmpty })
        let ordinary = try XCTUnwrap(commits.first { $0.parents.count == 1 })
        let merge = try XCTUnwrap(commits.first { $0.sha == mergeSHA })
        XCTAssertEqual(merge.parents.count, 2)
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXPatchRoundTrip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (offset, commit) in [root, ordinary, merge].enumerated() {
            let patch = try XCTUnwrap(commit.patch)
            XCTAssertFalse(patch.isEmpty)
            let arguments = commit.parents.count > 1
                ? ["show", "--first-parent", "-m", "--patch", "--format=email", commit.sha]
                : ["format-patch", "-1", "--stdout", commit.sha]
            let original = try fixture.git(arguments)
            XCTAssertTrue(patch.hasPrefix(original), "Git's original text must remain verbatim")
            let patchURL = directory.appendingPathComponent("\(offset).patch")
            try Data(patch.utf8).write(to: patchURL)
            let expectedTree = try fixture.git(["rev-parse", commit.sha + "^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            for useAm in [false, true] {
                let clone = directory.appendingPathComponent("clone-\(offset)-\(useAm)")
                try fixture.git(["clone", "--quiet", "--no-local", fixture.path, clone.path])
                @discardableResult
                func git(_ arguments: [String]) throws -> String {
                    try fixture.git(["-C", clone.path] + arguments)
                }
                try git(["config", "user.name", "Patch Round Trip"])
                try git(["config", "user.email", "patch@example.invalid"])
                if let parent = commit.parents.first {
                    try git(["checkout", "--quiet", "--detach", parent.sha])
                } else {
                    try git(["checkout", "--quiet", "--orphan", "empty-patch-base"])
                    try git(["rm", "--quiet", "-rf", "--ignore-unmatch", "."])
                }
                if useAm {
                    try git(["am", "--quiet", patchURL.path])
                    XCTAssertEqual(try git(["rev-parse", "HEAD^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines), expectedTree)
                } else {
                    try git(["apply", "--index", patchURL.path])
                    XCTAssertEqual(try git(["write-tree"]).trimmingCharacters(in: .whitespacesAndNewlines), expectedTree)
                }
            }
        }
    }

    func testCommitPatchCharacterizesNewlineEmptyFailureAndCachedOutput() throws {
        let target = try XCTUnwrap(repository.headCommit()).gtCommit
        for (output, expected) in [("patch\n", "patch\n\n-- \n+GitX\n"), ("", ""), ("patch\n\n", "patch\n\n\n-- \n+GitX\n")] {
            let fake = PBCommitRecoveryRepository()
            fake.recoveryPatchOutput = output
            let commit = PBGitCommit(repository: fake, andCommit: target)
            XCTAssertEqual(commit.patch, expected)
            fake.recoveryPatchOutput = "changed output\n"
            XCTAssertEqual(commit.patch, expected)
            XCTAssertEqual(fake.recoveryPatchInvocationCount, 1)
        }
        let fake = PBCommitRecoveryRepository()
        let commit = PBGitCommit(repository: fake, andCommit: target)
        XCTAssertNil(commit.patch)
        XCTAssertNil(commit.patch)
        XCTAssertEqual(fake.recoveryPatchInvocationCount, 2)
    }

    func testCommitPatchPreservesFinalContentWhenOutputHasNoLineFeed() throws {
        let target = try XCTUnwrap(repository.headCommit()).gtCommit
        for output in ["patch-without-newline", "patch🙂", "patch\r", "patch\r\n"] {
            let fake = PBCommitRecoveryRepository()
            fake.recoveryPatchOutput = output
            let commit = PBGitCommit(repository: fake, andCommit: target)
            let terminated = output.unicodeScalars.last == "\n" ? output : output + "\n"
            XCTAssertEqual(commit.patch, terminated + "\n-- \n+GitX\n")
        }
    }

    func testCopyActionsCharacterizeMultipleCommitFormattingAndEmptySelection() throws {
        let pasteboard = NSPasteboard.general
        let saved: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        } ?? []
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(saved.map { $0 as NSPasteboardWriting })
        }
        let commits = Array(loadedCommits().prefix(2))
        XCTAssertEqual(commits.count, 2)
        historyController.commitController.setSelectedObjects(commits)
        let selected = try XCTUnwrap(historyController.commitController.selectedObjects as? [PBGitCommit])
        XCTAssertEqual(selected.count, 2)
        historyController.copy(self)
        XCTAssertEqual(pasteboard.string(forType: .string), selected.reversed().map {
            "\($0.sha.prefix(10)) (\($0.subject))"
        }.joined(separator: "\n"))
        historyController.copySHA(self)
        XCTAssertEqual(pasteboard.string(forType: .string), selected.reversed().map(\.sha).joined(separator: "\n"))
        historyController.copyShortName(self)
        XCTAssertEqual(pasteboard.string(forType: .string), selected.reversed().map { $0.shortName() }.joined(separator: " "))
        selected[0].setValue("first patch", forKey: "patch")
        selected[1].setValue("second patch", forKey: "patch")
        historyController.copyPatch(self)
        XCTAssertEqual(pasteboard.string(forType: .string), "second patch\n\n\nfirst patch")
        for action in ["copy:", "copySHA:", "copyShortName:", "copyPatch:", "createPatch:"] {
            let item = NSMenuItem(title: action, action: NSSelectorFromString(action), keyEquivalent: "")
            XCTAssertTrue(historyController.validateMenuItem(item))
            historyController.commitController.setSelectedObjects([])
            XCTAssertFalse(historyController.validateMenuItem(item))
            pasteboard.clearContents()
            pasteboard.setString("preserve clipboard", forType: .string)
            if action != "createPatch:" {
                historyController.perform(item.action, with: self)
            }
            XCTAssertEqual(pasteboard.string(forType: .string), "preserve clipboard")
            historyController.commitController.setSelectedObjects(selected)
        }
    }

    func testCopyPatchWarnsAfterCopyingAvailablePatchesAndPreservesAllUnavailableClipboard() throws {
        let window = try XCTUnwrap(windowController as? HistoryWindowController)
        let pasteboard = NSPasteboard.general
        let saved = preservedPasteboardItems(pasteboard)
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(saved.map { $0 as NSPasteboardWriting })
        }
        let commits = Array(loadedCommits().prefix(3))
        XCTAssertEqual(commits.count, 3)
        historyController.commitController.setSelectedObjects(commits)
        let selected = try XCTUnwrap(historyController.commitController.selectedObjects as? [PBGitCommit])
        selected[0].setValue("first", forKey: "patch")
        selected[1].setValue("", forKey: "patch")
        selected[2].setValue("last", forKey: "patch")
        historyController.copyPatch(self)
        XCTAssertEqual(pasteboard.string(forType: .string), "last\n\n\nfirst")
        XCTAssertEqual(window.shownMessages.last?.message, "Some patches could not be copied")
        XCTAssertTrue(window.shownMessages.last?.info.contains("Copied 2 patches; skipped 1 commit") == true)
        selected.forEach { $0.setValue("", forKey: "patch") }
        pasteboard.clearContents()
        pasteboard.setString("preserve clipboard", forType: .string)
        historyController.copyPatch(self)
        XCTAssertEqual(pasteboard.string(forType: .string), "preserve clipboard")
        XCTAssertEqual(window.shownMessages.last?.message, "No patches available")
        XCTAssertTrue(window.shownMessages.last?.info.contains("skipped 3 commits") == true)
        let count = window.shownMessages.count
        historyController.commitController.setSelectedObjects([])
        historyController.copyPatch(self)
        XCTAssertEqual(window.shownMessages.count, count)
        XCTAssertEqual(pasteboard.string(forType: .string), "preserve clipboard")
    }

    func testHistoryUIEmptyNavigationAndRefreshBoundaries() throws {
        historyController.commitController.setSelectedObjects([])
        historyController.selectParentCommit(self)
        XCTAssertTrue(historyController.commitController.selectedObjects.isEmpty)
        let root = try XCTUnwrap(loadedCommits().first { $0.parents.isEmpty })
        historyController.commitController.setSelectedObjects([root])
        historyController.selectParentCommit(self)
        XCTAssertEqual((historyController.commitController.selectedObjects.first as? PBGitCommit)?.sha, root.sha)
        historyController.treeController.setSelectionIndexPaths([])
        historyController.openSelectedFile(self)
        historyController.updateView()
        historyController.refresh(self)
        waitForHistory()
        historyController.updateQuicklookForce(true)
        XCTAssertNotNil(historyController.commitController.arrangedObjects)
    }

    func testPathAndRawSearchesHonorQuotingAndExplainMalformedQueriesWithoutStartingGit() throws {
        let quotedPath = "dir name/it's.txt"
        try fixture.write("quoted path\n", to: quotedPath)
        try fixture.git(["add", "--", quotedPath])
        try fixture.git(["commit", "-qm", "Track quoted path"])
        historyController.refresh(self)
        XCTAssertTrue(waitForCondition(timeout: 10) {
            ((self.historyController.commitController.arrangedObjects as? [PBGitCommit]) ?? []).contains { $0.subject == "Track quoted path" }
        })
        let searchController = historyController.searchController
        let searchField = try XCTUnwrap(searchController.searchField)
        let matches = try XCTUnwrap(searchController.numberOfMatchesField)
        var announcements: [String] = []
        let restoreAnnouncer = GitXAccessibilityAnnouncer.post
        GitXAccessibilityAnnouncer.post = { message, _ in announcements.append(message) }
        defer { GitXAccessibilityAnnouncer.post = restoreAnnouncer }

        XCTAssertEqual(try searchResultRows(for: #" "dir name/it's.txt" "#, mode: .path).count, 1)
        XCTAssertEqual(matches.stringValue, "1 match")
        XCTAssertEqual(matches.toolTip, "Git arguments: [--] [dir name/it's.txt]")
        XCTAssertEqual(try searchResultRows(for: #"dir\ name/it\'s.txt"#, mode: .path).count, 1)

        XCTAssertEqual(try searchResultRows(for: "--grep='Track quoted'", mode: .raw).count, 1)
        XCTAssertEqual(matches.toolTip, "Git arguments: [--grep=Track quoted]")

        XCTAssertTrue(try searchResultRows(for: quotedPath, mode: .path).isEmpty)
        XCTAssertNil(searchController.value(forKey: "backgroundSearchTask"))
        XCTAssertFalse(matches.isHidden)
        XCTAssertEqual(matches.stringValue, "Unclosed quote")
        XCTAssertEqual(matches.toolTip, "Close the single quote or escape it with a backslash.")
        XCTAssertEqual(searchController.stepper?.isHidden, true)
        XCTAssertEqual(announcements, ["Unclosed quote. Close the single quote or escape it with a backslash."])
        try attachScreenshot(of: XCTUnwrap(windowController.window?.contentView), named: "History-Search-Unclosed-Quote")

        XCTAssertTrue(try searchResultRows(for: "nested/tracked.txt ''", mode: .path).isEmpty)
        XCTAssertEqual(matches.stringValue, "Empty argument")
        XCTAssertEqual(matches.toolTip, "Argument 2 is empty. Remove the empty quotes.")

        XCTAssertFalse(try searchResultRows(for: "--grep ''", mode: .raw).isEmpty)
        XCTAssertEqual(matches.toolTip, "Git arguments: [--grep] []")

        XCTAssertEqual(try searchResultRows(for: "Track", mode: .basic).count, 1)
        XCTAssertNil(matches.toolTip)
        searchController.clearSearch()
        XCTAssertNil(matches.toolTip)

        let sender = NSMenuItem()
        sender.representedObject = [quotedPath]
        historyController.perform(NSSelectorFromString("showCommitsFromTree:"), with: sender)
        XCTAssertEqual(searchField.stringValue, #"'dir name/it'\''s.txt'"#)
        XCTAssertEqual(searchController.searchMode, .path)
        XCTAssertTrue(waitForCondition(timeout: 10) {
            searchController.value(forKey: "backgroundSearchTask") == nil && matches.stringValue == "1 match"
        })
    }

    func testHistorySearchModesCharacterizeCurrentWhitespaceAndUnicodeBehavior() throws {
        let searchController = historyController.searchController
        let searchField = try XCTUnwrap(searchController.searchField)
        let arrangedCount = try XCTUnwrap(
            historyController.commitController.arrangedObjects as? [PBGitCommit]
        ).count
        XCTAssertGreaterThanOrEqual(arrangedCount, 3)

        XCTAssertEqual(try searchResultRows(for: "initial", mode: .basic).count, 1)
        XCTAssertTrue(searchController.hasSearchResults())
        XCTAssertEqual(searchField.stringValue, "initial")
        XCTAssertEqual(searchController.numberOfMatchesField?.stringValue, "1 match")

        let basicWithOuterWhitespace = " \tinitial\n"
        XCTAssertTrue(try searchResultRows(for: basicWithOuterWhitespace, mode: .basic).isEmpty)
        XCTAssertFalse(searchController.hasSearchResults())
        XCTAssertEqual(searchField.stringValue, basicWithOuterWhitespace)
        XCTAssertEqual(searchController.numberOfMatchesField?.stringValue, "Not found")

        XCTAssertEqual(
            try searchResultRows(for: "GitX Tests", mode: .basic).count,
            arrangedCount
        )
        XCTAssertEqual(searchField.stringValue, "GitX Tests")
        XCTAssertEqual(searchController.numberOfMatchesField?.stringValue, "\(arrangedCount) matches")
        historyController.commitList.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let stepper = try XCTUnwrap(searchController.stepper)
        stepper.selectedSegment = 0
        searchController.stepperPressed(stepper)
        stepper.selectedSegment = 1
        searchController.stepperPressed(stepper)

        let unicodeQuery = "東京 crème"
        XCTAssertTrue(try searchResultRows(for: unicodeQuery, mode: .basic).isEmpty)
        XCTAssertEqual(searchField.stringValue, unicodeQuery)

        let pickaxeQuery = " \tsecond\n"
        XCTAssertEqual(try searchResultRows(for: pickaxeQuery, mode: .pickaxe).count, 1)
        XCTAssertEqual(searchField.stringValue, pickaxeQuery)

        let regexQuery = "\nseco.*\t"
        XCTAssertEqual(try searchResultRows(for: regexQuery, mode: .regex).count, 1)
        XCTAssertEqual(searchField.stringValue, regexQuery)

        let pathQuery = " \nnested/tracked.txt\t"
        XCTAssertEqual(try searchResultRows(for: pathQuery, mode: .path).count, 2)
        XCTAssertEqual(searchField.stringValue, pathQuery)

        let rawQuery = "\t--author=GitX\n"
        XCTAssertEqual(try searchResultRows(for: rawQuery, mode: .raw).count, 2)
        XCTAssertEqual(searchField.stringValue, rawQuery)
    }

    func testWhitespaceOnlySearchClearingDiffersBetweenBasicAndGitModes() throws {
        let searchController = historyController.searchController
        let searchField = try XCTUnwrap(searchController.searchField)
        let whitespace = " \t\n"

        XCTAssertTrue(try searchResultRows(for: whitespace, mode: .basic).isEmpty)
        XCTAssertEqual(searchField.stringValue, whitespace)
        XCTAssertEqual(searchController.numberOfMatchesField?.isHidden, false)
        XCTAssertEqual(searchController.stepper?.isHidden, false)

        for mode in [
            PBHistorySearchMode.pickaxe,
            .regex,
            .path,
            .raw,
        ] {
            XCTAssertTrue(try searchResultRows(for: whitespace, mode: mode).isEmpty)
            XCTAssertEqual(searchField.stringValue, "")
            XCTAssertEqual(searchController.numberOfMatchesField?.isHidden, true)
            XCTAssertEqual(searchController.stepper?.isHidden, true)
        }
    }

    func testSearchModeMenuSelectionPlaceholderAndPersistence() throws {
        let defaults = UserDefaults.standard
        let oldStoredMode = defaults.object(forKey: "PBHistorySearchMode")
        defer {
            if let oldStoredMode {
                defaults.set(oldStoredMode, forKey: "PBHistorySearchMode")
            } else {
                defaults.removeObject(forKey: "PBHistorySearchMode")
            }
        }

        let searchController = historyController.searchController
        let searchField = try XCTUnwrap(searchController.searchField)
        let searchFieldCell = try XCTUnwrap(searchField.cell as? NSSearchFieldCell)
        let menu = try XCTUnwrap(searchFieldCell.searchMenuTemplate)
        let expectations: [(PBHistorySearchMode, String)] = [
            (.basic, "Subject, Author, SHA"),
            (.pickaxe, "Commit (pickaxe)"),
            (.regex, "Commit (pickaxe regex)"),
            (.path, "File path"),
            (.raw, "Raw"),
        ]

        for (mode, placeholder) in expectations {
            let sender = NSButton()
            sender.tag = mode.rawValue
            searchController.selectSearchMode(sender)

            XCTAssertEqual(searchController.searchMode, mode)
            XCTAssertEqual(searchField.placeholderString, placeholder)
            XCTAssertEqual(defaults.integer(forKey: "PBHistorySearchMode"), mode.rawValue)
            for (candidate, _) in expectations {
                XCTAssertEqual(
                    menu.item(withTag: candidate.rawValue)?.state,
                    candidate == mode ? .on : .off
                )
            }
        }

        // A tag outside the modes, such as a sender that has none, selects Basic.
        for tag in [0, 99] {
            let sender = NSButton()
            sender.tag = tag
            searchController.selectSearchMode(sender)
            XCTAssertEqual(searchController.searchMode, .basic, "tag \(tag)")
            XCTAssertEqual(searchField.placeholderString, "Subject, Author, SHA")
        }
    }

    func testRelativeDateColumnFormatsCommitDatesWithTheRelativeDateFormatter() throws {
        let commitList = historyController.commitList
        let column = try XCTUnwrap(commitList.tableColumn(withIdentifier: .init("RelativeDateColumn")))
        let cell = try XCTUnwrap(commitList.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView)
        let formatter = try XCTUnwrap(cell.textField?.formatter as? GitXRelativeDateFormatter)
        XCTAssertEqual(formatter.string(for: Date().addingTimeInterval(-600)), "10 minutes ago")
    }

    func testScopeBarSearchModePopUpMirrorsTheSearchMenuPlaceholderAndPreference() throws {
        let searchController = historyController.searchController
        let popUp = try XCTUnwrap(searchController.modePopUp)
        let searchFieldCell = try XCTUnwrap(searchController.searchField?.cell as? NSSearchFieldCell)
        let menu = try XCTUnwrap(searchFieldCell.searchMenuTemplate)
        let originalMode = searchController.searchMode
        defer {
            searchController.clearSearch()
            searchController.searchMode = originalMode
        }

        XCTAssertTrue(popUp.superview is PBGitGradientBarView)
        XCTAssertEqual(popUp.accessibilityIdentifier(), "GitX.History.SearchMode")
        XCTAssertEqual(popUp.accessibilityLabel(), "Search Mode")
        XCTAssertEqual(
            popUp.itemTitles,
            ["Subject, Author, SHA", "Commit (pickaxe)", "Commit (pickaxe regex)", "File path", "Raw"]
        )
        XCTAssertEqual(popUp.itemArray.map(\.tag), [1, 2, 3, 4, 5])
        XCTAssertEqual(popUp.selectedTag(), originalMode.rawValue)

        // Choosing in the pop-up checks the same mode in the search field menu and saves it.
        popUp.selectItem(withTag: PBHistorySearchMode.path.rawValue)
        XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(popUp.action), to: popUp.target, from: popUp))
        XCTAssertEqual(searchController.searchMode, .path)
        XCTAssertEqual(searchFieldCell.placeholderString, "File path")
        XCTAssertEqual(menu.items.filter { $0.state == .on }.map(\.tag), [PBHistorySearchMode.path.rawValue])
        XCTAssertEqual(PBGitDefaults.historySearchMode(), PBHistorySearchMode.path.rawValue)

        // Choosing in the search field menu, or a scripted search, moves the pop-up.
        try searchController.selectSearchMode(XCTUnwrap(menu.item(withTag: PBHistorySearchMode.raw.rawValue)))
        XCTAssertEqual(popUp.titleOfSelectedItem, "Raw")
        searchController.setHistorySearch("needle", mode: .pickaxe)
        XCTAssertEqual(popUp.titleOfSelectedItem, "Commit (pickaxe)")
        XCTAssertEqual(PBGitDefaults.historySearchMode(), PBHistorySearchMode.pickaxe.rawValue)
        XCTAssertGreaterThan(popUp.frame.width, popUp.intrinsicContentSize.width - 1)

        let bar = try XCTUnwrap(popUp.superview)
        let originalSize = bar.frame.size
        defer { bar.setFrameSize(originalSize) }
        let count = try XCTUnwrap(searchController.numberOfMatchesField)
        let search = try XCTUnwrap(searchController.searchField)
        searchController.setHistorySearch("\"unclosed", mode: .raw)
        for width: CGFloat in [705, 415] {
            bar.setFrameSize(NSSize(width: width, height: bar.frame.height))
            XCTAssertGreaterThanOrEqual(count.frame.minX, popUp.frame.maxX)
            XCTAssertFalse(count.frame.intersects(popUp.frame))
            XCTAssertTrue(search.accessibilityHelp()?.contains("quote") == true)
        }
        bar.setFrameSize(NSSize(width: 705, height: bar.frame.height))
        try attachScreenshot(of: bar, named: "History-Search-Mode-and-Validation")
    }

    /// Keeps the app-wide saved and recent search preferences of the test host intact around a test.
    private func preservingHistorySearchRecents(_ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let keys = ["PBHistorySearchRecents", "Recent History Searches", "PBHistorySearchMode", "PBSavedHistorySearches"]
        let original = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, original) {
                defaults.set(value, forKey: key)
            }
        }
        for key in keys {
            defaults.removeObject(forKey: key)
        }
        try body()
    }

    private func searchMenuTitles() throws -> [String] {
        let searchFieldCell = try XCTUnwrap(historyController.searchController.searchField?.cell as? NSSearchFieldCell)
        return try XCTUnwrap(searchFieldCell.searchMenuTemplate).items.map { $0.isSeparatorItem ? "---" : $0.title }
    }

    /// The search menu's titles from its Recent Searches heading on, after the modes and saved searches.
    private func recentSearchMenuTitles() throws -> [String] {
        let titles = try searchMenuTitles()
        return try Array(titles[XCTUnwrap(titles.firstIndex(of: "Recent Searches"))...])
    }

    private func searchMenuItem(_ identifier: String) throws -> NSMenuItem {
        let searchFieldCell = try XCTUnwrap(historyController.searchController.searchField?.cell as? NSSearchFieldCell)
        return try XCTUnwrap(
            searchFieldCell.searchMenuTemplate?.items.first { $0.identifier?.rawValue == identifier },
            "Missing search menu item \(identifier)"
        )
    }

    func testSearchMenuListsModesAndRecentSearchesWithoutAppKitRecentsTags() throws {
        try preservingHistorySearchRecents {
            let searchController = historyController.searchController
            let searchField = try XCTUnwrap(searchController.searchField)
            searchController.clearRecentSearches(nil)

            XCTAssertNil(searchField.recentsAutosaveName)
            XCTAssertEqual(searchField.maximumRecents, 0)
            XCTAssertEqual(searchField.accessibilityIdentifier(), "GitX.History.SearchField")
            XCTAssertEqual(
                (searchField.cell as? NSSearchFieldCell)?.searchButtonCell?.accessibilityIdentifier(),
                "GitX.History.SearchMenuButton"
            )
            XCTAssertEqual(searchController.numberOfMatchesField?.accessibilityIdentifier(), "GitX.History.SearchMatches")
            XCTAssertEqual(try searchMenuTitles(), [
                "Subject, Author, SHA", "Commit (pickaxe)", "Commit (pickaxe regex)", "File path", "Raw",
                "---", "Saved Searches", "No Saved Searches", "Save Search As…", "Manage Saved Searches…",
                "---", "Recent Searches", "No Recent Searches",
            ])
            let menu = try XCTUnwrap((searchField.cell as? NSSearchFieldCell)?.searchMenuTemplate)
            let appKitTags = [
                NSSearchField.recentsTitleMenuItemTag, NSSearchField.recentsMenuItemTag,
                NSSearchField.clearRecentsMenuItemTag, NSSearchField.noRecentsMenuItemTag,
            ]
            XCTAssertTrue(menu.items.allSatisfy { !appKitTags.contains($0.tag) })
            XCTAssertTrue(menu.items.filter { $0.title.hasSuffix("Recent Searches") }.allSatisfy { $0.action == nil })
        }
    }

    func testRecentSearchesRememberTheirModesAndRunAgainInThem() throws {
        try preservingHistorySearchRecents {
            let searchController = historyController.searchController
            let searchField = try XCTUnwrap(searchController.searchField)
            let originalMode = searchController.searchMode
            defer {
                searchController.clearSearch()
                searchController.searchMode = originalMode
            }
            searchController.clearRecentSearches(nil)

            // Scripted searches are remembered with their modes; empty and whitespace-only text is not.
            searchController.setHistorySearch("", mode: .raw)
            searchController.setHistorySearch("  alpha  ", mode: .basic)
            searchController.setHistorySearch("beta", mode: .pickaxe)
            searchController.setHistorySearch("  alpha  ", mode: .basic)
            searchController.setHistorySearch("   ", mode: .basic)
            XCTAssertEqual(try recentSearchMenuTitles(), [
                "Recent Searches", "  alpha   — Subject, Author, SHA", "beta — Commit (pickaxe)",
                "---", "Clear Recent Searches",
            ])

            // Typing searches without remembering them; Return remembers the submitted text and mode.
            searchController.searchMode = .raw
            searchField.stringValue = "--author=GitX"
            searchController.updateSearch(self)
            XCTAssertEqual(try recentSearchMenuTitles().count, 5)
            let delegate = try XCTUnwrap(searchField.delegate)
            XCTAssertEqual(
                delegate.control?(searchField, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveUp(_:))),
                false
            )
            XCTAssertEqual(try recentSearchMenuTitles().count, 5)
            XCTAssertEqual(
                delegate.control?(searchField, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))),
                false
            )
            XCTAssertEqual(try recentSearchMenuTitles()[1], "--author=GitX — Raw")

            // Choosing a recent search restores its mode and text and makes it the newest.
            let beta = try searchMenuItem("GitX.History.Search.Recent.2")
            XCTAssertEqual(beta.toolTip, "beta")
            XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(beta.action), to: beta.target, from: beta))
            XCTAssertEqual(searchController.searchMode, .pickaxe)
            XCTAssertEqual(searchField.stringValue, "beta")
            XCTAssertEqual(searchController.modePopUp?.titleOfSelectedItem, "Commit (pickaxe)")
            XCTAssertEqual(try recentSearchMenuTitles()[1], "beta — Commit (pickaxe)")

            // A menu item from an outdated menu is ignored.
            let outdated = NSMenuItem(title: "outdated", action: nil, keyEquivalent: "")
            outdated.representedObject = NSNumber(value: 40)
            searchController.selectRecentSearch(outdated)
            XCTAssertEqual(searchField.stringValue, "beta")

            try attachDiagnosticText(searchMenuTitles().joined(separator: "\n"), named: "PR2-History-Search-Recents-Menu")

            // Clearing empties the menu for every history window, and cleared recents stay cleared.
            let clear = try searchMenuItem("GitX.History.Search.ClearRecents")
            XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(clear.action), to: clear.target, from: clear))
            XCTAssertEqual(try Array(searchMenuTitles().suffix(2)), ["Recent Searches", "No Recent Searches"])
            let stored = try XCTUnwrap(UserDefaults.standard.data(forKey: "PBHistorySearchRecents"))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [String: Any])
            XCTAssertEqual(payload["version"] as? Int, 1)
            XCTAssertEqual((payload["recents"] as? [Any])?.count, 0)
        }
    }

    func testSavedSearchesAppearInTheSearchMenuAndRunInTheirModes() throws {
        try preservingHistorySearchRecents {
            let searchController = historyController.searchController
            let searchField = try XCTUnwrap(searchController.searchField)
            let originalMode = searchController.searchMode
            defer {
                searchController.clearSearch()
                searchController.searchMode = originalMode
            }
            UserDefaults.standard.set(Data("""
            {"version":1,"searches":[{"id":"\(UUID().uuidString)","mode":5,"name":"Ada","text":"--author=GitX"}]}
            """.utf8), forKey: "PBSavedHistorySearches")
            NotificationCenter.default.post(name: Notification.Name("PBSavedHistorySearchesDidChangeNotification"), object: nil)

            XCTAssertEqual(try Array(searchMenuTitles()[5 ..< 11]), [
                "---", "Saved Searches", "Ada", "Save Search As…", "Manage Saved Searches…", "---",
            ])
            let validation = try XCTUnwrap(searchController as AnyObject as? NSMenuItemValidation)
            let saveAs = try searchMenuItem("GitX.History.Search.SaveAs")
            let manage = try searchMenuItem("GitX.History.Search.ManageSaved")
            searchField.stringValue = ""
            XCTAssertFalse(validation.validateMenuItem(saveAs))
            XCTAssertTrue(validation.validateMenuItem(manage))
            searchField.stringValue = "needle"
            XCTAssertTrue(validation.validateMenuItem(saveAs))
            XCTAssertTrue(try validation.validateMenuItem(searchMenuItem("GitX.History.Search.Saved.Ada")))

            // Choosing a saved search runs it in its mode and remembers it as a recent search.
            let ada = try searchMenuItem("GitX.History.Search.Saved.Ada")
            XCTAssertEqual(ada.toolTip, "--author=GitX — Raw")
            XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(ada.action), to: ada.target, from: ada))
            XCTAssertEqual(searchController.searchMode, .raw)
            XCTAssertEqual(searchField.stringValue, "--author=GitX")
            XCTAssertEqual(searchController.modePopUp?.titleOfSelectedItem, "Raw")
            XCTAssertTrue(try searchMenuTitles().contains("--author=GitX — Raw"))

            // A saved search removed elsewhere is ignored, and the menu catches up.
            UserDefaults.standard.removeObject(forKey: "PBSavedHistorySearches")
            searchField.stringValue = "kept"
            XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(ada.action), to: ada.target, from: ada))
            XCTAssertEqual(searchField.stringValue, "kept")
            XCTAssertEqual(try Array(searchMenuTitles()[6 ..< 8]), ["Saved Searches", "No Saved Searches"])
            XCTAssertFalse(try validation.validateMenuItem(searchMenuItem("GitX.History.Search.ManageSaved")))
        }
    }

    func testSaveAndManageSavedSearchesOpenSheetsOnTheHistoryWindow() throws {
        try preservingHistorySearchRecents {
            let searchController = historyController.searchController
            let searchField = try XCTUnwrap(searchController.searchField)
            let window = try XCTUnwrap(searchField.window)
            defer {
                while let sheet = window.attachedSheet {
                    window.endSheet(sheet)
                    sheet.orderOut(nil)
                }
                searchController.clearSearch()
            }

            // Nothing to save: no sheet.
            searchField.stringValue = ""
            let emptySaveAs = try searchMenuItem("GitX.History.Search.SaveAs")
            XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(emptySaveAs.action), to: emptySaveAs.target, from: emptySaveAs))
            XCTAssertNil(window.attachedSheet)

            searchController.searchMode = .pickaxe
            searchField.stringValue = "needle"
            let saveAs = try searchMenuItem("GitX.History.Search.SaveAs")
            XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(saveAs.action), to: saveAs.target, from: saveAs))
            let saveSheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertNil(NSApp.modalWindow)
            let nameField = try XCTUnwrap(descendant(identifier: "GitX.SavedSearches.Name", in: saveSheet.contentView) as? NSTextField)
            nameField.stringValue = "Needles"
            window.endSheet(saveSheet, returnCode: .alertFirstButtonReturn)
            saveSheet.orderOut(nil)
            XCTAssertEqual(try Array(searchMenuTitles()[6 ..< 8]), ["Saved Searches", "Needles"])

            searchField.stringValue = "something else"
            searchController.searchMode = .basic
            let manage = try searchMenuItem("GitX.History.Search.ManageSaved")
            XCTAssertTrue(try NSApp.sendAction(XCTUnwrap(manage.action), to: manage.target, from: manage))
            let manageSheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(manageSheet.accessibilityIdentifier(), "GitX.SavedSearches.Sheet")
            let table = try XCTUnwrap(descendant(identifier: "GitX.SavedSearches.Table", in: manageSheet.contentView) as? NSTableView)
            XCTAssertEqual(table.numberOfRows, 1)
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            let apply = try XCTUnwrap(descendant(identifier: "GitX.SavedSearches.Apply", in: manageSheet.contentView) as? NSButton)
            apply.performClick(nil)

            XCTAssertNil(window.attachedSheet)
            XCTAssertEqual(searchController.searchMode, .pickaxe)
            XCTAssertEqual(searchField.stringValue, "needle")
        }
    }

    func testLegacyTextOnlyRecentsAppearWithTheSavedSearchMode() throws {
        try preservingHistorySearchRecents {
            UserDefaults.standard.set(["older text", "  "], forKey: "Recent History Searches")
            UserDefaults.standard.set(PBHistorySearchMode.regex.rawValue, forKey: "PBHistorySearchMode")

            NotificationCenter.default.post(name: Notification.Name("PBHistorySearchRecentsDidChangeNotification"), object: nil)

            XCTAssertEqual(try Array(searchMenuTitles().suffix(4)), [
                "Recent Searches", "older text — Commit (pickaxe regex)", "---", "Clear Recent Searches",
            ])
            XCTAssertEqual(UserDefaults.standard.stringArray(forKey: "Recent History Searches"), ["older text", "  "])
        }
    }

    func testFailedRawHistorySearchReportsTheQueryAndClearsProgressBeforeRecovery() throws {
        try preservingHistorySearchRecents {
            let owner = try XCTUnwrap(windowController as? HistoryWindowController)
            let progress = try XCTUnwrap(historyController.searchController.progressIndicator)
            let previousErrors = owner.shownErrors.count
            // Valid raw syntax reaches Git. An unknown option fails independently
            // of the saved mode and whether a pasted query finishes before teardown.
            let query = "--gitx-unknown-history-option"
            XCTAssertTrue(try searchResultRows(for: query, mode: .raw).isEmpty)
            XCTAssertTrue(progress.isHidden)
            XCTAssertEqual(owner.shownErrors.count, previousErrors + 1)
            let failure = try XCTUnwrap(owner.shownErrors.last)
            XCTAssertTrue(try XCTUnwrap(failure.localizedFailureReason).contains(query))
            XCTAssertEqual((failure.userInfo[NSUnderlyingErrorKey] as? NSError)?.domain, PBTaskErrorDomain)

            XCTAssertFalse(try searchResultRows(for: "--author=GitX", mode: .raw).isEmpty)
            XCTAssertEqual(owner.shownErrors.count, previousErrors + 1)
            XCTAssertTrue(progress.isHidden)
        }
    }

    func testHistorySearchPastePreservesFullWhitespaceAndUnicode() throws {
        let searchField = try XCTUnwrap(historyController.searchController.searchField)
        let window = try XCTUnwrap(windowController.window)
        let pasteboard = NSPasteboard.general
        let originalItems: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        } ?? []
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(originalItems.map { $0 as NSPasteboardWriting })
        }

        searchField.stringValue = "prefix"
        XCTAssertTrue(window.makeFirstResponder(searchField))
        let editor = try XCTUnwrap(searchField.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        pasteboard.clearContents()
        pasteboard.setString("  東京 crème  ", forType: .string)
        editor.paste(self)

        XCTAssertEqual(editor.string, "prefix  東京 crème  ")
        XCTAssertEqual(searchField.stringValue, "prefix  東京 crème  ")
    }

    func testSupersededSearchResultsCannotReplaceTheNewerQueryState() throws {
        let restoreWatcher = try disableRepositoryWatcher()
        defer { restoreWatcher() }
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let started = testArtifactDirectory.appendingPathComponent("stale-search-started")
        let terminated = testArtifactDirectory.appendingPathComponent("stale-search-terminated")
        let wrapper = try installStaleHistorySearchGitWrapper(started: started, terminated: terminated)
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))
        let searchController = historyController.searchController
        let savedMode = UserDefaults.standard.object(forKey: "PBHistorySearchMode")
        defer { UserDefaults.standard.set(savedMode, forKey: "PBHistorySearchMode") }
        let searchField = try XCTUnwrap(searchController.searchField)
        let matches = try XCTUnwrap(searchController.numberOfMatchesField)
        completedBackgroundSearches = 0
        let completions = NotificationCenter.default.addObserver(
            forName: Notification.Name("PBHistoryBackgroundSearchDidFinish"), object: searchController, queue: .main
        ) { [weak self] _ in
            // swift6-safety-justification: NotificationCenter delivers this observer on the main queue.
            MainActor.assumeIsolated { self?.completedBackgroundSearches += 1 }
        }
        defer { NotificationCenter.default.removeObserver(completions) }
        func startStaleSearch() {
            for marker in [started, terminated] {
                try? FileManager.default.removeItem(at: marker)
            }
            searchController.searchMode = .raw
            searchField.stringValue = "--grep=GitXStaleHistorySearch"
            searchController.updateSearch(self)
            XCTAssertTrue(
                waitForCondition(timeout: 10) { FileManager.default.fileExists(atPath: started.path) },
                "The superseded history search never started"
            )
        }
        func waitForSearchesToFinish(_ count: Int) {
            XCTAssertTrue(
                waitForCondition(timeout: 10) {
                    FileManager.default.fileExists(atPath: terminated.path)
                        && self.completedBackgroundSearches == count
                },
                "The superseded history search did not finish"
            )
        }

        // The running search exits successfully with a match after it is terminated; the newer
        // malformed query keeps its explanation.
        startStaleSearch()
        searchField.stringValue = "--grep='unclosed"
        searchController.updateSearch(self)
        XCTAssertEqual(matches.stringValue, "Unclosed quote")
        waitForSearchesToFinish(1)
        XCTAssertEqual(matches.stringValue, "Unclosed quote")
        XCTAssertFalse(searchController.hasSearchResults())

        // A newer valid query keeps its own results.
        startStaleSearch()
        searchField.stringValue = "--grep=NoCommitHasThisSubject"
        searchController.updateSearch(self)
        waitForSearchesToFinish(3)
        XCTAssertEqual(matches.stringValue, "Not found")
        XCTAssertFalse(searchController.hasSearchResults())

        startStaleSearch()
        searchController.searchMode = .basic
        searchField.stringValue = "NoCommitHasThisSubject"
        searchController.updateSearch(self)
        waitForSearchesToFinish(4)
        XCTAssertEqual(matches.stringValue, "Not found")
        XCTAssertFalse(searchController.hasSearchResults())

        startStaleSearch()
        searchController.clearSearch()
        waitForSearchesToFinish(5)
        XCTAssertTrue(matches.isHidden)
        XCTAssertFalse(searchController.hasSearchResults())
    }

    func testSearchNavigationWrapsInBothDirectionsAndShowsTheRewindOverlay() throws {
        let searchController = historyController.searchController
        let commitList = historyController.commitList
        let window = try XCTUnwrap(windowController.window)
        let rows = try searchResultRows(for: "GitX Tests", mode: .basic)
        let lastRow = try XCTUnwrap(rows.last)
        XCTAssertEqual(rows, IndexSet(integersIn: 0 ... lastRow))
        XCTAssertGreaterThanOrEqual(lastRow, 2)
        func rewindPanels() -> [NSWindow] {
            (window.childWindows ?? []).filter { $0.styleMask == .borderless && $0.ignoresMouseEvents }
        }
        func waitForRewindPanelToClose(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(
                waitForCondition(timeout: 5) { rewindPanels().isEmpty },
                "The rewind overlay did not close",
                file: file,
                line: line
            )
        }

        // Without a selected row, Next starts at the first match, while Previous wraps to the last
        // match and shows the overlay.
        commitList.deselectAll(nil)
        searchController.selectNextResult()
        XCTAssertEqual(commitList.selectedRow, 0)
        XCTAssertTrue(rewindPanels().isEmpty)
        commitList.deselectAll(nil)
        searchController.selectPreviousResult()
        XCTAssertEqual(commitList.selectedRow, lastRow)
        XCTAssertEqual(rewindPanels().count, 1)
        waitForRewindPanelToClose()

        commitList.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let stepper = NSSegmentedControl(labels: ["Previous", "Next"], trackingMode: .selectOne, target: nil, action: nil)
        stepper.selectedSegment = 0
        searchController.stepperPressed(stepper)
        XCTAssertEqual(commitList.selectedRow, 0)
        XCTAssertTrue(rewindPanels().isEmpty)

        // Previous from the first match wraps to the last one; wrapping again while the overlay
        // is still fading reuses that overlay.
        searchController.selectPreviousResult()
        XCTAssertEqual(commitList.selectedRow, lastRow)
        XCTAssertEqual(rewindPanels().count, 1)
        stepper.selectedSegment = 1
        searchController.stepperPressed(stepper)
        XCTAssertEqual(commitList.selectedRow, 0)
        let panels = rewindPanels()
        XCTAssertEqual(panels.count, 1)
        let imageView = try XCTUnwrap(panels.first?.contentView?.viewWithTag(1234) as? NSImageView)
        let image = try XCTUnwrap(imageView.image)
        XCTAssertEqual(image.size, NSImage(named: "rewindImage")?.size)
        XCTAssertNotNil(image.tiffRepresentation)
        waitForRewindPanelToClose()
    }

    func testBackgroundSearchShowsProgressIgnoresSupersededTasksAndClearsWhenTheQueryEmptiesFirst() throws {
        let restoreWatcher = try disableRepositoryWatcher()
        defer { restoreWatcher() }
        let originalGit = try XCTUnwrap(PBGitBinary.path())
        defer { XCTAssertTrue(PBGitBinary.accept(originalGit)) }
        let started = testArtifactDirectory.appendingPathComponent("slow-search-started")
        let terminated = testArtifactDirectory.appendingPathComponent("slow-search-terminated")
        let wrapper = try installSlowHistorySearchGitWrapper(started: started, terminated: terminated)
        XCTAssertTrue(PBGitBinary.accept(wrapper.path))
        let searchController = historyController.searchController
        let searchField = try XCTUnwrap(searchController.searchField)
        let matches = try XCTUnwrap(searchController.numberOfMatchesField)
        let progress = try XCTUnwrap(searchController.progressIndicator)
        let stepper = try XCTUnwrap(searchController.stepper)
        let errorWindow = try XCTUnwrap(windowController as? HistoryWindowController)
        let shownErrorCount = errorWindow.shownErrors.count
        func backgroundSearchFinished() -> Bool {
            searchController.value(forKey: "backgroundSearchTask") == nil
        }

        searchController.searchMode = .raw
        searchField.stringValue = "--grep=GitXSlowHistorySearch"
        searchController.updateSearch(self)
        XCTAssertTrue(matches.isHidden)
        XCTAssertTrue(stepper.isHidden)
        XCTAssertTrue(
            waitForCondition(timeout: 10) { FileManager.default.fileExists(atPath: started.path) },
            "The slow history search never started"
        )
        XCTAssertTrue(waitForCondition(timeout: 5) { !progress.isHidden }, "The search progress indicator never appeared")

        // A new query terminates the running search; its signal is not reported as a failure.
        searchField.stringValue = "--author=GitX"
        searchController.updateSearch(self)
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                FileManager.default.fileExists(atPath: terminated.path) && backgroundSearchFinished()
            },
            "The superseded search was not terminated, or the replacement did not finish"
        )
        pumpRunLoop(for: 0.2)
        XCTAssertEqual(errorWindow.shownErrors.count, shownErrorCount)
        XCTAssertTrue(searchController.hasSearchResults())
        XCTAssertFalse(matches.isHidden)
        XCTAssertNotEqual(matches.stringValue, "Not found")
        XCTAssertTrue(progress.isHidden)

        // Results that arrive after the query was emptied clear the search instead of showing a count.
        searchField.stringValue = "--author=GitX"
        searchController.updateSearch(self)
        searchField.stringValue = ""
        XCTAssertTrue(waitForCondition(timeout: 10) { backgroundSearchFinished() }, "The background search did not finish")
        XCTAssertFalse(searchController.hasSearchResults())
        XCTAssertTrue(matches.isHidden)
        XCTAssertTrue(stepper.isHidden)
        XCTAssertTrue(progress.isHidden)
        XCTAssertEqual(errorWindow.shownErrors.count, shownErrorCount)
    }

    func testSearchModeChangesWithoutAMenuTemplateStillUpdateThePlaceholderAndPreference() throws {
        let defaults = UserDefaults.standard
        let oldStoredMode = defaults.object(forKey: "PBHistorySearchMode")
        defer {
            if let oldStoredMode {
                defaults.set(oldStoredMode, forKey: "PBHistorySearchMode")
            } else {
                defaults.removeObject(forKey: "PBHistorySearchMode")
            }
        }
        let searchController = historyController.searchController
        let searchField = try XCTUnwrap(searchController.searchField)
        let searchFieldCell = try XCTUnwrap(searchField.cell as? NSSearchFieldCell)
        let template = searchFieldCell.searchMenuTemplate
        defer { searchFieldCell.searchMenuTemplate = template }
        searchFieldCell.searchMenuTemplate = nil

        searchController.searchMode = .regex

        XCTAssertNil(searchFieldCell.searchMenuTemplate)
        XCTAssertEqual(searchField.placeholderString, "Commit (pickaxe regex)")
        XCTAssertEqual(defaults.integer(forKey: "PBHistorySearchMode"), PBHistorySearchMode.regex.rawValue)
    }

    func testPathMenuDisablesCommitActionsWithoutSelection() throws {
        historyController.selectedCommits = []

        let items = historyController.menuItems(forPaths: ["nested/tracked.txt"])
        let diff = try XCTUnwrap(items.first { $0.title.hasPrefix("Diff file") })
        let checkout = try XCTUnwrap(items.first { $0.title == "Checkout file" })
        let history = try XCTUnwrap(items.first { $0.title == "Show history of file" })
        let finder = try XCTUnwrap(items.first { $0.title == "Reveal in Finder" })
        let open = try XCTUnwrap(items.first { $0.title == "Open File" })

        XCTAssertFalse(diff.isEnabled)
        XCTAssertNil(diff.action)
        XCTAssertFalse(checkout.isEnabled)
        XCTAssertNil(checkout.action)
        XCTAssertTrue(history.isEnabled)
        XCTAssertTrue(finder.isEnabled)
        XCTAssertTrue(open.isEnabled)
    }

    func testPathMenuOffersGitLFSDownloadOnlyForTheCheckedOutCommit() throws {
        let commits = loadedCommits()
        let head = try XCTUnwrap(commits.first { $0.oid == repository.headOID() })
        historyController.selectedCommits = [head]
        let items = historyController.menuItems(forPaths: ["nested/tracked.txt"])
        let download = try XCTUnwrap(items.first { $0.title == "Download LFS Content" })
        XCTAssertEqual(download.action, NSSelectorFromString("downloadLFSContent:"))
        XCTAssertEqual(download.representedObject as? [String], ["nested/tracked.txt"])

        let older = try XCTUnwrap(commits.first { $0.oid != head.oid })
        historyController.selectedCommits = [older]
        XCTAssertFalse(historyController.menuItems(forPaths: ["nested/tracked.txt"]).contains { $0.title == "Download LFS Content" })
    }

    func testWorkingStateTextDragPreservesPasteboard() throws {
        let working = PBUncommittedChanges(repository: repository)
        let committed = try XCTUnwrap(loadedCommits().first)
        historyController.commitController.content = [working, committed]
        historyController.commitController.rearrangeObjects()
        let arranged = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])
        let workingRow = try XCTUnwrap(arranged.firstIndex { $0 === working })
        let table = CommitListFake()
        for column in ["ShortSHAColumn", "SubjectColumn", "AuthorColumn"] {
            table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column)))
        }
        table.testRow = workingRow
        table.revisionCell.referenceIndex = -1
        let coordinator = tableCoordinator
        let original = historyController.commitList
        historyController.setValue(table, forKey: "commitList")
        defer { historyController.setValue(original, forKey: "commitList") }
        for column in 0 ..< table.numberOfColumns {
            table.testColumn = column
            for rows in [IndexSet(integer: workingRow), IndexSet(integersIn: 0 ..< arranged.count)] {
                let pasteboard = freshPasteboard()
                pasteboard.setString("preserve drag clipboard", forType: .string)
                let changeCount = pasteboard.changeCount
                let types = pasteboard.types
                XCTAssertFalse(coordinator.tableView(table, writeRowsWith: rows, to: pasteboard))
                XCTAssertEqual(pasteboard.string(forType: .string), "preserve drag clipboard")
                XCTAssertEqual(pasteboard.changeCount, changeCount)
                XCTAssertEqual(pasteboard.types, types)
            }
        }
    }

    func testTablePasteboardDropCheckoutAndResponderInteractions() throws {
        repository.reloadRefs()
        let commits = loadedCommits()
        let featureRef = try XCTUnwrap(repository.ref(forName: "feature"))
        let sourceCommit = try XCTUnwrap(commits.first { commit in
            (commit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }.contains { $0.isEqual(to: featureRef) }
        })
        let destinationCommit = try XCTUnwrap(commits.first { $0 !== sourceCommit })
        historyController.commitController.content = [sourceCommit, destinationCommit]
        historyController.commitController.rearrangeObjects()
        let arranged = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])
        let sourceRow = try XCTUnwrap(arranged.firstIndex { $0 === sourceCommit })
        let destinationRow = try XCTUnwrap(arranged.firstIndex { $0 === destinationCommit })
        let featureIndex = try XCTUnwrap((sourceCommit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }
            .firstIndex { $0.isEqual(to: featureRef) })

        let table = CommitListFake()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SubjectColumn")))
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ShortSHAColumn")))
        table.testRow = sourceRow
        table.testColumn = table.column(withIdentifier: NSUserInterfaceItemIdentifier("ShortSHAColumn"))
        let tableCoordinator = self.tableCoordinator
        let originalCommitList = historyController.commitList
        historyController.setValue(table, forKey: "commitList")
        defer { historyController.setValue(originalCommitList, forKey: "commitList") }

        table.revisionCell.referenceIndex = -1
        let shortSHAPasteboard = freshPasteboard()
        XCTAssertTrue(tableCoordinator.tableView(
            table,
            writeRowsWith: IndexSet(integer: sourceRow),
            to: shortSHAPasteboard
        ))
        XCTAssertEqual(shortSHAPasteboard.string(forType: .string), sourceCommit.shortName())

        table.testColumn = table.column(withIdentifier: NSUserInterfaceItemIdentifier("SubjectColumn"))
        let subjectPasteboard = freshPasteboard()
        XCTAssertTrue(tableCoordinator.tableView(
            table,
            writeRowsWith: IndexSet(integer: sourceRow),
            to: subjectPasteboard
        ))
        XCTAssertTrue(subjectPasteboard.string(forType: .string)?.contains(sourceCommit.subject) == true)

        table.revisionCell.referenceIndex = Int32(featureIndex)
        let referencePasteboard = freshPasteboard()
        XCTAssertTrue(tableCoordinator.tableView(
            table,
            writeRowsWith: IndexSet(integer: sourceRow),
            to: referencePasteboard
        ))
        XCTAssertNotNil(referencePasteboard.data(forType: NSPasteboard.PasteboardType("PBGitRef")))

        let draggingInfo = DraggingInfoFake(pasteboard: referencePasteboard)
        XCTAssertEqual(
            tableCoordinator.tableView(
                table,
                validateDrop: draggingInfo,
                proposedRow: destinationRow,
                proposedDropOperation: .above
            ),
            []
        )
        XCTAssertEqual(
            tableCoordinator.tableView(
                table,
                validateDrop: draggingInfo,
                proposedRow: destinationRow,
                proposedDropOperation: .on
            ),
            .move
        )
        let emptyDraggingInfo = DraggingInfoFake(pasteboard: freshPasteboard())
        XCTAssertEqual(
            tableCoordinator.tableView(
                table,
                validateDrop: emptyDraggingInfo,
                proposedRow: destinationRow,
                proposedDropOperation: .on
            ),
            []
        )
        XCTAssertFalse(tableCoordinator.tableView(
            table,
            acceptDrop: draggingInfo,
            row: destinationRow,
            dropOperation: .above
        ))
        XCTAssertFalse(tableCoordinator.tableView(
            table,
            acceptDrop: emptyDraggingInfo,
            row: destinationRow,
            dropOperation: .on
        ))
        XCTAssertFalse(tableCoordinator.tableView(
            table,
            acceptDrop: draggingInfo,
            row: sourceRow,
            dropOperation: .on
        ))
        XCTAssertTrue(tableCoordinator.tableView(
            table,
            acceptDrop: draggingInfo,
            row: destinationRow,
            dropOperation: .on
        ))
        let historyWindowController = try XCTUnwrap(windowController as? HistoryWindowController)
        XCTAssertEqual(historyWindowController.confirmationCount, 1)
        XCTAssertTrue((destinationCommit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }.contains { $0.isEqual(to: featureRef) })

        let missingRef = PBGitRef(string: "refs/heads/history-tests-missing")
        destinationCommit.addRef(missingRef)
        table.testRow = destinationRow
        table.revisionCell.referenceIndex = try Int32(XCTUnwrap(
            (destinationCommit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }
                .firstIndex { $0.isEqual(to: missingRef) }
        ))
        tableCoordinator.didDoubleClickCommitList(table)
        XCTAssertEqual(historyWindowController.shownErrors.count, 1)

        historyController.selectedCommits = [destinationCommit]
        let checkoutSender = NSMenuItem()
        checkoutSender.representedObject = ["nested/tracked.txt"]
        historyController.checkoutFiles(checkoutSender)
        let badCheckoutSender = NSMenuItem()
        badCheckoutSender.representedObject = ["does-not-exist.txt"]
        historyController.checkoutFiles(badCheckoutSender)
        XCTAssertEqual(historyWindowController.shownErrors.count, 2)

        historyController.commitController.setSelectedObjects([destinationCommit])
        historyController.selectedCommits = [destinationCommit]
        XCTAssertTrue(historyController.isCommitSelected())
        historyController.selectedCommits = []
        XCTAssertFalse(historyController.isCommitSelected())

        historyController.selectedCommitDetailsIndex = 1
        historyController.gitTree = destinationCommit.tree
        pumpRunLoop()
        if let firstPath = historyController.treeController.arrangedObjects.children?.first?.indexPath {
            historyController.treeController.setSelectionIndexPath(firstPath)
            XCTAssertFalse(historyController.contextMenuForTreeView().items.isEmpty)
        }

        let qlTextView = QLTextViewFake(frame: .zero)
        historyController.view.addSubview(qlTextView)
        XCTAssertTrue(windowController.window?.makeFirstResponder(qlTextView) == true)
        historyController.selectNext(self)
        historyController.selectPrevious(self)
        XCTAssertEqual(qlTextView.findActionCount, 2)

        let focusSearchEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.option, .command],
            timestamp: 0,
            windowNumber: windowController.window?.windowNumber ?? 0,
            context: nil,
            characters: "f",
            charactersIgnoringModifiers: "f",
            isARepeat: false,
            keyCode: 3
        ))
        historyController.keyDown(with: focusSearchEvent)
        let searchField = try XCTUnwrap(historyController.value(forKey: "searchField") as? NSSearchField)
        XCTAssertTrue(windowController.window?.firstResponder === searchField.currentEditor())

        let previewKeyEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowController.window?.windowNumber ?? 0,
            context: nil,
            characters: "j",
            charactersIgnoringModifiers: "j",
            isARepeat: false,
            keyCode: 38
        ))
        XCTAssertTrue(historyController.previewPanel(nil, handle: previewKeyEvent))
    }

    func testCommitListSpaceKeyFollowsTheDetailMode() throws {
        func spaceEvent(modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: windowController.window?.windowNumber ?? 0,
                context: nil,
                characters: " ",
                charactersIgnoringModifiers: " ",
                isARepeat: false,
                keyCode: 49
            ))
        }
        let commit = try XCTUnwrap(loadedCommits().first)
        historyController.commitController.setSelectedObjects([commit])
        historyController.updateKeys()

        // Details pages the diff; Flow has nothing to page or preview, so the
        // key falls through to the table without opening an empty Quick Look.
        historyController.selectedCommitDetailsIndex = 0
        try historyController.commitList.keyDown(with: spaceEvent(modifiers: []))
        try historyController.commitList.keyDown(with: spaceEvent(modifiers: [.shift]))
        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 0)

        historyController.selectedCommitDetailsIndex = 2
        try historyController.commitList.keyDown(with: spaceEvent(modifiers: []))
        XCTAssertEqual(historyController.selectedCommitDetailsIndex, 2)
        XCTAssertEqual(historyController.selectedCommits, [commit])

        // Assert the actual Quick Look dispatch, not only the selected tab.
        let quickLookSpy = try XCTUnwrap(QuickLookHistoryControllerSpy(
            repository: repository,
            superController: nil
        ))
        let commitList = historyController.commitList
        let originalController = commitList.value(forKey: "controller")
        commitList.setValue(quickLookSpy, forKey: "controller")
        defer { commitList.setValue(originalController, forKey: "controller") }

        quickLookSpy.detailIndex = 2
        try commitList.keyDown(with: spaceEvent(modifiers: []))
        XCTAssertEqual(quickLookSpy.toggleCount, 0, "Flow must not open an empty Quick Look panel")

        quickLookSpy.detailIndex = 1
        try commitList.keyDown(with: spaceEvent(modifiers: []))
        XCTAssertEqual(quickLookSpy.toggleCount, 1, "Tree mode must continue to route Space to Quick Look")
    }

    func testBranchDragSourceMaskNegotiatesMoveOnlyInsideApplication() throws {
        let commitListClass = try XCTUnwrap(NSClassFromString("GitX.PBCommitList") as? NSTableView.Type)
        let commitList = commitListClass.init(frame: .zero)
        let selector = NSSelectorFromString("branchDragSourceOperationMaskForContext:")
        let implementation = try XCTUnwrap(commitList.method(for: selector))
        typealias SourceMaskImplementation = @convention(c) (
            AnyObject,
            Selector,
            NSDraggingContext
        ) -> NSDragOperation
        // swift6-safety-justification: The Objective-C entry point accepts exactly one NSDraggingContext enum argument.
        let sourceMask = unsafeBitCast(implementation, to: SourceMaskImplementation.self)

        XCTAssertEqual(
            sourceMask(commitList, selector, .withinApplication),
            .move
        )
        XCTAssertEqual(
            sourceMask(commitList, selector, .outsideApplication),
            []
        )
    }

    func testBranchLabelDragPayloadAndEligibility() throws {
        repository.reloadRefs()
        let commits = loadedCommits()
        historyController.commitController.content = commits
        historyController.commitController.rearrangeObjects()
        let arranged = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])

        let table = CommitListFake()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SubjectColumn")))
        table.testColumn = 0
        let tableCoordinator = self.tableCoordinator
        let originalCommitList = historyController.commitList
        historyController.setValue(table, forKey: "commitList")
        defer { historyController.setValue(originalCommitList, forKey: "commitList") }

        func writeDrag(for ref: PBGitRef) throws -> (Bool, NSPasteboard, Int, Int) {
            let row = try XCTUnwrap(arranged.firstIndex { commit in
                (commit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }.contains { $0.isEqual(to: ref) }
            })
            let referenceIndex = try XCTUnwrap(
                (arranged[row].refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }.firstIndex { $0.isEqual(to: ref) }
            )
            table.testRow = row
            table.revisionCell.referenceIndex = Int32(referenceIndex)
            let pasteboard = freshPasteboard()
            let didWrite = tableCoordinator.tableView(
                table,
                writeRowsWith: IndexSet(integer: row),
                to: pasteboard
            )
            return (didWrite, pasteboard, row, referenceIndex)
        }

        let feature = try XCTUnwrap(repository.ref(forName: "feature"))
        let (didWriteFeature, featurePasteboard, featureRow, _) = try writeDrag(for: feature)
        XCTAssertTrue(didWriteFeature)
        let featureData = try XCTUnwrap(
            featurePasteboard.data(forType: NSPasteboard.PasteboardType("PBGitRef"))
        )
        let payload = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: featureData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(payload["version"] as? Int, 1)
        XCTAssertEqual(payload["referenceName"] as? String, "refs/heads/feature")
        XCTAssertEqual(payload["sourceSHA"] as? String, arranged[featureRow].sha)

        let ineligibleReferences = try [
            XCTUnwrap(repository.headRef()?.ref()),
            XCTUnwrap(repository.ref(forName: "v1")),
            XCTUnwrap(repository.ref(forName: "origin/main")),
        ]
        for ref in ineligibleReferences {
            let (didWrite, pasteboard, _, _) = try writeDrag(for: ref)
            XCTAssertFalse(didWrite)
            XCTAssertNil(pasteboard.data(forType: NSPasteboard.PasteboardType("PBGitRef")))
        }

        table.testRow = arranged.count
        table.revisionCell.referenceIndex = 0
        let outOfRangePasteboard = freshPasteboard()
        XCTAssertFalse(tableCoordinator.tableView(
            table,
            writeRowsWith: IndexSet(integer: arranged.count),
            to: outOfRangePasteboard
        ))
        XCTAssertNil(outOfRangePasteboard.data(forType: NSPasteboard.PasteboardType("PBGitRef")))
    }

    func testBranchMoveSurvivesCommitAndReferenceReordering() throws {
        let drag = try branchDragFixture()
        try XCTUnwrap(drag.sourceCommit.refs).insert(PBGitRef(string: "refs/tags/reordered-label"), at: 0)
        historyController.commitController.sortDescriptors = [
            NSSortDescriptor(key: "SHA", ascending: false),
        ]
        historyController.commitController.rearrangeObjects()
        let reordered = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])
        let destinationRow = try XCTUnwrap(reordered.firstIndex { $0.sha == drag.destinationCommit.sha })
        let info = DraggingInfoFake(pasteboard: drag.pasteboard)

        XCTAssertEqual(
            tableCoordinator.tableView(
                drag.table,
                validateDrop: info,
                proposedRow: destinationRow,
                proposedDropOperation: .on
            ),
            .move
        )
        XCTAssertTrue(tableCoordinator.tableView(
            drag.table,
            acceptDrop: info,
            row: destinationRow,
            dropOperation: .on
        ))
        XCTAssertTrue(
            (drag.destinationCommit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }
                .contains { $0.ref == "refs/heads/feature" }
        )
    }

    func testBranchMoveRejectsStaleReference() throws {
        let drag = try branchDragFixture()
        try fixture.git(["update-ref", "refs/heads/feature", drag.destinationCommit.sha])
        XCTAssertEqual(
            tableCoordinator.tableView(
                drag.table,
                validateDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
                proposedRow: drag.destinationRow,
                proposedDropOperation: .on
            ),
            []
        )
        XCTAssertFalse(tableCoordinator.tableView(
            drag.table,
            acceptDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
            row: drag.destinationRow,
            dropOperation: .on
        ))
    }

    func testBranchMoveRejectsSourceThatBecameCheckedOutAfterDragStarted() throws {
        let checkedOutDrag = try branchDragFixture()
        try fixture.git(["checkout", "--quiet", "feature"])
        XCTAssertFalse(tableCoordinator.tableView(
            checkedOutDrag.table,
            acceptDrop: DraggingInfoFake(pasteboard: checkedOutDrag.pasteboard),
            row: checkedOutDrag.destinationRow,
            dropOperation: .on
        ))
        XCTAssertEqual(
            try XCTUnwrap(windowController as? HistoryWindowController).confirmationCount,
            0
        )
    }

    func testBranchMoveRejectsDetachedRepositoryWindow() throws {
        let drag = try branchDragFixture()
        let historyWindowController = try XCTUnwrap(windowController as? HistoryWindowController)
        historyWindowController.repository = nil

        XCTAssertFalse(tableCoordinator.tableView(
            drag.table,
            acceptDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
            row: drag.destinationRow,
            dropOperation: .on
        ))
        XCTAssertEqual(historyWindowController.confirmationCount, 0)
    }

    func testBranchMoveRejectsCopyOnlyMalformedLegacyAndWorkingStateDrops() throws {
        let drag = try branchDragFixture()
        let copyOnlyInfo = DraggingInfoFake(pasteboard: drag.pasteboard)
        copyOnlyInfo.draggingSourceOperationMask = .copy
        XCTAssertEqual(
            tableCoordinator.tableView(
                drag.table,
                validateDrop: copyOnlyInfo,
                proposedRow: drag.destinationRow,
                proposedDropOperation: .on
            ),
            []
        )
        XCTAssertFalse(tableCoordinator.tableView(
            drag.table,
            acceptDrop: copyOnlyInfo,
            row: drag.destinationRow,
            dropOperation: .on
        ))

        for malformedData in try [
            PropertyListSerialization.data(
                fromPropertyList: [-1, -1],
                format: .binary,
                options: 0
            ),
            Data("not a property list".utf8),
            branchPayloadData(
                referenceName: "refs/remotes/origin/main",
                sourceSHA: drag.sourceCommit.sha
            ),
            branchPayloadData(
                referenceName: "refs/heads/feature",
                sourceSHA: "-1"
            ),
        ] {
            let malformedPasteboard = freshPasteboard()
            malformedPasteboard.setData(
                malformedData,
                forType: NSPasteboard.PasteboardType("PBGitRef")
            )
            let malformedInfo = DraggingInfoFake(pasteboard: malformedPasteboard)
            XCTAssertEqual(
                tableCoordinator.tableView(
                    drag.table,
                    validateDrop: malformedInfo,
                    proposedRow: drag.destinationRow,
                    proposedDropOperation: .on
                ),
                []
            )
            XCTAssertFalse(tableCoordinator.tableView(
                drag.table,
                acceptDrop: malformedInfo,
                row: drag.destinationRow,
                dropOperation: .on
            ))
        }

        let workingState = PBUncommittedChanges(repository: repository)
        historyController.commitController.content = [drag.sourceCommit, workingState]
        historyController.commitController.sortDescriptors = []
        historyController.commitController.rearrangeObjects()
        let arranged = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])
        let workingStateRow = try XCTUnwrap(arranged.firstIndex { $0 is PBUncommittedChanges })
        XCTAssertEqual(
            tableCoordinator.tableView(
                drag.table,
                validateDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
                proposedRow: workingStateRow,
                proposedDropOperation: .on
            ),
            []
        )
        XCTAssertFalse(tableCoordinator.tableView(
            drag.table,
            acceptDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
            row: workingStateRow,
            dropOperation: .on
        ))
    }

    func testBranchMoveRejectsSameCommitAtDifferentRow() throws {
        let drag = try branchDragFixture()
        let duplicate = PBGitCommit(repository: repository, andCommit: drag.sourceCommit.gtCommit)
        historyController.commitController.content = [drag.sourceCommit, duplicate]
        historyController.commitController.sortDescriptors = []
        historyController.commitController.rearrangeObjects()
        let arranged = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])
        let duplicateRow = try XCTUnwrap(arranged.firstIndex { $0 === duplicate })
        XCTAssertNotEqual(duplicateRow, drag.sourceRow)
        XCTAssertEqual(duplicate.sha, drag.sourceCommit.sha)

        XCTAssertEqual(
            tableCoordinator.tableView(
                drag.table,
                validateDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
                proposedRow: duplicateRow,
                proposedDropOperation: .on
            ),
            []
        )
        XCTAssertFalse(tableCoordinator.tableView(
            drag.table,
            acceptDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
            row: duplicateRow,
            dropOperation: .on
        ))
    }

    func testBranchMoveCancellationLeavesReferenceUnchanged() throws {
        let drag = try branchDragFixture()
        let historyWindowController = try XCTUnwrap(windowController as? HistoryWindowController)
        historyWindowController.automaticallyConfirms = false

        XCTAssertTrue(tableCoordinator.tableView(
            drag.table,
            acceptDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
            row: drag.destinationRow,
            dropOperation: .on
        ))
        XCTAssertEqual(historyWindowController.confirmationCount, 1)
        XCTAssertTrue(
            (drag.sourceCommit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }
                .contains { $0.ref == "refs/heads/feature" }
        )
        XCTAssertFalse(
            (drag.destinationCommit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }
                .contains { $0.ref == "refs/heads/feature" }
        )
        XCTAssertEqual(repository.ref(forName: "feature")?.ref, "refs/heads/feature")
    }

    func testBranchMoveRejectsReferenceChangedWhileConfirmationIsOpen() throws {
        let drag = try branchDragFixture()
        let historyWindowController = try XCTUnwrap(windowController as? HistoryWindowController)
        historyWindowController.automaticallyConfirms = false

        XCTAssertTrue(tableCoordinator.tableView(
            drag.table,
            acceptDrop: DraggingInfoFake(pasteboard: drag.pasteboard),
            row: drag.destinationRow,
            dropOperation: .on
        ))
        let interveningSHA = try fixture.git(["rev-parse", "main"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try fixture.git(["update-ref", "refs/heads/feature", interveningSHA])

        historyWindowController.confirmPendingAction()

        XCTAssertEqual(
            try fixture.git(["rev-parse", "refs/heads/feature"])
                .trimmingCharacters(in: .whitespacesAndNewlines),
            interveningSHA
        )
        XCTAssertEqual(historyWindowController.shownErrors.count, 1)
    }

    private func loadedCommits() -> [PBGitCommit] {
        waitForHistory()
        return repository.revisionList?.commits.compactMap { $0 as? PBGitCommit } ?? []
    }

    private func selectCommitForFlowAnalysis(
        revision: String = "main",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let sha = try? fixture.git(["rev-parse", revision])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let commit = loadedCommits().first { $0.sha == sha }
        XCTAssertNotNil(commit, "The \(revision) commit was not loaded", file: file, line: line)
        guard let commit else { return }
        historyController.commitController.setSelectedObjects([commit])
        historyController.updateKeys()
        XCTAssertEqual(historyController.selectedCommits, [commit], file: file, line: line)
    }

    /// Commits the staged fixture changes and waits until History lists the
    /// new commit, returning its SHA.
    @discardableResult
    private func commitAndReloadHistory(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        try fixture.git(["commit", "--quiet", "-m", message])
        let sha = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        historyController.refresh(self)
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                let revisionIsVisible = self.repository.revisionList?.commits.contains {
                    ($0 as? PBGitCommit)?.sha == sha
                } == true
                let arrangedCommitIsVisible = (self.historyController.commitController.arrangedObjects as? [PBGitCommit])?
                    .contains { $0.sha == sha } == true
                return revisionIsVisible && arrangedCommitIsVisible
            },
            "History did not list and arrange the commit \"\(message)\"",
            file: file,
            line: line
        )
        return sha
    }

    /// Selects the Uncommitted Changes row and shows its Flow tab.
    private func showUncommittedChangesInFlow() throws {
        historyController.updateUncommittedChanges()
        let workingState = try XCTUnwrap(
            historyController.commitController.value(forKey: "pinnedObject") as? PBUncommittedChanges
        )
        historyController.commitController.setSelectedObjects([workingState])
        historyController.updateKeys()
        historyController.selectedCommitDetailsIndex = 2
    }

    private func flowMenuItem(tag: Int, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: "Flow Review", action: action, keyEquivalent: "")
        item.tag = tag
        return item
    }

    private func flowLabels(in flowView: NSView) -> [String] {
        controls(in: flowView).compactMap { control in
            guard let label = control as? NSTextField,
                  !label.isHiddenOrHasHiddenAncestor
            else { return nil }
            return label.stringValue
        }
    }

    private func searchResultRows(
        for query: String,
        mode: PBHistorySearchMode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> IndexSet {
        let searchController = historyController.searchController
        let searchField = try XCTUnwrap(searchController.searchField, file: file, line: line)
        XCTAssertTrue(
            waitForCondition(timeout: 10) {
                self.repository.revisionList?.isUpdating != true
            },
            "Revision loading did not settle before history search",
            file: file,
            line: line
        )
        searchController.searchMode = mode
        searchField.stringValue = query
        searchController.updateSearch(self)

        if mode != .basic {
            XCTAssertTrue(
                waitForCondition {
                    searchController.value(forKey: "backgroundSearchTask") == nil
                },
                "Background history search did not finish",
                file: file,
                line: line
            )
        }

        let count = try XCTUnwrap(
            historyController.commitController.arrangedObjects as? [PBGitCommit],
            file: file,
            line: line
        ).count
        return IndexSet((0 ..< count).filter {
            searchController.isRow(inSearchResults: $0)
        })
    }

    private struct BranchDragFixture {
        let table: CommitListFake
        let sourceCommit: PBGitCommit
        let destinationCommit: PBGitCommit
        let sourceRow: Int
        let destinationRow: Int
        let pasteboard: NSPasteboard
    }

    private func branchDragFixture() throws -> BranchDragFixture {
        repository.reloadRefs()
        let commits = loadedCommits()
        let feature = try XCTUnwrap(repository.ref(forName: "feature"))
        let sourceCommit = try XCTUnwrap(commits.first { commit in
            (commit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }.contains { $0.ref == feature.ref }
        })
        let destinationCommit = try XCTUnwrap(commits.first { $0.sha != sourceCommit.sha })
        historyController.commitController.content = [sourceCommit, destinationCommit]
        historyController.commitController.sortDescriptors = []
        historyController.commitController.rearrangeObjects()
        let arranged = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])
        let sourceRow = try XCTUnwrap(arranged.firstIndex { $0 === sourceCommit })
        let destinationRow = try XCTUnwrap(arranged.firstIndex { $0 === destinationCommit })
        let referenceIndex = try XCTUnwrap(
            (sourceCommit.refs ?? NSMutableArray()).compactMap { $0 as? PBGitRef }.firstIndex { $0.ref == feature.ref }
        )

        let table = CommitListFake()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SubjectColumn")))
        table.testColumn = 0
        table.testRow = sourceRow
        table.revisionCell.referenceIndex = Int32(referenceIndex)
        let pasteboard = freshPasteboard()
        XCTAssertTrue(tableCoordinator.tableView(
            table,
            writeRowsWith: IndexSet(integer: sourceRow),
            to: pasteboard
        ))
        return BranchDragFixture(
            table: table,
            sourceCommit: sourceCommit,
            destinationCommit: destinationCommit,
            sourceRow: sourceRow,
            destinationRow: destinationRow,
            pasteboard: pasteboard
        )
    }

    private func branchPayloadData(
        referenceName: String,
        sourceSHA: String,
        version: Int = 1
    ) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: [
                "version": version,
                "referenceName": referenceName,
                "sourceSHA": sourceSHA,
            ],
            format: .binary,
            options: 0
        )
    }

    private func flattenedTree(_ root: PBGitTree) -> [PBGitTree] {
        if root.leaf {
            return [root]
        }
        guard let children = root.children as? [PBGitTree] else {
            XCTFail("Tree children must retain their production type")
            return [root]
        }
        return [root] + children.flatMap(flattenedTree)
    }

    private func descendant(identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.accessibilityIdentifier() == identifier {
            return root
        }
        return root.subviews.lazy.compactMap { self.descendant(identifier: identifier, in: $0) }.first
    }

    private func controls(in view: NSView) -> [NSControl] {
        view.subviews.flatMap { child -> [NSControl] in
            var result = controls(in: child)
            if let control = child as? NSControl {
                result.insert(control, at: 0)
            }
            return result
        }
    }

    private func firstLeafNode(in node: NSTreeNode) -> NSTreeNode? {
        if (node.representedObject as? PBGitTree)?.leaf == true {
            return node
        }
        return node.children?.lazy.compactMap(firstLeafNode).first
    }

    private func waitForTreeLeaf(timeout: TimeInterval = 3.0) -> NSTreeNode? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let leaf = firstLeafNode(in: historyController.treeController.arrangedObjects) {
                return leaf
            }
            pumpRunLoop()
        }
        return nil
    }

    private func waitForTreeNode(fullPath: String, timeout: TimeInterval = 3.0) -> NSTreeNode? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let node = treeNode(fullPath: fullPath, in: historyController.treeController.arrangedObjects) {
                return node
            }
            pumpRunLoop()
        }
        return nil
    }

    private func waitForCondition(timeout: TimeInterval = 5.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            pumpRunLoop()
        }
        return condition()
    }

    private func treeNode(fullPath: String, in node: NSTreeNode) -> NSTreeNode? {
        if (node.representedObject as? PBGitTree)?.fullPath == fullPath {
            return node
        }
        return node.children?.lazy.compactMap { self.treeNode(fullPath: fullPath, in: $0) }.first
    }

    private var tableCoordinator: PBHistoryTableInteractionCoordinator {
        historyController.commitList.delegate as! PBHistoryTableInteractionCoordinator
    }

    private func waitForHistory(file: StaticString = #filePath, line: UInt = #line) {
        guard repository != nil else { return }
        let deadline = Date().addingTimeInterval(10)
        let minimumDrainDate = Date().addingTimeInterval(0.25)
        while Date() < deadline {
            let hasCommits = (repository.revisionList?.commits.count ?? 0) > 0
            if Date() >= minimumDrainDate,
               repository.revisionList?.isUpdating != true || hasCommits
            {
                return
            }
            pumpRunLoop()
        }
        XCTAssertGreaterThan(repository.revisionList?.commits.count ?? 0, 0, file: file, line: line)
    }

    private func refreshIndex(until expected: (() -> Bool)? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let index = repository.index
        guard waitForCondition(timeout: 10, { self.indexIsQuiescent(index) }) else {
            XCTFail("Refresh waits for the actual writer and reconciliation", file: file, line: line)
            return
        }
        let revision = index.snapshotRevision
        index.refresh()
        XCTAssertTrue(waitForCondition(timeout: 10) {
            index.snapshotRevision > revision && self.indexIsQuiescent(index) && (expected?() ?? true)
        }, "Refresh publishes a newer complete snapshot with the requested state", file: file, line: line)
        pumpRunLoop()
    }

    private func pumpRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    private func pumpRunLoop(for interval: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(interval))
    }

    private func installCancellableGitWrapper(started: URL, terminated: URL) throws -> URL {
        let wrapper = testArtifactDirectory.appendingPathComponent("git-flow-wrapper")
        let startedPath = shellSingleQuoted(started.path)
        let terminatedPath = shellSingleQuoted(terminated.path)
        let script = """
        #!/bin/bash
        terminated=\(terminatedPath)
        for argument in "$@"; do
            if [[ "$argument" == *":Cancelled.swift" ]]; then
                : > \(startedPath)
                trap ': > "$terminated"; exit 143' TERM
                while true; do
                    sleep 1
                done
            fi
        done
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return wrapper
    }

    /// Blocks only the raw history search for `--grep=GitXStaleHistorySearch`. When terminated it still
    /// prints the newest commit and exits successfully, like a search that finished just before the signal.
    private func installStaleHistorySearchGitWrapper(started: URL, terminated: URL) throws -> URL {
        let wrapper = testArtifactDirectory.appendingPathComponent("git-stale-history-search-wrapper")
        let startedPath = shellSingleQuoted(started.path)
        let terminatedPath = shellSingleQuoted(terminated.path)
        let script = """
        #!/bin/bash
        terminated=\(terminatedPath)
        for argument in "$@"; do
            if [[ "$argument" == "--grep=GitXStaleHistorySearch" ]]; then
                trap '/usr/bin/git log -1 --pretty=format:%H; : > "$terminated"; exit 0' TERM
                : > \(startedPath)
                /bin/sleep 30 &
                wait $!
                exit 0
            fi
        done
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return wrapper
    }

    /// Blocks only the raw history search for `--grep=GitXSlowHistorySearch` until it is terminated,
    /// then dies from the same SIGTERM so PBTask reports a caught signal; other Git work runs normally.
    private func installSlowHistorySearchGitWrapper(started: URL, terminated: URL) throws -> URL {
        for marker in [started, terminated] {
            try? FileManager.default.removeItem(at: marker)
        }
        let wrapper = testArtifactDirectory.appendingPathComponent("git-slow-history-search-wrapper")
        let startedPath = shellSingleQuoted(started.path)
        let terminatedPath = shellSingleQuoted(terminated.path)
        let script = """
        #!/bin/bash
        terminated=\(terminatedPath)
        for argument in "$@"; do
            if [[ "$argument" == "--grep=GitXSlowHistorySearch" ]]; then
                trap ': > "$terminated"; trap - TERM; kill -TERM $$' TERM
                : > \(startedPath)
                /bin/sleep 30 &
                wait $!
                exit 0
            fi
        done
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return wrapper
    }

    private func installLoggingGitWrapper(log: URL, oversizedBlobPath: String? = nil) throws -> URL {
        let wrapper = testArtifactDirectory.appendingPathComponent("git-flow-logging-wrapper")
        let logPath = shellSingleQuoted(log.path)
        let oversizedBlobResponse = oversizedBlobPath.map { path in
            """
            if [[ "$*" == *"cat-file -s"* && "$*" == *":\(path)"* ]]; then
                printf '2200018\\n'
                exit 0
            fi
            """
        } ?? ""
        let script = """
        #!/bin/bash
        printf '%s\\n' "$*" >> \(logPath)
        \(oversizedBlobResponse)
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return wrapper
    }

    private func installOversizedNameStatusGitWrapper() throws -> URL {
        let wrapper = testArtifactDirectory.appendingPathComponent("git-flow-oversized-output-wrapper")
        let script = """
        #!/bin/bash
        for argument in "$@"; do
            if [[ "$argument" == "--raw" ]]; then
                /bin/dd if=/dev/zero bs=1048576 count=25 2>/dev/null
                exit 0
            fi
        done
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return wrapper
    }

    private func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private func menuItems(selector: String, argument: Any?) -> [NSMenuItem]? {
        historyController.perform(NSSelectorFromString(selector), with: argument)?
            .takeUnretainedValue() as? [NSMenuItem]
    }

    private func freshPasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("GitX.HistoryTests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        return pasteboard
    }

    private func assertMenu(
        _ items: [NSMenuItem]?,
        contains fragments: [String],
        excludes excludedFragments: [String] = [],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let titles = items?.map(\.title) ?? []
        for fragment in fragments {
            XCTAssertTrue(titles.contains { $0.contains(fragment) }, "Missing \(fragment) in \(titles)", file: file, line: line)
        }
        for fragment in excludedFragments {
            XCTAssertFalse(titles.contains { $0.contains(fragment) }, "Unexpected \(fragment) in \(titles)", file: file, line: line)
        }
        XCTAssertTrue(items?.allSatisfy { $0.isSeparatorItem || $0.representedObject != nil } == true, file: file, line: line)
    }
}
