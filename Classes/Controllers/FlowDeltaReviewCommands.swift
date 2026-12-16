import AppKit
import FlowDeltaCore
import FlowDeltaExport
import FlowDeltaUI
import GitXCore
import OSLog // swiftlint:disable:this unused_import -- Logger and privacy interpolation require OSLog.
import UniformTypeIdentifiers

/// View ▸ Flow Review: presentation, slice, noise, grouping, overlays, walkthrough, zoom, coverage, uncommitted
/// scope, copy and export commands for the Flow tab.
///
/// Every menu item sends `performHistoryFlowCommand:` with its `HistoryFlowCommand` tag. The History controller
/// routes the action here while another History control is focused, and `HistoryFlowCommandPolicy` decides
/// which items are enabled and checked.
extension FlowDeltaAdapterView: NSMenuItemValidation {
    private static let commandLogger = Logger(subsystem: "com.gitx.gitx", category: "FlowDelta")

    /// Chooses where to export a report. Tests replace it to skip the save panel.
    static var chooseExportDestination: @MainActor (NSSavePanel, NSWindow, @escaping @MainActor (URL?) -> Void)
        -> Void = { panel, window, completion in
            panel.beginSheetModal(for: window) { response in
                completion(response == .OK ? panel.url : nil)
            }
        }

    /// What the Flow tab shows, as far as the Flow Review menu cares.
    var commandContext: HistoryFlowCommandContext {
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return .unavailable }
        var context = HistoryFlowCommandContext.unavailable
        if reviewsUncommittedChanges {
            // The scope on screen, which another window's menu may have changed since; the saved one while loading.
            context.uncommittedScope = displayedUncommittedScope
                ?? ApplicationSettings.historyFlowReviewPreferences.uncommittedScope
        }
        guard let report = displayedReport else { return context }
        let state = reviewView.state
        context.hasReport = true
        context.hasFunction = state.selectedFunctionName != nil
        context.hasSelectedNode = state.selectedNodeStableID != nil
        context.presentation = Self.presentation(state.presentation)
        context.slice = state.slice.map(Self.slice)
        context.noise = HistoryFlowNoiseLevel(rawValue: state.noise.rawValue) ?? .showAll
        context.groupsByConcern = state.groupsByConcern
        context.canStartWalkthrough = !report.functionDeltas.isEmpty
        context.walkthroughStep = state.walkthroughStep
        context.walkthroughStepCount = reviewView.activeWalkthroughSteps.count
        context.collapsesUnchanged = state.collapsesUnchanged ?? false
        context.showsCoverage = state.showsCoverage ?? false
        context.hasCoverage = coverageApplies && loadedCoverage != nil
        context.hasLoadedCoverage = loadedCoverage != nil
        return context
    }

    @objc func performHistoryFlowCommand(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSControl)?.tag
        guard let tag, let command = HistoryFlowCommand(tag: tag) else {
            Self.commandLogger.error("Ignored a Flow Review command without a known tag")
            return
        }
        perform(command)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // Actions the view inherits, such as print:, keep AppKit's default of enabled.
        guard menuItem.action == #selector(performHistoryFlowCommand(_:)) else { return true }
        guard let command = HistoryFlowCommand(tag: menuItem.tag) else { return false }
        let state = HistoryFlowCommandPolicy.state(for: command, in: commandContext)
        menuItem.state = state.isChecked ? .on : .off
        return state.isEnabled
    }

    /// Runs `command` when the policy allows it. Review changes made here are the user's, so they are remembered.
    func perform(_ command: HistoryFlowCommand) {
        let context = commandContext
        guard HistoryFlowCommandPolicy.state(for: command, in: context).isEnabled else {
            Self.commandLogger.notice("Flow Review command \(String(describing: command), privacy: .public) is unavailable")
            return
        }
        Self.commandLogger.info("Performing Flow Review command \(String(describing: command), privacy: .public)")
        switch command {
        case let .presentation(presentation):
            reviewView.setPresentation(Self.flowPresentation(presentation))
            rememberPreference(.presentation(presentation))
        case let .slice(direction):
            // Choosing the checked slice again hides it, like any checked menu item.
            let next = context.slice == direction ? nil : direction
            rememberPreference(.slice(next))
            reviewView.setSlice(next.map(Self.flowSlice))
        case let .noise(level):
            // A host change: FlowDelta does not report it back, so the overlays are refreshed here.
            reviewView.setNoise(FlowNoisePolicy(rawValue: level.rawValue) ?? .showAll)
            noiseDidChange(to: level)
        case .toggleGroupByConcern:
            reviewView.setGroupsByConcern(!context.groupsByConcern)
            rememberPreference(.groupByConcern(!context.groupsByConcern))
        case .toggleCollapseUnchanged:
            reviewView.setCollapsesUnchanged(!context.collapsesUnchanged)
            rememberPreference(.collapseUnchanged(!context.collapsesUnchanged))
        case .toggleShowCoverage:
            reviewView.setShowsCoverage(!context.showsCoverage)
            rememberPreference(.showCoverage(!context.showsCoverage))
        case .startWalkthrough:
            reviewView.startWalkthrough()
        case .nextWalkthroughStep:
            reviewView.showNextWalkthroughStep()
        case .previousWalkthroughStep:
            reviewView.showPreviousWalkthroughStep()
        case .endWalkthrough:
            reviewView.endWalkthrough()
        case .zoomIn:
            reviewView.zoomIn()
        case .zoomOut:
            reviewView.zoomOut()
        case .zoomToActualSize:
            reviewView.zoomToActualSize()
        case .zoomToFit:
            reviewView.zoomToFit()
        case let .copyReport(format):
            copyReport(as: format)
        case .exportReport:
            exportReport()
        case .loadCoverage:
            loadCoverage()
        case .clearCoverage:
            loadedCoverage = nil
            announce("Cleared the coverage.")
        case let .uncommittedScope(scope):
            rememberPreference(.uncommittedScope(scope))
            reload()
            NotificationCenter.default.post(name: Self.uncommittedScopeDidChange, object: self)
        }
    }

    // MARK: Coverage

    /// Asks for an LCOV tracefile or a Go cover profile and keeps it for this window's reviews of the working tree,
    /// the index and HEAD.
    private func loadCoverage() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = "Load Coverage"
        panel.prompt = "Load"
        panel.message = "Choose an LCOV tracefile or a Go cover profile from a test run of this working tree."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        Self.commandLogger.notice("Presenting the coverage open panel")
        Self.chooseCoverageFile(panel, window) { [weak self] url in
            guard let url else {
                Self.commandLogger.info("Cancelled loading coverage")
                return
            }
            self?.loadCoverage(from: url)
        }
    }

    /// Reads the coverage file at `url` off the main actor and keeps it for this window.
    private func loadCoverage(from url: URL) {
        let workingDirectory = repositoryWorkingDirectory
        coverageTask?.cancel()
        coverageTask = Task { [weak self] in
            do {
                let coverage = try await Self.readCoverage(at: url, workingDirectory: workingDirectory)
                try Task.checkCancellation()
                self?.useCoverage(coverage)
            } catch is CancellationError {
                Self.commandLogger.debug("Cancelled a superseded coverage load")
            } catch {
                self?.reportCoverageFailure(error)
            }
        }
    }

    #if DEBUG
        /// Loads coverage as Load Coverage… does, for History tests that cannot reach the open panel.
        // swiftlint:disable:next unused_declaration -- History XCTest reaches this DEBUG-only hook by selector.
        @objc func loadCoverageForTesting(at url: URL) {
            loadCoverage(from: url)
        }
    #endif

    /// Keeps `coverage` for this window. A commit under review may be HEAD, which only a reload can tell.
    func useCoverage(_ coverage: HistoryFlowLoadedCoverage) {
        loadedCoverage = coverage
        Self.commandLogger.notice(
            "Loaded coverage of \(coverage.data.files.count) files from \(coverage.fileName, privacy: .private)"
        )
        announce("Loaded coverage from \(coverage.fileName).")
        if displayedReport != nil, !coverageApplies {
            reload(keepingDisplayedReport: true)
        }
    }

    private func reportCoverageFailure(_ error: any Error) {
        Self.commandLogger.error("Loading coverage failed: \(String(describing: error), privacy: .private)")
        guard let window else { return }
        presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
    }

    /// Reads and parses a coverage file of at most `HistoryFlowCoveragePolicy.maximumBytes`, and finds what its
    /// paths start with in `workingDirectory`.
    @concurrent
    nonisolated static func readCoverage(at url: URL, workingDirectory: URL?) async throws -> HistoryFlowLoadedCoverage {
        let name = url.lastPathComponent
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: HistoryFlowCoveragePolicy.maximumBytes + 1) ?? Data()
        } catch {
            throw HistoryFlowCoverageLoadError(fileName: name, reason: error.localizedDescription)
        }
        guard data.count <= HistoryFlowCoveragePolicy.maximumBytes else {
            throw HistoryFlowCoverageLoadError(
                fileName: name,
                reason: "It is larger than \(HistoryFlowCoveragePolicy.maximumBytes / (1024 * 1024)) MB."
            )
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw HistoryFlowCoverageLoadError(fileName: name, reason: "It is not UTF-8 text.")
        }
        let coverage: CoverageData
        do {
            coverage = try CoverageFormat.parse(detecting: text)
        } catch {
            throw HistoryFlowCoverageLoadError(fileName: name, reason: String(describing: error))
        }
        let format: HistoryFlowCoverageFormat = CoverageFormat.detect(text) == .goCoverProfile ? .goProfile : .lcov
        var rootModule: String?
        if format == .goProfile, let workingDirectory {
            // A Go profile names files by import path, under the module the root go.mod declares.
            let manifest = workingDirectory.appendingPathComponent("go.mod", isDirectory: false)
            rootModule = (try? FileHandle(forReadingFrom: manifest)).flatMap { handle in
                defer { try? handle.close() }
                return try? handle.read(upToCount: 1024 * 1024)
            }.flatMap { String(data: $0, encoding: .utf8) }.flatMap(HistoryFlowGoModules.moduleName(in:))
        }
        let root = workingDirectory.flatMap {
            HistoryFlowCoveragePolicy.root(for: format, workingDirectory: $0, rootGoModule: rootModule)
        }
        return HistoryFlowLoadedCoverage(data: coverage, root: root, fileName: name)
    }

    // MARK: Copy and export

    /// The report renders as the review shows it: with its noise level and concern grouping.
    private var exportOptions: FlowDeltaExportOptions {
        let state = reviewView.state
        return FlowDeltaExportOptions(noise: state.noise, groupByConcern: state.groupsByConcern)
    }

    private func copyReport(as format: HistoryFlowExportFormat) {
        guard let report = displayedReport else { return }
        let options = exportOptions
        let pasteboard = reportPasteboard
        copyTask?.cancel()
        copyTask = Task { [weak self] in
            do {
                let text = try await Self.render(report, format: format, options: options)
                try Task.checkCancellation()
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                Self.commandLogger.notice(
                    "Copied the Flow report as \(format.rawValue, privacy: .public), \(text.utf8.count) bytes"
                )
                self?.announce("Copied the Flow report as \(format.displayName).")
            } catch is CancellationError {
                Self.commandLogger.debug("Cancelled a superseded Flow report copy")
            } catch {
                self?.reportExportFailure(error)
            }
        }
    }

    private func exportReport() {
        guard let report = displayedReport, let window else { return }
        let preferences = ApplicationSettings.historyFlowReviewPreferences
        let panel = NSSavePanel()
        panel.title = "Export Flow Report"
        panel.prompt = "Export"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let formats = NSPopUpButton(frame: .zero, pullsDown: false)
        formats.addItems(withTitles: HistoryFlowExportFormat.allCases.map(\.displayName))
        formats.setAccessibilityIdentifier("History.Flow.ExportFormat")
        formats.setAccessibilityLabel("Format")
        let label = NSTextField(labelWithString: "Format:")
        let accessory = NSStackView(views: [label, formats])
        accessory.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = accessory

        let chooser = ExportFormatChooser(panel: panel, report: report)
        chooser.select(preferences.exportFormat)
        formats.selectItem(at: HistoryFlowExportFormat.allCases.firstIndex(of: preferences.exportFormat) ?? 0)
        formats.target = chooser
        formats.action = #selector(ExportFormatChooser.formatChanged(_:))

        let options = exportOptions
        Self.commandLogger.notice("Presenting the Flow report export panel")
        Self.chooseExportDestination(panel, window) { [weak self] url in
            guard let url else {
                Self.commandLogger.info("Cancelled the Flow report export")
                return
            }
            let format = chooser.format
            ApplicationSettings.saveHistoryFlowPreference(.exportFormat(format))
            self?.exportTask?.cancel()
            self?.exportTask = Task { [weak self] in
                do {
                    try await Self.write(report, format: format, options: options, to: url)
                    Self.commandLogger.notice("Exported the Flow report as \(format.rawValue, privacy: .public)")
                    self?.announce("Exported the Flow report.")
                } catch is CancellationError {
                    Self.commandLogger.debug("Cancelled a superseded Flow report export")
                } catch {
                    self?.reportExportFailure(error)
                }
            }
        }
    }

    /// Tells VoiceOver that a copy, export or coverage load finished, since none moves focus.
    private func announce(_ message: String) {
        Self.commandLogger.info("Flow announcement: \(message, privacy: .public)")
        NSAccessibility.post(
            element: self,
            notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
    }

    private func reportExportFailure(_ error: any Error) {
        Self.commandLogger.error("Flow report copy or export failed: \(String(describing: error), privacy: .private)")
        guard let window else { return }
        presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
    }

    @concurrent
    private nonisolated static func render(
        _ report: RevisionFlowDeltaReport,
        format: HistoryFlowExportFormat,
        options: FlowDeltaExportOptions
    ) async throws -> String {
        try text(of: report, format: format, options: options)
    }

    @concurrent
    private nonisolated static func write(
        _ report: RevisionFlowDeltaReport,
        format: HistoryFlowExportFormat,
        options: FlowDeltaExportOptions,
        to url: URL
    ) async throws {
        let text = try text(of: report, format: format, options: options)
        try Task.checkCancellation()
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    private nonisolated static func text(
        of report: RevisionFlowDeltaReport,
        format: HistoryFlowExportFormat,
        options: FlowDeltaExportOptions
    ) throws -> String {
        switch format {
        case .markdown: try FlowDeltaReportExporter().render(report, format: .markdown, options: options)
        case .json: try FlowDeltaReportExporter().render(report, format: .json, options: options)
        case .mermaid: try FlowDeltaReportExporter().render(report, format: .mermaid, options: options)
        // Within GitHub's comment limit, with a marker a bot can find to update its earlier comment.
        case .pullRequestComment: PullRequestCommentExporter().render(report, options: options)
        }
    }

    // MARK: Mapping between GitX and FlowDelta

    static func presentation(_ presentation: FlowReviewPresentation) -> HistoryFlowPresentation {
        switch presentation {
        case .delta: .delta
        case .beforeAfter: .beforeAfter
        case .calls: .calls
        }
    }

    static func flowPresentation(_ presentation: HistoryFlowPresentation) -> FlowReviewPresentation {
        switch presentation {
        case .delta: .delta
        case .beforeAfter: .beforeAfter
        case .calls: .calls
        }
    }

    static func slice(_ direction: FlowSliceDirection) -> HistoryFlowSliceDirection {
        switch direction {
        case .forward: .forward
        case .backward: .backward
        }
    }

    static func flowSlice(_ direction: HistoryFlowSliceDirection) -> FlowSliceDirection {
        switch direction {
        case .forward: .forward
        case .backward: .backward
        }
    }
}

/// Coverage loaded from a file, with what its paths start with before the repository-relative path.
struct HistoryFlowLoadedCoverage: Sendable {
    let data: CoverageData
    let root: String?
    let fileName: String
}

/// Why a coverage file could not be loaded.
struct HistoryFlowCoverageLoadError: LocalizedError {
    let fileName: String
    let reason: String

    var errorDescription: String? {
        "Could not load coverage from “\(fileName)”."
    }

    var failureReason: String? {
        reason
    }
}

/// Keeps the export panel's file name and type in step with its Format pop-up.
@MainActor
private final class ExportFormatChooser: NSObject {
    private let panel: NSSavePanel
    private let report: RevisionFlowDeltaReport
    private(set) var format: HistoryFlowExportFormat = .markdown
    private var hasSuggestedName = false

    init(panel: NSSavePanel, report: RevisionFlowDeltaReport) {
        self.panel = panel
        self.report = report
    }

    func select(_ format: HistoryFlowExportFormat) {
        let name: String
        if hasSuggestedName {
            let current = panel.nameFieldStringValue
            let file = current as NSString
            let basename = file.pathExtension.caseInsensitiveCompare(self.format.fileExtension) == .orderedSame
                ? file.deletingPathExtension : current
            name = basename.isEmpty ? basename : "\(basename).\(format.fileExtension)"
        } else {
            name = HistoryFlowExportPolicy.fileName(base: report.base.value, target: report.target.value, format: format)
            hasSuggestedName = true
        }
        self.format = format
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .plainText]
        panel.nameFieldStringValue = name
    }

    @objc func formatChanged(_ sender: NSPopUpButton) {
        guard HistoryFlowExportFormat.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        select(HistoryFlowExportFormat.allCases[sender.indexOfSelectedItem])
    }
}
