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

    @objc static let searchLocations = [
        "/opt/homebrew/bin/git", "/opt/local/bin/git", "/sw/bin/git", "/opt/git/bin/git",
        "/usr/local/bin/git", "/usr/local/git/bin/git", ("~/bin/git" as NSString).expandingTildeInPath,
        "/usr/bin/git",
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
@objc(PBGitBinaryDiscovery)
final nonisolated class GitBinaryDiscovery: NSObject, Sendable {
    typealias Completion = @MainActor @Sendable (String?, NSError?) -> Void
    typealias SelectionCompletion = @MainActor @Sendable (GitBinarySelection?, NSError?) -> Void
    typealias Output = @Sendable (String, [String]) -> String?

    private enum Candidate: Sendable {
        case executable(String)
        case lookup(String, [String])
        var path: String {
            switch self { case let .executable(path): GitOutputFormatting.normalizedExecutableCandidate(path); case let .lookup(path, _): path }
        }

        var arguments: [String] {
            switch self { case .executable: ["--version"]; case let .lookup(_, arguments): arguments }
        }
    }

    private struct Search {
        let generation: UInt
        let preference: String?
        let deadline: TimeInterval
        var candidates: [Candidate]
        var paths: [String] = []
        var rejected: String?
        /// Why `rejected` was refused, when it was a valid Git that an open
        /// repository cannot use.
        var rejectionReason: String?
        /// The candidate whose refusal `rejectionReason` gives.
        var refusedCandidate: String?
        var probeTimedOut = false
        var probeID: UUID?
        var probe: GitDiscoveryProbeRunner.Request?
        var executedPaths: Set<String> = []
        var executionBegan = false
    }

    private struct Waiter: Sendable {
        let id: UUID
        let deadline: TimeInterval
        let completion: SelectionCompletion
    }

    private struct Publication: Sendable {
        let generation: UInt
        let preference: String?
        let selection: GitBinarySelection?
        let rejected: String?
        let rejectionReason: String?
        let waiters: [Waiter]
        let error: NSError?
        let timeoutError: NSError
        let finishedAt: TimeInterval
        let probe: GitDiscoveryProbeRunner.Request?
        let shouldNotify: Bool
        /// A repository closed during the validation that this refusal ends.
        var retryAfterClose = false
    }

    private struct State {
        var generation: UInt = 0
        var started = false
        var preference: String?
        var selection: GitBinarySelection?
        var search: Search?
        var outcome: GitBinaryDiscoveryOutcome = .exhausted
        var attemptedPaths: [String] = []
        var waiters: [Waiter] = []
        /// The preference last refused because an open repository cannot
        /// use it, until a validation ends without refusing it.
        var refusedPreference: String?
        /// A tracked repository closed while a validation was running. Its
        /// check may have seen that repository, so a refusal it reaches is
        /// retried at once.
        var closeRetryPending = false
    }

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

    private let state = Mutex(State())
    private let preference: @Sendable () -> String?
    private let environment: [String: String]
    private let locations: [String]
    private let timing: GitDiscoveryTiming
    private let runner: GitDiscoveryProbeRunner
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
         log: @escaping @Sendable (String) -> Void = { NSLog("%@", $0) },
         validationStarted: @escaping @MainActor @Sendable () -> Void = {},
         selectionDidChange: @escaping @MainActor @Sendable (GitBinarySelection?) -> Void = { _ in },
         compatibility: GitSwitchCompatibility = GitSwitchCompatibility(),
         notify: @escaping @MainActor @Sendable (GitBinarySelection?, String?, String?) -> Void = { _, _, _ in })
    {
        self.preference = preference
        self.environment = environment
        self.locations = locations
        self.timing = timing
        self.totalBudget = totalBudget
        self.probeBudget = probeBudget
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

    /// One ownership snapshot covers queued work, in-flight probes and the published selection.
    var referencedExecutablePaths: [String] {
        state.withLock { state in
            [state.selection?.path, state.search?.preference].compactMap { $0 }
                + (state.search?.paths ?? [])
                + (state.search?.candidates.map(\.path) ?? [])
        }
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

    /// How `refusedPreference` names `preference`: normalized, or empty for
    /// automatic discovery.
    private static func refusalKey(_ preference: String?) -> String {
        preference.map(GitOutputFormatting.normalizedExecutableCandidate) ?? ""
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
        var deferredRetry = false
        let launch = state.withLock { state -> (UInt, GitDiscoveryProbeRunner.Request?)? in
            if retryingRefusal, state.search != nil {
                state.closeRetryPending = true
                deferredRetry = true
            }
            let refused = retryingRefusal && state.refusedPreference != nil && state.refusedPreference == Self.refusalKey(requested)
            let retry = state.search == nil
                && ((retryingTemporary && state.outcome.isTemporary) || (retryingFailure && state.selection == nil) || refused)
            guard !state.started || state.preference != requested || retry else { return nil }
            let previous = state.search?.probe
            state.generation &+= 1
            state.started = true
            state.preference = requested
            state.search = Search(generation: state.generation, preference: requested,
                                  deadline: timing.now() + totalBudget,
                                  candidates: candidates(preference: requested, hasSelection: state.selection != nil))
            return (state.generation, previous)
        }
        if deferredRetry {
            log("[GitDiscovery] A repository closed during validation; a refusal it reaches will be retried")
        }
        guard let (generation, previous) = launch else { return }
        previous?.cancel()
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
        state.withLock { state in
            guard state.selection == nil else { return nil }
            guard state.started, state.search == nil else {
                return NSError(domain: "PBGitBinaryErrorDomain", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: NSLocalizedString("Git is not ready", comment: "Pending Git discovery"),
                    NSLocalizedFailureReasonErrorKey: NSLocalizedString("Git executable discovery has not completed.", comment: "Pending Git discovery"),
                ])
            }
            return unavailableError(outcome: state.outcome, paths: state.attemptedPaths)
        }
    }

    func whenSelectionAvailable(_ completion: @escaping SelectionCompletion) {
        start()
        let id = UUID()
        let ready = state.withLock { state -> (GitBinarySelection?, NSError?)? in
            if let selection = state.selection {
                return (selection, nil)
            }
            if state.search != nil {
                state.waiters.append(Waiter(id: id, deadline: timing.now() + totalBudget, completion: completion))
                return nil
            }
            return (nil, unavailableError(outcome: state.outcome, paths: state.attemptedPaths))
        }
        if let ready {
            DispatchQueue.main.async { completion(ready.0, ready.1) }
        } else {
            timing.schedule(totalBudget) { [self] in
                let expired = state.withLock { state -> Waiter? in
                    guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return state.waiters.remove(at: index)
                }
                if let expired {
                    let error = unavailableError(outcome: .timedOut, paths: state.withLock { $0.search?.paths ?? $0.attemptedPaths })
                    DispatchQueue.main.async { expired.completion(nil, error) }
                }
            }
        }
    }

    private func candidates(preference requested: String?, hasSelection: Bool) -> [Candidate] {
        var result: [Candidate] = []
        if let requested, !GitOutputFormatting.normalizedExecutableCandidate(requested).isEmpty {
            result.append(.executable(requested))
            if hasSelection {
                return result
            }
        }
        if let path = environment["GIT_PATH"] {
            result.append(.executable(path))
        }
        result.append(.lookup("/usr/bin/which", ["git"]))
        result += locations.map(Candidate.executable)
        result.append(.lookup("/usr/bin/xcrun", ["-f", "git"]))
        return result.filter { !$0.path.isEmpty }
    }

    private func advance(_ generation: UInt) {
        let currentPreference = preference()
        let next = state.withLock { state -> (Candidate, UUID, TimeInterval)? in
            guard var search = state.search, search.generation == generation, search.preference == currentPreference,
                  timing.now() < search.deadline else { return nil }
            while let first = search.candidates.first, search.executedPaths.contains(first.path) {
                if case .executable = first {
                    search.candidates.removeFirst()
                } else {
                    break
                }
            }
            guard !search.candidates.isEmpty else { return nil }
            let candidate = search.candidates.removeFirst()
            let deadline = min(search.deadline, timing.now() + probeBudget)
            let id = UUID()
            search.probeID = id
            search.probe = nil
            if case .executable = candidate, !search.paths.contains(candidate.path) {
                search.paths.append(candidate.path)
            }
            state.search = search
            return (candidate, id, deadline)
        }
        guard let (candidate, id, deadline) = next else {
            let timedOut = state.withLock { $0.search?.probeTimedOut == true }
            finish(timedOut ? .timedOut : .exhausted, generation: generation)
            return
        }
        log("[GitDiscovery] Attempt \(candidate.path) arguments=\(candidate.arguments)")
        let request = runner.run(path: candidate.path, arguments: candidate.arguments, timeout: max(0, deadline - timing.now()), deadline: deadline) { [self] result in
            handle(result, candidate: candidate, generation: generation, probeID: id)
        }
        let accepted = state.withLock { state in
            guard state.search?.generation == generation, state.search?.probeID == id else { return false }
            state.search?.probe = request
            return true
        }
        if !accepted {
            request.cancel()
        }
    }

    private func handle(_ result: GitDiscoveryProbeResult, candidate: Candidate, generation: UInt, probeID: UUID) {
        guard state.withLock({ $0.search?.generation == generation && $0.search?.probeID == probeID }) else {
            log("[GitDiscovery] Ignoring superseded probe for \(candidate.path), generation \(generation)")
            return
        }
        if preference() != state.withLock({ $0.search?.preference }) {
            start(); return
        }
        if case .busy = result {
            log("[GitDiscovery] Probe queue is busy for \(candidate.path); preserving preference and active selection")
            finish(.temporarilyUnavailable, generation: generation)
            return
        }
        if case let .cancelled(started) = result {
            log("[GitDiscovery] Current probe cancelled for \(candidate.path), execution began: \(started)")
            finish(.temporarilyUnavailable, generation: generation)
            return
        }
        if case .timedOut = result {
            log("[GitDiscovery] Probe timed out for \(candidate.path)")
            state.withLock { state in
                if state.search?.generation == generation {
                    state.search?.probeTimedOut = true
                }
            }
            if !result.executionBegan {
                log("[GitDiscovery] Queue expiry is temporary; executable validation never began")
                finish(.temporarilyUnavailable, generation: generation)
                return
            }
        }
        if result.executionBegan {
            state.withLock { state in
                guard state.search?.generation == generation else { return }
                state.search?.executionBegan = true
                if case .executable = candidate {
                    state.search?.executedPaths.insert(candidate.path)
                }
            }
        }
        let output: String?
        if case let .output(value) = result {
            output = value
        } else {
            output = nil
        }
        switch candidate {
        case .lookup:
            if let output {
                let path = GitOutputFormatting.normalizedExecutableCandidate(output)
                if !path.isEmpty {
                    state.withLock { state in
                        if state.search?.generation == generation {
                            state.search?.candidates.insert(.executable(path), at: 0)
                        }
                    }
                }
            }
        case let .executable(path):
            var incompatibility: String?
            if case .output = result, let selection = validatedSelection(path: path, output: output) {
                incompatibility = adopt(selection, generation: generation)
                if incompatibility == nil {
                    return
                }
            }
            noteRefusal(of: candidate.path, incompatibility: incompatibility, generation: generation)
        }
        advance(generation)
    }

    /// Notes that validation `generation` refused the candidate at `path`,
    /// because of `incompatibility` when an open repository cannot use it.
    /// A refusal noted before the validation times out still stands then, so
    /// closing the repository retries the switch.
    private func noteRefusal(of path: String, incompatibility: String?, generation: UInt) {
        state.withLock { state in
            guard var search = state.search, search.generation == generation else { return }
            if search.preference.map(GitOutputFormatting.normalizedExecutableCandidate) == path {
                search.rejected = path
                search.rejectionReason = incompatibility
                search.refusedCandidate = path
            } else if let incompatibility, Self.refusalKey(search.preference).isEmpty,
                      search.rejected == nil || search.refusedCandidate == path
            {
                // Automatic discovery found a Git that an open repository
                // cannot use. Its refusal, under the automatic marker "",
                // lets closing the repository retry automatic discovery.
                search.rejected = ""
                search.rejectionReason = incompatibility
                search.refusedCandidate = path
            }
            state.search = search
        }
    }

    /// Publishes a valid `selection`, or returns why it cannot replace the
    /// active Git: an open repository uses a format it cannot operate on. The
    /// first selection is never refused, since no repository can be open
    /// without one. A repository that opens between the check and the
    /// publication makes the check run again.
    private func adopt(_ selection: GitBinarySelection, generation: UInt) -> String? {
        guard let active = currentSelection, active.path != selection.path else {
            finish(.success(selection), generation: generation)
            return nil
        }
        while true {
            // Each pass belongs to this validation. One that a newer validation
            // replaced, or that ran out of time, ends here rather than checking
            // the open repositories again.
            guard let deadline = state.withLock({ $0.search?.generation == generation ? $0.search?.deadline : nil }) else {
                log("[GitDiscovery] Validation generation \(generation) was superseded while \(selection.path) was checked")
                return nil
            }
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
                state.withLock { $0.search?.generation == generation } ? deadline - timing.now() : 0
            }, { [self] refusal in
                log("[GitDiscovery] An open repository refuses \(selection.path); noting it before the others are named")
                noteRefusal(of: selection.path, incompatibility: refusal, generation: generation)
            })
            guard state.withLock({ $0.search?.generation == generation }) else {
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
        let finishedAt = timing.now()
        var publication: Publication?
        let update = { publication = self.publication(for: outcome, generation: generation, requested: requested, finishedAt: finishedAt) }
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

    private func publication(for outcome: GitBinaryDiscoveryOutcome, generation: UInt, requested: String?, finishedAt: TimeInterval) -> Publication? {
        state.withLock { state -> Publication? in
            guard let search = state.search, search.generation == generation, search.preference == requested else { return nil }
            var final = outcome
            if timing.now() >= search.deadline {
                final = .timedOut
            }
            let rejected: String?
            switch final {
            case let .success(selection):
                state.selection = selection
                // Another automatic candidate replaced the one refused.
                rejected = search.rejected?.isEmpty == true ? nil : search.rejected
            case .exhausted, .timedOut:
                if let failed = search.rejected {
                    rejected = failed
                } else if search.executionBegan, state.selection != nil,
                          search.preference.map(GitOutputFormatting.normalizedExecutableCandidate)?.isEmpty ?? true
                {
                    rejected = ""
                } else {
                    rejected = nil
                }
            case .temporarilyUnavailable:
                rejected = search.rejected
            }
            state.outcome = final
            state.attemptedPaths = search.paths
            state.search = nil
            let rejectionReason = rejected != nil && rejected == search.rejected ? search.rejectionReason : nil
            // A validation that could not run to the end says nothing about
            // the open repositories, so a refusal of the same preference stands.
            let undecided = search.rejected == nil && rejectionReason == nil && (final.isTemporary || final.isTimeout)
                && state.refusedPreference == Self.refusalKey(search.preference)
            if !undecided {
                state.refusedPreference = rejectionReason == nil ? nil : rejected
            }
            let waiters = state.waiters
            state.waiters.removeAll()
            // A repository that closed during this validation may be what its
            // refusal names: try again at once, and show only that outcome.
            let retryAfterClose = state.closeRetryPending && state.refusedPreference != nil
            state.closeRetryPending = false
            return Publication(generation: generation, preference: requested, selection: state.selection, rejected: rejected,
                               rejectionReason: rejectionReason, waiters: waiters,
                               error: state.selection == nil ? unavailableError(outcome: final, paths: search.paths) : nil,
                               timeoutError: unavailableError(outcome: .timedOut, paths: search.paths), finishedAt: finishedAt, probe: search.probe,
                               shouldNotify: (rejected != nil || final.isSuccess) && !retryAfterClose, retryAfterClose: retryAfterClose)
        }
    }

    private func deliver(_ publication: Publication) {
        publication.probe?.cancel()
        DispatchQueue.main.async { [self] in
            selectionDidChange(currentSelection)
            for waiter in publication.waiters {
                let expired = publication.finishedAt >= waiter.deadline
                waiter.completion(expired ? nil : publication.selection, expired ? publication.timeoutError : publication.error)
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
        let publication = state.withLock { state -> Publication in
            let probe = state.search?.probe
            state.generation &+= 1
            state.started = true
            state.preference = requested
            state.selection = selection
            state.search = nil
            state.outcome = .success(selection)
            state.refusedPreference = nil
            let waiters = state.waiters
            state.waiters.removeAll()
            return Publication(generation: state.generation, preference: requested, selection: selection, rejected: nil, rejectionReason: nil, waiters: waiters,
                               error: nil, timeoutError: unavailableError(outcome: .timedOut, paths: [selection.path]), finishedAt: finishedAt, probe: probe, shouldNotify: true)
        }
        deliver(publication)
        return true
    }

    private func unavailableError(outcome: GitBinaryDiscoveryOutcome, paths: [String]) -> NSError {
        if outcome.isTemporary {
            return NSError(domain: "PBGitBinaryErrorDomain", code: 3, userInfo: [
                NSLocalizedDescriptionKey: NSLocalizedString("Git executable validation is temporarily unavailable", comment: "Git probe congestion"),
                NSLocalizedFailureReasonErrorKey: NSLocalizedString("Validation was cancelled or all probe slots are busy. Try again when pending work finishes.", comment: "Git probe congestion"),
            ])
        }
        return NSError(domain: "PBGitBinaryErrorDomain", code: outcome.isTimeout ? 2 : 1, userInfo: [
            NSLocalizedDescriptionKey: GitBinaryDiscoveryPolicy.failureDescription,
            NSLocalizedFailureReasonErrorKey: (outcome.isTimeout ? "Git executable validation timed out.\n" : "") + GitBinaryDiscoveryPolicy.failureReason(paths),
        ])
    }
}
