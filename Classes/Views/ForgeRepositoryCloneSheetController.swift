import AppKit
import ForgeKit
import OSLog // swiftlint:disable:this unused_import

@MainActor
final class ForgeRepositoryCloneApplicationController {
    #if GITX_APP_TARGET
        static let shared = ForgeRepositoryCloneApplicationController()
    #endif

    private var catalogTask: Task<Void, Never>?
    private var sheetController: ForgeRepositoryCloneSheetController?
    private var activeCloneKeys: Set<RepositoryForgeCloneWriteKey> = []
    private let performClone: @Sendable (RepositoryForgeCloneExecutionPlan) throws -> RepositoryForgeCloneReceipt
    private let completeClone: @MainActor (Result<RepositoryForgeCloneReceipt, any Error>) -> Void
    private let logger = Logger(subsystem: "com.gitx.gitx", category: "ForgeClone")

    init(
        performClone: @escaping @Sendable (RepositoryForgeCloneExecutionPlan) throws -> RepositoryForgeCloneReceipt = {
            try RepositoryForgeCloneExecutor(runner: RepositoryForgeProcessGitRunner()).clone($0)
        },
        completeClone: @escaping @MainActor (Result<RepositoryForgeCloneReceipt, any Error>) -> Void = { result in
            switch result {
            case let .success(receipt):
                NSDocumentController.shared.openDocument(withContentsOf: receipt.destinationURL, display: true) { _, _, error in
                    if let error {
                        NSApp.presentError(error)
                    }
                }
            case let .failure(error):
                NSApp.presentError(error)
            }
        }
    ) {
        self.performClone = performClone
        self.completeClone = completeClone
    }

    func present(
        using service: any RepositoryForgeCloneCatalogServing,
        reportError: @escaping @MainActor (Error) -> Void = { NSApp.presentError($0) }
    ) {
        if let sheetController {
            switch sheetController.reuse {
            case .focus:
                // Replacing an open picker would leave its sheet attached with released targets.
                logger.notice("Focused the open clone picker instead of presenting another")
                sheetController.bringToFront()
                return
            case .replace:
                logger.notice("Replaced a clone picker whose window is no longer open")
                self.sheetController = nil
                sheetController.discard()
            }
        }
        catalogTask?.cancel()
        catalogTask = Task { [weak self] in
            do {
                let catalogs = try await service.cloneCatalogs()
                guard let self, !Task.isCancelled else { return }
                guard catalogs.contains(where: { !$0.repositories.isEmpty }) else {
                    throw RepositoryPullRequestServiceError.repositoryUnavailable
                }
                let controller = ForgeRepositoryCloneSheetController(catalogs: catalogs)
                controller.onClone = { [weak self] plan in try self?.clone(plan) }
                controller.onFinish = { [weak self, weak controller] in
                    if let self, sheetController === controller {
                        sheetController = nil
                    }
                }
                sheetController = controller
                if let parent = NSApp.keyWindow {
                    controller.beginSheet(for: parent)
                } else {
                    controller.showWindow(nil)
                    controller.window?.makeKeyAndOrderFront(nil)
                }
                NSApp.activate(ignoringOtherApps: true)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                reportError(error)
            }
        }
    }

    func clone(_ plan: RepositoryForgeCloneExecutionPlan) throws(RepositoryForgeCloneError) {
        guard activeCloneKeys.isDisjoint(with: plan.writeKeys) else {
            logger.notice("Refused a clone write into a folder another clone is using")
            throw .destinationCloneInProgress
        }
        activeCloneKeys.formUnion(plan.writeKeys)
        logger.notice("Admitted clone write")
        DispatchQueue.global(qos: .userInitiated).async { [self, performClone] in
            let result = Result { try performClone(plan) }
            Task { @MainActor in
                activeCloneKeys.subtract(plan.writeKeys)
                logger.notice("Finished clone write")
                completeClone(result)
            }
        }
    }
}

#if GITX_APP_TARGET
    extension ApplicationController {
        @IBAction @objc(showForgeCloneRepositories:)
        func showForgeCloneRepositories(_: Any?) {
            ForgeRepositoryCloneApplicationController.shared.present(using: ApplicationComposition.shared.forgeCloneServices.service())
        }
    }
#endif

/// Owned/organization-only GitHub clone browser. The selected account and SSH
/// transport are always explicit; starred repositories never enter its model.
@MainActor
final class ForgeRepositoryCloneSheetController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var onClone: ((RepositoryForgeCloneExecutionPlan) throws -> Void)?
    var onFinish: (() -> Void)?
    var destinationProbe = RepositoryForgeCloneDestinationProbe.live

    private let catalogs: [RepositoryForgeCloneCatalog]
    private let accountPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let repositoryTable = NSTableView()
    private let catalogStatus = NSTextField(wrappingLabelWithString: "")
    private let sshButton = NSButton(checkboxWithTitle: "Use SSH", target: nil, action: nil)
    private let destinationField = NSTextField()
    private let destinationStatus = NSTextField(wrappingLabelWithString: "")
    private let cloneButton = NSButton(title: "Clone", target: nil, action: nil)
    private let logger = Logger(subsystem: "com.gitx.gitx", category: "ForgeClone")
    private var destinationCheck: Task<Void, Never>?
    private var folderConfirmation: NSAlert?
    private var destinationError: RepositoryForgeCloneError?
    private var parentCloseObserver: (any NSObjectProtocol)?
    private var finished = false

    init(catalogs: [RepositoryForgeCloneCatalog]) {
        self.catalogs = catalogs.filter { !$0.repositories.isEmpty || $0.completeness != .complete }
        let hasCatalogNotice = catalogs.contains { $0.completeness != .complete || $0.requiresCredentialVerification }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: hasCatalogNotice ? 520 : 488),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Clone GitHub Repository"
        super.init(window: panel)
        panel.delegate = self
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ForgeRepositoryCloneSheetController is built in code")
    }

    /// Whether reopening the picker can focus this one.
    var reuse: RepositoryForgeClonePickerReuse {
        func isOnScreen(_ window: NSWindow) -> Bool {
            window.isVisible || window.isMiniaturized
        }
        return RepositoryForgeClonePickerReuse.decision(
            isFinished: finished || window == nil,
            isOnScreen: window.map(isOnScreen) ?? false,
            sheetParentIsOnScreen: window?.sheetParent.map(isOnScreen)
        )
    }

    /// Brings the open picker, or the window it is attached to, to the front.
    func bringToFront() {
        guard !finished, let window else { return }
        let target = window.sheetParent ?? window
        if target.isMiniaturized {
            target.deminiaturize(nil)
        }
        target.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Closes a picker that can no longer be focused.
    func discard() {
        logger.notice("Discarded a clone picker that is no longer on screen")
        closeSheet()
    }

    func beginSheet(for parent: NSWindow) {
        guard let window else { return }
        // Closing the parent in code does not end its sheet, so the picker would stay open off screen.
        parentCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: parent, queue: nil
        ) { [weak self] _ in
            // swift6-safety-justification: AppKit closes windows and posts willClose only on the main thread, and a nil queue runs this block synchronously there.
            MainActor.assumeIsolated { self?.parentWillClose() }
        }
        parent.beginSheet(window) { [weak self] _ in self?.finishPresentation() }
        logger.notice("Presented owned/organization GitHub clone browser")
    }

    private func parentWillClose() {
        logger.notice("Closed the clone picker because its window closed")
        closeSheet()
    }

    func selectedSubmission(destinationDirectory: URL? = nil) throws -> (request: ForgeCloneRequest, path: RepositoryForgeClonePath) {
        let (catalog, entry) = try selectedRepository()
        let destination = if let destinationDirectory {
            try RepositoryForgeClonePath(directoryURL: destinationDirectory)
        } else {
            try RepositoryForgeClonePath(enteredDestination)
        }
        let request = try ForgeCloneRequest(
            accountID: catalog.accountID,
            repository: entry.repository,
            relationship: entry.relationship,
            transport: sshButton.state == .on ? .ssh : .https
        )
        return (request, destination)
    }

    private var selectedCatalog: RepositoryForgeCloneCatalog? {
        guard let id = accountPopup.selectedItem?.representedObject as? ForgeAccountID else { return nil }
        return catalogs.first { $0.accountID == id }
    }

    private var currentEntries: [RepositoryForgeCloneCatalog.Entry] {
        selectedCatalog?.repositories ?? []
    }

    private func selectedRepository() throws(RepositoryForgeCloneError) -> (RepositoryForgeCloneCatalog, RepositoryForgeCloneCatalog.Entry) {
        guard let catalog = selectedCatalog else { throw .accountRequired }
        guard !catalog.requiresCredentialVerification else { throw .credentialVerificationRequired }
        guard catalog.repositories.indices.contains(repositoryTable.selectedRow) else { throw .repositoryRequired }
        return (catalog, catalog.repositories[repositoryTable.selectedRow])
    }

    private var enteredDestination: String {
        destinationField.currentEditor()?.string ?? destinationField.stringValue
    }

    private func configure() { // swiftlint:disable:this function_body_length
        guard let contentView = window?.contentView else { return }

        let accountLabel = NSTextField(labelWithString: "Account:")
        for (catalog, title) in zip(catalogs, RepositoryForgeCloneCatalogPresenter.accountTitles(in: catalogs)) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = catalog.accountID
            accountPopup.menu?.addItem(item)
        }
        if let initialCatalog = RepositoryForgeCloneCatalogPresenter.initialCatalogIndex(in: catalogs) {
            let id = catalogs[initialCatalog].accountID
            accountPopup.select(accountPopup.itemArray.first { ($0.representedObject as? ForgeAccountID) == id })
        }
        catalogStatus.textColor = .secondaryLabelColor
        catalogStatus.setAccessibilityIdentifier("GitX.Clone.CatalogStatus")
        accountPopup.target = self
        accountPopup.action = #selector(accountChanged(_:))
        accountPopup.setAccessibilityIdentifier("GitX.Clone.Account")
        accountPopup.setAccessibilityLabel("GitHub Account")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("repository"))
        column.title = "Owned and Organization Repositories"
        repositoryTable.addTableColumn(column)
        repositoryTable.headerView = NSTableHeaderView()
        repositoryTable.dataSource = self
        repositoryTable.delegate = self
        repositoryTable.rowHeight = 24
        repositoryTable.allowsEmptySelection = false
        repositoryTable.setAccessibilityIdentifier("GitX.Clone.Repositories")
        repositoryTable.setAccessibilityLabel("Owned and organization repositories")
        let scrollView = NSScrollView()
        scrollView.documentView = repositoryTable
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder

        sshButton.state = .on
        sshButton.target = self
        sshButton.action = #selector(transportChanged(_:))
        sshButton.setAccessibilityIdentifier("GitX.Clone.UseSSH")
        sshButton.setAccessibilityLabel("Clone using SSH")

        let destinationLabel = NSTextField(labelWithString: "Clone into:")
        destinationField.delegate = self
        destinationField.placeholderString = "/path/to/folder or ~/folder"
        destinationField.setAccessibilityIdentifier("GitX.Clone.Destination")
        destinationField.setAccessibilityLabel("Clone destination folder")
        destinationStatus.textColor = .secondaryLabelColor
        destinationStatus.setAccessibilityIdentifier("GitX.Clone.DestinationStatus")
        let chooseButton = NSButton(title: "Choose…", target: self, action: #selector(chooseDestination(_:)))
        chooseButton.setAccessibilityIdentifier("GitX.Clone.ChooseDestination")

        cloneButton.target = self
        cloneButton.action = #selector(clone(_:))
        cloneButton.keyEquivalent = "\r"
        cloneButton.setAccessibilityIdentifier("GitX.Clone.Submit")
        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.setAccessibilityIdentifier("GitX.Clone.Cancel")

        let accountRow = NSStackView(views: [accountLabel, accountPopup, NSView(), sshButton])
        accountRow.orientation = .horizontal
        accountRow.spacing = 8
        let destinationRow = NSStackView(views: [destinationLabel, destinationField, chooseButton])
        destinationRow.orientation = .horizontal
        destinationRow.spacing = 8
        let buttons = NSStackView(views: [NSView(), cancelButton, cloneButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let stack = NSStackView(views: [accountRow, catalogStatus, scrollView, destinationRow, destinationStatus, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 16, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            accountRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            catalogStatus.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 300),
            destinationRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            destinationStatus.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            destinationField.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
        ])
        applyCatalogSelection()
    }

    func numberOfRows(in _: NSTableView) -> Int {
        currentEntries.count
    }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("ForgeCloneRepositoryCell")
        let field = (tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField)
            ?? NSTextField(labelWithString: "")
        field.identifier = identifier
        let entry = currentEntries[row]
        let path = (entry.repository.ownerPathComponents + [entry.repository.name]).joined(separator: "/")
        let relationship = entry.relationship == .owned ? "Owned" : "Organization"
        field.stringValue = "\(path)  —  \(relationship)"
        return field
    }

    func tableViewSelectionDidChange(_: Notification) {
        repositorySelectionChanged()
        updateEligibility()
    }

    func controlTextDidChange(_: Notification) {
        destinationChanged()
    }

    private func destinationChanged() {
        destinationError = nil
        invalidateSubmission()
        updateEligibility()
    }

    @objc private func accountChanged(_: Any?) {
        repositorySelectionChanged()
        applyCatalogSelection()
    }

    @objc private func transportChanged(_: Any?) {
        invalidateSubmission()
        updateEligibility()
    }

    private func applyCatalogSelection() {
        let message = selectedCatalog.flatMap {
            RepositoryForgeCloneCatalogPresenter.notice(for: $0, at: Date())
        }
        catalogStatus.stringValue = message ?? ""
        catalogStatus.isHidden = message == nil
        repositoryTable.reloadData()
        if !currentEntries.isEmpty {
            repositoryTable.selectRowIndexes([0], byExtendingSelection: false)
        }
        updateEligibility()
    }

    @objc private func chooseDestination(_: Any?) {
        guard !finished, let window, window.attachedSheet == nil else { return }
        invalidateSubmission()
        updateEligibility()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        window.makeFirstResponder(nil)
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, !finished, response == .OK, let url = panel.url else { return }
            destinationField.stringValue = url.path
            destinationChanged()
        }
    }

    @objc private func clone(_: Any?) {
        guard !finished, destinationCheck == nil, folderConfirmation == nil, window?.attachedSheet == nil else { return }
        do {
            let submission = try selectedSubmission()
            checkDestination({ [destinationProbe] in try await destinationProbe.inspect(submission.path) }) { controller, check in
                let choice = RepositoryForgeCloneChoice(request: submission.request, destination: check.destination)
                switch check.availability {
                case .existingDirectory:
                    controller.recheck(choice)
                case .missingFinalFolder:
                    controller.confirmFolderCreation(for: choice)
                }
            }
        } catch {
            reportRefusal(error)
        }
    }

    private func checkDestination<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value,
        onSuccess: @escaping (ForgeRepositoryCloneSheetController, Value) throws -> Void
    ) {
        destinationError = nil
        logger.info("Checking clone destination")
        destinationCheck = Task { [weak self] in
            do {
                let result = try await operation()
                guard !Task.isCancelled, let self else { return }
                destinationCheck = nil
                try onSuccess(self, result)
            } catch {
                guard !Task.isCancelled, let self else { return }
                destinationCheck = nil
                reportRefusal(error)
            }
        }
        updateEligibility()
    }

    private func recheck(_ choice: RepositoryForgeCloneChoice) {
        logger.info("Rechecking clone destination before handing off the write")
        checkDestination({ [destinationProbe] in try await destinationProbe.recheck(choice) }) { controller, plan in
            try controller.onClone?(plan)
            controller.closeSheet()
        }
    }

    private func confirmFolderCreation(for choice: RepositoryForgeCloneChoice) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Create Destination Folder?"
        alert.informativeText = choice.destinationDirectory.path
        alert.window.setAccessibilityIdentifier("GitX.Clone.CreateDestinationConfirmation")
        let create = alert.addButton(withTitle: "Create Folder and Clone")
        create.setAccessibilityIdentifier("GitX.Clone.ConfirmDestination")
        // NSAlert assigns Return to the first button and Esc to the Cancel button.
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("GitX.Clone.CancelCreateDestination")
        folderConfirmation = alert
        logger.notice("Requested consent to create the final clone destination folder")
        alert.beginSheetModal(for: window) { [weak self, weak alert] response in
            guard let self, let alert, folderConfirmation === alert else { return }
            folderConfirmation = nil
            if response == .alertFirstButtonReturn {
                logger.notice("Approved creation of the final clone destination folder")
                recheck(choice.approvingDestinationCreation())
            } else {
                logger.info("Declined creation of the clone destination folder")
                updateEligibility()
            }
        }
        updateEligibility()
    }

    private func reportRefusal(_ error: Error) {
        let reason = error as? RepositoryForgeCloneError
        logger.notice("Clone picker refused submission reason=\(reason?.rawValue ?? "invalidRequest", privacy: .public)")
        let destinationReason = reason?.concernsDestination == true ? reason : nil
        if let destinationReason {
            destinationError = destinationReason
        }
        updateEligibility()
        if let destinationReason {
            announce(destinationReason.localizedDescription)
        }
        NSSound.beep()
    }

    private func announce(_ message: String) {
        #if GITX_APP_TARGET
            AccessibilityAnnouncer.announce(message, from: destinationStatus)
        #endif
    }

    @objc private func cancel(_: Any?) {
        closeSheet()
    }

    func windowShouldClose(_: NSWindow) -> Bool {
        closeSheet()
        return false
    }

    func windowWillClose(_: Notification) {
        finishPresentation()
    }

    private var submissionPhase: RepositoryForgeCloneDestinationPresenter.Phase {
        if finished {
            .finished
        } else if destinationCheck != nil {
            .checking
        } else if folderConfirmation != nil {
            .confirming
        } else {
            .editing
        }
    }

    private func updateEligibility() {
        let presentation = RepositoryForgeCloneDestinationPresenter.presentation(
            path: enteredDestination,
            refusal: destinationError,
            phase: submissionPhase,
            hasSelectedRepository: (try? selectedRepository()) != nil
        )
        destinationStatus.stringValue = presentation.message
        destinationStatus.isHidden = presentation.message.isEmpty
        destinationField.setAccessibilityHelp(presentation.message.isEmpty ? nil : presentation.message)
        cloneButton.isEnabled = presentation.isCloneEnabled
    }

    private func repositorySelectionChanged() {
        if destinationError?.concernsRepositoryName == true {
            destinationError = nil
        }
        invalidateSubmission()
    }

    private func invalidateSubmission() {
        destinationCheck?.cancel()
        destinationCheck = nil
        if let confirmation = folderConfirmation {
            folderConfirmation = nil
            window?.endSheet(confirmation.window, returnCode: .abort)
        }
    }

    private func finishPresentation() {
        guard !finished else { return }
        finished = true
        if let parentCloseObserver {
            NotificationCenter.default.removeObserver(parentCloseObserver)
            self.parentCloseObserver = nil
        }
        invalidateSubmission()
        onFinish?()
    }

    private func closeSheet() {
        finishPresentation()
        guard let window else { return }
        window.sheetParent?.endSheet(window)
        window.orderOut(nil)
    }
}
