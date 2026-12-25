import AppKit
@testable import GitX
import os
import XCTest

@MainActor
final class CommitSignatureReaderTests: XCTestCase {
    func testCommitSignatureColumnAndDetailsShowTheSameStatus() throws {
        let history = try makeSignatureHistory(commitCount: 1)
        let historyController = history.controller
        let list = history.list
        let column = history.column
        let window = history.window
        XCTAssertNotNil(historyController.tableColumnMenu().item(withTitle: "Signature"))

        XCTAssertTrue(waitForCondition { list.numberOfRows > 0 })
        let commits = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])
        let commit = try XCTUnwrap(commits.first { !($0 is PBUncommittedChanges) })
        historyController.setDetailedView(NSMenuItem())
        historyController.selectCommit(commit.oid)

        func signatureDetails(in view: NSView) -> NSTextField? {
            if view.accessibilityIdentifier() == "GitX.History.SignatureDetails" {
                return view as? NSTextField
            }
            return view.subviews.lazy.compactMap(signatureDetails).first
        }
        XCTAssertTrue(waitForCondition { signatureDetails(in: historyController.view)?.stringValue.contains("Unsigned") == true })

        column.isHidden = false
        let arranged = try XCTUnwrap(historyController.commitController.arrangedObjects as? [PBGitCommit])
        let row = try XCTUnwrap(arranged.firstIndex { $0.sha == commit.sha })
        let columnIndex = list.column(withIdentifier: column.identifier)
        list.scrollRowToVisible(row)
        list.scrollColumnToVisible(columnIndex)
        list.layoutSubtreeIfNeeded()
        XCTAssertTrue(waitForCondition {
            let cell = list.view(atColumn: columnIndex, row: row, makeIfNecessary: true) as? NSTableCellView
            return cell?.textField?.stringValue == "Unsigned"
        })
        try attachScreenshot(of: window, named: "History-Signature-Column-And-Details")
    }

    func testIsolatedHistoryUsesNibLayoutWithoutSavingViewState() throws {
        let defaults = UserDefaults.standard
        let savedColumns = defaults.object(forKey: Self.commitViewColumnsKey) as? NSObject
        let savedDivider = defaults.object(forKey: Self.historyDividerKey) as? NSObject
        let history = try makeSignatureHistory(commitCount: 1)
        let split = try XCTUnwrap(historySplitView(containing: history.list))
        XCTAssertTrue(history.column.isHidden, "The History nib shows the Signature column by default")
        XCTAssertEqual(history.list.tableColumn(withIdentifier: .init("DateColumn"))?.isHidden, false)
        XCTAssertNil(history.list.autosaveName)
        XCTAssertFalse(history.list.autosaveTableColumns)
        XCTAssertNil(split.autosaveName)
        guard history.list.autosaveName == nil, !history.list.autosaveTableColumns, split.autosaveName == nil else { return }

        history.column.isHidden = false
        let initialHeight = split.subviews[0].frame.height
        split.setPosition(initialHeight + 30, ofDividerAt: 0)
        XCTAssertNotEqual(split.subviews[0].frame.height, initialHeight)
        history.close()
        history.window.close()
        drainMainQueue()

        XCTAssertEqual(defaults.object(forKey: Self.commitViewColumnsKey) as? NSObject, savedColumns)
        XCTAssertEqual(defaults.object(forKey: Self.historyDividerKey) as? NSObject, savedDivider)
    }

    func testOrdinaryHistoryRestoresSavedColumnLayout() throws {
        let autosaveName = "GitXTests-History-\(UUID().uuidString)"
        let columnsKey = "NSTableView Columns v3 \(autosaveName)"
        let defaults = UserDefaults.standard
        addTeardownBlock { @MainActor in
            // NSTableView writes several keys per autosave name ("Columns v3",
            // "Sort Ordering v2", "Supports v2", ...), into the app's real
            // defaults domain: remove every one that names this test's table.
            let written = defaults.dictionaryRepresentation().keys.filter { $0.hasSuffix(" " + autosaveName) }
            written.forEach(defaults.removeObject(forKey:))
            let leftovers = defaults.dictionaryRepresentation().keys.filter { $0.hasSuffix(" " + autosaveName) }
            XCTAssertEqual(leftovers, [], "Table autosave must not leave keys in the app's standard defaults")
        }

        let history = try makeSignatureHistory(commitCount: 1)
        GitX.HistoryTableInteractionCoordinator.configureColumnPersistence(
            of: history.list, defaults: defaults, autosaveName: autosaveName
        )
        XCTAssertEqual(history.list.autosaveName, autosaveName)
        XCTAssertTrue(history.list.autosaveTableColumns)
        history.column.isHidden = false
        history.column.width = 150
        let date = try XCTUnwrap(history.list.tableColumn(withIdentifier: .init("DateColumn")))
        date.isHidden = true
        history.list.moveColumn(history.list.column(withIdentifier: history.column.identifier), toColumn: 1)
        let expectedWidth = history.column.width
        XCTAssertNotNil(defaults.object(forKey: columnsKey))

        let restored = try makeSignatureHistory(commitCount: 1)
        XCTAssertTrue(restored.column.isHidden)
        XCTAssertEqual(restored.list.tableColumn(withIdentifier: date.identifier)?.isHidden, false)
        GitX.HistoryTableInteractionCoordinator.configureColumnPersistence(
            of: restored.list, defaults: defaults, autosaveName: autosaveName
        )
        XCTAssertFalse(restored.column.isHidden)
        XCTAssertEqual(restored.list.tableColumn(withIdentifier: date.identifier)?.isHidden, true)
        XCTAssertEqual(restored.list.column(withIdentifier: restored.column.identifier), 1)
        XCTAssertEqual(restored.column.width, expectedWidth, accuracy: 0.5)
    }

    func testOrdinaryHistoryRestoresSavedDividerPosition() {
        let autosaveName = "GitXTests-History-Divider-\(UUID().uuidString)"
        let framesKey = "NSSplitView Subview Frames \(autosaveName)"
        let split = NSSplitView(frame: NSRect(x: 0, y: 0, width: 500, height: 401))
        split.isVertical = false
        split.addSubview(NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 200)))
        split.addSubview(NSView(frame: NSRect(x: 0, y: 201, width: 500, height: 200)))
        defer {
            split.autosaveName = nil
            UserDefaults.standard.removeObject(forKey: framesKey)
        }

        UserDefaults.standard.set(["0, 0, 500, 130, NO", "0, 131, 500, 270, NO"], forKey: framesKey)
        HistoryTableInteractionCoordinator.configureSplitViewPersistence(
            of: split, defaults: .standard, autosaveName: autosaveName
        )

        XCTAssertEqual(split.autosaveName, autosaveName)
        XCTAssertEqual(split.subviews[0].frame.height, 130, accuracy: 0.5)
        XCTAssertEqual(split.subviews[1].frame.height, 270, accuracy: 0.5)
    }

    func testHistoryRejectsDragFromAnEmptyCommitList() throws {
        let history = try makeSignatureHistory(commitCount: 1)
        let coordinator = try XCTUnwrap(history.list.delegate as? HistoryTableInteractionCoordinator)
        let emptyCommitList = GitX.PBCommitList(frame: .zero)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        XCTAssertTrue(pasteboard.setString("existing contents", forType: .string))
        let changeCount = pasteboard.changeCount
        XCTAssertFalse(coordinator.tableView(emptyCommitList, writeRowsWith: IndexSet(integer: 0), to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "existing contents")
        XCTAssertEqual(pasteboard.changeCount, changeCount)
    }

    func testHidingSignatureColumnCancelsReadsImmediately() throws {
        let started = expectation(description: "History started its first signature batch")
        let anotherBatch = expectation(description: "History started another signature batch")
        anotherBatch.isInverted = true
        let reads = SignatureReadSpy(holdRead: 1) { call in
            (call == 1 ? started : anotherBatch).fulfill()
        }
        addTeardownBlock { reads.releaseHeldRead() }
        let history = try makeSignatureHistory(commitCount: 40, height: 760, read: reads.read)
        // On the Tree tab, Details asks for no status, so only the column's rows do.
        history.controller.setTreeView(NSMenuItem())
        XCTAssertTrue(waitForCondition { history.list.numberOfRows == 40 })

        history.column.isHidden = false
        wait(for: [started], timeout: 5)
        history.column.isHidden = true
        XCTAssertEqual(reads.heldReadCancellation, true, "Hiding the Signature column left its reads running")

        // The cancelled batch's result is dropped, so no batch follows it.
        reads.releaseHeldRead()
        wait(for: [anotherBatch], timeout: 1)
    }

    func testHidingSignatureColumnKeepsSelectedDetailsRead() throws {
        let started = expectation(description: "History started the selected commit’s signature read")
        let reads = SignatureReadSpy(holdRead: 1) { _ in started.fulfill() }
        addTeardownBlock { reads.releaseHeldRead() }
        let history = try makeSignatureHistory(commitCount: 1, read: reads.read)
        history.controller.setTreeView(NSMenuItem())
        XCTAssertTrue(waitForCondition { history.list.numberOfRows == 1 })
        let commits = try XCTUnwrap(history.controller.commitController.arrangedObjects as? [PBGitCommit])
        let commit = try XCTUnwrap(commits.first { !($0 is PBUncommittedChanges) })

        history.controller.selectCommit(commit.oid)
        history.controller.setDetailedView(NSMenuItem())
        wait(for: [started], timeout: 5)
        history.column.isHidden = false
        drainMainQueue()
        history.column.isHidden = true
        XCTAssertEqual(reads.heldReadCancellation, false, "Details still needs the selected commit’s signature")

        reads.releaseHeldRead()
        XCTAssertTrue(waitForCondition {
            history.presentation?.signatureResult(for: commit.sha)?.status == .unavailable
        })
    }

    func testHidingSignatureColumnCancelsTableReadWithCachedDetails() {
        let detailsID = String(repeating: "a", count: 40)
        let tableID = String(repeating: "b", count: 40)
        let tableStarted = expectation(description: "History started a read for the uncached table row")
        let reads = SignatureReadSpy(holdRead: 2) { call in
            if call == 2 {
                tableStarted.fulfill()
            }
        }
        defer { reads.releaseHeldRead() }
        let context = PBTaskExecutionContext(launchPath: "/usr/bin/true", arguments: [], environment: [:], workingDirectory: nil)
        let session = HistoryCommitSignatures(context: { context }, read: reads.read)

        session.select(detailsID)
        XCTAssertTrue(waitForCondition { session.result(for: detailsID) != nil })
        session.setVisible([detailsID, tableID])
        wait(for: [tableStarted], timeout: 5)

        session.setVisible([])
        XCTAssertEqual(reads.heldReadCancellation, true, "The active batch serves only the hidden table")
        XCTAssertNil(session.result(for: tableID))
        XCTAssertNotNil(session.result(for: detailsID))
    }

    func testClosedSessionAdmitsNoReads() {
        let id = String(repeating: "c", count: 40)
        var admitted = 0
        let context = PBTaskExecutionContext(launchPath: "/usr/bin/true", arguments: [], environment: [:], workingDirectory: nil)
        let session = HistoryCommitSignatures(context: {
            admitted += 1
            return context
        }, read: SignatureReadSpy().read)

        session.close()
        session.select(id)
        session.setVisible([id])
        session.refresh()
        // The session asks for a Git context in the same turn it admits a read.
        XCTAssertEqual(admitted, 0, "A closed session admitted a signature read")
        XCTAssertNil(session.result(for: id))
    }

    func testClosingHistoryStopsObservingRepositoryFilterChanges() throws {
        let history = try makeSignatureHistory(commitCount: 1)
        history.repository.currentBranchFilter = 1
        XCTAssertEqual(PBGitDefaults.branchFilter(), 1)

        history.close()
        history.repository.currentBranchFilter = 0
        XCTAssertEqual(PBGitDefaults.branchFilter(), 1, "A closed History controller must stop updating preferences")
    }

    func testClosingHistoryBeforeDetailsLoadsAdmitsNoReads() throws {
        let history = try makeSignatureHistory(commitCount: 1)
        let session = try XCTUnwrap(history.presentation).session
        let admissions = history.repository.signatureContextRequests
        // Details binds a turn after History loads, and asks for the selected commit's status.
        history.controller.setDetailedView(NSMenuItem())
        XCTAssertNil(session.detailsChanged, "Details bound in the turn History loaded")

        history.close()
        drainMainQueue()
        XCTAssertNil(session.detailsChanged, "Signature details bound to History after it closed")
        let id = String(repeating: "d", count: 40)
        session.select(id)
        session.setVisible([id])
        XCTAssertEqual(history.repository.signatureContextRequests, admissions)
        XCTAssertNil(session.result(for: id))
    }

    func testSignatureColumnLoadsRowsRevealedWithoutScrolling() throws {
        let history = try makeSignatureHistory(commitCount: 40, height: 760)
        let list = history.list
        let split = try XCTUnwrap(historySplitView(containing: list))
        XCTAssertTrue(waitForCondition { list.numberOfRows == 40 })
        let columnIndex = list.column(withIdentifier: history.column.identifier)
        func status(_ row: Int) -> String? {
            let cell = list.view(atColumn: columnIndex, row: row, makeIfNecessary: true) as? NSTableCellView
            return cell?.textField?.stringValue
        }
        func layOut() {
            history.window.contentView?.layoutSubtreeIfNeeded()
            list.layoutSubtreeIfNeeded()
        }

        split.setPosition(140, ofDividerAt: 0)
        layOut()
        history.column.isHidden = false
        layOut()
        let initial = list.rows(in: list.visibleRect)
        XCTAssertGreaterThan(initial.length, 0)
        XCTAssertTrue(waitForCondition { status(0) == "Unsigned" })

        // Dragging the divider grows the clip view without moving its bounds origin.
        split.setPosition(560, ofDividerAt: 0)
        layOut()
        let revealed = list.rows(in: list.visibleRect)
        XCTAssertEqual(revealed.location, initial.location)
        XCTAssertGreaterThan(NSMaxRange(revealed), NSMaxRange(initial) + 4)
        let row = NSMaxRange(revealed) - 1
        XCTAssertTrue(waitForCondition { status(row) == "Unsigned" }, "Row \(row) shows \(status(row) ?? "no cell")")
        try attachScreenshot(of: history.window, named: "History-Signature-Column-Rows-Revealed-By-Divider")
    }

    func testClosingHistoryDropsQueuedSignatureReadsForNewlyVisibleRows() throws {
        func queueScrollToUncachedTail(in history: SignatureHistory) throws -> String {
            let list = history.list
            let session = try XCTUnwrap(history.presentation).session
            history.controller.setTreeView(NSMenuItem())
            XCTAssertTrue(waitForCondition { list.numberOfRows == 40 })

            let commits = try XCTUnwrap(history.controller.commitController.arrangedObjects as? [PBGitCommit])
            let first = try XCTUnwrap(commits.first)
            let last = try XCTUnwrap(commits.last)
            let lastRow = commits.count - 1
            history.column.isHidden = false
            history.window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(waitForCondition { session.result(for: first.sha) != nil })
            XCTAssertFalse(NSLocationInRange(lastRow, list.rows(in: list.visibleRect)))
            XCTAssertNil(session.result(for: last.sha))

            list.scrollRowToVisible(lastRow)
            history.window.contentView?.layoutSubtreeIfNeeded()
            list.layoutSubtreeIfNeeded()
            XCTAssertTrue(NSLocationInRange(lastRow, list.rows(in: list.visibleRect)))
            return last.sha
        }

        let openHistory = try makeSignatureHistory(commitCount: 40)
        let tail = try queueScrollToUncachedTail(in: openHistory)
        let openAdmissions = openHistory.repository.signatureContextRequests
        XCTAssertTrue(waitForCondition { openHistory.presentation?.signatureResult(for: tail) != nil })
        XCTAssertGreaterThan(openHistory.repository.signatureContextRequests, openAdmissions)
        openHistory.close()

        let closingHistory = try makeSignatureHistory(commitCount: 40)
        let closingTail = try queueScrollToUncachedTail(in: closingHistory)
        let session = try XCTUnwrap(closingHistory.presentation).session
        let beforeClose = closingHistory.repository.signatureContextRequests
        closingHistory.close()
        drainMainQueue()
        XCTAssertEqual(closingHistory.repository.signatureContextRequests, beforeClose, "The queued viewport request started a read")

        // The session still rejects demand when the window has already detached its table.
        session.setVisible([closingTail])
        XCTAssertEqual(closingHistory.repository.signatureContextRequests, beforeClose, "The closed session admitted a later read")
    }

    func testUnsignedCommitWithOlderGitInvocation() throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try GitXTestGitFixture.run(["init", "-q"], in: directory)
        try GitXTestGitFixture.run(["commit", "--allow-empty", "-qm", "Unsigned"], in: directory)
        let id = try objectID(["rev-parse", "HEAD"], in: directory)

        let git = try makeOlderGitFixture(in: directory)
        let reader = makeReader(git: git, in: directory)
        XCTAssertEqual(reader.read([id], cancelled: { false })[id]?.status, .unsigned)
    }

    func testMissingPromisedObjectKeepsOtherResultsAndBlocksTransport() throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let remote = directory.appendingPathComponent("remote")
        try GitXTestGitFixture.run(["init", "-q", remote.path], in: directory)
        try GitXTestGitFixture.run(["config", "uploadpack.allowFilter", "true"], in: remote)
        try GitXTestGitFixture.run(["commit", "--allow-empty", "-qm", "Promised parent"], in: remote)
        let missing = try objectID(["rev-parse", "HEAD"], in: remote)
        try GitXTestGitFixture.run(["branch", "advertised", missing], in: remote)
        try GitXTestGitFixture.run(["commit", "--allow-empty", "-qm", "Promisor child"], in: remote)
        let child = try objectID(["rev-parse", "HEAD"], in: remote)

        func makePartialRepository(_ name: String) throws -> URL {
            let local = directory.appendingPathComponent(name)
            try GitXTestGitFixture.run(["init", "-q", local.path], in: directory)
            try GitXTestGitFixture.run(["commit", "--allow-empty", "-qm", "Local commit"], in: local)
            try GitXTestGitFixture.run(["config", "remote.origin.url", remote.path], in: local)
            try GitXTestGitFixture.run(["config", "remote.origin.promisor", "true"], in: local)
            try GitXTestGitFixture.run(["config", "protocol.file.allow", "always"], in: local)
            let pack = local.appendingPathComponent(".git/objects/pack/pack")
            // Packing the child without revision traversal leaves its parent promised but absent.
            let suffix = try objectID(["pack-objects", pack.path], in: remote, input: Data((child + "\n").utf8))
            XCTAssertTrue(FileManager.default.createFile(atPath: "\(pack.path)-\(suffix).promisor", contents: Data()))
            return local
        }

        func localObjects(in repository: URL) throws -> [Substring] {
            try objectID(["cat-file", "--batch-all-objects", "--batch-check=%(objectname)"], in: repository)
                .split(separator: "\n")
        }

        let control = try makePartialRepository("control")
        XCTAssertFalse(try localObjects(in: control).contains(Substring(missing)))
        XCTAssertEqual(try objectID(["cat-file", "-t", missing], in: control), "commit")
        XCTAssertTrue(try localObjects(in: control).contains(Substring(missing)))

        let local = try makePartialRepository("local")
        let present = try objectID(["rev-parse", "HEAD"], in: local)
        try GitXTestGitFixture.run(["commit", "--allow-empty", "-qm", "Another local commit"], in: local)
        let another = try objectID(["rev-parse", "HEAD"], in: local)
        let git = try makeOlderGitFixture(in: directory, abortingContentBatch: true)
        var environment = GitXTestGitEnvironment.isolated()
        environment["GIT_ALLOW_PROTOCOL"] = "file"
        XCTAssertFalse(try localObjects(in: local).contains(Substring(missing)))
        let results = makeReader(git: git, in: local, environment: environment)
            .read([missing, present, another], cancelled: { false })
        XCTAssertEqual(results[missing]?.status, .unavailable)
        XCTAssertEqual(results[present]?.status, .unsigned)
        XCTAssertEqual(results[another]?.status, .unsigned)
        XCTAssertFalse(try localObjects(in: local).contains(Substring(missing)))
    }

    func testStructuredStatusesAndTrustAreIndependentOfLocalizedGitOutput() throws {
        let id = String(repeating: "b", count: 40)
        let config = try XCTUnwrap(CommitSignatureConfiguration(gitOutput: Data(
            "global\0gpg.mintrustlevel\nfully\0local\0gpg.mintrustlevel\nundefined\0".utf8
        )))
        func parse(_ code: String, trust: String = "fully", sha: String? = nil) -> CommitSignatureResult? {
            let record = [sha ?? id, code, "Key\nOwner", "SHA256:fingerprint", "key-id", trust, ""].joined(separator: "\0")
            return CommitSignatureReader.parseVerification(Data(record.utf8), id: id, configuration: config)
        }
        for (raw, status): (String, CommitSignatureStatus) in [
            ("G", .verified), ("U", .untrusted), ("B", .invalid), ("X", .expired),
            ("Y", .expiredKey), ("R", .revokedKey), ("E", .unavailable), ("N", .unavailable),
        ] {
            XCTAssertEqual(parse(raw)?.status, status)
        }
        XCTAssertEqual(parse("G", trust: "marginal")?.status, .untrusted)
        XCTAssertEqual(parse("G")?.signer, "Key Owner")
        XCTAssertEqual(parse("G")?.key, "SHA256:fingerprint")
        XCTAssertNil(parse("G", sha: String(repeating: "a", count: 40)))
        XCTAssertNil(parse("?"))
        XCTAssertNil(CommitSignatureReader.parseVerification(Data("truncated".utf8), id: id, configuration: config))
        XCTAssertNil(CommitSignatureConfiguration(gitOutput: Data("global\0broken\0".utf8)))
        XCTAssertFalse(CommitSignatureReader.isObjectID(String(repeating: "０", count: 40)))
        XCTAssertTrue(CommitSignatureReader.isObjectID(String(repeating: "0", count: 64)))
    }

    func testHidingColumnAndReplacingSelectionDiscardsLateResult() {
        let visibleID = String(repeating: "a", count: 40)
        let selectedID = String(repeating: "b", count: 40)
        let started = expectation(description: "The visible commit read started")
        let completed = expectation(description: "The selected commit result arrived")
        let releaseVisibleRead = DispatchSemaphore(value: 0)
        let context = PBTaskExecutionContext(launchPath: "/usr/bin/true", arguments: [], environment: [:], workingDirectory: nil)
        let session = HistoryCommitSignatures(context: { context }, read: { _, ids, _ in
            if ids == [visibleID] {
                started.fulfill()
                _ = releaseVisibleRead.wait(timeout: .now() + 10)
                return [visibleID: CommitSignatureResult(status: .verified)]
            }
            return [selectedID: CommitSignatureResult(status: .unsigned)]
        })
        session.detailsChanged = { [weak session] in
            if session?.result(for: selectedID)?.status == .unsigned {
                completed.fulfill()
            }
        }

        session.setVisible([visibleID])
        wait(for: [started], timeout: 5)
        session.setVisible([])
        session.select(selectedID)
        releaseVisibleRead.signal()
        wait(for: [completed], timeout: 5)
        XCTAssertNil(session.result(for: visibleID))
        XCTAssertEqual(session.result(for: selectedID)?.status, .unsigned)

        session.detailsChanged = nil
        session.refresh()
        XCTAssertNil(session.result(for: selectedID))
        session.close()
        XCTAssertNil(session.result(for: selectedID))
    }

    func testSSHUsesOnlyUserTrustAndRejectsTamperedCommit() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("Signatures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = GitXTestGitEnvironment.isolated()
        @discardableResult
        func git(_ arguments: [String], input: Data? = nil) throws -> String {
            try GitXTestGitFixture.run(arguments, in: directory, inheritedEnvironment: environment, standardInput: input)
                .standardOutput.trimmingCharacters(in: .newlines)
        }

        try git(["init", "-q"])
        try git(["commit", "--allow-empty", "-qm", "Unsigned"])

        let unsigned = try git(["rev-parse", "HEAD"])
        let key = directory.appendingPathComponent("signing-key")
        let keygen = PBTask(launchPath: "/usr/bin/ssh-keygen", arguments: ["-q", "-t", "ed25519", "-N", "", "-f", key.path],
                            inDirectory: directory.path)
        try keygen.launch()
        try git(["-c", "gpg.format=ssh", "-c", "user.signingkey=\(key.path)", "commit", "-S", "--allow-empty", "-qm", "Signed"])
        let signed = try git(["rev-parse", "HEAD"])
        let original = try git(["cat-file", "commit", signed])
        let altered = original.replacingOccurrences(of: "\n\nSigned", with: "\n\nTampered") + "\n"
        XCTAssertNotEqual(original + "\n", altered)
        let tampered = try git(["hash-object", "-t", "commit", "-w", "--stdin"], input: Data(altered.utf8))

        let allowed = directory.appendingPathComponent("allowed")
        let systemConfig = directory.appendingPathComponent("global")
        let publicKey = try String(contentsOf: key.appendingPathExtension("pub"), encoding: .utf8)
        try "gitx-tests@example.invalid \(publicKey)".write(to: allowed, atomically: true, encoding: .utf8)
        try "[gpg \"ssh\"]\n    allowedSignersFile = \(allowed.path)\n".write(to: systemConfig, atomically: true, encoding: .utf8)
        try git(["config", "gpg.ssh.allowedSignersFile", allowed.path])
        try git(["config", "gpg.ssh.program", "/usr/bin/false"])

        func reader(global: String) -> CommitSignatureReader {
            var overridden = environment
            overridden["GIT_CONFIG_GLOBAL"] = global
            return CommitSignatureReader(context: PBTaskExecutionContext(
                launchPath: "/usr/bin/git", arguments: [], environment: overridden, workingDirectory: directory.path
            ))
        }
        let missing = String(repeating: "f", count: 40)
        let trusted = reader(global: systemConfig.path).read([unsigned, signed, tampered, missing], cancelled: { false })
        XCTAssertEqual(trusted[unsigned]?.status, .unsigned)
        XCTAssertEqual(trusted[signed]?.status, .verified)
        XCTAssertEqual(trusted[signed]?.signer, "gitx-tests@example.invalid")
        XCTAssertTrue(trusted[signed]?.key?.hasPrefix("SHA256:") == true)
        XCTAssertEqual(trusted[tampered]?.status, .invalid)
        XCTAssertEqual(trusted[missing]?.status, .unavailable)

        let legacyGit = try makeOlderGitFixture(in: directory)
        var legacyEnvironment = environment
        legacyEnvironment["GIT_CONFIG_GLOBAL"] = systemConfig.path
        let legacy = makeReader(git: legacyGit, in: directory, environment: legacyEnvironment)
        let legacyResults = legacy.read([signed, tampered], cancelled: { false })
        XCTAssertEqual(legacyResults[signed], trusted[signed])
        XCTAssertEqual(legacyResults[tampered]?.status, .invalid)

        let repoOnly = reader(global: "/dev/null").read([signed], cancelled: { false })
        XCTAssertEqual(repoOnly[signed]?.status, .unavailable)
        XCTAssertEqual(repoOnly[signed]?.missingSSHTrust, true)

        try "".write(to: allowed, atomically: true, encoding: .utf8)
        let untrusted = reader(global: systemConfig.path).read([signed], cancelled: { false })
        XCTAssertEqual(untrusted[signed]?.status, .untrusted)
        XCTAssertTrue(reader(global: systemConfig.path).read([signed], cancelled: { true }).isEmpty)
    }

    private final nonisolated class SignatureRepository: PBGitRepository {
        private let emptyArgumentTasks = OSAllocatedUnfairLock(initialState: 0)

        var signatureContextRequests: Int {
            emptyArgumentTasks.withLock { $0 }
        }

        override func task(withArguments arguments: [Any]?) -> PBTask {
            // History gets a task template without a Git subcommand when admitting a signature read.
            if arguments?.isEmpty == true {
                emptyArgumentTasks.withLock { $0 += 1 }
            }
            let task = super.task(withArguments: arguments)
            GitXTestGitFixture.prepare(task)
            return task
        }
    }

    @MainActor
    private final class SignatureHistory {
        let repository: SignatureRepository
        let controller: PBGitHistoryController
        let window: NSWindow
        let list: NSTableView
        let column: NSTableColumn
        private(set) var isClosed = false

        init(
            repository: SignatureRepository, controller: PBGitHistoryController, window: NSWindow, list: NSTableView, column: NSTableColumn
        ) {
            self.repository = repository
            self.controller = controller
            self.window = window
            self.list = list
            self.column = column
        }

        /// History's signature presentation, which owns the session its reads go through.
        var presentation: HistorySignatureColumn? {
            (list.delegate as? HistoryTableInteractionCoordinator)?.signaturePresentation
        }

        /// Closes History the way its window does. Teardown then skips its own close.
        func close() {
            isClosed = true
            controller.closeView()
        }
    }

    /// Stands in for History's signature reader and can hold a read until released.
    private final class SignatureReadSpy: Sendable {
        private let calls = OSAllocatedUnfairLock(initialState: 0)
        // The held read answers each question about its cancellation until released.
        private let heldReadReleased = OSAllocatedUnfairLock(initialState: false)
        private let heldReadWasCancelled = OSAllocatedUnfairLock(initialState: false)
        private let heldReadAsked = DispatchSemaphore(value: 0)
        private let heldReadAnswered = DispatchSemaphore(value: 0)
        private let holdRead: Int?
        private let started: @Sendable (Int) -> Void

        init(holdRead: Int? = nil, started: @escaping @Sendable (Int) -> Void = { _ in }) {
            self.holdRead = holdRead
            self.started = started
        }

        /// Whether History has cancelled the read the spy is holding. The held read
        /// answers on its own thread while the caller waits, so no main-queue work runs.
        var heldReadCancellation: Bool? {
            heldReadAsked.signal()
            guard heldReadAnswered.wait(timeout: .now() + 5) == .success else { return nil }
            return heldReadWasCancelled.withLock { $0 }
        }

        func releaseHeldRead() {
            heldReadReleased.withLock { $0 = true }
            heldReadAsked.signal()
        }

        var read: HistoryCommitSignatures.Read {
            { [self] _, ids, cancelled in
                let call = calls.withLock { count in
                    count += 1
                    return count
                }
                let holds = holdRead == call
                started(call)
                while holds, heldReadAsked.wait(timeout: .now() + 10) == .success, !heldReadReleased.withLock({ $0 }) {
                    let wasCancelled = cancelled()
                    heldReadWasCancelled.withLock { $0 = wasCancelled }
                    heldReadAnswered.signal()
                }
                return Dictionary(uniqueKeysWithValues: ids.map { ($0, CommitSignatureResult(status: .unavailable)) })
            }
        }
    }

    private static let commitViewColumnsKey = "NSTableView Columns v3 CommitView"
    private static let historyDividerKey = "NSSplitView Subview Frames History"

    /// Opens History with a temporary preferences suite. A given `read` replaces
    /// History's signature reader before any status is requested.
    private func makeSignatureHistory(
        commitCount: Int, height: CGFloat = 560, read: HistoryCommitSignatures.Read? = nil
    ) throws -> SignatureHistory {
        let suite = "gitx.uitest.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let original = GitX.ApplicationComposition.shared
        GitX.ApplicationComposition.setSharedComposition(GitX.ApplicationComposition(
            userDefaults: preferences, automaticallyStartsForgeServices: false
        ))
        addTeardownBlock { @MainActor in
            GitX.ApplicationComposition.setSharedComposition(original)
            preferences.removePersistentDomain(forName: suite)
        }

        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("SignatureHistory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try GitXTestGitFixture.run(["init", "-qb", "main"], in: directory)
        for index in 1 ... commitCount {
            try GitXTestGitFixture.run(["commit", "--allow-empty", "-qm", "Unsigned fixture \(index)"], in: directory)
        }
        let repository = try XCTUnwrap(SignatureRepository(url: directory))
        addTeardownBlock { @MainActor in repository.revisionList?.cleanup() }
        repository.readCurrentBranch()
        let controller = try XCTUnwrap(PBGitHistoryController(repository: repository, superController: nil))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: height),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        let list = controller.commitList
        let column = try XCTUnwrap(list.tableColumn(withIdentifier: .init("SignatureColumn")))
        let history = SignatureHistory(repository: repository, controller: controller, window: window, list: list, column: column)
        addTeardownBlock { @MainActor in
            if !history.isClosed {
                history.close()
            }
            window.close()
        }
        if let read {
            // History queues its first status requests for a later turn.
            try XCTUnwrap(history.presentation).session.read = read
        }
        return history
    }

    private func historySplitView(containing view: NSView) -> NSSplitView? {
        var ancestor = view.superview
        while let current = ancestor {
            if let split = current as? NSSplitView {
                return split
            }
            ancestor = current.superview
        }
        return nil
    }

    private func makeFixtureDirectory() throws -> URL {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("SignatureRead-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeOlderGitFixture(in directory: URL, abortingContentBatch: Bool = false) throws -> URL {
        let git = directory.appendingPathComponent("legacy-git")
        let abort = abortingContentBatch ? """
            if [ "$argument" = "--batch" ]; then
                IFS= read -r first || exit 1
                if IFS= read -r second; then exit 1; fi
                printf '%s\\n' "$first" | /usr/bin/git "$@"
                exit $?
            fi
        """ : ""
        let script = """
        #!/bin/sh
        unset GIT_NO_LAZY_FETCH
        for argument do
            if [ "$argument" = "--no-lazy-fetch" ]; then
                exit 129
            fi
        \(abort)
        done
        exec /usr/bin/git "$@"
        """
        try script.write(to: git, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
        return git
    }

    private func makeReader(
        git: URL, in repository: URL, environment: [String: String] = GitXTestGitEnvironment.isolated()
    ) -> CommitSignatureReader {
        CommitSignatureReader(context: PBTaskExecutionContext(
            launchPath: git.path, arguments: [], environment: environment, workingDirectory: repository.path
        ))
    }

    private func objectID(_ arguments: [String], in repository: URL, input: Data? = nil) throws -> String {
        try GitXTestGitFixture.run(arguments, in: repository, standardInput: input)
            .standardOutput.trimmingCharacters(in: .newlines)
    }

    /// Runs every block already queued on the main queue, in order.
    private func drainMainQueue() {
        let drained = expectation(description: "The main queue ran the blocks queued before this one")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)
    }

    private func waitForCondition(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() {
                return true
            }
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        } while Date() < deadline
        return condition()
    }
}
