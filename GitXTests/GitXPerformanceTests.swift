import AppKit
import ForgeKit
@testable import class GitX.HistoryForgeOverlayCoordinator
@testable import class GitX.PBCommitList
@testable import class GitX.RepositoryForgeOverlayLoader
@testable import class GitX.RepositoryForgeOverlaySession
@testable import class GitX.RepositoryReflogService
import GitXCore
import Synchronization
import XCTest

/// Scheduled microbenchmarks for deterministic parsing and presentation policy.
/// Keep fixture creation outside each measured block and keep this class out of
/// correctness and sanitizer plans.
@MainActor
final class GitXPerformanceTests: XCTestCase {
    func testReflogPreviewWithLargeUnchangedWorktree() throws {
        let fixture = try ReflogGitFixture()
        defer { fixture.remove() }
        try Data(repeating: 0x61, count: 32 * 1024 * 1024).write(to: fixture.url.appendingPathComponent("unchanged.bin"))
        let extraPayload = Data(repeating: 0x62, count: 128 * 1024)
        for index in 0 ..< 100 {
            try extraPayload.write(to: fixture.url.appendingPathComponent("unchanged-\(index).bin"))
        }
        let unchangedBytes = 32 * 1024 * 1024 + 100 * extraPayload.count
        try fixture.git(["add", "."])
        try fixture.git(["commit", "-m", "large unchanged worktree"])
        let target = try fixture.git(["rev-parse", "HEAD"])
        try fixture.write("tracked.txt", "small affected path\n")
        let repository = try GitXTestGitRepository(url: fixture.url)
        let reads = Mutex<[String: Int]>([:])
        let service = try GitX.RepositoryReflogService(repository: repository, contentRead: { path, bytes in
            reads.withLock { $0[path, default: 0] += bytes }
        })
        var measurements: [[String: Any]] = []
        for mode in ReflogResetMode.allCases {
            for sample in 0 ..< 5 {
                reads.withLock { $0.removeAll() }
                let started = ProcessInfo.processInfo.systemUptime
                let preview = try service.preview(target: target, mode: mode)
                let duration = ProcessInfo.processInfo.systemUptime - started
                XCTAssertEqual(preview.affectedPaths, ["tracked.txt"])
                let captured = reads.withLock { $0 }
                XCTAssertEqual(captured, mode == .hard ? ["tracked.txt": "small affected path\n".utf8.count] : [:])
                measurements.append(["mode": mode.rawValue, "sample": sample, "seconds": duration, "unchangedBytes": unchangedBytes,
                                     "unchangedFiles": 101, "fingerprintContentFilesRead": captured.count, "fingerprintContentBytesRead": captured.values.reduce(0, +),
                                     "measurementScope": "Application fingerprint capture; existing Git subprocess I/O is not instrumented"])
            }
        }
        let data = try JSONSerialization.data(withJSONObject: measurements, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Reflog preview with a large unchanged worktree"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("REFLOG_PREVIEW_MEASUREMENTS \(String(decoding: data, as: UTF8.self))")
    }

    private final class RebindingHistory: PBGitHistoryController {
        let arranged = NSArrayController()
        override var commitController: NSArrayController {
            arranged
        }

        override func loadView() {
            view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        }
    }

    private final class RebindingCommit: PBGitCommit {
        var sequence = 0
        var identifier = ""
        override var sha: String {
            identifier
        }

        override var hash: Int {
            sequence
        }
    }

    private final class RebindingTable: GitX.PBCommitList {
        var reloads = 0
        override func rows(in _: NSRect) -> NSRange {
            NSRange(location: 0, length: 40)
        }

        override func reloadData(forRowIndexes _: IndexSet, columnIndexes _: IndexSet) {
            reloads += 1
        }
    }

    /// Synthetic arranged models, fixed viewport and applied overlays; drawing is excluded.
    func testHistoryForgeResetAndRebindScaling() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("forge-rebinding-perf-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try gitOutput(["init", "--quiet", "--initial-branch=main"], in: root)
        _ = try gitOutput(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--quiet", "--allow-empty", "-m", "fixture"], in: root)
        let repository = try XCTUnwrap(PBGitRepository(url: root))
        let git = try XCTUnwrap(repository.gtRepo)
        let object = try XCTUnwrap(try git.lookUpObject(byRevParse: "HEAD") as? GTCommit)
        let history = try XCTUnwrap(RebindingHistory(repository: repository, superController: nil))
        defer { history.closeView() }
        let identity = try ForgeRepositoryIdentity(forge: ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com")), owner: "fixture", name: "rebinding")
        var measurements: [[String: Any]] = []
        for count in [1000, 10000, 300_000] {
            let commits = (0 ..< count).map { index in
                let commit = RebindingCommit(repository: repository, andCommit: object)
                commit.sequence = index
                commit.identifier = String(format: "%040x", index + 1)
                return commit
            }
            history.arranged.content = commits
            for visible in [false, true] {
                for applied in [0, 32] {
                    for sample in 0 ..< 5 {
                        let table = RebindingTable(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
                        for identifier in ["ForgeCheckRollupColumn", "ForgePullRequestBadgeColumn"] {
                            let column = NSTableColumn(identifier: .init(identifier))
                            column.isHidden = !visible
                            table.addTableColumn(column)
                        }
                        let session = GitX.RepositoryForgeOverlaySession(repository: identity, loader: GitX.RepositoryForgeOverlayLoader(bootstrap: .unsupported(identity), now: Date.init))
                        for commit in commits.prefix(applied) {
                            try session.requestHistoryOverlay(ForgeCommitID(commit.sha))
                        }
                        let coordinator = try XCTUnwrap(GitX.HistoryForgeOverlayCoordinator(owner: history, commitList: table, session: session, factsInspectorInitiallyExpanded: false, factsInspectorVisibilityDidChange: { _ in }))
                        var observed = Set<ForgeCommitID>()
                        let observation = session.observeHistory { commit, _ in observed.insert(commit) }
                        let actualApplied = observed.count
                        session.removeObserver(observation)
                        XCTAssertEqual(actualApplied, visible ? 40 : applied, "Visible demand is part of the applied population")
                        table.reloads = 0
                        let reset = elapsed { coordinator.bind(to: nil) }
                        let resetReloads = table.reloads
                        XCTAssertEqual(resetReloads, visible && actualApplied > 0 ? 1 : 0)
                        let replacement = GitX.RepositoryForgeOverlaySession(repository: identity, loader: GitX.RepositoryForgeOverlayLoader(bootstrap: .unsupported(identity), now: Date.init))
                        let attach = elapsed { coordinator.bind(to: replacement) }
                        // Re-establish the old session and seed the replacement outside timing.
                        coordinator.bind(to: session)
                        for commit in commits.prefix(applied) {
                            try replacement.requestHistoryOverlay(ForgeCommitID(commit.sha))
                        }
                        let complete = elapsed { coordinator.bind(to: replacement) }
                        measurements.append(["count": count, "seeded": applied, "applied": actualApplied, "visible": visible, "viewport": 40, "sample": sample, "resetSeconds": reset, "attachmentSeconds": attach, "completeRebindSeconds": complete, "resetReloads": resetReloads])
                        coordinator.invalidate()
                        session.invalidate()
                        replacement.invalidate()
                    }
                }
            }
        }
        let data = try JSONSerialization.data(withJSONObject: measurements, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "History Forge reset and rebind scaling"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("FORGE_REBINDING_MEASUREMENTS \(String(decoding: data, as: UTF8.self))")
    }

    func testNativeLogIndexActiveAndFinalizedScaling() throws {
        for count in [1, 33, 128] {
            for finalized in [false, true] {
                for churn in [false, true] {
                    let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("native-scaling-\(UUID())")
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: root) }
                    var files: [URL] = []
                    for number in 0 ..< count {
                        let file = root.appendingPathComponent("GitX-\(getpid())-\(number).stderr.log")
                        try Data([UInt8(number)]).write(to: file)
                        files.append(file)
                        if finalized {
                            _ = try GitXTestProgressRecords.write([
                                "schemaVersion": 1, "event": "capture", "state": "captured", "filename": file.lastPathComponent,
                                "pid": getpid(), "invocationID": "scaling", "verificationSession": "scaling",
                            ], prefix: "capture", directory: root.path)
                        }
                    }
                    let invalidate: (@Sendable () -> Bool)? = churn ? { @Sendable in true } : nil
                    let index = try XCTUnwrap(GitXManagedTestObserver.LogIndex(
                        directory: root.path, invocationID: "scaling", verificationSession: "scaling", progressDirectory: nil,
                        invalidateSnapshot: invalidate
                    ))
                    defer { index.close() }
                    XCTAssertEqual(index.snapshot().count, count)
                    let before = index.inspectionCount
                    var seen = 0
                    var samples: [TimeInterval] = []
                    // Fixture creation and the first inspection stay outside timing.
                    for _ in 0 ..< 5 {
                        samples.append(elapsed { seen += index.caseSnapshot().candidates.count })
                    }
                    XCTAssertEqual(seen, 5 * count)
                    let inspections = index.inspectionCount - before
                    XCTAssertEqual(inspections, finalized ? 0 : 5 * count)
                    attachMeasurements("Native index count=\(count) finalized=\(finalized) churn=\(churn) inspections=\(inspections)", samples: samples)
                    if !finalized {
                        let first = try XCTUnwrap(files.first)
                        let writer = try FileHandle(forWritingTo: first)
                        defer { try? writer.close() }
                        try writer.seekToEnd()
                        try writer.write(contentsOf: Data([255, 0]))
                        XCTAssertEqual(index.snapshot().first { $0.file == first }?.end, 3, "Every active log stays fresh, including beyond retry batch eight")
                    }
                }
            }
        }
    }

    func testWorktreeEligibilityCanonicalResolutionCost() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("eligibility-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let records = (0 ..< 64).map { GitWorktree(path: root.appendingPathComponent("checkout-\($0)").path) }
        let target = try XCTUnwrap(records.last).path
        var repeated: [TimeInterval] = []
        var once: [TimeInterval] = []
        var accepted = 0
        for _ in 0 ..< 5 {
            repeated.append(elapsed {
                for _ in 0 ..< 100 {
                    if records.first(where: { WorktreePaths.identity($0.path) == WorktreePaths.identity(target) }) != nil {
                        accepted += 1
                    }
                }
            })
            once.append(elapsed {
                for _ in 0 ..< 100 {
                    if WorktreeEligibility.allows(.lock(path: target, reason: ""), records: records, supported: true) {
                        accepted += 1
                    }
                }
            })
        }
        XCTAssertEqual(accepted, 1000)
        attachMeasurements("Eligibility: repeated target resolution (64 rows, 100 requests)", samples: repeated)
        attachMeasurements("Eligibility: one target resolution (64 rows, 100 requests)", samples: once)
    }

    func testFullWorktreeOwnershipScanCost() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("ownership-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try gitOutput(["init", "--quiet", "--initial-branch=main"], in: root)
        _ = try gitOutput(["commit", "--allow-empty", "--quiet", "-m", "Ownership benchmark"], in: root)
        for number in 0 ..< 16 {
            _ = try gitOutput(["worktree", "add", "--quiet", "-b", "topic-\(number)", root.appendingPathComponent("linked-\(number)").path], in: root)
        }
        let common = root.appendingPathComponent(".git").path
        let records = try WorktreeParser.parse(Data(gitOutput(["worktree", "list", "--porcelain", "-z"], in: root).utf8))
        XCTAssertEqual(records.count, 17)
        var samples: [TimeInterval] = []
        for _ in 0 ..< 5 {
            try samples.append(elapsedThrowing {
                _ = try WorktreeLinkInspector.captureRepairOwnershipSeeds(records: records, commonDirectory: common)
            })
        }
        attachMeasurements("Full ownership safety scan (16 linked registrations)", samples: samples)
    }

    private final class SidebarBenchmarkSource: NSObject, NSOutlineViewDataSource {
        let groups = (0 ..< 6).map { PBSourceViewItem.groupItem(withTitle: "Group \($0)") }
        override init() {
            super.init()
            for group in groups {
                for number in 0 ..< 400 {
                    group.addChild(PBSourceViewItem.groupItem(withTitle: "Row \(number)"))
                }
            }
        }

        func outlineView(_: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            (item as? PBSourceViewItem)?.sortedChildren.count ?? groups.count
        }

        func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? PBSourceViewItem)?.sortedChildren.isEmpty == false
        }

        func outlineView(_: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            (item as? PBSourceViewItem)?.sortedChildren[index] ?? groups[index]
        }
    }

    func testWorktreeHeaderOnlyOutlineUpdateCost() throws {
        let source = SidebarBenchmarkSource()
        let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
        outline.addTableColumn(NSTableColumn(identifier: .init("Sidebar")))
        outline.dataSource = source
        outline.reloadData()
        source.groups.forEach { outline.expandItem($0) }
        let header = try XCTUnwrap(source.groups.first)
        let rowCount = outline.numberOfRows
        var full: [TimeInterval] = []
        var headerOnly: [TimeInterval] = []
        for _ in 0 ..< 5 {
            full.append(elapsed { for _ in 0 ..< 100 {
                outline.reloadData()
            } })
            headerOnly.append(elapsed { for _ in 0 ..< 100 {
                outline.reloadItem(header, reloadChildren: false)
            } })
        }
        XCTAssertEqual(outline.numberOfRows, rowCount)
        XCTAssertTrue(outline.item(atRow: 0) as? PBSourceViewItem === header)
        attachMeasurements("Sidebar outline: all rows (2400 children, 100 updates)", samples: full)
        attachMeasurements("Sidebar outline: one header (2400 children, 100 updates)", samples: headerOnly)
    }

    private struct DiffFixture {
        let fileCount: Int
        let byteCount: Int
        let sections: [[String: Any]]
        let marker: String
    }

    private func elapsed(_ work: () -> Void) -> TimeInterval {
        let start = ProcessInfo.processInfo.systemUptime
        work()
        return ProcessInfo.processInfo.systemUptime - start
    }

    #if DEBUG || GITX_PERFORMANCE_TEST_SUPPORT
        func testSelectionIdentityConstructionCost() {
            struct LegacyEntry: Equatable {
                let staged: Bool
                let rawPath: Data
            }
            let requests = (0 ..< 64).map { number in
                let bytes = Data(("path-\(number)-" + String(repeating: "x", count: 4096)).utf8)
                return PBStagingDiffRequest(file: PBChangedFile(path: "diagnostic-\(number)", rawPath: bytes), staged: number % 2 == 0)
            }
            /// Retain the previous copying strategy only as a diagnostic
            /// benchmark reference. Correctness tests have no timing threshold.
            func legacyIdentity() -> [LegacyEntry] {
                requests.map { LegacyEntry(staged: $0.staged, rawPath: $0.file.rawPath.withUnsafeBytes { Data($0) }) }
            }
            var legacy: [TimeInterval] = []
            var current: [TimeInterval] = []
            var identitiesEqual = true
            for _ in 0 ..< 5 {
                legacy.append(elapsed {
                    for _ in 0 ..< 1000 {
                        let first = legacyIdentity()
                        let second = legacyIdentity()
                        identitiesEqual = identitiesEqual && first == second
                    }
                })
                current.append(elapsed {
                    for _ in 0 ..< 1000 {
                        identitiesEqual = identitiesEqual && PBStagingDiffRevalidationTestHarness.selectionIdentity(requests, equals: requests)
                    }
                })
            }
            XCTAssertTrue(identitiesEqual)
            attachMeasurements("Selection identity: previous copying (64 paths, 1000 comparisons)", samples: legacy)
            attachMeasurements("Selection identity: immutable values (64 paths, 1000 comparisons)", samples: current)
        }
    #endif

    private func elapsedThrowing(_ work: () throws -> Void) rethrows -> TimeInterval {
        let start = ProcessInfo.processInfo.systemUptime
        try work()
        return ProcessInfo.processInfo.systemUptime - start
    }

    private func elapsedAsync(_ work: () async throws -> Void) async rethrows -> TimeInterval {
        let start = ProcessInfo.processInfo.systemUptime
        try await work()
        return ProcessInfo.processInfo.systemUptime - start
    }

    private func percentile95(_ samples: [TimeInterval]) -> TimeInterval {
        let sorted = samples.sorted()
        let index = min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)
        return sorted[max(0, index)]
    }

    func testPushCaptureSealingAndDeferredReportCost() throws {
        let payload = Data(String(repeating: "remote: diagnostic output https://example.invalid/repo\n", count: 40000).utf8)
        let destination = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        var sealing: [TimeInterval] = []
        var exporting: [TimeInterval] = []
        for _ in 0 ..< 5 {
            let capture = PBTaskDiagnosticCapture()
            capture.appendStandardError(payload)
            capture.finishStandardOutput(reachedEOF: true)
            capture.finishStandardError(reachedEOF: true)
            var artifact: PBTaskDiagnosticArtifact?
            sealing.append(elapsed { artifact = capture.seal() })
            let result = try XCTUnwrap(artifact)
            defer { result.discard() }
            XCTAssertTrue(result.captureComplete)
            try exporting.append(elapsedThrowing { try result.writeRedactedReport(to: destination) })
            XCTAssertGreaterThan(try Data(contentsOf: destination).count, payload.count)
        }
        attachMeasurements("Push capture sealing (2.16 MB stderr)", samples: sealing)
        attachMeasurements("Push capture export (2.16 MB stderr)", samples: exporting)
    }

    private func attachMeasurements(
        _ name: String,
        cold: TimeInterval? = nil,
        samples: [TimeInterval]
    ) {
        let milliseconds = samples.map { String(format: "%.2f", $0 * 1000) }.joined(separator: ", ")
        let coldDescription = cold.map { String(format: "cold=%.2fms, ", $0 * 1000) } ?? ""
        let attachment = XCTAttachment(
            string: "\(coldDescription)p95=\(String(format: "%.2f", percentile95(samples) * 1000))ms\n" +
                "samples(ms)=\(milliseconds)"
        )
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func representativeAvatarPayload() throws -> ForgeAvatarPayload {
        let side = 512
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGradient(starting: .systemBlue, ending: .systemPurple)?.draw(
            in: NSRect(x: 0, y: 0, width: side, height: side),
            angle: 35
        )
        NSGraphicsContext.restoreGraphicsState()
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        return ForgeAvatarPayload(data: data, mediaType: .png)
    }

    private func pushFlowFixture() throws -> (
        intent: ForgePushPullRequestIntent,
        destination: ForgeDestination
    ) {
        let forge = try ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com"))
        let repository = try ForgeRepositoryIdentity(forge: forge, owner: "gitx", name: "gitx")
        let contributor = try ForgeRepositoryIdentity(
            forge: forge,
            owner: "contributor",
            name: "gitx"
        )
        let accountID = try ForgeAccountID(forge: forge, value: "performance")
        let baseCommit = try ForgeCommitID(String(repeating: "1", count: 40))
        let headCommit = try ForgeCommitID(String(repeating: "2", count: 40))
        let preparation = try RepositoryPullRequestCreationPreparation(
            accountID: accountID,
            repository: repository,
            base: ForgeBranchReference(
                repository: repository,
                name: ForgeRefName("main"),
                commit: baseCommit
            ),
            head: ForgeBranchReference(
                repository: contributor,
                name: ForgeRefName("feature/performance"),
                commit: headCommit
            ),
            branchAlreadyPushed: false,
            commitsOldestFirst: [ForgePullRequestCommitSummary(
                id: headCommit,
                subject: "Performance fixture"
            )]
        )
        let form = try preparation.initialForms().forms[0]
        return try (
            ForgePushPullRequestIntent(
                form: form,
                draftIdentity: RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
            ),
            .pullRequest(repository, ForgeItemNumber(42))
        )
    }

    private func diffFixture(fileCount: Int, minimumByteCount: Int) -> DiffFixture {
        var diff = ""
        let linePairsPerFile = 8
        let fixedBytesPerFile = 180
        let payloadWidth = max(
            8,
            (minimumByteCount / fileCount - fixedBytesPerFile) / (linePairsPerFile * 2)
        )
        let payload = String(repeating: "x", count: payloadWidth)
        var marker = ""
        for fileIndex in 0 ..< fileCount {
            let path = String(format: "Sources/Feature/File-%05d.swift", fileIndex)
            diff += """
            diff --git a/\(path) b/\(path)
            --- a/\(path)
            +++ b/\(path)
            @@ -1,\(linePairsPerFile) +1,\(linePairsPerFile) @@

            """
            for lineIndex in 0 ..< linePairsPerFile {
                diff += "-old-\(fileIndex)-\(lineIndex)-\(payload)\n"
                marker = "new-\(fileIndex)-\(lineIndex)-\(payload)"
                diff += "+\(marker)\n"
            }
        }
        while diff.utf8.count < minimumByteCount {
            diff += " context-padding-\(payload)\n"
        }
        return DiffFixture(
            fileCount: fileCount,
            byteCount: diff.utf8.count,
            sections: [[
                PBNativeSectionTextKey: diff,
                PBNativeSectionContextKey: "readOnly",
                PBNativeSectionDiffLayoutKey: 0,
            ]],
            marker: marker
        )
    }

    private func diffRenderer() -> PBNativeDiffRenderer {
        PBNativeDiffRenderer(
            baseAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.textColor,
            ],
            titleAttributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
            ],
            parser: PBDiffDocumentParser()
        )
    }

    private func gitOutput(_ arguments: [String], in directory: URL) throws -> String {
        let task = PBTask(
            launchPath: "/usr/bin/git",
            arguments: arguments,
            inDirectory: directory.path
        )
        task.timeout = 30
        RepositoryTestGitEnvironment.prepare(task)
        try task.launch()
        return task.standardOutputString() ?? ""
    }

    func testCommonPrefixRawPathCollectionAndLookupScaling() {
        for count in [5000, 20000] {
            let files = (0 ..< count).map { value -> PBChangedFile in
                PBChangedFile(path: String(repeating: "common-prefix/", count: 24) + "\(value).txt")
            }
            var bytes = Data()
            for file in files {
                bytes.append(file.rawPath); bytes.append(0)
            }
            var samples: [TimeInterval] = []
            for _ in 0 ..< 10 {
                samples.append(elapsed {
                    let collection = PBWorkingTreePaths(files: files)
                    collection.append(data: bytes)
                    XCTAssertEqual(collection.rawPaths, files.map(\.rawPath))
                    XCTAssertTrue(collection.file(for: files[count / 2].rawPath) === files[count / 2])
                })
            }
            attachMeasurements("Raw paths \(count)", samples: samples)
        }
    }

    func testLargeDragPayloadLookupScaling() throws {
        for count in [5000, 20000] {
            let model = PBStagingListViewModel()
            let files = (0 ..< count).map { PBChangedFile(path: "common-directory/\($0).txt") }
            for file in files {
                file.hasUnstagedChanges = true
            }
            let rows = model.flattenedRows(fromChanges: files)
            let payload = model.sectionedDragPayload(for: rows, selectedIndexes: IndexSet(rows.indices))
            var samples: [TimeInterval] = []
            for _ in 0 ..< 10 {
                try samples.append(elapsedThrowing {
                    let selected = try XCTUnwrap(model.resolvedDropFiles(fromPropertyList: payload, rows: rows, destinationSection: .staged))
                    XCTAssertEqual(selected.map(\.rawPath), rows.compactMap { $0.file?.rawPath })
                })
            }
            attachMeasurements("Drag lookup \(count)", samples: samples)
        }
    }

    func testUnchangedFiftyThousandFilePresentationReusesSortOrder() {
        let model = PBStagingListViewModel()
        let files = (0 ..< 50000).reversed().map { value -> PBChangedFile in
            let file = PBChangedFile(path: "common-directory/\(value).txt")
            file.hasStagedChanges = true
            file.hasUnstagedChanges = true
            return file
        }
        let cold = elapsed { XCTAssertEqual(model.flattenedRows(fromChanges: files).count, 100_002) }
        let sorts = model.sortPassCount
        var samples: [TimeInterval] = []
        for _ in 0 ..< 10 {
            samples.append(elapsed {
                XCTAssertEqual(model.flattenedRows(fromChanges: files).count, 100_002)
                XCTAssertEqual(model.stagedFileCount(fromChanges: files), 50000)
                XCTAssertEqual(model.masterCheckboxState(forChanges: files, in: .staged), NSControl.StateValue.mixed.rawValue)
            })
            XCTAssertEqual(model.sortPassCount, sorts)
        }
        attachMeasurements("Unchanged presentation 50000", cold: cold, samples: samples)
    }

    func testSingleFilePreviewSnapshotsOnlyTheRequestedWorkingState() {
        let files = (0 ..< 50000).map { PBChangedFile(path: "common-directory/\($0).txt") }
        let wanted = files[25000]
        var samples: [TimeInterval] = []
        for _ in 0 ..< 10 {
            samples.append(elapsed {
                let snapshots = PBIndexFileViewSnapshot.snapshots(forFiles: files, rawPaths: [wanted.rawPath])
                XCTAssertEqual(snapshots.map(\.rawPath), [wanted.rawPath])
                XCTAssertEqual(snapshots.first?.materializedFile().path, wanted.path)
            })
        }
        attachMeasurements("Single file preview from 50000", samples: samples)
    }

    func testLargeCommitSelectionValidationPerformance() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("gitx-selection-performance-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try gitOutput(["init", "--quiet", "--initial-branch=main"], in: root)
        _ = try gitOutput(["commit", "--quiet", "--allow-empty", "-m", "selection fixture"], in: root)
        let repository = try RepositoryTestGitRepository(url: root)
        defer { repository.revisionList?.cleanup() }
        let gitRepository = try XCTUnwrap(repository.gtRepo)
        let gitCommit = try XCTUnwrap(gitRepository.lookUpObject(byRevParse: "HEAD") as? GTCommit)
        let commit = PBGitCommit(repository: repository, andCommit: gitCommit)
        let selection = Array(repeating: commit, count: 10000)
        var accepted = false
        let samples = (0 ..< 30).map { _ in elapsed { accepted = GitXCommitCopier.canCopyImmutableCommits(selection) } }
        XCTAssertTrue(accepted)
        attachMeasurements("10000 commit selection validation", samples: samples)
        print("REVIEW_BENCHMARK selection p95_ms=\(percentile95(samples) * 1000)")
    }

    #if DEBUG || GITX_PERFORMANCE_TEST_SUPPORT
        func testDiscardAuthorizationLatencyWithMultipleLiteralPathGroups() async throws {
            let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("gitx-discard-groups-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            _ = try gitOutput(["init", "--quiet", "--initial-branch=main"], in: root)
            let paths = (0 ..< 400).map { ":(literal)selected-\($0)-" + String(repeating: "x", count: 170) + ".txt" }
            for path in paths {
                try Data("original\n".utf8).write(to: root.appendingPathComponent(path))
            }
            _ = try gitOutput(["add", "."], in: root)
            _ = try gitOutput(["commit", "--quiet", "-m", "Selected groups fixture"], in: root)
            for path in paths {
                try Data("edited\n".utf8).write(to: root.appendingPathComponent(path))
            }
            let repository = try RepositoryTestGitRepository(url: root)
            defer { repository.revisionList?.cleanup() }
            let runner = IndexRepositoryCommandRunner(repository: repository)
            let files = paths.map { path in
                let file = PBChangedFile(path: path); file.status = .MODIFIED; file.hasUnstagedChanges = true; return file
            }
            var samples: [TimeInterval] = []
            for _ in 0 ..< 5 {
                try samples.append(await elapsedAsync {
                    try await PBStagingDiffRevalidationTestHarness.prepareAndValidate(repository: repository, runner: runner, files: files)
                })
            }
            attachMeasurements("Discard capture and revalidation for 400 selected literal paths", samples: samples)
            print("REVIEW_BENCHMARK discard_selected_groups p95_ms=\(percentile95(samples) * 1000)")
        }

        func testDiscardAuthorizationLatencyWithManyUnrelatedTrackedPaths() async throws {
            let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("gitx-discard-performance-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            _ = try gitOutput(["init", "--quiet", "--initial-branch=main"], in: root)
            for value in 0 ..< 2000 {
                try Data("unrelated\n".utf8).write(to: root.appendingPathComponent("unrelated-\(value).txt"))
            }
            let path = "selected.txt"
            try Data("original\n".utf8).write(to: root.appendingPathComponent(path))
            _ = try gitOutput(["add", "."], in: root)
            _ = try gitOutput(["commit", "--quiet", "-m", "Discard fixture"], in: root)
            try Data("selected edit\n".utf8).write(to: root.appendingPathComponent(path))
            let repository = try RepositoryTestGitRepository(url: root)
            defer { repository.revisionList?.cleanup() }
            let runner = IndexRepositoryCommandRunner(repository: repository)
            let file = PBChangedFile(path: path); file.status = .MODIFIED; file.hasUnstagedChanges = true
            var capture: [TimeInterval] = []
            for _ in 0 ..< 5 {
                let duration = try await elapsedAsync {
                    try await PBStagingDiffRevalidationTestHarness.prepareAndValidate(repository: repository, runner: runner, files: [file])
                }
                capture.append(duration)
            }
            var admission: [TimeInterval] = []
            for _ in 0 ..< 5 {
                var accepted = 0
                admission.append(elapsed {
                    for _ in 0 ..< 10000 {
                        if PBIndexWriterCommandTestHarness.allowsMutation(index: repository.index) {
                            accepted += 1
                        }
                    }
                })
                XCTAssertEqual(accepted, 10000)
            }
            attachMeasurements("Discard capture and revalidation among 2001 tracked paths", samples: capture)
            attachMeasurements("10000 cached writer admission decisions", samples: admission)
            print("REVIEW_BENCHMARK discard p95_ms=\(percentile95(capture) * 1000) admission10000_p95_ms=\(percentile95(admission) * 1000)")
        }
    #endif

    func testLargeCredentialFreeDiagnosticRedactionPerformance() {
        let diagnostic = String(repeating: "C", count: 65536)
            + "\nSee https://example.invalid/help\nContact gitx@example.invalid"
        var output = ""
        let samples = (0 ..< 3).map { _ in elapsed { output = PBTaskDiagnostics.redacted(diagnostic) } }
        XCTAssertEqual(output, diagnostic)
        attachMeasurements("64-KiB credential-free diagnostic formatting", samples: samples)
        print("REVIEW_BENCHMARK diagnostic p95_ms=\(percentile95(samples) * 1000)")
        XCTAssertLessThanOrEqual(percentile95(samples), 0.016)
    }

    func testLocalPushPreparationPerformance() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("gitx-push-performance-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bare = root.appendingPathComponent("remote.git")
        _ = try gitOutput(["init", "--quiet", "--initial-branch=main"], in: root)
        _ = try gitOutput(["commit", "--quiet", "--allow-empty", "-m", "push fixture"], in: root)
        _ = try gitOutput(["init", "--bare", "--quiet", bare.path], in: root)
        _ = try gitOutput(["remote", "add", "origin", bare.path], in: root)
        _ = try gitOutput(["push", "--quiet", "origin", "main"], in: root)
        let repository = try RepositoryTestGitRepository(url: root)
        defer { repository.revisionList?.cleanup() }
        let service = PBRepositoryRemoteService(repository: repository, runner: PerformanceGitRunner(directory: root.path))
        let branch = PBGitRef(string: "refs/heads/main")
        let remote = PBGitRef(string: "refs/remotes/origin")
        var succeeded = true
        let samples = (0 ..< 20).map { _ in elapsed { succeeded = service.pushBranch(branch, toRemote: remote, error: nil) && succeeded } }
        XCTAssertTrue(succeeded)
        attachMeasurements("local push with safety preparation", samples: samples)
        print("REVIEW_BENCHMARK local_push p95_ms=\(percentile95(samples) * 1000)")
    }

    private final class PerformanceGitRunner: NSObject, PBGitCommandRunning {
        let directory: String
        var lastOutput: String?
        init(directory: String) {
            self.directory = directory
        }

        func output(withArguments arguments: [String]) throws -> String {
            let task = PBTask(launchPath: "/usr/bin/git", arguments: arguments, inDirectory: directory)
            RepositoryTestGitEnvironment.prepare(task)
            try task.launch()
            return task.standardOutputString() ?? ""
        }

        func historyOutput(withArguments arguments: [String]) throws -> String {
            try output(withArguments: arguments)
        }

        func push(withArguments arguments: [String]) -> PBRepositoryPushCommandResult {
            let task = PBTask(launchPath: "/usr/bin/git", arguments: arguments, inDirectory: directory)
            RepositoryTestGitEnvironment.prepare(task)
            task.separatesStandardError = true
            do {
                try task.launch()
                return PBRepositoryPushCommandResult(standardOutput: String(decoding: task.standardOutputData, as: UTF8.self), standardError: String(decoding: task.standardErrorData, as: UTF8.self), terminationStatus: 0, error: nil)
            } catch {
                return PBRepositoryPushCommandResult(standardOutput: String(decoding: task.standardOutputData, as: UTF8.self), standardError: String(decoding: task.standardErrorData, as: UTF8.self), terminationStatus: (error as NSError).userInfo[PBTaskTerminationStatusKey] as? NSNumber, error: error as NSError)
            }
        }

        func launch(withArguments arguments: [String]) throws {
            lastOutput = try output(withArguments: arguments)
        }
    }

    func testCommittedDirectoryExportPerformance() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-quick-look-performance-\(UUID().uuidString)", isDirectory: true)
        let repository = root.appendingPathComponent("repository", isDirectory: true)
        let outputs = root.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try gitOutput(["init", "--quiet"], in: repository)
        _ = try gitOutput(["config", "user.name", "GitX Performance"], in: repository)
        _ = try gitOutput(["config", "user.email", "gitx-performance@example.invalid"], in: repository)
        let folder = repository.appendingPathComponent("Documentation", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0 ..< 128 {
            try Data("Small file \(index)\n".utf8).write(
                to: folder.appendingPathComponent(String(format: "File-%03d.txt", index))
            )
        }
        _ = try gitOutput(["add", "--all"], in: repository)
        _ = try gitOutput(["commit", "--quiet", "-m", "Quick Look performance fixture"], in: repository)
        let revision = try gitOutput(["rev-parse", "HEAD"], in: repository)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let descriptor = QuickLookExportDescriptor(
            fileName: "Documentation",
            isDirectory: true,
            source: .committedDirectory(
                repository: QuickLookGitRepositoryDescriptor(
                    executablePath: "/usr/bin/git",
                    gitDirectoryPath: repository.appendingPathComponent(".git").path,
                    workingDirectoryPath: repository.path
                ),
                revision: revision,
                path: "Documentation"
            )
        )
        let exporter = QuickLookFilePromiseExporter()
        let coldOutput = outputs.appendingPathComponent("cold", isDirectory: true)
        let cold = try elapsedThrowing { try exporter.export(descriptor, to: coldOutput) }
        try FileManager.default.removeItem(at: coldOutput)
        let samples = try (0 ..< 3).map { index in
            let output = outputs.appendingPathComponent("sample-\(index)", isDirectory: true)
            let duration = try elapsedThrowing { try exporter.export(descriptor, to: output) }
            try FileManager.default.removeItem(at: output)
            return duration
        }
        attachMeasurements("committed-directory-export-128-files", cold: cold, samples: samples)
    }

    func testLargeWorkingDirectoryDragPreparationPerformance() throws {
        let rootURL = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-drag-performance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        _ = try gitOutput(["init", "--quiet"], in: rootURL)
        let repository = try RepositoryTestGitRepository(url: rootURL)
        let root = PBWorkingTree()
        root.path = ""
        root.leaf = false
        let selected = PBWorkingTree()
        selected.path = "Documentation"
        selected.parent = root
        selected.repository = repository
        selected.leaf = false
        root.setValue([selected], forKey: "workingChildren")
        var parent = selected
        for depth in 0 ..< 7 {
            let directory = PBWorkingTree()
            directory.path = "Level\(depth)"
            directory.parent = parent
            directory.leaf = false
            parent.setValue([directory], forKey: "workingChildren")
            parent = directory
        }
        let leaves = (0 ..< 10000).map { index -> PBWorkingTree in
            let leaf = PBWorkingTree()
            leaf.path = "File-\(index).txt"
            leaf.parent = parent
            leaf.leaf = true
            return leaf
        }
        parent.setValue(leaves, forKey: "workingChildren")

        autoreleasepool {
            let descriptor = QuickLookExportDescriptor.make(tree: selected)
            XCTAssertEqual(descriptor.fileName, "Documentation")
        }

        let samples = (0 ..< 20).map { _ in
            elapsed {
                autoreleasepool {
                    let descriptor = QuickLookExportDescriptor.make(tree: selected)
                    XCTAssertEqual(descriptor.fileName, "Documentation")
                }
            }
        }
        attachMeasurements("working-directory-drag-preparation-10000-files", samples: samples)
        XCTAssertLessThanOrEqual(percentile95(samples), PBPerformanceBudgets.mainThreadBlockSeconds)
    }

    func testRepositoryStatusBarOverlayApplicationStaysWithinMainThreadBudget() throws {
        let records = [
            "# branch.oid 0123456789abcdef",
            "# branch.head main",
            "# branch.ab +12 -3",
        ] + (0 ..< 500).map { index in
            "1 MM N... 100644 100644 100644 a b Sources/File-\(index).swift"
        }
        let data = Data((records.joined(separator: "\0") + "\0").utf8)
        let now = Date(timeIntervalSince1970: 2_000_000)
        let forgeInput = try ForgeRepositoryStatusInput(
            repository: ForgeRepositoryIdentity(
                forge: ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com")),
                owner: "hbmartin",
                name: "gitx"
            ),
            access: .account(login: "octocat"),
            freshness: .current(fetchedAt: now.addingTimeInterval(-300)),
            diagnostic: .none
        )
        let statusBar = RepositoryStatusBarView(
            frame: NSRect(x: 0, y: 0, width: 890, height: 29)
        )
        let samples = (0 ..< 200).map { _ in
            elapsed {
                let snapshot = RepositoryPorcelainStatusParser.parse(data, operation: .rebase)!
                let local = RepositoryLocalStatusPresenter.present(snapshot, activityText: nil, isBusy: false)
                let forge = ForgeRepositoryStatusPresenter.present(forgeInput, now: now)
                statusBar.apply(local: local)
                statusBar.apply(forge: forge)
                statusBar.layoutSubtreeIfNeeded()
            }
        }
        attachMeasurements("repository-status-overlay-application", samples: samples)
        XCTAssertLessThan(percentile95(samples), 0.016)
    }

    func testHistoryCachedBadgeRenderingAndMainThreadApplicationMeetBudgets() throws {
        let repository = try ForgeRepositoryIdentity(
            forge: ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com")),
            owner: "hbmartin",
            name: "gitx"
        )
        let now = Date(timeIntervalSince1970: 2_000_000)
        let states = try (0 ..< 200).map { index in
            let identifier = String(repeating: "0", count: 36) + String(format: "%04x", index)
            let overlay = try ForgeHistoryOverlay(
                repository: repository,
                commit: ForgeCommitID(identifier),
                checkRollup: .available(index.isMultiple(of: 2) ? .succeeded : .running),
                pullRequests: .available(ForgePage(items: [], totalCount: 0))
            )
            return RepositoryForgeOverlayValueState.value(RepositoryForgeOverlaySnapshot(
                value: overlay,
                fetchedAt: now,
                isPartial: false,
                isStale: false
            ))
        }
        var presentations: [HistoryForgeBadgePresentation] = []
        let renderingSamples = (0 ..< 100).map { _ in
            elapsed {
                presentations = states.map(HistoryForgeBadgePresenter.present)
            }
        }
        attachMeasurements("history-cached-badge-rendering", samples: renderingSamples)
        XCTAssertEqual(presentations.count, 200)
        XCTAssertLessThan(percentile95(renderingSamples), 0.050)

        let visiblePresentations = Array(presentations.prefix(40))
        let cells = visiblePresentations.map { _ in
            (NSTextField(labelWithString: ""), NSTextField(labelWithString: ""))
        }
        let applicationSamples = (0 ..< 200).map { _ in
            elapsed {
                for (index, presentation) in visiblePresentations.enumerated() {
                    cells[index].0.stringValue = presentation.checkText
                    cells[index].0.setAccessibilityLabel(presentation.checkAccessibilityLabel)
                    cells[index].1.stringValue = presentation.pullRequestText
                    cells[index].1.setAccessibilityLabel(presentation.pullRequestAccessibilityLabel)
                }
            }
        }
        attachMeasurements("history-visible-overlay-main-thread-application", samples: applicationSamples)
        XCTAssertLessThan(percentile95(applicationSamples), 0.016)
    }

    private func makeRepresentativeRepository() throws -> URL {
        let repositoryURL = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-working-state-performance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: repositoryURL,
            withIntermediateDirectories: true
        )
        _ = try gitOutput(["init", "--quiet"], in: repositoryURL)
        let originalPayload = String(repeating: "o", count: 1024)
        for index in 0 ..< PBPerformanceBudgets.representativeChangedFileCount {
            let fileURL = repositoryURL.appendingPathComponent(
                String(format: "file-%05d.txt", index)
            )
            try "old-\(index)-\(originalPayload)\n".write(
                to: fileURL,
                atomically: false,
                encoding: .utf8
            )
        }
        _ = try gitOutput(["add", "."], in: repositoryURL)
        _ = try gitOutput([
            "-c", "user.name=GitX Performance",
            "-c", "user.email=performance@gitx.invalid",
            "commit", "--quiet", "-m", "Fixture",
        ], in: repositoryURL)

        let changedPayload = String(repeating: "n", count: 1024)
        for index in 0 ..< PBPerformanceBudgets.representativeChangedFileCount {
            let fileURL = repositoryURL.appendingPathComponent(
                String(format: "file-%05d.txt", index)
            )
            try "new-\(index)-\(changedPayload)\n".write(
                to: fileURL,
                atomically: false,
                encoding: .utf8
            )
        }
        return repositoryURL
    }

    private func largeDiff(path: String, lineCount: Int) -> String {
        var diff = """
        diff --git a/\(path) b/\(path)
        --- a/\(path)
        +++ b/\(path)
        @@ -1,\(lineCount) +1,\(lineCount) @@

        """
        for index in 0 ..< lineCount {
            diff += "-let oldValue\(index) = \(index)\n"
            diff += "+let newValue\(index) = \(index + 1)\n"
        }
        return diff
    }

    private func renderedDiff() throws -> (
        window: NSWindow,
        view: PBNativeContentView,
        scrollView: NSScrollView
    ) {
        XCTAssertTrue(Thread.isMainThread)
        let view = PBNativeContentView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        view.translatesAutoresizingMaskIntoConstraints = true
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.layoutIfNeeded()
        let path = "Large.swift"
        let diff = largeDiff(path: path, lineCount: 4500)
        XCTAssertFalse(PBHighlighting.shouldHighlightDiff(withByteCount: UInt(diff.utf8.count)))
        view.showDiffSections([
            [
                PBNativeSectionTextKey: diff,
                PBNativeSectionPathKey: path,
                PBNativeSectionContextKey: "readOnly",
            ],
        ])
        let rendered = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                view.textView.string.contains("+let newValue4499 = 4500")
            },
            object: view.textView
        )
        wait(for: [rendered], timeout: 20)
        window.layoutIfNeeded()
        window.displayIfNeeded()

        let scrollView = try XCTUnwrap(view.textView.enclosingScrollView)
        XCTAssertGreaterThan(
            try XCTUnwrap(scrollView.documentView).frame.height,
            scrollView.contentView.bounds.height
        )
        return (window, view, scrollView)
    }

    private func scrollWorkload(
        window: NSWindow,
        view: PBNativeContentView,
        scrollView: NSScrollView
    ) -> CGFloat {
        let clipView = scrollView.contentView
        let documentHeight = scrollView.documentView?.frame.height ?? 0
        let maximumY = max(0, documentHeight - clipView.bounds.height)
        let viewportSize = clipView.bounds.size
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(viewportSize.width),
            pixelsHigh: Int(viewportSize.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return 0 }
        var checksum: CGFloat = 0
        for step in 0 ..< 40 {
            let fraction = CGFloat((step * 37) % 101) / 100
            clipView.scroll(to: NSPoint(x: 0, y: maximumY * fraction))
            scrollView.reflectScrolledClipView(clipView)
            view.layoutSubtreeIfNeeded()
            let viewport = NSRect(origin: clipView.bounds.origin, size: viewportSize)
            view.textView.cacheDisplay(in: viewport, to: bitmap)
            window.displayIfNeeded()
            checksum += clipView.bounds.origin.y
        }
        return checksum
    }

    func testRevisionSpecifierParsingPerformance() {
        let parameterSets = [
            ["refs/heads/main"],
            ["refs/remotes/origin/topic"],
            ["HEAD~25"],
            ["main..topic"],
            ["HEAD", "--", "Classes/Controllers"],
        ]
        let workload = { () -> Int in
            var classifiedCount = 0
            for iteration in 0 ..< 2000 {
                autoreleasepool {
                    let specifier = PBGitRevSpecifier(
                        parameters: parameterSets[iteration % parameterSets.count]
                    )
                    classifiedCount += specifier.isSimpleRef ? 1 : 0
                    classifiedCount += specifier.hasPathLimiter() ? 1 : 0
                    _ = specifier.title()
                }
            }
            return classifiedCount
        }
        _ = workload()

        var classifiedCount = 0
        measure {
            classifiedCount = workload()
        }

        XCTAssertGreaterThan(classifiedCount, 0)
    }

    func testPushPullRequestDecisionWorkloadMeetsCachedFeedbackBudget() throws {
        let fixture = try pushFlowFixture()
        var terminalState = RepositoryPullRequestPushFlow()
        var samples: [TimeInterval] = []
        for _ in 0 ..< 20 {
            try samples.append(elapsedThrowing {
                for _ in 0 ..< 1000 {
                    var flow = RepositoryPullRequestPushFlow()
                    try flow.beginNewPullRequest(
                        branchAlreadyPushed: false,
                        intent: fixture.intent
                    )
                    try flow.pushBegan(createPullRequestSelected: true)
                    try flow.pushSucceeded()
                    try flow.createSheetCancelled()
                    try flow.beginNewPullRequest(
                        branchAlreadyPushed: true,
                        intent: fixture.intent
                    )
                    try flow.creationSucceeded(fixture.destination)
                    terminalState = flow
                }
            })
        }

        attachMeasurements("Push-to-Pull-Request decisions (1,000 journeys)", samples: samples)
        XCTAssertEqual(terminalState.state, .completed(fixture.destination))
        XCTAssertLessThanOrEqual(
            percentile95(samples),
            PBPerformanceBudgets.cachedWorkingStateFeedbackSeconds
        )
    }

    func testPushPullRequestFormUpdateMeetsMainThreadBudget() {
        let checkbox = RepositoryPushConfirmationPresenter.createPullRequestButton(
            initiallySelected: true
        )
        let alert = RepositoryPushConfirmationPresenter.alert(
            description: "Push branch 'feature/performance' to default remote",
            accessoryView: checkbox
        )
        let contentView = alert.window.contentView
        contentView?.layoutSubtreeIfNeeded()
        var samples: [TimeInterval] = []
        for index in 0 ..< 40 {
            samples.append(elapsed {
                checkbox.state = index.isMultiple(of: 2) ? .on : .off
                checkbox.sizeToFit()
                contentView?.needsLayout = true
                contentView?.layoutSubtreeIfNeeded()
            })
        }

        attachMeasurements("Push Pull Request checkbox/form update", samples: samples)
        XCTAssertLessThanOrEqual(
            percentile95(samples),
            PBPerformanceBudgets.mainThreadBlockSeconds
        )
    }

    func testSourceLanguageClassificationPerformance() {
        let paths = [
            "Classes/Controllers/PBGitWindowController.swift",
            "Classes/Views/PBHighlighting.swift",
            "Resources/source.css",
            "Dockerfile",
            "README.markdown",
        ]
        let workload = { () -> String? in
            var lastLanguage: String?
            for iteration in 0 ..< 20000 {
                lastLanguage = PBHighlighting.languageName(
                    forPath: paths[iteration % paths.count]
                )
            }
            return lastLanguage
        }
        _ = workload()

        var lastLanguage: String?
        measure {
            lastLanguage = workload()
        }

        XCTAssertNotNil(lastLanguage)
    }

    func testWarmSyntaxHighlightingCachePerformance() {
        let defaults = UserDefaults.standard
        let originalTheme = defaults.object(forKey: "PBSyntaxTheme")
        defer {
            if let originalTheme {
                defaults.set(originalTheme, forKey: "PBSyntaxTheme")
            } else {
                defaults.removeObject(forKey: "PBSyntaxTheme")
            }
        }
        defaults.set(PBSyntaxTheme.xcode.rawValue, forKey: "PBSyntaxTheme")
        let source = "{\n" + (0 ..< 300)
            .map { "\"cachedValue\($0)\": \($0)" }
            .joined(separator: ",\n") + "\n}"
        _ = PBHighlighting.highlightedString(forText: source, path: "Cached.json")
        var renderedLength = 0

        measure {
            for _ in 0 ..< 100 {
                renderedLength = PBHighlighting.highlightedString(
                    forText: source,
                    path: "Cached.json"
                ).length
            }
        }

        XCTAssertEqual(renderedLength, (source as NSString).length)
    }

    func testLargeIndexSnapshotParsingAndReductionPerformance() {
        let parser = PBIndexStatusParser()
        let reducer = PBIndexSnapshotReducer()
        var stagedOutput = ""
        var unstagedOutput = ""
        for index in 0 ..< 5000 {
            let path = "folder/file-\(index).txt"
            stagedOutput += ":100644 100644 old\(index) staged\(index) M\0\(path)\0"
            unstagedOutput += ":100644 100644 staged\(index) working\(index) M\0\(path)\0"
        }
        let stagedData = stagedOutput.data(using: .utf8)
        let unstagedData = unstagedOutput.data(using: .utf8)
        var resultCount = 0
        let workload = {
            let staged = parser.parseTrackedData(stagedData, error: nil)
            let unstaged = parser.parseTrackedData(unstagedData, error: nil)
            resultCount = reducer.reducePrevious(
                [],
                staged: staged,
                unstaged: unstaged,
                untracked: [:]
            ).count
        }
        workload()

        measure {
            workload()
        }

        XCTAssertEqual(resultCount, 5000)
    }

    func testLargeNativeDiffScrollingPerformance() throws {
        let fixture = try renderedDiff()
        _ = scrollWorkload(window: fixture.window, view: fixture.view, scrollView: fixture.scrollView)
        _ = scrollWorkload(window: fixture.window, view: fixture.view, scrollView: fixture.scrollView)

        var checksum: CGFloat = 0
        measure {
            checksum = scrollWorkload(
                window: fixture.window,
                view: fixture.view,
                scrollView: fixture.scrollView
            )
        }

        XCTAssertGreaterThan(checksum, 0)
    }

    // swift6-safety-justification: The lock protects counts shared by the controlled producer and main-actor benchmark.
    private final nonisolated class ProducerWork: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func append(_ path: String) {
            lock.lock(); paths.append(path); lock.unlock()
        }

        var count: Int {
            lock.lock(); defer { lock.unlock() }; return paths.count
        }
    }

    func testSupersededStagingProductionReportsControlledWorkReduction() async {
        let started = expectation(description: "controlled first producer started")
        let completed = expectation(description: "current generation completed")
        let gate = DispatchSemaphore(value: 0)
        let work = ProducerWork()
        let coordinator = StagingDiffLoadCoordinator { request in
            work.append(request.path)
            if request.path == "first" {
                started.fulfill(); _ = gate.wait(timeout: .now() + 5)
            }
            return .validated(diff: "controlled diff", parentTree: "HEAD", visualIdentity: "")
        }
        func request(_ path: String) -> StagingDiffLoadRequest {
            StagingDiffLoadRequest(path: path, status: 2, hasStagedChanges: false, staged: false,
                                   parentTree: "HEAD", contextLines: 3, workingDirectoryURL: nil, syntheticUntracked: false)
        }
        let start = ProcessInfo.processInfo.systemUptime
        coordinator.schedule([request("first"), request("obsolete-section")]) { _ in XCTFail("Obsolete publication") }
        await fulfillment(of: [started], timeout: 3)
        coordinator.schedule([request("obsolete-queued")]) { _ in XCTFail("Obsolete publication") }
        coordinator.schedule([request("current")]) { _ in completed.fulfill() }
        gate.signal()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(work.count, 2)
        let evidence = XCTAttachment(string: "Scheduled sections: 4; produced sections: \(work.count); elapsed milliseconds: \((ProcessInfo.processInfo.systemUptime - start) * 1000). Controlled pre-fix regression produced 4 sections.")
        evidence.name = "Superseded-Staging-Producer-Work"; evidence.lifetime = .keepAlways
        add(evidence)
    }

    func testCachedWorkingStateFeedbackMeetsBudget() {
        let fixture = diffFixture(
            fileCount: PBPerformanceBudgets.representativeChangedFileCount,
            minimumByteCount: PBPerformanceBudgets.representativeDiffByteCount
        )
        XCTAssertEqual(fixture.fileCount, 500)
        XCTAssertGreaterThanOrEqual(fixture.byteCount, 1_048_576)
        let view = PBNativeContentView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.showDiffSections(
            fixture.sections,
            cacheIdentifier: "performance-working-state",
            preserveScrollPosition: true
        )
        let rendered = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in view.textView.string.contains(fixture.marker) },
            object: view.textView
        )
        wait(for: [rendered], timeout: 30)

        let renderWorkBeforeReuse = view.diffRenderWorkCount
        var samples: [TimeInterval] = []
        for _ in 0 ..< 20 {
            view.showMessage("Loading…")
            samples.append(elapsed {
                view.showDiffSections(
                    fixture.sections,
                    cacheIdentifier: "performance-working-state",
                    preserveScrollPosition: true
                )
            })
            XCTAssertTrue(view.textView.string.contains(fixture.marker))
        }

        XCTAssertEqual(view.diffRenderWorkCount, renderWorkBeforeReuse, "Twenty unchanged publications reuse the completed render")
        let reuseEvidence = XCTAttachment(string: "Initial renderer jobs: \(renderWorkBeforeReuse); unchanged publications: 20; additional renderer jobs: \(view.diffRenderWorkCount - renderWorkBeforeReuse)")
        reuseEvidence.name = "Unchanged-Publication-Render-Work"; reuseEvidence.lifetime = .keepAlways
        add(reuseEvidence)
        attachMeasurements("Cached Working State feedback", samples: samples)
        XCTAssertLessThanOrEqual(
            percentile95(samples),
            PBPerformanceBudgets.cachedWorkingStateFeedbackSeconds
        )
    }

    func testFreshRepresentativeWorkingStateRenderingMeetsBudget() {
        let fixture = diffFixture(
            fileCount: PBPerformanceBudgets.representativeChangedFileCount,
            minimumByteCount: PBPerformanceBudgets.representativeDiffByteCount
        )
        let sections = PBNativeContentSection.sections(withDictionaries: fixture.sections)
        let renderer = diffRenderer()
        var latestResult: PBNativeRenderResult?
        let cold = elapsed {
            latestResult = renderer.renderSections(
                sections,
                collapsedFiles: [],
                expandedImages: [],
                imageDataProvider: nil
            )
        }
        var samples: [TimeInterval] = []
        for _ in 0 ..< 12 {
            samples.append(elapsed {
                latestResult = renderer.renderSections(
                    sections,
                    collapsedFiles: [],
                    expandedImages: [],
                    imageDataProvider: nil
                )
            })
        }

        attachMeasurements("Fresh 500-file 1-MiB Working State rendering", cold: cold, samples: samples)
        XCTAssertTrue(latestResult?.attributedString.string.contains(fixture.marker) == true)
        XCTAssertLessThanOrEqual(
            percentile95(samples),
            PBPerformanceBudgets.freshWorkingStateP95Seconds
        )
    }

    func testFreshRepresentativeWorkingStatePipelineMeetsBudget() throws {
        let repositoryURL = try makeRepresentativeRepository()
        defer { try? FileManager.default.removeItem(at: repositoryURL) }
        let renderer = diffRenderer()
        let options = PBDiffCommandOptions.arguments
        var latestResult: PBNativeRenderResult?
        var latestByteCount = 0
        let pipeline = {
            let staged = try! self.gitOutput(
                ["diff"] + options + ["--cached", "--find-renames", "--no-ext-diff"],
                in: repositoryURL
            )
            let unstaged = try! self.gitOutput(
                ["diff"] + options + ["--find-renames", "--no-ext-diff"],
                in: repositoryURL
            )
            latestByteCount = staged.utf8.count + unstaged.utf8.count
            let sections = PBNativeContentSection.sections(withDictionaries: [
                [
                    PBNativeSectionTitleKey: "Staged Changes",
                    PBNativeSectionTextKey: staged,
                    PBNativeSectionContextKey: "readOnly",
                    PBNativeSectionDiffLayoutKey: 0,
                ],
                [
                    PBNativeSectionTitleKey: "Unstaged Changes",
                    PBNativeSectionTextKey: unstaged,
                    PBNativeSectionContextKey: "readOnly",
                    PBNativeSectionDiffLayoutKey: 0,
                ],
            ])
            latestResult = renderer.renderSections(
                sections,
                collapsedFiles: [],
                expandedImages: [],
                imageDataProvider: nil
            )
        }
        let cold = elapsed(pipeline)
        var samples: [TimeInterval] = []
        for _ in 0 ..< 10 {
            samples.append(elapsed(pipeline))
        }

        attachMeasurements(
            "Fresh 500-file 1-MiB Working State Git-plus-render pipeline",
            cold: cold,
            samples: samples
        )
        XCTAssertGreaterThanOrEqual(
            latestByteCount,
            PBPerformanceBudgets.representativeDiffByteCount
        )
        XCTAssertTrue(latestResult?.attributedString.string.contains("file-00499.txt") == true)
        XCTAssertLessThanOrEqual(
            percentile95(samples),
            PBPerformanceBudgets.freshWorkingStateP95Seconds
        )
    }

    func testStressWorkingStateRenderingIsReportedWithoutGate() {
        let fixture = diffFixture(
            fileCount: PBPerformanceBudgets.stressChangedFileCount,
            minimumByteCount: PBPerformanceBudgets.stressDiffByteCount
        )
        let sections = PBNativeContentSection.sections(withDictionaries: fixture.sections)
        var result: PBNativeRenderResult?
        let duration = elapsed {
            result = diffRenderer().renderSections(
                sections,
                collapsedFiles: [],
                expandedImages: [],
                imageDataProvider: nil
            )
        }

        attachMeasurements("Stress 5,000-file 10-MiB Working State rendering", samples: [duration])
        XCTAssertEqual(fixture.fileCount, PBPerformanceBudgets.stressChangedFileCount)
        XCTAssertGreaterThanOrEqual(fixture.byteCount, PBPerformanceBudgets.stressDiffByteCount)
        XCTAssertTrue(result?.attributedString.string.contains(fixture.marker) == true)
    }

    func testRepresentativeForgeMarkdownRenderingMeetsMainThreadBudget() {
        var blocks: [ForgeMarkdownBlock] = [
            .heading(
                level: 1,
                identifier: ForgeMarkdownHeadingID(rawValue: "review-summary"),
                content: [.text("Review summary")]
            ),
        ]
        for index in 0 ..< 60 {
            blocks.append(.paragraph([
                .text("Comment \(index) keeps "),
                .strong([.text("structured Markdown")]),
                .text(" readable, with "),
                .imagePlaceholder(altText: "inert diagram \(index)"),
            ]))
            blocks.append(.unorderedList([
                ForgeMarkdownListItem(
                    taskState: index.isMultiple(of: 2) ? .checked : .unchecked,
                    blocks: [.paragraph([.text("Review item \(index)")])]
                ),
            ]))
        }
        let document = ForgeMarkdownDocument(blocks: blocks)
        let renderer = ForgeMarkdownNativeRenderer()
        let view = ForgeMarkdownNativeView(document: document, renderer: renderer)
        view.frame = NSRect(x: 0, y: 0, width: 720, height: 540)
        view.layoutSubtreeIfNeeded()
        let applyAndLayout = {
            view.display(document, renderer: renderer)
            view.layoutSubtreeIfNeeded()
            if let textContainer = view.textView.textContainer {
                view.textView.layoutManager?.ensureLayout(for: textContainer)
            }
        }
        let cold = elapsed {
            applyAndLayout()
        }
        var samples: [TimeInterval] = []
        for _ in 0 ..< 20 {
            samples.append(elapsed {
                applyAndLayout()
            })
        }

        attachMeasurements(
            "Representative native Forge Markdown render, text storage, and layout application",
            cold: cold,
            samples: samples
        )
        XCTAssertTrue(view.textView.string.contains("inert diagram 59"))
        XCTAssertLessThanOrEqual(percentile95(samples), 0.016)
    }

    func testRepresentativeAvatarMemoryCacheHitsMeetAffectedViewBudget() async throws {
        let avatarURL = try ForgeAvatarURL("https://avatars.githubusercontent.com/u/9001")
        let payload = ForgeAvatarPayload(
            data: Data(repeating: 0xA5, count: 4 * 1024),
            mediaType: .png
        )
        let transport = PerformanceAvatarTransport(payload: payload)
        let loader = ForgeAvatarLoader(
            transport: transport,
            cacheByteLimit: Int(ForgePolicyConstants.avatarCacheByteLimit)
        )
        _ = try await loader.load(avatarURL)

        var latest: ForgeAvatarPayload?
        var samples: [TimeInterval] = []
        for _ in 0 ..< 200 {
            try samples.append(await elapsedAsync {
                latest = try await loader.load(avatarURL)
            })
        }

        attachMeasurements("Representative structured-avatar memory-cache hits", samples: samples)
        let fetchCount = await transport.fetchCount
        XCTAssertEqual(latest, payload)
        XCTAssertEqual(fetchCount, 1)
        XCTAssertLessThanOrEqual(percentile95(samples), 0.016)
    }

    func testRepresentativeAvatarDecodeRunsOffMainAndMeetsAffectedViewBudgets() async throws {
        let payload = try representativeAvatarPayload()
        let decoder = ForgeAvatarImageDecoder()
        var latest: ForgeAvatarDecodedImage?
        let cold = try await elapsedAsync {
            latest = try await decoder.decodeOffMain(payload)
        }
        var decodeSamples: [TimeInterval] = []
        for _ in 0 ..< 20 {
            try decodeSamples.append(await elapsedAsync {
                latest = try await decoder.decodeOffMain(payload)
            })
        }
        attachMeasurements(
            "Representative 512-pixel structured-avatar background decode",
            cold: cold,
            samples: decodeSamples
        )
        let decoded = try XCTUnwrap(latest)
        XCTAssertFalse(decoded.wasDecodedOnMainThread)
        XCTAssertEqual(decoded.size, NSSize(width: 512, height: 512))
        XCTAssertLessThanOrEqual(percentile95(decodeSamples), 0.050)

        var assignmentSamples: [TimeInterval] = []
        for _ in 0 ..< 200 {
            assignmentSamples.append(elapsed {
                _ = decoded.makeImage()
            })
        }
        attachMeasurements(
            "Representative structured-avatar main-actor image assignment",
            samples: assignmentSamples
        )
        XCTAssertLessThanOrEqual(percentile95(assignmentSamples), 0.016)
    }
}

private actor PerformanceAvatarTransport: ForgeAvatarTransport {
    let payload: ForgeAvatarPayload
    private(set) var fetchCount = 0

    init(payload: ForgeAvatarPayload) {
        self.payload = payload
    }

    func fetch(_: ForgeAvatarURL) async throws -> ForgeAvatarPayload {
        fetchCount += 1
        return payload
    }
}

extension GitXPerformanceTests {
    /// The same healthy local inventory is reused across samples. Fixture I/O
    /// and proof collection stay outside the measured capture workload.
    func testWorktreeRepairEvidenceCaptureScaling() throws {
        for count in [8, 32, 128] {
            let fixture = try worktreeCaptureInventory(count: count)
            let proof = try worktreeCaptureProof(fixture)
            let expectedPaths = fixture.records.map { WorktreePaths.canonical($0.path) }
            let repeatedCapture: @MainActor () throws -> [WorktreeRepairTarget] = {
                try fixture.records.map {
                    try WorktreeLinkInspector.captureRepairTarget($0, at: $0.path, commonDirectory: fixture.common.path)
                }
            }
            let indexedCapture: @MainActor () throws -> WorktreeRepairScope = {
                try WorktreeLinkInspector.captureRepairScope(records: fixture.records, commonDirectory: fixture.common.path)
            }
            XCTAssertEqual(try repeatedCapture().map(\.path), expectedPaths)
            XCTAssertEqual(try indexedCapture().targets.map(\.path), expectedPaths)
            var repeatedSamples: [TimeInterval] = []
            var indexedSamples: [TimeInterval] = []
            for sample in 0 ..< 5 {
                var targets: [WorktreeRepairTarget] = []
                var scope: WorktreeRepairScope?
                let measureRepeated: @MainActor () throws -> TimeInterval = {
                    let duration = try self.elapsedThrowing { targets = try repeatedCapture() }
                    XCTAssertEqual(targets.map(\.path), expectedPaths)
                    XCTAssertEqual(Set(targets.map(\.administrativePath)).count, count)
                    return duration
                }
                let measureIndexed: @MainActor () throws -> TimeInterval = {
                    let duration = try self.elapsedThrowing { scope = try indexedCapture() }
                    let captured = try XCTUnwrap(scope)
                    XCTAssertEqual(captured.targets.map(\.path), expectedPaths)
                    XCTAssertEqual(Set(captured.targets.map(\.administrativePath)).count, count)
                    XCTAssertFalse(captured.requiresReclaim)
                    XCTAssertTrue(captured.absentLocations.isEmpty)
                    return duration
                }
                // Alternate the pair order so warm filesystem caches do not
                // consistently benefit one capture path.
                if sample.isMultiple(of: 2) {
                    try repeatedSamples.append(measureRepeated())
                    try indexedSamples.append(measureIndexed())
                } else {
                    try indexedSamples.append(measureIndexed())
                    try repeatedSamples.append(measureRepeated())
                }
            }
            XCTAssertEqual(try worktreeCaptureProof(fixture), proof)
            attachMeasurements("Worktree repeated target capture: \(count) registrations", samples: repeatedSamples)
            attachMeasurements("Worktree indexed scope capture: \(count) registrations", samples: indexedSamples)
        }
    }

    private struct WorktreeCaptureInventory {
        let common: URL
        let records: [GitWorktree]
    }

    private func worktreeCaptureInventory(count: Int) throws -> WorktreeCaptureInventory {
        let root = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("gitx-worktree-capture-performance-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let common = root.appendingPathComponent("main/.git")
        var records: [GitWorktree] = []
        for index in 0 ..< count {
            let name = "topic-\(index)"
            let administrative = common.appendingPathComponent("worktrees/\(name)")
            let checkout = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: administrative, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            try Data((checkout.appendingPathComponent(".git").path + "\n").utf8).write(to: administrative.appendingPathComponent("gitdir"))
            try Data("../..\n".utf8).write(to: administrative.appendingPathComponent("commondir"))
            try Data(("ref: refs/heads/" + name + "\n").utf8).write(to: administrative.appendingPathComponent("HEAD"))
            try Data(("gitdir: " + administrative.path + "\n").utf8).write(to: checkout.appendingPathComponent(".git"))
            records.append(GitWorktree(path: checkout.path, head: String(repeating: "a", count: 40), branchRefName: "refs/heads/" + name))
        }
        return WorktreeCaptureInventory(common: common, records: records)
    }

    private func worktreeCaptureProof(_ fixture: WorktreeCaptureInventory) throws -> [Data] {
        try fixture.records.flatMap { record in
            let checkout = URL(fileURLWithPath: record.path)
            let administrative = fixture.common.appendingPathComponent("worktrees/" + checkout.lastPathComponent)
            return try ([checkout.appendingPathComponent(".git")]
                + ["gitdir", "commondir", "HEAD"].map { administrative.appendingPathComponent($0) })
                .map { try Data(contentsOf: $0) }
        }
    }
}
