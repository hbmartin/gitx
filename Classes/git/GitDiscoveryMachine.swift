import Foundation

/// A place Git discovery looks for Git: an executable it runs with
/// `--version`, or a command that prints where Git is.
nonisolated enum GitDiscoveryCandidate: Equatable, Sendable {
    case executable(String)
    case lookup(String, [String])

    var path: String {
        switch self {
        case let .executable(path): GitOutputFormatting.normalizedExecutableCandidate(path)
        case let .lookup(path, _): path
        }
    }

    var arguments: [String] {
        switch self {
        case .executable: ["--version"]
        case let .lookup(_, arguments): arguments
        }
    }
}

/// Git discovery's state, and every change to it, without the processes,
/// clocks, threads and callbacks that drive it: `GitBinaryDiscovery` tells
/// it what happened and carries out what it decides. `Probe` is the handle
/// of a running version probe, `Reply` how a waiter is answered.
///
/// Discovery is idle until it first starts. A validation then checks the
/// preferred Git, or looks for one, until it settles with an outcome; a
/// newer validation can replace it at any time, and every event names the
/// validation it belongs to. The selected Git, the waiters and the refused
/// preference outlive each validation.
nonisolated struct GitDiscoveryMachine<Probe: Sendable, Reply: Sendable>: Sendable {
    enum Phase: Sendable {
        /// Discovery has not started.
        case idle
        case validating(Validation)
        /// The last validation ended with `outcome` after trying `attemptedPaths`.
        case settled(GitBinaryDiscoveryOutcome, attemptedPaths: [String])
    }

    /// A Git that a validation refused.
    struct Refusal: Equatable, Sendable {
        /// What the refusal names: the preferred Git, or "" when an open
        /// repository refused the Git that automatic discovery found.
        let rejected: String
        /// Why an open repository cannot use the Git, or nil when it is not
        /// a usable Git at all.
        let reason: String?
        /// The candidate refused.
        let candidate: String
    }

    /// One validation of the preference, from its start until it settles.
    struct Validation: Sendable {
        let generation: UInt
        let preference: String?
        let deadline: TimeInterval
        var candidates: [GitDiscoveryCandidate]
        /// The executables tried, in order, for a failure's explanation.
        var paths: [String] = []
        var refusal: Refusal?
        var probeTimedOut = false
        var probeID: UUID?
        var probe: Probe?
        var executedPaths: Set<String> = []
        var executionBegan = false
        /// A tracked repository closed while this validation ran. Its check
        /// may have seen that repository, so a refusal it reaches is retried
        /// at once.
        var closeArrived = false
    }

    struct Waiter: Sendable {
        let id: UUID
        let deadline: TimeInterval
        let reply: Reply
    }

    /// What a settled validation, or an accepted Git, tells the app.
    struct Publication: Sendable {
        let generation: UInt
        let preference: String?
        let selection: GitBinarySelection?
        let rejected: String?
        let rejectionReason: String?
        let waiters: [Waiter]
        let error: NSError?
        let timeoutError: NSError
        let finishedAt: TimeInterval
        /// The probe still running, to cancel.
        let probe: Probe?
        let shouldNotify: Bool
        /// A repository closed during the validation that this refusal ends.
        let retryAfterClose: Bool
    }

    struct Start: Sendable {
        /// The new validation's generation and the probe of the validation
        /// it replaced, or nil when nothing started.
        let launched: (generation: UInt, superseded: Probe?)?
        /// A repository's close was noted for the running validation.
        let closeNoted: Bool
    }

    enum NextProbe: Equatable, Sendable {
        case run(GitDiscoveryCandidate, id: UUID, deadline: TimeInterval)
        case end(GitBinaryDiscoveryOutcome)
    }

    enum ProbeStep: Equatable, Sendable {
        /// The probe belongs to a validation that has ended or been replaced.
        case superseded
        /// The preference changed since the validation started.
        case preferenceChanged
        case end(GitBinaryDiscoveryOutcome)
        /// The executable at `path`, as the candidate names it, answered:
        /// check its version, then whether the open repositories can use it,
        /// before `deadline`.
        case validate(path: String, output: String?, deadline: TimeInterval)
        case advance
    }

    private(set) var generation: UInt = 0
    /// The preference the latest validation started for.
    private(set) var preference: String?
    private(set) var selection: GitBinarySelection?
    private(set) var phase = Phase.idle
    private(set) var waiters: [Waiter] = []
    /// The preference, normalized, that an open repository last kept from
    /// replacing the active Git, or "" for automatic discovery, until a
    /// validation ends without refusing it.
    private(set) var refusedPreference: String?
    let gitPathVariable: String?
    let locations: [String]

    init(gitPathVariable: String?, locations: [String]) {
        self.gitPathVariable = gitPathVariable
        self.locations = locations
    }

    var validation: Validation? {
        if case let .validating(validation) = phase {
            validation
        } else {
            nil
        }
    }

    func isValidating(_ generation: UInt) -> Bool {
        validation?.generation == generation
    }

    /// One snapshot of every executable discovery holds on to: the selected
    /// Git and what the running validation has tried or will try.
    var referencedExecutablePaths: [String] {
        [selection?.path, validation?.preference].compactMap(\.self)
            + (validation?.paths ?? [])
            + (validation?.candidates.map(\.path) ?? [])
    }

    /// Why no Git is available now, without starting or waiting for discovery.
    var availabilityError: NSError? {
        guard selection == nil else { return nil }
        guard case let .settled(outcome, paths) = phase else { return GitBinaryDiscoveryPolicy.pendingError }
        return outcome.unavailableError(paths: paths)
    }

    /// How `refusedPreference` names `preference`: normalized, or empty for
    /// automatic discovery.
    static func refusalKey(_ preference: String?) -> String {
        preference.map(GitOutputFormatting.normalizedExecutableCandidate) ?? ""
    }

    /// Where to look for Git: the preference alone once a Git is selected,
    /// otherwise every known place after it.
    func candidates(preference requested: String?, hasSelection: Bool) -> [GitDiscoveryCandidate] {
        var result: [GitDiscoveryCandidate] = []
        if let requested, !GitOutputFormatting.normalizedExecutableCandidate(requested).isEmpty {
            result.append(.executable(requested))
            if hasSelection {
                return result
            }
        }
        if let gitPathVariable {
            result.append(.executable(gitPathVariable))
        }
        result.append(.lookup("/usr/bin/which", ["git"]))
        result += locations.map(GitDiscoveryCandidate.executable)
        result.append(.lookup("/usr/bin/xcrun", ["-f", "git"]))
        return result.filter { !$0.path.isEmpty }
    }

    // MARK: Events

    /// Starts validating `requested` unless a validation of it has run and
    /// nothing asks to retry it. A retry of a refusal while a validation runs
    /// marks that validation instead.
    mutating func start(
        preference requested: String?,
        retryingFailure: Bool,
        retryingTemporary: Bool,
        retryingRefusal: Bool,
        deadline: TimeInterval
    ) -> Start {
        let retry: Bool
        var closeNoted = false
        switch phase {
        case .idle:
            retry = true
        case var .validating(running):
            retry = false
            if retryingRefusal {
                running.closeArrived = true
                phase = .validating(running)
                closeNoted = true
            }
        case let .settled(outcome, _):
            retry = (retryingTemporary && outcome.isTemporary) || (retryingFailure && selection == nil)
                || (retryingRefusal && refusedPreference != nil && refusedPreference == Self.refusalKey(requested))
        }
        guard retry || preference != requested else { return Start(launched: nil, closeNoted: closeNoted) }
        let superseded = validation?.probe
        generation &+= 1
        preference = requested
        phase = .validating(Validation(generation: generation, preference: requested, deadline: deadline,
                                       candidates: candidates(preference: requested, hasSelection: selection != nil)))
        return Start(launched: (generation, superseded), closeNoted: closeNoted)
    }

    /// The next candidate validation `generation` probes, as `id`, or how it
    /// ends when none is left, its time is up or the preference changed.
    mutating func nextProbe(generation: UInt, preference current: String?, now: TimeInterval, probeBudget: TimeInterval, id: UUID) -> NextProbe {
        guard var running = validation, running.generation == generation, running.preference == current, now < running.deadline else {
            return .end(validation?.probeTimedOut == true ? .timedOut : .exhausted)
        }
        // An executable that already ran is not run again; a lookup is.
        while let first = running.candidates.first, case .executable = first, running.executedPaths.contains(first.path) {
            running.candidates.removeFirst()
        }
        guard !running.candidates.isEmpty else {
            return .end(running.probeTimedOut ? .timedOut : .exhausted)
        }
        let candidate = running.candidates.removeFirst()
        running.probeID = id
        running.probe = nil
        if case .executable = candidate, !running.paths.contains(candidate.path) {
            running.paths.append(candidate.path)
        }
        phase = .validating(running)
        return .run(candidate, id: id, deadline: min(running.deadline, now + probeBudget))
    }

    /// Keeps `probe` for cancelling if probe `id` is still validation
    /// `generation`'s current one; otherwise the caller cancels it.
    mutating func attach(_ probe: Probe, id: UUID, generation: UInt) -> Bool {
        guard var running = validation, running.generation == generation, running.probeID == id else { return false }
        running.probe = probe
        phase = .validating(running)
        return true
    }

    /// Records what probe `id` of `candidate` found and decides what comes
    /// next. A busy queue, a cancelled probe and a probe that never began are
    /// temporary; an executable that began but timed out is refused.
    mutating func probeFinished(
        _ result: GitDiscoveryProbeResult,
        of candidate: GitDiscoveryCandidate,
        generation: UInt,
        id: UUID,
        preference current: String?
    ) -> ProbeStep {
        guard var running = validation, running.generation == generation, running.probeID == id else { return .superseded }
        guard current == running.preference else { return .preferenceChanged }
        switch result {
        case .busy, .cancelled:
            return .end(.temporarilyUnavailable)
        case let .timedOut(started):
            running.probeTimedOut = true
            guard started else {
                phase = .validating(running)
                return .end(.temporarilyUnavailable)
            }
        case .output:
            break
        }
        running.executionBegan = true
        var output: String?
        if case let .output(value) = result {
            output = value
        }
        switch candidate {
        case .lookup:
            let found = output.map(GitOutputFormatting.normalizedExecutableCandidate) ?? ""
            if !found.isEmpty {
                running.candidates.insert(.executable(found), at: 0)
            }
            phase = .validating(running)
            return .advance
        case let .executable(path):
            running.executedPaths.insert(candidate.path)
            phase = .validating(running)
            if case .output = result {
                return .validate(path: path, output: output, deadline: running.deadline)
            }
            noteRefusal(of: candidate.path, incompatibility: nil, generation: generation)
            return .advance
        }
    }

    /// Notes that validation `generation` refused the candidate at `path`,
    /// because of `incompatibility` when an open repository cannot use it.
    /// A refusal noted before the validation times out still stands then, so
    /// closing the repository retries the switch.
    mutating func noteRefusal(of path: String, incompatibility: String?, generation: UInt) {
        guard var running = validation, running.generation == generation else { return }
        if running.preference.map(GitOutputFormatting.normalizedExecutableCandidate) == path {
            running.refusal = Refusal(rejected: path, reason: incompatibility, candidate: path)
        } else if let incompatibility, Self.refusalKey(running.preference).isEmpty,
                  running.refusal == nil || running.refusal?.candidate == path
        {
            // Automatic discovery found a Git that an open repository
            // cannot use. Its refusal, under the automatic marker "",
            // lets closing the repository retry automatic discovery.
            running.refusal = Refusal(rejected: "", reason: incompatibility, candidate: path)
        }
        phase = .validating(running)
    }

    /// Ends validation `generation` with `outcome`, or with a timeout once
    /// its deadline has passed, unless it has been replaced or the
    /// preference has changed since it started.
    mutating func settle(
        _ outcome: GitBinaryDiscoveryOutcome,
        generation: UInt,
        preference requested: String?,
        now: TimeInterval,
        finishedAt: TimeInterval
    ) -> Publication? {
        guard let running = validation, running.generation == generation, running.preference == requested else { return nil }
        let final = now >= running.deadline ? .timedOut : outcome
        let refused = running.refusal?.rejected
        let rejected: String?
        switch final {
        case let .success(found):
            selection = found
            // Another automatic candidate replaced the one refused.
            rejected = refused?.isEmpty == true ? nil : refused
        case .exhausted, .timedOut:
            if let refused {
                rejected = refused
            } else if running.executionBegan, selection != nil,
                      running.preference.map(GitOutputFormatting.normalizedExecutableCandidate)?.isEmpty ?? true
            {
                rejected = ""
            } else {
                rejected = nil
            }
        case .temporarilyUnavailable:
            rejected = refused
        }
        phase = .settled(final, attemptedPaths: running.paths)
        let rejectionReason = rejected != nil && rejected == refused ? running.refusal?.reason : nil
        // A validation that could not run to the end says nothing about the
        // open repositories, so a refusal of the same preference stands.
        let undecided = running.refusal == nil && rejectionReason == nil && (final.isTemporary || final.isTimeout)
            && refusedPreference == Self.refusalKey(running.preference)
        if !undecided {
            refusedPreference = rejectionReason == nil ? nil : rejected
        }
        // A repository that closed during this validation may be what its
        // refusal names: try again at once, and show only that outcome.
        let retryAfterClose = running.closeArrived && refusedPreference != nil
        return Publication(generation: generation, preference: requested, selection: selection, rejected: rejected,
                           rejectionReason: rejectionReason, waiters: takeWaiters(),
                           error: selection == nil ? final.unavailableError(paths: running.paths) : nil,
                           timeoutError: GitBinaryDiscoveryOutcome.timedOut.unavailableError(paths: running.paths),
                           finishedAt: finishedAt, probe: running.probe,
                           shouldNotify: (rejected != nil || final.isSuccess) && !retryAfterClose, retryAfterClose: retryAfterClose)
    }

    /// Makes `found` the selected Git at once, replacing any validation.
    mutating func accept(_ found: GitBinarySelection, preference requested: String?, finishedAt: TimeInterval) -> Publication {
        let probe = validation?.probe
        generation &+= 1
        preference = requested
        selection = found
        phase = .settled(.success(found), attemptedPaths: [])
        refusedPreference = nil
        return Publication(generation: generation, preference: requested, selection: found, rejected: nil, rejectionReason: nil,
                           waiters: takeWaiters(), error: nil,
                           timeoutError: GitBinaryDiscoveryOutcome.timedOut.unavailableError(paths: [found.path]),
                           finishedAt: finishedAt, probe: probe, shouldNotify: true, retryAfterClose: false)
    }

    /// Answers at once with the selected Git, or with why there is none when
    /// no validation runs; otherwise `reply` waits for the validation.
    mutating func wait(id: UUID, deadline: TimeInterval, reply: Reply) -> (selection: GitBinarySelection?, error: NSError?)? {
        if let selection {
            return (selection, nil)
        }
        switch phase {
        case .validating:
            waiters.append(Waiter(id: id, deadline: deadline, reply: reply))
            return nil
        case let .settled(outcome, paths):
            return (nil, outcome.unavailableError(paths: paths))
        case .idle:
            return (nil, GitBinaryDiscoveryOutcome.exhausted.unavailableError(paths: []))
        }
    }

    /// Takes out waiter `id` if it still waits, with the timeout it gets.
    mutating func expireWaiter(_ id: UUID) -> (reply: Reply, error: NSError)? {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
        let waiter = waiters.remove(at: index)
        // Settling answers every waiter, so one still here belongs to the
        // running validation.
        return (waiter.reply, GitBinaryDiscoveryOutcome.timedOut.unavailableError(paths: validation?.paths ?? []))
    }

    private mutating func takeWaiters() -> [Waiter] {
        defer { waiters.removeAll() }
        return waiters
    }
}

extension GitBinaryDiscoveryOutcome {
    /// Why no Git is available after an outcome other than success.
    nonisolated func unavailableError(paths: [String]) -> NSError {
        if isTemporary {
            return NSError(domain: "PBGitBinaryErrorDomain", code: 3, userInfo: [
                NSLocalizedDescriptionKey: NSLocalizedString("Git executable validation is temporarily unavailable", comment: "Git probe congestion"),
                NSLocalizedFailureReasonErrorKey: NSLocalizedString(
                    "Validation was cancelled or all probe slots are busy. Try again when pending work finishes.",
                    comment: "Git probe congestion"
                ),
            ])
        }
        return NSError(domain: "PBGitBinaryErrorDomain", code: isTimeout ? 2 : 1, userInfo: [
            NSLocalizedDescriptionKey: GitBinaryDiscoveryPolicy.failureDescription,
            NSLocalizedFailureReasonErrorKey: (isTimeout ? "Git executable validation timed out.\n" : "") + GitBinaryDiscoveryPolicy.failureReason(paths),
        ])
    }
}
