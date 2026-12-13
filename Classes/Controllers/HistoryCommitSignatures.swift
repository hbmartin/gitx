import AppKit
import os
import OSLog

@MainActor
final class HistoryCommitSignatures {
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "HistoryCommitSignatures")
    typealias Read = @Sendable (PBTaskExecutionContext, [String], @Sendable () -> Bool) -> [String: CommitSignatureResult]
    private let context: @MainActor () -> PBTaskExecutionContext?
    /// Reads statuses off the main thread. Each load uses the reader set when it
    /// starts, so tests replace it before History asks for any status.
    var read: Read
    private let queue = DispatchQueue(label: "com.gitx.commit-signatures", qos: .userInitiated)
    private var results: [String: CommitSignatureResult] = [:]
    private var visible: [String] = []
    private var selected: String?
    private var active: DispatchWorkItem?
    private var cancellation: OSAllocatedUnfairLock<Bool>?
    private var generation: UInt = 0
    private var isClosed = false

    var tableChanged: (@MainActor () -> Void)?
    var detailsChanged: (@MainActor () -> Void)?

    init(
        context: @escaping @MainActor () -> PBTaskExecutionContext?,
        read: @escaping Read = { CommitSignatureReader(context: $0).read($1, cancelled: $2) }
    ) {
        self.context = context
        self.read = read
    }

    func result(for id: String) -> CommitSignatureResult? {
        results[id]
    }

    func setVisible(_ ids: [String]) {
        let next = ids.filter(CommitSignatureReader.isObjectID)
        guard visible != next else { return }
        visible = next
        if visible.isEmpty, active != nil {
            let detailsNeedsResult = selected.map { results[$0] == nil } ?? false
            if !detailsNeedsResult {
                Self.logger.debug("Cancelling signature batch because the remaining Details demand is satisfied")
                cancelWork()
            }
        }
        load()
    }

    func select(_ id: String?) {
        let next = id.flatMap { CommitSignatureReader.isObjectID($0) ? $0 : nil }
        guard next != selected else { return }
        selected = next
        if let next, results[next] == nil {
            cancelWork()
        }
        if selected == nil, visible.isEmpty {
            cancelWork()
        }
        load()
    }

    func refresh() {
        reset()
        tableChanged?()
        detailsChanged?()
        load()
    }

    /// Ends the session for good: it reads nothing more, whoever asks.
    func close() {
        isClosed = true
        selected = nil
        visible = []
        tableChanged = nil
        detailsChanged = nil
        reset()
    }

    private func reset() {
        cancelWork()
        results.removeAll()
    }

    private func cancelWork() {
        generation &+= 1
        cancellation?.withLock { $0 = true }
        cancellation = nil
        active?.cancel()
        active = nil
    }

    private func load() {
        guard active == nil else { return }
        var seen = Set<String>()
        let requested = ([selected].compactMap(\.self) + visible).filter {
            results[$0] == nil && seen.insert($0).inserted
        }
        let ids = Array(requested.prefix(CommitSignatureReader.batchLimit))
        guard !ids.isEmpty else { return }
        guard !isClosed else {
            Self.logger.debug("Refused signature reads for \(ids.count) commits after History closed")
            return
        }
        guard let context = context() else {
            for id in requested {
                results[id] = CommitSignatureResult(status: .unavailable)
            }
            tableChanged?()
            detailsChanged?()
            return
        }
        let generation = generation
        let cancellation = OSAllocatedUnfairLock(initialState: false)
        self.cancellation = cancellation
        let work = DispatchWorkItem { @Sendable [weak self, read] in
            let loaded = read(context, ids) { cancellation.withLock { $0 } }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.active = nil
                self.cancellation = nil
                self.results.merge(loaded, uniquingKeysWith: { _, new in new })
                self.tableChanged?()
                self.detailsChanged?()
                self.load()
            }
        }
        active = work
        queue.async(execute: work)
        Self.logger.debug("Scheduled signature status reads for \(ids.count) commits")
    }
}

@MainActor
@objc(PBHistorySignatureCellView)
final class HistorySignatureCellView: NSTableCellView {
    override var objectValue: Any? {
        didSet { refreshSignature() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshSignature()
    }

    func refreshSignature() {
        let id = (objectValue as? PBGitCommit)?.sha ?? objectValue as? String
        guard let id, CommitSignatureReader.isObjectID(id) else {
            textField?.stringValue = ""
            textField?.setAccessibilityIdentifier(nil)
            textField?.setAccessibilityLabel(nil)
            toolTip = nil
            return
        }
        let table = enclosingScrollView?.documentView as? PBCommitList
        let coordinator = table?.delegate as? HistoryTableInteractionCoordinator
        let status = coordinator?.signaturePresentation.signatureResult(for: id)
        let title = status?.status.title ?? String(localized: "Checking…")
        textField?.stringValue = title
        textField?.setAccessibilityIdentifier("GitX.History.Signature.\(id)")
        textField?.setAccessibilityLabel(title)
        toolTip = status?.details
    }
}

@MainActor
final class HistorySignatureColumn {
    static func refresh(in history: PBGitHistoryController?) {
        guard let history, history.isViewLoaded,
              let coordinator = history.commitList.delegate as? HistoryTableInteractionCoordinator
        else { return }
        coordinator.signaturePresentation.session.refresh()
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "HistoryCommitSignatures")
    private weak var owner: PBGitHistoryController?
    private weak var commitList: PBCommitList?
    let session: HistoryCommitSignatures
    private var signatureColumnObservation: NSKeyValueObservation?
    private var signatureRowsObservation: NSKeyValueObservation?
    private var signatureViewportObservations: [NSObjectProtocol] = []
    private var visibleRequestPending = false
    private var isClosed = false

    init(owner: PBGitHistoryController, commitList: PBCommitList) {
        self.owner = owner
        self.commitList = commitList
        session = HistoryCommitSignatures(context: { [weak owner] in
            guard let repository = owner?.repository else { return nil }
            return try? repository.task(withArguments: []).executionContext()
        })
        observeSignatureDemand()
    }

    private func observeSignatureDemand() {
        guard let owner, let commitList,
              let column = commitList.tableColumn(withIdentifier: .init("SignatureColumn"))
        else { return }
        session.tableChanged = { [weak self] in self?.updateSignatureCells() }
        signatureColumnObservation = column.observe(\.isHidden, options: [.new]) { [weak self] _, _ in
            // swift6-safety-justification: AppKit publishes table column visibility on the main thread.
            MainActor.assumeIsolated { self?.signatureColumnVisibilityChanged() }
        }
        signatureRowsObservation = owner.commitController.observe(\.arrangedObjects, options: [.initial, .new]) { [weak self] _, _ in
            // swift6-safety-justification: AppKit publishes arranged row changes on the main thread.
            MainActor.assumeIsolated { self?.scheduleVisibleSignatures() }
        }
        guard let clipView = commitList.enclosingScrollView?.contentView else { return }
        // Scrolling moves the clip view's bounds. Resizing the window or dragging
        // the History divider changes its frame and reveals rows without scrolling.
        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true
        signatureViewportObservations = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: clipView, queue: .main) { [weak self] _ in
                // swift6-safety-justification: This notification observer schedules delivery on the main queue.
                MainActor.assumeIsolated { self?.viewportChanged() }
            }
        }
    }

    private var signatureColumn: NSTableColumn? {
        commitList?.tableColumn(withIdentifier: .init("SignatureColumn"))
    }

    /// Showing the column waits a turn, so the table lays out its rows first.
    /// Hiding it drops the table's demand at once: a batch result already queued
    /// then can't start another batch for rows nobody sees.
    private func signatureColumnVisibilityChanged() {
        guard !isClosed else { return }
        guard signatureColumn?.isHidden == true else {
            scheduleVisibleSignatures()
            return
        }
        Self.logger.debug("Signature column hidden; removing demand for visible rows")
        session.setVisible([])
    }

    /// A hidden column has no demand, so scrolling and resizing it do no work.
    private func viewportChanged() {
        guard signatureColumn?.isHidden == false else { return }
        scheduleVisibleSignatures()
    }

    /// Coalesces every demand change in one main-loop turn into a single request.
    /// The request runs after the table has reloaded and laid out its rows.
    private func scheduleVisibleSignatures() {
        guard !isClosed, !visibleRequestPending else { return }
        visibleRequestPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            visibleRequestPending = false
            guard !isClosed else {
                Self.logger.debug("Dropped a visible signature request after History closed")
                return
            }
            requestVisibleSignatures()
        }
    }

    isolated deinit {
        closeSignaturePresentation()
    }

    func closeSignaturePresentation() {
        isClosed = true
        signatureColumnObservation = nil
        signatureRowsObservation = nil
        for observation in signatureViewportObservations {
            NotificationCenter.default.removeObserver(observation)
        }
        signatureViewportObservations = []
        session.close()
    }

    func signatureResult(for id: String) -> CommitSignatureResult? {
        session.result(for: id)
    }

    private func visibleSignatureRows(in table: PBCommitList, count: Int) -> Range<Int> {
        let range = table.rows(in: table.visibleRect)
        guard range.location != NSNotFound, range.location >= 0, range.location < count else { return 0 ..< 0 }
        return range.location ..< min(NSMaxRange(range), count)
    }

    private func requestVisibleSignatures() {
        guard let commitList, signatureColumn?.isHidden == false,
              let commits = owner?.commitController.arrangedObjects as? NSArray
        else {
            session.setVisible([])
            return
        }
        let rows = visibleSignatureRows(in: commitList, count: commits.count)
        Self.logger.debug("Requesting signature status for visible rows \(rows.lowerBound)..<\(rows.upperBound)")
        session.setVisible(rows.compactMap { row in
            guard let commit = commits[row] as? PBGitCommit, !(commit is PBUncommittedChanges) else { return nil }
            return commit.sha
        })
        updateSignatureCells()
    }

    private func updateSignatureCells() {
        guard let commitList, let column = signatureColumn, !column.isHidden else { return }
        let index = commitList.column(withIdentifier: column.identifier)
        guard index >= 0 else { return }
        for row in visibleSignatureRows(in: commitList, count: commitList.numberOfRows) {
            let cell = commitList.view(atColumn: index, row: row, makeIfNecessary: false) as? HistorySignatureCellView
            cell?.refreshSignature()
        }
    }
}

@MainActor
final class HistorySignatureDetails {
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "HistoryCommitSignatures")
    private weak var historyController: PBGitHistoryController?
    private weak var signatureTable: HistorySignatureColumn?
    private var signatureObservations: [NSKeyValueObservation] = []
    private var signatureLabel: NSTextField?
    private var signatureSHA: String?
    private var isClosed = false

    func accessory(containing accessory: NSView) -> NSView {
        let signatureLabel = NSTextField(wrappingLabelWithString: "")
        signatureLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        signatureLabel.setAccessibilityIdentifier("GitX.History.SignatureDetails")
        signatureLabel.isHidden = true
        self.signatureLabel = signatureLabel
        let accessoryStack = NSStackView(views: [signatureLabel, accessory])
        accessoryStack.orientation = .vertical
        accessoryStack.alignment = .width
        accessoryStack.spacing = 4
        accessoryStack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        return accessoryStack
    }

    /// History closes the signature presentation it owns. Details only lets go
    /// of it, and stays closed: History can close before Details binds, because
    /// the web view loads Details a turn after History sets up.
    func close() {
        isClosed = true
        signatureObservations.removeAll()
        signatureTable = nil
    }

    func bind(to history: PBGitHistoryController?) {
        guard !isClosed else {
            Self.logger.debug("Signature details did not bind because History already closed")
            return
        }
        guard signatureTable == nil, let history,
              let coordinator = history.commitList.delegate as? HistoryTableInteractionCoordinator
        else { return }
        historyController = history
        signatureTable = coordinator.signaturePresentation
        coordinator.signaturePresentation.session.detailsChanged = { [weak self] in self?.showSignatureDetails() }
        signatureObservations = [
            history.observe(\.selectedCommitDetailsIndex, options: [.new]) { [weak self] _, _ in
                // swift6-safety-justification: The History pane publishes its selection on the main thread.
                MainActor.assumeIsolated { self?.updateSignatureSelection() }
            },
            history.observe(\.selectedCommits, options: [.initial, .new]) { [weak self] _, _ in
                // swift6-safety-justification: The History pane publishes its selection on the main thread.
                MainActor.assumeIsolated { self?.updateSignatureSelection() }
            },
        ]
    }

    private func updateSignatureSelection() {
        if let historyController, historyController.selectedCommitDetailsIndex == HistoryDetailMode.details.rawValue,
           historyController.singleCommitSelected, let commit = historyController.selectedCommits.first
        {
            signatureSHA = commit.sha
        } else {
            signatureSHA = nil
        }
        signatureTable?.session.select(signatureSHA)
        showSignatureDetails()
    }

    private func showSignatureDetails() {
        guard let signatureLabel else { return }
        guard let signatureSHA else {
            signatureLabel.isHidden = true
            return
        }
        let result = signatureTable?.signatureResult(for: signatureSHA)
        let status = result?.status.title ?? String(localized: "Checking…")
        let summary = String(localized: "Signature — \(status)")
        var lines = [summary]
        if let signer = result?.signer {
            lines.append(signer)
        }
        if let key = result?.key {
            lines.append(key)
        }
        if let result, result.status == .untrusted || result.status == .unavailable {
            lines.append(result.details)
        }
        signatureLabel.stringValue = lines.joined(separator: "\n")
        signatureLabel.setAccessibilityLabel(signatureLabel.stringValue)
        signatureLabel.isHidden = false
    }
}
