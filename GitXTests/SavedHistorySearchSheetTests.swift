import AppKit
@testable import GitX
import GitXCore
import XCTest

/// The Save Search and Saved Searches sheets attach to their window and change the app-wide saved searches.
@MainActor
// swift6-safety-justification: XCTest's nonisolated setup and teardown enter MainActor synchronously; every window, sheet and fixture stays on main.
final class SavedHistorySearchSheetTests: XCTestCase, @unchecked Sendable {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var notificationCenter: NotificationCenter!
    private var store: GitX.SavedHistorySearchStore!
    private var window: NSWindow!
    private let raw = HistorySearchQuery(mode: .raw, text: "--author='Ada Lovelace'")
    private let pickaxe = HistorySearchQuery(mode: .pickaxe, text: "needle")

    override nonisolated func setUp() {
        super.setUp()
        // swift6-safety-justification: XCTest invokes this synchronous AppKit fixture setup on the main thread.
        MainActor.assumeIsolated { prepare() }
    }

    override nonisolated func tearDown() {
        // swift6-safety-justification: XCTest invokes this synchronous AppKit fixture teardown on the main thread.
        MainActor.assumeIsolated { dismissPresentations() }
        super.tearDown()
    }

    private func prepare() {
        suiteName = "GitXTests.SavedHistorySearchSheets.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        notificationCenter = NotificationCenter()
        store = GitX.SavedHistorySearchStore(
            preferences: GitX.ApplicationPreferences(userDefaults: defaults),
            notificationCenter: notificationCenter
        )
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
    }

    private func dismissPresentations() {
        while let sheet = window?.attachedSheet {
            window.endSheet(sheet)
            sheet.orderOut(nil)
        }
        window?.close()
        window = nil
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: Helpers

    private func end(_ response: NSApplication.ModalResponse) throws {
        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet, returnCode: response)
        sheet.orderOut(nil)
    }

    private func waitForSheet(_ matches: @escaping (NSWindow) -> Bool = { _ in true }) throws -> NSWindow {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let sheet = window.attachedSheet, matches(sheet) {
                return sheet
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return try XCTUnwrap(window.attachedSheet, "No sheet appeared")
    }

    private func texts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
        return own + view.subviews.flatMap(texts(in:))
    }

    private func button(_ identifier: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.accessibilityIdentifier() == identifier {
            return button
        }
        return view.subviews.lazy.compactMap { self.button(identifier, in: $0) }.first
    }

    private func type(_ text: String, into prompt: GitX.SavedHistorySearchSavePrompt) {
        prompt.nameField.stringValue = text
        prompt.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: prompt.nameField))
    }

    private func makePrompt(_ query: HistorySearchQuery) -> GitX.SavedHistorySearchSavePrompt {
        GitX.SavedHistorySearchSavePrompt(query: query, modeLabel: "Raw", store: store)
    }

    // MARK: Save Search

    func testSaveSheetExplainsNamesWhileTypingAndSavesANewSearch() throws {
        _ = try store.save(name: "Fixes", query: pickaxe).get()
        var results: [SavedHistorySearch?] = []
        let prompt = makePrompt(raw)

        prompt.present(for: window) { results.append($0) }
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertNil(NSApp.modalWindow)
        let save = try XCTUnwrap(button("GitX.SavedSearches.Save", in: sheet.contentView))
        XCTAssertTrue(texts(in: sheet.contentView).contains {
            $0.contains("“--author='Ada Lovelace'” (Raw)")
        })
        XCTAssertEqual(prompt.nameField.accessibilityIdentifier(), "GitX.SavedSearches.Name")
        XCTAssertFalse(save.isEnabled)
        XCTAssertTrue(prompt.messageField.isHidden)

        type(String(repeating: "x", count: 65), into: prompt)
        XCTAssertFalse(save.isEnabled)
        XCTAssertEqual(prompt.messageField.stringValue, "Use a name of 64 characters or fewer.")
        try attachScreenshot(of: sheet, named: "PR2-Save-Search-Sheet-Name-Too-Long")

        type(" fixes ", into: prompt)
        XCTAssertTrue(save.isEnabled)
        XCTAssertEqual(prompt.messageField.stringValue, "A saved search named “Fixes” already exists. Saving replaces it.")

        type(" Ada ", into: prompt)
        XCTAssertTrue(save.isEnabled)
        XCTAssertTrue(prompt.messageField.isHidden)
        try end(.alertFirstButtonReturn)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first??.name, "Ada")
        XCTAssertEqual(store.library.search(named: "ada")?.query, raw)
        XCTAssertNil(window.attachedSheet)
    }

    func testCancellingTheSaveSheetSavesNothing() throws {
        var results: [SavedHistorySearch?] = []
        let prompt = makePrompt(raw)
        prompt.present(for: window) { results.append($0) }
        type("Ada", into: prompt)

        try end(.alertSecondButtonReturn)

        XCTAssertEqual(results, [nil])
        XCTAssertTrue(store.library.searches.isEmpty)
    }

    func testSavingADuplicateNameAsksBeforeReplacingIt() throws {
        let original = try store.save(name: "Fixes", query: pickaxe).get()
        var results: [SavedHistorySearch?] = []

        let declined = makePrompt(raw)
        declined.present(for: window) { results.append($0) }
        type("FIXES", into: declined)
        try end(.alertFirstButtonReturn)
        let confirmation = try waitForSheet { [self] sheet in button("GitX.SavedSearches.Replace", in: sheet.contentView) != nil }
        XCTAssertTrue(texts(in: confirmation.contentView).contains("Replace “Fixes”?"))
        try end(.alertSecondButtonReturn)
        XCTAssertEqual(results, [nil])
        XCTAssertEqual(store.library.searches, [original])

        let accepted = makePrompt(raw)
        accepted.present(for: window) { results.append($0) }
        type("FIXES", into: accepted)
        try end(.alertFirstButtonReturn)
        let replace = try waitForSheet { [self] sheet in button("GitX.SavedSearches.Replace", in: sheet.contentView) != nil }
        try attachScreenshot(of: replace, named: "PR2-Save-Search-Replace-Confirmation")
        try end(.alertFirstButtonReturn)

        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.last??.id, original.id)
        XCTAssertEqual(store.library.searches.map(\.name), ["FIXES"])
        XCTAssertEqual(store.library.searches.first?.query, raw)
    }

    func testASaveTheLibraryRefusesIsExplainedInAFollowingSheet() throws {
        for index in 0 ..< SavedHistorySearchLibrary.maximumCount {
            _ = try store.save(name: "Search \(index)", query: pickaxe).get()
        }
        var results: [SavedHistorySearch?] = []
        let prompt = makePrompt(raw)
        prompt.present(for: window) { results.append($0) }
        type("One more", into: prompt)
        let save = try XCTUnwrap(button("GitX.SavedSearches.Save", in: window.attachedSheet?.contentView))
        XCTAssertFalse(save.isEnabled)

        // Return cannot reach a disabled button, but a forced save is still refused and explained.
        try end(.alertFirstButtonReturn)
        let failure = try waitForSheet { [self] sheet in
            texts(in: sheet.contentView).contains("The search could not be saved")
        }
        XCTAssertTrue(texts(in: failure.contentView).contains(
            "You can keep up to 100 saved searches. Remove one to save another."
        ))
        XCTAssertTrue(results.isEmpty)
        try end(.alertFirstButtonReturn)

        XCTAssertEqual(results, [nil])
        XCTAssertEqual(store.library.searches.count, 100)
    }

    // MARK: Saved Searches sheet

    private func makeManageSheet(
        chooseBackupDestination: GitX.SavedHistorySearchesSheetController.BackupDestinationChooser? = nil,
        onApply: @escaping (SavedHistorySearch) -> Void = { _ in }
    ) -> GitX.SavedHistorySearchesSheetController {
        GitX.SavedHistorySearchesSheetController(
            store: store,
            modeLabel: { $0 == .raw ? "Raw" : "Commit (pickaxe)" },
            notificationCenter: notificationCenter,
            chooseBackupDestination: chooseBackupDestination,
            onApply: onApply
        )
    }

    private func cellText(_ sheet: GitX.SavedHistorySearchesSheetController, row: Int, column: Int) -> String? {
        (sheet.tableView.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue
    }

    func testSavedSearchesSheetListsRenamesAndRemovesSearches() throws {
        _ = try store.save(name: "Ada", query: raw).get()
        _ = try store.save(name: "Needles", query: pickaxe).get()
        let sheet = makeManageSheet()

        sheet.present(for: window)
        XCTAssertIdentical(window.attachedSheet, sheet.panel)
        XCTAssertNil(NSApp.modalWindow)
        XCTAssertEqual(sheet.tableView.numberOfRows, 2)
        XCTAssertEqual(cellText(sheet, row: 0, column: 0), "Ada")
        XCTAssertEqual(cellText(sheet, row: 0, column: 1), "Raw")
        XCTAssertEqual(cellText(sheet, row: 0, column: 2), "--author='Ada Lovelace'")
        XCTAssertEqual(cellText(sheet, row: 1, column: 1), "Commit (pickaxe)")
        XCTAssertFalse(sheet.removeButton.isEnabled)
        XCTAssertFalse(sheet.applyButton.isEnabled)

        sheet.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(sheet.removeButton.isEnabled)
        XCTAssertTrue(sheet.applyButton.isEnabled)
        try attachScreenshot(of: sheet.panel, named: "PR2-Saved-Searches-Sheet")

        // A refused name is explained, and the old name comes back.
        sheet.rename(row: 0, to: " needles ")
        XCTAssertFalse(sheet.messageField.isHidden)
        XCTAssertEqual(sheet.messageField.stringValue, "A saved search named “Needles” already exists.")
        XCTAssertEqual(cellText(sheet, row: 0, column: 0), "Ada")
        sheet.rename(row: 0, to: "Ada")
        sheet.rename(row: 9, to: "Out of range")

        // Renaming re-sorts the list and keeps the renamed search selected.
        let field = try XCTUnwrap((sheet.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)?.textField)
        field.stringValue = "Zed"
        sheet.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        XCTAssertTrue(sheet.messageField.isHidden)
        XCTAssertEqual(sheet.searches.map(\.name), ["Needles", "Zed"])
        XCTAssertEqual(sheet.tableView.selectedRow, 1)

        sheet.removeSelected(nil)
        XCTAssertEqual(store.library.searches.map(\.name), ["Needles"])
        XCTAssertEqual(sheet.tableView.numberOfRows, 1)
        XCTAssertFalse(sheet.removeButton.isEnabled)
        sheet.removeSelected(nil)
        sheet.applySelected(nil)
        XCTAssertEqual(store.library.searches.count, 1)

        sheet.done(nil)
        XCTAssertNil(window.attachedSheet)
    }

    func testReturnKeepsARefusedRenameVisibleAndDoneCommitsAnAcceptedRename() throws {
        let original = try store.save(name: "Ada", query: raw).get()
        _ = try store.save(name: "Needles", query: pickaxe).get()
        let sheet = makeManageSheet()
        window.makeKeyAndOrderFront(nil)
        sheet.present(for: window)

        func edit(_ name: String) throws -> (NSTextField, NSTextView) {
            let cell = try XCTUnwrap(sheet.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
            let field = try XCTUnwrap(cell.textField)
            XCTAssertTrue(sheet.panel.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText(name, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            return (field, editor)
        }

        let (field, editor) = try edit("Needles")
        XCTAssertTrue(sheet.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertIdentical(window.attachedSheet, sheet.panel)
        XCTAssertEqual(store.library.search(id: original.id)?.name, "Ada")
        XCTAssertFalse(sheet.messageField.isHidden)
        XCTAssertTrue(sheet.messageField.stringValue.contains("Needles"))

        _ = try edit("Grace")
        sheet.done(nil)
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(store.library.search(id: original.id)?.name, "Grace")
    }

    func testDoneAndSearchActOnTheFirstClickAfterAReturnRenameRejection() throws {
        let original = try store.save(name: "Ada", query: raw).get()
        _ = try store.save(name: "Needles", query: pickaxe).get()
        for apply in [false, true] {
            var applied: [SavedHistorySearch] = []
            let sheet = makeManageSheet(onApply: { applied.append($0) })
            window.makeKeyAndOrderFront(nil)
            sheet.present(for: window)
            defer {
                if window.attachedSheet === sheet.panel {
                    window.endSheet(sheet.panel)
                    sheet.panel.orderOut(nil)
                }
            }
            sheet.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            let cell = try XCTUnwrap(sheet.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
            let field = try XCTUnwrap(cell.textField)
            XCTAssertTrue(sheet.panel.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText("Needles", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertTrue(sheet.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
            XCTAssertIdentical(window.attachedSheet, sheet.panel)
            XCTAssertTrue(sheet.messageField.stringValue.contains("Needles"))
            if !apply {
                try attachScreenshot(of: sheet.panel, named: "Saved Searches - Rename Refused After Return")
            }

            if apply {
                sheet.applySelected(nil)
            } else {
                sheet.done(nil)
            }
            XCTAssertNil(window.attachedSheet)
            XCTAssertEqual(applied.map(\.name), apply ? ["Ada"] : [])
            XCTAssertEqual(store.library.search(id: original.id)?.name, "Ada")
        }
    }

    func testDoneAndSearchHonorARenameRejectedBeforeTheButtonAction() throws {
        let original = try store.save(name: "Ada", query: raw).get()
        _ = try store.save(name: "Needles", query: pickaxe).get()
        for apply in [false, true] {
            var applied: [SavedHistorySearch] = []
            let sheet = makeManageSheet(onApply: { applied.append($0) })
            window.makeKeyAndOrderFront(nil)
            sheet.present(for: window)
            sheet.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            let cell = try XCTUnwrap(sheet.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
            let field = try XCTUnwrap(cell.textField)
            XCTAssertTrue(sheet.panel.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText("Needles", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertTrue(sheet.panel.makeFirstResponder(nil))
            XCTAssertFalse(sheet.messageField.isHidden)

            if apply {
                sheet.applySelected(nil)
            } else {
                sheet.done(nil)
            }
            XCTAssertIdentical(window.attachedSheet, sheet.panel)
            XCTAssertTrue(applied.isEmpty)
            XCTAssertEqual(store.library.search(id: original.id)?.name, "Ada")
            XCTAssertTrue(sheet.messageField.stringValue.contains("Needles"))
            if window.attachedSheet === sheet.panel {
                try attachScreenshot(of: sheet.panel, named: "Saved Searches - Refused Rename")
                if apply {
                    sheet.applySelected(nil)
                } else {
                    sheet.done(nil)
                }
            }
            XCTAssertNil(window.attachedSheet)
            if apply {
                XCTAssertEqual(applied.map(\.id), [original.id])
            }
        }
    }

    func testRemovingAfterARefusedRenameLetsDoneAndSearchActOnTheFirstClick() throws {
        let remaining = try store.save(name: "Ada", query: raw).get()
        for apply in [false, true] {
            _ = try store.save(name: "Needles", query: pickaxe).get()
            var applied: [SavedHistorySearch] = []
            let sheet = makeManageSheet(onApply: { applied.append($0) })
            sheet.present(for: window)
            defer {
                if window.attachedSheet === sheet.panel {
                    window.endSheet(sheet.panel)
                    sheet.panel.orderOut(nil)
                }
            }
            sheet.rename(row: 1, to: "Ada")
            XCTAssertFalse(sheet.messageField.isHidden)
            sheet.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            sheet.removeSelected(nil)
            XCTAssertEqual(sheet.searches.map(\.id), [remaining.id])
            XCTAssertTrue(sheet.messageField.isHidden)
            sheet.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            if apply {
                try attachScreenshot(of: sheet.panel, named: "Saved Searches - Search Ready After Removing A Refused Rename")
            }

            if apply {
                sheet.applySelected(nil)
            } else {
                sheet.done(nil)
            }
            XCTAssertNil(window.attachedSheet)
            XCTAssertEqual(applied.map(\.id), apply ? [remaining.id] : [])
        }
    }

    func testCorruptLibraryCanBeBackedUpFromItsOwnSheet() throws {
        _ = try store.save(name: "Ada", query: raw).get()
        _ = try store.save(name: "Needles", query: pickaxe).get()
        let original = Data([0xFF, 0x00, 0x7B])
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var destination: ((URL?) -> Void)?
        let sheet = makeManageSheet(chooseBackupDestination: { owner, choose in
            XCTAssertEqual(owner.title, "Saved Searches")
            destination = choose
        })
        sheet.present(for: window)
        sheet.rename(row: 0, to: "Needles")
        XCTAssertTrue(sheet.messageField.stringValue.contains("already exists"))
        defaults.set(original, forKey: "PBSavedHistorySearches")
        notificationCenter.post(name: .savedHistorySearchesDidChange, object: store)
        let button = try XCTUnwrap(button("GitX.SavedSearches.BackUpAndReset", in: sheet.panel.contentView))
        XCTAssertFalse(button.isHidden)
        try attachScreenshot(of: sheet.panel, named: "Saved Searches - Back Up and Reset")

        button.performClick(nil)
        let newer = Data(#"{"version":2,"searches":[]}"#.utf8)
        defaults.set(newer, forKey: "PBSavedHistorySearches")
        try XCTUnwrap(destination)(directory.appendingPathComponent("Changed Library.json"))
        XCTAssertEqual(defaults.data(forKey: "PBSavedHistorySearches"), newer)
        XCTAssertEqual(sheet.messageField.stringValue, GitX.SavedHistorySearchStoreIssue.libraryChanged.message)

        defaults.set(original, forKey: "PBSavedHistorySearches")
        button.performClick(nil)
        let url = directory.appendingPathComponent("Original Library.json")
        try XCTUnwrap(destination)(url)
        XCTAssertNil(defaults.data(forKey: "PBSavedHistorySearches"))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(sheet.messageField.isHidden)
        XCTAssertTrue(button.isHidden)
        sheet.done(nil)
        XCTAssertNil(window.attachedSheet)
    }

    func testCancellingNativeBackupKeepsTheCorruptLibrary() throws {
        let original = Data([0xFF])
        defaults.set(original, forKey: "PBSavedHistorySearches")
        let sheet = makeManageSheet()
        sheet.present(for: window)
        let backup = try XCTUnwrap(button("GitX.SavedSearches.BackUpAndReset", in: sheet.panel.contentView))
        backup.performClick(nil)
        let deadline = Date().addingTimeInterval(5)
        while sheet.panel.attachedSheet == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        let chooser = try XCTUnwrap(sheet.panel.attachedSheet)
        sheet.panel.endSheet(chooser, returnCode: .cancel)
        chooser.orderOut(nil)
        XCTAssertEqual(defaults.data(forKey: "PBSavedHistorySearches"), original)
        XCTAssertFalse(backup.isHidden)
    }

    func testRecoveryClearsTheLibraryIssueInOtherOpenSheets() throws {
        defaults.set(Data([0xFF]), forKey: "PBSavedHistorySearches")
        let other = NSWindow(contentRect: window.frame, styleMask: .titled, backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer {
            if let attached = other.attachedSheet {
                other.endSheet(attached, returnCode: .alertSecondButtonReturn)
                attached.orderOut(nil)
            }
            other.close()
        }
        let manage = makeManageSheet()
        manage.present(for: window)
        let prompt = makePrompt(raw)
        prompt.present(for: other) { _ in }
        type("Ada", into: prompt)
        let save = try XCTUnwrap(button("GitX.SavedSearches.Save", in: other.attachedSheet?.contentView))
        XCTAssertFalse(save.isEnabled)
        XCTAssertFalse(manage.messageField.isHidden)
        let url = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }

        let recoveringStore = GitX.SavedHistorySearchStore(
            preferences: GitX.ApplicationPreferences(userDefaults: defaults),
            notificationCenter: notificationCenter
        )
        try recoveringStore.backUpAndResetCorruptLibrary(to: url).get()
        XCTAssertTrue(save.isEnabled)
        XCTAssertTrue(prompt.messageField.isHidden)
        XCTAssertTrue(manage.messageField.isHidden)
    }

    func testRunningASavedSearchClosesTheSheetFirst() throws {
        let saved = try store.save(name: "Ada", query: raw).get()
        var applied: [SavedHistorySearch] = []
        var sheetWasOpen: [Bool] = []
        let sheet = makeManageSheet(onApply: { [self] search in
            applied.append(search)
            sheetWasOpen.append(window.attachedSheet != nil)
        })
        sheet.present(for: window)
        sheet.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        sheet.applySelected(nil)

        XCTAssertEqual(applied, [saved])
        XCTAssertEqual(sheetWasOpen, [false])
    }

    func testTheSheetFollowsChangesMadeElsewhereAndExplainsARefusedRemoval() throws {
        _ = try store.save(name: "Ada", query: raw).get()
        let sheet = makeManageSheet()
        sheet.present(for: window)
        sheet.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        _ = try store.save(name: "Beta", query: pickaxe).get()
        XCTAssertEqual(sheet.tableView.numberOfRows, 2)
        XCTAssertEqual(sheet.tableView.selectedRow, 0)

        // A newer GitX's library cannot be changed here.
        defaults.set(Data(#"{"version":2,"searches":[]}"#.utf8), forKey: "PBSavedHistorySearches")
        sheet.removeSelected(nil)
        XCTAssertEqual(
            sheet.messageField.stringValue,
            "These searches use a format this version of Half Dark can’t change."
        )
    }
}
