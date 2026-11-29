import AppKit
import ForgeKit // swiftlint:disable:this unused_import
import GitXCore
import OSLog // swiftlint:disable:this unused_import

private let sidebarCellIdentifier = NSUserInterfaceItemIdentifier("PBSidebarCellIdentifier")
private let branchesHeaderCellIdentifier = NSUserInterfaceItemIdentifier("PBBranchesHeaderCellIdentifier")
private let forgeAttentionBadgeIdentifier = NSUserInterfaceItemIdentifier("PBForgeAttentionBadgeIdentifier")

private struct WorktreeHistorySelectionOrigin {
    let identity: Data
    let revision: PBGitRevSpecifier

    func matches(identity: Data?, revision: PBGitRevSpecifier?) -> Bool {
        guard let identity, let revision else { return false }
        return self.identity == identity && self.revision === revision
    }
}

/// Matching a revision value preserves a checkout row; only the captured revision
/// object grants passive History authority across reference refreshes.
private struct WorktreeSidebarSelectionPolicy {
    let preservesCheckout: Bool
    let preservesViewedRevision: Bool

    init(selected: PBSourceViewGitWorktreeItem?, viewedRevision: PBGitRevSpecifier?, origin: WorktreeHistorySelectionOrigin?) {
        preservesViewedRevision = origin?.matches(identity: selected?.identity, revision: viewedRevision) == true
        preservesCheckout = selected != nil && (selected?.revSpecifier?.isEqual(viewedRevision) == true || preservesViewedRevision)
    }
}

private struct WorktreeInventoryHeaderInput: Equatable {
    let status: Int
    let hasSnapshot: Bool
    let isStale: Bool
    let capabilityExplanation: String
}

private enum RepositoryForgeSidebarDestination: Equatable {
    case surface(ForgeCollaborationSurface)
    case chooseBinding
}

private final nonisolated class RepositoryReflogSourceViewItem: PBSourceViewItem {
    private let itemIcon = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "Reflog")

    init(reflogTitle: String) {
        super.init(title: reflogTitle, revSpecifier: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("RepositoryReflogSourceViewItem does not support coding")
    }

    override var icon: NSImage? {
        itemIcon
    }
}

private final nonisolated class RepositoryForgeSourceViewItem: PBSourceViewItem {
    let destination: RepositoryForgeSidebarDestination?
    private let itemIcon: NSImage?
    var accessibilityLabel: String

    nonisolated init(
        title: String,
        destination: RepositoryForgeSidebarDestination? = nil,
        symbolName: String,
        accessibilityLabel: String
    ) {
        self.destination = destination
        itemIcon = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)
        self.accessibilityLabel = accessibilityLabel
        super.init(title: title, revSpecifier: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("RepositoryForgeSourceViewItem does not support coding")
    }

    override nonisolated var icon: NSImage? {
        itemIcon
    }
}

/// Owns the repository source-list wiring while delegating sorting and filtering decisions to value types.
@objc(PBGitSidebarController)
open class PBGitSidebarController: PBViewController, NSMenuDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate { // swiftlint:disable:this type_body_length
    private enum RemoteSegment: Int {
        case add = 0
        case fetch = 1
        case pull = 2
        case push = 3
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "RepositorySidebar")
    /// Saves a chosen Forge Repository Binding. Tests replace it to exercise a failed save.
    static var saveForgeBinding: @MainActor (RepositoryForgeCoordinator, RepositoryForgeBindingCandidate, Data?) throws -> Void = {
        _ = try $0.confirmChoice($1, replacing: $2)
    }

    @IBOutlet private weak var window: NSWindow?
    @IBOutlet open private(set) dynamic weak var sourceView: NSOutlineView?
    @IBOutlet public private(set) dynamic weak var sourceListControlsView: NSView?
    @IBOutlet private weak var actionButton: NSPopUpButton?
    @IBOutlet private weak var remoteControls: NSSegmentedControl?

    private let mutableItems = NSMutableArray()
    @objc private dynamic var branches: PBSourceViewItem?
    private var worktreesGroup: PBSourceViewItem?
    private var restoringSelection = false
    private var hasClosed = false
    private let issuedMenus = NSHashTable<NSMenu>.weakObjects()
    private let issuedMenuItems = NSHashTable<NSMenuItem>.weakObjects()
    private var inventoryHeaderState = WorktreeInventoryHeaderState()
    private var inventoryHeaderPresentation: WorktreeInventoryPresentation?
    private var inventoryHeaderInput: WorktreeInventoryHeaderInput?
    private weak var inventoryHeaderCell: PBSidebarTableViewCell?
    private weak var inventoryHeaderService: PBRepositoryWorktreeService?
    private var worktreeHistoryOrigin: WorktreeHistorySelectionOrigin?
    private var selectionControlsRefresh = SidebarSelectionControlsRefreshState()
    private lazy var sidebarHistoryMenuBuilder: HistoryMenuBuilder? = repository.map { HistoryMenuBuilder(repository: $0) }
    private var worktreeObservations: [NSKeyValueObservation] = []
    @objc open private(set) dynamic var remotes: PBSourceViewItem?
    @objc private dynamic var tags: PBSourceViewItem?
    @objc private dynamic var others: PBSourceViewItem?
    @objc private dynamic var submodules: PBSourceViewItem?
    @objc private dynamic var stashes: PBSourceViewItem?
    @objc private dynamic var forgeGroup: PBSourceViewItem?
    private var forgeRepositoryItems: [RepositoryForgeSourceViewItem] = []
    private var forgeSurfaceItems: [ForgeCollaborationSurface: RepositoryForgeSourceViewItem] = [:]
    private var collaborationController: RepositoryForgeCollaborationController?
    private let reflogItem = RepositoryReflogSourceViewItem(reflogTitle: "Reflog")
    private var reflogController: ReflogBrowserController?
    #if DEBUG
        final var productProofForgeDestinationOpening: ((ForgeDestination) -> Bool)?
    #endif
    private var unseenAttentionCount = 0
    @objc private dynamic var branchPresentation: BranchSidebarPresentation?
    @objc private dynamic var lastKnownHeadRef: PBGitRevSpecifier?

    private var currentBranchObservation: NSKeyValueObservation?
    private var branchesObservation: NSKeyValueObservation?
    private var refsObservation: NSKeyValueObservation?
    private var stashesObservation: NSKeyValueObservation?

    @objc open dynamic var items: NSMutableArray {
        mutableItems
    }

    @objc(initWithRepository:superController:)
    override public init?(repository: PBGitRepository, superController controller: PBGitWindowController?) {
        super.init(repository: repository, superController: controller)
        branchPresentation = BranchSidebarPresentation(repository: repository)
    }

    override public init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("PBGitSidebarController must be initialized with a repository")
    }

    override open nonisolated func awakeFromNib() {
        super.awakeFromNib()
        // swift6-safety-justification: AppKit invokes awakeFromNib on the main thread while loading this controller's XIB.
        MainActor.assumeIsolated {
            finishAwakingFromNib()
        }
    }

    private func finishAwakingFromNib() {
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        window?.contentView = view
        sourceView?.setAccessibilityIdentifier("RepositorySidebar")
        if let repository, let windowController {
            collaborationController = RepositoryForgeCollaborationController(
                repository: repository,
                superController: windowController
            )
            collaborationController?.prepare()
        }
        populateList()

        guard let repository else { return }
        lastKnownHeadRef = repository.headRef()
        installRepositoryObservations(repository)

        sourceView?.target = self
        sourceView?.doubleAction = #selector(doubleClicked(_:))
        if let menu = actionButton?.menu {
            menuNeedsUpdate(menu)
        }
        selectCurrentBranch()

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(expandCollapseItem(_:)),
            name: NSOutlineView.itemWillExpandNotification,
            object: sourceView
        )
        center.addObserver(
            self,
            selector: #selector(expandCollapseItem(_:)),
            name: NSOutlineView.itemWillCollapseNotification,
            object: sourceView
        )
        center.addObserver(
            self,
            selector: #selector(repositorySettingsDidChange(_:)),
            name: .repositorySettingsDidChange,
            object: repository
        )
        center.addObserver(
            self,
            selector: #selector(repositorySettingsDidChange(_:)),
            name: .branchSidebarSettingsDidChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(forgeAccessDidChange(_:)),
            name: .repositoryForgeAccountDidChange,
            object: repository
        )
        center.addObserver(
            self,
            selector: #selector(attentionUnseenDidChange(_:)),
            name: .repositoryAttentionUnseenDidChange,
            object: repository
        )
    }

    override open func closeView() {
        guard !hasClosed else { return }
        let outline = sourceView
        let selectedItems = outline?.selectedRowIndexes.compactMap { outline?.item(atRow: $0) as? PBSourceViewItem } ?? []
        hasClosed = true
        reflogController?.closeView()
        sourceView?.delegate = nil
        sourceView?.target = nil
        sourceView?.doubleAction = nil
        actionButton?.isEnabled = false
        remoteControls?.isEnabled = false
        if isViewLoaded {
            disconnectOwnedControls(in: view)
        }
        if let controls = sourceListControlsView {
            disconnectOwnedControls(in: controls)
        }
        if let menu = actionButton?.menu {
            rememberMenu(menu)
        }
        for item in issuedMenuItems.allObjects {
            revokeMenuItem(item)
        }
        for menu in issuedMenus.allObjects {
            revokeMenu(menu)
        }
        let itemCount = issuedMenuItems.count
        Self.logger.info("Closed sidebar: count=\(itemCount) category=lifetime")
        issuedMenuItems.removeAllObjects()
        issuedMenus.removeAllObjects()
        inventoryHeaderCell?.setInventoryProgress(visible: false, message: nil)
        worktreeObservations.removeAll()
        currentBranchObservation = nil
        branchesObservation = nil
        refsObservation = nil
        stashesObservation = nil
        NotificationCenter.default.removeObserver(self)
        super.closeView()
        // Removing the source-list delegate/view can clear AppKit's selection.
        // Restore retained model identities only after event authority is revoked.
        if let outline {
            let rows = selectedItems.compactMap { item -> Int? in
                var ancestors: [PBSourceViewItem] = []
                var parent = item.parent
                while let current = parent {
                    ancestors.append(current)
                    parent = current.parent
                }
                ancestors.reversed().forEach { outline.expandItem($0) }
                let row = outline.row(forItem: item)
                return row >= 0 ? row : nil
            }
            outline.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
        }
    }

    private func disconnectOwnedControls(in view: NSView) {
        if let control = view as? NSControl, control.target === self {
            control.target = nil
            control.action = nil
            control.isEnabled = false
        }
        for child in view.subviews {
            disconnectOwnedControls(in: child)
        }
    }

    private func rememberMenu(_ menu: NSMenu) {
        issuedMenus.add(menu)
        for item in menu.items {
            issuedMenuItems.add(item)
            if let submenu = item.submenu {
                rememberMenu(submenu)
            }
        }
    }

    private func revokeMenuItem(_ item: NSMenuItem) {
        item.isEnabled = false
        item.target = nil
        item.action = nil
        item.representedObject = nil
        if let submenu = item.submenu {
            revokeMenu(submenu)
        }
    }

    private func revokeMenu(_ menu: NSMenu) {
        menu.delegate = nil
        menu.items.forEach(revokeMenuItem)
        menu.removeAllItems()
    }

    isolated deinit {
        collaborationController?.closeView()
        reflogController?.closeView()
        NotificationCenter.default.removeObserver(self)
    }

    private nonisolated func performRepositoryObservationOnMain(
        _ body: @escaping @MainActor @Sendable (PBGitSidebarController) -> Void
    ) {
        let deliver: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !self.hasClosed else { return }
            body(self)
        }
        if Thread.isMainThread {
            // swift6-safety-justification: The main-thread check proves synchronous execution is on MainActor's AppKit executor.
            MainActor.assumeIsolated(deliver)
        } else {
            Task { @MainActor in deliver() }
        }
    }

    private func installRepositoryObservations(_ repository: PBGitRepository) {
        currentBranchObservation = repository.observe(\.currentBranch, options: []) { [weak self] _, _ in
            self?.performRepositoryObservationOnMain { sidebar in
                sidebar.beginSelectionControlsRefresh()
                defer { sidebar.finishSelectionControlsRefresh() }
                sidebar.restoringSidebarSelection {
                    let selected = sidebar.selectedItem() as? PBSourceViewGitWorktreeItem
                    let selectedReflog = sidebar.isReflogSelected
                    let selectedForge = sidebar.selectedForgeSurface()
                    let revision = sidebar.repository?.currentBranch
                    sidebar.sourceView?.reloadData()
                    if sidebar.restoreReflogSelection(selectedReflog) || sidebar.restoreForgeSelection(selectedForge) {
                        return
                    }
                    let policy = WorktreeSidebarSelectionPolicy(selected: selected, viewedRevision: revision, origin: sidebar.worktreeHistoryOrigin)
                    if !policy.preservesCheckout || !sidebar.restoreWorktreeSelection(selected?.identity) {
                        sidebar.selectCurrentBranch()
                    }
                }
            }
        }
        branchesObservation = repository.observe(\.branches, options: [.old, .new]) { [weak self] _, _ in
            self?.performRepositoryObservationOnMain { $0.reloadSidebarPresentation() }
        }
        refsObservation = repository.observe(\.refs, options: []) { [weak self] _, _ in
            self?.performRepositoryObservationOnMain { $0.reloadSidebarAfterReferencesChange() }
        }
        worktreeObservations = [
            repository.observe(\.worktrees, options: []) { [weak self] _, _ in
                self?.performRepositoryObservationOnMain { $0.reloadWorktreePresentation() }
            },
            repository.observe(\.worktreeFeatureAvailable, options: []) { [weak self] _, _ in
                self?.performRepositoryObservationOnMain { $0.reloadWorktreePresentation() }
            },
            repository.observe(\.worktreeService.inventoryStatus, options: []) { [weak self] _, _ in
                self?.performRepositoryObservationOnMain { $0.reloadWorktreeHeader() }
            },
        ]
        stashesObservation = repository.observe(\.stashes, options: []) { [weak self] _, _ in
            self?.performRepositoryObservationOnMain { $0.reloadStashes() }
        }
    }

    private func reloadStashes() {
        guard !hasClosed, let stashes, let repository else { return }
        for item in stashes.sortedChildren {
            stashes.removeChild(item)
        }
        for stash in repository.stashes {
            stashes.addChild(PBSourceViewGitStashItem(stash: stash))
        }
        sourceView?.expandItem(stashes)
        sourceView?.reloadItem(stashes, reloadChildren: true)
    }

    @objc(repositorySettingsDidChange:)
    dynamic func repositorySettingsDidChange(_ notification: Notification) {
        reloadSidebarPresentation()
    }

    @objc dynamic func reloadSidebarPresentation() {
        guard !hasClosed else { return }
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        restoringSidebarSelection { restoreSidebarPresentation() }
    }

    private final func restoringSidebarSelection(_ restore: () -> Void) {
        let previousRestoring = restoringSelection
        restoringSelection = true
        defer { restoringSelection = previousRestoring }
        restore()
    }

    private final func restoreSidebarPresentation() {
        let selectedReflog = isReflogSelected
        let selectedForgeSurface = selectedForgeSurface()
        let selectedWorktree = (selectedItem() as? PBSourceViewGitWorktreeItem)?.identity
        let viewedRevision = repository?.currentBranch
        populateList()
        if restoreReflogSelection(selectedReflog) {
            return
        }
        if restoreWorktreeSelection(selectedWorktree) {
            return
        }
        if restoreForgeSelection(selectedForgeSurface) {
            return
        }
        if let viewedRevision, let item = item(for: viewedRevision) {
            expandItemAndParents(item)
            select(item)
        } else {
            selectCurrentBranch()
        }
    }

    /// Discovery restores sidebar rows without taking navigation authority from
    /// the content currently mounted by an inspector or another presenter.
    private final func reloadWorktreePresentation() {
        guard !hasClosed else { return }
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        reloadSidebarPresentation()
        Self.logger.info("Refreshed worktree sidebar while preserving mounted content")
    }

    @discardableResult
    private func updateInventoryHeaderPresentation() -> Bool {
        guard let service = repository?.worktreeService else { return false }
        if inventoryHeaderService !== service {
            inventoryHeaderService = service
            inventoryHeaderState = WorktreeInventoryHeaderState()
            inventoryHeaderInput = nil
        }
        let input = WorktreeInventoryHeaderInput(status: service.inventoryStatus, hasSnapshot: service.hasPublishedSnapshot,
                                                 isStale: service.isSnapshotStale, capabilityExplanation: service.explanation)
        guard input != inventoryHeaderInput else { return false }
        inventoryHeaderInput = input
        let presentation = inventoryHeaderState.presentation(rawStatus: input.status, hasSnapshot: input.hasSnapshot,
                                                             isSnapshotStale: input.isStale, capabilityExplanation: input.capabilityExplanation)
        let changed = presentation != inventoryHeaderPresentation
        inventoryHeaderPresentation = presentation
        return changed
    }

    private func reloadWorktreeHeader() {
        guard !hasClosed, updateInventoryHeaderPresentation() else { return }
        guard let worktreesGroup else { return }
        sourceView?.reloadItem(worktreesGroup, reloadChildren: false)
        Self.logger.debug("Updated settled worktree inventory header without rebuilding sidebar rows")
    }

    @objc(showForgeAttention:)
    // AppKit dispatches this target/action selector through the responder chain.
    // swiftlint:disable:next unused_declaration
    dynamic func showForgeAttention(_ sender: Any?) {
        showForgeSurface(.attention)
    }

    @objc dynamic func selectedItem() -> PBSourceViewItem? {
        guard let sourceView else { return nil }
        return sourceView.item(atRow: sourceView.selectedRow) as? PBSourceViewItem
    }

    var isReflogSelected: Bool {
        selectedItem() === reflogItem
    }

    func showReflog() {
        guard !hasClosed, let repository else { return }
        if reflogController == nil {
            reflogController = ReflogBrowserController.make(repository: repository, windowController: windowController)
        }
        guard let reflogController else { return }
        let alreadyLoaded = reflogController.isViewLoaded
        windowController?.changeContentController(reflogController)
        if alreadyLoaded {
            reflogController.refresh(nil)
        }
        restoringSidebarSelection { _ = restoreReflogSelection(true) }
    }

    @discardableResult
    private func restoreReflogSelection(_ selected: Bool) -> Bool {
        guard selected, !hasClosed else { return false }
        let previousRestoring = restoringSelection
        restoringSelection = true
        defer { restoringSelection = previousRestoring }
        expandItemAndParents(reflogItem)
        select(reflogItem)
        return true
    }

    @objc open dynamic func selectCurrentBranch() {
        guard !hasClosed else { return }
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        guard let repository else { return }
        guard let revision = repository.currentBranch else {
            repository.reloadRefs()
            repository.readCurrentBranch()
            return
        }

        dispatchPrecondition(condition: .onQueue(.main))
        let selectedWorktree = selectedItem() as? PBSourceViewGitWorktreeItem
        let policy = WorktreeSidebarSelectionPolicy(selected: selectedWorktree, viewedRevision: revision, origin: worktreeHistoryOrigin)
        if policy.preservesCheckout {
            // Different detached checkouts can share a revision. Keep the
            // clicked checkout rather than selecting the first matching row.
            Self.logger.debug("Preserved selected checkout: count=1 category=revision")
            return
        }
        worktreeHistoryOrigin = nil
        if let item = add(revision: revision), let sourceView {
            expandItemAndParents(item)
            let row = sourceView.row(forItem: item)
            if row >= 0 {
                sourceView.deselectAll(nil)
                sourceView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        }
    }

    /// Explicit History adopts the selected checkout's latest published
    /// revision; passive restoration retains the revision already being viewed.
    func browseSelectedWorktreeHistory() -> Bool {
        guard !hasClosed else { return false }
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        guard let repository, let selected = selectedItem() as? PBSourceViewGitWorktreeItem else { return false }
        let identity = selected.identity
        guard let latest = repository.worktreeService.worktrees.first(where: { $0.canonicalIdentity == identity }) else {
            worktreeHistoryOrigin = nil
            Self.logger.info("Worktree History return: count=1 category=registration-unavailable")
            return true
        }
        guard let revision = PBSourceViewGitWorktreeItem(worktree: latest).revSpecifier else {
            Self.logger.info("Worktree History return: count=1 category=revision-unavailable")
            return true
        }
        if repository.currentBranch?.isEqual(revision) != true {
            // KVO synchronizes the sidebar before the setter returns. Bind the
            // intended checkout first, including equal-OID sibling rows.
            worktreeHistoryOrigin = WorktreeHistorySelectionOrigin(identity: identity, revision: revision)
            repository.currentBranch = revision
        }
        if let actualRevision = repository.currentBranch {
            worktreeHistoryOrigin = WorktreeHistorySelectionOrigin(identity: identity, revision: actualRevision)
        }
        Self.logger.info("Worktree History return: count=1 category=latest-captured-revision")
        return true
    }

    @objc(itemForRev:)
    dynamic func item(for revision: PBGitRevSpecifier) -> PBSourceViewItem? {
        for case let item as PBSourceViewItem in mutableItems {
            if let found = item.findRev(revision) {
                return found
            }
        }
        return nil
    }

    @objc(addRevSpec:)
    dynamic func add(revision: PBGitRevSpecifier) -> PBSourceViewItem? { // swiftlint:disable:this cyclomatic_complexity
        guard !hasClosed else { return nil }
        if let ref = revision.simpleRef(),
           let item = worktreesGroup?.sortedChildren.compactMap({ $0 as? PBSourceViewGitWorktreeItem }).first(where: { $0.worktree.value.branchIdentity == Data(ref.utf8) })
        {
            return item
        }
        if let existing = item(for: revision) {
            return existing
        }

        let simpleReference = revision.isSimpleRef ? revision.simpleRef() : nil
        let plan = SidebarRevisionPolicy.plan(
            simpleReference: simpleReference,
            shouldShowBranch: branchPresentation?.shouldShow(revision: revision) ?? true,
            usesRecentBranchSorting: branchPresentation?.usesRecentSorting ?? false
        )
        let item: PBSourceViewItem?
        switch plan.placement {
        case .other:
            item = PBSourceViewItem(revSpec: revision)
            others?.addChild(item)
            return item
        case .branchRoot:
            item = PBSourceViewItem(revSpec: revision)
            if simpleReference?.hasPrefix("refs/heads/") == true,
               branchPresentation?.usesRecentSorting == true
            {
                if let shortName = item?.ref()?.shortName() {
                    item?.title = shortName
                }
            }
            branches?.addChild(item)
        case .branchPath:
            branches?.addRev(revision, toPath: plan.path)
            item = nil
        case .tagPath:
            tags?.addRev(revision, toPath: plan.path)
            item = nil
        case .remotePath:
            remotes?.addRev(revision, toPath: plan.path)
            item = nil
        case .hidden:
            return nil
        case .unsupported:
            item = nil
        }
        return item ?? self.item(for: revision)
    }

    @objc dynamic func reloadSidebarAfterReferencesChange() {
        guard !hasClosed else { return }
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        restoringSidebarSelection { restoreSidebarAfterReferencesChange() }
    }

    private final func restoreSidebarAfterReferencesChange() {
        guard let repository else { return }
        let selectedReflog = isReflogSelected
        reflogController?.repositoryDidChange()
        let selectedForgeSurface = selectedForgeSurface()
        let selectedWorktree = (selectedItem() as? PBSourceViewGitWorktreeItem)?.identity
        var viewedRevision = repository.currentBranch
        let newHead = repository.headRef()
        let policy = WorktreeSidebarSelectionPolicy(selected: selectedItem() as? PBSourceViewGitWorktreeItem, viewedRevision: viewedRevision, origin: worktreeHistoryOrigin)
        let preservesWorktreeHistory = policy.preservesViewedRevision
        let followHead = !preservesWorktreeHistory && HistoryRefreshSelectionPolicy.shouldFollowCheckedOutBranch(
            stageSelected: false,
            viewedRef: viewedRevision?.simpleRef(),
            previousHeadRef: lastKnownHeadRef?.simpleRef()
        )
        if followHead, let newHead, viewedRevision?.isEqual(newHead) != true {
            repository.currentBranch = newHead
            viewedRevision = newHead
        }

        populateList()
        let restoredReflog = restoreReflogSelection(selectedReflog)
        let restoredWorktree = !restoredReflog && restoreWorktreeSelection(selectedWorktree)
        let restoredSurface = restoredReflog || restoredWorktree || restoreForgeSelection(selectedForgeSurface)
        var restoredRevision = false
        if !restoredSurface, let viewedRevision, let item = item(for: viewedRevision) {
            expandItemAndParents(item)
            select(item)
            restoredRevision = true
        }
        if !restoredWorktree || !preservesWorktreeHistory {
            fallBackIfViewedReferenceDisappeared(
                restored: restoredRevision, viewedRevision: viewedRevision, checkedOut: newHead, preservingSurface: restoredSurface
            )
        }

        let previousHeadName = lastKnownHeadRef?.simpleRef() ?? "(none)"
        let newHeadName = newHead?.simpleRef() ?? "(none)"
        Self.logger.info(
            "Refreshed sidebar refs: HEAD \(previousHeadName, privacy: .public) -> \(newHeadName, privacy: .public), followed=\(followHead, privacy: .public)"
        )
        lastKnownHeadRef = newHead
    }

    /// A viewed reference deleted outside GitX falls back to the checked-out branch. Selection
    /// restoration stays passive, so mounted inspector and Forge content remain in place.
    final func fallBackIfViewedReferenceDisappeared(
        restored: Bool,
        viewedRevision: PBGitRevSpecifier?,
        checkedOut: PBGitRevSpecifier?,
        preservingSurface: Bool = false
    ) {
        guard let repository, let viewedRef = viewedRevision?.ref(), viewedRef.ref.hasPrefix("refs/") else { return }
        let referenceSurvives = repository.refExists(viewedRef)
        let fallback = SidebarSelectionFallbackPolicy.resolve(
            restoredSelection: restored && referenceSurvives,
            viewedReferenceName: viewedRef.ref,
            viewedReferenceSurvives: referenceSurvives,
            checkedOutReferenceName: checkedOut?.simpleRef()
        )
        switch fallback {
        case .keep:
            return
        case .none:
            Self.logger.notice("Viewed reference disappeared without a checked-out reference to select")
        case let .checkedOutBranch(announcement):
            guard let checkedOut else { return }
            repository.currentBranch = checkedOut
            if !preservingSurface, let item = item(for: checkedOut) ?? add(revision: checkedOut) {
                expandItemAndParents(item)
                select(item)
            }
            Self.logger.info("Viewed reference disappeared; selected the checked-out branch")
            AccessibilityAnnouncer.announce(announcement, from: sourceView)
        }
    }

    @objc private dynamic func synchronizeConfiguredRemotes() {
        guard !hasClosed else { return }
        guard let remotes, let repository else { return }
        let remoteItems = remotes.sortedChildren
        var nonEmptyNames: [String] = []
        var itemsByName: [String: PBSourceViewItem] = [:]
        for item in remoteItems where item is PBSourceViewGitRemoteItem {
            itemsByName[item.title] = item
            if !item.sortedChildren.isEmpty {
                nonEmptyNames.append(item.title)
            }
        }

        let plan = SidebarRemotePolicy.syncPlan(
            configuredRemoteNames: repository.remotes() ?? [],
            existingRemoteNames: Array(itemsByName.keys),
            nonEmptyRemoteNames: nonEmptyNames
        )
        for name in plan.namesToAdd {
            remotes.addChild(PBSourceViewGitRemoteItem(title: name, revSpecifier: nil))
        }
        for name in plan.namesToRemove {
            remotes.removeChild(itemsByName[name])
        }
        if !plan.namesToAdd.isEmpty || !plan.namesToRemove.isEmpty {
            Self.logger.info(
                "Synchronized configured remotes: added=\(plan.namesToAdd, privacy: .public) removed=\(plan.namesToRemove, privacy: .public)"
            )
        }
    }

    @objc(removeRevSpec:)
    // swiftlint:disable:next unused_declaration -- Objective-C compatibility selector exercised by app-hosted tests.
    dynamic func remove(revision: PBGitRevSpecifier) {
        guard !hasClosed else { return }
        guard let item = item(for: revision) else { return }
        item.parent?.removeChild(item)
        sourceView?.reloadData()
    }

    @objc(openSubmoduleFromMenuItem:)
    dynamic func openSubmodule(from menuItem: NSMenuItem) {
        guard !hasClosed else { return }
        guard let url = menuItem.representedObject as? URL else { return }
        openSubmodule(at: url)
    }

    @objc(openSubmoduleAtURL:)
    dynamic func openSubmodule(at url: URL) {
        guard !hasClosed else { return }
        RepositoryOpenCoordinator.shared.open(
            urls: [url],
            sourceWindow: windowController?.window
        ) { [weak self] _, errors in
            guard let self, !self.hasClosed else { return }
            for error in errors {
                self.windowController?.showErrorSheet(error)
            }
        }
    }

    private func expandItemAndParents(_ item: PBSourceViewItem) {
        guard !hasClosed else { return }
        sourceView?.pbExpandItem(item, expandParents: true)
    }

    private func select(_ item: PBSourceViewItem) {
        guard !hasClosed else { return }
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        guard let sourceView else { return }
        let row = sourceView.row(forItem: item)
        if row >= 0 {
            sourceView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    @discardableResult
    private func restoreWorktreeSelection(_ identity: Data?) -> Bool {
        guard !hasClosed else { return false }
        guard let identity,
              let item = worktreesGroup?.sortedChildren.compactMap({ $0 as? PBSourceViewGitWorktreeItem }).first(where: { $0.identity == identity }) else { return false }
        let previousRestoring = restoringSelection
        restoringSelection = true
        defer { restoringSelection = previousRestoring }
        expandItemAndParents(item)
        select(item)
        return true
    }

    private func selectedForgeSurface() -> ForgeCollaborationSurface? {
        guard let item = selectedItem() as? RepositoryForgeSourceViewItem,
              case let .surface(surface) = item.destination
        else { return nil }
        return surface
    }

    @discardableResult
    private func restoreForgeSelection(_ surface: ForgeCollaborationSurface?) -> Bool {
        guard !hasClosed else { return false }
        guard let surface, let item = forgeSurfaceItems[surface] else { return false }
        expandItemAndParents(item)
        select(item)
        return true
    }

    private func forgeGroupTitle() -> String {
        guard let repository else { return "Forge" }
        return RepositoryForgeCoordinator(repository: repository).resolveBinding().providerName ?? "Forge"
    }

    private func populateForgeGroup(_ group: PBSourceViewItem) {
        guard let repository else { return }
        let coordinator = RepositoryForgeCoordinator(repository: repository)
        let resolution = coordinator.resolveBinding()
        guard let binding = resolution.binding else {
            if resolution.kind == .requiresChoice {
                let choice = RepositoryForgeSourceViewItem(
                    title: "Choose Primary Repository…",
                    destination: .chooseBinding,
                    symbolName: "point.3.connected.trianglepath.dotted",
                    accessibilityLabel: "Choose Primary Forge Repository"
                )
                group.addChild(choice)
                forgeRepositoryItems = [choice]
            }
            return
        }

        var presentations = collaborationController?.sidebarRepositories ?? []
        if presentations.isEmpty {
            presentations = RepositoryForgeSidebarPresenter.repositories(
                binding: binding,
                candidates: coordinator.sidebarCandidates(),
                accountLogin: collaborationController?.currentAccountLogin
            )
        }
        for presentation in presentations {
            let repositoryItem = RepositoryForgeSourceViewItem(
                title: presentation.detailText,
                symbolName: presentation.isPrimary ? "externaldrive.connected.to.line.below" : "network",
                accessibilityLabel: "\(presentation.repositoryName), \(presentation.relationships.map(\.rawValue).joined(separator: ", "))"
            )
            group.addChild(repositoryItem)
            forgeRepositoryItems.append(repositoryItem)
            guard presentation.isPrimary else { continue }
            let surfaces = collaborationController?.availableSidebarSurfaces
                ?? [.pullRequests, .issues]
            for surface in surfaces {
                let presentation = surface == .attention
                    ? RepositoryAttentionUnseenPresenter.present(count: unseenAttentionCount)
                    : nil
                let item = RepositoryForgeSourceViewItem(
                    title: surface.displayName,
                    destination: .surface(surface),
                    symbolName: Self.forgeSymbol(surface),
                    accessibilityLabel: presentation?.sidebarAccessibilityLabel ?? surface.displayName
                )
                repositoryItem.addChild(item)
                forgeSurfaceItems[surface] = item
            }
        }
    }

    private static func forgeSymbol(_ surface: ForgeCollaborationSurface) -> String {
        switch surface {
        case .pullRequests: "arrow.triangle.pull"
        case .issues: "exclamationmark.circle"
        case .attention: "bell"
        }
    }

    private func showForgeSurface(_ surface: ForgeCollaborationSurface) {
        guard !hasClosed else { return }
        guard let collaborationController else { return }
        collaborationController.show(surface)
        windowController?.changeContentController(collaborationController)
        if let item = forgeSurfaceItems[surface] {
            expandItemAndParents(item)
            select(item)
        }
    }

    @discardableResult
    @inline(never)
    func openForgeDestination(_ destination: ForgeDestination) -> Bool {
        guard !hasClosed else { return false }
        #if DEBUG
            let opened: Bool
            if let productProofForgeDestinationOpening {
                opened = productProofForgeDestinationOpening(destination)
            } else {
                opened = collaborationController?.openNative(destination) == true
            }
        #else
            let opened = collaborationController?.openNative(destination) == true
        #endif
        guard opened else { return false }
        if case .pullRequest = destination {
            restoreForgeSelection(.pullRequests)
        } else if case .issue = destination {
            restoreForgeSelection(.issues)
        }
        return true
    }

    private func chooseForgeBinding() {
        guard !hasClosed, let repository else { return }
        let coordinator = RepositoryForgeCoordinator(repository: repository)
        let expectedBinding = coordinator.bindingChoicePayload
        let resolution = coordinator.resolveBinding()
        guard resolution.kind == .requiresChoice else { return }
        let presenter = AppKitRepositoryForgeLinkAlertPresenter(
            windowProvider: { [weak self] in self?.windowController?.window },
            errorPresentation: { [weak self] error in self?.windowController?.showErrorSheet(error) }
        )
        presenter.chooseBinding(from: resolution.candidates) { [weak self] candidate in
            guard let self, !self.hasClosed, let candidate else { return }
            do {
                try Self.saveForgeBinding(coordinator, candidate, expectedBinding)
                self.collaborationController?.repositoryBindingDidChange()
                self.populateList()
            } catch {
                Self.logger.error("Could not save the chosen Forge Repository Binding")
                self.windowController?.showErrorSheet(error)
            }
        }
    }

    @objc private func forgeAccessDidChange(_: Notification) {
        guard !hasClosed else { return }
        let selectedReflog = isReflogSelected
        let selectedDestination = (selectedItem() as? RepositoryForgeSourceViewItem)?.destination
        populateList()
        if restoreReflogSelection(selectedReflog) {
            return
        }
        if case let .surface(surface) = selectedDestination,
           let item = forgeSurfaceItems[surface]
        {
            expandItemAndParents(item)
            select(item)
        } else if case .surface = selectedDestination,
                  let fallback = collaborationController?.availableSidebarSurfaces.first,
                  let item = forgeSurfaceItems[fallback]
        {
            expandItemAndParents(item)
            select(item)
        }
    }

    @objc private func attentionUnseenDidChange(_ notification: Notification) {
        guard !hasClosed else { return }
        unseenAttentionCount = max(
            0,
            notification.userInfo?[RepositoryAttentionNotificationKey.count] as? Int ?? 0
        )
        guard let item = forgeSurfaceItems[.attention] else { return }
        item.accessibilityLabel = RepositoryAttentionUnseenPresenter.present(
            count: unseenAttentionCount
        ).sidebarAccessibilityLabel
        sourceView?.reloadItem(item)
    }

    @objc private dynamic func populateList() {
        guard !hasClosed else { return }
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        guard let repository else { return }
        let previousRestoring = restoringSelection
        restoringSelection = true
        defer { restoringSelection = previousRestoring }
        if branchPresentation == nil {
            branchPresentation = BranchSidebarPresentation(repository: repository)
        }
        branchPresentation?.reload()
        updateInventoryHeaderPresentation()
        mutableItems.removeAllObjects()

        let project = PBSourceViewItem.groupItem(withTitle: repository.projectName() ?? "")
        project.isUncollapsible = true
        project.addChild(reflogItem)
        let branches = PBSourceViewItem.groupItem(withTitle: "Branches")
        let worktreesGroup = PBSourceViewItem.groupItem(withTitle: "Worktrees")
        self.worktreesGroup = worktreesGroup
        let remotes = PBSourceViewItem.groupItem(withTitle: "Remotes")
        let tags = PBSourceViewItem.groupItem(withTitle: "Tags")
        let stashes = PBSourceViewItem.groupItem(withTitle: "Stashes")
        let submodules = PBSourceViewItem.groupItem(withTitle: "Submodules")
        let others = PBSourceViewItem.groupItem(withTitle: "Other")
        let forgeGroup = PBSourceViewItem.groupItem(withTitle: forgeGroupTitle())
        self.branches = branches
        self.remotes = remotes
        self.tags = tags
        self.stashes = stashes
        self.submodules = submodules
        self.others = others
        self.forgeGroup = forgeGroup
        forgeRepositoryItems = []
        forgeSurfaceItems = [:]
        populateForgeGroup(forgeGroup)

        for stash in repository.stashes {
            stashes.addChild(PBSourceViewGitStashItem(stash: stash))
        }
        if repository.worktreeFeatureAvailable {
            for worktree in repository.worktreeService.worktrees where !worktree.isCurrent {
                worktreesGroup.addChild(PBSourceViewGitWorktreeItem(worktree: worktree))
            }
        }
        for revision in repository.branches {
            _ = add(revision: revision)
        }
        synchronizeConfiguredRemotes()
        for rawSubmodule in repository.submodules {
            guard let submodule = rawSubmodule as? GTSubmodule else {
                Self.logger.error("Ignored an invalid repository submodule object")
                continue
            }
            submodules.addChild(PBSourceViewGitSubmoduleItem(submodule: submodule))
        }

        let settings = RepositoryUISettings(repository: repository)
        mutableItems.add(project)
        if !forgeRepositoryItems.isEmpty {
            mutableItems.add(forgeGroup)
        }
        mutableItems.add(branches)
        mutableItems.add(worktreesGroup)
        if settings.isSidebarGroupVisible("Remotes") {
            mutableItems.add(remotes)
        }
        if settings.isSidebarGroupVisible("Tags") {
            mutableItems.add(tags)
        }
        if settings.isSidebarGroupVisible("Stashes") {
            mutableItems.add(stashes)
        }
        if settings.isSidebarGroupVisible("Submodules") {
            mutableItems.add(submodules)
        }
        if settings.isSidebarGroupVisible("Other") {
            mutableItems.add(others)
        }

        sourceView?.reloadData()
        sourceView?.expandItem(project)
        sourceView?.expandItem(forgeGroup, expandChildren: true)
        sourceView?.expandItem(branches, expandChildren: true)
        sourceView?.expandItem(worktreesGroup)
        sourceView?.expandItem(remotes)
        sourceView?.expandItem(stashes)
        sourceView?.expandItem(submodules)
        sourceView?.reloadItem(nil, reloadChildren: true)
    }
}

public extension PBGitSidebarController {
    @objc dynamic func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !hasClosed, !restoringSelection else { return }
        beginSelectionControlsRefresh()
        defer { finishSelectionControlsRefresh() }
        let selected = selectedItem()
        if !(selected is PBSourceViewGitWorktreeItem) || selected?.revSpecifier == nil {
            worktreeHistoryOrigin = nil
        }
        if selected === reflogItem {
            showReflog()
        } else if let forgeItem = selected as? RepositoryForgeSourceViewItem,
                  let destination = forgeItem.destination
        {
            switch destination {
            case let .surface(surface):
                showForgeSurface(surface)
            case .chooseBinding:
                chooseForgeBinding()
            }
        } else if let item = selected, let revision = item.revSpecifier {
            if repository?.currentBranch?.isEqual(revision) != true {
                if let worktree = item as? PBSourceViewGitWorktreeItem {
                    worktreeHistoryOrigin = WorktreeHistorySelectionOrigin(identity: worktree.identity, revision: revision)
                }
                repository?.currentBranch = revision
            }
            if let worktree = item as? PBSourceViewGitWorktreeItem, let actualRevision = repository?.currentBranch {
                worktreeHistoryOrigin = WorktreeHistorySelectionOrigin(identity: worktree.identity, revision: actualRevision)
            }
            if let history = windowController?.historyViewController {
                windowController?.changeContentController(history)
            }
        }
    }

    @objc internal dynamic func doubleClicked(_ sender: Any?) {
        guard !hasClosed else { return }
        guard let item = selectedItem() else { return }
        if let worktree = item as? PBSourceViewGitWorktreeItem {
            windowController?.open(worktree: worktree.worktree)
        } else if let submodule = item as? PBSourceViewGitSubmoduleItem {
            openSubmodule(at: submodule.path)
        } else if let branch = item as? PBSourceViewGitBranchItem, let ref = branch.ref() {
            do {
                _ = try repository?.checkoutRefish(ref)
            } catch {
                windowController?.showErrorSheet(error)
            }
        }
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        shouldEdit tableColumn: NSTableColumn?,
        item: Any
    ) -> Bool {
        false
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? PBSourceViewItem)?.isGroupItem ?? false
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        viewFor tableColumn: NSTableColumn?,
        item: Any
    ) -> NSView? {
        guard !hasClosed, let item = item as? PBSourceViewItem else { return nil }
        if item === branches {
            let header = (outlineView.makeView(withIdentifier: branchesHeaderCellIdentifier, owner: self) as? NSTableCellView)
                ?? makeBranchesHeader(for: outlineView)
            configureBranchesHeader(header)
            return header
        }

        guard let cell = outlineView.makeView(
            withIdentifier: sidebarCellIdentifier,
            owner: outlineView
        ) as? PBSidebarTableViewCell else { return nil }
        cell.setInventoryProgress(visible: false, message: nil)
        cell.textField?.stringValue = item.title
        cell.imageView?.image = item.icon
        cell.isCheckedOut = item.revSpecifier?.isEqual(repository?.headRef()) == true
        configureForgeCell(cell, item: item)
        let worktree = (item as? PBSourceViewGitWorktreeItem)?.worktree
        cell.isLocked = worktree?.isLocked == true
        cell.isUnavailable = worktree?.isUnavailable == true
        cell.toolTip = worktree.map { WorktreePresentation.details($0.value) }
        if let worktree {
            cell.setAccessibilityIdentifier("RepositoryWorktreeItem")
            cell.textField?.setAccessibilityIdentifier("RepositoryWorktreeItem")
            cell.textField?.setAccessibilityLabel(item.title)
            cell.textField?.setAccessibilityHelp(WorktreePresentation.details(worktree.value))
            cell.setAccessibilityLabel(item.title)
            cell.setAccessibilityHelp(WorktreePresentation.details(worktree.value))
            cell.setAccessibilityValue(WorktreePresentation.details(worktree.value))
        } else {
            cell.textField?.setAccessibilityIdentifier(nil)
            cell.textField?.setAccessibilityLabel(nil)
            cell.textField?.setAccessibilityHelp(nil)
            cell.setAccessibilityHelp(nil)
            cell.setAccessibilityValue(nil)
        }
        if item === worktreesGroup, let presentation = inventoryHeaderPresentation {
            inventoryHeaderCell = cell
            cell.setInventoryProgress(visible: presentation.showsInitialProgress, message: presentation.message)
            cell.imageView?.image = presentation.warns ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: presentation.message) : nil
            cell.toolTip = presentation.message
            cell.setAccessibilityIdentifier("RepositoryWorktreesGroup")
            cell.setAccessibilityLabel("Worktrees")
            cell.setAccessibilityValue(presentation.message ?? "Up to date")
            cell.textField?.setAccessibilityIdentifier("RepositoryWorktreesGroup")
            cell.textField?.setAccessibilityHelp(presentation.message)
        }
        if item === reflogItem {
            cell.setAccessibilityIdentifier("GitX.Sidebar.Reflog")
            cell.setAccessibilityLabel("Reflog")
            cell.textField?.setAccessibilityIdentifier("GitX.Sidebar.Reflog")
        }
        return cell
    }

    private func configureForgeCell(_ cell: PBSidebarTableViewCell, item: PBSourceViewItem) {
        let forgeItem = item as? RepositoryForgeSourceViewItem
        cell.setAccessibilityIdentifier(forgeItem == nil ? nil : "RepositoryForgeSidebarItem")
        cell.setAccessibilityLabel(forgeItem?.accessibilityLabel)
        var badge = cell.subviews.first {
            $0.identifier == forgeAttentionBadgeIdentifier
        } as? NSTextField
        if badge == nil {
            let field = NSTextField(labelWithString: "")
            field.identifier = forgeAttentionBadgeIdentifier
            field.alignment = .center
            field.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
            field.textColor = .white
            field.backgroundColor = .systemRed
            field.drawsBackground = true
            field.isBezeled = false
            field.wantsLayer = true
            field.layer?.cornerRadius = 7
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            NSLayoutConstraint.activate([
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -5),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                field.heightAnchor.constraint(equalToConstant: 15),
                field.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
            ])
            badge = field
        }
        guard forgeItem?.destination == .surface(.attention) else {
            badge?.isHidden = true
            return
        }
        let presentation = RepositoryAttentionUnseenPresenter.present(count: unseenAttentionCount)
        badge?.stringValue = presentation.sidebarBadgeText ?? ""
        badge?.isHidden = presentation.sidebarBadgeText == nil
        badge?.setAccessibilityLabel(presentation.sidebarAccessibilityLabel)
    }

    private func makeBranchesHeader(for outlineView: NSOutlineView) -> NSTableCellView {
        let header = NSTableCellView(frame: NSRect(x: 0, y: 0, width: outlineView.bounds.width, height: 22))
        header.identifier = branchesHeaderCellIdentifier
        let label = NSTextField(labelWithString: NSLocalizedString("BRANCHES", comment: "Sidebar branches heading"))
        label.font = NSFont.preferredFont(forTextStyle: .subheadline, options: [:])
        label.translatesAutoresizingMaskIntoConstraints = false
        header.textField = label
        header.addSubview(label)

        let image = NSImage(systemSymbolName: "textformat", accessibilityDescription: NSLocalizedString("Change branch sorting", comment: "Sidebar branch-sort control"))
        var buttonImage = NSImage()
        if let image {
            buttonImage = image
        }
        let button = NSButton(image: buttonImage, target: self, action: #selector(toggleBranchSort(_:)))
        button.identifier = NSUserInterfaceItemIdentifier("BranchSortToggle")
        button.isBordered = false
        button.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(button)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 4),
            label.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            button.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -4),
            button.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
        return header
    }

    private func configureBranchesHeader(_ header: NSTableCellView) {
        let sortButton = header.subviews.compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == "BranchSortToggle"
        }
        let recent = branchPresentation?.usesRecentSorting == true
        if #available(macOS 11.0, *) {
            sortButton?.image = NSImage(
                systemSymbolName: recent ? "clock" : "textformat",
                accessibilityDescription: NSLocalizedString("Change branch sorting", comment: "Sidebar branch-sort control")
            )
        }
        sortButton?.toolTip = recent
            ? NSLocalizedString("Branches sorted by most recent commit. Click for alphabetical.", comment: "Sidebar branch-sort control")
            : NSLocalizedString("Branches sorted alphabetically. Click for most recent commit.", comment: "Sidebar branch-sort control")
    }

    @objc internal dynamic func toggleBranchSort(_ sender: Any?) {
        guard !hasClosed else { return }
        branchPresentation?.toggleSorting()
        Self.logger.info("Toggled branch sidebar sort mode")
        NotificationCenter.default.post(name: .branchSidebarSettingsDidChange, object: nil)
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let row = sourceView?.row(forItem: item) ?? -1
        return sourceView?.rowView(atRow: row, makeIfNecessary: false) ?? NSTableRowView()
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard !hasClosed else { return false }
        if let forgeItem = item as? RepositoryForgeSourceViewItem {
            return forgeItem.destination != nil
        }
        return !((item as? PBSourceViewItem)?.isGroupItem ?? false)
    }

    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool {
        !((item as? PBSourceViewItem)?.isUncollapsible ?? false)
    }

    @objc(expandCollapseItem:)
    internal dynamic func expandCollapseItem(_ notification: Notification) {
        guard !hasClosed else { return }
        guard let child = notification.userInfo?["NSObject"] as? PBSourceViewItem else { return }
        child.isExpanded = notification.name == NSOutlineView.itemWillExpandNotification
    }
}

public extension PBGitSidebarController {
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil {
            return mutableItems[index]
        }
        return visibleChildren(for: item as! PBSourceViewItem)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? PBSourceViewItem else { return false }
        return !visibleChildren(for: item).isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? PBSourceViewItem else { return mutableItems.count }
        return visibleChildren(for: item).count
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        objectValueFor tableColumn: NSTableColumn?,
        byItem item: Any?
    ) -> Any? {
        (item as? PBSourceViewItem)?.title
    }

    @objc(visibleChildrenForItem:)
    dynamic func visibleChildren(for item: PBSourceViewItem) -> [PBSourceViewItem] {
        let children = item.sortedChildren
        if item === branches {
            return branchPresentation?.sortedBranchItems(children) ?? children
        }
        if item === forgeGroup {
            return forgeRepositoryItems
        }
        if forgeRepositoryItems.contains(where: { $0 === item }) {
            let order: [ForgeCollaborationSurface] = [.pullRequests, .issues, .attention]
            return order.compactMap { forgeSurfaceItems[$0] }.filter { $0.parent === item }
        }
        return children
    }
}

extension PBGitSidebarController {
    private func beginSelectionControlsRefresh() {
        selectionControlsRefresh.begin()
    }

    private func finishSelectionControlsRefresh() {
        if selectionControlsRefresh.finish() {
            refreshSelectionControls()
        }
    }

    /// Restoring a row updates its controls even when navigation is suppressed
    /// or AppKit emits no selection notification.
    private func refreshSelectionControls() {
        guard !hasClosed else { return }
        updateActionMenu()
        updateRemoteControls()
    }

    @objc dynamic func updateActionMenu() {
        guard !hasClosed else { return }
        let item = selectedItem()
        actionButton?.isEnabled = item?.ref() != nil || item is PBSourceViewGitSubmoduleItem || item is PBSourceViewGitWorktreeItem || (item != nil && item === worktreesGroup)
    }

    @objc(addMenuItemsForRef:toMenu:)
    dynamic func addMenuItems(for ref: PBGitRef?, to menu: NSMenu) {
        guard !hasClosed else { return }
        defer { rememberMenu(menu) }
        guard let ref, let items = sidebarHistoryMenuBuilder?.menuItems(for: ref) else { return }
        for item in items {
            menu.addItem(item)
        }
    }

    @objc(addMenuItemsForSubmodule:toMenu:)
    dynamic func addMenuItems(for submodule: PBSourceViewGitSubmoduleItem?, to menu: NSMenu) {
        guard !hasClosed else { return }
        defer { rememberMenu(menu) }
        guard let submodule else { return }
        let item = menu.addItem(
            withTitle: NSLocalizedString("Open Submodule", comment: "Open Submodule menu item"),
            action: #selector(openSubmodule(from:)),
            keyEquivalent: ""
        )
        item.target = self
        item.representedObject = submodule.path
    }

    @objc dynamic func actionIconItem() -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let image = NSImage(named: NSImage.actionTemplateName)
        image?.size = NSSize(width: 12, height: 12)
        item.image = image
        return item
    }

    private func addWorktreeMenuItems(for viewItem: PBSourceViewItem?, to menu: NSMenu) -> Bool {
        guard !hasClosed else { return false }
        guard let builder = sidebarHistoryMenuBuilder else { return false }
        let items: [NSMenuItem]
        if let worktree = viewItem as? PBSourceViewGitWorktreeItem {
            if let ref = worktree.ref(), ref.isBranch {
                items = builder.menuItems(for: ref, selectedWorktree: worktree.worktree)
            } else {
                items = builder.menuItems(forWorktree: worktree.worktree)
            }
        } else if let worktreesGroup, viewItem === worktreesGroup {
            items = builder.menuItemsForWorktreeGroup()
        } else {
            return false
        }
        items.forEach { menu.addItem($0) }
        return true
    }

    @objc(menuForRow:)
    public dynamic func menu(forRow row: Int) -> NSMenu {
        guard !hasClosed else { return NSMenu() }
        let menu = NSMenu()
        defer { rememberMenu(menu) }
        menu.autoenablesItems = false
        guard let viewItem = sourceView?.item(atRow: row) as? PBSourceViewItem else { return menu }
        if addWorktreeMenuItems(for: viewItem, to: menu) {
            return menu
        }
        addMenuItems(for: viewItem.ref(), to: menu)
        addMenuItems(for: viewItem as? PBSourceViewGitSubmoduleItem, to: menu)
        return menu
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        guard !hasClosed else { revokeMenu(menu); return }
        defer { rememberMenu(menu) }
        menu.removeAllItems()
        if menu === actionButton?.menu {
            menu.addItem(actionIconItem())
        }
        let item = selectedItem()
        if addWorktreeMenuItems(for: item, to: menu) {
            return
        }
        addMenuItems(for: item?.ref(), to: menu)
        addMenuItems(for: item as? PBSourceViewGitSubmoduleItem, to: menu)
    }
}

extension PBGitSidebarController {
    @objc dynamic func updateRemoteControls() {
        guard !hasClosed else { return }
        var hasRemote = false
        if let ref = selectedItem()?.ref() {
            let tracking: PBGitRef?
            if ref.isBranch, let repository {
                tracking = try? repository.remoteRef(forBranch: ref)
            } else {
                tracking = nil
            }
            hasRemote = ref.isRemote || tracking?.remoteName != nil
        }
        remoteControls?.setEnabled(hasRemote, forSegment: RemoteSegment.fetch.rawValue)
        remoteControls?.setEnabled(hasRemote, forSegment: RemoteSegment.pull.rawValue)
        remoteControls?.setEnabled(hasRemote, forSegment: RemoteSegment.push.rawValue)
    }

    @IBAction open dynamic func fetchPullPushAction(_ sender: Any?) {
        guard !hasClosed else { return }
        let selectedSegment = (sender as? NSSegmentedControl)?.selectedSegment ?? RemoteSegment.add.rawValue
        if selectedSegment == RemoteSegment.add.rawValue {
            tryToPerform(NSSelectorFromString("addRemote:"), with: self)
            return
        }

        guard let item = selectedItem() else { return }
        var ref = item.revSpecifier?.ref()
        if ref == nil, item.parent === remotes {
            ref = PBGitRef(string: kGitXRemoteRefPrefix + item.title)
        }
        guard let ref, ref.isRemote || ref.isBranch, let repository,
              let remoteRef = try? repository.remoteRef(forBranch: ref) else { return }

        switch selectedSegment {
        case RemoteSegment.fetch.rawValue:
            windowController?.performFetch(for: ref)
        case RemoteSegment.pull.rawValue:
            windowController?.performPull(forBranch: ref, remote: remoteRef, rebase: false)
        case RemoteSegment.push.rawValue where ref.isRemote:
            windowController?.performPush(forBranch: nil, toRemote: remoteRef)
        case RemoteSegment.push.rawValue where ref.isBranch:
            windowController?.performPush(forBranch: ref, toRemote: remoteRef)
        default:
            break
        }
    }
}
