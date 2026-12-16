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
    /// A probe that may run for at most `timeout` seconds.
    typealias BudgetedProbe = @Sendable (_ gitPath: String, _ gitDirectory: URL, _ timeout: TimeInterval) -> SwitchProbeOutcome

    /// What one repository's probe found when a switch of Git was checked.
    enum SwitchProbeOutcome: Equatable, Sendable {
        case compatible
        /// The Git cannot operate on the repository, for this reason.
        case refused(String)
        /// The probe ran out of time, which says nothing about the repository.
        case timedOut

        /// The outcome of a probe that reports a problem or nil.
        init(problem: String?) {
            self = problem.map { .refused($0) } ?? .compatible
        }
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "RepositoryGitCompatibility")
    /// Open repositories that use format extensions, by git directory path,
    /// counted in case two documents share one. `generation` counts
    /// registrations, so a switch of Git can tell whether one happened after
    /// it looked. Lock order: this registry, then Git discovery's state.
    private struct Registry {
        var open: [String: Int] = [:]
        var generation: UInt64 = 0
    }

    private static let registry = Mutex(Registry())
    /// A stat of a git directory that has not returned, such as one on an unavailable filesystem. Every check of the
    /// directory waits for its result, each within its own budget, instead of starting a stat of its own.
    private final class PendingStat: Sendable {
        /// Left once the stat returns, which wakes every waiting check.
        let finished = DispatchGroup()
        /// 0 when the stat succeeded, or else its errno; nil until it returns.
        let code = Mutex<Int32?>(nil)
    }

    /// The stats in flight, by git directory.
    private static let outstandingStats = Mutex([String: PendingStat]())
    private static let statQueue = DispatchQueue(label: "com.gitx.compatibility-stat", qos: .utility, attributes: .concurrent)
    #if DEBUG
        /// Stands in for stat in compatibility checks, returning 0 or an errno. Tests make it block as on an
        /// unavailable filesystem.
        static let statForTesting = Mutex<(@Sendable (String) -> Int32)?>(nil)
        /// Called when a check starts waiting for a stat an earlier check started. Tests let the stat return
        /// there, once the check is known to wait for it.
        static let joinedOutstandingStatForTesting = Mutex<(@Sendable () -> Void)?>(nil)
    #endif
    /// The longest one repository's probe may run.
    static let probeTimeout: TimeInterval = 10
    /// Once one repository refuses a switch, the others are checked only to
    /// be named, and only while more than this is left, so that the refusal
    /// reaches Git discovery before validation's deadline.
    static let namingReserve: TimeInterval = 1
    /// How many times an open probes again because the selected Git changed
    /// while it was probing, before it gives up.
    static let openAttempts = 3

    // MARK: Probing

    static func probe(gitPath: String, gitDirectory: URL) -> String? {
        probe(gitPath: gitPath, gitDirectory: gitDirectory, environment: [:])
    }

    /// `environment` adds to the inherited one, as a test would.
    static func probe(gitPath: String, gitDirectory: URL, environment: [String: String], timeout: TimeInterval = probeTimeout) -> String? {
        switch outcome(gitPath: gitPath, gitDirectory: gitDirectory, environment: environment, timeout: timeout) {
        case .compatible:
            nil
        case let .refused(problem):
            problem
        case .timedOut:
            timeoutProblem(timeout)
        }
    }

    /// Why a probe that ran out of time after `timeout` seconds refused.
    private static func timeoutProblem(_ timeout: TimeInterval) -> String {
        String(
            format: NSLocalizedString(
                "Git did not answer within %ld seconds.",
                comment: "Why a repository could not be checked against the selected Git: the probe timed out"
            ),
            Int(timeout.rounded(.up))
        )
    }

    /// `probe(gitPath:gitDirectory:environment:timeout:)`, telling a probe
    /// that ran out of time from one that found a problem.
    private static func outcome(gitPath: String, gitDirectory: URL, environment: [String: String], timeout: TimeInterval) -> SwitchProbeOutcome {
        // Repository setup reads the format extensions, so any command that
        // needs a repository fails in one that this Git does not understand.
        // Name the repository as GitX's own commands do
        // (PBGitRepository_PBGitBinarySupport.m): left to find it, Git refuses
        // a bare repository under safe.bareRepository=explicit and follows an
        // inherited GIT_DIR.
        let task = PBTask(launchPath: gitPath, arguments: ["--git-dir=" + gitDirectory.path, "rev-parse", "--git-dir"], inDirectory: gitDirectory.path)
        task.separatesStandardError = true
        task.timeout = timeout
        task.additionalEnvironment = environment.merging(["GIT_OPTIONAL_LOCKS": "0"]) { _, ours in ours }
        do {
            try task.launch()
            return .compatible
        } catch let error as NSError where error.domain == PBTaskErrorDomain && error.code == Int(PBTaskErrorCode.timeoutError.rawValue) {
            logger.notice("A compatibility probe ran out of time timeout=\(timeout, privacy: .public)")
            return .timedOut
        } catch {
            let message = String(decoding: task.standardErrorData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .refused(message.isEmpty ? error.localizedDescription : message)
        }
    }

    /// The probe a switch of Git runs for each open repository. A repository
    /// deleted while open leaves nothing for any Git to operate on, so it
    /// stops holding back a switch. Only a confirmed absence counts: a
    /// repository that is out of reach for now, as when a folder above it
    /// loses its permissions, is probed and so still holds the switch back.
    static func switchProbe(gitPath: String, gitDirectory: URL) -> String? {
        switch switchProbe(gitPath: gitPath, gitDirectory: gitDirectory, timeout: probeTimeout) {
        case .compatible:
            nil
        case let .refused(problem):
            problem
        case .timedOut:
            timeoutProblem(probeTimeout)
        }
    }

    /// `switchProbe(gitPath:gitDirectory:)` within `timeout` seconds, which the stat of the git directory and
    /// the probe share.
    static func switchProbe(gitPath: String, gitDirectory: URL, timeout: TimeInterval) -> SwitchProbeOutcome {
        let started = DispatchTime.now()
        switch examine(gitDirectory, timeout: timeout) {
        case .missing:
            logger.notice("Skipping the compatibility probe of a git directory that no longer exists")
            return .compatible
        case let .unresponsive(reason):
            // Launching Git there would block as the stat does: the launch checks the directory and the child
            // changes into it before the probe's timeout starts. Running out of time says nothing about the
            // repository, so the switch is refused unless another repository refuses it first.
            logger.notice("Not probing a git directory that does not answer: \(reason, privacy: .public)")
            return .timedOut
        case let .failed(code):
            logger.notice("Probing a git directory that cannot be examined errno=\(code, privacy: .public)")
        case .present:
            break
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
        guard timeout - elapsed > 0 else {
            logger.notice("Examining a git directory took the whole compatibility probe budget")
            return .timedOut
        }
        return outcome(gitPath: gitPath, gitDirectory: gitDirectory, environment: [:], timeout: timeout - elapsed)
    }

    /// What stat says of a git directory.
    private enum Examination: Equatable {
        case present
        case missing
        /// Stat failed with this errno, as when a folder above the directory loses its permissions.
        case failed(Int32)
        /// Stat did not return in time, whether this check or an earlier one started it.
        case unresponsive(String)
    }

    /// Stats `gitDirectory` off the caller and waits at most `timeout` seconds. A stat that blocks, as on an
    /// unavailable filesystem, is left to return on its own. Until it does, another check of the same directory
    /// waits for that stat's result within its own `timeout` instead of starting another, so a newer check sees
    /// the directory answer as soon as it does.
    private static func examine(_ gitDirectory: URL, timeout: TimeInterval) -> Examination {
        let path = gitDirectory.path
        let (pending, isNew) = outstandingStats.withLock { stats -> (PendingStat, Bool) in
            if let pending = stats[path] {
                return (pending, false)
            }
            let pending = PendingStat()
            pending.finished.enter()
            stats[path] = pending
            return (pending, true)
        }
        if isNew {
            statQueue.async {
                let code = statResult(path)
                pending.code.withLock { $0 = code }
                _ = outstandingStats.withLock { $0.removeValue(forKey: path) }
                pending.finished.leave()
            }
        } else {
            logger.info("Waiting for a stat of a git directory that an earlier check started")
            #if DEBUG
                joinedOutstandingStatForTesting.withLock { $0 }?()
            #endif
        }
        guard pending.finished.wait(timeout: .now() + max(0, timeout)) == .success,
              let code = pending.code.withLock({ $0 })
        else {
            logger.error("A stat of a git directory did not return within \(timeout, privacy: .public) seconds")
            return .unresponsive(isNew ? "stat did not return in time" : "an earlier stat did not return in time")
        }
        switch code {
        case 0: return .present
        case ENOENT, ENOTDIR: return .missing
        default: return .failed(code)
        }
    }

    /// 0 when `path` can be stat'ed, or else the errno.
    private static func statResult(_ path: String) -> Int32 {
        #if DEBUG
            if let override = statForTesting.withLock({ $0 }) {
                return override(path)
            }
        #endif
        var status = stat()
        return stat(path, &status) == 0 ? 0 : errno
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
    static func openError(for repository: PBGitRepository, url: URL) -> NSError? { // swiftlint:disable:this unused_declaration
        openError(for: repository, url: url, selection: { GitBinaryDiscovery.shared.currentSelection }, probe: probe)
    }

    static func openError(for repository: PBGitRepository, url: URL, selection: GitBinarySelection?, probe: Probe) -> NSError? {
        openError(for: repository, url: url, selection: { selection }, probe: probe)
    }

    /// `currentSelection` reads the selected Git. The probe runs outside the
    /// registry's lock; the repository is then registered only if the
    /// selection is still the one probed, read with the lock held, so that a
    /// switch either sees this repository or is seen by it.
    static func openError(for repository: PBGitRepository, url: URL, selection currentSelection: () -> GitBinarySelection?,
                          probe: Probe) -> NSError?
    {
        guard let gitRepository = repository.gtRepo, let gitDirectory = repository.gitURL(),
              usesFormatExtensions(gitRepository)
        else { return nil }
        for attempt in 1 ... openAttempts {
            // Opening already refuses a missing Git before it gets here.
            guard let selection = currentSelection() else { return nil }
            if let problem = probe(selection.path, gitDirectory) {
                // A switch may have replaced the Git while it was probed:
                // refuse only for the Git still selected. Read with the
                // registry locked, as a registration reads it.
                guard registry.withLock({ _ in currentSelection() == selection }) else {
                    logger.notice("The selected Git changed while its probe failed; probing again attempt=\(attempt, privacy: .public)")
                    continue
                }
                logger.error(
                    "Selected Git cannot operate on the repository version=\(selection.version, privacy: .public) problem=\(problem, privacy: .private)"
                )
                return openError(url: url, selection: selection, problem: problem)
            }
            let count = registry.withLock { registry -> Int? in
                guard currentSelection() == selection else { return nil }
                registry.open[key(gitDirectory), default: 0] += 1
                registry.generation &+= 1
                return registry.open.count
            }
            if let count {
                logger.info("Selected Git can operate on a repository that uses format extensions; tracking \(count, privacy: .public)")
                return nil
            }
            logger.notice("The selected Git changed while it was probed; probing again attempt=\(attempt, privacy: .public)")
        }
        guard let selection = currentSelection() else { return nil }
        logger.error("The selected Git kept changing while the repository opened")
        return openError(url: url, selection: selection, problem: NSLocalizedString(
            "The selected Git changed while the repository opened. Open it again.",
            comment: "Why a repository was not opened while the selected Git kept changing"
        ))
    }

    @objc(repositoryDidClose:)
    static func repositoryDidClose(_ repository: PBGitRepository?) {
        repositoryDidClose(repository) { GitBinaryDiscovery.shared.retryRefusedSwitch() }
    }

    /// `retry` runs when a tracked repository stops being tracked: it may
    /// have been what held back a switch of Git.
    static func repositoryDidClose(_ repository: PBGitRepository?, retry: () -> Void) {
        guard let gitDirectory = repository?.gitURL() else { return }
        let removed = registry.withLock { registry -> Bool in
            let path = key(gitDirectory)
            guard let count = registry.open[path] else { return false }
            registry.open[path] = count > 1 ? count - 1 : nil
            return true
        }
        guard removed else { return }
        logger.info("Stopped tracking a closed repository that uses format extensions; retrying a refused switch of Git if any")
        retry()
    }

    /// The git directories of open repositories that use format extensions.
    static var trackedGitDirectories: [URL] {
        registry.withLock { $0.open.keys.sorted().map { URL(fileURLWithPath: $0, isDirectory: true) } }
    }

    // MARK: Switching Git

    /// Why `selection` cannot replace the current Git, or nil when it can
    /// operate on every open repository that uses format extensions. Every
    /// open repository is checked, so that the refusal can name each one that
    /// holds the switch back.
    static func switchProblem(for selection: GitBinarySelection, gitDirectories: [URL], probe: Probe) -> String? {
        switchProblem(for: selection, gitDirectories: gitDirectories, remaining: { .infinity }) { path, gitDirectory, _ in
            SwitchProbeOutcome(problem: probe(path, gitDirectory))
        }
    }

    /// `switchProblem(for:gitDirectories:probe:)` within the time
    /// `remaining` reports: each probe gets what is left, up to
    /// `probeTimeout`. A repository left unchecked when time runs out, or
    /// whose probe runs out of time, refuses the switch, which must not go
    /// through unchecked; once another repository has refused, it is left
    /// out of the refusal instead, since it may be compatible.
    /// `firstRefusal` hears the refusal of the first repository that holds
    /// the switch back as soon as it is found; the others are then checked
    /// only to be named, while more than `namingReserve` is left.
    static func switchProblem(for selection: GitBinarySelection, gitDirectories: [URL], remaining: () -> TimeInterval,
                              firstRefusal: (String) -> Void = { _ in }, probe: BudgetedProbe) -> String?
    {
        var blockers: [(name: String, problem: String)] = []
        naming: for gitDirectory in gitDirectories {
            let budget = min(probeTimeout, remaining() - (blockers.isEmpty ? 0 : namingReserve))
            guard budget > 0 else {
                // Those found already refuse the switch.
                guard blockers.isEmpty else {
                    logger.notice(
                        "Stopped naming the open repositories that refuse a switch; little time is left version=\(selection.version, privacy: .public) named=\(blockers.count, privacy: .public)"
                    )
                    break naming
                }
                logger.error("Ran out of time checking the open repositories version=\(selection.version, privacy: .public)")
                return outOfTime(checking: selection, on: gitDirectory)
            }
            let problem: String
            switch probe(selection.path, gitDirectory, budget) {
            case .compatible:
                continue naming
            case let .refused(reason):
                problem = reason
            case .timedOut:
                // A probe that ran out of time says nothing about its
                // repository, so it is never named as refusing.
                guard blockers.isEmpty else {
                    logger.notice(
                        "Stopped naming the open repositories that refuse a switch; a probe ran out of time version=\(selection.version, privacy: .public) named=\(blockers.count, privacy: .public)"
                    )
                    break naming
                }
                logger.error("A compatibility probe ran out of time before any repository refused version=\(selection.version, privacy: .public)")
                return outOfTime(checking: selection, on: gitDirectory)
            }
            logger.error(
                "Refusing a Git that cannot operate on an open repository version=\(selection.version, privacy: .public) blockers=\(blockers.count + 1, privacy: .public) problem=\(problem, privacy: .private)"
            )
            blockers.append((displayName(for: gitDirectory), problem))
            if blockers.count == 1 {
                firstRefusal(refusal(of: selection, by: blockers))
            }
        }
        guard !blockers.isEmpty else { return nil }
        return refusal(of: selection, by: blockers)
    }

    /// Why `selection` was refused when no repository had refused it before
    /// time ran out checking `gitDirectory`: a switch must not go through
    /// unchecked.
    private static func outOfTime(checking selection: GitBinarySelection, on gitDirectory: URL) -> String {
        String(
            format: NSLocalizedString(
                "Half Dark ran out of time checking whether Git %@ can operate on the open repository “%@”.",
                comment: "Why a Git chosen in Settings was refused when checking it took too long"
            ),
            selection.version, displayName(for: gitDirectory)
        )
    }

    /// Why the repositories `blockers` refuse `selection`: their names, with
    /// the first one's problem.
    private static func refusal(of selection: GitBinarySelection, by blockers: [(name: String, problem: String)]) -> String {
        let first = blockers[0]
        guard blockers.count > 1 else {
            return String(
                format: NSLocalizedString(
                    "Git %@ can’t operate on the open repository “%@”: %@",
                    comment: "Why a Git chosen in Settings was refused"
                ),
                selection.version, first.name, first.problem
            )
        }
        return String(
            format: NSLocalizedString(
                "Git %@ can’t operate on the open repositories %@: %@",
                comment: "Why a Git chosen in Settings was refused by several open repositories"
            ),
            selection.version, repositoryList(blockers.map(\.name)), first.problem
        )
    }

    /// Two or more repository names, quoted: up to three, then how many more.
    private static func repositoryList(_ names: [String]) -> String {
        let quoted = names.prefix(3).map { String(format: NSLocalizedString("“%@”", comment: "A quoted repository name"), $0) }
        switch names.count {
        case 2:
            return String(format: NSLocalizedString("%@ and %@", comment: "Two repositories"), quoted[0], quoted[1])
        case 3:
            return String(format: NSLocalizedString("%@, %@ and %@", comment: "Three repositories"), quoted[0], quoted[1], quoted[2])
        default:
            return String(format: NSLocalizedString("%@, %@, %@ and %ld more", comment: "Three repositories and how many others"),
                          quoted[0], quoted[1], quoted[2], names.count - 3)
        }
    }

    /// What Git discovery checks before switching Git: `probe` for every
    /// open repository that uses format extensions, then publication only if
    /// no repository registered since, with the registry locked so none can.
    static func switchCompatibility(probe: @escaping Probe) -> GitSwitchCompatibility {
        switchCompatibility(budgetedProbe: { path, gitDirectory, _ in SwitchProbeOutcome(problem: probe(path, gitDirectory)) })
    }

    /// `switchCompatibility(probe:)` whose probes get the time validation has left.
    static func switchCompatibility(budgetedProbe probe: @escaping BudgetedProbe) -> GitSwitchCompatibility {
        GitSwitchCompatibility(
            reportingCheck: { selection, remaining, refused in
                let (generation, gitDirectories) = registry.withLock { registry in
                    (registry.generation, registry.open.keys.sorted().map { URL(fileURLWithPath: $0, isDirectory: true) })
                }
                return (switchProblem(for: selection, gitDirectories: gitDirectories, remaining: remaining, firstRefusal: refused, probe: probe),
                        generation)
            },
            commit: { generation, publish in
                registry.withLock { registry in
                    guard registry.generation == generation else { return false }
                    publish()
                    return true
                }
            }
        )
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
