import AppKit
import Foundation
import OSLog // swiftlint:disable:this unused_import -- Logger requires OSLog.
import Synchronization

/// Whether the Git selected in Settings can operate on a repository.
///
/// ObjectiveGit opens a repository without asking the selected Git, so a
/// repository format extension that libgit2 understands and the selected Git
/// does not (reftable before Git 2.45, for one) would open and then fail at
/// every Git command. Extensions exist only in repositories whose
/// `core.repositoryformatversion` is 1 or later, so only those are probed.
///
/// PBGitRepositoryDocument.m asks this type when a repository opens and tells
/// it when one closes; Git discovery asks it before switching to another Git.
@objc(PBRepositoryGitCompatibility)
final nonisolated class RepositoryGitCompatibility: NSObject {
    /// Runs the Git at `gitPath` in `gitDirectory`, returning nil when it can
    /// operate on the repository, or else what it reported.
    typealias Probe = @Sendable (_ gitPath: String, _ gitDirectory: URL) -> String?

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "RepositoryGitCompatibility")
    /// Open repositories that use format extensions, by git directory path,
    /// counted in case two documents share one.
    private static let openRepositories = Mutex<[String: Int]>([:])

    // MARK: Probing

    static func probe(gitPath: String, gitDirectory: URL) -> String? {
        probe(gitPath: gitPath, gitDirectory: gitDirectory, environment: [:])
    }

    /// `environment` adds to the inherited one, as a test would.
    static func probe(gitPath: String, gitDirectory: URL, environment: [String: String]) -> String? {
        // Repository setup reads the format extensions, so any command that
        // needs a repository fails in one that this Git does not understand.
        // Name the repository as GitX's own commands do
        // (PBGitRepository_PBGitBinarySupport.m): left to find it, Git refuses
        // a bare repository under safe.bareRepository=explicit and follows an
        // inherited GIT_DIR.
        let task = PBTask(launchPath: gitPath, arguments: ["--git-dir=" + gitDirectory.path, "rev-parse", "--git-dir"], inDirectory: gitDirectory.path)
        task.separatesStandardError = true
        task.timeout = 10
        task.additionalEnvironment = environment.merging(["GIT_OPTIONAL_LOCKS": "0"]) { _, ours in ours }
        do {
            try task.launch()
            return nil
        } catch {
            let message = String(decoding: task.standardErrorData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? error.localizedDescription : message
        }
    }

    /// The probe a switch of Git runs for each open repository. A repository
    /// deleted while open leaves nothing for any Git to operate on, so it
    /// stops holding back a switch. Only a confirmed absence counts: a
    /// repository that is out of reach for now, as when a folder above it
    /// loses its permissions, is probed and so still holds the switch back.
    static func switchProbe(gitPath: String, gitDirectory: URL) -> String? {
        var status = stat()
        if stat(gitDirectory.path, &status) != 0 {
            let code = errno
            if code == ENOENT || code == ENOTDIR {
                logger.notice("Skipping the compatibility probe of a git directory that no longer exists")
                return nil
            }
            logger.notice("Probing a git directory that cannot be examined errno=\(code, privacy: .public)")
        }
        return probe(gitPath: gitPath, gitDirectory: gitDirectory)
    }

    /// Whether the repository's format version allows extensions.
    static func usesFormatExtensions(_ repository: GTRepository) -> Bool {
        guard let configuration = try? repository.configuration() else {
            logger.notice("Repository configuration unavailable; skipping the Git compatibility check")
            return false
        }
        return configuration.int32(forKey: "core.repositoryformatversion") >= 1
    }

    private static func key(_ gitDirectory: URL) -> String {
        gitDirectory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: Opening and closing

    /// The error that refuses opening `repository`, or nil when the selected
    /// Git can operate on it. A repository that passes is remembered until
    /// `repositoryDidClose(_:)`, so a later switch of Git can be checked too.
    @objc(openErrorForRepository:url:)
    static func openError(for repository: PBGitRepository, url: URL) -> NSError? {
        openError(for: repository, url: url, selection: GitBinaryDiscovery.shared.currentSelection, probe: probe)
    }

    static func openError(for repository: PBGitRepository, url: URL, selection: GitBinarySelection?, probe: Probe) -> NSError? {
        guard let gitRepository = repository.gtRepo, let gitDirectory = repository.gitURL(),
              usesFormatExtensions(gitRepository)
        else { return nil }
        // Opening already refuses a missing Git before it gets here.
        guard let selection else { return nil }
        if let problem = probe(selection.path, gitDirectory) {
            logger.error(
                "Selected Git cannot operate on the repository version=\(selection.version, privacy: .public) problem=\(problem, privacy: .public)"
            )
            return openError(url: url, selection: selection, problem: problem)
        }
        let count = openRepositories.withLock { open in
            open[key(gitDirectory), default: 0] += 1
            return open.count
        }
        logger.info("Selected Git can operate on a repository that uses format extensions; tracking \(count, privacy: .public)")
        return nil
    }

    @objc(repositoryDidClose:)
    static func repositoryDidClose(_ repository: PBGitRepository?) {
        guard let gitDirectory = repository?.gitURL() else { return }
        let removed = openRepositories.withLock { open -> Bool in
            let path = key(gitDirectory)
            guard let count = open[path] else { return false }
            open[path] = count > 1 ? count - 1 : nil
            return true
        }
        if removed {
            logger.info("Stopped tracking a closed repository that uses format extensions")
        }
    }

    /// The git directories of open repositories that use format extensions.
    static var trackedGitDirectories: [URL] {
        openRepositories.withLock { $0.keys.sorted().map { URL(fileURLWithPath: $0, isDirectory: true) } }
    }

    // MARK: Switching Git

    /// Why `selection` cannot replace the current Git, or nil when it can
    /// operate on every open repository that uses format extensions.
    static func switchProblem(for selection: GitBinarySelection, gitDirectories: [URL], probe: Probe) -> String? {
        for gitDirectory in gitDirectories {
            guard let problem = probe(selection.path, gitDirectory) else { continue }
            logger.error(
                "Refusing a Git that cannot operate on an open repository version=\(selection.version, privacy: .public) problem=\(problem, privacy: .public)"
            )
            return String(
                format: NSLocalizedString(
                    "Git %@ can’t operate on the open repository “%@”: %@",
                    comment: "Why a Git chosen in Settings was refused"
                ),
                selection.version, displayName(for: gitDirectory), problem
            )
        }
        return nil
    }

    /// The working tree's folder name, or the git directory's for a bare repository.
    static func displayName(for gitDirectory: URL) -> String {
        let directory = gitDirectory.standardizedFileURL
        return directory.lastPathComponent == ".git" ? directory.deletingLastPathComponent().lastPathComponent : directory.lastPathComponent
    }

    // MARK: Presentation

    static let recoveryOptions = [
        NSLocalizedString("Open Settings…", comment: "Recovery option when the selected Git cannot operate on a repository"),
        NSLocalizedString("Cancel", comment: ""),
    ]

    static func openError(url: URL, selection: GitBinarySelection, problem: String) -> NSError {
        let name = url.lastPathComponent
        let suggestion = String(
            format: NSLocalizedString(
                "“%@” uses a repository format that Git %@ (%@) can’t operate on. Choose a newer Git in Settings, then open the repository again.\n\nGit reported: %@",
                comment: "Recovery suggestion when the selected Git cannot operate on a repository"
            ),
            name, selection.version, selection.path, problem
        )
        return NSError.pb_error(
            withDescription: String(
                format: NSLocalizedString(
                    "Half Dark can’t use the selected Git with “%@”",
                    comment: "Error when the selected Git cannot operate on a repository"
                ),
                name
            ),
            failureReason: String(
                format: NSLocalizedString(
                    "Git %@ at %@ can’t operate on %@: %@",
                    comment: "Failure reason when the selected Git cannot operate on a repository"
                ),
                selection.version, selection.path, url.path, problem
            ),
            underlyingError: nil,
            userInfo: [
                NSLocalizedRecoverySuggestionErrorKey: suggestion,
                NSLocalizedRecoveryOptionsErrorKey: recoveryOptions,
                NSRecoveryAttempterErrorKey: RepositoryGitCompatibilityRecoveryAttempter(),
            ]
        ) as NSError
    }
}

/// Opens Settings, where the Git executable is chosen. The repository stays
/// closed; the user opens it again once a newer Git is selected.
final nonisolated class RepositoryGitCompatibilityRecoveryAttempter: NSObject {
    static let openSettingsOption = 0
    private let openSettings: @MainActor @Sendable () -> Void

    init(openSettings: @escaping @MainActor @Sendable () -> Void = {
        // ApplicationController.m owns this action; it is not visible to Swift.
        NSApp.sendAction(NSSelectorFromString("openPreferencesWindow:"), to: nil, from: nil)
    }) {
        self.openSettings = openSettings
        super.init()
    }

    override func attemptRecovery(fromError _: Error, optionIndex recoveryOptionIndex: Int) -> Bool {
        guard recoveryOptionIndex == Self.openSettingsOption else { return false }
        NSLog("[RepositoryGitCompatibility] Opening Settings to choose another Git")
        let openSettings = openSettings
        // swift6-safety-justification: AppKit asks an error's recovery attempter from presentError on the main thread.
        MainActor.assumeIsolated { openSettings() }
        return false
    }
}
