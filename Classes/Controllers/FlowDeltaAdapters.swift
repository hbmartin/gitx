import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaUI
import GitXCore
import OSLog // swiftlint:disable:this unused_import -- Logger and privacy interpolation require OSLog.

@MainActor
@objc(PBFlowDeltaAdapterView)
final class FlowDeltaAdapterView: NSView, FlowDeltaReviewViewDelegate {
    private nonisolated static let logger = Logger(subsystem: "com.gitx.gitx", category: "FlowDelta")
    /// Selection changes made while scrolling the commit list are coalesced so
    /// a held arrow key does not start one git chain per row.
    static let selectionDebounce: Duration = .milliseconds(150)
    /// What the Flow tab says when `request`, or the commit on screen, changes no file Flow can analyze.
    static func noAnalyzableFilesMessage(for request: HistoryFlowRevisionRequest?) -> String {
        HistoryFlowEmptyReport.summary(for: request) + "\nSupported languages: "
            + SourceLanguage.allCases.map(\.displayName).joined(separator: ", ") + "."
    }

    @IBOutlet private weak var historyController: PBGitHistoryController?

    private let contentStack = NSStackView()
    /// The embedded review. Flow Review menu commands drive it (see FlowDeltaReviewCommands.swift).
    let reviewView = FlowDeltaReviewView()
    /// The report the review shows, or nil while a message, the progress overlay or nothing is shown.
    private(set) var displayedReport: RevisionFlowDeltaReport?
    /// Where Copy Flow Report As puts its text. Tests use a private pasteboard.
    var reportPasteboard = NSPasteboard.general
    var exportTask: Task<Void, Never>?
    var copyTask: Task<Void, Never>?
    private var slicePreference = HistoryFlowSlicePreference()
    private let diagnosticsBanner = NSStackView()
    private let diagnosticsLabel = NSTextField(wrappingLabelWithString: "")
    private let statusOverlay = NSVisualEffectView()
    private let statusLabel = NSTextField(labelWithString: "Select a commit to review its flow delta.")
    private let emptyDiagnosticsScroll = NSTextView.scrollableTextView()
    private var centeredStatus: NSLayoutConstraint!
    private var topStatus: NSLayoutConstraint!
    private let progressIndicator = NSProgressIndicator()
    private var selectionObservation: NSKeyValueObservation?
    private var tabObservation: NSKeyValueObservation?
    private var analysisTask: Task<Void, Never>?
    private var overlayTask: Task<Void, Never>?
    var coverageTask: Task<Void, Never>?
    /// Counts overlay refreshes, so a slower earlier one never replaces a later one.
    private var overlayGeneration = 0
    private var indexObservation: (any NSObjectProtocol)?
    private var scopeObservation: (any NSObjectProtocol)?
    /// The request whose outcome the view currently shows or is loading, and whether loading it failed. It is
    /// cleared whenever the view stops representing it, so the next matching decision loads again; a failed load
    /// stays represented, so an index refresh retries it.
    private var requestState = HistoryFlowRequestState()
    /// The scope of the review of uncommitted changes on screen, which the Flow Review menu checks.
    var displayedUncommittedScope: HistoryFlowUncommittedScope? {
        requestState.request.flatMap(HistoryFlowUncommittedScope.init(request:))
    }

    /// Posted when the Flow Review menu chooses another uncommitted scope, so every History window reviewing
    /// uncommitted changes shows it. The object is the adapter whose menu chose it.
    static let uncommittedScopeDidChange = Notification.Name("HistoryFlowUncommittedScopeDidChange")
    /// Whether the History selection is the Uncommitted Changes row, whose scope the Flow Review menu chooses.
    private(set) var reviewsUncommittedChanges = false
    /// The files the report on screen left out, so a reload that finds nothing new can keep the review as it is.
    private var displayedOmissions: [HistoryFlowDiagnosticInput] = []
    #if DEBUG
        /// How many reloads found the review on screen unchanged and kept it.
        @objc private(set) var unchangedReloadCountForTesting = 0
    #endif
    /// Coverage loaded into this History window with Load Coverage…, kept across selections until cleared.
    var loadedCoverage: HistoryFlowLoadedCoverage? {
        didSet { refreshOverlays() }
    }

    /// Counts coverage loads and clears, so a load that finishes after a later one, or after Clear Coverage, is
    /// dropped.
    var coverageGeneration = 0
    /// Whether FlowDelta has the loaded coverage of some changed file on screen, whose text is the one the coverage
    /// was loaded for.
    private(set) var suppliesCoverage = false
    /// Banner lines naming the changed files whose coverage is unknown, and why.
    private var coverageNotes: [String] = []
    /// The analysis diagnostics the banner shows above the coverage notes.
    private var analysisDiagnostics: HistoryFlowDiagnosticsSummary?
    #if DEBUG
        /// The working tree coverage binds to when no History controller supplies one. Tests set it.
        var coverageWorkingDirectoryForTesting: URL?
    #endif

    /// The working directory of the History window's repository, whose files coverage is bound to.
    var repositoryWorkingDirectory: URL? {
        #if DEBUG
            historyController?.repository?.workingDirectoryURL() ?? coverageWorkingDirectoryForTesting
        #else
            historyController?.repository?.workingDirectoryURL()
        #endif
    }

    /// Chooses a coverage file to load. Tests replace it to skip the open panel.
    static var chooseCoverageFile: @MainActor (NSOpenPanel, NSWindow, @escaping @MainActor (URL?) -> Void)
        -> Void = { panel, window, completion in
            panel.beginSheetModal(for: window) { response in
                completion(response == .OK ? panel.url : nil)
            }
        }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    override nonisolated func awakeFromNib() {
        super.awakeFromNib()
        // swift6-safety-justification: AppKit awakens this main-actor view on the main thread.
        MainActor.assumeIsolated {
            startObservingHistory()
        }
    }

    /// Isolated, so it can remove the index observer, whose token is not Sendable.
    isolated deinit {
        analysisTask?.cancel()
        overlayTask?.cancel()
        exportTask?.cancel()
        copyTask?.cancel()
        coverageTask?.cancel()
        if let indexObservation {
            NotificationCenter.default.removeObserver(indexObservation)
        }
        if let scopeObservation {
            NotificationCenter.default.removeObserver(scopeObservation)
        }
    }

    override func layout() {
        super.layout()
        diagnosticsLabel.preferredMaxLayoutWidth = max(0, bounds.width - 48)
    }

    private func configureView() {
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("History.Flow.View")
        setAccessibilityLabel("Commit flow delta")

        let warningImage = NSImageView()
        warningImage.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: "Warning"
        )
        warningImage.contentTintColor = .systemOrange
        warningImage.setContentHuggingPriority(.required, for: .horizontal)
        diagnosticsLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        diagnosticsLabel.textColor = .secondaryLabelColor
        // The summary can contain a headline, three details, and an overflow
        // line. Let the stack view size to the complete bounded summary rather
        // than clipping the final line that explains omitted diagnostics.
        diagnosticsLabel.maximumNumberOfLines = 0
        diagnosticsLabel.setAccessibilityIdentifier("History.Flow.Diagnostics")
        diagnosticsBanner.orientation = .horizontal
        diagnosticsBanner.alignment = .top
        diagnosticsBanner.spacing = 6
        diagnosticsBanner.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        diagnosticsBanner.addArrangedSubview(warningImage)
        diagnosticsBanner.addArrangedSubview(diagnosticsLabel)
        diagnosticsBanner.isHidden = true

        reviewView.translatesAutoresizingMaskIntoConstraints = false
        reviewView.setAccessibilityIdentifier("History.Flow.Review")
        reviewView.delegate = self
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.orientation = .vertical
        contentStack.alignment = .width
        contentStack.spacing = 0
        contentStack.addArrangedSubview(diagnosticsBanner)
        contentStack.addArrangedSubview(reviewView)
        addSubview(contentStack)

        statusOverlay.translatesAutoresizingMaskIntoConstraints = false
        statusOverlay.material = .contentBackground
        statusOverlay.blendingMode = .withinWindow
        addSubview(statusOverlay)

        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        statusOverlay.addSubview(progressIndicator)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.alignment = .center
        statusLabel.maximumNumberOfLines = 3
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.textColor = .secondaryLabelColor
        statusOverlay.addSubview(statusLabel)

        configureEmptyDiagnostics()
        centeredStatus = statusLabel.centerYAnchor.constraint(equalTo: statusOverlay.centerYAnchor, constant: 18)
        topStatus = statusLabel.topAnchor.constraint(equalTo: statusOverlay.topAnchor, constant: 16)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            statusOverlay.topAnchor.constraint(equalTo: topAnchor),
            statusOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            statusOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            progressIndicator.centerXAnchor.constraint(equalTo: statusOverlay.centerXAnchor),
            progressIndicator.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -10),
            statusLabel.centerXAnchor.constraint(equalTo: statusOverlay.centerXAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: statusOverlay.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusOverlay.trailingAnchor, constant: -12),
            centeredStatus,
            statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
    }

    private func configureEmptyDiagnostics() {
        emptyDiagnosticsScroll.translatesAutoresizingMaskIntoConstraints = false
        emptyDiagnosticsScroll.drawsBackground = false
        emptyDiagnosticsScroll.autohidesScrollers = true
        emptyDiagnosticsScroll.isHidden = true
        if let text = emptyDiagnosticsScroll.documentView as? NSTextView {
            text.drawsBackground = false
            text.isEditable = false
            text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            text.textColor = .secondaryLabelColor
            text.setAccessibilityIdentifier("History.Flow.EmptyDiagnostics")
        }
        statusOverlay.addSubview(emptyDiagnosticsScroll)
        NSLayoutConstraint.activate([
            emptyDiagnosticsScroll.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
            emptyDiagnosticsScroll.leadingAnchor.constraint(equalTo: statusOverlay.leadingAnchor, constant: 16),
            emptyDiagnosticsScroll.trailingAnchor.constraint(equalTo: statusOverlay.trailingAnchor, constant: -16),
            emptyDiagnosticsScroll.bottomAnchor.constraint(equalTo: statusOverlay.bottomAnchor, constant: -12),
        ])
    }

    private func startObservingHistory() {
        guard let historyController else {
            showMessage("The History controller is unavailable.")
            return
        }
        selectionObservation = historyController.observe(\.selectedCommits, options: [.initial, .new]) {
            [weak self] _, _ in
            // swift6-safety-justification: History selection mutations and this observation are main-actor confined.
            MainActor.assumeIsolated { self?.refreshFromHistory() }
        }
        tabObservation = historyController.observe(\.selectedCommitDetailsIndex, options: [.initial, .new]) {
            [weak self] _, _ in
            // swift6-safety-justification: History tab mutations and this observation are main-actor confined.
            MainActor.assumeIsolated { self?.refreshFromHistory() }
        }
        // The index refreshes after the working tree or the index changes, as History's own row does.
        indexObservation = NotificationCenter.default.addObserver(
            forName: Notification.Name(PBGitIndexIndexUpdated),
            object: historyController.repository?.index,
            queue: .main
        ) { [weak self] _ in
            // swift6-safety-justification: The observer is registered on the main queue.
            MainActor.assumeIsolated { self?.indexDidUpdate() }
        }
        scopeObservation = NotificationCenter.default.addObserver(
            forName: Self.uncommittedScopeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let isFromThisAdapter = notification.object as AnyObject? === self
            // swift6-safety-justification: The observer is registered on the main queue.
            MainActor.assumeIsolated {
                guard !isFromThisAdapter else { return }
                self?.uncommittedScopeDidChange()
            }
        }
        Self.logger.notice("Flow adapter began observing History selection")
    }

    private func refreshFromHistory(keepingDisplayedReport: Bool = false) {
        guard let historyController else { return }
        let selectedTabIndex = historyController.selectedCommitDetailsIndex
        guard HistoryDetailMode(rawValue: selectedTabIndex) == .flow else {
            apply(.inactive)
            return
        }
        let commits = historyController.selectedCommits.map { commit in
            HistoryFlowCommitInput(
                sha: commit.sha,
                firstParentSHA: commit.parents.first?.sha,
                isWorkingState: commit is PBUncommittedChanges
            )
        }
        let decision = HistoryFlowSelectionPolicy().decision(
            repositoryURL: historyController.repository?.workingDirectoryURL(),
            commits: commits,
            uncommittedScope: ApplicationSettings.historyFlowReviewPreferences.uncommittedScope
        )
        apply(decision, keepingDisplayedReport: keepingDisplayedReport)
    }

    private func apply(_ decision: HistoryFlowSelectionDecision, keepingDisplayedReport: Bool = false) {
        switch decision {
        case .inactive:
            cancelAnalysis()
            requestState.clear()
            reviewsUncommittedChanges = false
        case let .message(message):
            cancelAnalysis()
            requestState.clear()
            reviewsUncommittedChanges = false
            showMessage(message)
        case let .load(request):
            reviewsUncommittedChanges = request.isUncommitted
            let retrying = requestState.hasFailed && requestState.request == request
            guard requestState.admit(request) else { return }
            if retrying {
                Self.logger.info("Retrying the Flow review of \(request.target.displayName, privacy: .public) after a failure")
            }
            load(request, keepingDisplayedReport: keepingDisplayedReport)
        }
    }

    /// Reloads uncommitted changes after the index refreshes, keeping the review on screen until the new one is
    /// ready, so editing a file does not blank the Flow tab.
    private func indexDidUpdate() {
        guard let request = requestState.requestReloadedByIndexRefresh else { return }
        let retry = requestState.hasFailed ? ", which retries its failed load" : ""
        Self.logger.info(
            "Reloading the Flow review of \(request.target.displayName, privacy: .public) after an index refresh\(retry, privacy: .public)"
        )
        reload(keepingDisplayedReport: displayedReport != nil)
    }

    /// Shows the uncommitted scope another History window's Flow Review menu chose, when this window reviews
    /// uncommitted changes.
    private func uncommittedScopeDidChange() {
        guard reviewsUncommittedChanges else { return }
        Self.logger.info("Reloading the Flow review for the uncommitted scope another window chose")
        reload()
    }

    /// Loads the History selection again, as after a change to the uncommitted scope.
    func reload(keepingDisplayedReport: Bool = false) {
        requestState.clear()
        refreshFromHistory(keepingDisplayedReport: keepingDisplayedReport)
    }

    private func cancelAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
    }

    private func load(_ request: HistoryFlowRevisionRequest, keepingDisplayedReport: Bool = false) {
        cancelAnalysis()
        // Flow runs the git GitX was configured with; without one the app has
        // already reported the problem at launch, so FlowDelta's default stands in.
        let gitExecutableURL = URL(fileURLWithPath: PBGitBinary.path() ?? "/usr/bin/git")
        if !keepingDisplayedReport {
            showOverlay("Analyzing \(request.target.displayName)…", loading: true)
        }
        Self.logger.notice(
            "Loading flow delta \(request.base.displayName, privacy: .public) → \(request.target.displayName, privacy: .public)"
        )
        // Every path that stops showing this request cancels the task first, so
        // a stale task can only ever reach the cancellation branch below.
        analysisTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.selectionDebounce)
                let analysis = try await Self.analyze(request, gitExecutableURL: gitExecutableURL)
                try Task.checkCancellation()
                guard let self else { return }
                if keepingDisplayedReport, analysis.report == displayedReport, analysis.diagnostics == displayedOmissions {
                    // Showing it again would reset the selection and end a walkthrough for nothing.
                    Self.logger.info("Kept the Flow review on screen: the reload found no change")
                    #if DEBUG
                        unchangedReloadCountForTesting += 1
                    #endif
                    return
                }
                display(analysis.report, omitting: analysis.diagnostics)
            } catch is CancellationError {
                Self.logger.debug("Cancelled stale History flow analysis")
            } catch {
                guard !Task.isCancelled, let self else { return }
                Self.logger.error("History flow analysis failed: \(String(describing: error), privacy: .private)")
                // The request stays represented but failed, so selecting it again or an index refresh retries
                // it once the cause is fixed.
                self.requestState.noteFailure()
                self.showMessage("Flow analysis failed.\n\(String(describing: error))")
            }
        }
    }

    /// An analyzed comparison, with the files it left out.
    private struct Analysis: Sendable {
        let report: RevisionFlowDeltaReport
        let diagnostics: [HistoryFlowDiagnosticInput]
    }

    @concurrent
    private nonisolated static func analyze(_ request: HistoryFlowRevisionRequest, gitExecutableURL: URL) async throws -> Analysis {
        let provider = HistoryFlowRevisionProvider(gitExecutableURL: gitExecutableURL)
        let loaded = try await provider.load(repositoryURL: request.repositoryURL, base: request.base, target: request.target)
        try Task.checkCancellation()
        // The concurrent analysis encodes byte for byte like the serial one and stops when the task is cancelled.
        let report = try await FlowDeltaAnalyzer().analyzeConcurrently(loaded.comparison)
        return Analysis(report: report, diagnostics: loaded.diagnostics)
    }

    /// Shows `report` with the saved Flow review preferences, and the loaded coverage of each changed file whose
    /// text is the one it was loaded for. Tests display reports directly.
    func display(_ report: RevisionFlowDeltaReport, omitting diagnostics: [HistoryFlowDiagnosticInput] = []) {
        guard !report.files.isEmpty else {
            Self.logger.notice("History flow delta has no analyzable files")
            showOverlay(Self.noAnalyzableFilesMessage(for: requestState.request), loading: false, diagnostics: HistoryFlowDiagnosticsSummary.make(from: diagnostics))
            return
        }
        let preferences = ApplicationSettings.historyFlowReviewPreferences
        slicePreference.direction = nil
        applyPreferences(preferences)
        reviewView.display(report)
        // Showing a function turns Slice off, so the saved slice applies after the report is on screen.
        applySavedSlice(preferences)
        displayedReport = report
        displayedOmissions = diagnostics
        showEmptyDiagnostics(nil)
        showDiagnostics(Self.diagnosticsSummary(for: report, omitting: diagnostics))
        reviewView.isHidden = false
        statusOverlay.isHidden = true
        progressIndicator.stopAnimation(nil)
        refreshOverlays()
        Self.logger.notice("Displayed History flow delta with \(report.functionDeltas.count) functions")
    }

    // MARK: Overlays

    /// Supplies the Paths overlay and the coverage of the report on screen, as its noise level shows them. Both
    /// are built off the main actor; a later refresh supersedes an earlier one.
    func refreshOverlays() {
        overlayTask?.cancel()
        overlayGeneration += 1
        guard let report = displayedReport else {
            suppliesCoverage = false
            return
        }
        let generation = overlayGeneration
        let noise = reviewView.noise
        let coverage = loadedCoverage
        overlayTask = Task { [weak self] in
            let overlays = await Self.overlays(for: report, noise: noise, coverage: coverage)
            guard let self, !Task.isCancelled, overlayGeneration == generation else { return }
            reviewView.setPathReport(overlays.paths)
            reviewView.setCoverage(overlays.coverage)
            suppliesCoverage = overlays.coverage != nil
            coverageNotes = overlays.coverageNotes
            showDiagnosticsBanner()
            Self.logger.debug(
                "Supplied \(overlays.paths.functions.count) path deltas, coverage of \(overlays.coverage?.files.count ?? 0) files and \(overlays.coverageNotes.count) coverage notes"
            )
        }
    }

    /// The Paths overlay of `report` at `noise`, and the loaded coverage of each changed file whose text is the
    /// one the coverage was loaded for, with notes on the others.
    @concurrent
    nonisolated static func overlays(
        for report: RevisionFlowDeltaReport,
        noise: FlowNoisePolicy,
        coverage: HistoryFlowLoadedCoverage?
    ) async -> (paths: FlowPathDeltaReport, coverage: FlowCoverageReport?, coverageNotes: [String]) {
        let shown = FlowNoiseFilter.apply(noise, to: report)
        let paths = FlowPathDeltaReport(report: shown)
        guard let coverage else { return (paths, nil, []) }
        var applied: [FileCoverage] = []
        var unknown: [(path: String, reason: HistoryFlowCoverageBinding.UnknownReason)] = []
        // Coverage speaks only for a change FlowDelta's coverage report can give a status: one the review shows on
        // the target side that holds a statement with a source range. A file whose changes the noise policy hides,
        // that only deletes functions, or that only adds an empty one gets none, and no note. `shown` already has
        // the noise policy applied, so applying it again, statement order and all, would only repeat the work.
        let targets = Dictionary(
            shown.files.compactMap { $0.comparison.new.map { ($0.path, $0.text) } },
            uniquingKeysWith: { first, _ in first }
        )
        for path in FlowCoverageReport.coverablePaths(in: shown, noise: .showAll) {
            guard let text = targets[path] else { continue }
            let fingerprint = HistoryFlowRevisionProvider.fingerprint(of: text)
            if let reason = coverage.bound.binding.unknownReason(forPath: path, fingerprint: fingerprint) {
                unknown.append((path, reason))
            } else if let records = coverage.bound.files[path] {
                applied.append(records)
            }
        }
        // Coverage of a file whose text differs would mark the wrong lines, so FlowDelta gets none for it and
        // shows its changes as unknown. GitX already bound each record to its repository path, so FlowDelta
        // matches paths exactly: by suffix it could give such a file another file's coverage. The report takes the
        // unfiltered report and the policy, so that it names the policy whose changes it left out.
        let built = applied.isEmpty ? nil : FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: applied),
            options: FlowCoverageOptions(root: nil, noise: noise, matchesBySuffix: false)
        )
        // FlowDelta leaves out coverage that does not fit its file's text, such as a record past the end, so that
        // file's changes are unknown; without a file it took coverage for, Coverage stays off.
        let accepted = Set(built?.files.map(\.path) ?? [])
        let rejected = applied.map(\.path).filter { !accepted.contains($0) }
        unknown += rejected.map { ($0, .staleCoverage) }
        if !rejected.isEmpty {
            Self.logger.notice("FlowDelta found the coverage of \(rejected.count) changed files stale for their text")
        }
        let coverageReport = accepted.isEmpty ? nil : built
        // Neither format GitX reads identifies the whole source its tests ran, so all applied coverage is unverified.
        let notes = HistoryFlowCoverageBinding.notes(
            fileName: coverage.fileName,
            unknown: unknown,
            unmatchedCoveragePathCount: coverage.bound.binding.unmatchedCoveragePathCount,
            unverifiedFileCount: accepted.count
        )
        return (paths, coverageReport, notes)
    }

    private static func diagnosticsSummary(for report: RevisionFlowDeltaReport, omitting diagnostics: [HistoryFlowDiagnosticInput]) -> HistoryFlowDiagnosticsSummary? {
        let inputs = report.files.flatMap(\.diagnostics).map { diagnostic in
            let severity: HistoryFlowDiagnosticInput.Severity = switch diagnostic.severity {
            case .information: .information
            case .warning: .warning
            case .error: .error
            }
            let code: HistoryFlowDiagnosticInput.Code = switch diagnostic.code {
            case .partialParse: .partialParse
            case .resourceLimit: .resourceLimit
            case .unsupportedConstruct: .unsupportedConstruct
            case .internalInvariant: .internalInvariant
            }
            return HistoryFlowDiagnosticInput(
                severity: severity,
                path: diagnostic.path,
                message: diagnostic.message,
                code: code
            )
        }
        return HistoryFlowDiagnosticsSummary.make(from: inputs + diagnostics)
    }

    private func showDiagnostics(_ summary: HistoryFlowDiagnosticsSummary?) {
        analysisDiagnostics = summary
        if summary == nil {
            // Nothing is on screen for coverage to describe.
            coverageNotes = []
        }
        showDiagnosticsBanner()
    }

    /// Shows the analysis diagnostics and the coverage notes in the banner, or hides it when there are neither.
    private func showDiagnosticsBanner() {
        let lines = (analysisDiagnostics.map(Self.diagnosticsText).map { [$0] } ?? []) + coverageNotes
        guard !lines.isEmpty else {
            diagnosticsBanner.isHidden = true
            diagnosticsLabel.stringValue = ""
            diagnosticsLabel.toolTip = nil
            return
        }
        let text = lines.joined(separator: "\n")
        diagnosticsLabel.stringValue = text
        diagnosticsLabel.toolTip = text
        diagnosticsLabel.setAccessibilityLabel(text)
        diagnosticsBanner.isHidden = false
    }

    private static func diagnosticsText(_ summary: HistoryFlowDiagnosticsSummary) -> String {
        var lines = [summary.headline] + summary.details
        if summary.omittedCount > 0 {
            lines.append("… and \(summary.omittedCount) more.")
        }
        lines += summary.notes
        Self.logger.notice("History flow delta finished with diagnostics: \(summary.headline, privacy: .public)")
        return lines.joined(separator: "\n")
    }

    private func showEmptyDiagnostics(_ summary: HistoryFlowDiagnosticsSummary?) {
        let text = emptyDiagnosticsScroll.documentView as? NSTextView
        let value = summary.map(Self.diagnosticsText) ?? ""
        text?.string = value
        text?.setAccessibilityLabel(value)
        text?.scrollRangeToVisible(NSRange(location: 0, length: 0))
        emptyDiagnosticsScroll.isHidden = summary == nil
        centeredStatus.isActive = summary == nil
        topStatus.isActive = summary != nil
    }

    private func showMessage(_ message: String) {
        showOverlay(message, loading: false)
    }

    private func showOverlay(_ message: String, loading: Bool, diagnostics: HistoryFlowDiagnosticsSummary? = nil) {
        displayedReport = nil
        reviewView.isHidden = true
        showDiagnostics(nil)
        statusOverlay.isHidden = false
        statusLabel.stringValue = message
        statusLabel.setAccessibilityLabel(message)
        showEmptyDiagnostics(diagnostics)
        if loading {
            progressIndicator.startAnimation(nil)
        } else {
            progressIndicator.stopAnimation(nil)
        }
    }

    // MARK: Review preferences

    /// Applies the saved noise, grouping, presentation, collapsing and coverage marks as host changes, so applying
    /// them never saves them again.
    func applyPreferences(_ preferences: HistoryFlowReviewPreferences) {
        let current = reviewView.state
        let noise = FlowNoisePolicy(rawValue: preferences.noise.rawValue) ?? .showAll
        if current.noise != noise {
            reviewView.setNoise(noise)
        }
        if current.groupsByConcern != preferences.groupsByConcern {
            reviewView.setGroupsByConcern(preferences.groupsByConcern)
        }
        let presentation = Self.flowPresentation(preferences.presentation)
        if current.presentation != presentation {
            reviewView.setPresentation(presentation)
        }
        if (current.collapsesUnchanged ?? false) != preferences.collapsesUnchanged {
            reviewView.setCollapsesUnchanged(preferences.collapsesUnchanged)
        }
        if (current.showsCoverage ?? false) != preferences.showsCoverage {
            reviewView.setShowsCoverage(preferences.showsCoverage)
        }
    }

    /// Turns on the saved slice, which FlowDelta draws from the next node the user selects in the delta graph.
    func applySavedSlice(_ preferences: HistoryFlowReviewPreferences) {
        slicePreference.direction = preferences.slice
        guard let slice = preferences.slice.map(Self.flowSlice), reviewView.state.presentation == .delta else { return }
        reviewView.setSlice(slice)
        Self.logger.debug("Applied the saved \(preferences.slice?.rawValue ?? "none", privacy: .public) slice")
    }

    func flowDeltaReviewView(_: FlowDeltaReviewView, didChange state: FlowReviewState, cause _: FlowReviewChangeCause) {
        let context = HistoryFlowSlicePreference.ReviewContext(
            isShowingDelta: state.presentation == .delta,
            isInWalkthrough: state.walkthroughStep != nil,
            hasVisibleSlice: state.slice != nil,
            function: state.selectedFunctionName,
            node: state.selectedNodeStableID
        )
        guard let desiredSlice = slicePreference.sliceToRestore(in: context) else { return }
        reviewView.setSlice(Self.flowSlice(desiredSlice))
    }

    func flowDeltaReviewView(_: FlowDeltaReviewView, didChoose preference: FlowReviewPreferenceChange) {
        switch preference {
        case let .presentation(presentation):
            rememberPreference(.presentation(Self.presentation(presentation)))
        case let .slice(direction):
            rememberPreference(.slice(direction.map(Self.slice)))
        case let .noise(policy):
            noiseDidChange(to: HistoryFlowNoiseLevel(rawValue: policy.rawValue))
        case let .groupByConcern(grouped):
            rememberPreference(.groupByConcern(grouped))
        case let .collapseUnchanged(collapses):
            rememberPreference(.collapseUnchanged(collapses))
        case let .showCoverage(shows):
            rememberPreference(.showCoverage(shows))
        }
    }

    /// Saves a noise level the user chose, in the review or the Flow Review menu, and supplies the overlays
    /// again: Paths and coverage leave out what the noise level hides.
    func noiseDidChange(to level: HistoryFlowNoiseLevel?) {
        if let level {
            rememberPreference(.noise(level))
        }
        refreshOverlays()
    }

    func rememberPreference(_ choice: HistoryFlowPreferenceChange) {
        if case let .slice(direction) = choice {
            slicePreference.direction = direction
        }
        ApplicationSettings.saveHistoryFlowPreference(choice)
        Self.logger.debug("Saved Flow preference \(choice.storedValue.key.rawValue, privacy: .public)")
    }
}
