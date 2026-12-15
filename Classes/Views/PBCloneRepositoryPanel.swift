import AppKit
import OSLog // swiftlint:disable:this unused_import -- Logger requires OSLog.

/// The Clone Git Repository panel: an address or folder to clone, the folder
/// to clone into, and whether the clone is bare. Right after launch Git
/// discovery may still be running; a clone then waits for it rather than
/// failing for want of a Git.
@objc(PBCloneRepositoryPanel)
final class PBCloneRepositoryPanel: NSWindowController, NSWindowDelegate {
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "Clone")

    @IBOutlet weak var repositoryURL: NSTextField?
    @IBOutlet weak var destinationPath: NSTextField?
    @IBOutlet weak var errorMessage: NSTextField?
    @IBOutlet weak var repositoryAccessoryView: NSView?
    @IBOutlet weak var cloneButton: NSButton?

    /// Bound to "Create bare repository".
    @objc dynamic var isBare = false

    /// The Git discovery a clone waits for: the app's own unless a test
    /// replaces it.
    @objc var gitDiscovery: GitBinaryDiscovery {
        get { assignedDiscovery ?? .shared }
        set { assignedDiscovery = newValue }
    }

    private var assignedDiscovery: GitBinaryDiscovery?
    private let browseRepositoryPanel = PBCloneRepositoryPanel.folderBrowser(
        title: NSLocalizedString(
            "Browse for git repository",
            comment: "Title for the file selector sheet for the source on the local file system to clone _from_"
        ),
        message: NSLocalizedString(
            "Select a folder with a git repository",
            comment: "Message on the file selector sheet to clone a repository from the local file system"
        ),
        prompt: NSLocalizedString("Select", comment: "Select (directory on local file system to clone a new repository from)"),
        canCreateDirectories: false
    )
    private let browseDestinationPanel = PBCloneRepositoryPanel.folderBrowser(
        title: NSLocalizedString("Browse clone destination", comment: "Title for the file selector sheet for the destination of a clone operation"),
        message: NSLocalizedString(
            "Select a folder to clone the git repository into",
            comment: "Message on the file selector sheet for the destination of a clone operation"
        ),
        prompt: NSLocalizedString("Select", comment: "Select (destination to clone a new repository to)"),
        canCreateDirectories: true
    )
    /// The clone waiting for Git discovery, if any. Closing the panel drops
    /// it, so a clone cancelled while it waited never starts.
    private var waitingClone: UUID?

    @objc static func panel() -> PBCloneRepositoryPanel {
        PBCloneRepositoryPanel(windowNibName: "PBCloneRepositoryPanel")
    }

    /// Shows the panel filled in and starts the clone; does nothing without a
    /// repository or a destination.
    @objc(beginCloneRepository:toURL:isBare:)
    static func beginCloneRepository(_ repository: String?, to targetURL: URL?, isBare bare: Bool) {
        beginCloneRepository(repository, to: targetURL, isBare: bare, gitDiscovery: .shared)
    }

    /// As above, waiting for `gitDiscovery` rather than the app's own.
    @objc(beginCloneRepository:toURL:isBare:gitDiscovery:)
    static func beginCloneRepository(_ repository: String?, to targetURL: URL?, isBare bare: Bool, gitDiscovery: GitBinaryDiscovery) {
        let input = ClonePanelInput(source: repository ?? "", destination: targetURL?.path ?? "")
        if let problem = input.problem {
            logger.notice("Scripted clone not started: \(problem, privacy: .public)")
            return
        }
        logger.notice("Scripted clone starts bare=\(bare, privacy: .public)")
        let clonePanel = panel()
        clonePanel.gitDiscovery = gitDiscovery
        clonePanel.showWindow(nil)
        clonePanel.repositoryURL?.stringValue = input.source
        clonePanel.destinationPath?.stringValue = input.destination
        clonePanel.isBare = bare
        clonePanel.clone(nil)
    }

    override func windowDidLoad() {
        super.windowDidLoad()
        window?.delegate = self
        errorMessage?.stringValue = ""
        if let recent = PBGitDefaults.recentCloneDestination() {
            destinationPath?.stringValue = recent
        }
        browseRepositoryPanel.accessoryView = repositoryAccessoryView
    }

    @objc(showErrorSheet:)
    func showErrorSheet(_ error: Error) {
        guard let window else {
            Self.logger.error("Clone panel has no window to report an error on")
            return
        }
        NSAlert(error: error).beginSheetModal(for: window) { _ in
            self.close()
        }
    }

    // MARK: Actions

    @IBAction func closeCloneRepositoryPanel(_ sender: Any?) {
        close()
    }

    @IBAction func clone(_ sender: Any?) {
        if waitingClone != nil {
            Self.logger.notice("A clone already waits for Git discovery; ignoring another request")
            return
        }
        errorMessage?.stringValue = ""
        let input = ClonePanelInput(source: repositoryURL?.stringValue ?? "", destination: destinationPath?.stringValue ?? "")
        if let problem = input.problem {
            Self.logger.notice("Clone not started: \(problem, privacy: .public)")
            errorMessage?.stringValue = problem
            return
        }

        let bare = isBare
        let discovery = gitDiscovery
        if discovery.path == nil {
            Self.logger.notice("Waiting for Git discovery before cloning into \(input.destination, privacy: .private(mask: .hash))")
        }
        let request = UUID()
        updateWaitingClone(request)
        // Right after launch, Git discovery may still be running; the clone
        // waits for it rather than failing for want of a Git. The callback
        // keeps the panel alive, since nothing else owns a scripted clone's
        // panel, and starts the clone only if it still waits.
        RepositoryCloneOperation.resolveGit(discovery: discovery) { gitPath, error in
            guard self.waitingClone == request else {
                Self.logger.notice(
                    "Dropping the clone into \(input.destination, privacy: .private(mask: .hash)): the panel closed while it waited for Git discovery"
                )
                return
            }
            self.updateWaitingClone(nil)
            guard let gitPath else {
                Self.logger.error("No Git to clone with: domain=\(error?.domain ?? "none", privacy: .public) code=\(error?.code ?? 0, privacy: .public)")
                let reason = error ?? NSError(domain: "PBGitBinaryErrorDomain", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: NSLocalizedString("No usable Git executable was found.", comment: "Clone failure when Git discovery found no Git"),
                ])
                self.showErrorSheet(reason)
                return
            }
            self.clone(input, bare: bare, gitPath: gitPath)
        }
    }

    @IBAction func browseRepository(_ sender: Any?) {
        browse(with: browseRepositoryPanel, into: repositoryURL)
    }

    @IBAction func showHideHiddenFiles(_ sender: Any?) {
        let shows = (sender as? NSButton)?.state == .on
        Self.logger.notice("The repository browser \(shows ? "shows" : "hides", privacy: .public) hidden files")
        browseRepositoryPanel.showsHiddenFiles = shows
    }

    @IBAction func browseDestination(_ sender: Any?) {
        browse(with: browseDestinationPanel, into: destinationPath)
    }

    // MARK: Window delegate

    func windowWillClose(_: Notification) {
        guard waitingClone != nil else { return }
        Self.logger.notice("The panel closed while its clone waited for Git discovery; the clone won't start")
        updateWaitingClone(nil)
    }

    // MARK: Cloning

    /// Records the clone waiting for Git discovery. Clone stays off while one
    /// waits, so a second click cannot queue another into the same folder.
    private func updateWaitingClone(_ request: UUID?) {
        waitingClone = request
        cloneButton?.isEnabled = request == nil
    }

    private func clone(_ input: ClonePanelInput, bare: Bool, gitPath: String) {
        // The selected Git clones, so any address and repository format it
        // supports works here, with its credential helpers and SSH settings.
        let operation = RepositoryCloneOperation(source: input.source, destinationPath: input.destination, bare: bare, gitPath: gitPath)
        let documentURL = operation.destinationURL
        Self.logger.notice(
            "Cloning into \(documentURL.path, privacy: .private(mask: .hash)) with \(gitPath, privacy: .public) bare=\(bare, privacy: .public)"
        )
        let title = NSLocalizedString("Cloning Repository", comment: "Title of clone dialogue while clone is running")
        // An address can carry a user name and password; the window never shows them.
        let description = String(
            format: NSLocalizedString("Cloning repository at: %@", comment: "Message in clone dialogue while clone is running."),
            PBTaskDiagnostics.redacted(input.source)
        )

        let sheet = PBRemoteProgressSheet(title: title, description: description)
        sheet.begin(
            execution: { [weak sheet] in
                do {
                    try operation.run(reportingProgress: { text, fraction in
                        // swift6-safety-justification: the clone operation delivers progress on the main queue.
                        MainActor.assumeIsolated { sheet?.updateProgress(fraction: fraction, text: text) }
                    })
                    return nil
                } catch {
                    return error as NSError
                }
            },
            completion: { error in
                if let error {
                    self.cloneFailed(into: documentURL, error: error as NSError)
                    return
                }
                self.open(documentURL)
            }
        )
    }

    private func cloneFailed(into documentURL: URL, error: NSError) {
        // Git's explanation can repeat the address, so the log keeps only the error's identity.
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        let identity = underlying ?? error
        let status = underlying?.userInfo[PBTaskTerminationStatusKey].map { "\($0)" } ?? "none"
        Self.logger.error(
            "Clone into \(documentURL.path, privacy: .private(mask: .hash)) failed: domain=\(identity.domain, privacy: .public) code=\(identity.code, privacy: .public) status=\(status, privacy: .public)"
        )
        close()
        showErrorSheet(error)
    }

    private func open(_ documentURL: URL) {
        NSDocumentController.shared.openDocument(withContentsOf: documentURL, display: true) { document, _, error in
            if document == nil, let error {
                Self.logger.error(
                    "Cloned \(documentURL.path, privacy: .private(mask: .hash)), but it could not be opened: \(error.localizedDescription, privacy: .private)"
                )
                self.showErrorSheet(error)
                return
            }
            self.close()
            let containingPath = (documentURL.path as NSString).deletingLastPathComponent
            PBGitDefaults.setRecentCloneDestination(containingPath)
            self.destinationPath?.stringValue = containingPath
            self.repositoryURL?.stringValue = ""
        }
    }

    // MARK: Browsing

    private func browse(with browser: NSOpenPanel, into field: NSTextField?) {
        guard let window else { return }
        browser.beginSheetModal(for: window) { response in
            guard response == .OK, let url = browser.urls.last else { return }
            field?.stringValue = url.path
        }
    }

    private static func folderBrowser(title: String, message: String, prompt: String, canCreateDirectories: Bool) -> NSOpenPanel {
        let browser = NSOpenPanel()
        browser.title = title
        browser.message = message
        browser.prompt = prompt
        browser.canChooseFiles = false
        browser.canChooseDirectories = true
        browser.allowsMultipleSelection = false
        browser.canCreateDirectories = canCreateDirectories
        return browser
    }
}
