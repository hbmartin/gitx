import AppKit
import CryptoKit
import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaUI
@testable import GitX
import GitXCore
import XCTest

/// The Flow tab's review preferences, its View ▸ Flow Review commands, and copying and exporting its report.
@MainActor
// swift6-safety-justification: XCTest's nonisolated setup and teardown enter MainActor synchronously; every fixture and preference access stays on main.
final class HistoryFlowReviewTests: XCTestCase, @unchecked Sendable {
    private static let base = RevisionIdentity("58b966582ddd632593afb6101a147740c244ec89")
    private static let target = RevisionIdentity("39d18d4b9960adf8bf01026a5471c98d62fa3f64")
    private static let preferenceKeys = [
        ApplicationPreferenceKey.historyFlowPresentation,
        .historyFlowSliceDirection,
        .historyFlowNoiseLevel,
        .historyFlowGroupsByConcern,
        .historyFlowExportFormat,
        .historyFlowCollapsesUnchanged,
        .historyFlowShowsCoverage,
        .historyFlowUncommittedScope,
    ].map(\.rawValue)

    private var savedPreferences: [String: Any] = [:]
    private var savedChooser: (@MainActor (NSSavePanel, NSWindow, @escaping @MainActor (URL?) -> Void) -> Void)?
    private var savedCoverageChooser: (@MainActor (NSOpenPanel, NSWindow, @escaping @MainActor (URL?) -> Void) -> Void)?
    private var window: NSWindow?
    private var temporaryDirectory: URL?

    private var defaults: UserDefaults {
        ApplicationComposition.shared.applicationPreferences.userDefaults
    }

    override nonisolated func setUpWithError() throws {
        try super.setUpWithError()
        // swift6-safety-justification: App-hosted XCTest invokes setup on the main thread, where the preferences, chooser and AppKit fixtures are MainActor-isolated.
        try MainActor.assumeIsolated { try prepareFixture() }
    }

    override nonisolated func tearDownWithError() throws {
        // swift6-safety-justification: App-hosted XCTest invokes teardown on the main thread, where the window and restored preferences are MainActor-isolated.
        MainActor.assumeIsolated { removeFixture() }
        try super.tearDownWithError()
    }

    private func prepareFixture() throws {
        for key in Self.preferenceKeys {
            if let value = defaults.object(forKey: key) {
                savedPreferences[key] = value
            }
            defaults.removeObject(forKey: key)
        }
        savedChooser = FlowDeltaAdapterView.chooseExportDestination
        savedCoverageChooser = FlowDeltaAdapterView.chooseCoverageFile
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitXFlowReview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectory = directory
    }

    private func removeFixture() {
        for key in Self.preferenceKeys {
            defaults.removeObject(forKey: key)
            if let value = savedPreferences[key] {
                defaults.set(value, forKey: key)
            }
        }
        if let savedChooser {
            FlowDeltaAdapterView.chooseExportDestination = savedChooser
        }
        if let savedCoverageChooser {
            FlowDeltaAdapterView.chooseCoverageFile = savedCoverageChooser
        }
        window?.close()
        window = nil
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    // MARK: Preferences

    func testSavedPreferencesApplyToTheNextReportWithoutBeingSavedAgain() throws {
        GitX.ApplicationSettings.historyFlowReviewPreferences = HistoryFlowReviewPreferences(
            presentation: .calls,
            slice: nil,
            noise: .hideFormatting,
            groupsByConcern: true,
            exportFormat: .json,
            collapsesUnchanged: true,
            showsCoverage: true
        )
        let adapter = try makeAdapter()

        try adapter.display(Self.report())

        let state = adapter.reviewView.state
        XCTAssertEqual(state.presentation, .calls)
        XCTAssertNil(state.slice)
        XCTAssertEqual(state.noise, .hideFormatting)
        XCTAssertTrue(state.groupsByConcern)
        XCTAssertEqual(state.collapsesUnchanged, true)
        XCTAssertEqual(state.showsCoverage, true, "The coverage choice holds though this review has no coverage")
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowPresentation"), "calls")
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowExportFormat"), "json", "Applying preferences never rewrites them")
        try attachScreenshot(of: adapter, named: "Flow review with saved preferences (Calls, grouped)")
    }

    func testCollapsingAndCoverageChoicesAreSavedForTheNextReview() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())
        XCTAssertNil(adapter.reviewView.state.collapsesUnchanged, "Nothing is collapsed by default")
        XCTAssertNil(adapter.reviewView.state.showsCoverage, "Coverage marks are off by default")

        adapter.flowDeltaReviewView(adapter.reviewView, didChoose: .collapseUnchanged(true))
        adapter.flowDeltaReviewView(adapter.reviewView, didChoose: .showCoverage(true))

        XCTAssertEqual(defaults.object(forKey: "PBHistoryFlowCollapsesUnchanged") as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: "PBHistoryFlowShowsCoverage") as? Bool, true)
        let firstWindow = window
        defer { firstWindow?.close() }
        let next = try makeAdapter()
        try next.display(Self.report())
        XCTAssertEqual(next.reviewView.state.collapsesUnchanged, true)
        XCTAssertEqual(next.reviewView.state.showsCoverage, true)

        adapter.flowDeltaReviewView(adapter.reviewView, didChoose: .collapseUnchanged(false))
        XCTAssertEqual(defaults.object(forKey: "PBHistoryFlowCollapsesUnchanged") as? Bool, false)
    }

    func testASavedSliceIsDrawnFromTheNextSelectedNodeAndKeptUntilThen() throws {
        GitX.ApplicationSettings.historyFlowReviewPreferences = HistoryFlowReviewPreferences(
            presentation: .delta,
            slice: .backward,
            noise: .hideCosmetic,
            groupsByConcern: false,
            exportFormat: .markdown
        )
        let adapter = try makeAdapter()
        try adapter.display(Self.report())
        XCTAssertNil(adapter.reviewView.state.slice, "No slice is drawn before a node is selected")
        XCTAssertFalse(validate(.slice(.backward), in: adapter, checked: false))
        try selectSourceNode(in: adapter)
        XCTAssertEqual(adapter.reviewView.state.slice, .backward, "The saved slice is drawn from the selected node")
        XCTAssertTrue(validate(.slice(.backward), in: adapter, checked: true))
        try attachScreenshot(of: adapter, named: "Flow review draws the saved backward slice")

        try adapter.display(Self.report())
        adapter.performHistoryFlowCommand(menuItem(for: .noise(.showAll)))
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowNoiseLevel"), "show-all")
        XCTAssertEqual(
            defaults.string(forKey: "PBHistoryFlowSliceDirection"),
            "backward",
            "A choice made before any node is selected keeps the saved slice"
        )
    }

    func testMissingPreferencesHideCosmeticNoiseAndOfferToShowIt() throws {
        let adapter = try makeAdapter()

        try adapter.display(Self.report())

        XCTAssertEqual(adapter.reviewView.state.noise, .hideCosmetic)
        XCTAssertEqual(adapter.reviewView.state.presentation, .delta)
        XCTAssertGreaterThan(adapter.reviewView.hiddenNoiseCount, 0, "The parenthesized condition is cosmetic noise")
        XCTAssertNil(defaults.object(forKey: "PBHistoryFlowNoiseLevel"), "Defaults are not written until the user chooses")
        try attachScreenshot(of: adapter, named: "Flow review defaults hide cosmetic noise")
    }

    func testEmbeddedChoicesPersistAndSavedSliceIsRestoredAfterReturningToDelta() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())
        try selectSourceNode(in: adapter)
        let slice = try XCTUnwrap(control(NSButton.self, "FlowDelta.Review.Slice", in: adapter))
        slice.performClick(nil)
        let direction = try XCTUnwrap(adapter.reviewView.state.slice)
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowSliceDirection"), direction == .forward ? "forward" : "backward")

        let group = try XCTUnwrap(control(NSButton.self, "FlowDelta.Review.GroupByConcern", in: adapter))
        group.performClick(nil)
        XCTAssertTrue(defaults.bool(forKey: "PBHistoryFlowGroupsByConcern"))
        adapter.reviewView.setPresentation(.calls)
        XCTAssertNil(adapter.reviewView.state.slice)
        adapter.reviewView.setPresentation(.delta)
        try selectSourceNode(in: adapter)
        XCTAssertEqual(adapter.reviewView.state.slice, direction)
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowSliceDirection"), direction == .forward ? "forward" : "backward")
    }

    func testUserChangesInTheReviewAreRemembered() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())

        let noise = try XCTUnwrap(control(NSPopUpButton.self, "FlowDelta.Review.Noise", in: adapter.reviewView))
        noise.selectItem(at: 0)
        XCTAssertTrue(noise.sendAction(noise.action, to: noise.target))
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowNoiseLevel"), "show-all")

        let presentation = try XCTUnwrap(control(NSSegmentedControl.self, "FlowDelta.Review.Presentation", in: adapter.reviewView))
        presentation.selectedSegment = 1
        XCTAssertTrue(presentation.sendAction(presentation.action, to: presentation.target))
        XCTAssertEqual(adapter.reviewView.state.presentation, .beforeAfter)
        XCTAssertEqual(GitX.ApplicationSettings.historyFlowReviewPreferences.presentation, .beforeAfter)
    }

    func testNavigationInAnOlderWindowPreservesTheOtherWindowsChoices() throws {
        let first = try makeAdapter()
        let firstWindow = try XCTUnwrap(window)
        defer { firstWindow.close() }
        let second = try makeAdapter()
        let report = try Self.report()
        first.display(report)
        second.display(report)
        first.performHistoryFlowCommand(menuItem(for: .presentation(.calls)))

        try selectSourceNode(in: second)
        second.performHistoryFlowCommand(menuItem(for: .noise(.showAll)))

        XCTAssertEqual(second.reviewView.state.presentation, .delta)
        XCTAssertEqual(GitX.ApplicationSettings.historyFlowReviewPreferences.presentation, .calls)
        XCTAssertEqual(GitX.ApplicationSettings.historyFlowReviewPreferences.noise, .showAll)
    }

    // MARK: Menu commands

    func testFlowReviewMenuIsDisabledWithoutAReport() throws {
        let adapter = try makeAdapter()
        for command in HistoryFlowCommand.all {
            let item = menuItem(for: command)
            XCTAssertFalse(adapter.validateMenuItem(item), "\(command)")
            XCTAssertEqual(item.state, .off)
        }
        let unknown = menuItem(for: .exportReport)
        unknown.tag = 999
        XCTAssertFalse(adapter.validateMenuItem(unknown), "A Flow Review item with an unknown tag is disabled")
        let inherited = NSMenuItem(title: "Print…", action: #selector(NSView.printView(_:)), keyEquivalent: "")
        XCTAssertTrue(adapter.validateMenuItem(inherited), "Other actions keep AppKit's default")
    }

    func testFlowReviewMenuReflectsTheReview() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())

        XCTAssertTrue(validate(.presentation(.delta), in: adapter, checked: true))
        XCTAssertTrue(validate(.presentation(.calls), in: adapter, checked: false))
        XCTAssertFalse(validate(.slice(.forward), in: adapter, checked: false), "A slice needs a selected node")
        try selectSourceNode(in: adapter)
        XCTAssertTrue(validate(.slice(.forward), in: adapter, checked: false))
        XCTAssertTrue(validate(.noise(.hideCosmetic), in: adapter, checked: true))
        XCTAssertTrue(validate(.noise(.showAll), in: adapter, checked: false))
        XCTAssertTrue(validate(.toggleGroupByConcern, in: adapter, checked: false))
        XCTAssertTrue(validate(.startWalkthrough, in: adapter, checked: false))
        XCTAssertFalse(validate(.nextWalkthroughStep, in: adapter, checked: false))
        XCTAssertFalse(validate(.previousWalkthroughStep, in: adapter, checked: false))
        XCTAssertTrue(validate(.copyReport(.markdown), in: adapter, checked: false))
        XCTAssertTrue(validate(.exportReport, in: adapter, checked: false))
    }

    func testMenuCommandsDriveTheReviewAndAreRemembered() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())

        adapter.performHistoryFlowCommand(menuItem(for: .noise(.showAll)))
        XCTAssertEqual(adapter.reviewView.state.noise, .showAll)
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowNoiseLevel"), "show-all")

        try selectSourceNode(in: adapter)
        adapter.performHistoryFlowCommand(menuItem(for: .slice(.forward)))
        XCTAssertEqual(adapter.reviewView.state.slice, .forward)
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowSliceDirection"), "forward")
        adapter.performHistoryFlowCommand(menuItem(for: .slice(.forward)))
        XCTAssertNil(adapter.reviewView.state.slice, "Choosing the checked slice again hides it")
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowSliceDirection"), "none")

        adapter.performHistoryFlowCommand(menuItem(for: .toggleGroupByConcern))
        XCTAssertTrue(adapter.reviewView.state.groupsByConcern)
        XCTAssertEqual(defaults.object(forKey: "PBHistoryFlowGroupsByConcern") as? Bool, true)

        adapter.performHistoryFlowCommand(menuItem(for: .presentation(.beforeAfter)))
        XCTAssertEqual(adapter.reviewView.state.presentation, .beforeAfter)
        XCTAssertEqual(defaults.string(forKey: "PBHistoryFlowPresentation"), "before-after")
        XCTAssertFalse(validate(.slice(.forward), in: adapter, checked: false), "Slices need the delta graph")

        adapter.performHistoryFlowCommand(menuItem(for: .presentation(.delta)))
        adapter.performHistoryFlowCommand(menuItem(for: .startWalkthrough))
        XCTAssertEqual(adapter.reviewView.state.walkthroughStep, 0)
        XCTAssertFalse(validate(.startWalkthrough, in: adapter, checked: false))
        XCTAssertFalse(validate(.previousWalkthroughStep, in: adapter, checked: false))
        let steps = adapter.reviewView.activeWalkthroughSteps.count
        XCTAssertGreaterThan(steps, 1)
        adapter.performHistoryFlowCommand(menuItem(for: .nextWalkthroughStep))
        XCTAssertEqual(adapter.reviewView.state.walkthroughStep, 1)
        XCTAssertTrue(validate(.previousWalkthroughStep, in: adapter, checked: false))
        adapter.performHistoryFlowCommand(menuItem(for: .previousWalkthroughStep))
        XCTAssertEqual(adapter.reviewView.state.walkthroughStep, 0)
        try attachScreenshot(of: adapter, named: "Flow review walkthrough from the menu")

        let stale = NSMenuItem(title: "Unknown", action: #selector(FlowDeltaAdapterView.performHistoryFlowCommand(_:)), keyEquivalent: "")
        stale.tag = 999
        adapter.performHistoryFlowCommand(stale)
        XCTAssertEqual(adapter.reviewView.state.walkthroughStep, 0, "An unknown tag changes nothing")
    }

    func testOverlayZoomAndWalkthroughCommandsDriveTheReview() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())

        XCTAssertTrue(validate(.toggleCollapseUnchanged, in: adapter, checked: false))
        adapter.performHistoryFlowCommand(menuItem(for: .toggleCollapseUnchanged))
        XCTAssertEqual(adapter.reviewView.state.collapsesUnchanged, true)
        XCTAssertEqual(defaults.object(forKey: "PBHistoryFlowCollapsesUnchanged") as? Bool, true)
        XCTAssertTrue(validate(.toggleCollapseUnchanged, in: adapter, checked: true))
        XCTAssertFalse(validate(.toggleShowCoverage, in: adapter, checked: false), "Nothing loaded covers this review")
        XCTAssertTrue(validate(.loadCoverage, in: adapter, checked: false))
        XCTAssertFalse(validate(.clearCoverage, in: adapter, checked: false))

        adapter.performHistoryFlowCommand(menuItem(for: .zoomToActualSize))
        XCTAssertEqual(adapter.reviewView.graphMagnification, 1, accuracy: 0.001)
        adapter.performHistoryFlowCommand(menuItem(for: .zoomIn))
        XCTAssertGreaterThan(adapter.reviewView.graphMagnification, 1)
        adapter.performHistoryFlowCommand(menuItem(for: .zoomToActualSize))
        adapter.performHistoryFlowCommand(menuItem(for: .zoomOut))
        XCTAssertLessThan(adapter.reviewView.graphMagnification, 1)
        adapter.performHistoryFlowCommand(menuItem(for: .zoomToFit))
        XCTAssertTrue(validate(.zoomToFit, in: adapter, checked: false))

        XCTAssertFalse(validate(.endWalkthrough, in: adapter, checked: false))
        adapter.performHistoryFlowCommand(menuItem(for: .startWalkthrough))
        XCTAssertEqual(adapter.reviewView.state.walkthroughStep, 0)
        XCTAssertTrue(validate(.endWalkthrough, in: adapter, checked: false))
        adapter.performHistoryFlowCommand(menuItem(for: .endWalkthrough))
        XCTAssertNil(adapter.reviewView.state.walkthroughStep)
        XCTAssertFalse(validate(.uncommittedScope(.all), in: adapter, checked: false), "A commit has no uncommitted scope")
    }

    /// The Paths pop-up lists the displayed function's changed paths once the
    /// adapter supplies them, after each report and noise change.
    func testThePathsOverlayIsSuppliedForTheReportOnScreen() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report(includingOtherFunctions: false))
        let paths = try XCTUnwrap(control(NSPopUpButton.self, "FlowDelta.Review.Paths", in: adapter))

        XCTAssertTrue(waitUntil { paths.isEnabled && paths.numberOfItems > 1 }, "Paths: \(paths.itemTitles)")
        XCTAssertEqual(paths.itemTitles.first, "Paths")
        let hidingCosmeticNoise = paths.numberOfItems

        // The menu changes the noise level as the host, which FlowDelta does not report back, so GitX supplies
        // the paths again: the path through the parenthesized condition appears and disappears with it.
        adapter.performHistoryFlowCommand(menuItem(for: .noise(.showAll)))
        XCTAssertTrue(
            waitUntil { paths.numberOfItems == hidingCosmeticNoise + 1 },
            "Paths after Show All: \(paths.itemTitles), at Hide Cosmetic \(hidingCosmeticNoise) items"
        )
        try attachScreenshot(of: adapter, named: "Flow review with changed paths")
        adapter.performHistoryFlowCommand(menuItem(for: .noise(.hideCosmetic)))
        XCTAssertTrue(
            waitUntil { paths.numberOfItems == hidingCosmeticNoise },
            "Paths after Hide Cosmetic: \(paths.itemTitles)"
        )
    }

    // MARK: Coverage

    /// Coverage loaded for the window applies to a changed file whose text is
    /// the one it was loaded for, and marks the untested change once shown;
    /// another text of the file has unknown coverage, which the banner explains.
    func testLoadedCoverageAppliesToTheTextItWasLoadedFor() throws {
        // The adapter finds no repository without a History window; the Debug seam gives it the checkout.
        #if DEBUG
            let adapter = try makeAdapter()
            let report = try Self.report()
            adapter.display(report)
            let directory = try XCTUnwrap(temporaryDirectory)
            let shown = try XCTUnwrap(report.files.first?.comparison.new?.text)
            // The working tree the tests ran holds the text under review.
            let checkout = try makeCheckout(in: directory, files: ["Shipping.swift": shown])
            adapter.coverageWorkingDirectoryForTesting = checkout
            let tracefile = directory.appendingPathComponent("coverage.info")
            // shippingTotal's new lines 1-8; its guard on line 2 never ran.
            let lines = (1 ... 8).map { "DA:\($0),\($0 == 2 ? 0 : 1)" }.joined(separator: "\n")
            try "TN:\nSF:\(checkout.path)/Shipping.swift\n\(lines)\nend_of_record\n".write(
                to: tracefile, atomically: true, encoding: .utf8
            )
            FlowDeltaAdapterView.chooseCoverageFile = { _, _, completion in completion(tracefile) }

            adapter.performHistoryFlowCommand(menuItem(for: .loadCoverage))

            XCTAssertTrue(waitUntil { adapter.loadedCoverage != nil }, "The coverage was not loaded")
            XCTAssertEqual(adapter.loadedCoverage?.fileName, "coverage.info")
            XCTAssertEqual(
                adapter.loadedCoverage?.bound.binding.states,
                ["Shipping.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: shown))]
            )
            let toggle = try XCTUnwrap(control(NSButton.self, "FlowDelta.Review.Coverage", in: adapter))
            XCTAssertTrue(waitUntil { toggle.isEnabled }, "FlowDelta enables its toggle once the coverage matches the review")
            XCTAssertTrue(validate(.clearCoverage, in: adapter, checked: false))
            XCTAssertTrue(validate(.toggleShowCoverage, in: adapter, checked: false))
            adapter.performHistoryFlowCommand(menuItem(for: .toggleShowCoverage))
            XCTAssertEqual(adapter.reviewView.state.showsCoverage, true)
            XCTAssertEqual(defaults.object(forKey: "PBHistoryFlowShowsCoverage") as? Bool, true)
            XCTAssertTrue(waitUntil { toggle.title.contains("untested") }, "Coverage button: \(toggle.title)")
            try attachScreenshot(of: adapter, named: "Flow review with loaded coverage")

            // Another text of Shipping.swift is not what the tests ran.
            try adapter.display(Self.report(includingOtherFunctions: false))
            let banner = try XCTUnwrap(control(NSTextField.self, "History.Flow.Diagnostics", in: adapter))
            let unknown = "Shipping.swift: its text differs from the file the coverage was loaded for."
            XCTAssertTrue(
                waitUntil { !toggle.isEnabled && banner.stringValue.contains(unknown) && !banner.isHiddenOrHasHiddenAncestor },
                "Banner: \(banner.stringValue)"
            )
            XCTAssertFalse(validate(.toggleShowCoverage, in: adapter, checked: true), "The saved choice stays checked")
            try attachScreenshot(of: adapter, named: "Flow review with unknown coverage")

            adapter.performHistoryFlowCommand(menuItem(for: .clearCoverage))
            XCTAssertNil(adapter.loadedCoverage)
            XCTAssertTrue(waitUntil { banner.isHiddenOrHasHiddenAncestor }, "Clearing the coverage removes its notes: \(banner.stringValue)")
        #else
            throw XCTSkip("The coverage working directory seam exists only in Debug.")
        #endif
    }

    /// A coverage file is read within its bounds and bound to the working tree's files: a Go profile through each
    /// file's nearest go.mod, LCOV under the checkout, each file with the text its tests ran unless it changed
    /// after the coverage was written.
    func testCoverageFilesAreBoundedParsedAndBoundToTheirWorkingTree() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let cart = "package shop\n\nfunc Cart() int { return 1 }\n"
        let checkout = try makeCheckout(in: directory, files: [
            "go.mod": "module example.com/shop // the root module\n",
            "cart.go": cart,
            "tools/go.mod": "module example.com/tools\n",
            "tools/lint/lint.go": "package lint\n\nfunc Lint() int { return 2 }\n",
            // Two modules that declare one path, so two files share the coverage path example.com/dup/pkg/a.go.
            "dup/go.mod": "module example.com/dup\n",
            "dup/pkg/a.go": "package pkg\n\nfunc A() int { return 1 }\n",
            "dup/copy/go.mod": "module example.com/dup\n",
            "dup/copy/pkg/a.go": "package pkg\n\nfunc A() int { return 2 }\n",
            "a.swift": "let a = 1\n",
            "b.swift": "let b = 1\n",
        ])
        let git = URL(fileURLWithPath: "/usr/bin/git")
        let profile = directory.appendingPathComponent("cover.out")
        try """
        mode: set
        example.com/shop/cart.go:3.18,3.30 1 1
        example.com/tools/lint/lint.go:3.18,3.30 1 0
        example.com/shop/gone.go:1.1,2.2 1 1
        example.com/dup/pkg/a.go:3.16,3.28 1 1

        """.write(to: profile, atomically: true, encoding: .utf8)
        let tracefile = directory.appendingPathComponent("lcov.info")
        try "SF:\(checkout.path)/a.swift\nDA:1,1\nend_of_record\nSF:\(checkout.path)/b.swift\nDA:1,1\nend_of_record\n"
            .write(to: tracefile, atomically: true, encoding: .utf8)
        // b.swift changed after the coverage was written.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)],
            ofItemAtPath: checkout.appendingPathComponent("b.swift").path
        )
        let binary = directory.appendingPathComponent("binary.info")
        try Data([0xFF, 0xFE, 0x00]).write(to: binary)
        let malformed = directory.appendingPathComponent("malformed.info")
        try "SF:a.swift\nDA:one,two\nend_of_record\n".write(to: malformed, atomically: true, encoding: .utf8)
        // Sparse, so it takes no room on disk.
        let oversized = directory.appendingPathComponent("oversized.info")
        XCTAssertTrue(FileManager.default.createFile(atPath: oversized.path, contents: nil))
        let handle = try FileHandle(forWritingTo: oversized)
        try handle.truncate(atOffset: UInt64(HistoryFlowCoveragePolicy.maximumBytes + 1))
        try handle.close()

        let go = try await FlowDeltaAdapterView.readCoverage(at: profile, workingDirectory: checkout, gitExecutableURL: git)
        let lcov = try await FlowDeltaAdapterView.readCoverage(at: tracefile, workingDirectory: checkout, gitExecutableURL: git)

        XCTAssertEqual(
            go.bound.files.keys.sorted(), ["cart.go", "tools/lint/lint.go"],
            "Nested modules match too, and a coverage path two files share matches neither"
        )
        XCTAssertEqual(go.bound.files["tools/lint/lint.go"]?.lines.first?.hits, 0)
        XCTAssertEqual(go.bound.binding.states["cart.go"], .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: cart)))
        XCTAssertEqual(go.bound.binding.unmatchedCoveragePathCount, 2, "gone.go is in no working tree, and dup's a.go is ambiguous")
        // Once one of the two is deleted, even with the deletion unstaged, the coverage path names only the other.
        try GitXTestGitFixture.run(["add", "dup"], in: checkout)
        try FileManager.default.removeItem(at: checkout.appendingPathComponent("dup/copy/pkg/a.go"))
        let afterDeletion = try await FlowDeltaAdapterView.readCoverage(at: profile, workingDirectory: checkout, gitExecutableURL: git)
        XCTAssertEqual(afterDeletion.bound.files.keys.sorted(), ["cart.go", "dup/pkg/a.go", "tools/lint/lint.go"])
        XCTAssertEqual(afterDeletion.bound.binding.unmatchedCoveragePathCount, 1, "Only gone.go is in no working tree")
        XCTAssertEqual(lcov.bound.files.keys.sorted(), ["a.swift", "b.swift"])
        XCTAssertEqual(lcov.bound.binding.states["a.swift"], .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: "let a = 1\n")))
        XCTAssertEqual(lcov.bound.binding.states["b.swift"], .modifiedAfterCoverage)
        XCTAssertEqual(lcov.bound.binding.unmatchedCoveragePathCount, 0)
        let failures: [(URL, URL?, CoverageParseLimits?, String?)] = [
            (binary, checkout, nil, "It is not UTF-8 text."),
            (oversized, checkout, nil, "It is larger than 64 MB."),
            (malformed, checkout, nil, nil),
            (directory.appendingPathComponent("missing.info"), checkout, nil, nil),
            (tracefile, nil, nil, "This window has no working tree to match it with."),
            (profile, checkout, CoverageParseLimits(maximumEntries: 1), nil),
        ]
        for (url, workingDirectory, limits, reason) in failures {
            do {
                _ = try await FlowDeltaAdapterView.readCoverage(
                    at: url, workingDirectory: workingDirectory, gitExecutableURL: git,
                    limits: limits ?? CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
                )
                XCTFail("\(url.lastPathComponent) loaded")
            } catch let error as HistoryFlowCoverageLoadError {
                XCTAssertEqual(error.errorDescription, "Could not load coverage from “\(url.lastPathComponent)”.")
                if let reason {
                    XCTAssertEqual(error.failureReason, reason)
                } else {
                    XCTAssertFalse(error.reason.isEmpty)
                }
                if limits != nil {
                    XCTAssertTrue(error.reason.contains("limit"), error.reason)
                }
            }
        }
    }

    /// Coverage judges the file it read, not whatever its path names afterwards: a file already newer than its
    /// coverage stays so when an editor's save replaces it with an older one, or removes it, while GitX reads it.
    /// A symbolic link has no time of its own to judge, so its coverage is unknown.
    func testCoverageJudgesTheFileItReadNotWhatItsPathNamesLater() async throws {
        #if DEBUG
            let directory = try XCTUnwrap(temporaryDirectory)
            let checkout = try makeCheckout(in: directory, files: ["a.swift": "let a = 1\n", "b.swift": "let b = 1\n"])
            try FileManager.default.createSymbolicLink(
                atPath: checkout.appendingPathComponent("link.swift").path, withDestinationPath: "a.swift"
            )
            let tracefile = directory.appendingPathComponent("lcov.info")
            try ["a.swift", "b.swift", "link.swift"]
                .map { "SF:\(checkout.path)/\($0)\nDA:1,1\nend_of_record\n" }.joined()
                .write(to: tracefile, atomically: true, encoding: .utf8)
            let written = try XCTUnwrap(tracefile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            for name in ["a.swift", "b.swift"] {
                try FileManager.default.setAttributes(
                    [.modificationDate: written.addingTimeInterval(60)],
                    ofItemAtPath: checkout.appendingPathComponent(name).path
                )
            }
            HistoryFlowRevisionProvider.afterCoverageReadForTesting.withLock {
                $0 = { url in
                    switch url.lastPathComponent {
                    case "a.swift":
                        // An atomic save puts a file older than the coverage at the path.
                        let replacement = url.deletingLastPathComponent().appendingPathComponent(".a.swift.saving")
                        try? "let a = 1\n".write(to: replacement, atomically: false, encoding: .utf8)
                        try? FileManager.default.setAttributes(
                            [.modificationDate: written.addingTimeInterval(-3600)], ofItemAtPath: replacement.path
                        )
                        _ = rename(replacement.path, url.path)
                    case "b.swift":
                        try? FileManager.default.removeItem(at: url)
                    default:
                        break
                    }
                }
            }
            defer { HistoryFlowRevisionProvider.afterCoverageReadForTesting.withLock { $0 = nil } }

            let lcov = try await FlowDeltaAdapterView.readCoverage(
                at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
            )

            XCTAssertEqual(lcov.bound.files.keys.sorted(), ["a.swift", "b.swift", "link.swift"])
            XCTAssertEqual(
                lcov.bound.binding.states["a.swift"], .modifiedAfterCoverage,
                "The replacement's older time does not vouch for the newer bytes read"
            )
            XCTAssertEqual(lcov.bound.binding.states["b.swift"], .modifiedAfterCoverage, "Removing the file read changes nothing")
            XCTAssertEqual(lcov.bound.binding.states["link.swift"], .unverifiable)
        #else
            throw XCTSkip("The coverage read seam exists only in Debug.")
        #endif
    }

    /// GitX binds coverage to exact repository paths, so FlowDelta gives no file coverage by suffix that GitX
    /// withheld: src/foo.swift's text is not the one its coverage was loaded for, and vendor/src/foo.swift's
    /// coverage, its only change being a deleted function, is not supplied, as there is no change on its target
    /// side for coverage to speak for. src/bar.swift's coverage applies, and is noted as unverified.
    func testCoverageWithheldFromAFileIsNotGivenToItBySuffix() async throws {
        let vendorNew = "func kept() -> Int {\n    1\n}\n"
        let fooOld = "func total(_ a: Int) -> Int {\n    return a\n}\n"
        let fooNew = "func total(_ a: Int) -> Int {\n    let b = a + 1\n    return b\n}\n"
        let barNew = "func sum(_ a: Int) -> Int {\n    let c = a + 2\n    return c\n}\n"
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: Self.base,
            target: Self.target,
            files: [
                FileComparison(
                    old: SourceSnapshot(
                        path: "vendor/src/foo.swift", revision: Self.base, language: .swift,
                        text: vendorNew + "\nfunc gone() -> Int {\n    2\n}\n"
                    ),
                    new: SourceSnapshot(path: "vendor/src/foo.swift", revision: Self.target, language: .swift, text: vendorNew)
                ),
                FileComparison(
                    old: SourceSnapshot(path: "src/foo.swift", revision: Self.base, language: .swift, text: fooOld),
                    new: SourceSnapshot(path: "src/foo.swift", revision: Self.target, language: .swift, text: fooNew)
                ),
                FileComparison(
                    old: SourceSnapshot(
                        path: "src/bar.swift", revision: Self.base, language: .swift,
                        text: "func sum(_ a: Int) -> Int {\n    return a\n}\n"
                    ),
                    new: SourceSnapshot(path: "src/bar.swift", revision: Self.target, language: .swift, text: barNew)
                ),
            ]
        ))
        let records = (0 ..< 4).map { LineCoverage(line: $0, hits: 1) }
        let loaded = HistoryFlowLoadedCoverage(
            bound: HistoryFlowBoundCoverage(
                files: [
                    "vendor/src/foo.swift": FileCoverage(path: "vendor/src/foo.swift", lines: records),
                    "src/foo.swift": FileCoverage(path: "src/foo.swift", lines: records),
                    "src/bar.swift": FileCoverage(path: "src/bar.swift", lines: records),
                ],
                binding: HistoryFlowCoverageBinding(
                    states: [
                        "vendor/src/foo.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: vendorNew)),
                        "src/foo.swift": .loaded(fingerprint: "the text its tests ran"),
                        "src/bar.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: barNew)),
                    ],
                    unmatchedCoveragePathCount: 0
                )
            ),
            fileName: "coverage.info"
        )

        let overlays = await FlowDeltaAdapterView.overlays(for: report, noise: .showAll, coverage: loaded)

        let coverage = try XCTUnwrap(overlays.coverage, "src/bar.swift's coverage is supplied")
        XCTAssertEqual(coverage.files.map(\.path), ["src/bar.swift"], "No changed file takes vendor's coverage by suffix")
        let fooNodes = coverage.functions.filter { $0.path == "src/foo.swift" }.flatMap(\.nodes)
        XCTAssertFalse(fooNodes.isEmpty)
        XCTAssertEqual(Set(fooNodes.map(\.status)).subtracting([.notApplicable]), [.unknown])
        XCTAssertTrue(
            overlays.coverageNotes.contains("src/foo.swift: its text differs from the file the coverage was loaded for."),
            "\(overlays.coverageNotes)"
        )
        XCTAssertEqual(
            overlays.coverageNotes.last?.hasPrefix("Coverage from “coverage.info” is unverified for 1 changed file"),
            true,
            "\(overlays.coverageNotes)"
        )
    }

    /// Line checksums say which text a file's tests did not run, never that they ran this one: lcov records them
    /// only for instrumented lines, so an edit to another line, such as a type alias, leaves every checksum
    /// agreeing. A file with a line that differs has unknown coverage, though it was edited before the coverage was
    /// written, and the first line that differs is named. Every other file, stamped or not, applies only when it
    /// was not modified after the coverage was written. A record merged from a stamped and an unstamped section
    /// keeps the stamp but not the vouching: its file is still checked by time.
    func testLineChecksumsOnlyRejectAndEveryOtherFileIsCheckedByTime() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: [
            "Agrees.swift": "let a = 1\nlet b = 2\n",
            "Edited.swift": "let e = 10\nlet f = 2\n",
            "Unstamped.swift": "let u = 1\n",
            "Retyped.swift": "typealias Count = Int8\nlet c: Count = 1\n",
            "Merged.swift": "let m = 1\n",
        ])
        func checksum(_ line: String) -> String {
            Data(Insecure.MD5.hash(data: Data(line.utf8))).base64EncodedString().replacingOccurrences(of: "=", with: "")
        }
        // The tests ran Edited.swift with `let e = 1`; it was edited before the coverage was written. They ran
        // Retyped.swift with `typealias Count = Int`, which has no DA record; it was edited afterwards.
        let tracefile = directory.appendingPathComponent("lcov.info")
        try """
        SF:\(checkout.path)/Agrees.swift
        DA:1,1,\(checksum("let a = 1"))
        DA:2,0,\(checksum("let b = 2"))
        end_of_record
        SF:\(checkout.path)/Edited.swift
        DA:1,1,\(checksum("let e = 1"))
        DA:2,1,\(checksum("let f = 2"))
        end_of_record
        SF:\(checkout.path)/Unstamped.swift
        DA:1,1
        end_of_record
        SF:\(checkout.path)/Retyped.swift
        DA:2,1,\(checksum("let c: Count = 1"))
        end_of_record
        SF:\(checkout.path)/Merged.swift
        DA:1,0,\(checksum("let m = 1"))
        end_of_record
        SF:\(checkout.path)/Merged.swift
        DA:1,1
        end_of_record

        """.write(to: tracefile, atomically: true, encoding: .utf8)
        let written = try XCTUnwrap(tracefile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        // Edited.swift is also modified after the coverage was written: the line that differs still decides.
        for (name, offset) in [
            ("Agrees.swift", -60.0), ("Unstamped.swift", -60), ("Edited.swift", 60), ("Retyped.swift", 60),
            ("Merged.swift", 60),
        ] {
            try FileManager.default.setAttributes(
                [.modificationDate: written.addingTimeInterval(offset)],
                ofItemAtPath: checkout.appendingPathComponent(name).path
            )
        }

        let lcov = try await FlowDeltaAdapterView.readCoverage(
            at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(lcov.bound.binding.states, [
            "Agrees.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: "let a = 1\nlet b = 2\n")),
            "Edited.swift": .differsFromCoverage(line: 0),
            "Unstamped.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: "let u = 1\n")),
            "Retyped.swift": .modifiedAfterCoverage,
            "Merged.swift": .modifiedAfterCoverage,
        ])
        XCTAssertEqual(lcov.bound.files["Merged.swift"]?.lines.map(\.hits), [1], "The merged record counts the hit")
    }

    /// Coverage speaks only for changes the review shows: a file whose only change the noise policy hides as
    /// formatting, here a comment added inside a statement, gets none of its coverage, and is neither noted as
    /// unverified nor, when its text differs, as unknown.
    func testCoverageOfAFileWhoseChangesAreHiddenAsNoiseIsNotApplied() async throws {
        let old = "func total(_ a: Int) -> Int {\n    let b = a + 1\n    return b\n}\n"
        let new = "func total(_ a: Int) -> Int {\n    let b = a /* one */ + 1\n    return b\n}\n"
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: Self.base,
            target: Self.target,
            files: ["src/commented.swift", "src/stale.swift"].map { path in
                FileComparison(
                    old: SourceSnapshot(path: path, revision: Self.base, language: .swift, text: old),
                    new: SourceSnapshot(path: path, revision: Self.target, language: .swift, text: new)
                )
            }
        ))
        let records = (0 ..< 4).map { LineCoverage(line: $0, hits: 1) }
        let loaded = HistoryFlowLoadedCoverage(
            bound: HistoryFlowBoundCoverage(
                files: [
                    "src/commented.swift": FileCoverage(path: "src/commented.swift", lines: records),
                    "src/stale.swift": FileCoverage(path: "src/stale.swift", lines: records),
                ],
                binding: HistoryFlowCoverageBinding(
                    states: [
                        "src/commented.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: new)),
                        "src/stale.swift": .loaded(fingerprint: "the text its tests ran"),
                    ],
                    unmatchedCoveragePathCount: 0
                )
            ),
            fileName: "coverage.info"
        )

        let shown = await FlowDeltaAdapterView.overlays(for: report, noise: .showAll, coverage: loaded)
        let hidden = await FlowDeltaAdapterView.overlays(for: report, noise: .hideFormatting, coverage: loaded)

        XCTAssertEqual(shown.coverage?.files.map(\.path), ["src/commented.swift"], "Shown, the formatting change is covered")
        XCTAssertEqual(shown.coverageNotes.first, "Coverage from “coverage.info” is unknown for 1 changed file:")
        XCTAssertTrue(shown.coverageNotes.contains { $0.hasPrefix("src/stale.swift: ") }, "\(shown.coverageNotes)")
        XCTAssertEqual(
            shown.coverageNotes.last,
            HistoryFlowCoverageBinding.notes(fileName: "coverage.info", unknown: [], unmatchedCoveragePathCount: 0, unverifiedFileCount: 1)
                .first
        )
        XCTAssertNil(hidden.coverage, "Hidden, no change needs coverage")
        XCTAssertEqual(hidden.coverageNotes, [])
    }

    /// Coverage under a noise policy names it: a file whose formatting change the policy hides, and whose other
    /// change it shows, gets its coverage in a report that says which policy left changes out.
    func testCoverageUnderANoisePolicyNamesThatPolicy() async throws {
        let path = "src/mixed.swift"
        let old = "func total(_ a: Int) -> Int {\n    let b = a + 1\n    return b\n}\n"
        let new = "func total(_ a: Int) -> Int {\n    let b = a /* one */ + 1\n    return b * 2\n}\n"
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: Self.base,
            target: Self.target,
            files: [FileComparison(
                old: SourceSnapshot(path: path, revision: Self.base, language: .swift, text: old),
                new: SourceSnapshot(path: path, revision: Self.target, language: .swift, text: new)
            )]
        ))
        let loaded = HistoryFlowLoadedCoverage(
            bound: HistoryFlowBoundCoverage(
                files: [path: FileCoverage(path: path, lines: (0 ..< 4).map { LineCoverage(line: $0, hits: 1) })],
                binding: HistoryFlowCoverageBinding(
                    states: [path: .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: new))],
                    unmatchedCoveragePathCount: 0
                )
            ),
            fileName: "coverage.info"
        )

        let overlays = await FlowDeltaAdapterView.overlays(for: report, noise: .hideFormatting, coverage: loaded)

        XCTAssertEqual(overlays.coverage?.files.map(\.path), [path])
        XCTAssertEqual(overlays.coverage?.noise, .hideFormatting)
    }

    /// Coverage applies only where FlowDelta can give a change a status. A file that only adds an empty function,
    /// whose nodes are its entry and exit, gets none, so Coverage stays off and nothing is noted. A file whose
    /// coverage FlowDelta finds stale, here because it records a line past the file's end, has unknown coverage and
    /// is noted so, and only the files FlowDelta took coverage for are unverified.
    func testCoverageAppliesOnlyWhereFlowDeltaCanGiveAChangeAStatus() async throws {
        let old = "func total(_ a: Int) -> Int {\n    return a\n}\n"
        let new = "func total(_ a: Int) -> Int {\n    let b = a + 1\n    return b\n}\n"
        let texts = [
            "src/empty.swift": ("let a = 1\n", "let a = 1\n\nfunc noop() {}\n"),
            "src/past.swift": (old, new),
            "src/fine.swift": (old, new),
        ]
        func report(_ paths: [String]) throws -> RevisionFlowDeltaReport {
            try FlowDeltaAnalyzer().analyze(RevisionComparison(
                base: Self.base,
                target: Self.target,
                files: paths.map { path in
                    FileComparison(
                        old: SourceSnapshot(path: path, revision: Self.base, language: .swift, text: texts[path]?.0 ?? ""),
                        new: SourceSnapshot(path: path, revision: Self.target, language: .swift, text: texts[path]?.1 ?? "")
                    )
                }
            ))
        }
        let fitting = (0 ..< 4).map { LineCoverage(line: $0, hits: 1) }
        let records = [
            "src/empty.swift": fitting,
            "src/past.swift": fitting + [LineCoverage(line: 40, hits: 1)],
            "src/fine.swift": fitting,
        ]
        let loaded = HistoryFlowLoadedCoverage(
            bound: HistoryFlowBoundCoverage(
                files: records.reduce(into: [:]) { files, record in
                    files[record.key] = FileCoverage(path: record.key, lines: record.value)
                },
                binding: HistoryFlowCoverageBinding(
                    states: texts.mapValues { .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: $0.1)) },
                    unmatchedCoveragePathCount: 0
                )
            ),
            fileName: "coverage.info"
        )

        let empty = try await FlowDeltaAdapterView.overlays(for: report(["src/empty.swift"]), noise: .showAll, coverage: loaded)
        let changed = try await FlowDeltaAdapterView.overlays(
            for: report(["src/empty.swift", "src/fine.swift", "src/past.swift"]), noise: .showAll, coverage: loaded
        )

        XCTAssertNil(empty.coverage, "An empty function's entry and exit need no test")
        XCTAssertEqual(empty.coverageNotes, [])
        XCTAssertEqual(changed.coverage?.files.map(\.path), ["src/fine.swift"])
        XCTAssertEqual(
            changed.coverageNotes,
            HistoryFlowCoverageBinding.notes(
                fileName: "coverage.info",
                unknown: [("src/past.swift", .staleCoverage)],
                unmatchedCoveragePathCount: 0,
                unverifiedFileCount: 1
            )
        )
    }

    /// A link to a tracefile, such as one naming a build's latest, gives the write time of the file it names, not
    /// its own: a file edited after that tracefile was written is modified after its coverage, though the link is
    /// newer than the edit.
    func testALinkedTracefileIsAsOldAsTheFileItNames() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["src/a.swift": "let a = 1\n"])
        let tracefile = directory.appendingPathComponent("build-41.info")
        try "SF:src/a.swift\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: tracefile.path)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-1800)],
            ofItemAtPath: checkout.appendingPathComponent("src/a.swift").path
        )
        let latest = directory.appendingPathComponent("latest.info")
        try FileManager.default.createSymbolicLink(atPath: latest.path, withDestinationPath: tracefile.lastPathComponent)

        let lcov = try await FlowDeltaAdapterView.readCoverage(
            at: latest, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(lcov.bound.binding.states, ["src/a.swift": .modifiedAfterCoverage])
        XCTAssertEqual(lcov.fileName, "latest.info")
    }

    /// A coverage file must be a regular file. A named pipe is refused at once rather than waited on for a writer,
    /// and a file written to while it is read has an unknown write time, so every file it applies to is
    /// unverifiable.
    func testACoverageFileThatIsNotARegularFileOrChangesWhileReadIsNotTrusted() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["src/a.swift": "let a = 1\n"])
        let git = URL(fileURLWithPath: "/usr/bin/git")
        let pipe = directory.appendingPathComponent("pipe.info")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        do {
            _ = try await FlowDeltaAdapterView.readCoverage(at: pipe, workingDirectory: checkout, gitExecutableURL: git)
            XCTFail("A named pipe loaded")
        } catch let error as HistoryFlowCoverageLoadError {
            XCTAssertEqual(error.failureReason, "Expected a regular file or symbolic link.")
        }

        let tracefile = directory.appendingPathComponent("lcov.info")
        try "SF:src/a.swift\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3600)],
            ofItemAtPath: checkout.appendingPathComponent("src/a.swift").path
        )
        #if DEBUG
            HistoryFlowRevisionProvider.afterFileBytesReadForTesting.withLock {
                $0 = { url in
                    guard url.lastPathComponent == "lcov.info", let handle = try? FileHandle(forWritingTo: url) else {
                        return
                    }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: Data("SF:src/b.swift\n".utf8))
                    try? handle.close()
                }
            }
            defer { HistoryFlowRevisionProvider.afterFileBytesReadForTesting.withLock { $0 = nil } }

            let changing = try await FlowDeltaAdapterView.readCoverage(
                at: tracefile, workingDirectory: checkout, gitExecutableURL: git
            )

            XCTAssertEqual(changing.bound.binding.states, ["src/a.swift": .unverifiable])
        #endif
    }

    /// A coverage file whose modification time moves while it is read has no write time GitX trusts, even when it
    /// moves by a nanosecond, which two `Date`s cannot tell apart.
    func testACoverageFileWhoseTimeMovesByANanosecondWhileReadHasNoWriteTime() throws {
        #if DEBUG
            let directory = try XCTUnwrap(temporaryDirectory)
            let tracefile = directory.appendingPathComponent("lcov.info")
            try "SF:src/a.swift\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)
            XCTAssertEqual(Self.setModificationTime(of: tracefile.path, nanoseconds: 100), 0)
            XCTAssertEqual(
                Date(timeIntervalSince1970: 1_700_000_000 + 100e-9),
                Date(timeIntervalSince1970: 1_700_000_000 + 101e-9),
                "The times differ by less than a Date can hold"
            )
            HistoryFlowRevisionProvider.afterFileBytesReadForTesting.withLock {
                $0 = { url in
                    if url.lastPathComponent == "lcov.info" {
                        _ = Self.setModificationTime(of: url.path, nanoseconds: 101)
                    }
                }
            }
            defer { HistoryFlowRevisionProvider.afterFileBytesReadForTesting.withLock { $0 = nil } }

            let read = try HistoryFlowRevisionProvider.readCoverageFile(at: tracefile, limit: 1024)

            var status = stat()
            XCTAssertEqual(stat(tracefile.path, &status), 0)
            XCTAssertEqual(status.st_mtimespec.tv_nsec, 101, "The time moved while the file was read")
            XCTAssertNil(read.writtenAt)
        #endif
    }

    /// Sets the modification time of the file at `path` to a fixed second and `nanoseconds` past it.
    private nonisolated static func setModificationTime(of path: String, nanoseconds: Int) -> Int32 {
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: 1_700_000_000, tv_nsec: nanoseconds)]
        return utimensat(AT_FDCWD, path, &times, 0)
    }

    /// Line checksums that all agree still do not say which source the tests ran, so a changed file whose stamped
    /// coverage applies is noted as unverified in the review, as one without checksums is.
    func testAgreeingLineChecksumsStillLeaveCoverageUnverified() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let old = "func total(_ a: Int) -> Int {\n    return a\n}\n"
        let new = "func total(_ a: Int) -> Int {\n    let b = a + 1\n    return b\n}\n"
        let checkout = try makeCheckout(in: directory, files: ["src/total.swift": new])
        func checksum(_ line: String) -> String {
            Data(Insecure.MD5.hash(data: Data(line.utf8))).base64EncodedString().replacingOccurrences(of: "=", with: "")
        }
        let lines = new.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        let records = lines.enumerated().map { "DA:\($0.offset + 1),1,\(checksum(String($0.element)))\n" }.joined()
        let tracefile = directory.appendingPathComponent("lcov.info")
        try "SF:\(checkout.path)/src/total.swift\n\(records)end_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)
        let written = try XCTUnwrap(tracefile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try FileManager.default.setAttributes(
            [.modificationDate: written.addingTimeInterval(-60)],
            ofItemAtPath: checkout.appendingPathComponent("src/total.swift").path
        )
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: Self.base,
            target: Self.target,
            files: [FileComparison(
                old: SourceSnapshot(path: "src/total.swift", revision: Self.base, language: .swift, text: old),
                new: SourceSnapshot(path: "src/total.swift", revision: Self.target, language: .swift, text: new)
            )]
        ))

        let loaded = try await FlowDeltaAdapterView.readCoverage(
            at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )
        let overlays = await FlowDeltaAdapterView.overlays(for: report, noise: .showAll, coverage: loaded)

        XCTAssertEqual(loaded.bound.binding.states, ["src/total.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: new))])
        XCTAssertEqual(overlays.coverage?.files.map(\.path), ["src/total.swift"])
        XCTAssertEqual(
            overlays.coverageNotes,
            HistoryFlowCoverageBinding.notes(fileName: "lcov.info", unknown: [], unmatchedCoveragePathCount: 0, unverifiedFileCount: 1)
        )
    }

    /// Coverage whose write time is unknown cannot vouch for a file by its modification time, so every file it
    /// applies to is unverifiable, whether its line checksums agree or it has none; a line that differs from its
    /// checksum still makes the file's coverage differ.
    func testCoverageWithNoWriteTimeIsUnverifiableUnlessALineDiffers() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: [
            "Stamped.swift": "let a = 1\n", "Plain.swift": "let b = 1\n", "Differs.swift": "let d = 2\n",
        ])
        func checksum(_ line: String) -> String {
            Data(Insecure.MD5.hash(data: Data(line.utf8))).base64EncodedString().replacingOccurrences(of: "=", with: "")
        }
        let coverage = try CoverageFormat.parse(
            detecting: """
            SF:\(checkout.path)/Stamped.swift
            DA:1,1,\(checksum("let a = 1"))
            end_of_record
            SF:\(checkout.path)/Plain.swift
            DA:1,1
            end_of_record
            SF:\(checkout.path)/Differs.swift
            DA:1,1,\(checksum("let d = 1"))
            end_of_record

            """,
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .bindCoverage(coverage, isGoProfile: false, writtenAt: nil, in: checkout)

        XCTAssertEqual(bound.binding.states, [
            "Stamped.swift": .unverifiable,
            "Plain.swift": .unverifiable,
            "Differs.swift": .differsFromCoverage(line: 0),
        ])
    }

    /// Paths that used to match still do: a Go profile written in GOPATH mode names files by import paths no
    /// go.mod gives, which match a unique suffix, and an lcov tracefile written on Windows separates its paths
    /// with backslashes. Two profile paths that match one file equally leave it unmatched.
    func testGOPATHProfilesAndWindowsTracefilesBindBySuffix() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: [
            "sub/app.go": "package sub\n\nfunc App() int { return 1 }\n",
            "lone/main.go": "package lone\n\nfunc Main() int { return 1 }\n",
            "src/win.swift": "let windows = 1\n",
        ])
        let git = URL(fileURLWithPath: "/usr/bin/git")
        let profile = directory.appendingPathComponent("cover.out")
        try """
        mode: set
        example.com/legacy/sub/app.go:3.18,3.30 1 1
        example.com/a/lone/main.go:3.19,3.31 1 1
        example.com/b/lone/main.go:3.19,3.31 1 0

        """.write(to: profile, atomically: true, encoding: .utf8)
        let tracefile = directory.appendingPathComponent("windows.info")
        try "SF:C:\\ci\\checkout\\src\\win.swift\r\nDA:1,1\r\nend_of_record\r\n".write(
            to: tracefile, atomically: true, encoding: .utf8
        )

        let go = try await FlowDeltaAdapterView.readCoverage(at: profile, workingDirectory: checkout, gitExecutableURL: git)
        let lcov = try await FlowDeltaAdapterView.readCoverage(at: tracefile, workingDirectory: checkout, gitExecutableURL: git)

        XCTAssertEqual(go.bound.files.keys.sorted(), ["sub/app.go"], "lone/main.go matches two profile paths equally")
        XCTAssertEqual(go.bound.binding.unmatchedCoveragePathCount, 2)
        XCTAssertEqual(lcov.bound.files.keys.sorted(), ["src/win.swift"])
        XCTAssertEqual(lcov.bound.files["src/win.swift"]?.lines, [LineCoverage(line: 0, hits: 1)])
    }

    /// Go builds a file whose name starts with a combining mark, and its profile names the file by the module whose
    /// go.mod is in the file's own folder. Swift takes the slash before the name and the mark for one Character;
    /// GitX splits the path at the slash's byte, as Go does, so the file's coverage binds.
    func testAGoFileWhoseNameStartsWithACombiningMarkBindsInItsFoldersModule() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let file = "lib/\u{301}a.go"
        let checkout = try makeCheckout(in: directory, files: [
            "go.mod": "module example.com/root\n",
            "lib/go.mod": "module example.com/lib\n",
            file: "package lib\n\nfunc A() int { return 1 }\n",
        ])
        let profile = directory.appendingPathComponent("cover.out")
        try "mode: set\nexample.com/lib/\u{301}a.go:3.16,3.26 1 1\n".write(to: profile, atomically: true, encoding: .utf8)

        let go = try await FlowDeltaAdapterView.readCoverage(
            at: profile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(go.bound.files.keys.map { Array($0.utf8) }, [Array(file.utf8)])
        XCTAssertEqual(go.bound.binding.unmatchedCoveragePathCount, 0)
    }

    /// A module's path need not end with its folder's name: other/go.mod declaring example.com/lib names
    /// other/\u{301}a.go example.com/lib/\u{301}a.go. Only the name after the last `/` byte, the same in both, can
    /// say which files a Go record may describe; the Characters before it differ.
    func testAGoFileStartingWithACombiningMarkBindsInAModuleNamedForAnotherFolder() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let file = "other/\u{301}a.go"
        let checkout = try makeCheckout(in: directory, files: [
            "go.mod": "module example.com/root\n",
            "other/go.mod": "module example.com/lib\n",
            file: "package lib\n\nfunc A() int { return 1 }\n",
        ])
        let profile = directory.appendingPathComponent("cover.out")
        try "mode: set\nexample.com/lib/\u{301}a.go:3.16,3.26 1 1\n".write(to: profile, atomically: true, encoding: .utf8)

        let go = try await FlowDeltaAdapterView.readCoverage(
            at: profile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(go.bound.files.keys.map { Array($0.utf8) }, [Array(file.utf8)])
        XCTAssertEqual(go.bound.binding.unmatchedCoveragePathCount, 0)
    }

    /// Two modules that declare one path give their files one profile path, which then binds to neither. Every
    /// file the record may describe must reach that check, or the one that does is credited with the other's
    /// coverage.
    func testTwoModulesDeclaringOnePathLeaveTheirCombiningMarkFilesUnbound() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: [
            "go.mod": "module example.com/root\n",
            "lib/go.mod": "module example.com/lib\n",
            "other/go.mod": "module example.com/lib\n",
            "lib/\u{301}a.go": "package lib\n\nfunc A() int { return 1 }\n",
            "other/\u{301}a.go": "package lib\n\nfunc A() int { return 2 }\n",
        ])
        let profile = directory.appendingPathComponent("cover.out")
        try "mode: set\nexample.com/lib/\u{301}a.go:3.16,3.26 1 1\n".write(to: profile, atomically: true, encoding: .utf8)

        let go = try await FlowDeltaAdapterView.readCoverage(
            at: profile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(go.bound.files.keys.map { Array($0.utf8) }, [], "neither file is credited with the record")
        XCTAssertEqual(go.bound.binding.unmatchedCoveragePathCount, 1)
    }

    /// Go and Git name a file by its bytes, so `\u{301}caf\u{e9}.go` and `\u{301}cafe\u{301}.go` are two names though
    /// Swift takes them for one String. A profile naming one spelling binds to the file spelled that way, and the
    /// other spelling in another module that declares the same path does not make it ambiguous.
    func testAGoRecordBindsOnlyTheFileSpelledAsItNamesIt() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let composed = "lib/\u{301}caf\u{e9}.go"
        let checkout = try makeCheckout(in: directory, files: [
            "go.mod": "module example.com/root\n",
            "lib/go.mod": "module example.com/lib\n",
            "other/go.mod": "module example.com/lib\n",
        ])
        try writeExactlyNamedFiles([
            composed: "package lib\n\nfunc A() int { return 1 }\n",
            "other/\u{301}cafe\u{301}.go": "package lib\n\nfunc A() int { return 2 }\n",
        ], in: checkout)
        let profile = directory.appendingPathComponent("cover.out")
        try "mode: set\nexample.com/lib/\u{301}caf\u{e9}.go:3.16,3.26 1 1\n".write(to: profile, atomically: true, encoding: .utf8)

        let go = try await FlowDeltaAdapterView.readCoverage(
            at: profile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(go.bound.files.keys.map { Array($0.utf8) }, [Array(composed.utf8)])
        XCTAssertEqual(go.bound.binding.unmatchedCoveragePathCount, 0)
    }

    /// A file spelled differently from the one a Go record names is not that file, though Swift compares the two
    /// names equal: the record binds nothing.
    func testAGoRecordDoesNotBindAFileSpelledDifferently() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: [
            "go.mod": "module example.com/root\n",
            "other/go.mod": "module example.com/lib\n",
        ])
        try writeExactlyNamedFiles(["other/\u{301}cafe\u{301}.go": "package lib\n\nfunc A() int { return 2 }\n"], in: checkout)
        let profile = directory.appendingPathComponent("cover.out")
        try "mode: set\nexample.com/lib/\u{301}caf\u{e9}.go:3.16,3.26 1 1\n".write(to: profile, atomically: true, encoding: .utf8)

        let go = try await FlowDeltaAdapterView.readCoverage(
            at: profile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(go.bound.files.keys.map { Array($0.utf8) }, [])
        XCTAssertEqual(go.bound.binding.unmatchedCoveragePathCount, 1)
    }

    /// Only a Go file no go.mod owns falls back to GOPATH suffix matching. A file under a go.mod that declares no
    /// valid module, is larger than a blob may be, or cannot be read has a module GitX could not name, so a profile
    /// path from another module that ends with the file's path is not its coverage.
    func testOnlyGoFilesOutsideEveryModuleFallBackToGOPATHMatching() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let app = "package sub\n\nfunc App() int { return 1 }\n"
        let checkout = try makeCheckout(in: directory, files: [
            "invalid/go.mod": "module\n",
            "invalid/sub/app.go": app,
            "oversized/go.mod": "module example.com/oversized\n// " + String(repeating: "x", count: 200) + "\n",
            "oversized/sub/app.go": app,
            "locked/go.mod": "module example.com/locked\n",
            "locked/sub/app.go": app,
            "lone/sub/app.go": app,
        ])
        let locked = checkout.appendingPathComponent("locked/go.mod")
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { chmod(locked.path, 0o644) }
        let coverage = try CoverageFormat.parse(
            detecting: """
            mode: set
            example.com/other/invalid/sub/app.go:3.18,3.30 1 1
            example.com/other/oversized/sub/app.go:3.18,3.30 1 1
            example.com/other/locked/sub/app.go:3.18,3.30 1 1
            example.com/legacy/lone/sub/app.go:3.18,3.30 1 1

            """,
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .bindCoverage(
                coverage, isGoProfile: true, writtenAt: Date().addingTimeInterval(60), in: checkout,
                limits: AnalysisLimits(maximumBlobBytes: 128)
            )

        XCTAssertEqual(bound.files.keys.sorted(), ["lone/sub/app.go"], "Only the file no go.mod owns falls back")
        XCTAssertEqual(bound.binding.unmatchedCoveragePathCount, 3)
    }

    /// A go.mod that is a symbolic link to itself is no go.mod, as for the Go command, which moves on to the folder
    /// above whenever it cannot stat a go.mod: the go.mod above names the package of the files below it.
    func testAGoModLinkThatLoopsIsNoGoMod() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let app = "package app\n\nfunc App() int { return 1 }\n"
        let checkout = try makeCheckout(in: directory, files: [
            "outer/go.mod": "module example.com/outer\n",
            "outer/inner/app.go": app,
        ])
        let link = checkout.appendingPathComponent("outer/inner/go.mod")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "go.mod")
        var status = stat()
        XCTAssertEqual(stat(link.path, &status), -1)
        XCTAssertEqual(errno, ELOOP, "outer/inner/go.mod loops")
        let coverage = try CoverageFormat.parse(
            detecting: "mode: set\nexample.com/outer/inner/app.go:3.18,3.30 1 1\n",
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .bindCoverage(coverage, isGoProfile: true, writtenAt: Date().addingTimeInterval(60), in: checkout)

        XCTAssertEqual(bound.files.keys.sorted(), ["outer/inner/app.go"])
        XCTAssertEqual(bound.binding.states["outer/inner/app.go"], .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: app)))
        XCTAssertEqual(bound.binding.unmatchedCoveragePathCount, 0)
    }

    /// A go.mod whose presence cannot be checked, here a symbolic link into a folder that cannot be searched, may own
    /// the files below it: the tools that wrote the coverage may have been let in where GitX is not. So a go.mod
    /// farther up does not name their package, and another module's coverage for them is not theirs. A go.mod nearer
    /// than such a one still owns its files.
    func testAGoModThatCannotBeCheckedHidesTheModulesAboveIt() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let app = "package app\n\nfunc App() int { return 1 }\n"
        let checkout = try makeCheckout(in: directory, files: [
            "outer/go.mod": "module example.com/outer\n",
            "outer/inner/app.go": app,
            "denied/known/go.mod": "module example.com/known\n",
            "denied/known/app.go": app,
        ])
        let locked = try makeUnsearchableGoMod(in: directory)
        for folder in ["outer/inner", "denied"] {
            let link = checkout.appendingPathComponent(folder).appendingPathComponent("go.mod")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: locked.path)
            var status = stat()
            XCTAssertEqual(stat(link.path, &status), -1)
            XCTAssertEqual(errno, EACCES, "\(folder)/go.mod cannot be checked")
        }
        let coverage = try CoverageFormat.parse(
            detecting: """
            mode: set
            example.com/outer/inner/app.go:3.18,3.30 1 1
            example.com/known/app.go:3.18,3.30 1 1

            """,
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .bindCoverage(coverage, isGoProfile: true, writtenAt: Date().addingTimeInterval(60), in: checkout)

        XCTAssertEqual(bound.files.keys.sorted(), ["denied/known/app.go"], "outer/inner/go.mod may own outer/inner/app.go")
        XCTAssertEqual(bound.binding.states["denied/known/app.go"], .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: app)))
        XCTAssertEqual(bound.binding.unmatchedCoveragePathCount, 1)
    }

    /// A Go file whose module GitX cannot name may own a profile path, which is then no other file's: the path the go.mod
    /// above would give it, were a go.mod that cannot be checked not there, even when a file of another module has
    /// that path; and a path that ends with more of its own path, or of its path below the go.mod that may own it,
    /// than of any file outside every module. The profile paths no such file may own still fall back to GOPATH
    /// matching.
    func testCoverageAFileWhoseModuleIsUnknownMayOwnIsNoOtherFilesCoverage() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let source = "package app\n\nfunc App() int { return 1 }\n"
        let checkout = try makeCheckout(in: directory, files: [
            "outer/go.mod": "module example.com/outer\n",
            "outer/inner/app.go": source,
            "inner/app.go": source,
            "copy/go.mod": "module example.com/outer/inner\n",
            "copy/app.go": source,
            "other/go.mod": "module foo.org/bar\n",
            "other/inner/lib.go": source,
            "bar/inner/lib.go": source,
            "x/go.mod": "module\n",
            "x/sub/util.go": source,
            "sub/util.go": source,
            "lone/cmd/main.go": source,
        ])
        let locked = try makeUnsearchableGoMod(in: directory)
        for folder in ["outer/inner", "other/inner"] {
            try FileManager.default.createSymbolicLink(
                atPath: checkout.appendingPathComponent(folder).appendingPathComponent("go.mod").path,
                withDestinationPath: locked.path
            )
        }
        let coverage = try CoverageFormat.parse(
            detecting: """
            mode: set
            example.com/outer/inner/app.go:3.18,3.30 1 1
            foo.org/bar/inner/lib.go:3.18,3.30 1 1
            example.com/x/sub/util.go:3.18,3.30 1 1
            example.com/old/lone/cmd/main.go:3.18,3.30 1 1

            """,
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .bindCoverage(coverage, isGoProfile: true, writtenAt: Date().addingTimeInterval(60), in: checkout)

        XCTAssertEqual(bound.files.keys.sorted(), ["lone/cmd/main.go"])
        XCTAssertEqual(bound.binding.unmatchedCoveragePathCount, 3)
    }

    /// A Go file whose module GitX cannot name may own a profile path that ends with its path below the go.mod that
    /// may own it, whatever module that go.mod declares, so a file outside every module that matches less of that
    /// path does not take it. Here neither module path ends with its folder's name: subproject/go.mod, which GitX
    /// cannot read now, declared example.org/nested when the profile was written, and services/go.mod cannot be
    /// checked.
    func testCoverageAFileOfAModuleGitXCannotNameMayOwnEndsWithItsPathBelowThatModule() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let source = "package app\n\nfunc App() int { return 1 }\n"
        let checkout = try makeCheckout(in: directory, files: [
            "subproject/go.mod": "module example.org/nested\n",
            "subproject/routes/http/app.go": source,
            "http/app.go": source,
            "services/api/v2/handler.go": source,
            "v2/handler.go": source,
            "lone/cmd/main.go": source,
        ])
        let unreadable = checkout.appendingPathComponent("subproject/go.mod")
        XCTAssertEqual(chmod(unreadable.path, 0), 0)
        addTeardownBlock { chmod(unreadable.path, 0o644) }
        try FileManager.default.createSymbolicLink(
            atPath: checkout.appendingPathComponent("services/go.mod").path,
            withDestinationPath: makeUnsearchableGoMod(in: directory).path
        )
        let coverage = try CoverageFormat.parse(
            detecting: """
            mode: set
            example.org/nested/routes/http/app.go:3.18,3.30 1 1
            example.net/svc/api/v2/handler.go:3.18,3.30 1 1
            github.com/old/repo/lone/cmd/main.go:3.18,3.30 1 1

            """,
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .bindCoverage(coverage, isGoProfile: true, writtenAt: Date().addingTimeInterval(60), in: checkout)

        XCTAssertEqual(bound.files.keys.sorted(), ["lone/cmd/main.go"])
        XCTAssertEqual(bound.binding.unmatchedCoveragePathCount, 2)
    }

    /// A Go file whose module GitX cannot name may own a profile path that ends with its path below any go.mod that
    /// may own it: each one GitX cannot check, and the nearest present one above them when GitX cannot read its
    /// module. Here nested/team/routes/http/go.mod cannot be checked, and nested/team/go.mod, which GitX cannot read
    /// now, declared example.org/services when the profile was written; and neither alpha/beta/gamma/delta/go.mod nor
    /// alpha/beta/go.mod can be checked. A go.mod farther up than the nearest present one owns nothing below it: far/go.mod
    /// does not keep a path from near/mid/pkg/z.go, outside every module, though far/near/mid/pkg/z.go is below it.
    func testCoverageAFileOfAModuleGitXCannotNameMayOwnEndsWithItsPathBelowAnyGoModThatMayOwnIt() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let source = "package app\n\nfunc App() int { return 1 }\n"
        let checkout = try makeCheckout(in: directory, files: [
            "nested/team/go.mod": "module example.org/services\n",
            "nested/team/routes/http/app.go": source,
            "http/app.go": source,
            "alpha/beta/gamma/delta/x.go": source,
            "delta/x.go": source,
            "far/near/go.mod": "module example.com/near\n",
            "far/near/mid/pkg/z.go": source,
            "near/mid/pkg/z.go": source,
        ])
        let unreadable = ["nested/team/go.mod", "far/near/go.mod"].map { checkout.appendingPathComponent($0) }
        for file in unreadable {
            XCTAssertEqual(chmod(file.path, 0), 0)
        }
        addTeardownBlock {
            for file in unreadable {
                chmod(file.path, 0o644)
            }
        }
        let locked = try makeUnsearchableGoMod(in: directory)
        for folder in ["nested/team/routes/http", "alpha/beta/gamma/delta", "alpha/beta", "far/near/mid", "far"] {
            try FileManager.default.createSymbolicLink(
                atPath: checkout.appendingPathComponent(folder).appendingPathComponent("go.mod").path,
                withDestinationPath: locked.path
            )
        }
        let coverage = try CoverageFormat.parse(
            detecting: """
            mode: set
            example.org/services/routes/http/app.go:3.18,3.30 1 1
            example.net/ab/gamma/delta/x.go:3.18,3.30 1 1
            github.com/legacy/near/mid/pkg/z.go:3.18,3.30 1 1

            """,
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .bindCoverage(coverage, isGoProfile: true, writtenAt: Date().addingTimeInterval(60), in: checkout)

        XCTAssertEqual(bound.files.keys.sorted(), ["near/mid/pkg/z.go"])
        XCTAssertEqual(bound.binding.unmatchedCoveragePathCount, 2)
    }

    /// A go.mod in a folder outside `directory`'s checkout that cannot be searched until the test ends, so a link
    /// to it cannot be followed.
    private func makeUnsearchableGoMod(in directory: URL) throws -> URL {
        let folder = directory.appendingPathComponent("locked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let goMod = folder.appendingPathComponent("go.mod")
        try "module example.com/locked\n".write(to: goMod, atomically: false, encoding: .utf8)
        XCTAssertEqual(chmod(folder.path, 0), 0)
        addTeardownBlock { chmod(folder.path, 0o755) }
        return goMod
    }

    /// A working tree go.mod that is not a regular file: one that links to another go.mod declares that file's
    /// module, as it does for the Go command; one that is a named pipe cannot be read without waiting for a writer,
    /// so its folder's module is unknown and the go.mod above it does not name its files; and a folder named go.mod
    /// is no go.mod, so a file under it alone falls back to GOPATH matching.
    func testWorkingTreeGoModsThatAreNotRegularFiles() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let app = "package app\n\nfunc App() int { return 1 }\n"
        let checkout = try makeCheckout(in: directory, files: [
            "shared/go.mod": "module example.com/shared\n",
            "linked/a.go": app,
            "pipe/go.mod": "module example.com/pipe\n",
            "pipe/inner/a.go": app,
            "folder/a.go": app,
        ])
        try FileManager.default.createSymbolicLink(
            atPath: checkout.appendingPathComponent("linked/go.mod").path, withDestinationPath: "../shared/go.mod"
        )
        XCTAssertEqual(mkfifo(checkout.appendingPathComponent("pipe/inner/go.mod").path, 0o600), 0)
        try FileManager.default.createDirectory(
            at: checkout.appendingPathComponent("folder/go.mod", isDirectory: true), withIntermediateDirectories: false
        )
        let coverage = try CoverageFormat.parse(
            detecting: """
            mode: set
            example.com/shared/a.go:3.18,3.30 1 1
            example.com/pipe/inner/a.go:3.18,3.30 1 1
            example.com/legacy/folder/a.go:3.18,3.30 1 1

            """,
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git"))
            .bindCoverage(coverage, isGoProfile: true, writtenAt: Date().addingTimeInterval(60), in: checkout)

        XCTAssertEqual(bound.files.keys.sorted(), ["folder/a.go", "linked/a.go"], "pipe/inner/go.mod may own pipe/inner/a.go")
        XCTAssertEqual(bound.binding.unmatchedCoveragePathCount, 1)
    }

    /// Coverage is matched against every file of the working tree, which in a large checkout lists more than the
    /// changed-file limit allows: listing it does not fail.
    func testAWorkingTreeListingPastTheChangedFileLimitStillBinds() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["src/a.swift": "let a = 1\n"])
        // Git as the shim runs it lists 45,000 more files, about 10 MB, none of them source.
        let git = directory.appendingPathComponent("git-with-many-files")
        try """
        #!/bin/sh
        /usr/bin/git "$@" || exit
        if [ "$3" = ls-files ]; then
          /usr/bin/perl -e 'print "assets/" . ("x" x 200) . "/$_.dat\\0" for 1 .. 45000'
        fi
        """.write(to: git, atomically: false, encoding: .utf8)
        XCTAssertEqual(chmod(git.path, 0o700), 0)
        let coverage = try CoverageFormat.parse(
            detecting: "SF:src/a.swift\nDA:1,1\nend_of_record\n",
            limits: CoverageParseLimits(maximumEntries: HistoryFlowCoveragePolicy.maximumEntries)
        )
        let lister = Process()
        lister.executableURL = git
        lister.arguments = ["-C", checkout.path, "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
        let output = Pipe()
        lister.standardOutput = output
        try lister.run()
        let listed = output.fileHandleForReading.readDataToEndOfFile()
        lister.waitUntilExit()
        XCTAssertGreaterThan(listed.count, HistoryFlowRevisionProvider.maximumNameStatusOutputBytes)

        let bound = try await HistoryFlowRevisionProvider(gitExecutableURL: git)
            .bindCoverage(coverage, isGoProfile: false, writtenAt: Date().addingTimeInterval(60), in: checkout)

        XCTAssertEqual(bound.files.keys.sorted(), ["src/a.swift"])
    }

    /// Git still lists a tracked file replaced by a folder of that name, but the folder is no file for coverage to
    /// describe, so a coverage path that ends both its path and a present file's binds the present file.
    func testATrackedFileReplacedByAFolderIsNotACoverageCandidate() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["a/x/foo.swift": "let a = 1\n", "b/x/foo.swift": "let b = 1\n"])
        try GitXTestGitFixture.run(["add", "-A"], in: checkout)
        try GitXTestGitFixture.run(["commit", "-q", "-m", "two files that end the same way"], in: checkout)
        let replaced = checkout.appendingPathComponent("b/x/foo.swift")
        try FileManager.default.removeItem(at: replaced)
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: false)
        XCTAssertEqual(
            try GitXTestGitFixture.run(["ls-files", "--cached"], in: checkout).standardOutput,
            "a/x/foo.swift\nb/x/foo.swift\n"
        )
        let tracefile = directory.appendingPathComponent("lcov.info")
        try "SF:x/foo.swift\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)

        let lcov = try await FlowDeltaAdapterView.readCoverage(
            at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(lcov.bound.files.keys.sorted(), ["a/x/foo.swift"])
        XCTAssertEqual(lcov.bound.binding.unmatchedCoveragePathCount, 0)
    }

    /// FlowDelta reads a coverage path's components as a path: empty and `.` components drop, and `..` goes up a
    /// folder. GitX looks among the working tree's files only for those named as such a path ends when FlowDelta
    /// reads it, so `src/foo.swift/.` still binds src/foo.swift.
    func testACoveragePathIsLookedForByTheNameFlowDeltaReadsItWith() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["src/foo.swift": "let a = 1\n"])
        let tracefile = directory.appendingPathComponent("lcov.info")
        try "SF:\(checkout.path)/src/foo.swift/.\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)

        let lcov = try await FlowDeltaAdapterView.readCoverage(
            at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(
            lcov.bound.binding.states,
            ["src/foo.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: "let a = 1\n"))]
        )
        XCTAssertEqual(lcov.bound.binding.unmatchedCoveragePathCount, 0)
    }

    /// A file Git tracks is a coverage candidate only while something is at its path: one whose folder became a file
    /// is not, like a deleted one. One in a folder that cannot be searched is kept, so that reading it says why its
    /// coverage is unknown, and a symbolic link to nothing is read as its link, whose modification time is unknown.
    func testWorkingTreeEntriesThatAreNotPlainFiles() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["gone/a.swift": "let a = 1\n", "locked/b.swift": "let b = 1\n"])
        let dangling = checkout.appendingPathComponent("dangling/c.swift")
        try FileManager.default.createDirectory(at: dangling.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "missing.swift")
        try GitXTestGitFixture.run(["add", "-A"], in: checkout)
        try GitXTestGitFixture.run(["commit", "-q", "-m", "three files"], in: checkout)
        let gone = checkout.appendingPathComponent("gone")
        try FileManager.default.removeItem(at: gone)
        try "not a folder\n".write(to: gone, atomically: false, encoding: .utf8)
        let locked = checkout.appendingPathComponent("locked")
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { chmod(locked.path, 0o755) }
        let tracefile = directory.appendingPathComponent("lcov.info")
        try ["gone/a.swift", "locked/b.swift", "dangling/c.swift"].map { "SF:\($0)\nDA:1,1\nend_of_record\n" }.joined()
            .write(to: tracefile, atomically: true, encoding: .utf8)

        let lcov = try await FlowDeltaAdapterView.readCoverage(
            at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(lcov.bound.binding.states.keys.sorted(), ["dangling/c.swift", "locked/b.swift"])
        XCTAssertEqual(lcov.bound.binding.states["dangling/c.swift"], .unverifiable)
        if case let .unreadable(reason)? = lcov.bound.binding.states["locked/b.swift"] {
            XCTAssertFalse(reason.isEmpty)
        } else {
            XCTFail("locked/b.swift is \(String(describing: lcov.bound.binding.states["locked/b.swift"]))")
        }
        XCTAssertEqual(lcov.bound.binding.unmatchedCoveragePathCount, 1, "gone/a.swift's coverage matches no file")
    }

    /// A load whose task is cancelled ends with the cancellation rather than as a load that failed, so Clear
    /// Coverage reports no error.
    func testACancelledLoadEndsWithTheCancellation() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["src/a.swift": "let a = 1\n"])
        let tracefile = directory.appendingPathComponent("lcov.info")
        try "SF:src/a.swift\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)
        let load = Task {
            try await FlowDeltaAdapterView.readCoverage(
                at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
            )
        }
        load.cancel()

        do {
            _ = try await load.value
            XCTFail("A cancelled load bound coverage")
        } catch is CancellationError {
        } catch {
            XCTFail("A cancelled load failed with \(error)")
        }
    }

    /// Git lists a tracked file outside a sparse checkout though it is not on disk, and `ls-files --deleted` does
    /// not name it. It has no text for coverage to describe, so it does not make a coverage path that ends both its
    /// path and a present file's look ambiguous.
    func testFilesOutsideASparseCheckoutAreNotCoverageCandidates() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["a/x/foo.swift": "let a = 1\n", "b/x/foo.swift": "let b = 1\n"])
        try GitXTestGitFixture.run(["add", "-A"], in: checkout)
        try GitXTestGitFixture.run(["commit", "-q", "-m", "two files that end the same way"], in: checkout)
        try GitXTestGitFixture.run(["sparse-checkout", "set", "--cone", "a"], in: checkout)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("b/x/foo.swift").path))
        XCTAssertEqual(try GitXTestGitFixture.run(["ls-files", "--deleted"], in: checkout).standardOutput, "")
        let tracefile = directory.appendingPathComponent("lcov.info")
        try "SF:x/foo.swift\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)

        let lcov = try await FlowDeltaAdapterView.readCoverage(
            at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(lcov.bound.files.keys.sorted(), ["a/x/foo.swift"])
        XCTAssertEqual(
            lcov.bound.binding.states["a/x/foo.swift"],
            .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: "let a = 1\n"))
        )
        XCTAssertEqual(lcov.bound.binding.unmatchedCoveragePathCount, 0)
    }

    /// Git separates a repository path with `/` alone, so `src\foo.swift` names a file of its own, and a coverage path
    /// that spells it, relative or under the checkout, binds to that file and not to src/foo.swift; one that spells
    /// src/foo.swift binds to that file alone, as does a Windows path, which names no file as Git reads it. A CI path
    /// ending `pkg/src\bar.swift` binds that file by suffix, but one that starts with a drive, such as
    /// `C:/ci/repo/pkg/src\bar.swift`, is a Windows path, whose `\` separates, and binds pkg/src/bar.swift. FlowDelta takes no suffix match on a file name alone,
    /// though, and read as Git reads it, a CI path ending `src\foo.swift` shares only that name with the file at the
    /// top of the repository, so it is read with `\` separating too, and binds src/foo.swift. A Windows
    /// tracefile's path, which names no file as Git reads it, still separates on backslashes, as
    /// `testGOPATHProfilesAndWindowsTracefilesBindBySuffix` checks.
    func testABackslashInACoveragePathNamesTheFileGitNamesSo() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: [
            "src/foo.swift": "let slash = 1\n",
            "src\\foo.swift": "let backslash = 1\n",
            "pkg/src/bar.swift": "let slash = 2\n",
            "pkg/src\\bar.swift": "let backslash = 2\n",
        ])
        let git = URL(fileURLWithPath: "/usr/bin/git")
        let cases = [
            ("relative.info", "src\\foo.swift", "src\\foo.swift", "let backslash = 1\n"),
            ("absolute.info", checkout.path + "/src\\foo.swift", "src\\foo.swift", "let backslash = 1\n"),
            ("slash.info", checkout.path + "/src/foo.swift", "src/foo.swift", "let slash = 1\n"),
            ("windows.info", "C:\\ci\\src\\foo.swift", "src/foo.swift", "let slash = 1\n"),
            ("ci.info", "/ci/work/pkg/src\\bar.swift", "pkg/src\\bar.swift", "let backslash = 2\n"),
            ("ci-top.info", "/ci/work/src\\foo.swift", "src/foo.swift", "let slash = 1\n"),
            ("drive.info", "C:/ci/repo/pkg/src\\bar.swift", "pkg/src/bar.swift", "let slash = 2\n"),
        ]
        for (name, path, bound, text) in cases {
            let tracefile = directory.appendingPathComponent(name)
            try "SF:\(path)\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)

            let lcov = try await FlowDeltaAdapterView.readCoverage(at: tracefile, workingDirectory: checkout, gitExecutableURL: git)

            XCTAssertEqual(lcov.bound.files.keys.sorted(), [bound], name)
            XCTAssertEqual(
                lcov.bound.binding.states,
                [bound: .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: text))],
                name
            )
            XCTAssertEqual(lcov.bound.binding.unmatchedCoveragePathCount, 0, name)
        }
    }

    /// A checkout folder whose name holds `\` is still one folder of the coverage root, which a tracefile path under
    /// it leads, so the rest of that path is read as Git reads a repository path: `src\foo.swift` binds as written,
    /// not as src/foo.swift.
    func testABackslashInTheCheckoutFolderNameLeadsCoverageOfTheFileGitNamesSo() async throws {
        let directory = try XCTUnwrap(temporaryDirectory).appendingPathComponent("my\\repo", isDirectory: true)
        let checkout = try makeCheckout(in: directory, files: [
            "src/foo.swift": "let slash = 1\n",
            "src\\foo.swift": "let backslash = 1\n",
        ])
        XCTAssertTrue(checkout.path.contains("my\\repo"), checkout.path)
        let tracefile = directory.appendingPathComponent("lcov.info")
        try "SF:\(checkout.path)/src\\foo.swift\nDA:1,1\nend_of_record\n".write(to: tracefile, atomically: true, encoding: .utf8)

        let lcov = try await FlowDeltaAdapterView.readCoverage(
            at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(
            lcov.bound.binding.states,
            ["src\\foo.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: "let backslash = 1\n"))]
        )
        XCTAssertEqual(lcov.bound.binding.unmatchedCoveragePathCount, 0)
    }

    /// A GOPATH profile path that ends many Go files outside every module equally matches none of them. How long the
    /// diagnostics for such ties may grow is FlowDelta's to bound, and its tests check that.
    func testAGOPATHPathThatEndsManyFilesEquallyBindsNone() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        var files: [String: String] = [:]
        for index in 0 ..< 200 {
            files["d\(index)/shared/a.go"] = "package shared\n\nfunc A() int { return \(index) }\n"
        }
        let checkout = try makeCheckout(in: directory, files: files)
        let profile = directory.appendingPathComponent("cover.out")
        try "mode: set\nexample.com/legacy/shared/a.go:3.14,3.30 1 1\n".write(to: profile, atomically: true, encoding: .utf8)

        let go = try await FlowDeltaAdapterView.readCoverage(
            at: profile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(go.bound.files, [:])
        XCTAssertEqual(go.bound.binding.states, [:])
        XCTAssertEqual(go.bound.binding.unmatchedCoveragePathCount, 1)
    }

    /// FlowDelta reads a changed file's path as Git does, so coverage GitX bound to `src\foo.swift` gives
    /// src/foo.swift nothing: that file's coverage stays unknown.
    func testCoverageBoundToABackslashPathIsNotGivenToTheSlashPath() async throws {
        let old = "func total(_ a: Int) -> Int {\n    return a\n}\n"
        let new = "func total(_ a: Int) -> Int {\n    let b = a + 1\n    return b\n}\n"
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: Self.base,
            target: Self.target,
            files: ["src/foo.swift", "src\\foo.swift"].map { path in
                FileComparison(
                    old: SourceSnapshot(path: path, revision: Self.base, language: .swift, text: old),
                    new: SourceSnapshot(path: path, revision: Self.target, language: .swift, text: new)
                )
            }
        ))
        let loaded = HistoryFlowLoadedCoverage(
            bound: HistoryFlowBoundCoverage(
                files: [
                    "src\\foo.swift": FileCoverage(
                        path: "src\\foo.swift", lines: (0 ..< 4).map { LineCoverage(line: $0, hits: 1) }
                    ),
                ],
                binding: HistoryFlowCoverageBinding(
                    states: ["src\\foo.swift": .loaded(fingerprint: HistoryFlowRevisionProvider.fingerprint(of: new))],
                    unmatchedCoveragePathCount: 0
                )
            ),
            fileName: "coverage.info"
        )

        let overlays = await FlowDeltaAdapterView.overlays(for: report, noise: .showAll, coverage: loaded)

        let coverage = try XCTUnwrap(overlays.coverage)
        let slashNodes = coverage.functions.filter { $0.path == "src/foo.swift" }.flatMap(\.nodes)
        let backslashNodes = coverage.functions.filter { $0.path == "src\\foo.swift" }.flatMap(\.nodes)
        XCTAssertFalse(slashNodes.isEmpty)
        XCTAssertFalse(backslashNodes.isEmpty)
        XCTAssertEqual(Set(slashNodes.map(\.status)).subtracting([.notApplicable]), [.unknown])
        XCTAssertFalse(backslashNodes.map(\.status).contains(.unknown), "\(backslashNodes.map(\.status))")
    }

    /// A file Git lists that cannot be opened, such as one without read permission, is unreadable: its coverage
    /// stays unknown, and the reason is kept for the banner.
    func testCoverageOfAFileThatCannotBeOpenedIsUnreadable() async throws {
        let directory = try XCTUnwrap(temporaryDirectory)
        let checkout = try makeCheckout(in: directory, files: ["open.swift": "let a = 1\n", "locked.swift": "let b = 1\n"])
        let locked = checkout.appendingPathComponent("locked.swift")
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { chmod(locked.path, 0o644) }
        let tracefile = directory.appendingPathComponent("lcov.info")
        try ["open.swift", "locked.swift"]
            .map { "SF:\(checkout.path)/\($0)\nDA:1,1\nend_of_record\n" }.joined()
            .write(to: tracefile, atomically: true, encoding: .utf8)

        let lcov = try await FlowDeltaAdapterView.readCoverage(
            at: tracefile, workingDirectory: checkout, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
        )

        XCTAssertEqual(lcov.bound.files.keys.sorted(), ["locked.swift", "open.swift"])
        guard case let .unreadable(reason) = lcov.bound.binding.states["locked.swift"] else {
            return XCTFail("locked.swift: \(String(describing: lcov.bound.binding.states["locked.swift"]))")
        }
        XCTAssertTrue(reason.contains("Permission denied"), reason)
    }

    /// Without a test's chooser, Load Coverage… shows the open panel as a sheet on the window, and hands back the
    /// file only when the user chooses one.
    func testTheCoverageChooserHandsBackAFileOnlyWhenOneIsChosen() throws {
        let chooser = try XCTUnwrap(savedCoverageChooser)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let file = URL(fileURLWithPath: "/coverage/lcov.info")

        let cases: [(response: NSApplication.ModalResponse, expected: URL?)] = [(.OK, file), (.cancel, nil)]
        for (response, expected) in cases {
            let panel = AnsweringOpenPanel()
            panel.response = response
            panel.answer = file
            var chosen: [URL?] = []
            chooser(panel, window) { chosen.append($0) }

            XCTAssertIdentical(panel.sheetWindow, window, "\(response.rawValue)")
            XCTAssertEqual(chosen, [expected], "\(response.rawValue)")
        }
    }

    /// A Flow view restored from an archive sets itself up as one made in code does.
    func testAFlowViewRestoredFromAnArchiveSetsItselfUp() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480)).encode(with: archiver)
        archiver.finishEncoding()
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        unarchiver.requiresSecureCoding = false
        defer { unarchiver.finishDecoding() }

        let adapter = try XCTUnwrap(FlowDeltaAdapterView(coder: unarchiver))

        XCTAssertTrue(adapter.reviewView.isDescendant(of: adapter))
        XCTAssertEqual(adapter.reviewView.accessibilityIdentifier(), "History.Flow.Review")
    }

    /// Clear Coverage stops a load in progress: what it reads afterwards, or fails with, is dropped.
    func testClearCoverageDropsALoadStillInProgress() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())
        let savedReader = FlowDeltaAdapterView.readCoverageFile
        defer { FlowDeltaAdapterView.readCoverageFile = savedReader }
        let gate = CoverageReadGate()
        FlowDeltaAdapterView.readCoverageFile = { url, _, _ in
            guard url.lastPathComponent == "slow.info" else { return CoverageReadGate.coverage(named: url.lastPathComponent) }
            return try await gate.read(url)
        }
        func load(_ name: String) {
            FlowDeltaAdapterView.chooseCoverageFile = { _, _, completion in completion(URL(fileURLWithPath: "/coverage/\(name)")) }
            adapter.performHistoryFlowCommand(menuItem(for: .loadCoverage))
        }

        for outcome in [Result<Void, any Error>.success(()), .failure(CocoaError(.fileReadCorruptFile))] {
            load("first.info")
            XCTAssertTrue(waitUntil { adapter.loadedCoverage?.fileName == "first.info" })
            load("slow.info")
            XCTAssertTrue(waitUntil { gate.isWaiting }, "The slow load started")
            adapter.performHistoryFlowCommand(menuItem(for: .clearCoverage))
            XCTAssertNil(adapter.loadedCoverage)

            gate.finish(outcome)

            XCTAssertFalse(
                waitUntil(timeout: 0.5) { adapter.loadedCoverage != nil || self.window?.attachedSheet != nil },
                "The cleared load was dropped: \(String(describing: adapter.loadedCoverage?.fileName))"
            )
        }
    }

    /// Clear Coverage stops the window's first load too, before any coverage has finished loading, and while
    /// the comparison on screen is still loading; coverage loaded then can be cleared as well.
    func testClearCoverageStopsAFirstLoadWithOrWithoutAReport() throws {
        #if DEBUG
            let savedReader = FlowDeltaAdapterView.readCoverageFile
            defer { FlowDeltaAdapterView.readCoverageFile = savedReader }
            let gate = CoverageReadGate()
            FlowDeltaAdapterView.readCoverageFile = { url, _, _ in
                guard url.lastPathComponent == "slow.info" else { return CoverageReadGate.coverage(named: url.lastPathComponent) }
                return try await gate.read(url)
            }
            for showsReport in [true, false] {
                let adapter = try makeAdapter()
                if showsReport {
                    try adapter.display(Self.report())
                }
                XCTAssertFalse(validate(.clearCoverage, in: adapter, checked: false), "Nothing to clear yet")

                adapter.loadCoverageForTesting(at: URL(fileURLWithPath: "/coverage/slow.info"))
                XCTAssertTrue(waitUntil { gate.isWaiting }, "The first load started")
                XCTAssertTrue(validate(.clearCoverage, in: adapter, checked: false), "Clear stops the first load")
                adapter.performHistoryFlowCommand(menuItem(for: .clearCoverage))
                XCTAssertFalse(validate(.clearCoverage, in: adapter, checked: false), "Nothing is left to clear")
                gate.finish(.success(()))
                XCTAssertFalse(
                    waitUntil(timeout: 0.5) { adapter.loadedCoverage != nil },
                    "The cleared first load was dropped (report shown: \(showsReport))"
                )

                adapter.loadCoverageForTesting(at: URL(fileURLWithPath: "/coverage/first.info"))
                XCTAssertTrue(waitUntil { adapter.loadedCoverage?.fileName == "first.info" })
                XCTAssertTrue(validate(.clearCoverage, in: adapter, checked: false), "Loaded coverage can be cleared")
                adapter.performHistoryFlowCommand(menuItem(for: .clearCoverage))
                XCTAssertNil(adapter.loadedCoverage)
            }
        #else
            throw XCTSkip("Loading coverage without the open panel is Debug-only.")
        #endif
    }

    func testACoverageFileThatFailsToLoadIsPresentedOnTheWindow() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())
        let directory = try XCTUnwrap(temporaryDirectory)
        FlowDeltaAdapterView.chooseCoverageFile = { _, _, completion in
            completion(directory.appendingPathComponent("missing.info"))
        }

        adapter.performHistoryFlowCommand(menuItem(for: .loadCoverage))

        XCTAssertTrue(waitUntil { self.window?.attachedSheet != nil }, "The failure was not presented")
        if let sheet = window?.attachedSheet {
            window?.endSheet(sheet)
        }
        XCTAssertNil(adapter.loadedCoverage)

        FlowDeltaAdapterView.chooseCoverageFile = { _, _, completion in completion(nil) }
        adapter.performHistoryFlowCommand(menuItem(for: .loadCoverage))
        XCTAssertNil(adapter.loadedCoverage, "Cancelling the panel loads nothing")
    }

    func testCommandsIgnoreAHiddenFlowTab() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())
        adapter.isHidden = true

        adapter.performHistoryFlowCommand(menuItem(for: .presentation(.calls)))

        XCTAssertEqual(adapter.reviewView.state.presentation, .delta)
        XCTAssertNil(defaults.object(forKey: "PBHistoryFlowPresentation"))
    }

    // MARK: Copy and export

    func testCopyReportRendersWhatTheReviewShows() throws {
        let adapter = try makeAdapter()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("GitXFlowReviewTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        adapter.reportPasteboard = pasteboard
        try adapter.display(Self.report())

        adapter.performHistoryFlowCommand(menuItem(for: .copyReport(.json)))
        let json = try XCTUnwrap(waitForString(on: pasteboard) { $0.contains("\"base\"") })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual((object["target"] as? [String: Any])?["value"] as? String, Self.target.value)

        adapter.performHistoryFlowCommand(menuItem(for: .copyReport(.markdown)))
        let markdown = try XCTUnwrap(waitForString(on: pasteboard) { $0.hasPrefix("# FlowDelta report") })
        XCTAssertTrue(markdown.contains("shippingTotal"), markdown)

        adapter.performHistoryFlowCommand(menuItem(for: .copyReport(.mermaid)))
        XCTAssertNotNil(waitForString(on: pasteboard) { $0.hasPrefix("flowchart") })

        adapter.performHistoryFlowCommand(menuItem(for: .copyReport(.pullRequestComment)))
        // FlowDelta's marker, which lets a bot find and update its earlier comment.
        let comment = try XCTUnwrap(waitForString(on: pasteboard) { $0.contains("<!-- flowdelta:pr-comment -->") })
        XCTAssertTrue(comment.contains("shippingTotal"), comment)
    }

    func testExportWritesTheChosenFormatAndRemembersIt() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())
        let directory = try XCTUnwrap(temporaryDirectory)
        var offeredName: String?
        FlowDeltaAdapterView.chooseExportDestination = { panel, _, completion in
            offeredName = panel.nameFieldStringValue
            guard let formats = self.control(NSPopUpButton.self, "History.Flow.ExportFormat", in: panel.accessoryView) else {
                XCTFail("The export panel has no Format pop-up")
                completion(nil)
                return
            }
            XCTAssertEqual(formats.itemTitles, ["Markdown", "JSON", "Mermaid", "Pull Request Comment"])
            panel.nameFieldStringValue = "Sprint Review.md"
            formats.selectItem(withTitle: "Mermaid")
            XCTAssertTrue(formats.sendAction(formats.action, to: formats.target))
            completion(directory.appendingPathComponent(panel.nameFieldStringValue))
        }

        adapter.performHistoryFlowCommand(menuItem(for: .exportReport))

        XCTAssertEqual(offeredName, "Flow 58b96658..39d18d4b.md")
        let exported = directory.appendingPathComponent("Sprint Review.mmd")
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: exported.path) }, "No exported file")
        XCTAssertTrue(try String(contentsOf: exported, encoding: .utf8).hasPrefix("flowchart"))
        XCTAssertEqual(GitX.ApplicationSettings.historyFlowReviewPreferences.exportFormat, .mermaid)

        offeredName = nil
        FlowDeltaAdapterView.chooseExportDestination = { panel, _, completion in
            offeredName = panel.nameFieldStringValue
            completion(nil)
        }
        adapter.performHistoryFlowCommand(menuItem(for: .exportReport))
        XCTAssertEqual(offeredName, "Flow 58b96658..39d18d4b.mmd", "The remembered format names the next export")
    }

    func testExportFailureIsPresentedOnTheWindow() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report())
        let directory = try XCTUnwrap(temporaryDirectory)
        FlowDeltaAdapterView.chooseExportDestination = { _, _, completion in
            completion(directory.appendingPathComponent("missing/Flow.md"))
        }

        adapter.performHistoryFlowCommand(menuItem(for: .exportReport))

        XCTAssertTrue(waitUntil { self.window?.attachedSheet != nil }, "The failure was not presented")
        if let sheet = window?.attachedSheet {
            window?.endSheet(sheet)
        }
    }

    // MARK: Diagnostics

    func testDiagnosticCodesExplainIncompleteAnalysis() throws {
        let adapter = try makeAdapter()
        try adapter.display(Self.report(limits: AnalysisLimits(maximumFlowNodesPerFunction: 0)))

        let banner = try XCTUnwrap(control(NSTextField.self, "History.Flow.Diagnostics", in: adapter))
        XCTAssertTrue(banner.stringValue.hasPrefix("Flow analysis is incomplete"), banner.stringValue)
        XCTAssertTrue(banner.stringValue.contains("Some files or functions are larger than Flow analyzes."), banner.stringValue)
        try attachScreenshot(of: adapter, named: "Flow diagnostics explain analysis limits")
    }

    func testEmptyReportShowsOmittedFilesInsideTheVisibleOverlay() throws {
        let adapter = try makeAdapter()
        window?.setContentSize(NSSize(width: 540, height: 260))
        let empty = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: Self.base, target: Self.target, files: []))
        let omitted = HistoryFlowDiagnosticInput(
            severity: .warning, path: "Missing.swift", message: "Download its Git LFS content.", code: .resourceLimit
        )
        adapter.display(empty, omitting: [omitted])
        adapter.layoutSubtreeIfNeeded()
        let warning = try XCTUnwrap(control(NSTextView.self, "History.Flow.EmptyDiagnostics", in: adapter))
        XCTAssertFalse(warning.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(warning.string.contains("Missing.swift: Download its Git LFS content."))
        XCTAssertEqual(warning.accessibilityLabel(), warning.string)
        XCTAssertTrue(adapter.reviewView.isHiddenOrHasHiddenAncestor)
        try attachScreenshot(of: adapter, named: "History Flow - Empty Report with Omitted Files")

        try adapter.display(Self.report(), omitting: [omitted])
        XCTAssertTrue(warning.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(warning.string, "")
        let banner = try XCTUnwrap(control(NSTextField.self, "History.Flow.Diagnostics", in: adapter))
        XCTAssertFalse(banner.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(banner.stringValue.contains("Missing.swift:"))
        try attachScreenshot(of: adapter, named: "History Flow - Report with Omitted Files")
    }

    // MARK: Main menu

    func testViewMenuOffersEveryFlowReviewCommand() throws {
        let view = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "View")?.submenu)
        let flowReview = try XCTUnwrap(view.item(withTitle: "Flow Review")?.submenu)
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map(items(in:)) ?? []) }
        }
        let commands = items(in: flowReview).filter { $0.action == #selector(FlowDeltaAdapterView.performHistoryFlowCommand(_:)) }
        XCTAssertEqual(commands.map(\.tag).sorted(), HistoryFlowCommand.all.map(\.tag).sorted())

        func shortcut(_ command: HistoryFlowCommand) -> (String, NSEvent.ModifierFlags)? {
            commands.first { $0.tag == command.tag }.map { ($0.keyEquivalent, $0.keyEquivalentModifierMask) }
        }
        XCTAssertEqual(shortcut(.presentation(.delta))?.0, "1")
        XCTAssertEqual(shortcut(.presentation(.calls))?.1, [.control, .command])
        XCTAssertEqual(shortcut(.slice(.forward))?.0, "\u{F701}")
        XCTAssertEqual(shortcut(.slice(.backward))?.0, "\u{F700}")
        XCTAssertEqual(shortcut(.nextWalkthroughStep)?.0, "]")
        XCTAssertEqual(shortcut(.exportReport)?.0, "e")
        XCTAssertEqual(shortcut(.exportReport)?.1, [.shift, .command])
    }

    // MARK: Helpers

    private func makeAdapter() throws -> FlowDeltaAdapterView {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let adapter = FlowDeltaAdapterView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820))
        window.contentView = adapter
        self.window = window
        return adapter
    }

    private func selectSourceNode(in adapter: FlowDeltaAdapterView) throws {
        try adapter.reviewView.selectGraphNode(withStableID: XCTUnwrap(adapter.reviewView.sourceBackedNodeStableIDs.first))
    }

    private func menuItem(for command: HistoryFlowCommand) -> NSMenuItem {
        let item = NSMenuItem(
            title: "\(command)",
            action: #selector(FlowDeltaAdapterView.performHistoryFlowCommand(_:)),
            keyEquivalent: ""
        )
        item.tag = command.tag
        return item
    }

    private func validate(_ command: HistoryFlowCommand, in adapter: FlowDeltaAdapterView, checked: Bool) -> Bool {
        let item = menuItem(for: command)
        let enabled = adapter.validateMenuItem(item)
        XCTAssertEqual(item.state == .on, checked, "\(command) checked state")
        return enabled
    }

    /// A Git working tree in `directory` holding `files`, untracked.
    private func makeCheckout(in directory: URL, files: [String: String]) throws -> URL {
        let checkout = directory.appendingPathComponent("checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try GitXTestGitFixture.run(["init", "-q"], in: checkout)
        for (path, text) in files {
            let url = checkout.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Written in place: an atomic write's temporary file and rename cost more than the tests need.
            try text.write(to: url, atomically: false, encoding: .utf8)
            // An hour back, so a tracefile written afterwards is newer whatever the clock's resolution. A test that
            // needs a file to be newer sets its time afterwards.
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: url.path)
        }
        return checkout.resolvingSymlinksInPath()
    }

    /// Writes each file under `checkout` with its path's bytes as given, which APFS keeps; Foundation would decompose
    /// them. The checkout stops Git composing the names it lists, so Git lists those bytes too.
    private func writeExactlyNamedFiles(_ files: [String: String], in checkout: URL) throws {
        try GitXTestGitFixture.run(["config", "core.precomposeunicode", "false"], in: checkout)
        for (path, text) in files {
            let url = checkout.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = (checkout.path + "/" + path).withCString { open($0, O_WRONLY | O_CREAT | O_TRUNC, 0o644) }
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(descriptor) }
            let bytes = Array(text.utf8)
            guard write(descriptor, bytes, bytes.count) == bytes.count else { throw POSIXError(.EIO) }
        }
        let listed = try GitXTestGitFixture.run(["ls-files", "-z", "--others"], in: checkout).standardOutput
        for path in files.keys {
            XCTAssertTrue(listed.utf8.split(separator: 0).contains { $0.elementsEqual(path.utf8) }, "Git lists \(path) as written")
        }
    }

    private func control<Control: NSView>(_: Control.Type, _ identifier: String, in root: NSView?) -> Control? {
        guard let root else { return nil }
        var views = [root]
        while let view = views.popLast() {
            if view.accessibilityIdentifier() == identifier, let match = view as? Control {
                return match
            }
            views.append(contentsOf: view.subviews.reversed())
        }
        return nil
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func waitForString(on pasteboard: NSPasteboard, matching predicate: (String) -> Bool) -> String? {
        _ = waitUntil { pasteboard.string(forType: .string).map(predicate) == true }
        return pasteboard.string(forType: .string).flatMap { predicate($0) ? $0 : nil }
    }

    private static func report(
        limits: AnalysisLimits = .default,
        includingOtherFunctions: Bool = true
    ) throws -> RevisionFlowDeltaReport {
        var old = """
        func shippingTotal(_ items: [Int], priority: Bool) -> Int {
            var total = 0
            for item in items {
                total += item
            }
            if priority { total += 10 }
            return total
        }
        """
        var new = """
        func shippingTotal(_ items: [Int], priority: Bool) -> Int {
            guard !items.isEmpty else { return 0 }
            var total = 0
            for item in items {
                total += item
            }
            if (priority) { total += 15 }
            return total
        }
        """
        if includingOtherFunctions {
            old += "\n\nfunc legacyDiscount(_ total: Int) -> Int { total > 100 ? 10 : 0 }"
            new += "\n\nfunc auditOrder(_ items: [Int]) {\n    for item in items { print(item) }\n}"
        }
        return try FlowDeltaAnalyzer().analyze(
            RevisionComparison(
                base: base,
                target: target,
                files: [FileComparison(
                    old: SourceSnapshot(path: "Shipping.swift", revision: base, language: .swift, text: old),
                    new: SourceSnapshot(path: "Shipping.swift", revision: target, language: .swift, text: new)
                )]
            ),
            limits: limits
        )
    }
}

/// Holds a coverage load until the test finishes it, ignoring cancellation as a slow reader might.
// swift6-safety-justification: The lock guards the continuation and URL, the only mutable state.
private final class CoverageReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HistoryFlowLoadedCoverage, any Error>?
    private var url: URL?

    var isWaiting: Bool {
        lock.withLock { continuation != nil }
    }

    func read(_ url: URL) async throws -> HistoryFlowLoadedCoverage {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                self.continuation = continuation
                self.url = url
            }
        }
    }

    func finish(_ outcome: Result<Void, any Error>) {
        let (continuation, url) = lock.withLock {
            defer {
                self.continuation = nil
                self.url = nil
            }
            return (self.continuation, self.url)
        }
        continuation?.resume(with: outcome.map { Self.coverage(named: url?.lastPathComponent ?? "") })
    }

    static func coverage(named name: String) -> HistoryFlowLoadedCoverage {
        HistoryFlowLoadedCoverage(
            bound: HistoryFlowBoundCoverage(
                files: [:],
                binding: HistoryFlowCoverageBinding(states: [:], unmatchedCoveragePathCount: 0)
            ),
            fileName: name
        )
    }
}

/// An open panel that answers at once, as the user would, without showing itself.
private final class AnsweringOpenPanel: NSOpenPanel {
    var response = NSApplication.ModalResponse.cancel
    var answer: URL?
    private(set) var sheetWindow: NSWindow?

    override var url: URL? {
        answer
    }

    override func beginSheetModal(for window: NSWindow, completionHandler handler: @escaping (NSApplication.ModalResponse) -> Void) {
        sheetWindow = window
        handler(response)
    }
}
