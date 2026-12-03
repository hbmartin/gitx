import AppKit
import ForgeKit
import OSLog // swiftlint:disable:this unused_import

/// What the checks view says and offers for an inspection, kept out of the view so it is testable.
struct ForgeWorkflowChecksPresentation: Equatable {
    static let fallbackPermissionsURL = URL(string: "https://github.com/settings/installations")!

    let note: String?
    let showsPermissionsButton: Bool
    let canLoadMoreSuites: Bool

    static func retryAfterRateLimit(hasInspection: Bool) -> String? {
        hasInspection ? nil : "Checks haven’t loaded. Choose Refresh to try again."
    }

    static func status(_ message: String?, isLoading: Bool, cooldownDeadline: Date?, now: Date) -> (message: String?, refreshToolTip: String?) {
        let cooldown = cooldownDeadline.flatMap { deadline in
            deadline > now ? "Rate limited until \(deadline.formatted(date: .omitted, time: .shortened))" : nil
        }
        return (isLoading ? message : cooldown ?? message, cooldown)
    }

    init(_ inspection: ForgeWorkflowInspection) {
        var notes: [String] = []
        if inspection.snapshot.suites.items.isEmpty {
            notes.append("No checks have run on this commit.")
        }
        let canReviewPermissions = switch inspection.accessUnavailable {
        case nil, .missingPermission(.actions), .installationConfigurationRequired: inspection.access == .denied
        default: false
        }
        switch inspection.accessUnavailable {
        case .credentialExpired, .credentialUnavailable, .noCurrentCredential:
            notes.append("Reconnect a GitHub account to see workflow run details.")
        case .samlAuthorizationRequired:
            notes.append("Authorize this credential for the organization’s SAML single sign-on to see workflow run details.")
        case .authorizationEvidenceUnavailable, .authorizationEvidenceNotCurrent:
            notes.append("Half Dark couldn’t verify Actions access. Ordinary checks are still available.")
        default:
            break
        }
        if canReviewPermissions {
            notes.append("Half Dark can’t see which workflow runs these checks belong to, because the GitHub App or token can’t read Actions. Jobs still open on GitHub.")
        }
        if inspection.isPartial {
            notes.append("GitHub left part of this answer out.")
        }
        note = notes.isEmpty ? nil : notes.joined(separator: " ")
        showsPermissionsButton = canReviewPermissions
        canLoadMoreSuites = inspection.snapshot.suites.nextCursor != nil
    }

    static func title(_ suite: ForgeWorkflowRun) -> String {
        var title = ForgeWorkflowPresentationPolicy.summary(suite)
        if let total = suite.jobs.totalCount, total > suite.jobs.items.count {
            title += " — \(suite.jobs.items.count) of \(total) jobs"
        }
        return title
    }

    static func title(_ job: ForgeWorkflowJob) -> String {
        "\(job.name) · \(ForgeWorkflowPresentationPolicy.outcomeName(job.outcome))"
    }

    static func title(_ step: ForgeWorkflowStep) -> String {
        "\(step.number). \(step.name) · \(ForgeWorkflowPresentationPolicy.outcomeName(step.outcome))"
    }

    /// The run to open for "Re-run Failed Jobs on GitHub…": the selected suite's, or the only eligible one.
    static func rerunDestination(selected: ForgeWorkflowRun?, in inspection: ForgeWorkflowInspection) -> ForgeDestination? {
        let candidates = selected.map { [$0] } ?? inspection.snapshot.suites.items
        let eligible = candidates.compactMap { suite -> ForgeDestination? in
            guard case let .openRun(destination) = ForgeWorkflowPresentationPolicy.rerunFailedEligibility(suite) else { return nil }
            return destination
        }
        return eligible.count == 1 ? eligible[0] : nil
    }

    /// The page "View Job on GitHub" opens for a job: its Actions job page, or another app's details page.
    static func jobTarget(_ job: ForgeWorkflowJob) -> ForgeWorkflowLinkTarget? {
        if let destination = job.destination {
            return .destination(destination)
        }
        return job.detailsURL.map(ForgeWorkflowLinkTarget.url)
    }

    static func symbol(_ outcome: ForgeWorkflowOutcome) -> (name: String, color: NSColor) {
        switch outcome {
        case .failed, .timedOut: ("xmark.circle.fill", .systemRed)
        case .cancelled, .skipped, .neutral: ("minus.circle.fill", .systemGray)
        case .actionRequired: ("exclamationmark.triangle.fill", .systemOrange)
        case .queued, .waiting, .running: ("clock.fill", .systemOrange)
        case .succeeded: ("checkmark.circle.fill", .systemGreen)
        }
    }
}

enum ForgeWorkflowLinkTarget: Equatable {
    case destination(ForgeDestination)
    case url(URL)
}

/// One row of the checks outline: a suite, a job, a step, or a message in place of steps.
final class ForgeWorkflowOutlineNode: NSObject {
    enum Kind {
        case suite(ForgeWorkflowRun)
        case job(ForgeWorkflowJob)
        case step(ForgeWorkflowStep)
        case message(String)
    }

    enum StepState {
        case unavailable, ready, loading, loaded, retry
    }

    let kind: Kind
    var children: [ForgeWorkflowOutlineNode]
    var stepState: StepState

    init(_ kind: Kind, children: [ForgeWorkflowOutlineNode] = [], stepState: StepState = .unavailable) {
        self.kind = kind
        self.children = children
        self.stepState = stepState
    }

    var loadsStepsOnExpand: Bool {
        stepState == .ready || stepState == .retry
    }

    var isExpandable: Bool {
        loadsStepsOnExpand || !children.isEmpty
    }

    var stepChildren: [ForgeWorkflowOutlineNode] {
        children.filter {
            if case .step = $0.kind {
                return true
            }
            return false
        }
    }
}

private struct ForgeWorkflowStepPresentation {
    static let retryAfterCooldown = "Collapse and reopen after the rate limit to try again."
    let steps: [ForgeWorkflowStep]
    let messages: [String]
    let allowsRetry: Bool

    init(_ result: Result<ForgeWorkflowStepsResult, Error>) {
        switch result {
        case let .success(value):
            steps = value.steps
            allowsRetry = !value.isComplete
            if !value.isComplete {
                let summary = value.failure.map { "Some steps could not be loaded: \(Self.detail(for: $0))" } ?? "Some steps could not be loaded."
                messages = switch value.failure {
                case .rateLimited:
                    [summary, Self.retryAfterCooldown]
                case .rateLimitedRetryAvailable:
                    [summary, "Collapse and reopen to try again."]
                default:
                    [summary]
                }
            } else {
                messages = value.steps.isEmpty ? ["No steps"] : []
            }
        case let .failure(error):
            steps = []
            messages = ["Couldn’t load steps: \(Self.detail(for: error))", Self.retryHint(for: error)]
            allowsRetry = true
        }
    }

    private static func retryHint(for error: any Error) -> String {
        if case ForgeWorkflowInspectionError.rateLimited = error {
            return retryAfterCooldown
        }
        return "Collapse and reopen to try again."
    }

    private static func detail(for error: any Error) -> String {
        switch error as? ForgeWorkflowInspectionError {
        case .rateLimited, .rateLimitedRetryAvailable:
            // The status label observes the current credential deadline, which can change after this error.
            return ForgeWorkflowInspectionError.rateLimited(until: nil).localizedDescription
        default:
            return error.localizedDescription
        }
    }

    func children(keeping prior: [ForgeWorkflowOutlineNode]) -> [ForgeWorkflowOutlineNode] {
        var byNumber: [Int: ForgeWorkflowStep] = [:]
        if allowsRetry {
            for node in prior {
                if case let .step(step) = node.kind {
                    byNumber[step.number] = step
                }
            }
        }
        for step in steps {
            byNumber[step.number] = step
        }
        let children = byNumber.values.sorted { $0.number < $1.number }.map { ForgeWorkflowOutlineNode(.step($0)) }
        return children + messages.map { ForgeWorkflowOutlineNode(.message($0)) }
    }
}

/// The workflow runs, jobs and steps of a pull request's head commit (ADR 0015). Steps load when a job is
/// expanded. Reruns and logs stay on GitHub: every button opens a page there.
@MainActor
final class ForgeWorkflowChecksView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "ForgeWorkflows")

    var openTarget: ((ForgeWorkflowLinkTarget) -> Void)?

    private let service: ForgeWorkflowInspectionService
    private let pullRequest: ForgePullRequestSummary
    private let waitForCooldown: @MainActor (Duration) async throws -> Void
    private(set) var inspection: ForgeWorkflowInspection?
    private(set) var roots: [ForgeWorkflowOutlineNode] = []
    private var loadToken = 0
    private var isLoadingChecks = false
    private var checksStatus: String?
    private var cooldownDeadline: Date?
    private var cooldownObservation: Task<Void, Never>?
    private var rateLimitRecovery: Task<Void, Never>?
    var onChecksAvailability: ((Bool) -> Void)?

    let noteLabel = NSTextField(wrappingLabelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    let outlineView = NSOutlineView()
    let rerunButton = NSButton(title: "Re-run Failed Jobs on GitHub…", target: nil, action: nil)
    let viewJobButton = NSButton(title: "View Job on GitHub", target: nil, action: nil)
    let loadMoreButton = NSButton(title: "Load More", target: nil, action: nil)
    let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    let permissionsButton = NSButton(title: "Review App Permissions on GitHub…", target: nil, action: nil)
    private let spinner = NSProgressIndicator()

    init(
        service: ForgeWorkflowInspectionService,
        pullRequest: ForgePullRequestSummary,
        waitForCooldown: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.service = service
        self.pullRequest = pullRequest
        self.waitForCooldown = waitForCooldown
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
        configure()
        observeCredentialCooldown()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        cooldownObservation?.cancel()
        rateLimitRecovery?.cancel()
    }

    /// Shows the cached answer at once, if any, and reads it otherwise.
    func start(refresh: Bool = false) {
        if let cached = service.cachedInspection(for: pullRequest) {
            apply(cached)
            if !refresh {
                return
            }
        }
        load(refresh: refresh)
    }

    func load(refresh: Bool) {
        guard !isRateLimited else {
            if !isLoadingChecks, let retry = ForgeWorkflowChecksPresentation.retryAfterRateLimit(hasInspection: inspection != nil) {
                showStatus(retry, busy: false)
            }
            return
        }
        loadToken += 1
        let token = loadToken
        showStatus("Loading checks…", busy: true)
        Task { @MainActor [weak self, service, pullRequest] in
            do {
                let inspection = try await service.inspect(pullRequest, refresh: refresh)
                guard let self, token == loadToken else { return }
                apply(inspection)
            } catch {
                guard let self, token == loadToken else { return }
                fail(error)
            }
        }
    }

    func apply(_ inspection: ForgeWorkflowInspection) {
        self.inspection = inspection
        let presentation = ForgeWorkflowChecksPresentation(inspection)
        noteLabel.stringValue = presentation.note ?? ""
        noteLabel.isHidden = presentation.note == nil
        permissionsButton.isHidden = !presentation.showsPermissionsButton
        roots = ForgeWorkflowPresentationPolicy.ordered(inspection.snapshot.suites.items).map { suite in
            ForgeWorkflowOutlineNode(.suite(suite), children: ForgeWorkflowPresentationPolicy.ordered(suite.jobs.items).map { job in
                ForgeWorkflowOutlineNode(.job(job), stepState: job.destination == nil ? .unavailable : .ready)
            })
        }
        outlineView.reloadData()
        for root in roots {
            if case let .suite(suite) = root.kind, suite.outcome.isRerunnableFailure {
                outlineView.expandItem(root)
            }
        }
        showStatus(nil, busy: false)
        onChecksAvailability?(!roots.isEmpty && !inspection.isPartial)
        // Swift's logger interpolation captures these values in an escaping autoclosure.
        // swiftformat:disable:next redundantSelf
        Self.logger.info("Showing workflow checks suites=\(self.roots.count)")
    }

    // MARK: Outline

    func outlineView(_: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? ForgeWorkflowOutlineNode)?.children.count ?? roots.count
    }

    func outlineView(_: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? ForgeWorkflowOutlineNode)?.children[index] ?? roots[index]
    }

    func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? ForgeWorkflowOutlineNode)?.isExpandable ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor _: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? ForgeWorkflowOutlineNode else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("GitX.Workflows.Cell")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView ?? makeCell(identifier)
        let title: String
        var outcome: ForgeWorkflowOutcome?
        switch node.kind {
        case let .suite(suite):
            title = ForgeWorkflowChecksPresentation.title(suite)
            outcome = suite.outcome
        case let .job(job):
            title = ForgeWorkflowChecksPresentation.title(job)
            outcome = job.outcome
        case let .step(step):
            title = ForgeWorkflowChecksPresentation.title(step)
            outcome = step.outcome
        case let .message(message):
            title = message
        }
        cell.textField?.stringValue = title
        cell.textField?.textColor = outcome == nil ? .secondaryLabelColor : .labelColor
        if let outcome {
            let symbol = ForgeWorkflowChecksPresentation.symbol(outcome)
            let image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: ForgeWorkflowPresentationPolicy.outcomeName(outcome))
            cell.imageView?.image = image
            cell.imageView?.contentTintColor = symbol.color
        } else {
            cell.imageView?.image = nil
        }
        cell.setAccessibilityLabel(title)
        return cell
    }

    func outlineViewSelectionDidChange(_: Notification) {
        updateButtons()
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? ForgeWorkflowOutlineNode,
              node.loadsStepsOnExpand,
              case let .job(job) = node.kind
        else { return }
        if let cached = service.cachedSteps(of: job) {
            let presentation = ForgeWorkflowStepPresentation(.success(cached))
            node.children = presentation.children(keeping: [])
            node.stepState = .loaded
            return
        }
        guard !isRateLimited else {
            node.children = node.stepChildren + [ForgeWorkflowOutlineNode(.message(ForgeWorkflowStepPresentation.retryAfterCooldown))]
            return
        }
        node.stepState = .loading
        node.children = node.stepChildren + [ForgeWorkflowOutlineNode(.message("Loading steps…"))]
        let generation = service.generation
        Task { @MainActor [weak self, service] in
            let result: Result<ForgeWorkflowStepsResult, Error>
            do {
                result = try .success(await service.steps(of: job, expecting: generation))
            } catch {
                result = .failure(error)
            }
            self?.finishSteps(result, for: node, generation: generation)
        }
    }

    private func finishSteps(_ result: Result<ForgeWorkflowStepsResult, Error>, for node: ForgeWorkflowOutlineNode, generation: UInt64) {
        guard roots.lazy.flatMap(\.children).contains(where: { $0 === node }) else { return }
        guard generation == service.generation else {
            Self.logger.debug("Discarded a superseded workflow step result for a retained job")
            let retry = ForgeWorkflowOutlineNode(.message("Steps weren’t loaded. Collapse and reopen to try again."))
            displayStepChildren(node.stepChildren + [retry], for: node, state: .retry)
            return
        }
        let presentation = ForgeWorkflowStepPresentation(result)
        displayStepChildren(presentation.children(keeping: node.stepChildren), for: node, state: presentation.allowsRetry ? .retry : .loaded)
    }

    private func displayStepChildren(_ children: [ForgeWorkflowOutlineNode], for node: ForgeWorkflowOutlineNode, state: ForgeWorkflowOutlineNode.StepState) {
        let wasExpanded = outlineView.isItemExpanded(node)
        node.children = children
        outlineView.reloadItem(node, reloadChildren: true)
        if wasExpanded {
            outlineView.expandItem(node)
        }
        // Only a user expansion can retry, including after a reload restores an expanded row.
        node.stepState = state
    }

    // MARK: Actions

    var selectedNode: ForgeWorkflowOutlineNode? {
        outlineView.item(atRow: outlineView.selectedRow) as? ForgeWorkflowOutlineNode
    }

    private var selectedSuite: ForgeWorkflowRun? {
        var ancestor = selectedNode
        while let node = ancestor {
            if case let .suite(suite) = node.kind {
                return suite
            }
            ancestor = outlineView.parent(forItem: node) as? ForgeWorkflowOutlineNode
        }
        return nil
    }

    private var selectedJob: ForgeWorkflowJob? {
        guard let node = selectedNode else { return nil }
        if case let .job(job) = node.kind {
            return job
        }
        if let parent = outlineView.parent(forItem: node) as? ForgeWorkflowOutlineNode, case let .job(job) = parent.kind {
            return job
        }
        return nil
    }

    private var isRateLimited: Bool {
        cooldownDeadline.map { $0 > service.now() } ?? false
    }

    func updateButtons() {
        refreshButton.isEnabled = !isLoadingChecks && !isRateLimited
        guard !isLoadingChecks, let inspection else {
            [rerunButton, viewJobButton, loadMoreButton].forEach { $0.isEnabled = false }
            return
        }
        rerunButton.isEnabled = ForgeWorkflowChecksPresentation.rerunDestination(selected: selectedSuite, in: inspection) != nil
        viewJobButton.isEnabled = selectedJob.flatMap(ForgeWorkflowChecksPresentation.jobTarget) != nil
        let suiteHasMore = selectedSuite?.jobs.nextCursor != nil
        loadMoreButton.isEnabled = !isRateLimited && (suiteHasMore || ForgeWorkflowChecksPresentation(inspection).canLoadMoreSuites)
        loadMoreButton.title = suiteHasMore ? "Load More Jobs" : "Load More"
    }

    @objc func rerunFailedJobs(_: Any?) {
        guard !isLoadingChecks, let inspection,
              let destination = ForgeWorkflowChecksPresentation.rerunDestination(selected: selectedSuite, in: inspection)
        else { return }
        Self.logger.notice("Opening workflow run on GitHub to rerun failed jobs")
        openTarget?(.destination(destination))
    }

    @objc func viewJob(_: Any?) {
        guard let target = selectedJob.flatMap(ForgeWorkflowChecksPresentation.jobTarget) else { return }
        Self.logger.notice("Opening workflow job on GitHub")
        openTarget?(target)
    }

    @objc func reviewPermissions(_: Any?) {
        let url = inspection?.permissionsURL ?? ForgeWorkflowChecksPresentation.fallbackPermissionsURL
        Self.logger.notice("Opening GitHub App permissions")
        openTarget?(.url(url))
        Task { await service.allowActionsRetry() }
    }

    @objc func refresh(_: Any?) {
        load(refresh: true)
    }

    @objc func loadMore(_: Any?) {
        guard !isLoadingChecks, !isRateLimited, let inspection else { return }
        let suite = selectedSuite.flatMap { $0.jobs.nextCursor == nil ? nil : $0 }
        guard suite != nil || ForgeWorkflowChecksPresentation(inspection).canLoadMoreSuites else { return }
        loadToken += 1
        let token = loadToken
        showStatus("Loading more…", busy: true)
        Task { @MainActor [weak self, service] in
            do {
                let updated = if let suite {
                    try await service.loadMoreJobs(of: suite, in: inspection)
                } else {
                    try await service.loadMoreSuites(inspection)
                }
                guard let self, token == loadToken else { return }
                apply(updated)
            } catch {
                guard let self, token == loadToken else { return }
                fail(error)
            }
        }
    }

    @objc private func doubleClick(_: Any?) {
        viewJob(nil)
    }

    // MARK: Layout

    private func fail(_ error: Error) {
        onChecksAvailability?(false)
        if case ForgeWorkflowInspectionError.rateLimited = error {
            showStatus(ForgeWorkflowChecksPresentation.retryAfterRateLimit(hasInspection: inspection != nil), busy: false)
        } else {
            showStatus("Couldn’t load checks: \(error.localizedDescription)", busy: false)
        }
    }

    private func observeCredentialCooldown() {
        let registry = service.cooldowns
        let credential = service.credential
        cooldownObservation = Task { [weak self, registry, credential] in
            let changes = await registry.changes()
            await self?.refreshCooldownState()
            for await changed in changes where changed == credential {
                guard !Task.isCancelled else { return }
                await self?.refreshCooldownState()
            }
        }
    }

    private func refreshCooldownState() async {
        let deadline = await service.cooldowns.activeDeadline(for: service.credential, at: service.now())
        guard !Task.isCancelled, cooldownDeadline != deadline else { return }
        cooldownDeadline = deadline
        if deadline != nil {
            Self.logger.notice("Paused workflow reads for the active credential")
        }
        updateButtons()
        renderStatus()
        rateLimitRecovery?.cancel()
        guard let deadline else { return }
        rateLimitRecovery = Task { [weak self, now = service.now, waitForCooldown] in
            while deadline > now() {
                do { try await waitForCooldown(.seconds(max(0, deadline.timeIntervalSince(now())))) } catch { return }
                guard !Task.isCancelled else { return }
            }
            guard !Task.isCancelled else { return }
            await self?.refreshCooldownState()
        }
    }

    private func showStatus(_ message: String?, busy: Bool) {
        checksStatus = message
        isLoadingChecks = busy
        updateButtons()
        if busy {
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
        }
        renderStatus()
    }

    private func renderStatus() {
        let (message, refreshToolTip) = ForgeWorkflowChecksPresentation.status(
            checksStatus, isLoading: isLoadingChecks, cooldownDeadline: cooldownDeadline, now: service.now()
        )
        refreshButton.toolTip = refreshToolTip
        let value = message ?? ""
        guard statusLabel.stringValue != value || statusLabel.isHidden != (message == nil) else { return }
        statusLabel.stringValue = value
        statusLabel.isHidden = message == nil
        if let message {
            NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
    }

    private func makeCell(_ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier
        let image = NSImageView()
        image.translatesAutoresizingMaskIntoConstraints = false
        let text = NSTextField(labelWithString: "")
        text.translatesAutoresizingMaskIntoConstraints = false
        text.lineBreakMode = .byTruncatingTail
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        cell.addSubview(image)
        cell.addSubview(text)
        cell.imageView = image
        cell.textField = text
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 14),
            image.heightAnchor.constraint(equalToConstant: 14),
            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private func configure() {
        setAccessibilityIdentifier("GitX.Workflows.View")
        setAccessibilityRole(.group)
        setAccessibilityLabel("Checks")
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        noteLabel.setAccessibilityIdentifier("GitX.Workflows.Note")
        noteLabel.isHidden = true
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.setAccessibilityIdentifier("GitX.Workflows.Status")
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("GitX.Workflows.Column"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.usesAlternatingRowBackgroundColors = true
        outlineView.rowSizeStyle = .small
        outlineView.style = .plain
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.doubleAction = #selector(doubleClick(_:))
        outlineView.setAccessibilityIdentifier("GitX.Workflows.Outline")
        outlineView.setAccessibilityLabel("Workflow runs, jobs and steps")
        let scroll = NSScrollView()
        scroll.documentView = outlineView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let buttons: [(NSButton, Selector, String)] = [
            (rerunButton, #selector(rerunFailedJobs(_:)), "GitX.Workflows.Rerun"),
            (viewJobButton, #selector(viewJob(_:)), "GitX.Workflows.ViewJob"),
            (loadMoreButton, #selector(loadMore(_:)), "GitX.Workflows.LoadMore"),
            (refreshButton, #selector(refresh(_:)), "GitX.Workflows.Refresh"),
            (permissionsButton, #selector(reviewPermissions(_:)), "GitX.Workflows.Permissions"),
        ]
        for (button, action, identifier) in buttons {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.setAccessibilityIdentifier(identifier)
        }
        rerunButton.toolTip = "Opens the workflow run on GitHub, where you confirm rerunning its failed jobs."
        permissionsButton.isHidden = true
        let primary = NSStackView(views: [rerunButton, viewJobButton, NSView(), spinner, loadMoreButton, refreshButton])
        primary.orientation = .horizontal
        primary.spacing = 6
        let stack = NSStackView(views: [noteLabel, scroll, primary, permissionsButton, statusLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 200),
            primary.widthAnchor.constraint(equalTo: stack.widthAnchor),
            noteLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        updateButtons()
    }
}

/// A sheet showing one pull request's workflow runs, for Attention's "Show Failed Jobs…".
@MainActor
final class ForgeWorkflowChecksSheet: NSObject {
    let panel: NSPanel
    let checks: ForgeWorkflowChecksView
    let doneButton = NSButton(title: "Done", target: nil, action: nil)
    private var completion: (() -> Void)?

    init(service: ForgeWorkflowInspectionService, pullRequest: ForgePullRequestSummary) {
        checks = ForgeWorkflowChecksView(service: service, pullRequest: pullRequest)
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380), styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        panel.title = "Failed Jobs"
        panel.setAccessibilityIdentifier("GitX.Workflows.Sheet")
        let title = NSTextField(labelWithString: "#\(pullRequest.number.rawValue) \(pullRequest.title)")
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        title.lineBreakMode = .byTruncatingTail
        title.setAccessibilityIdentifier("GitX.Workflows.Sheet.Title")
        doneButton.target = self
        doneButton.action = #selector(done(_:))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.setAccessibilityIdentifier("GitX.Workflows.Sheet.Done")
        let footer = NSStackView(views: [NSView(), doneButton])
        footer.orientation = .horizontal
        let stack = NSStackView(views: [title, checks, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        panel.contentView = content
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            checks.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            title.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -40),
        ])
    }

    func present(for window: NSWindow, completion: @escaping () -> Void) {
        self.completion = completion
        window.beginSheet(panel) { [weak self] _ in
            self?.completion?()
            self?.completion = nil
        }
        checks.start()
    }

    @objc func done(_: Any?) {
        panel.sheetParent?.endSheet(panel)
    }
}
