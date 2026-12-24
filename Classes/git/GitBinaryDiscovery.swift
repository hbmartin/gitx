import Foundation
import Synchronization

/// Shared parsing and diagnostics; no command execution or AppKit work.
@objc(PBGitBinaryDiscoveryPolicy)
final nonisolated class GitBinaryDiscoveryPolicy: NSObject {
    @objc(extractGitVersion:)
    static func extractGitVersion(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = value as NSString
        let range = text.range(of: "git version [0-9.]+", options: .regularExpression)
        guard range.location != NSNotFound else { return nil }
        return text.substring(with: NSRange(location: range.location + 12, length: range.length - 12))
    }

    private static let systemGitPath = "/usr/bin/git"

    /// Flow uses the system Git when launch-time discovery has no selection.
    static func flowExecutableURL(configuredPath: String? = PBGitBinary.path()) -> URL {
        URL(fileURLWithPath: configuredPath ?? systemGitPath)
    }

    @objc static let searchLocations = [
        "/opt/homebrew/bin/git", "/opt/local/bin/git", "/sw/bin/git", "/opt/git/bin/git",
        "/usr/local/bin/git", "/usr/local/git/bin/git", ("~/bin/git" as NSString).expandingTildeInPath,
        systemGitPath,
    ]

    @objc static var failureDescription: String {
        NSLocalizedString("Unable to find git", comment: "")
    }

    @objc static func failureReason(_ paths: [String]) -> String {
        String(format: NSLocalizedString("Could not find a git binary version %@ or higher.\nPlease make sure there is a git binary in one of the following locations:\n\n\t%@", comment: "Git discovery failure"),
               PBGitMinimumVersion, paths.joined(separator: "\n\t"))
    }

    /// Why no Git is available while discovery has yet to finish.
    static var pendingError: NSError {
        NSError(domain: "PBGitBinaryErrorDomain", code: 3, userInfo: [
            NSLocalizedDescriptionKey: NSLocalizedString("Git is not ready", comment: "Pending Git discovery"),
            NSLocalizedFailureReasonErrorKey: NSLocalizedString("Git executable discovery has not completed.", comment: "Pending Git discovery"),
        ])
    }
}

nonisolated struct GitBinarySelection: Equatable, Sendable {
    let path: String
    let version: String
}

nonisolated enum GitBinaryDiscoveryOutcome: Equatable, Sendable {
    case success(GitBinarySelection)
    case exhausted
    case timedOut
    case temporarilyUnavailable

    var isSuccess: Bool {
        if case .success = self {
            true
        } else {
            false
        }
    }

    var isTemporary: Bool {
        if case .temporarilyUnavailable = self {
            true
        } else {
            false
        }
    }

    var isTimeout: Bool {
        if case .timedOut = self {
            true
        } else {
            false
        }
    }
}

/// Checks a Git that would replace the active one against the open
/// repositories that use format extensions, then publishes the switch only if
/// no repository opened after the check looked.
nonisolated struct GitSwitchCompatibility: Sendable {
    typealias Check = @Sendable (
        _ selection: GitBinarySelection,
        _ remaining: @escaping @Sendable () -> TimeInterval,
        _ refused: @escaping @Sendable (String) -> Void
    ) -> (problem: String?, generation: UInt64)

    /// Why `selection` cannot replace the active Git, or nil, with the
    /// generation of the open repositories it checked. `remaining` gives the
    /// time validation has left, and none once a newer validation has
    /// replaced it; no repository's probe may run longer. `refused` hears the
    /// first refusal as soon as a repository gives one, before the check goes
    /// on to name the others.
    let check: Check
    /// Runs `publish` while no repository can open, if none has since
    /// `generation`; otherwise returns false without running it.
    let commit: @Sendable (_ generation: UInt64, _ publish: () -> Void) -> Bool

    /// A check that reports its refusal only when it returns.
    init(check: @escaping @Sendable (_ selection: GitBinarySelection, _ remaining: @escaping @Sendable () -> TimeInterval) -> (problem: String?, generation: UInt64),
         commit: @escaping @Sendable (_ generation: UInt64, _ publish: () -> Void) -> Bool)
    {
        self.init(reportingCheck: { selection, remaining, _ in check(selection, remaining) }, commit: commit)
    }

    init(reportingCheck: @escaping Check, commit: @escaping @Sendable (_ generation: UInt64, _ publish: () -> Void) -> Bool) {
        check = reportingCheck
        self.commit = commit
    }

    /// A check with no open repositories to keep track of.
    init(problem: @escaping @Sendable (GitBinarySelection) -> String? = { _ in nil }) {
        self.init(check: { selection, _ in (problem(selection), 0) }, commit: { _, publish in
            publish()
            return true
        })
    }
}

/// The active selection outlives preference validation. Only successful validation replaces it.
///
/// `GitDiscoveryMachine` holds the state and decides each change to it; this
/// class runs the probes, timers, compatibility checks and callbacks it asks
/// for, never while holding its lock.
@objc(PBGitBinaryDiscovery)
final nonisolated class GitBinaryDiscovery: NSObject, Sendable {
    typealias Completion = @MainActor @Sendable (String?, NSError?) -> Void
    typealias SelectionCompletion = @MainActor @Sendable (GitBinarySelection?, NSError?) -> Void
    typealias Output = @Sendable (String, [String]) -> String?
    typealias EnqueueValidation = @Sendable (@escaping @Sendable () -> Void) -> Void
    private typealias Machine = GitDiscoveryMachine<GitDiscoveryProbeRunner.Request, SelectionCompletion>

    @objc static let shared: GitBinaryDiscovery = {
        let discovery = GitBinaryDiscovery(
            preference: { UserDefaults.standard.string(forKey: "gitExecutable") },
            environment: ProcessInfo.processInfo.environment,
            validationStarted: { GitBinaryDiscoveryPresenter.shared.invalidateWarning() },
            selectionDidChange: { GitBinaryDiscoveryPresenter.shared.publishSelection($0) },
            compatibility: RepositoryGitCompatibility.switchCompatibility(budgetedProbe: RepositoryGitCompatibility.switchProbe),
            notify: { selection, rejected, reason in
                GitBinaryDiscoveryPresenter.shared.publish(selection: selection, rejected: rejected, reason: reason)
            }
        )
        NotificationCenter.default.addObserver(discovery, selector: #selector(defaultsChanged(_:)), name: UserDefaults.didChangeNotification, object: nil)
        return discovery
    }()

    private let state: Mutex<Machine>
    private let preference: @Sendable () -> String?
    private let timing: GitDiscoveryTiming
    private let runner: GitDiscoveryProbeRunner
    private let enqueueValidation: EnqueueValidation
    /// Publishes the selection, the rejected preference if any, and why it was rejected when known.
    private let notify: @MainActor @Sendable (GitBinarySelection?, String?, String?) -> Void
    private let compatibility: GitSwitchCompatibility
    private let validationStarted: @MainActor @Sendable () -> Void
    private let selectionDidChange: @MainActor @Sendable (GitBinarySelection?) -> Void
    private let log: @Sendable (String) -> Void
    private let totalBudget: TimeInterval
    private let probeBudget: TimeInterval

    init(preference: @escaping @Sendable () -> String?, environment: [String: String],
         output: Output? = nil, locations: [String] = GitBinaryDiscoveryPolicy.searchLocations,
         timing: GitDiscoveryTiming = .live, totalBudget: TimeInterval = 30, probeBudget: TimeInterval = 5,
         runner: GitDiscoveryProbeRunner? = nil,
         enqueueValidation: @escaping EnqueueValidation = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) },
         log: @escaping @Sendable (String) -> Void = { NSLog("%@", $0) },
         validationStarted: @escaping @MainActor @Sendable () -> Void = {},
         selectionDidChange: @escaping @MainActor @Sendable (GitBinarySelection?) -> Void = { _ in },
         compatibility: GitSwitchCompatibility = GitSwitchCompatibility(),
         notify: @escaping @MainActor @Sendable (GitBinarySelection?, String?, String?) -> Void = { _, _, _ in })
    {
        state = Mutex(Machine(gitPathVariable: environment["GIT_PATH"], locations: locations))
        self.preference = preference
        self.timing = timing
        self.totalBudget = totalBudget
        self.probeBudget = probeBudget
        self.enqueueValidation = enqueueValidation
        self.log = log
        self.notify = notify
        self.compatibility = compatibility
        self.validationStarted = validationStarted
        self.selectionDidChange = selectionDidChange
        if let runner {
            self.runner = runner
        } else if let output {
            self.runner = GitDiscoveryProbeRunner(timing: timing, factory: { path, arguments, _ in
                GitDiscoveryProbeRunner.Operation(output: { output(path, arguments) }, cancel: {})
            })
        } else {
            self.runner = GitDiscoveryProbeRunner(timing: timing)
        }
        super.init()
    }

    var currentSelection: GitBinarySelection? {
        state.withLock { $0.selection }
    }

    #if DEBUG
        /// Whether some thread, this one included, holds the state lock: tests
        /// check which clock reads discovery makes under it.
        var isStateLockedForTesting: Bool {
            state.withLockIfAvailable { _ in true } == nil
        }
    #endif

    /// One ownership snapshot covers queued work, in-flight probes and the published selection.
    var referencedExecutablePaths: [String] {
        state.withLock { $0.referencedExecutablePaths }
    }

    @objc var path: String? {
        currentSelection?.path
    }

    @objc var version: String? {
        currentSelection?.version
    }

    var isReady: Bool {
        currentSelection != nil
    }

    /// The preference, normalized, that an open repository last kept from
    /// replacing the active Git, if it is still refused.
    var refusedPreference: String? {
        state.withLock { $0.refusedPreference }
    }

    @objc private func defaultsChanged(_: Notification) {
        start(retryingFailure: false, retryingTemporary: false)
    }

    @objc func start() {
        start(retryingFailure: false)
    }

    /// Validates a refused preference again, now that a repository that may
    /// have held it back has closed. Does nothing unless the preference is
    /// still the refused one and no validation is running.
    func retryRefusedSwitch() {
        start(retryingFailure: false, retryingTemporary: false, retryingRefusal: true)
    }

    /// Explicit user opens can retry a failed cold discovery; background consumers cannot self-loop.
    func start(retryingFailure: Bool, retryingTemporary: Bool = true, retryingRefusal: Bool = false) {
        let requested = preference()
        let deadline = timing.now() + totalBudget
        let start = state.withLock {
            $0.start(preference: requested, retryingFailure: retryingFailure, retryingTemporary: retryingTemporary,
                     retryingRefusal: retryingRefusal, deadline: deadline)
        }
        if start.closeNoted {
            log("[GitDiscovery] A repository closed during validation; a refusal it reaches will be retried")
        }
        guard let (generation, superseded) = start.launched else { return }
        superseded?.cancel()
        DispatchQueue.main.async { [self] in
            if state.withLock({ $0.generation == generation }) {
                validationStarted()
            }
        }
        log("[GitDiscovery] Starting validation generation \(generation)\(retryingRefusal ? " to retry a refused switch" : "")")
        timing.schedule(totalBudget) { [self] in finish(.timedOut, generation: generation) }
        advance(generation)
    }

    @objc(whenAvailable:)
    func whenAvailable(_ completion: @escaping Completion) {
        whenSelectionAvailable { selection, error in completion(selection?.path, error) }
    }

    /// A synchronous diagnostic snapshot; never starts or waits for discovery.
    var currentAvailabilityError: NSError? {
        state.withLock { $0.availabilityError }
    }

    func whenSelectionAvailable(_ completion: @escaping SelectionCompletion) {
        start()
        let id = UUID()
        let deadline = timing.now() + totalBudget
        guard let ready = state.withLock({ $0.wait(id: id, deadline: deadline, reply: completion) }) else {
            timing.schedule(totalBudget) { [self] in
                if let expired = state.withLock({ $0.expireWaiter(id) }) {
                    DispatchQueue.main.async { expired.reply(nil, expired.error) }
                }
            }
            return
        }
        DispatchQueue.main.async { completion(ready.selection, ready.error) }
    }

    private func advance(_ generation: UInt) {
        let current = preference()
        let next = state.withLock { $0.nextProbe(generation: generation, preference: current, now: timing.now(), probeBudget: probeBudget, id: UUID()) }
        switch next {
        case let .end(outcome):
            finish(outcome, generation: generation)
        case let .run(candidate, id, deadline):
            log("[GitDiscovery] Attempt \(candidate.path) arguments=\(candidate.arguments)")
            let request = runner.run(path: candidate.path, arguments: candidate.arguments, timeout: max(0, deadline - timing.now()), deadline: deadline) { [self] result in
                handle(result, candidate: candidate, generation: generation, probeID: id)
            }
            if !state.withLock({ $0.attach(request, id: id, generation: generation) }) {
                request.cancel()
            }
        }
    }

    private func handle(_ result: GitDiscoveryProbeResult, candidate: GitDiscoveryCandidate, generation: UInt, probeID: UUID) {
        let current = preference()
        let step = state.withLock { $0.probeFinished(result, of: candidate, generation: generation, id: probeID, preference: current) }
        switch step {
        case .superseded:
            log("[GitDiscovery] Ignoring superseded probe for \(candidate.path), generation \(generation)")
        case .preferenceChanged:
            start()
        case let .end(outcome):
            logProbe(result, of: candidate)
            finish(outcome, generation: generation)
        case let .validate(path, output, deadline):
            // Validation can check the open repositories for seconds; doing
            // that here would hold the probe worker this result arrived on,
            // and two superseded checks would leave none for the newest choice.
            log("[GitDiscovery] Validating \(path) off the probe worker, generation \(generation)")
            // Validations are not queued behind one another: a superseded one
            // must not delay the newest choice. Each stays bounded instead: it
            // stops before its next repository once superseded, waits for a
            // git directory's stat only within the probe's budget, and ends
            // without checking if superseded before it gets a thread.
            enqueueValidation { [self] in
                guard state.withLock({ $0.isValidating(generation) }) else {
                    log("[GitDiscovery] Validation generation \(generation) ended or was superseded before \(path) could be validated")
                    return
                }
                validate(path, output: output, deadline: deadline, generation: generation)
            }
        case .advance:
            logProbe(result, of: candidate)
            advance(generation)
        }
    }

    private func logProbe(_ result: GitDiscoveryProbeResult, of candidate: GitDiscoveryCandidate) {
        switch result {
        case .busy:
            log("[GitDiscovery] Probe queue is busy for \(candidate.path); preserving preference and active selection")
        case let .cancelled(started):
            log("[GitDiscovery] Current probe cancelled for \(candidate.path), execution began: \(started)")
        case let .timedOut(started):
            log("[GitDiscovery] Probe timed out for \(candidate.path)")
            if !started {
                log("[GitDiscovery] Queue expiry is temporary; executable validation never began")
            }
        case .output:
            break
        }
    }

    /// Adopts the executable at `path` if its `output` names a Git new
    /// enough that the open repositories can use; otherwise notes the
    /// refusal and probes the next candidate.
    private func validate(_ path: String, output: String?, deadline: TimeInterval, generation: UInt) {
        var incompatibility: String?
        if let selection = validatedSelection(path: path, output: output) {
            incompatibility = adopt(selection, deadline: deadline, generation: generation)
            if incompatibility == nil {
                return
            }
        }
        let refused = GitOutputFormatting.normalizedExecutableCandidate(path)
        state.withLock { $0.noteRefusal(of: refused, incompatibility: incompatibility, generation: generation) }
        advance(generation)
    }

    /// Publishes a valid `selection`, or returns why it cannot replace the
    /// active Git: an open repository uses a format it cannot operate on. The
    /// first selection is never refused, since no repository can be open
    /// without one. A repository that opens between the check and the
    /// publication makes the check run again.
    private func adopt(_ selection: GitBinarySelection, deadline: TimeInterval, generation: UInt) -> String? {
        guard let active = currentSelection, active.path != selection.path else {
            finish(.success(selection), generation: generation)
            return nil
        }
        while true {
            guard timing.now() < deadline else {
                log("[GitDiscovery] Validation generation \(generation) ran out of time while \(selection.path) was checked")
                finish(.timedOut, generation: generation)
                return nil
            }
            let timing = timing
            // A validation that a newer one replaced has no time left, so the
            // check stops before its next repository rather than keep a probe
            // worker from the newer validation. The first refusal is noted at
            // once: validation can time out while the check goes on to name
            // the other repositories.
            let verdict = compatibility.check(selection, { [self] in
                state.withLock { $0.isValidating(generation) } ? deadline - timing.now() : 0
            }, { [self] refusal in
                log("[GitDiscovery] An open repository refuses \(selection.path); noting it before the others are named")
                state.withLock { $0.noteRefusal(of: selection.path, incompatibility: refusal, generation: generation) }
            })
            // Each pass belongs to this validation: one that a newer
            // validation replaced ends here rather than check again.
            guard state.withLock({ $0.isValidating(generation) }) else {
                log("[GitDiscovery] Validation generation \(generation) ended or was superseded while \(selection.path) was checked")
                return nil
            }
            if let problem = verdict.problem {
                log("[GitDiscovery] \(selection.path) cannot operate on an open repository; keeping \(active.path)")
                return problem
            }
            // A check that ended past the deadline publishes nothing; the next pass times out.
            guard timing.now() < deadline else { continue }
            if finish(.success(selection), generation: generation, compatibilityGeneration: verdict.generation) {
                return nil
            }
            log("[GitDiscovery] A repository opened while \(selection.path) was checked; checking again")
        }
    }

    /// Ends validation `generation` with `outcome`. With
    /// `compatibilityGeneration`, the selection is published only if no
    /// repository opened since that check; otherwise this returns false and
    /// changes nothing.
    @discardableResult
    private func finish(_ outcome: GitBinaryDiscoveryOutcome, generation: UInt, compatibilityGeneration: UInt64? = nil) -> Bool {
        let requested = preference()
        var publication: Machine.Publication?
        let update = {
            // The clock is read under the lock, so a completion that paused
            // across the deadline before taking it settles as timed out
            // rather than publish a success stamped before the deadline.
            publication = self.state.withLock { state in
                let now = self.timing.now()
                return state.settle(outcome, generation: generation, preference: requested, now: now, finishedAt: now)
            }
        }
        if let compatibilityGeneration {
            guard compatibility.commit(compatibilityGeneration, update) else { return false }
        } else {
            update()
        }
        guard let publication else {
            if state.withLock({ $0.preference != requested }) {
                start()
            }
            return true
        }
        deliver(publication)
        if publication.retryAfterClose {
            log("[GitDiscovery] Retrying a refusal that a repository closed during")
            retryRefusedSwitch()
        }
        return true
    }

    private func deliver(_ publication: Machine.Publication) {
        publication.probe?.cancel()
        DispatchQueue.main.async { [self] in
            selectionDidChange(currentSelection)
            for waiter in publication.waiters {
                let expired = publication.finishedAt >= waiter.deadline
                waiter.reply(expired ? nil : publication.selection, expired ? publication.timeoutError : publication.error)
            }
            // Presentation is independent of readiness delivery and must never run a modal loop.
            if publication.shouldNotify, state.withLock({ $0.generation == publication.generation }), preference() == publication.preference {
                notify(publication.selection, publication.rejected, publication.rejectionReason)
            }
        }
    }

    private func validatedSelection(path: String, output: String?) -> GitBinarySelection? {
        guard let version = GitBinaryDiscoveryPolicy.extractGitVersion(output) else {
            log("[GitDiscovery] Missing or malformed version for \(path)")
            return nil
        }
        guard version.compare(PBGitMinimumVersion, options: .numeric) != .orderedAscending else {
            log("[GitDiscovery] \(path) has only version \(version); minimum is \(PBGitMinimumVersion)")
            return nil
        }
        return GitBinarySelection(path: GitOutputFormatting.normalizedExecutableCandidate(path), version: version)
    }

    @objc(versionForPath:)
    func version(forPath path: String?) -> String? {
        guard let path else { return nil }
        let normalizedPath = GitOutputFormatting.normalizedExecutableCandidate(path)
        guard !normalizedPath.isEmpty else { return nil }
        return GitBinaryDiscoveryPolicy.extractGitVersion(synchronousOutput(path: normalizedPath))
    }

    private func synchronousOutput(path: String) -> String? {
        let result = Mutex<String?>(nil)
        let completed = DispatchSemaphore(value: 0)
        let request = runner.run(path: path, arguments: ["--version"], timeout: probeBudget) { response in
            if case let .output(output) = response {
                result.withLock { $0 = output }
            }
            completed.signal()
        }
        if completed.wait(timeout: .now() + probeBudget) == .timedOut {
            request.cancel(timedOut: true)
        }
        return result.withLock { $0 }
    }

    @objc(acceptBinary:)
    func accept(_ candidate: String?) -> Bool {
        guard let candidate else { return false }
        let path = GitOutputFormatting.normalizedExecutableCandidate(candidate)
        guard !path.isEmpty, let selection = validatedSelection(path: path, output: synchronousOutput(path: path)) else { return false }
        let requested = preference()
        let finishedAt = timing.now()
        deliver(state.withLock { $0.accept(selection, preference: requested, finishedAt: finishedAt) })
        return true
    }
}
