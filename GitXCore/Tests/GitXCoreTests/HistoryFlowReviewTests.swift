import GitXCore
import XCTest

final class HistoryFlowReviewTests: XCTestCase {
    private let reviewing = HistoryFlowCommandContext(
        hasReport: true,
        hasFunction: true,
        hasSelectedNode: true,
        presentation: .delta,
        slice: .forward,
        noise: .hideCosmetic,
        groupsByConcern: true,
        canStartWalkthrough: true,
        walkthroughStep: nil,
        walkthroughStepCount: 0
    )

    func testPreferenceKeysAreStable() {
        XCTAssertEqual(ApplicationPreferenceKey.historyFlowPresentation.rawValue, "PBHistoryFlowPresentation")
        XCTAssertEqual(ApplicationPreferenceKey.historyFlowSliceDirection.rawValue, "PBHistoryFlowSliceDirection")
        XCTAssertEqual(ApplicationPreferenceKey.historyFlowNoiseLevel.rawValue, "PBHistoryFlowNoiseLevel")
        XCTAssertEqual(ApplicationPreferenceKey.historyFlowGroupsByConcern.rawValue, "PBHistoryFlowGroupsByConcern")
        XCTAssertEqual(ApplicationPreferenceKey.historyFlowExportFormat.rawValue, "PBHistoryFlowExportFormat")
        XCTAssertEqual(ApplicationPreferenceKey.historyFlowCollapsesUnchanged.rawValue, "PBHistoryFlowCollapsesUnchanged")
        XCTAssertEqual(ApplicationPreferenceKey.historyFlowShowsCoverage.rawValue, "PBHistoryFlowShowsCoverage")
        XCTAssertEqual(ApplicationPreferenceKey.historyFlowUncommittedScope.rawValue, "PBHistoryFlowUncommittedScope")
    }

    func testMissingPreferencesHideCosmeticNoiseAndShowTheDeltaWithoutASlice() {
        let preferences = HistoryFlowReviewPreferences(reading: { _ in nil })
        XCTAssertEqual(preferences, .default)
        XCTAssertEqual(preferences.presentation, .delta)
        XCTAssertNil(preferences.slice)
        XCTAssertEqual(preferences.noise, .hideCosmetic)
        XCTAssertFalse(preferences.groupsByConcern)
        XCTAssertEqual(preferences.exportFormat, .markdown)
        XCTAssertFalse(preferences.collapsesUnchanged)
        XCTAssertFalse(preferences.showsCoverage)
        XCTAssertEqual(preferences.uncommittedScope, .all, "The Uncommitted Changes row reviews what it counts")
    }

    func testStoredPreferencesRoundTrip() {
        let chosen = HistoryFlowReviewPreferences(
            presentation: .beforeAfter,
            slice: .backward,
            noise: .showAll,
            groupsByConcern: true,
            exportFormat: .mermaid,
            collapsesUnchanged: true,
            showsCoverage: true,
            uncommittedScope: .staged
        )
        var store: [String: Any] = [:]
        for (key, value) in chosen.storedValues {
            switch value {
            case let .string(text): store[key.rawValue] = text
            case let .bool(flag): store[key.rawValue] = flag
            }
        }
        XCTAssertEqual(store["PBHistoryFlowPresentation"] as? String, "before-after")
        XCTAssertEqual(store["PBHistoryFlowSliceDirection"] as? String, "backward")
        XCTAssertEqual(store["PBHistoryFlowNoiseLevel"] as? String, "show-all")
        XCTAssertEqual(store["PBHistoryFlowGroupsByConcern"] as? Bool, true)
        XCTAssertEqual(store["PBHistoryFlowExportFormat"] as? String, "mermaid")
        XCTAssertEqual(store["PBHistoryFlowCollapsesUnchanged"] as? Bool, true)
        XCTAssertEqual(store["PBHistoryFlowShowsCoverage"] as? Bool, true)
        XCTAssertEqual(store["PBHistoryFlowUncommittedScope"] as? String, "staged")
        XCTAssertEqual(HistoryFlowReviewPreferences(reading: { store[$0.rawValue] }), chosen)

        var cleared = chosen
        cleared.slice = nil
        XCTAssertTrue(cleared.storedValues.contains { $0.key == .historyFlowSliceDirection && $0.value == .string("none") })
        store["PBHistoryFlowSliceDirection"] = "none"
        XCTAssertNil(HistoryFlowReviewPreferences(reading: { store[$0.rawValue] }).slice)
    }

    func testUnknownOrMistypedPreferencesFallBackOneByOne() {
        let store: [String: Any] = [
            "PBHistoryFlowPresentation": "graph",
            "PBHistoryFlowSliceDirection": 1,
            "PBHistoryFlowNoiseLevel": "hide-formatting",
            "PBHistoryFlowGroupsByConcern": "yes",
            "PBHistoryFlowExportFormat": "xml",
            "PBHistoryFlowCollapsesUnchanged": "yes",
            "PBHistoryFlowUncommittedScope": "everything",
        ]
        let preferences = HistoryFlowReviewPreferences(reading: { store[$0.rawValue] })
        XCTAssertEqual(preferences.presentation, .delta)
        XCTAssertNil(preferences.slice)
        XCTAssertEqual(preferences.noise, .hideFormatting, "A valid value survives beside invalid ones")
        XCTAssertFalse(preferences.groupsByConcern)
        XCTAssertEqual(preferences.exportFormat, .markdown)
        XCTAssertFalse(preferences.collapsesUnchanged)
        XCTAssertEqual(preferences.uncommittedScope, .all)

        let unknownSlice = HistoryFlowReviewPreferences(reading: { $0 == .historyFlowSliceDirection ? "sideways" : nil })
        XCTAssertNil(unknownSlice.slice)
    }

    func testEachExplicitFlowChoiceWritesItsOwnPreference() {
        let cases: [(HistoryFlowPreferenceChange, ApplicationPreferenceKey, HistoryFlowStoredValue)] = [
            (.presentation(.calls), .historyFlowPresentation, .string("calls")),
            (.slice(.backward), .historyFlowSliceDirection, .string("backward")),
            (.slice(nil), .historyFlowSliceDirection, .string("none")),
            (.noise(.showAll), .historyFlowNoiseLevel, .string("show-all")),
            (.groupByConcern(true), .historyFlowGroupsByConcern, .bool(true)),
            (.exportFormat(.mermaid), .historyFlowExportFormat, .string("mermaid")),
            (.collapseUnchanged(true), .historyFlowCollapsesUnchanged, .bool(true)),
            (.showCoverage(false), .historyFlowShowsCoverage, .bool(false)),
            (.uncommittedScope(.unstaged), .historyFlowUncommittedScope, .string("unstaged")),
        ]
        for (choice, key, value) in cases {
            XCTAssertEqual(choice.storedValue.key, key)
            XCTAssertEqual(choice.storedValue.value, value)
        }
    }

    func testTheDesiredSliceSurvivesNavigationUntilExplicitlyCleared() {
        func context(_ function: String, node: String? = nil, delta: Bool = true, walkthrough: Bool = false, slice: Bool = false)
            -> HistoryFlowSlicePreference.ReviewContext
        {
            .init(isShowingDelta: delta, isInWalkthrough: walkthrough, hasVisibleSlice: slice, function: function, node: node)
        }
        var preference = HistoryFlowSlicePreference()
        preference.direction = .backward
        XCTAssertEqual(preference.sliceToRestore(in: context("one")), .backward)
        XCTAssertNil(preference.sliceToRestore(in: context("one", node: "start", slice: true)))
        XCTAssertEqual(preference.sliceToRestore(in: context("two")), .backward)
        XCTAssertNil(preference.sliceToRestore(in: context("two", delta: false)))
        XCTAssertEqual(preference.sliceToRestore(in: context("two")), .backward)
        XCTAssertNil(preference.sliceToRestore(in: context("two", node: "end", walkthrough: true)))
        XCTAssertEqual(preference.sliceToRestore(in: context("two", node: "end")), .backward)
        XCTAssertNil(preference.sliceToRestore(in: context("two", node: "end")))
        preference.direction = nil
        XCTAssertNil(preference.sliceToRestore(in: context("one")))
    }

    func testNoiseLevelsUseFlowDeltaSpellingsAndMenuTitles() {
        XCTAssertEqual(HistoryFlowNoiseLevel.allCases.map(\.rawValue), ["show-all", "hide-formatting", "hide-cosmetic"])
        XCTAssertEqual(
            HistoryFlowNoiseLevel.allCases.map(\.menuTitle),
            ["Show All Changes", "Hide Formatting", "Hide Cosmetic Changes"]
        )
        XCTAssertEqual(
            HistoryFlowExportFormat.allCases.map(\.displayName),
            ["Markdown", "JSON", "Mermaid", "Pull Request Comment"]
        )
        XCTAssertEqual(HistoryFlowExportFormat.allCases.map(\.fileExtension), ["md", "json", "mmd", "md"])
    }

    func testEveryCommandHasAUniqueTagThatRoundTrips() {
        let tags = HistoryFlowCommand.all.map(\.tag)
        XCTAssertEqual(Set(tags).count, tags.count)
        XCTAssertEqual(HistoryFlowCommand.all.count, 29)
        for command in HistoryFlowCommand.all {
            XCTAssertEqual(HistoryFlowCommand(tag: command.tag), command)
        }
        XCTAssertNil(HistoryFlowCommand(tag: 0))
        XCTAssertNil(HistoryFlowCommand(tag: 103))
    }

    func testEveryCommandIsDisabledWithoutAReport() {
        for command in HistoryFlowCommand.all {
            XCTAssertEqual(
                HistoryFlowCommandPolicy.state(for: command, in: .unavailable),
                HistoryFlowCommandState(isEnabled: false, isChecked: false),
                "\(command)"
            )
        }
    }

    func testPresentationsAndSlicesNeedAFunctionAndSlicesNeedASelectedNodeInTheDelta() {
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .presentation(.delta), in: reviewing),
            HistoryFlowCommandState(isEnabled: true, isChecked: true)
        )
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .presentation(.calls), in: reviewing),
            HistoryFlowCommandState(isEnabled: true, isChecked: false)
        )
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .slice(.forward), in: reviewing),
            HistoryFlowCommandState(isEnabled: true, isChecked: true)
        )
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .slice(.backward), in: reviewing),
            HistoryFlowCommandState(isEnabled: true, isChecked: false)
        )

        var unselected = reviewing
        unselected.hasSelectedNode = false
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .slice(.forward), in: unselected),
            HistoryFlowCommandState(isEnabled: false, isChecked: false)
        )
        XCTAssertTrue(HistoryFlowCommandPolicy.state(for: .presentation(.calls), in: unselected).isEnabled)

        var calls = reviewing
        calls.presentation = .calls
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .slice(.forward), in: calls),
            HistoryFlowCommandState(isEnabled: false, isChecked: false)
        )

        var entity = reviewing
        entity.hasFunction = false
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .presentation(.delta), in: entity),
            HistoryFlowCommandState(isEnabled: false, isChecked: false)
        )
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .slice(.forward), in: entity),
            HistoryFlowCommandState(isEnabled: false, isChecked: false)
        )
        XCTAssertTrue(HistoryFlowCommandPolicy.state(for: .noise(.showAll), in: entity).isEnabled)
        XCTAssertTrue(HistoryFlowCommandPolicy.state(for: .copyReport(.json), in: entity).isEnabled)
        XCTAssertTrue(HistoryFlowCommandPolicy.state(for: .exportReport, in: entity).isEnabled)
    }

    func testNoiseAndGroupingReflectTheReview() {
        XCTAssertEqual(
            HistoryFlowNoiseLevel.allCases.map { HistoryFlowCommandPolicy.state(for: .noise($0), in: reviewing) },
            [
                HistoryFlowCommandState(isEnabled: true, isChecked: false),
                HistoryFlowCommandState(isEnabled: true, isChecked: false),
                HistoryFlowCommandState(isEnabled: true, isChecked: true),
            ]
        )
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .toggleGroupByConcern, in: reviewing),
            HistoryFlowCommandState(isEnabled: true, isChecked: true)
        )
    }

    func testWalkthroughCommandsFollowTheStepOnScreen() {
        func enabled(_ command: HistoryFlowCommand, step: Int?, canStart: Bool = true) -> Bool {
            var context = reviewing
            context.canStartWalkthrough = canStart
            context.walkthroughStep = step
            context.walkthroughStepCount = step == nil ? 0 : 3
            return HistoryFlowCommandPolicy.state(for: command, in: context).isEnabled
        }
        XCTAssertTrue(enabled(.startWalkthrough, step: nil))
        XCTAssertFalse(enabled(.startWalkthrough, step: nil, canStart: false), "No function changed")
        XCTAssertFalse(enabled(.startWalkthrough, step: 0), "A walkthrough is already running")
        XCTAssertFalse(enabled(.nextWalkthroughStep, step: nil))
        XCTAssertFalse(enabled(.previousWalkthroughStep, step: nil))
        XCTAssertTrue(enabled(.nextWalkthroughStep, step: 0))
        XCTAssertFalse(enabled(.previousWalkthroughStep, step: 0))
        XCTAssertTrue(enabled(.nextWalkthroughStep, step: 1))
        XCTAssertTrue(enabled(.previousWalkthroughStep, step: 1))
        XCTAssertFalse(enabled(.nextWalkthroughStep, step: 2))
        XCTAssertTrue(enabled(.previousWalkthroughStep, step: 2))
    }

    func testOverlayTogglesReflectTheReviewAndCoverageNeedsCoverageForThisComparison() {
        var context = reviewing
        context.collapsesUnchanged = true
        context.showsCoverage = true
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .toggleCollapseUnchanged, in: context),
            HistoryFlowCommandState(isEnabled: true, isChecked: true)
        )
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .toggleShowCoverage, in: context),
            HistoryFlowCommandState(isEnabled: false, isChecked: true),
            "The saved choice shows while this comparison has no coverage"
        )
        context.hasCoverage = true
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .toggleShowCoverage, in: context),
            HistoryFlowCommandState(isEnabled: true, isChecked: true)
        )
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .toggleCollapseUnchanged, in: reviewing),
            HistoryFlowCommandState(isEnabled: true, isChecked: false)
        )
    }

    func testCoverageCanAlwaysBeLoadedAndClearedOnlyOnceLoaded() {
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .loadCoverage, in: reviewing),
            HistoryFlowCommandState(isEnabled: true, isChecked: false)
        )
        XCTAssertFalse(HistoryFlowCommandPolicy.state(for: .clearCoverage, in: reviewing).isEnabled)
        var loaded = reviewing
        loaded.hasLoadedCoverage = true
        XCTAssertTrue(HistoryFlowCommandPolicy.state(for: .clearCoverage, in: loaded).isEnabled)
    }

    /// Coverage belongs to the window: Clear Coverage stops a first load, and clears loaded coverage, while the
    /// comparison is still loading and no report is on screen.
    func testClearCoverageAppliesWhileLoadingAndWithoutAReport() {
        var loading = reviewing
        loading.isLoadingCoverage = true
        XCTAssertEqual(
            HistoryFlowCommandPolicy.state(for: .clearCoverage, in: loading),
            HistoryFlowCommandState(isEnabled: true, isChecked: false)
        )
        var noReport = HistoryFlowCommandContext.unavailable
        XCTAssertFalse(HistoryFlowCommandPolicy.state(for: .clearCoverage, in: noReport).isEnabled)
        noReport.isLoadingCoverage = true
        XCTAssertTrue(HistoryFlowCommandPolicy.state(for: .clearCoverage, in: noReport).isEnabled)
        noReport.isLoadingCoverage = false
        noReport.hasLoadedCoverage = true
        XCTAssertTrue(HistoryFlowCommandPolicy.state(for: .clearCoverage, in: noReport).isEnabled)
        XCTAssertFalse(
            HistoryFlowCommandPolicy.state(for: .loadCoverage, in: noReport).isEnabled,
            "Loading needs a report to bind to"
        )
    }

    func testZoomNeedsAGraphAndEndWalkthroughNeedsAWalkthrough() {
        for command in [HistoryFlowCommand.zoomIn, .zoomOut, .zoomToActualSize, .zoomToFit] {
            XCTAssertEqual(
                HistoryFlowCommandPolicy.state(for: command, in: reviewing),
                HistoryFlowCommandState(isEnabled: true, isChecked: false),
                "\(command)"
            )
            var entity = reviewing
            entity.hasFunction = false
            XCTAssertFalse(HistoryFlowCommandPolicy.state(for: command, in: entity).isEnabled, "\(command) needs a function")
        }
        XCTAssertFalse(HistoryFlowCommandPolicy.state(for: .endWalkthrough, in: reviewing).isEnabled)
        var walking = reviewing
        walking.walkthroughStep = 0
        walking.walkthroughStepCount = 2
        XCTAssertTrue(HistoryFlowCommandPolicy.state(for: .endWalkthrough, in: walking).isEnabled)
    }

    /// The scope applies to the Uncommitted Changes row even while it shows a message rather than a report, as
    /// when nothing in the chosen scope changed.
    func testTheUncommittedScopeAppliesWhileTheUncommittedRowIsReviewed() {
        var context = HistoryFlowCommandContext.unavailable
        context.uncommittedScope = .staged
        XCTAssertEqual(
            HistoryFlowUncommittedScope.allCases.map { HistoryFlowCommandPolicy.state(for: .uncommittedScope($0), in: context) },
            [
                HistoryFlowCommandState(isEnabled: true, isChecked: false),
                HistoryFlowCommandState(isEnabled: true, isChecked: true),
                HistoryFlowCommandState(isEnabled: true, isChecked: false),
            ]
        )
        XCTAssertFalse(HistoryFlowCommandPolicy.state(for: .zoomIn, in: context).isEnabled, "Other commands need a report")
        XCTAssertFalse(HistoryFlowCommandPolicy.state(for: .uncommittedScope(.all), in: reviewing).isEnabled,
                       "A commit has no uncommitted scope")
    }

    func testThePullRequestCommentIsMarkdownForGitHub() {
        XCTAssertEqual(HistoryFlowExportFormat.pullRequestComment.rawValue, "pull-request-comment")
        XCTAssertEqual(HistoryFlowCommand.copyReport(.pullRequestComment).tag, 153)
        XCTAssertEqual(
            HistoryFlowPreferenceChange.exportFormat(.pullRequestComment).storedValue.value,
            .string("pull-request-comment")
        )
    }

    func testExportFileNamesAbbreviateRevisionsAndDropUnsafeCharacters() {
        XCTAssertEqual(
            HistoryFlowExportPolicy.fileName(
                base: "58b966582ddd632593afb6101a147740c244ec89",
                target: "39d18d4b9960adf8bf01026a5471c98d62fa3f64",
                format: .markdown
            ),
            "Flow 58b96658..39d18d4b.md"
        )
        XCTAssertEqual(
            HistoryFlowExportPolicy.fileName(base: "a/b:c", target: "HEAD", format: .json),
            "Flow abc..HEAD.json"
        )
        XCTAssertEqual(
            HistoryFlowExportPolicy.fileName(base: "../", target: "", format: .mermaid),
            "Flow revision..revision.mmd"
        )
    }
}
