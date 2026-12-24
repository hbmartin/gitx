import AppKit
@testable import GitX
import ObjectiveGit
import Synchronization
import XCTest

final class GitBinaryReliabilityTests: XCTestCase {
    func testFlowPrefersConfiguredGitAndFallsBackToSystemGit() {
        let configured = "/Applications/Custom Git/bin/git"
        XCTAssertEqual(GitBinaryDiscoveryPolicy.flowExecutableURL(configuredPath: configured).path, configured)
        XCTAssertEqual(GitBinaryDiscoveryPolicy.flowExecutableURL(configuredPath: nil).path, "/usr/bin/git")
    }

    /// Counts selection deliveries. Swift 6.2 rejects a local `Mutex` captured
    /// by the `@MainActor` `selectionDidChange` closure as sending it into
    /// another region; a shared reference is not sent.
    private final class DeliveryCounter: Sendable {
        private let count = Mutex(0)

        var value: Int {
            count.withLock { $0 }
        }

        func record() {
            count.withLock { $0 += 1 }
        }
    }

    func testAvailabilityErrorSnapshotDoesNotStartDiscoveryAndPreservesASettledFailure() {
        let fixture = Fixture()
        let discovery = fixture.discovery()
        XCTAssertEqual(discovery.currentAvailabilityError?.domain, "PBGitBinaryErrorDomain")
        XCTAssertEqual(discovery.currentAvailabilityError?.code, 3)
        XCTAssertEqual(discovery.currentAvailabilityError?.localizedDescription, "Git is not ready")
        XCTAssertTrue(fixture.state.withLock { $0.calls.isEmpty })
        let finished = expectation(description: "Exhaustion publishes its original failure")
        discovery.whenAvailable { path, error in
            XCTAssertNil(path)
            XCTAssertEqual(error?.code, 1)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(discovery.currentAvailabilityError?.code, 1)
        let calls = fixture.state.withLock { $0.calls.count }
        _ = discovery.currentAvailabilityError
        XCTAssertEqual(fixture.state.withLock { $0.calls.count }, calls)
    }

    func testAvailabilityErrorSnapshotIsEmptyWhileAValidatedSelectionExists() {
        let fixture = Fixture(preference: "/valid/git", outputs: ["/valid/git": "git version 2.50.1"])
        let discovery = fixture.discovery()
        let ready = expectation(description: "The validated executable remains usable")
        discovery.whenAvailable { path, error in
            XCTAssertEqual(path, "/valid/git")
            XCTAssertNil(error)
            ready.fulfill()
        }
        wait(for: [ready], timeout: 3)
        XCTAssertNil(discovery.currentAvailabilityError)
    }

    #if DEBUG
        /// Records each clock read and whether discovery held its lock for it.
        /// A shared reference, not a local `Mutex`, so the `@MainActor`
        /// completion can capture it under Swift 6.2.
        private final class LockedClockReads: Sendable {
            /// Whether the discovery lock was held when the clock was read.
            struct Read { let locked: Bool }
            private struct State { var owner: GitBinaryDiscovery?; var reads: [Read] = []; var atPublication: [Read] = [] }
            private let state = Mutex(State())

            var timing: GitDiscoveryTiming {
                GitDiscoveryTiming(now: { [self] in
                    let locked = state.withLock { $0.owner }?.isStateLockedForTesting ?? false
                    // Time stands still, so only the order of reads and locks is under test.
                    state.withLock { $0.reads.append(Read(locked: locked)) }
                    return 0
                }, schedule: { _, _ in })
            }

            var settlement: Read? {
                state.withLock { $0.atPublication.last }
            }

            func observe(_ discovery: GitBinaryDiscovery) {
                state.withLock { $0.owner = discovery }
            }

            func notePublication() {
                state.withLock { $0.atPublication = $0.reads }
            }
        }

        /// Discovery settles at the time it reads while holding its lock, so
        /// time that passes before the lock is taken still counts toward the
        /// deadline. A completion that read the clock first could pause across
        /// the deadline, win the lock from the timeout, and publish a success
        /// stamped before the deadline passed.
        func testSettlingReadsTheClockWhileHoldingTheDiscoveryLock() {
            let clock = LockedClockReads()
            // The probe answers only once the waiter has read its own deadline.
            let probeMayAnswer = DispatchSemaphore(value: 0)
            let discovery = GitBinaryDiscovery(preference: { "/valid/git" }, environment: [:], output: { _, _ in
                _ = probeMayAnswer.wait(timeout: .now() + 5)
                return "git version 2.50.1"
            }, locations: [], timing: clock.timing)
            clock.observe(discovery)
            let ready = expectation(description: "The preference is validated")
            discovery.whenAvailable { path, error in
                XCTAssertEqual(path, "/valid/git")
                XCTAssertNil(error)
                clock.notePublication()
                ready.fulfill()
            }
            probeMayAnswer.signal()
            wait(for: [ready], timeout: 5)
            XCTAssertEqual(clock.settlement?.locked, true, "The read that settles validation must be made under the discovery lock")
        }
    #endif

    private final nonisolated class Clock: Sendable {
        struct Job: Sendable { let deadline: TimeInterval; let action: @Sendable () -> Void }
        struct State { var now: TimeInterval = 0; var jobs: [Job] = [] }
        let state = Mutex(State())
        var timing: GitDiscoveryTiming {
            GitDiscoveryTiming(now: { self.state.withLock { $0.now } }, schedule: { delay, action in
                self.state.withLock { $0.jobs.append(Job(deadline: $0.now + delay, action: action)) }
            })
        }

        func elapse(_ duration: TimeInterval) {
            state.withLock { $0.now += duration }
        }

        func advance(_ duration: TimeInterval) {
            elapse(duration)
            while true {
                let actions = state.withLock { state -> [@Sendable () -> Void] in
                    let due = state.jobs.filter { $0.deadline <= state.now }
                    state.jobs.removeAll { $0.deadline <= state.now }
                    return due.map(\.action)
                }
                if actions.isEmpty {
                    return
                }
                actions.forEach { $0() }
            }
        }
    }

    private final nonisolated class Fixture: Sendable {
        struct State { var preference: String?; var outputs: [String: String]; var calls: [String] = [] }
        let state: Mutex<State>
        init(preference: String? = nil, outputs: [String: String] = [:]) {
            state = Mutex(State(preference: preference, outputs: outputs))
        }

        func output(_ path: String, _: [String]) -> String? {
            state.withLock { state in state.calls.append(path); return state.outputs[path] }
        }

        func discovery(notify: @escaping @MainActor @Sendable (GitBinarySelection?, String?, String?) -> Void = { _, _, _ in }) -> GitBinaryDiscovery {
            GitBinaryDiscovery(preference: { self.state.withLock { $0.preference } }, environment: [:],
                               output: { self.output($0, $1) }, locations: [], notify: notify)
        }
    }

    func testFailureLocationsContainOnlyNormalizedNonemptyExecutablesInAttemptOrder() {
        let calls = Mutex<[String]>([])
        let logs = Mutex<[String]>([])
        let discovery = GitBinaryDiscovery(preference: { "/configured git\r\n" }, environment: ["GIT_PATH": "\r\n"], output: { path, arguments in
            calls.withLock { $0.append(path + " " + arguments.joined(separator: " ")) }
            return path == "/usr/bin/which" || path == "/usr/bin/xcrun" ? "/looked up/git\r\n" : nil
        }, locations: ["", "/configured git", "/known/git\n", "/known/git", "\r\n"], log: { message in logs.withLock { $0.append(message) } })
        let finished = expectation(description: "Exhaustion lists executable candidates, never lookup tools")
        discovery.whenAvailable { path, error in
            XCTAssertNil(path)
            XCTAssertEqual(error?.localizedFailureReason, "Could not find a git binary version 1.6.0 or higher.\nPlease make sure there is a git binary in one of the following locations:\n\n\t/configured git\n\t/looked up/git\n\t/known/git")
            finished.fulfill()
        }
        wait(for: [finished], timeout: 3)
        let attempts = calls.withLock { $0 }
        XCTAssertFalse(attempts.contains(" --version"), "Known empty candidates must never be launched")
        XCTAssertTrue(attempts.contains("/usr/bin/which git"))
        XCTAssertTrue(attempts.contains("/usr/bin/xcrun -f git"))
        XCTAssertTrue(logs.withLock { $0.contains("[GitDiscovery] Attempt /usr/bin/which arguments=[\"git\"]") })
        XCTAssertTrue(logs.withLock { $0.contains("[GitDiscovery] Attempt /usr/bin/xcrun arguments=[\"-f\", \"git\"]") })
        XCTAssertTrue(attempts.contains("/configured git --version"), "Literal filename spaces survive normalization")
    }

    func testIndependentSynchronousProbesRunWithoutDisplacingDiscovery() {
        for queryingVersion in [false, true] {
            let clock = Clock()
            let entered = expectation(description: "Both workers remain owned")
            entered.expectedFulfillmentCount = 2
            let release = DispatchSemaphore(value: 0)
            defer { release.signal(); release.signal() }
            let calls = Mutex<[String]>([])
            let warnings = Mutex<[String]>([])
            let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
                calls.withLock { $0.append(path) }
                if path.hasPrefix("/occupied") {
                    entered.fulfill(); _ = release.wait(timeout: .now() + 10)
                }
                return .init(output: { ["/configured", "/direct", "/healthy"].contains(path) ? "git version 2.50.1" : nil }, cancel: {})
            })
            for index in 0 ..< 2 {
                runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
            }
            wait(for: [entered], timeout: 3)
            let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: ["/healthy"], timing: clock.timing, runner: runner,
                                               notify: {
                                                   _, rejected, _ in if let rejected {
                                                       warnings.withLock { $0.append(rejected) }
                                                   }
                                               })
            let ready = expectation(description: "Discovery and the independent request both settle")
            discovery.whenAvailable { path, error in XCTAssertNotNil(path); XCTAssertNil(error); ready.fulfill() }
            let scheduled = clock.state.withLock { $0.jobs.count }
            let direct = expectation(description: "Accepted direct probe actually executes")
            DispatchQueue.global().async {
                if queryingVersion {
                    XCTAssertEqual(discovery.version(forPath: "/direct"), "2.50.1")
                } else {
                    XCTAssertTrue(discovery.accept("/direct"))
                }
                direct.fulfill()
            }
            let queued = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in clock.state.withLock { $0.jobs.count > scheduled } }, object: nil)
            wait(for: [queued], timeout: 3)
            release.signal(); release.signal()
            wait(for: [direct, ready], timeout: 3)
            XCTAssertEqual(calls.withLock { $0.filter { $0 == "/direct" }.count }, 1)
            XCTAssertTrue(warnings.withLock { $0.isEmpty }, "An unexecuted preference is not a rejected executable")
        }
    }

    func testPendingProbeAdmissionIsFIFOWithoutCancellingIndependentRequests() {
        let clock = Clock()
        let entered = expectation(description: "Two occupied workers")
        entered.expectedFulfillmentCount = 2
        let first = DispatchSemaphore(value: 0)
        let second = DispatchSemaphore(value: 0)
        defer { first.signal(); second.signal() }
        let calls = Mutex<[String]>([])
        let outcomes = Mutex<[String]>([])
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            calls.withLock { $0.append(path) }
            if path == "/occupied0" {
                entered.fulfill(); _ = first.wait(timeout: .now() + 10)
            }
            if path == "/occupied1" {
                entered.fulfill(); _ = second.wait(timeout: .now() + 10)
            }
            return .init(output: { "git version 2.50.1" }, cancel: {})
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
        }
        wait(for: [entered], timeout: 3)
        let finished = expectation(description: "All queued callers finish once")
        finished.expectedFulfillmentCount = 3
        finished.assertForOverFulfill = true
        for index in 0 ..< 3 {
            runner.run(path: "/waiting\(index)", arguments: [], timeout: 100) { result in
                outcomes.withLock { $0.append(String(describing: result)) }; finished.fulfill()
            }
        }
        XCTAssertTrue(outcomes.withLock { $0.isEmpty }, "Admission must not evict an existing waiter")
        first.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(calls.withLock { $0.filter { $0.hasPrefix("/waiting") } }, ["/waiting0", "/waiting1", "/waiting2"])
        XCTAssertTrue(outcomes.withLock { $0.allSatisfy { $0.hasPrefix("output") } })
    }

    func testPendingProbeCapacityRefusesOnlyTheExcessRequestAsBusy() {
        let clock = Clock()
        let entered = expectation(description: "Two occupied workers")
        entered.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let outcomes = Mutex<[String]>([])
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            if path.hasPrefix("/occupied") {
                entered.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
            return .init(output: { nil }, cancel: {})
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
        }
        wait(for: [entered], timeout: 3)
        for index in 0 ..< 17 {
            runner.run(path: "/waiting\(index)", arguments: [], timeout: 100) { result in outcomes.withLock { $0.append(String(describing: result)) } }
        }
        XCTAssertEqual(outcomes.withLock { $0 }, ["busy"])
        clock.advance(100)
    }

    func testExecutableCandidatesAreActuallyProbedOnlyOnce() {
        let calls = Mutex<[String]>([])
        let discovery = GitBinaryDiscovery(preference: { "/duplicate\r\n" }, environment: ["GIT_PATH": "/duplicate"], output: { path, _ in
            calls.withLock { $0.append(path) }
            return path == "/usr/bin/which" || path == "/usr/bin/xcrun" ? "/duplicate\n" : nil
        }, locations: ["/duplicate"])
        let finished = expectation(description: "Distinct executable attempts exhaust")
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertNotNil(error); finished.fulfill() }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(calls.withLock { $0.filter { $0 == "/duplicate" }.count }, 1)
        XCTAssertTrue(calls.withLock { $0.contains("/usr/bin/which") && $0.contains("/usr/bin/xcrun") })
    }

    func testLineEndingOnlyPreferenceUsesAutomaticDiscoveryWithoutARejection() {
        let finished = expectation(description: "Automatic discovery exhausts without a literal newline preference")
        let warnings = Mutex(0)
        let discovery = GitBinaryDiscovery(preference: { "\r\n" }, environment: [:], output: { _, _ in nil }, locations: [], notify: { _, _, _ in warnings.withLock { $0 += 1 } })
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 1); finished.fulfill() }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(warnings.withLock { $0 }, 0)
    }

    func testUnexecutedCancellationSettlesWithoutSelfRequeueAndOnlyDemandRetries() {
        let clock = Clock()
        let entered = expectation(description: "Two occupied workers")
        entered.expectedFulfillmentCount = 2
        let drained = expectation(description: "Both occupied workers finish")
        drained.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let admissions = Mutex(0)
        let budgets = Mutex<[TimeInterval]>([])
        let warnings = Mutex<[String]>([])
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, remaining in
            if path.hasPrefix("/occupied") {
                entered.fulfill(); _ = release.wait(timeout: .now() + 10)
            } else {
                budgets.withLock { $0.append(remaining) }
            }
            return .init(output: { "git version 2.50.1" }, cancel: {})
        }, admissionObserver: { request in
            let index = admissions.withLock { let index = $0; $0 += 1; return index }
            if index == 2 {
                clock.elapse(2); request.cancel()
            }
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in drained.fulfill() }
        }
        wait(for: [entered], timeout: 3)
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: [], timing: clock.timing, runner: runner,
                                           notify: {
                                               _, rejected, _ in if let rejected {
                                                   warnings.withLock { $0.append(rejected) }
                                               }
                                           })
        let unavailable = expectation(description: "Unexpected current cancellation settles without a self-retry loop")
        unavailable.assertForOverFulfill = true
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 3); unavailable.fulfill() }
        wait(for: [unavailable], timeout: 3)
        XCTAssertEqual(admissions.withLock { $0 }, 3)
        XCTAssertTrue(budgets.withLock { $0.isEmpty })
        release.signal(); release.signal()
        wait(for: [drained], timeout: 3)
        let ready = expectation(description: "New demand owns a new attempt")
        discovery.whenAvailable { path, error in XCTAssertEqual(path, "/configured"); XCTAssertNil(error); ready.fulfill() }
        wait(for: [ready], timeout: 3)
        XCTAssertEqual(budgets.withLock { $0 }, [5])
        XCTAssertEqual(admissions.withLock { $0 }, 4)
        XCTAssertTrue(warnings.withLock { $0.isEmpty })
    }

    func testAttemptDeadlineIncludesTimeSpentInDiscoveryDiagnosticsBeforeAdmission() {
        let clock = Clock()
        let calls = Mutex(0)
        let delayed = Mutex(false)
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], output: { _, _ in calls.withLock { $0 += 1 }; return "git version 2.50.1" },
                                           locations: [], timing: clock.timing, log: { message in
                                               if message.contains("Attempt /configured"), delayed.withLock({ let first = !$0; $0 = true; return first }) {
                                                   clock.elapse(5)
                                               }
                                           })
        let expired = expectation(description: "The expired attempt never launches")
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 3); expired.fulfill() }
        wait(for: [expired], timeout: 3)
        XCTAssertEqual(calls.withLock { $0 }, 0)
    }

    func testExecutedCancellationIsTemporaryAndOnlyANewDemandRetriesIt() {
        let request = Mutex<GitDiscoveryProbeRunner.Request?>(nil)
        let attempts = Mutex(0)
        let warnings = Mutex(0)
        let runner = GitDiscoveryProbeRunner(factory: { _, _, _ in
            .init(output: {
                let index = attempts.withLock { let index = $0; $0 += 1; return index }
                if index == 0 {
                    request.withLock { $0 }?.cancel()
                }
                return "git version 2.50.1"
            }, cancel: {})
        }, admissionObserver: { value in request.withLock { $0 = value } })
        defer { request.withLock { $0 = nil } }
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: ["/fallback"], runner: runner,
                                           notify: { _, _, _ in warnings.withLock { $0 += 1 } })
        let unavailable = expectation(description: "Executed cancellation settles exactly once without fallback or rejection")
        unavailable.assertForOverFulfill = true
        discovery.whenAvailable { path, error in
            XCTAssertNil(path); XCTAssertEqual(error?.domain, "PBGitBinaryErrorDomain"); XCTAssertEqual(error?.code, 3); unavailable.fulfill()
        }
        wait(for: [unavailable], timeout: 3)
        XCTAssertEqual(attempts.withLock { $0 }, 1)
        XCTAssertEqual(warnings.withLock { $0 }, 0)
        let retried = expectation(description: "A later demand may retry temporary unavailability")
        discovery.whenAvailable { path, error in XCTAssertEqual(path, "/configured"); XCTAssertNil(error); retried.fulfill() }
        wait(for: [retried], timeout: 3)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    func testQueuedExpiryCanBeRetriedByALaterDemand() {
        let clock = Clock()
        let entered = expectation(description: "Both workers are occupied")
        entered.expectedFulfillmentCount = 2
        let drained = expectation(description: "Both occupied workers finish")
        drained.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let calls = Mutex<[String]>([])
        let warnings = Mutex<[String]>([])
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            calls.withLock { $0.append(path) }
            if path.hasPrefix("/occupied") {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 10)
            }
            return .init(output: { "git version 2.50.1" }, cancel: {})
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in drained.fulfill() }
        }
        wait(for: [entered], timeout: 3)
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: ["/fallback"], timing: clock.timing, runner: runner,
                                           notify: {
                                               _, rejected, _ in if let rejected {
                                                   warnings.withLock { $0.append(rejected) }
                                               }
                                           })
        let unavailable = expectation(description: "Queue expiry is temporary without rejecting the executable")
        unavailable.assertForOverFulfill = true
        discovery.whenAvailable { path, error in
            XCTAssertNil(path)
            XCTAssertEqual(error?.domain, "PBGitBinaryErrorDomain")
            XCTAssertEqual(error?.code, 3)
            unavailable.fulfill()
        }
        clock.advance(5)
        wait(for: [unavailable], timeout: 3)
        release.signal(); release.signal()
        wait(for: [drained], timeout: 3)
        let ready = expectation(description: "A fresh demand executes the original preference")
        ready.assertForOverFulfill = true
        discovery.whenAvailable { path, error in
            XCTAssertEqual(path, "/configured")
            XCTAssertNil(error)
            ready.fulfill()
        }
        wait(for: [ready], timeout: 3)
        XCTAssertEqual(calls.withLock { $0.filter { $0 == "/configured" }.count }, 1)
        XCTAssertFalse(calls.withLock { $0.contains("/fallback") })
        XCTAssertTrue(warnings.withLock { $0.isEmpty })
    }

    func testAutomaticDiscoveryFailureDoesNotRejectNilEmptyOrLineEndingPreferences() {
        for preference: String? in [nil, "", "\r\n"] {
            let warnings = Mutex<[String]>([])
            let discovery = GitBinaryDiscovery(preference: { preference }, environment: [:], output: { _, _ in nil }, locations: [],
                                               notify: {
                                                   _, rejected, _ in if let rejected {
                                                       warnings.withLock { $0.append(rejected) }
                                                   }
                                               })
            let finished = expectation(description: "Automatic discovery exhausts without a configured preference")
            discovery.whenAvailable { path, error in
                XCTAssertNil(path)
                XCTAssertEqual(error?.code, 1)
                finished.fulfill()
            }
            wait(for: [finished], timeout: 3)
            XCTAssertTrue(warnings.withLock { $0.isEmpty }, "Automatic preference \(String(describing: preference)) must not be reported as rejected")
        }
    }

    func testAutomaticPreferenceFailureRetainsAnActiveSelectionWithTheSameWarningIdentity() {
        for automatic: String? in [nil, "", "\r\n"] {
            let preference = Mutex<String?>("/configured")
            let warning = expectation(description: "A failed automatic replacement preserves the usable selection")
            let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:], output: { path, _ in
                path == "/configured" ? "git version 2.50.1" : nil
            }, locations: [], notify: { selection, rejected, _ in
                if let rejected {
                    XCTAssertEqual(rejected, "")
                    XCTAssertEqual(selection?.path, "/configured")
                    warning.fulfill()
                }
            })
            let ready = expectation(description: "The initial preference is validated")
            discovery.whenAvailable { path, error in XCTAssertEqual(path, "/configured"); XCTAssertNil(error); ready.fulfill() }
            wait(for: [ready], timeout: 3)
            preference.withLock { $0 = automatic }
            discovery.start()
            wait(for: [warning], timeout: 3)
            XCTAssertEqual(discovery.currentSelection, GitBinarySelection(path: "/configured", version: "2.50.1"))
        }
    }

    func testExecutedPreferenceRejectionSurvivesLaterBusyAdmission() {
        // Both workers and every waiting slot: validation no longer holds a
        // worker, so the fallback probe finds no room whichever comes first,
        // the preference's worker freeing or the queue filling.
        let occupiedProbes = 2 + GitDiscoveryProbeRunner.pendingCapacity
        let release = DispatchSemaphore(value: 0)
        let drained = expectation(description: "Every occupied probe finishes")
        drained.expectedFulfillmentCount = occupiedProbes
        defer { for _ in 0 ..< occupiedProbes {
            release.signal()
        } }
        let runner = GitDiscoveryProbeRunner(factory: { path, _, _ in
            if path.hasPrefix("/occupied") {
                _ = release.wait(timeout: .now() + 10)
            }
            return .init(output: { nil }, cancel: {})
        })
        let filled = Mutex(false)
        let warnings = Mutex<[String]>([])
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: [], runner: runner,
                                           log: { message in
                                               if message.contains("Attempt /usr/bin/which"), filled.withLock({ let first = !$0; $0 = true; return first }) {
                                                   for index in 0 ..< occupiedProbes {
                                                       runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in drained.fulfill() }
                                                   }
                                               }
                                           }, notify: {
                                               _, rejected, _ in if let rejected {
                                                   warnings.withLock { $0.append(rejected) }
                                               }
                                           })
        let finished = expectation(description: "An executed rejection is retained when fallback admission is busy")
        discovery.whenAvailable { path, error in
            XCTAssertNil(path)
            XCTAssertEqual(error?.code, 3)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(warnings.withLock { $0 }, ["/configured"])
        for _ in 0 ..< occupiedProbes {
            release.signal()
        }
        wait(for: [drained], timeout: 3)
    }

    func testQueueExpiryDoesNotRejectOrFallbackFromAnUnexecutedPreference() {
        let clock = Clock()
        let entered = expectation(description: "Both slots stay owned")
        entered.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let calls = Mutex<[String]>([])
        let warnings = Mutex(0)
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            calls.withLock { $0.append(path) }
            entered.fulfill(); _ = release.wait(timeout: .now() + 10)
            return .init(output: { nil }, cancel: {})
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
        }
        wait(for: [entered], timeout: 3)
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: ["/fallback"], timing: clock.timing, runner: runner,
                                           notify: { _, _, _ in warnings.withLock { $0 += 1 } })
        let expired = expectation(description: "An unexecuted preference expires without becoming invalid")
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 3); expired.fulfill() }
        clock.advance(5)
        wait(for: [expired], timeout: 3)
        XCTAssertEqual(calls.withLock { Set($0) }, Set(["/occupied0", "/occupied1"]))
        XCTAssertEqual(warnings.withLock { $0 }, 0)
    }

    func testCancelledAndExpiredQueueEntriesImmediatelyReleaseAdmissionCapacity() {
        let clock = Clock()
        let entered = expectation(description: "Two blocked factories retain both workers")
        entered.expectedFulfillmentCount = 2
        entered.assertForOverFulfill = true
        let returned = expectation(description: "Both occupied factories return before fixture teardown")
        returned.expectedFulfillmentCount = 2
        returned.assertForOverFulfill = true
        let starts = Mutex<[String]>([])
        let release = DispatchSemaphore(value: 0)
        let results = Mutex<[String]>([])
        defer {
            release.signal(); release.signal()
            let outcome = XCTWaiter.wait(for: [returned], timeout: 3)
            if outcome != .completed {
                let attachment = XCTAttachment(string: "Drain: \(outcome); starts: \(starts.withLock { $0 }); callbacks: \(results.withLock { $0 })")
                attachment.name = "Discovery worker teardown"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            XCTAssertEqual(outcome, .completed)
        }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            starts.withLock { $0.append(path) }
            if path.hasPrefix("/occupied") {
                defer { returned.fulfill() }
                entered.fulfill()
                release.wait()
            }
            return .init(output: { nil }, cancel: {})
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
        }
        wait(for: [entered], timeout: 3)
        let queued = (0 ..< 16).map { index in
            runner.run(path: "/queued\(index)", arguments: [], timeout: index == 1 ? 1 : 100) { result in
                results.withLock { $0.append(String(describing: result)) }
            }
        }
        queued[0].cancel()
        clock.advance(1)
        for index in 0 ..< 2 {
            runner.run(path: "/replacement\(index)", arguments: [], timeout: 100) { result in
                results.withLock { $0.append(String(describing: result)) }
            }
        }
        XCTAssertEqual(results.withLock { $0 }, ["cancelled(started: false)", "timedOut(started: false)"])
        clock.advance(100)
        XCTAssertEqual(results.withLock { $0.count }, 18)
        XCTAssertEqual(starts.withLock { $0.sorted() }, ["/occupied0", "/occupied1"], "Expired queued probes cannot enter a factory while both original workers remain owned")
    }

    func testBusyDiscoveryPreservesPreferenceAndAllowsALaterDemandWithoutAnAutomaticLoop() {
        let clock = Clock()
        let entered = expectation(description: "Both owned workers are blocked")
        entered.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let warnings = Mutex(0)
        let calls = Mutex<[String]>([])
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            calls.withLock { $0.append(path) }
            if path.hasPrefix("/occupied") {
                entered.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
            return .init(output: { "git version 2.50.1" }, cancel: {})
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
        }
        wait(for: [entered], timeout: 3)
        let drained = expectation(description: "All accepted independent probes drain")
        drained.expectedFulfillmentCount = 16
        for index in 0 ..< 16 {
            runner.run(path: "/queued\(index)", arguments: [], timeout: 100) { _ in drained.fulfill() }
        }
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: [], timing: clock.timing, runner: runner,
                                           notify: { _, _, _ in warnings.withLock { $0 += 1 } })
        let busy = expectation(description: "Cold discovery reports temporary unavailability")
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 3); busy.fulfill() }
        wait(for: [busy], timeout: 3)
        XCTAssertFalse(discovery.accept("/direct")); XCTAssertNil(discovery.version(forPath: "/direct"))
        XCTAssertEqual(warnings.withLock { $0 }, 0)
        XCTAssertFalse(calls.withLock { $0.contains("/configured") || $0.contains("/direct") })
        release.signal(); release.signal()
        wait(for: [drained], timeout: 3)
        XCTAssertFalse(calls.withLock { $0.contains("/configured") }, "No background retry was scheduled")
        let ready = expectation(description: "A later demand validates the original preference")
        discovery.whenAvailable { path, error in XCTAssertEqual(path, "/configured"); XCTAssertNil(error); ready.fulfill() }
        wait(for: [ready], timeout: 3)
    }

    func testIndependentQueuedProbeDoesNotDisplaceDiscoveryOrItsFallback() {
        let clock = Clock()
        let occupied = expectation(description: "Both owned workers are blocked")
        occupied.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let calls = Mutex<[String]>([])
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            calls.withLock { $0.append(path) }
            if path.hasPrefix("/occupied") {
                occupied.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
            return .init(output: { path == "/healthy" ? "git version 2.50.1" : nil }, cancel: {})
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
        }
        wait(for: [occupied], timeout: 3)
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: ["/healthy"], timing: clock.timing, runner: runner)
        let available = expectation(description: "Independent queued work preserves discovery and its healthy fallback")
        available.assertForOverFulfill = true
        discovery.whenAvailable { path, error in XCTAssertEqual(path, "/healthy"); XCTAssertNil(error); available.fulfill() }
        clock.elapse(4)
        // Independent accepted work retains its place while discovery advances.
        runner.run(path: "/interloper", arguments: [], timeout: 100) { _ in }
        release.signal(); release.signal()
        wait(for: [available], timeout: 3)
        clock.advance(30)
        let drained = expectation(description: "Expired timers cannot deliver a second callback")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 3)
        XCTAssertEqual(calls.withLock { $0.filter { $0 == "/healthy" }.count }, 1)
    }

    func testQueuedProbeExpiryKeepsTheOriginalAvailabilityDeadline() {
        let clock = Clock()
        let starts = Mutex<[String]>([])
        let occupied = expectation(description: "Both worker slots remain owned")
        occupied.expectedFulfillmentCount = 2
        occupied.assertForOverFulfill = true
        let returned = expectation(description: "Both gated factories return before fixture teardown")
        returned.expectedFulfillmentCount = 2
        returned.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        defer {
            release.signal(); release.signal()
            wait(for: [returned], timeout: 3)
        }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            starts.withLock { $0.append(path) }
            if path.hasPrefix("/occupied") {
                defer { returned.fulfill() }
                occupied.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
            return .init(output: { nil }, cancel: {})
        })
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
        }
        wait(for: [occupied], timeout: 3)
        let discovery = GitBinaryDiscovery(preference: { "/configured" }, environment: [:], locations: ["/healthy"], timing: clock.timing, runner: runner)
        let expired = expectation(description: "Queued work preserves the original thirty-second availability deadline")
        expired.assertForOverFulfill = true
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 2); expired.fulfill() }
        clock.elapse(29)
        runner.run(path: "/interloper", arguments: [], timeout: 100) { _ in }
        clock.advance(1)
        wait(for: [expired], timeout: 3)
        XCTAssertEqual(starts.withLock { $0.sorted() }, ["/occupied0", "/occupied1"])
        XCTAssertNil(discovery.currentSelection)
    }

    private final nonisolated class CompletionOrder: Sendable {
        let values = Mutex<[Int]>([])
    }

    func testColdAvailabilityCallbacksKeepTheirRequestOrder() {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let discovery = GitBinaryDiscovery(preference: { "/validated" }, environment: [:], output: { _, _ in
            _ = release.wait(timeout: .now() + 10)
            return "git version 2.50.1"
        })
        let order = CompletionOrder()
        let completed = expectation(description: "Each request finishes in registration order")
        completed.expectedFulfillmentCount = 3
        completed.assertForOverFulfill = true
        for index in 0 ..< 3 {
            discovery.whenAvailable { path, error in
                XCTAssertEqual(path, "/validated")
                XCTAssertNil(error)
                order.values.withLock { $0.append(index) }
                completed.fulfill()
            }
        }
        release.signal()
        wait(for: [completed], timeout: 3)
        XCTAssertEqual(order.values.withLock { $0 }, [0, 1, 2])
    }

    func testFailedReplacementRetainsTheActiveSelectionWithoutSearchingForAnotherFallback() {
        let fixture = Fixture(preference: "/old", outputs: ["/old": "git version 2.50.1"])
        let rejected = expectation(description: "Rejected replacement is observable")
        let discovery = fixture.discovery { selection, preference, _ in
            if preference == "/invalid" {
                XCTAssertEqual(selection, GitBinarySelection(path: "/old", version: "2.50.1"))
                rejected.fulfill()
            }
        }
        XCTAssertTrue(discovery.accept("/old"))
        fixture.state.withLock { $0.preference = "/invalid" }
        let available = expectation(description: "The active executable stays available")
        discovery.whenAvailable { path, error in
            XCTAssertEqual(path, "/old")
            XCTAssertNil(error)
            available.fulfill()
        }
        wait(for: [available, rejected], timeout: 3)
        XCTAssertTrue(discovery.isReady)
        XCTAssertEqual(discovery.version, "2.50.1")
        XCTAssertEqual(fixture.state.withLock { $0.calls }, ["/old", "/invalid"])
    }

    func testExternalPreferenceChangeDuringAnAbortedSearchCannotClearTheCache() {
        let fixture = Fixture(preference: "/old", outputs: ["/old": "git version 2.50.1"])
        let completed = expectation(description: "The newest rejected preference settles")
        let discovery = GitBinaryDiscovery(preference: { fixture.state.withLock { $0.preference } }, environment: [:], output: { path, arguments in
            if path == "/aborted" {
                fixture.state.withLock { $0.preference = "/replacement" }
            }
            return fixture.output(path, arguments)
        }, locations: [], notify: { _, rejected, _ in
            if rejected == "/replacement" {
                completed.fulfill()
            }
        })
        XCTAssertTrue(discovery.accept("/old"))
        fixture.state.withLock { $0.preference = "/aborted" }
        discovery.start()
        wait(for: [completed], timeout: 3)
        XCTAssertEqual(discovery.path, "/old")
        XCTAssertEqual(discovery.version, "2.50.1")
    }

    func testSearchDeadlineRevalidatesAnExternallyChangedPreferenceWithoutAnotherCaller() {
        let clock = Clock()
        let preference = Mutex("/pending")
        let entered = expectation(description: "Original probe is in flight")
        let replaced = expectation(description: "Deadline discovers the new preference")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:], output: { path, _ in
            if path == "/pending" {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 10)
            }
            return "git version 2.50.1"
        }, locations: [], timing: clock.timing, notify: { selection, _, _ in
            if selection?.path == "/replacement" {
                replaced.fulfill()
            }
        })
        discovery.start()
        wait(for: [entered], timeout: 3)
        preference.withLock { $0 = "/replacement" }
        clock.advance(30)
        release.signal()
        wait(for: [replaced], timeout: 3)
        XCTAssertEqual(discovery.currentSelection, GitBinarySelection(path: "/replacement", version: "2.50.1"))
    }

    func testActiveSelectionRemainsAvailableWhileAValidReplacementWaits() {
        let fixture = Fixture(preference: "/old", outputs: ["/old": "git version 2.50.1", "/new": "git version 2.51.0"])
        let started = expectation(description: "Replacement probe started")
        let replaced = expectation(description: "Validated replacement published")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let discovery = GitBinaryDiscovery(preference: { fixture.state.withLock { $0.preference } }, environment: [:], output: { path, arguments in
            if path == "/new" {
                started.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
            return fixture.output(path, arguments)
        }, notify: {
            selection, _, _ in if selection?.path == "/new" {
                replaced.fulfill()
            }
        })
        XCTAssertTrue(discovery.accept("/old"))
        fixture.state.withLock { $0.preference = "/new" }
        discovery.start()
        wait(for: [started], timeout: 3)
        let ready = expectation(description: "Availability does not wait for replacement validation")
        discovery.whenSelectionAvailable { selection, error in
            XCTAssertEqual(selection, GitBinarySelection(path: "/old", version: "2.50.1"))
            XCTAssertNil(error)
            ready.fulfill()
        }
        wait(for: [ready], timeout: 3)
        release.signal()
        wait(for: [replaced], timeout: 3)
        XCTAssertEqual(discovery.path, "/new")
    }

    func testOwnershipSnapshotIncludesAnInFlightPreferenceAfterAnExternalChange() {
        let preference = Mutex("/old")
        let entered = expectation(description: "The pending preference owns a running probe")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:], output: { path, _ in
            if path == "/pending" {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 10)
            }
            return "git version 2.50.1"
        })
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/pending" }
        discovery.start()
        wait(for: [entered], timeout: 3)
        preference.withLock { $0 = "/outside" }
        let paths = discovery.referencedExecutablePaths
        XCTAssertTrue(paths.contains("/old"))
        XCTAssertTrue(paths.contains("/pending"), "An external preference write cannot hide an owned in-flight executable")
        let finished = expectation(description: "The obsolete probe cannot publish its selection")
        discovery.whenAvailable { selection, error in
            XCTAssertNotNil(selection)
            XCTAssertNotEqual(selection, "/pending")
            XCTAssertNil(error)
            finished.fulfill()
        }
        release.signal()
        wait(for: [finished], timeout: 3)
    }

    func testColdDeadlineSettlesWhileFactoryAndCancellationCannotReturn() {
        let clock = Clock()
        let entered = expectation(description: "Probe factory entered its owned worker")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { _, _, _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 10)
            return .init(output: { XCTFail("Expired factory must not launch its command"); return nil }, cancel: {})
        })
        let discovery = GitBinaryDiscovery(preference: { "/stalled" }, environment: [:], locations: [], timing: clock.timing, runner: runner)
        let settled = expectation(description: "Deadline does not await the blocked worker")
        settled.assertForOverFulfill = true
        discovery.whenAvailable { path, error in
            XCTAssertNil(path)
            XCTAssertEqual(error?.code, 2)
            XCTAssertTrue(error?.localizedFailureReason?.contains("/stalled") == true)
            settled.fulfill()
        }
        wait(for: [entered], timeout: 3)
        clock.advance(30)
        wait(for: [settled], timeout: 3)
        XCTAssertNil(discovery.currentSelection)
    }

    func testPreferenceSupersessionDoesNotRenewAnExistingAvailabilityDeadline() {
        let clock = Clock()
        let fixture = Fixture(preference: "/first")
        let firstEntered = expectation(description: "First generation owns a worker")
        let entered = expectation(description: "Second generation owns the other worker")
        let release = DispatchSemaphore(value: 0)
        defer { clock.advance(60); release.signal(); release.signal() }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            if path == "/first" {
                firstEntered.fulfill()
            } else if path == "/second" {
                entered.fulfill()
            }
            _ = release.wait(timeout: .now() + 10)
            return .init(output: { nil }, cancel: {})
        })
        let discovery = GitBinaryDiscovery(preference: { fixture.state.withLock { $0.preference } }, environment: [:], locations: [], timing: clock.timing, runner: runner)
        let expired = expectation(description: "Original caller expires at second 30")
        expired.assertForOverFulfill = true
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 2); expired.fulfill() }
        wait(for: [firstEntered], timeout: 3)
        clock.elapse(29)
        fixture.state.withLock { $0.preference = "/second" }
        discovery.start()
        wait(for: [entered], timeout: 3)
        clock.advance(1)
        wait(for: [expired], timeout: 3)
    }

    func testProbeTimeoutCanSelectAHealthyColdLaunchFallback() {
        let clock = Clock()
        let entered = expectation(description: "Configured executable is stalled")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            .init(output: {
                if path == "/stalled" {
                    entered.fulfill(); _ = release.wait(timeout: .now() + 10)
                }
                return path == "/healthy" ? "git version 2.50.1" : nil
            }, cancel: {})
        })
        let discovery = GitBinaryDiscovery(preference: { "/stalled" }, environment: [:], locations: ["/healthy"], timing: clock.timing, runner: runner)
        let ready = expectation(description: "Fallback validates after the five-second probe budget")
        discovery.whenAvailable { path, error in XCTAssertEqual(path, "/healthy"); XCTAssertNil(error); ready.fulfill() }
        wait(for: [entered], timeout: 3)
        clock.advance(5)
        wait(for: [ready], timeout: 3)
    }

    func testProbeRunnerBoundsStalledFactoriesAndCompletesEverySupersededRequestOnce() {
        let clock = Clock()
        let entered = expectation(description: "Only two worker slots are admitted")
        entered.expectedFulfillmentCount = 2
        entered.assertForOverFulfill = true
        let count = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { _, _, _ in
            count.withLock { $0 += 1 }
            entered.fulfill()
            _ = release.wait(timeout: .now() + 10)
            return .init(output: { XCTFail("Expired probes cannot run"); return nil }, cancel: {})
        })
        let completed = expectation(description: "All requests finish exactly once")
        completed.expectedFulfillmentCount = 80
        completed.assertForOverFulfill = true
        for _ in 0 ..< 80 {
            runner.run(path: "/stalled", arguments: [], timeout: 5) { _ in completed.fulfill() }
        }
        wait(for: [entered], timeout: 3)
        clock.advance(5)
        wait(for: [completed], timeout: 3)
        XCTAssertEqual(count.withLock { $0 }, 2)
    }

    func testColdExhaustionCanBeRetriedExplicitlyWithoutBackgroundRetryLoops() {
        let fixture = Fixture(preference: "/missing")
        let discovery = fixture.discovery()
        let first = expectation(description: "Initial failure")
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 1); first.fulfill() }
        wait(for: [first], timeout: 3)
        let count = fixture.state.withLock { $0.calls.count }
        let cached = expectation(description: "Background request receives the existing failure")
        discovery.whenAvailable { _, _ in cached.fulfill() }
        wait(for: [cached], timeout: 3)
        XCTAssertEqual(fixture.state.withLock { $0.calls.count }, count)
        discovery.start(retryingFailure: true)
        let retried = expectation(description: "Explicit retry completes")
        discovery.whenAvailable { _, _ in retried.fulfill() }
        wait(for: [retried], timeout: 3)
        XCTAssertGreaterThan(fixture.state.withLock { $0.calls.count }, count)
    }

    func testLateProbeOutputIsRejectedEvenWhenItsTimerHasNotFired() {
        let clock = Clock()
        let entered = expectation(description: "Late probe entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            .init(output: {
                if path == "/late" {
                    entered.fulfill(); _ = release.wait(timeout: .now() + 10)
                }
                return path == "/late" || path == "/healthy" ? "git version 2.50.1" : nil
            }, cancel: {})
        })
        let discovery = GitBinaryDiscovery(preference: { "/late" }, environment: [:], locations: ["/healthy"], timing: clock.timing, runner: runner)
        let ready = expectation(description: "A timely fallback replaces late output")
        discovery.whenAvailable { path, error in XCTAssertEqual(path, "/healthy"); XCTAssertNil(error); ready.fulfill() }
        wait(for: [entered], timeout: 3)
        clock.elapse(6)
        release.signal()
        wait(for: [ready], timeout: 3)
    }

    func testAnExpiredWaiterCannotBeRevivedByAnExplicitSelection() {
        let clock = Clock()
        let entered = expectation(description: "Initial validation entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let discovery = GitBinaryDiscovery(preference: { "/old" }, environment: [:], output: { path, _ in
            if path == "/old" {
                entered.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
            return "git version 2.50.1"
        }, timing: clock.timing)
        let expired = expectation(description: "The original request keeps its deadline")
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 2); expired.fulfill() }
        wait(for: [entered], timeout: 3)
        clock.elapse(31)
        XCTAssertTrue(discovery.accept("/new"))
        wait(for: [expired], timeout: 3)
        XCTAssertEqual(discovery.path, "/new", "Explicit selection remains valid for subsequent operations")
    }

    func testBlockedCancellationDoesNotDelayTheAvailabilityDeadline() {
        let clock = Clock()
        let entered = expectation(description: "Probe is running")
        let cancellation = expectation(description: "Cancellation worker is blocked")
        let cancellationQoS = Mutex<UInt32?>(nil)
        let releaseOutput = DispatchSemaphore(value: 0)
        let releaseCancellation = DispatchSemaphore(value: 0)
        defer { releaseOutput.signal(); releaseCancellation.signal() }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { _, _, _ in
            .init(output: { entered.fulfill(); _ = releaseOutput.wait(timeout: .now() + 10); return nil },
                  cancel: {
                      cancellationQoS.withLock { $0 = qos_class_self().rawValue }
                      cancellation.fulfill()
                      _ = releaseCancellation.wait(timeout: .now() + 10)
                  })
        })
        let discovery = GitBinaryDiscovery(preference: { "/blocked" }, environment: [:], locations: [], timing: clock.timing, runner: runner)
        let ready = expectation(description: "Deadline completes before cancellation returns")
        discovery.whenAvailable { path, error in XCTAssertNil(path); XCTAssertEqual(error?.code, 2); ready.fulfill() }
        wait(for: [entered], timeout: 3)
        clock.advance(30)
        wait(for: [ready, cancellation], timeout: 3)
        XCTAssertEqual(cancellationQoS.withLock { $0 }, QOS_CLASS_USER_INITIATED.rawValue,
                       "Cancellation must match the priority of the probe worker that owns and drains it")
    }

    /// A refusal outlasts a retry that could not run: queue congestion says
    /// nothing about whether the open repositories can use the refused Git,
    /// so closing one still retries the switch.
    func testARefusalSurvivesARetryThatCouldNotRun() {
        let clock = Clock()
        let blocked = Mutex(true)
        let occupied = expectation(description: "Both probe slots are taken")
        occupied.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let runner = GitDiscoveryProbeRunner(timing: clock.timing, factory: { path, _, _ in
            if path.hasPrefix("/occupied") {
                occupied.fulfill()
                _ = release.wait(timeout: .now() + 10)
                return .init(output: { nil }, cancel: {})
            }
            let output = ["/old": "git version 2.54.0", "/older": "git version 2.39.5"][path]
            return .init(output: { output }, cancel: {})
        })
        let preference = Mutex<String?>("/old")
        let deliveries = DeliveryCounter()
        let refused = expectation(description: "An open repository refuses the switch")
        let switched = expectation(description: "Closing the repository switches once the slots are free")
        let discovery = GitBinaryDiscovery(
            preference: { preference.withLock { $0 } }, environment: [:], locations: [], timing: clock.timing, runner: runner,
            selectionDidChange: { _ in deliveries.record() },
            compatibility: GitSwitchCompatibility(problem: { _ in blocked.withLock { $0 } ? "Git 2.39.5 can’t operate on the open repository “widgets”" : nil }),
            notify: { selection, rejected, reason in
                if rejected == "/older", reason != nil {
                    refused.fulfill()
                }
                if selection?.path == "/older" {
                    switched.fulfill()
                }
            }
        )
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/older" }
        discovery.start()
        wait(for: [refused], timeout: 5)
        XCTAssertEqual(discovery.refusedPreference, "/older")
        for index in 0 ..< 2 {
            runner.run(path: "/occupied\(index)", arguments: [], timeout: 100) { _ in }
        }
        wait(for: [occupied], timeout: 3)
        let before = deliveries.value

        // A repository closes; the retry waits in the queue until it expires.
        discovery.retryRefusedSwitch()
        clock.advance(5)
        let expired = expectation(for: NSPredicate { _, _ in deliveries.value > before }, evaluatedWith: nil)
        wait(for: [expired], timeout: 3)

        XCTAssertEqual(discovery.refusedPreference, "/older", "The refusal stands")
        XCTAssertEqual(discovery.path, "/old")
        release.signal()
        release.signal()
        blocked.withLock { $0 = false }
        discovery.retryRefusedSwitch()
        wait(for: [switched], timeout: 3)
    }

    /// Settings can return to automatic discovery while an open repository
    /// needs the current Git. The Git discovery finds is refused with the
    /// reason, and closing the repository retries automatic discovery.
    func testAnAutomaticGitAnOpenRepositoryCannotUseIsRefusedAndRetriedOnClose() {
        let blocked = Mutex(true)
        let preference = Mutex<String?>("/custom")
        let refused = expectation(description: "The automatic Git is refused with a reason")
        let switched = expectation(description: "Retrying after the close switches to the automatic Git")
        let discovery = GitBinaryDiscovery(
            preference: { preference.withLock { $0 } }, environment: [:],
            output: { path, _ in ["/custom": "git version 2.54.0", "/auto": "git version 2.39.5"][path] },
            locations: ["/auto"],
            compatibility: GitSwitchCompatibility(problem: { selection in
                selection.path == "/auto" && blocked.withLock { $0 } ? "Git 2.39.5 can’t operate on the open repository “widgets”" : nil
            }),
            notify: { selection, rejected, reason in
                if rejected?.isEmpty == true, reason != nil {
                    XCTAssertEqual(selection?.path, "/custom")
                    refused.fulfill()
                }
                if selection?.path == "/auto" {
                    XCTAssertNil(rejected)
                    switched.fulfill()
                }
            }
        )
        XCTAssertTrue(discovery.accept("/custom"))
        preference.withLock { $0 = nil }

        discovery.start()
        wait(for: [refused], timeout: 5)

        XCTAssertEqual(discovery.refusedPreference, "")
        XCTAssertEqual(discovery.path, "/custom")
        blocked.withLock { $0 = false }
        discovery.retryRefusedSwitch()
        wait(for: [switched], timeout: 5)
    }

    /// A switch whose check outlasts validation's budget ends there, timed
    /// out, rather than checking the open repositories again because one
    /// opened meanwhile.
    func testASwitchCheckThatOutlastsTheBudgetIsNotRepeated() {
        let clock = Clock()
        let checks = Mutex(0)
        let commits = Mutex(0)
        let budgets = Mutex<[TimeInterval]>([])
        let deliveries = DeliveryCounter()
        let compatibility = GitSwitchCompatibility(check: { _, remaining in
            checks.withLock { $0 += 1 }
            budgets.withLock { $0.append(remaining()) }
            clock.elapse(31)
            budgets.withLock { $0.append(remaining()) }
            return (nil, 1)
        }, commit: { _, publish in
            // A repository opens before the first publication.
            if commits.withLock({ $0 += 1; return $0 }) == 1 {
                return false
            }
            publish()
            return true
        })
        let preference = Mutex<String?>("/old")
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in ["/old": "git version 2.54.0", "/older": "git version 2.39.5"][path] },
                                           locations: [], timing: clock.timing,
                                           selectionDidChange: { _ in deliveries.record() },
                                           compatibility: compatibility)
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/older" }

        discovery.start()

        let settled = expectation(for: NSPredicate { _, _ in deliveries.value >= 2 }, evaluatedWith: nil)
        wait(for: [settled], timeout: 5)
        XCTAssertEqual(checks.withLock { $0 }, 1)
        XCTAssertEqual(commits.withLock { $0 }, 0, "A validation past its deadline publishes no switch")
        XCTAssertEqual(budgets.withLock { $0 }, [30, -1])
        XCTAssertEqual(discovery.path, "/old")
    }

    /// A switch whose validation a newer one replaced while the open
    /// repositories were checked stops there, leaving the newer one to decide.
    /// A stat of a git directory that blocks, as on an unavailable filesystem,
    /// is waited for only within the probe's budget, and while it stays
    /// blocked another check of that directory does not start one. A directory
    /// whose stat has not answered is never probed: launching Git there would
    /// block as the stat does, before the probe's timeout starts.
    func testABlockedStatIsWaitedForOnlyWithinTheBudgetAndNotStartedAgain() throws {
        #if DEBUG
            let gitDirectory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: gitDirectory) }
            let release = DispatchSemaphore(value: 0)
            let stats = Mutex(0)
            let blocks = Mutex(true)
            RepositoryGitCompatibility.statForTesting.withLock {
                $0 = { _ in
                    stats.withLock { $0 += 1 }
                    if blocks.withLock({ $0 }) {
                        _ = release.wait(timeout: .now() + 5)
                    }
                    return ENOENT
                }
            }
            defer {
                RepositoryGitCompatibility.statForTesting.withLock { $0 = nil }
                release.signal()
            }
            // A Git that records its launch and reports the repository compatible.
            let marker = gitDirectory.appendingPathComponent("launched")
            let git = gitDirectory.appendingPathComponent("record-launch")
            try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: git, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: git.path)
            let started = ContinuousClock.now

            let first = RepositoryGitCompatibility.switchProbe(gitPath: git.path, gitDirectory: gitDirectory, timeout: 0.3)
            // The stat runs on another queue; every later check finds it outstanding, so it is the only one. Polled,
            // as a wait on its queue would invert priorities.
            let statDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while stats.withLock({ $0 }) == 0, ContinuousClock.now < statDeadline {
                usleep(1000)
            }
            XCTAssertEqual(stats.withLock { $0 }, 1, "The first check started a stat")
            let second = RepositoryGitCompatibility.switchProbe(gitPath: git.path, gitDirectory: gitDirectory, timeout: 0.3)
            let third = RepositoryGitCompatibility.switchProbe(gitPath: git.path, gitDirectory: gitDirectory, timeout: 0.3)

            XCTAssertEqual(first, .timedOut, "The stat took the whole budget")
            XCTAssertEqual(second, .timedOut, "A directory whose stat stays outstanding is not probed")
            XCTAssertEqual(third, .timedOut)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "No Git was launched in the directory")
            XCTAssertLessThan(started.duration(to: .now), .seconds(3))
            XCTAssertEqual(stats.withLock { $0 }, 1, "The blocked stat is not started again")

            blocks.withLock { $0 = false }
            release.signal()
            // A probe right after the release can still join the first stat before its entry is removed, and
            // answer from that stat; wait until one has statted afresh.
            let returned = expectation(for: NSPredicate { _, _ in
                RepositoryGitCompatibility.switchProbe(gitPath: git.path, gitDirectory: gitDirectory, timeout: 0.3) == .compatible
                    && stats.withLock { $0 } >= 2
            }, evaluatedWith: nil)
            wait(for: [returned], timeout: 5)
            XCTAssertGreaterThanOrEqual(stats.withLock { $0 }, 2, "Once it returns, a check stats again, and ENOENT means no repository")
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "A directory that is not there needs no Git")
        #else
            throw XCTSkip("The stat seam exists only in Debug.")
        #endif
    }

    /// A newer check of a directory whose stat an earlier check started waits for that stat within its own
    /// budget, so it sees the directory answer instead of timing out at once and keeping the older Git.
    func testANewerCheckSharesAnOutstandingStatWithinItsOwnBudget() throws {
        #if DEBUG
            let gitDirectory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: gitDirectory) }
            let statStarted = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let stats = Mutex(0)
            RepositoryGitCompatibility.statForTesting.withLock {
                $0 = { _ in
                    stats.withLock { $0 += 1 }
                    statStarted.signal()
                    _ = release.wait(timeout: .now() + 10)
                    return 0
                }
            }
            defer {
                RepositoryGitCompatibility.statForTesting.withLock { $0 = nil }
                release.signal()
            }
            let git = gitDirectory.appendingPathComponent("compatible-git")
            try "#!/bin/sh\nexit 0\n".write(to: git, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: git.path)
            let older = Mutex<RepositoryGitCompatibility.SwitchProbeOutcome?>(nil)
            let olderFinished = expectation(description: "the older check finished")
            DispatchQueue.global().async {
                let outcome = RepositoryGitCompatibility.switchProbe(gitPath: git.path, gitDirectory: gitDirectory, timeout: 8)
                older.withLock { $0 = outcome }
                olderFinished.fulfill()
            }
            XCTAssertEqual(statStarted.wait(timeout: .now() + 5), .success, "The older check started a stat")
            // The filesystem answers once the newer check waits for the older check's stat.
            let joined = Mutex(0)
            RepositoryGitCompatibility.joinedOutstandingStatForTesting.withLock {
                $0 = {
                    joined.withLock { $0 += 1 }
                    release.signal()
                }
            }
            defer { RepositoryGitCompatibility.joinedOutstandingStatForTesting.withLock { $0 = nil } }

            let newer = RepositoryGitCompatibility.switchProbe(gitPath: git.path, gitDirectory: gitDirectory, timeout: 8)

            XCTAssertEqual(joined.withLock { $0 }, 1, "The newer check waited for the older check's stat")
            XCTAssertEqual(newer, .compatible, "The newer check sees the stat return within its own budget")
            wait(for: [olderFinished], timeout: 10)
            XCTAssertEqual(older.withLock { $0 }, .compatible)
            XCTAssertEqual(stats.withLock { $0 }, 1, "Both checks shared one stat")
        #else
            throw XCTSkip("The stat seam exists only in Debug.")
        #endif
    }

    func testSupersededQueuedValidationCannotCheckRepositoriesOrPublish() throws {
        let clock = Clock()
        defer { clock.advance(30) }
        let queued = expectation(description: "The probe finished but validation has not started")
        let pending = Mutex<(@Sendable () -> Void)?>(nil)
        let checked = Mutex<[String]>([])
        let discovery = GitBinaryDiscovery(
            preference: { "/pending" }, environment: [:], output: { _, _ in "git version 2.50.1" }, timing: clock.timing,
            enqueueValidation: { work in
                pending.withLock { $0 = work }
                queued.fulfill()
            },
            compatibility: GitSwitchCompatibility(check: { selection, _ in
                checked.withLock { $0.append(selection.path) }
                return (nil, 1)
            }, commit: { _, publish in publish(); return true })
        )
        discovery.start()
        wait(for: [queued], timeout: 3)
        let validate = try XCTUnwrap(pending.withLock { work in
            defer { work = nil }
            return work
        })
        XCTAssertTrue(discovery.accept("/replacement"))
        validate()
        XCTAssertTrue(checked.withLock { $0.isEmpty })
        XCTAssertEqual(discovery.currentSelection, GitBinarySelection(path: "/replacement", version: "2.50.1"))
    }

    func testASupersededSwitchCheckIsNotRepeated() {
        let checked = Mutex<[String]>([])
        let messages = Mutex<[String]>([])
        let preference = Mutex<String?>("/old")
        let owner = Mutex<GitBinaryDiscovery?>(nil)
        let compatibility = GitSwitchCompatibility(check: { selection, _ in
            checked.withLock { $0.append(selection.path) }
            if selection.path == "/older" {
                // Settings changes while /older is checked.
                preference.withLock { $0 = "/newer" }
                owner.withLock { $0 }?.start()
            }
            return (nil, 1)
        }, commit: { _, publish in
            // A repository opens before /older can be published.
            if checked.withLock({ $0 }) == ["/older"] {
                return false
            }
            publish()
            return true
        })
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in ["/old": "git version 2.54.0", "/older": "git version 2.39.5"][path] },
                                           locations: [], log: { message in messages.withLock { $0.append(message) } },
                                           compatibility: compatibility)
        owner.withLock { $0 = discovery }
        defer { owner.withLock { $0 = nil } }
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/older" }

        discovery.start()

        let settled = expectation(for: NSPredicate { _, _ in
            checked.withLock { $0.count(where: { $0 == "/older" }) } > 1
                || messages.withLock { $0.contains { $0.contains("superseded while /older was checked") } }
        }, evaluatedWith: nil)
        wait(for: [settled], timeout: 5)
        XCTAssertEqual(checked.withLock { $0.count(where: { $0 == "/older" }) }, 1)
        XCTAssertNotEqual(discovery.path, "/older")
    }

    /// A repository that refuses a switch can close while the check goes on
    /// to name the others, and validation can run out of time before the
    /// check returns. The refusal found first still stands, so the close
    /// retries the switch.
    func testARefusalFoundBeforeATimeoutIsRetriedWhenItsRepositoryCloses() {
        let clock = Clock()
        let checks = Mutex(0)
        let owner = Mutex<GitBinaryDiscovery?>(nil)
        let compatibility = GitSwitchCompatibility(reportingCheck: { _, _, refused in
            guard checks.withLock({ $0 += 1; return $0 }) == 1 else { return (nil, 2) }
            refused("Git 2.39.5 can’t operate on the open repository “widgets”: fatal: unknown repository extension found")
            // “widgets” closes while slower repositories are checked, and
            // validation runs out of time before the check returns.
            owner.withLock { $0 }?.retryRefusedSwitch()
            clock.advance(31)
            return ("Git 2.39.5 can’t operate on the open repositories “widgets” and “gadgets”: fatal: unknown repository extension found", 1)
        }, commit: { _, publish in
            publish()
            return true
        })
        let preference = Mutex<String?>("/old")
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in ["/old": "git version 2.54.0", "/older": "git version 2.39.5"][path] },
                                           locations: [], timing: clock.timing, compatibility: compatibility)
        owner.withLock { $0 = discovery }
        defer { owner.withLock { $0 = nil } }
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/older" }

        discovery.start()

        let switched = expectation(for: NSPredicate { _, _ in discovery.path == "/older" }, evaluatedWith: nil)
        wait(for: [switched], timeout: 5)
        XCTAssertEqual(checks.withLock { $0 }, 2)
    }

    /// A validation that a newer one replaces while it checks the open
    /// repositories stops before the next repository: its probes would only
    /// keep the probe runner's workers from the newer validation.
    func testASupersededSwitchStopsCheckingTheOpenRepositories() {
        let directories = ["alpha", "beta", "gamma"].map { URL(fileURLWithPath: "/tmp/\($0)/.git", isDirectory: true) }
        let probed = Mutex<[String]>([])
        let preference = Mutex<String?>("/old")
        let owner = Mutex<GitBinaryDiscovery?>(nil)
        let compatibility = GitSwitchCompatibility(reportingCheck: { selection, remaining, refused in
            let problem = RepositoryGitCompatibility.switchProblem(
                for: selection, gitDirectories: directories, remaining: remaining, firstRefusal: refused
            ) { path, gitDirectory, _ in
                probed.withLock { $0.append("\(path) \(RepositoryGitCompatibility.displayName(for: gitDirectory))") }
                if path == "/older", gitDirectory == directories[0] {
                    // Settings changes while /older is checked.
                    preference.withLock { $0 = "/newer" }
                    owner.withLock { $0 }?.start()
                }
                return .init(problem: path == "/older" ? "fatal: unknown repository extension found" : nil)
            }
            return (problem, 1)
        }, commit: { _, publish in
            publish()
            return true
        })
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in
                                               ["/old": "git version 2.54.0", "/older": "git version 2.39.5", "/newer": "git version 2.53.0"][path]
                                           }, locations: [], compatibility: compatibility)
        owner.withLock { $0 = discovery }
        defer { owner.withLock { $0 = nil } }
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/older" }

        discovery.start()

        let switched = expectation(for: NSPredicate { _, _ in discovery.path == "/newer" }, evaluatedWith: nil)
        wait(for: [switched], timeout: 5)
        XCTAssertEqual(probed.withLock { $0.filter { $0.hasPrefix("/older ") } }, ["/older alpha"])
    }

    /// Checking a switch probes the open repositories, for up to ten seconds
    /// each, and that check must not hold one of the probe runner's two
    /// workers: two switches that a newer choice replaced while their checks
    /// still ran would otherwise leave the newest choice's `--version` probe
    /// waiting until it expired, and the newest choice would never be made.
    func testSupersededSwitchChecksLeaveTheProbeWorkersToTheNewestChoice() {
        let preference = Mutex<String?>("/old")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let compatibility = GitSwitchCompatibility(check: { selection, _ in
            if selection.path != "/newer" {
                // A repository's probe that takes a while, as a slow disk can.
                entered.signal()
                _ = release.wait(timeout: .now() + 15)
            }
            return (nil, 1)
        }, commit: { _, publish in
            publish()
            return true
        })
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in
                                               ["/old": "git version 2.54.0", "/first": "git version 2.50.0",
                                                "/second": "git version 2.51.0", "/newer": "git version 2.53.0"][path]
                                           }, locations: [], compatibility: compatibility)
        XCTAssertTrue(discovery.accept("/old"))
        for held in ["/first", "/second"] {
            preference.withLock { $0 = held }
            discovery.start()
            XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "\(held)'s check began")
        }
        preference.withLock { $0 = "/newer" }

        discovery.start()

        let switched = expectation(for: NSPredicate { _, _ in discovery.path == "/newer" }, evaluatedWith: nil)
        wait(for: [switched], timeout: 4)
    }

    func testLiveProbeCancellationReapsItsOwnedProcess() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("probe process's pid")
        let completed = expectation(description: "The actual PBTask probe times out")
        let runner = GitDiscoveryProbeRunner()
        runner.run(path: "/bin/sh", arguments: ["-c", "echo $$ > \"$1\"; exec /bin/sleep 30", "sh", pidFile.path], timeout: 1) { result in
            guard case .timedOut = result else { XCTFail("Stalled probe must time out"); completed.fulfill(); return }
            completed.fulfill()
        }
        let started = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: pidFile.path) }, object: nil)
        wait(for: [started, completed], timeout: 4)
        let pid = try XCTUnwrap(try Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let reaped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in kill(pid, 0) == -1 && errno == ESRCH }, object: nil)
        wait(for: [reaped], timeout: 4)
    }

    @MainActor func testDiscoveryWaitPolicyMergesImmediateRequestsAndKeepsNewLifecyclesIndependent() {
        var policy = AutoFetchDiscoveryWaitState()
        policy.begin(generation: 3, immediate: false)
        for _ in 0 ..< 120 {
            XCTAssertTrue(policy.mergeIfWaiting(generation: 3, immediate: false))
        }
        XCTAssertTrue(policy.mergeIfWaiting(generation: 3, immediate: true))
        XCTAssertFalse(policy.mergeIfWaiting(generation: 4, immediate: false))
        XCTAssertNil(policy.finish(generation: 4))
        XCTAssertEqual(policy.finish(generation: 3), true)
        XCTAssertNil(policy.finish(generation: 3))
        policy.begin(generation: 4, immediate: false)
        XCTAssertNil(policy.finish(generation: 3))
        XCTAssertEqual(policy.finish(generation: 4), false)
        policy.begin(generation: 5, immediate: true)
        policy.cancel()
        XCTAssertNil(policy.finish(generation: 5))
    }
}

@MainActor
final class GitDiscoveryPresentationTests: XCTestCase {
    private final class ParentWindow: NSWindow {
        var available = true
        override var isVisible: Bool {
            available
        }

        override var canBecomeKey: Bool {
            true
        }
    }

    func testWarningWaitsForAWindowAndNeverBlocksReadinessOrMainQueueWork() {
        let center = NotificationCenter()
        let parent = ParentWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        parent.available = false
        var presentations: [NSAlert] = []
        var completions: [(NSApplication.ModalResponse) -> Void] = []
        let presenter = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, presentSheet: { alert, window, completion in
            XCTAssertTrue(window === parent)
            presentations.append(alert)
            completions.append(completion)
        })
        let selection = GitBinarySelection(path: "/validated", version: "2.50.1")
        presenter.publish(selection: selection, rejected: "/invalid")
        XCTAssertTrue(presentations.isEmpty)
        parent.available = true
        center.post(name: NSWindow.didBecomeKeyNotification, object: parent)
        XCTAssertEqual(presentations.count, 1)
        XCTAssertTrue(presentations[0].informativeText.contains("/validated"))
        let responsive = expectation(description: "A pending warning does not block the main queue")
        DispatchQueue.main.async { responsive.fulfill() }
        wait(for: [responsive], timeout: 3)
        presenter.publish(selection: selection, rejected: "/invalid")
        XCTAssertEqual(presentations.count, 1)
        completions[0](.alertFirstButtonReturn)
        center.post(name: NSWindow.didBecomeMainNotification, object: parent)
        XCTAssertEqual(presentations.count, 1, "A dismissed warning is deduplicated")
    }

    func testARefusedSwitchExplainsWhichOpenRepositoryNeedsTheCurrentGit() throws {
        let parent = ParentWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        var presentations: [NSAlert] = []
        let center = NotificationCenter()
        let refusals = Mutex(0)
        let observer = center.addObserver(forName: .PBGitBinaryPreferenceRefused, object: nil, queue: nil) { _ in refusals.withLock { $0 += 1 } }
        defer { center.removeObserver(observer) }
        let presenter = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, presentSheet: { alert, _, _ in
            presentations.append(alert)
        })
        let reason = "Git 2.39.5 can’t operate on the open repository “widgets”: fatal: unknown repository extension found:\n\trefstorage"

        presenter.publish(selection: GitBinarySelection(path: "/usr/bin/git", version: "2.54.0"), rejected: "/usr/local/bin/git", reason: reason)
        XCTAssertEqual(refusals.withLock { $0 }, 1, "Observers of the selected Git learn of the refusal")
        presenter.publish(selection: GitBinarySelection(path: "/usr/bin/git", version: "2.54.0"), rejected: "/invalid")
        XCTAssertEqual(refusals.withLock { $0 }, 1, "An invalid path is not a refusal")
        presenter.publish(selection: GitBinarySelection(path: "/usr/bin/git", version: "2.54.0"), rejected: "/usr/local/bin/git", reason: reason)

        let alert = try XCTUnwrap(presentations.last)
        XCTAssertEqual(alert.messageText, "The selected Git can’t be used")
        // NSAlert drops the tab Git indents the extension name with.
        let text = alert.informativeText
        XCTAssertTrue(text.hasPrefix("“/usr/local/bin/git” can’t replace the current Git. Git 2.39.5 can’t operate on the open repository “widgets”: "), text)
        XCTAssertTrue(text.contains("unknown repository extension found:"), text)
        XCTAssertTrue(text.contains("refstorage"), text)
        XCTAssertTrue(text.hasSuffix("\n\nStill using /usr/bin/git. Half Dark tries the switch again whenever an open repository closes, or you can choose a newer Git."), text)
        alert.layout()
        try attachScreenshot(of: alert.window, named: "Git switch refused for an open reftable repository")
    }

    func testObsoleteQueuedWarningsAreDiscardedAndSelectionNotificationsAreDeduplicated() {
        let center = NotificationCenter()
        let parent = ParentWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        parent.available = false
        var warnings: [String] = []
        let changes = Mutex(0)
        let observer = center.addObserver(forName: .PBGitBinaryDidChange, object: nil, queue: nil) { _ in changes.withLock { $0 += 1 } }
        defer { center.removeObserver(observer) }
        let presenter = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, presentSheet: { alert, _, _ in warnings.append(alert.informativeText) })
        let first = GitBinarySelection(path: "/first", version: "2.50.1")
        let second = GitBinarySelection(path: "/second", version: "2.51.0")
        presenter.publish(selection: first, rejected: "/invalid")
        presenter.invalidateWarning()
        presenter.publish(selection: second, rejected: nil)
        presenter.publishSelection(second)
        parent.available = true
        center.post(name: NSWindow.didBecomeKeyNotification, object: parent)
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(changes.withLock { $0 }, 2)
        presenter.publish(selection: second, rejected: "")
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("Automatic Git discovery"))
        XCTAssertTrue(warnings[0].contains("/second"))
        presenter.invalidateWarning()
    }

    func testSelectionNotificationCannotPresentThePreviousPendingWarning() {
        let center = NotificationCenter()
        let parent = ParentWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        parent.available = false
        let warnings = Mutex<[String]>([])
        let presenter = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, presentSheet: { alert, _, _ in warnings.withLock { $0.append(alert.informativeText) } })
        presenter.publish(selection: nil, rejected: "/obsolete")
        let observer = center.addObserver(forName: .PBGitBinaryDidChange, object: nil, queue: nil) { _ in
            center.post(name: NSWindow.didBecomeKeyNotification, object: parent)
        }
        defer { center.removeObserver(observer); presenter.invalidateWarning() }
        parent.available = true
        presenter.publish(selection: GitBinarySelection(path: "/validated", version: "2.50.1"), rejected: "/current")
        XCTAssertEqual(warnings.withLock { $0.count }, 1)
        XCTAssertTrue(warnings.withLock { $0.allSatisfy { $0.contains("/current") && !$0.contains("/obsolete") } })
    }

    func testWarningDismissalReentrancySeesOnlyTheCommittedReplacement() {
        let center = NotificationCenter()
        let parent = ParentWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        var warnings: [String] = []
        var completions: [(NSApplication.ModalResponse) -> Void] = []
        let presenter = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, presentSheet: { alert, _, complete in
            warnings.append(alert.informativeText); completions.append(complete)
        }, dismissSheet: { _ in center.post(name: NSWindow.didEndSheetNotification, object: parent) })
        presenter.publish(selection: nil, rejected: "/obsolete")
        presenter.publish(selection: GitBinarySelection(path: "/valid", version: "2.50.1"), rejected: "/current")
        XCTAssertEqual(warnings.count, 2)
        XCTAssertTrue(warnings.last?.contains("/current") == true)
        completions[0](.alertFirstButtonReturn)
        center.post(name: NSWindow.didBecomeKeyNotification, object: parent)
        XCTAssertEqual(warnings.count, 2)
        presenter.publish(selection: GitBinarySelection(path: "/valid", version: "2.50.1"), rejected: nil)
        XCTAssertEqual(warnings.count, 2, "Successful replacement cannot re-present the dismissed warning")
    }

    func testInterruptedWarningsRecurAndStaleCompletionsCannotAcknowledgeANewerPresentation() {
        let center = NotificationCenter()
        let parent = ParentWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        var completions: [(NSApplication.ModalResponse) -> Void] = []
        let presenter = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, presentSheet: { _, _, complete in completions.append(complete) })
        let selection = GitBinarySelection(path: "/validated", version: "2.50.1")
        presenter.publish(selection: selection, rejected: "/invalid")
        XCTAssertEqual(completions.count, 1)
        presenter.invalidateWarning()
        presenter.publish(selection: selection, rejected: "/invalid")
        XCTAssertEqual(completions.count, 2, "Programmatic dismissal must not acknowledge a warning")
        guard completions.count == 2 else { return }
        completions[0](.alertFirstButtonReturn)
        presenter.publish(selection: selection, rejected: "/different")
        XCTAssertEqual(completions.count, 3)
        completions[1](.abort)
        center.post(name: NSWindow.didBecomeKeyNotification, object: parent)
        XCTAssertEqual(completions.count, 3, "A stale completion must not clear the active presentation")
        completions[2](.alertFirstButtonReturn)
        presenter.invalidateWarning()
        presenter.publish(selection: selection, rejected: "/different")
        XCTAssertEqual(completions.count, 3, "An acknowledged unchanged warning stays deduplicated across revalidation")
        presenter.publish(selection: selection, rejected: nil)
        presenter.publish(selection: selection, rejected: "/different")
        XCTAssertEqual(completions.count, 4, "Successful validation clears acknowledgement")
        presenter.invalidateWarning()
    }

    func testAbortedPresentationWaitsForAnAvailableOwnerAndCanRecur() {
        let center = NotificationCenter()
        let parent = ParentWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        var completions: [(NSApplication.ModalResponse) -> Void] = []
        let presenter = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, presentSheet: { _, _, complete in completions.append(complete) })
        presenter.publish(selection: nil, rejected: "/invalid")
        XCTAssertEqual(completions.count, 1)
        parent.available = false
        completions[0](.abort)
        center.post(name: NSWindow.didBecomeMainNotification, object: parent)
        XCTAssertEqual(completions.count, 1)
        parent.available = true
        center.post(name: NSWindow.didBecomeMainNotification, object: parent)
        XCTAssertEqual(completions.count, 2, "Aborted presentation remains unacknowledged")
        presenter.invalidateWarning()
    }

    func testSharedPresentationSuppressesHostedTestsWhileExplicitInstancesRemainEnabled() {
        XCTAssertFalse(GitDiscoveryWarningPolicy.shouldPresentAutomatically(environment: ["XCTestConfigurationFilePath": "/hosted.xctestconfiguration"]))
        XCTAssertTrue(GitDiscoveryWarningPolicy.shouldPresentAutomatically(environment: [:]))
        XCTAssertTrue(GitDiscoveryWarningPolicy.shouldPresentAutomatically(environment: ["GITX_UITEST_REPO": "/fixture"]))
        XCTAssertFalse(GitBinaryDiscoveryPresenter.shared.automaticPresentationEnabled)
        let center = NotificationCenter()
        let parent = ParentWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let changes = Mutex(0)
        let observer = center.addObserver(forName: .PBGitBinaryDidChange, object: nil, queue: nil) { _ in changes.withLock { $0 += 1 } }
        defer { center.removeObserver(observer) }
        let disabled = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, automaticPresentationEnabled: false,
                                                   presentSheet: { _, _, _ in XCTFail("Hosted-test suppression must not present sheets") })
        disabled.publish(selection: GitBinarySelection(path: "/validated", version: "2.50.1"), rejected: "/invalid")
        center.post(name: NSWindow.didBecomeKeyNotification, object: parent)
        XCTAssertEqual(changes.withLock { $0 }, 1, "Sheet suppression must preserve discovery notifications")
        var presented = false
        let explicit = GitBinaryDiscoveryPresenter(center: center, windows: { [parent] }, presentSheet: { _, _, _ in presented = true })
        explicit.publish(selection: nil, rejected: "/invalid")
        XCTAssertTrue(presented, "Explicit instances retain real injectable presentation in hosted tests")
        explicit.invalidateWarning()
    }

    func testAvailabilityCallbacksRunBeforeAnIndependentWarningObserver() {
        let order = Mutex<[String]>([])
        let completed = expectation(description: "Availability and notification both finish")
        completed.expectedFulfillmentCount = 2
        let discovery = GitBinaryDiscovery(preference: { "/invalid" }, environment: [:], output: { path, _ in
            path == "/known" ? "git version 2.50.1" : nil
        }, locations: ["/known"], notify: { _, rejected, _ in
            XCTAssertEqual(rejected, "/invalid")
            order.withLock { $0.append("warning") }
            completed.fulfill()
        })
        discovery.whenAvailable { path, error in
            XCTAssertEqual(path, "/known")
            XCTAssertNil(error)
            order.withLock { $0.append("available") }
            completed.fulfill()
        }
        wait(for: [completed], timeout: 3)
        XCTAssertEqual(order.withLock { $0 }, ["available", "warning"])
    }
}

/// The Objective-C notification tests call these selectors through their existing fixture interface.
@objc(PBAutoFetchWindowControllerSpy)
private final class AutoFetchNotificationWindowFixture: GitX.PBGitWindowController {
    @objc var showHistoryCount = 0
    @objc var testHistoryViewController: PBGitHistoryController?

    override func showHistoryView(_: Any?) {
        showHistoryCount += 1
    }

    override var window: NSWindow? {
        get { nil }
        set { super.window = newValue }
    }

    override var historyViewController: PBGitHistoryController? {
        testHistoryViewController
    }
}

@MainActor
@objc(PBAutoFetchWindowFixtureFactory)
// Called by GitXFeatureTests.m; the factory initializes resilient Swift metadata before Objective-C use.
// swiftlint:disable:next unused_declaration
final class AutoFetchWindowFixtureFactory: NSObject {
    // Objective-C fixture callers are invisible to semantic Swift analysis.
    // swiftlint:disable:next unused_declaration
    @objc static func makeWindow() -> GitX.PBGitWindowController {
        AutoFetchNotificationWindowFixture(window: nil)
    }
}

final class AutoFetchGitSelectionTests: XCTestCase {
    // swift6-safety-justification: Immutable gates coordinate worker access, and the manager locks its lifecycle.
    private final nonisolated class LifetimeProbe: GitX.PBAutoFetchManager, @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let released: XCTestExpectation

        init(discovery: GitBinaryDiscovery, released: XCTestExpectation) {
            self.released = released
            super.init(gitDiscovery: discovery)
        }

        @MainActor override func candidateRepositoryURLs() -> [String: URL] {
            ["fixture": URL(fileURLWithPath: "/fixture")]
        }

        override func fetchRepository(at url: URL, key: String, generation: UInt) {
            XCTAssertFalse(Thread.isMainThread)
            entered.signal()
            XCTAssertEqual(finish.wait(timeout: .now() + 10), .success)
        }

        deinit {
            XCTAssertTrue(Thread.isMainThread, "The worker must release the final manager reference on main")
            released.fulfill()
        }
    }

    @MainActor func testScheduledFetchRetainsManagerUntilWorkerReturns() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "PBAutoFetchScope")
        defer { defaults.set(previous, forKey: "PBAutoFetchScope") }
        defaults.set(2, forKey: "PBAutoFetchScope")
        let discovery = GitBinaryDiscovery(preference: { nil }, environment: [:], output: { _, _ in "git version 2.50.1" })
        XCTAssertTrue(discovery.accept("/ready"))
        let released = expectation(description: "Admitted fetch releases its owner")
        var manager: LifetimeProbe? = LifetimeProbe(discovery: discovery, released: released)
        weak let owner = manager
        let finish = manager?.finish
        manager?.evaluateRepositoriesForImmediateFetch(true)
        XCTAssertEqual(manager?.entered.wait(timeout: .now() + 5), .success)
        manager?.stop()
        manager = nil
        XCTAssertNotNil(owner)
        finish?.signal()
        wait(for: [released], timeout: 5)
        XCTAssertNil(owner)
    }

    // swift6-safety-justification: Evaluation state stays on MainActor; inherited lifecycle fields use the manager's lock.
    private final nonisolated class EvaluationProbe: GitX.PBAutoFetchManager, @unchecked Sendable {
        @MainActor var evaluations = 0
        @MainActor override func candidateRepositoryURLs() -> [String: URL] {
            evaluations += 1; return [:]
        }
    }

    // swift6-safety-justification: Configuration is immutable, recorded paths use Mutex, and inherited lifecycle state uses the manager's lock.
    private final nonisolated class FetchProbe: GitX.PBAutoFetchManager, @unchecked Sendable {
        let discovery: GitBinaryDiscovery
        let replacement: String
        let paths = Mutex<[String]>([])
        init(discovery: GitBinaryDiscovery, replacement: String) {
            self.discovery = discovery
            self.replacement = replacement
            super.init(gitDiscovery: discovery)
        }

        override func task(forRepositoryURL url: URL, arguments: [String]) -> PBTask {
            let task = super.task(forRepositoryURL: url, arguments: arguments)
            GitXTestGitFixture.prepare(task)
            let first = paths.withLock { paths in paths.append(task.value(forKey: "launchPath") as? String ?? "missing"); return paths.count == 1 }
            if first {
                XCTAssertTrue(discovery.accept(replacement))
            }
            return task
        }
    }

    @MainActor func testTaskWithoutASelectionFailsInsteadOfLaunchingAnotherGit() {
        let discovery = GitBinaryDiscovery(preference: { nil }, environment: [:], output: { _, _ in nil }, locations: [])
        let manager = GitX.PBAutoFetchManager(gitDiscovery: discovery)
        let task = manager.task(forRepositoryURL: GitXTestGitEnvironment.temporaryDirectory, arguments: ["--version"])
        GitXTestGitFixture.prepare(task)
        XCTAssertNil(discovery.currentSelection)
        XCTAssertEqual(task.value(forKey: "launchPath") as? String, "")
        XCTAssertThrowsError(try task.launch())
    }

    @MainActor func testRepeatedTimerRequestsInstallOneWaiterAndOneEvaluation() {
        let previous = UserDefaults.standard.object(forKey: "PBAutoFetchScope")
        UserDefaults.standard.set(2, forKey: "PBAutoFetchScope")
        defer { UserDefaults.standard.set(previous, forKey: "PBAutoFetchScope") }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let discovery = GitBinaryDiscovery(preference: { "/delayed" }, environment: [:], output: { _, _ in
            _ = release.wait(timeout: .now() + 10)
            return "git version 2.50.1"
        })
        let manager = EvaluationProbe(gitDiscovery: discovery)
        defer { manager.stop() }
        for _ in 0 ..< 120 {
            manager.evaluateRepositoriesForImmediateFetch(false)
        }
        manager.evaluateRepositoriesForImmediateFetch(true)
        XCTAssertEqual(manager.evaluations, 0)
        let complete = expectation(description: "Discovery and the one pending evaluation finish")
        discovery.whenAvailable { _, _ in
            DispatchQueue.main.async { complete.fulfill() }
        }
        release.signal()
        wait(for: [complete], timeout: 3)
        XCTAssertEqual(manager.evaluations, 1)
    }

    @MainActor func testStopAndRestartRevokeTheOldWaiterWithoutConsumingTheNewOne() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "PBAutoFetchScope")
        defer { defaults.set(previous, forKey: "PBAutoFetchScope") }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let discovery = GitBinaryDiscovery(preference: { "/delayed" }, environment: [:], output: { _, _ in
            _ = release.wait(timeout: .now() + 10)
            return "git version 2.50.1"
        })
        let manager = EvaluationProbe(gitDiscovery: discovery)
        defer { manager.stop() }
        // Starting with scope=none avoids unrelated notification authorization.
        defaults.set(0, forKey: "PBAutoFetchScope")
        manager.start()
        defaults.set(2, forKey: "PBAutoFetchScope")
        manager.evaluateRepositoriesForImmediateFetch(false)
        manager.stop()
        defaults.set(0, forKey: "PBAutoFetchScope")
        manager.start()
        defaults.set(2, forKey: "PBAutoFetchScope")
        manager.evaluateRepositoriesForImmediateFetch(true)
        let completed = expectation(description: "Only the restarted manager generation evaluates")
        discovery.whenAvailable { _, _ in DispatchQueue.main.async { completed.fulfill() } }
        release.signal()
        wait(for: [completed], timeout: 3)
        XCTAssertEqual(manager.evaluations, 1)
    }

    @MainActor func testActualFetchCommandsKeepTheirInjectedSelectionAfterItChanges() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = directory.appendingPathComponent("repository")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        _ = try GTRepository.initializeEmpty(atFileURL: repository, options: nil)
        let log = directory.appendingPathComponent("fetch wrapper's commands")
        let old = directory.appendingPathComponent("old-git")
        let new = directory.appendingPathComponent("new-git")
        for (path, label) in [(old, "old"), (new, "new")] {
            try "#!/bin/sh\nprintf '\(label)\\n' >> \(PBTerminalUtil.shellQuote(log.path))\nexec /usr/bin/git \"$@\"\n".write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }
        let discovery = GitBinaryDiscovery(preference: { nil }, environment: [:], output: { _, _ in "git version 2.50.1" })
        XCTAssertTrue(discovery.accept(old.path))
        let manager = FetchProbe(discovery: discovery, replacement: new.path)
        manager.fetchRepository(at: repository, key: repository.path, generation: 0)
        let drained = expectation(description: "Fetch publication drains before fixture removal")
        DispatchQueue.main.async { manager.stop(); drained.fulfill() }
        wait(for: [drained], timeout: 5)
        XCTAssertEqual(discovery.path, new.path)
        XCTAssertEqual(manager.paths.withLock { $0 }, [old.path, old.path, old.path])
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "old\nold\nold\n")
    }
}

final class RepositoryScriptOpenPolicyTests: XCTestCase {
    func testOptionsUseLiteralExpectedActionsFiltersAndOrderedRevisionArguments() {
        let cases: [([String], RepositoryScriptOpenOptions.Action, Int?, [String])] = [
            ([], .none, nil, []),
            (["-c", "HEAD"], .commit, nil, []),
            (["--commit"], .commit, nil, []),
            (["--all"], .history, 0, []),
            (["--local", "topic"], .history, 1, ["topic"]),
            (["--branch", "--max-count=7", "HEAD"], .history, 2, ["--max-count=7", "HEAD"]),
            (["topic"], .history, nil, ["topic"]),
            (["--max-count=7", "HEAD"], .history, nil, ["--max-count=7", "HEAD"]),
        ]
        for (arguments, action, filter, revisions) in cases {
            let result = RepositoryScriptOpenOptions(arguments)
            XCTAssertEqual(result.action, action)
            XCTAssertEqual(result.branchFilter, filter)
            XCTAssertEqual(result.revisions, revisions)
        }
        XCTAssertTrue(RepositoryScriptOpenOptionsBridge(arguments: nil).isEmpty)
    }
}

final class RepositoryGitLoaderLifecycleTests: XCTestCase {
    func testInstallationRequiresBothLoadersAndRejectsReplacedGenerationsAndRepositories() {
        let firstOwner = NSObject()
        let secondOwner = NSObject()
        let first = RepositoryGitLoaderLifecycle.Identity(repository: ObjectIdentifier(firstOwner), selection: .init(path: "/first", version: "2.50.1"))
        let second = RepositoryGitLoaderLifecycle.Identity(repository: ObjectIdentifier(secondOwner), selection: first.selection)
        let replacement = RepositoryGitLoaderLifecycle.Identity(repository: first.repository, selection: .init(path: "/second", version: "2.51.0"))
        var policy = RepositoryGitLoaderLifecycle()
        XCTAssertTrue(policy.requiresInstallation(first, hasFocus: true, hasStatus: true))
        policy.didInstall(first)
        let original = policy.generation
        XCTAssertFalse(policy.requiresInstallation(first, hasFocus: true, hasStatus: true))
        XCTAssertTrue(policy.requiresInstallation(first, hasFocus: false, hasStatus: true))
        XCTAssertTrue(policy.requiresInstallation(first, hasFocus: true, hasStatus: false))
        XCTAssertTrue(policy.requiresInstallation(second, hasFocus: true, hasStatus: true))
        XCTAssertTrue(policy.requiresInstallation(replacement, hasFocus: true, hasStatus: true))
        XCTAssertTrue(policy.accepts(generation: original, identity: first))
        XCTAssertFalse(policy.accepts(generation: original, identity: second))
        policy.invalidate()
        XCTAssertFalse(policy.accepts(generation: original, identity: first))
        policy.didInstall(replacement)
        XCTAssertFalse(policy.accepts(generation: original, identity: replacement))
        XCTAssertTrue(policy.accepts(generation: policy.generation, identity: replacement))
    }
}

final class RepositoryWindowOwnershipTests: XCTestCase {
    @MainActor
    func testDefaultPullIntentKeepsExplicitTargetsAndRejectsNonBranchesWithoutReadingHead() {
        let branch = PBGitRef(string: "refs/heads/explicit")
        let head = PBGitRef(string: "refs/heads/checked-out")
        var headReads = 0
        let capture = { headReads += 1; return head }
        XCTAssertEqual(RepositoryDefaultPullIntent(representedObject: branch).resolve(checkedOutBranch: capture)?.ref, "refs/heads/explicit")
        XCTAssertEqual(headReads, 0)
        XCTAssertEqual(RepositoryDefaultPullIntent(representedObject: nil).resolve(checkedOutBranch: capture)?.ref, "refs/heads/checked-out")
        XCTAssertEqual(headReads, 1)
        let invalidValues: [Any] = ["origin", PBGitRef(string: "refs/remotes/origin/main"), PBGitRef(string: "refs/tags/release")]
        for invalid in invalidValues {
            let intent = RepositoryDefaultPullIntent(representedObject: invalid)
            XCTAssertFalse(intent.isValid)
            XCTAssertNil(intent.resolve(checkedOutBranch: capture))
        }
        XCTAssertEqual(headReads, 1)
        XCTAssertNil(RepositoryDefaultPullIntent(representedObject: nil).resolve(checkedOutBranch: { nil }))
        XCTAssertNil(RepositoryDefaultPullIntent(representedObject: nil).resolve(checkedOutBranch: { PBGitRef(string: "HEAD") }))
    }

    func testMetadataDeliveryDoesNotRequireActivationOrPreferenceIntent() {
        let empty = GitX.RepositoryWindowRefreshIntents()
        XCTAssertTrue(GitX.RepositoryWindowRefreshDelivery(metadataIsCurrent: false, intent: empty).preparesMetadata)
        XCTAssertFalse(GitX.RepositoryWindowRefreshDelivery(metadataIsCurrent: true, intent: empty).preparesMetadata)
        var activation = empty
        activation.record(activated: true)
        XCTAssertTrue(GitX.RepositoryWindowRefreshDelivery(metadataIsCurrent: true, intent: activation).preparesMetadata)
        var preferences = empty
        preferences.record(preferences: true)
        XCTAssertTrue(GitX.RepositoryWindowRefreshDelivery(metadataIsCurrent: true, intent: preferences).preparesMetadata)
    }

    func testEveryOwnerChangeRevokesPreviousResultsAndCloseIsTerminal() {
        let repository = NSObject()
        let otherRepository = NSObject()
        let window = NSObject()
        let otherWindow = NSObject()
        let document = NSObject()
        let initial = RepositoryWindowOwnership.Identity(repository: ObjectIdentifier(repository), window: ObjectIdentifier(window), document: nil)
        var policy = RepositoryWindowOwnership()
        XCTAssertNil(policy.identity)
        policy.install(initial)
        let generation = policy.generation
        XCTAssertTrue(policy.accepts(initial, generation: generation))
        for replacement in [
            RepositoryWindowOwnership.Identity(repository: ObjectIdentifier(otherRepository), window: ObjectIdentifier(window), document: nil),
            RepositoryWindowOwnership.Identity(repository: ObjectIdentifier(repository), window: ObjectIdentifier(otherWindow), document: nil),
            RepositoryWindowOwnership.Identity(repository: ObjectIdentifier(repository), window: ObjectIdentifier(window), document: ObjectIdentifier(document)),
        ] {
            XCTAssertFalse(policy.accepts(replacement, generation: generation))
            policy.revoke()
            XCTAssertNil(policy.identity)
            XCTAssertFalse(policy.accepts(initial, generation: generation))
            policy.install(replacement)
            XCTAssertTrue(policy.accepts(replacement, generation: policy.generation))
        }
        policy.revoke()
        policy.install(initial)
        XCTAssertFalse(policy.accepts(initial, generation: generation), "Restoring the same objects cannot restore old consent")
        policy.revoke(closing: true)
        policy.install(initial)
        XCTAssertTrue(policy.closed)
        XCTAssertNil(policy.identity)
        XCTAssertFalse(policy.accepts(initial, generation: policy.generation))
        policy.revoke()
        XCTAssertTrue(policy.closed)
    }

    func testExecutionEvidenceDoesNotTreatQueueOutcomesAsExecutedFailures() {
        XCTAssertFalse(GitDiscoveryProbeResult.busy.executionBegan)
        XCTAssertFalse(GitDiscoveryProbeResult.cancelled(started: false).executionBegan)
        XCTAssertFalse(GitDiscoveryProbeResult.timedOut(started: false).executionBegan)
        XCTAssertTrue(GitDiscoveryProbeResult.cancelled(started: true).executionBegan)
        XCTAssertTrue(GitDiscoveryProbeResult.timedOut(started: true).executionBegan)
        XCTAssertTrue(GitDiscoveryProbeResult.output(nil).executionBegan)
    }
}

@MainActor
final class RepositoryGitDirectoryIdentityTests: XCTestCase {
    func testOneDecisionReusesSuccessfulAndMissingLookupsButANewDecisionRevalidates() {
        let root = URL(fileURLWithPath: "/fixture/repository")
        let missing = URL(fileURLWithPath: "/fixture/missing")
        var calls: [URL] = []
        var gitDirectory = root.appendingPathComponent(".git")
        var decision = RepositoryGitDirectoryIdentity { url in calls.append(url); return url == root ? gitDirectory : nil }
        XCTAssertEqual(decision.discover(for: root), gitDirectory)
        gitDirectory = root.appendingPathComponent("replacement.git")
        XCTAssertEqual(decision.discover(for: root), root.appendingPathComponent(".git"))
        XCTAssertNil(decision.discover(for: missing))
        XCTAssertNil(decision.discover(for: missing))
        XCTAssertEqual(calls, [root, missing])
        var afterWait = RepositoryGitDirectoryIdentity { url in calls.append(url); return gitDirectory }
        XCTAssertEqual(afterWait.discover(for: root), gitDirectory)
        XCTAssertEqual(calls, [root, missing, root])
        XCTAssertNil(RepositoryGitDirectoryIdentity.normalized(nil))
    }
}
