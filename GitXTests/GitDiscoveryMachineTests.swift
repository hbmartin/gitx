import Foundation
@testable import GitX
import XCTest

/// Git discovery's state machine on its own, with no processes, clocks or
/// threads: each test feeds it events and checks what it decides. The
/// suites that drive `GitBinaryDiscovery` cover the same rules end to end.
final class GitDiscoveryMachineTests: XCTestCase {
    private typealias Machine = GitDiscoveryMachine<String, String>

    private let older = GitBinarySelection(path: "/older", version: "2.39.5")
    private let newer = GitBinarySelection(path: "/newer", version: "2.54.0")

    func testAPreferenceIsValidatedOnceUntilItChanges() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        XCTAssertNil(machine.validation)

        XCTAssertEqual(start(&machine, "/older").launched?.generation, 1)
        let probe = run(&machine, generation: 1)
        XCTAssertTrue(machine.attach("first probe", id: probe, generation: 1))
        XCTAssertNil(start(&machine, "/older").launched, "The running validation already covers it")

        let replacement = start(&machine, "/newer").launched
        XCTAssertEqual(replacement?.generation, 2)
        XCTAssertEqual(replacement?.superseded, "first probe", "The replaced validation's probe is cancelled")
        XCTAssertFalse(machine.attach("late probe", id: probe, generation: 1), "A replaced validation's probe is not kept")
        XCTAssertTrue(machine.isValidating(2))
        XCTAssertFalse(machine.isValidating(1))
    }

    func testCandidatesSearchEverywhereUntilAGitIsSelected() {
        let machine = Machine(gitPathVariable: "/env/git", locations: ["/opt/homebrew/bin/git", "\n"])
        let search: [GitDiscoveryCandidate] = [
            .executable("/env/git"), .lookup("/usr/bin/which", ["git"]), .executable("/opt/homebrew/bin/git"),
            .lookup("/usr/bin/xcrun", ["-f", "git"]),
        ]

        XCTAssertEqual(machine.candidates(preference: "/preferred/git\n", hasSelection: false), [.executable("/preferred/git\n")] + search)
        XCTAssertEqual(machine.candidates(preference: "/preferred/git", hasSelection: true), [.executable("/preferred/git")],
                       "With a Git selected, only the preference is tried")
        XCTAssertEqual(machine.candidates(preference: "\r\n", hasSelection: true), search, "An empty preference means automatic discovery")
        XCTAssertEqual(machine.candidates(preference: nil, hasSelection: false), search)
        XCTAssertEqual(GitDiscoveryCandidate.executable("/git\n").arguments, ["--version"])
        XCTAssertEqual(GitDiscoveryCandidate.lookup("/usr/bin/which", ["git"]).path, "/usr/bin/which")
    }

    func testOnlyTheOutcomeARetryNamesStartsAgain() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        start(&machine, "/older")
        settle(&machine, .temporarilyUnavailable, generation: 1, preference: "/older")
        XCTAssertNil(start(&machine, "/older").launched)
        XCTAssertEqual(start(&machine, "/older", retryingFailure: true).launched?.generation, 2,
                       "Without a selection, a failure retry starts again")

        settle(&machine, .temporarilyUnavailable, generation: 2, preference: "/older")
        XCTAssertEqual(start(&machine, "/older", retryingTemporary: true).launched?.generation, 3)
        settle(&machine, .success(older), generation: 3, preference: "/older")
        XCTAssertNil(start(&machine, "/older", retryingFailure: true, retryingTemporary: true).launched,
                     "Nothing failed: Git is selected and the outcome was not temporary")
    }

    func testARefusalIsRetriedOnlyForThePreferenceItRefused() {
        var machine = acceptedMachine()
        start(&machine, "/newer")
        machine.noteRefusal(of: "/newer", incompatibility: "widgets", generation: 2)
        let refusal = settle(&machine, .exhausted, generation: 2, preference: "/newer")
        XCTAssertEqual(refusal?.rejected, "/newer")
        XCTAssertEqual(refusal?.rejectionReason, "widgets")
        XCTAssertEqual(refusal?.shouldNotify, true)
        XCTAssertEqual(machine.refusedPreference, "/newer")

        XCTAssertNil(start(&machine, "/newer").launched)
        XCTAssertEqual(start(&machine, "/newer", retryingRefusal: true).launched?.generation, 3)
        settle(&machine, .success(newer), generation: 3, preference: "/newer")
        XCTAssertNil(machine.refusedPreference)
        XCTAssertNil(start(&machine, "/newer", retryingRefusal: true).launched, "Nothing is refused any more")
    }

    /// A repository that closes while a validation runs may be what that
    /// validation's check saw, so a refusal it reaches is retried at once,
    /// and only the retry's outcome is shown.
    func testACloseDuringValidationRetriesTheRefusalItReaches() {
        var machine = acceptedMachine()
        start(&machine, "/newer")
        let close = start(&machine, "/newer", retryingRefusal: true)
        XCTAssertNil(close.launched)
        XCTAssertTrue(close.closeNoted)
        XCTAssertEqual(machine.validation?.closeArrived, true)

        machine.noteRefusal(of: "/newer", incompatibility: "widgets", generation: 2)
        let refusal = settle(&machine, .exhausted, generation: 2, preference: "/newer")
        XCTAssertEqual(refusal?.retryAfterClose, true)
        XCTAssertEqual(refusal?.shouldNotify, false)

        XCTAssertEqual(start(&machine, "/newer", retryingRefusal: true).launched?.generation, 3)
        XCTAssertEqual(machine.validation?.closeArrived, false, "A new validation starts after the close")
        XCTAssertTrue(start(&machine, "/newer", retryingRefusal: true).closeNoted)
        let switched = settle(&machine, .success(newer), generation: 3, preference: "/newer")
        XCTAssertEqual(switched?.retryAfterClose, false, "Nothing was refused, so nothing is retried")
        XCTAssertEqual(switched?.shouldNotify, true)
    }

    /// A validation that times out or is temporarily unavailable says
    /// nothing about the open repositories, so the refusal it set out to
    /// revisit stands; one that runs to the end decides it.
    func testOnlyAFinishedValidationClearsARefusal() {
        var machine = acceptedMachine()
        start(&machine, "/newer")
        machine.noteRefusal(of: "/newer", incompatibility: "widgets", generation: 2)
        settle(&machine, .exhausted, generation: 2, preference: "/newer")

        for (generation, outcome) in [(UInt(3), GitBinaryDiscoveryOutcome.timedOut), (4, .temporarilyUnavailable)] {
            start(&machine, "/newer", retryingRefusal: true)
            let unfinished = settle(&machine, outcome, generation: generation, preference: "/newer")
            XCTAssertNil(unfinished?.rejected)
            XCTAssertEqual(machine.refusedPreference, "/newer", "\(outcome) keeps the refusal")
        }

        start(&machine, "/newer", retryingRefusal: true)
        settle(&machine, .exhausted, generation: 5, preference: "/newer")
        XCTAssertNil(machine.refusedPreference)
    }

    /// A refusal noted while the check goes on to name other repositories
    /// still stands when the validation then runs out of time.
    func testARefusalNotedBeforeATimeoutStands() {
        var machine = acceptedMachine()
        start(&machine, "/newer")
        machine.noteRefusal(of: "/newer", incompatibility: "widgets", generation: 2)
        let timedOut = settle(&machine, .success(newer), generation: 2, preference: "/newer", now: 31)

        XCTAssertEqual(machine.selection, older, "Past the deadline nothing is adopted")
        XCTAssertEqual(timedOut?.rejected, "/newer")
        XCTAssertEqual(timedOut?.rejectionReason, "widgets")
        XCTAssertEqual(machine.refusedPreference, "/newer")
        guard case let .settled(outcome, _) = machine.phase else { return XCTFail("Validation settles") }
        XCTAssertEqual(outcome, .timedOut)
    }

    /// When automatic discovery finds a Git an open repository can't use,
    /// its refusal goes under the marker "", so that closing the repository
    /// retries automatic discovery.
    func testAutomaticDiscoveryRefusesUnderTheEmptyMarker() {
        var machine = acceptedMachine(preference: nil)
        start(&machine, "")
        machine.noteRefusal(of: "/a", incompatibility: "widgets", generation: 2)
        XCTAssertEqual(machine.validation?.refusal, .init(rejected: "", reason: "widgets", candidate: "/a"))
        machine.noteRefusal(of: "/b", incompatibility: "gadgets", generation: 2)
        XCTAssertEqual(machine.validation?.refusal?.candidate, "/a", "The first Git refused is the one named")
        machine.noteRefusal(of: "/a", incompatibility: "widgets and gadgets", generation: 2)
        XCTAssertEqual(machine.validation?.refusal?.reason, "widgets and gadgets", "Its later, fuller reason replaces the first")
        machine.noteRefusal(of: "/c", incompatibility: nil, generation: 2)
        machine.noteRefusal(of: "/a", incompatibility: "stale", generation: 1)
        XCTAssertEqual(machine.validation?.refusal?.reason, "widgets and gadgets")

        let refusal = settle(&machine, .exhausted, generation: 2, preference: "")
        XCTAssertEqual(refusal?.rejected, "")
        XCTAssertEqual(machine.refusedPreference, "")
        XCTAssertEqual(start(&machine, "", retryingRefusal: true).launched?.generation, 3)
        machine.noteRefusal(of: "/a", incompatibility: "widgets", generation: 3)
        let replaced = settle(&machine, .success(newer), generation: 3, preference: "")
        XCTAssertNil(replaced?.rejected, "Another Git found automatically replaced the one refused")
        XCTAssertNil(machine.refusedPreference)
    }

    /// With a Git selected, automatic discovery that ran a Git yet found
    /// none to use reports the automatic marker, so the presenter warns.
    func testAutomaticDiscoveryThatFindsNoBetterGitIsReported() {
        var machine = acceptedMachine(preference: nil)
        start(&machine, "")
        XCTAssertEqual(probe(&machine, .output("/older"), generation: 2), .advance)
        let ended = settle(&machine, .exhausted, generation: 2, preference: "")
        XCTAssertEqual(ended?.rejected, "")
        XCTAssertNil(ended?.rejectionReason)
        XCTAssertEqual(ended?.shouldNotify, true)
        XCTAssertNil(machine.refusedPreference, "Without a reason, nothing is held back")
    }

    func testProbeResultsDecideWhatComesNext() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        start(&machine, "/preferred\n")

        XCTAssertEqual(probe(&machine, .busy, generation: 1), .end(.temporarilyUnavailable))
        XCTAssertEqual(probe(&machine, .cancelled(started: true), generation: 1), .end(.temporarilyUnavailable))
        XCTAssertEqual(probe(&machine, .timedOut(started: false), generation: 1), .end(.temporarilyUnavailable))
        XCTAssertEqual(machine.validation?.probeTimedOut, true)
        XCTAssertEqual(machine.validation?.executionBegan, false, "A probe that never began says nothing about the Git")
        settle(&machine, .temporarilyUnavailable, generation: 1, preference: "/preferred\n")

        start(&machine, "/preferred\n", retryingFailure: true)
        XCTAssertEqual(probe(&machine, .output("git version 2.54.0"), generation: 2),
                       .validate(path: "/preferred\n", output: "git version 2.54.0", deadline: 30))
        XCTAssertEqual(machine.validation?.executedPaths, ["/preferred"])
        XCTAssertEqual(machine.validation?.paths, ["/preferred"])
        settle(&machine, .exhausted, generation: 2, preference: "/preferred\n")

        start(&machine, "/preferred\n", retryingFailure: true)
        XCTAssertEqual(probe(&machine, .timedOut(started: true), generation: 3), .advance)
        XCTAssertEqual(machine.validation?.refusal, .init(rejected: "/preferred", reason: nil, candidate: "/preferred"),
                       "A Git that began but never answered is refused")
        XCTAssertEqual(machine.validation?.executionBegan, true)
    }

    func testALookupQueuesTheGitItPrints() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        start(&machine, nil)

        XCTAssertEqual(probe(&machine, .output("/found/git\n"), generation: 1), .advance)
        XCTAssertEqual(machine.validation?.candidates.first, .executable("/found/git"))
        XCTAssertEqual(probe(&machine, .output("git version 2.54.0"), generation: 1),
                       .validate(path: "/found/git", output: "git version 2.54.0", deadline: 30))
        XCTAssertEqual(probe(&machine, .output("\n"), generation: 1), .advance, "xcrun printed nothing usable")
        XCTAssertTrue(machine.validation?.candidates.isEmpty == true)
        XCTAssertEqual(machine.nextProbe(generation: 1, preference: nil, now: 1, probeBudget: 5, id: UUID()), .end(.exhausted))

        start(&machine, "/other")
        XCTAssertEqual(probe(&machine, .timedOut(started: true), generation: 2, candidateAt: 1), .advance,
                       "A lookup that timed out queues nothing")
        XCTAssertEqual(machine.validation?.refusal, nil)
    }

    /// An executable that already ran is not probed again within the same
    /// validation, but a lookup always runs: it may print a different Git.
    func testAnExecutableRunsOnceButALookupAlwaysRuns() {
        var machine = Machine(gitPathVariable: nil, locations: ["/usr/bin/xcrun", "/opt/git"])
        start(&machine, nil)
        // which → /opt/git, ahead of the same location later in the list.
        XCTAssertEqual(probe(&machine, .output("/opt/git"), generation: 1), .advance)
        XCTAssertEqual(probe(&machine, .output("git version 2.0"), generation: 1), .validate(path: "/opt/git", output: "git version 2.0", deadline: 30))
        // xcrun as an executable, then /opt/git again is skipped.
        XCTAssertEqual(probe(&machine, .output("not git"), generation: 1), .validate(path: "/usr/bin/xcrun", output: "not git", deadline: 30))
        guard case let .run(lookup, _, _) = machine.nextProbe(generation: 1, preference: nil, now: 1, probeBudget: 5, id: UUID()) else {
            return XCTFail("The xcrun lookup still runs")
        }
        XCTAssertEqual(lookup, .lookup("/usr/bin/xcrun", ["-f", "git"]))
        XCTAssertEqual(machine.validation?.paths, ["/opt/git", "/usr/bin/xcrun"])
    }

    func testAValidationEndsWhenItsCandidatesTimeOrPreferenceRunOut() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        start(&machine, "/preferred", deadline: 30)
        XCTAssertEqual(machine.nextProbe(generation: 1, preference: "/changed", now: 1, probeBudget: 5, id: UUID()), .end(.exhausted))
        XCTAssertEqual(machine.nextProbe(generation: 1, preference: "/preferred", now: 30, probeBudget: 5, id: UUID()), .end(.exhausted))
        XCTAssertEqual(machine.nextProbe(generation: 7, preference: "/preferred", now: 1, probeBudget: 5, id: UUID()), .end(.exhausted))

        let id = UUID()
        XCTAssertEqual(machine.nextProbe(generation: 1, preference: "/preferred", now: 27, probeBudget: 5, id: id),
                       .run(.executable("/preferred"), id: id, deadline: 30), "No probe outlasts its validation")
        XCTAssertEqual(machine.probeFinished(.timedOut(started: false), of: .executable("/preferred"), generation: 1, id: id, preference: "/preferred"),
                       .end(.temporarilyUnavailable))
        XCTAssertEqual(machine.nextProbe(generation: 1, preference: "/preferred", now: 30, probeBudget: 5, id: UUID()), .end(.timedOut),
                       "A validation whose probe timed out ends as a timeout")
    }

    func testProbesOfAnEndedOrReplacedValidationAreIgnored() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        start(&machine, "/older")
        let stale = run(&machine, generation: 1)
        XCTAssertEqual(machine.probeFinished(.busy, of: .executable("/older"), generation: 1, id: UUID(), preference: "/older"), .superseded,
                       "Only the current probe counts")
        XCTAssertEqual(machine.probeFinished(.busy, of: .executable("/older"), generation: 1, id: stale, preference: "/newer"), .preferenceChanged)

        start(&machine, "/newer")
        XCTAssertEqual(machine.probeFinished(.output("git version 2.54.0"), of: .executable("/older"), generation: 1, id: stale, preference: "/newer"),
                       .superseded)
        XCTAssertNil(settle(&machine, .success(older), generation: 1, preference: "/older"))
        XCTAssertNil(settle(&machine, .success(newer), generation: 2, preference: "/changed"), "Settling needs the preference it validated")
        XCTAssertNil(machine.selection)
    }

    func testSettlingPublishesTheOutcomeToEveryWaiter() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        start(&machine, "/newer")
        _ = run(&machine, generation: 1)
        XCTAssertNil(machine.wait(id: UUID(), deadline: 30, reply: "first"))
        XCTAssertNil(machine.wait(id: UUID(), deadline: 30, reply: "second"))

        let failure = settle(&machine, .exhausted, generation: 1, preference: "/newer", finishedAt: 4)
        XCTAssertEqual(failure?.waiters.map(\.reply), ["first", "second"])
        XCTAssertEqual(failure?.error?.code, 1)
        XCTAssertEqual(failure?.timeoutError.code, 2)
        XCTAssertEqual(failure?.finishedAt, 4)
        XCTAssertEqual(failure?.shouldNotify, false, "Nothing was found or refused")
        XCTAssertTrue(machine.waiters.isEmpty)
        guard case let .settled(outcome, paths) = machine.phase else { return XCTFail("Validation settles") }
        XCTAssertEqual(outcome, .exhausted)
        XCTAssertEqual(paths, ["/newer"])

        start(&machine, "/newer", retryingFailure: true)
        let success = settle(&machine, .success(newer), generation: 2, preference: "/newer")
        XCTAssertEqual(success?.selection, newer)
        XCTAssertNil(success?.error)
        XCTAssertEqual(success?.shouldNotify, true)
        XCTAssertEqual(machine.selection, newer)
    }

    func testAcceptingAGitReplacesAnyValidation() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        start(&machine, "/older")
        let probe = run(&machine, generation: 1)
        XCTAssertTrue(machine.attach("probe", id: probe, generation: 1))
        machine.noteRefusal(of: "/older", incompatibility: "widgets", generation: 1)
        XCTAssertNil(machine.wait(id: UUID(), deadline: 30, reply: "waiter"))
        start(&machine, "/older", retryingRefusal: true)

        let accepted = machine.accept(newer, preference: "/older", finishedAt: 2)
        XCTAssertEqual(accepted.generation, 2)
        XCTAssertEqual(accepted.probe, "probe")
        XCTAssertEqual(accepted.waiters.map(\.reply), ["waiter"])
        XCTAssertEqual(accepted.selection, newer)
        XCTAssertTrue(accepted.shouldNotify)
        XCTAssertFalse(accepted.retryAfterClose, "The close noted for the replaced validation goes with it")
        XCTAssertNil(machine.validation)
        XCTAssertNil(machine.refusedPreference)
        XCTAssertEqual(machine.preference, "/older")
        XCTAssertNil(machine.accept(newer, preference: nil, finishedAt: 3).probe)
    }

    func testAWaiterIsAnsweredAtOnceUnlessAValidationRuns() {
        var machine = Machine(gitPathVariable: nil, locations: [])
        XCTAssertEqual(machine.wait(id: UUID(), deadline: 30, reply: "idle")?.error?.code, 1)
        XCTAssertEqual(machine.availabilityError?.code, 3, "Before discovery starts, Git is not ready")

        start(&machine, "/newer")
        _ = run(&machine, generation: 1)
        let waiter = UUID()
        XCTAssertNil(machine.wait(id: waiter, deadline: 30, reply: "waiting"))
        XCTAssertEqual(machine.availabilityError?.code, 3, "While validation runs, Git is not ready")
        let expired = machine.expireWaiter(waiter)
        XCTAssertEqual(expired?.reply, "waiting")
        XCTAssertEqual(expired?.error.code, 2)
        XCTAssertTrue(expired?.error.localizedFailureReason?.contains("/newer") == true)
        XCTAssertNil(machine.expireWaiter(waiter), "A waiter expires once")

        settle(&machine, .temporarilyUnavailable, generation: 1, preference: "/newer")
        XCTAssertEqual(machine.wait(id: UUID(), deadline: 30, reply: "late")?.error?.code, 3)
        XCTAssertEqual(machine.availabilityError?.code, 3)
        start(&machine, "/newer", retryingTemporary: true)
        XCTAssertNil(machine.wait(id: waiter, deadline: 30, reply: "again"))
        settle(&machine, .exhausted, generation: 2, preference: "/newer")
        XCTAssertNil(machine.expireWaiter(UUID()))
        XCTAssertEqual(machine.availabilityError?.code, 1)

        start(&machine, "/newer", retryingFailure: true)
        settle(&machine, .success(newer), generation: 3, preference: "/newer")
        XCTAssertEqual(machine.wait(id: UUID(), deadline: 30, reply: "ready")?.selection, newer)
        XCTAssertNil(machine.availabilityError)
    }

    func testReferencedPathsCoverTheSelectionAndEverythingTheValidationHolds() {
        var machine = acceptedMachine()
        XCTAssertEqual(machine.referencedExecutablePaths, ["/older"])
        start(&machine, "/newer")
        XCTAssertEqual(machine.referencedExecutablePaths, ["/older", "/newer", "/newer"])
        _ = run(&machine, generation: 2)
        XCTAssertEqual(machine.referencedExecutablePaths, ["/older", "/newer", "/newer"], "Tried, or still to try")
    }

    // MARK: Helpers

    /// A machine whose `older` Git was accepted, as after launch.
    private func acceptedMachine(preference: String? = "/older") -> Machine {
        var machine = Machine(gitPathVariable: nil, locations: [])
        _ = machine.accept(older, preference: preference, finishedAt: 0)
        return machine
    }

    @discardableResult
    private func start(
        _ machine: inout Machine,
        _ preference: String?,
        retryingFailure: Bool = false,
        retryingTemporary: Bool = false,
        retryingRefusal: Bool = false,
        deadline: TimeInterval = 30
    ) -> Machine.Start {
        machine.start(preference: preference, retryingFailure: retryingFailure, retryingTemporary: retryingTemporary,
                      retryingRefusal: retryingRefusal, deadline: deadline)
    }

    /// Starts the next probe of validation `generation` and returns its id.
    private func run(_ machine: inout Machine, generation: UInt) -> UUID {
        let id = UUID()
        _ = machine.nextProbe(generation: generation, preference: machine.preference, now: 1, probeBudget: 5, id: id)
        return id
    }

    /// Runs the validation's next candidate and reports `result` for it.
    /// `candidateAt` skips that many candidates first.
    private func probe(_ machine: inout Machine, _ result: GitDiscoveryProbeResult, generation: UInt, candidateAt skip: Int = 0) -> Machine.ProbeStep {
        for _ in 0 ..< skip {
            _ = run(&machine, generation: generation)
        }
        let id = UUID()
        guard case let .run(candidate, _, _) = machine.nextProbe(generation: generation, preference: machine.preference, now: 1, probeBudget: 5, id: id) else {
            XCTFail("No candidate is left to probe")
            return .superseded
        }
        return machine.probeFinished(result, of: candidate, generation: generation, id: id, preference: machine.preference)
    }

    @discardableResult
    private func settle(
        _ machine: inout Machine,
        _ outcome: GitBinaryDiscoveryOutcome,
        generation: UInt,
        preference: String?,
        now: TimeInterval = 2,
        finishedAt: TimeInterval = 2
    ) -> Machine.Publication? {
        machine.settle(outcome, generation: generation, preference: preference, now: now, finishedAt: finishedAt)
    }
}
