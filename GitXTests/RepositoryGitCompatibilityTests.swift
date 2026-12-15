import AppKit
@testable import GitX
import Synchronization
import XCTest

/// A repository can use a format extension, such as reftable's refStorage,
/// that libgit2 opens and the Git selected in Settings cannot. GitX checks the
/// selected Git when such a repository opens, and before switching Git while
/// one is open.
@MainActor
final class RepositoryGitCompatibilityTests: XCTestCase {
    private let capableGit = GitBinarySelection(path: "/usr/bin/git", version: "2.54.0")

    func testRepositoryWithoutFormatExtensionsIsNeverProbed() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "files")
        defer { fixture.remove() }
        XCTAssertEqual(try fixture.git(["config", "core.repositoryformatversion"]), "0")
        let repository = try PBGitRepository(url: fixture.url)
        let probes = ProbeLog(result: "must not run")

        XCTAssertNil(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: capableGit, probe: probes.probe))

        XCTAssertEqual(probes.calls, [])
        XCTAssertFalse(RepositoryGitCompatibility.trackedGitDirectories.contains(standardized(fixture.url.appendingPathComponent(".git"))))
    }

    func testReftableRepositoryOpensWithACapableGitAndIsTrackedUntilClosed() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let repository = try PBGitRepository(url: fixture.url)
        let gitDirectory = standardized(fixture.url.appendingPathComponent(".git"))

        XCTAssertNil(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: capableGit,
                                                          probe: RepositoryGitCompatibility.probe))
        XCTAssertTrue(RepositoryGitCompatibility.trackedGitDirectories.contains(gitDirectory))

        RepositoryGitCompatibility.repositoryDidClose(repository)
        XCTAssertFalse(RepositoryGitCompatibility.trackedGitDirectories.contains(gitDirectory))
        RepositoryGitCompatibility.repositoryDidClose(repository)
        RepositoryGitCompatibility.repositoryDidClose(nil)
    }

    func testAGitThatCannotReadTheFormatRefusesTheOpen() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let olderGit = try makeOlderGit()
        defer { try? FileManager.default.removeItem(at: olderGit.deletingLastPathComponent()) }
        let selection = GitBinarySelection(path: olderGit.path, version: "2.39.5")
        let repository = try PBGitRepository(url: fixture.url)
        let name = fixture.url.lastPathComponent
        let reported = "fatal: unknown repository extension found:\n\trefstorage"

        let error = try XCTUnwrap(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: selection,
                                                                       probe: RepositoryGitCompatibility.probe))

        XCTAssertEqual(error.domain, PBGitXErrorDomain)
        XCTAssertEqual(error.localizedDescription, "Half Dark can’t use the selected Git with “\(name)”")
        XCTAssertEqual(error.localizedFailureReason, "Git 2.39.5 at \(olderGit.path) can’t operate on \(fixture.url.path): \(reported)")
        XCTAssertEqual(
            error.localizedRecoverySuggestion,
            "“\(name)” uses a repository format that Git 2.39.5 (\(olderGit.path)) can’t operate on. "
                + "Choose a newer Git in Settings, then open the repository again.\n\nGit reported: \(reported)"
        )
        XCTAssertEqual(error.localizedRecoveryOptions, ["Open Settings…", "Cancel"])
        XCTAssertTrue(error.recoveryAttempter is RepositoryGitCompatibilityRecoveryAttempter)
        XCTAssertFalse(RepositoryGitCompatibility.trackedGitDirectories.contains(standardized(fixture.url.appendingPathComponent(".git"))))

        let alert = NSAlert(error: error)
        XCTAssertEqual(alert.buttons.map(\.title), ["Open Settings…", "Cancel"])
        alert.layout()
        try attachScreenshot(of: alert.window, named: "Selected Git cannot operate on a reftable repository")
    }

    func testProbeReportsGitsOwnErrorOrAFallbackWhenItSaysNothing() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXSilentGit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let silent = directory.appendingPathComponent("git")
        try Data("#!/bin/sh\nexit 3\n".utf8).write(to: silent)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: silent.path)

        let problem = try XCTUnwrap(RepositoryGitCompatibility.probe(gitPath: silent.path, gitDirectory: directory))

        XCTAssertFalse(problem.isEmpty)
        XCTAssertNil(RepositoryGitCompatibility.probe(gitPath: "/usr/bin/true", gitDirectory: directory))
    }

    /// Opening a repository whose git directory is gone gets Git's own
    /// error, like any other repository Git cannot use.
    func testProbingAMissingGitDirectoryReportsAProblem() {
        let removed = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitXRemovedRepository-\(UUID().uuidString)/.git", isDirectory: true)

        XCTAssertNotNil(RepositoryGitCompatibility.probe(gitPath: "/usr/bin/git", gitDirectory: removed))
    }

    /// A repository deleted while it was open leaves nothing for any Git to
    /// operate on, so it stops holding back a switch. One that is only out of
    /// reach for now, as when a folder above it loses its permissions, still
    /// holds the switch back: it may become reachable with the old Git gone.
    func testOnlyADeletedRepositoryStopsBlockingASwitch() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.url.path)
            fixture.remove()
        }
        let olderGit = try makeOlderGit()
        defer { try? FileManager.default.removeItem(at: olderGit.deletingLastPathComponent()) }
        let older = GitBinarySelection(path: olderGit.path, version: "2.39.5")
        let repository = try PBGitRepository(url: fixture.url)
        defer { RepositoryGitCompatibility.repositoryDidClose(repository) }
        XCTAssertNil(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: capableGit,
                                                          probe: RepositoryGitCompatibility.probe))
        let gitDirectory = standardized(fixture.url.appendingPathComponent(".git"))
        XCTAssertTrue(RepositoryGitCompatibility.trackedGitDirectories.contains(gitDirectory))

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.url.path)
        XCTAssertNotNil(RepositoryGitCompatibility.switchProblem(for: older, gitDirectories: [gitDirectory],
                                                                 probe: RepositoryGitCompatibility.switchProbe),
                        "An inaccessible repository still blocks the switch")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.url.path)
        XCTAssertNotNil(RepositoryGitCompatibility.switchProblem(for: older, gitDirectories: [gitDirectory],
                                                                 probe: RepositoryGitCompatibility.switchProbe))
        fixture.remove()
        XCTAssertNil(RepositoryGitCompatibility.switchProblem(for: older, gitDirectories: [gitDirectory],
                                                              probe: RepositoryGitCompatibility.switchProbe),
                     "A deleted repository no longer blocks the switch")
    }

    /// GitX names the repository with `--git-dir` in every command, so the
    /// probe does too. Left to find it, Git refuses a bare repository under
    /// `safe.bareRepository=explicit` and follows an inherited GIT_DIR.
    func testProbeNamesTheRepositoryAsGitXCommandsDo() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let bare = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXBareReftable-\(UUID().uuidString).git", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bare) }
        try fixture.git(["clone", "--quiet", "--bare", "--ref-format=reftable", fixture.url.path, bare.path])
        let linked = fixture.url.appendingPathComponent("linked")
        try fixture.git(["worktree", "add", "--quiet", "-b", "linked-topic", linked.path])
        let explicitBareOnly = ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "safe.bareRepository", "GIT_CONFIG_VALUE_0": "explicit"]

        XCTAssertNil(RepositoryGitCompatibility.probe(gitPath: "/usr/bin/git", gitDirectory: bare, environment: explicitBareOnly))
        XCTAssertNil(RepositoryGitCompatibility.probe(gitPath: "/usr/bin/git", gitDirectory: fixture.url.appendingPathComponent(".git"),
                                                      environment: ["GIT_DIR": bare.appendingPathComponent("missing").path]))
        XCTAssertNil(RepositoryGitCompatibility.probe(gitPath: "/usr/bin/git", gitDirectory: fixture.url.appendingPathComponent(".git/worktrees/linked")))
    }

    func testSwitchProblemNamesTheOpenRepositoryTheGitCannotUse() {
        let readable = URL(fileURLWithPath: "/tmp/readable/.git", isDirectory: true)
        let unreadable = URL(fileURLWithPath: "/tmp/widgets/.git", isDirectory: true)
        let bare = URL(fileURLWithPath: "/tmp/mirror.git", isDirectory: true)
        let probes = ProbeLog(result: nil, failing: [unreadable.path: "fatal: unknown repository extension found:\n\trefstorage"])
        let selection = GitBinarySelection(path: "/usr/local/bin/git", version: "2.39.5")

        XCTAssertEqual(
            RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: [readable, unreadable, bare], probe: probes.probe),
            "Git 2.39.5 can’t operate on the open repository “widgets”: fatal: unknown repository extension found:\n\trefstorage"
        )
        XCTAssertEqual(probes.calls, [readable.path, unreadable.path, bare.path], "Every open repository is checked")
        XCTAssertNil(RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: [readable, bare], probe: probes.probe))
        XCTAssertNil(RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: [], probe: probes.probe))
        XCTAssertEqual(RepositoryGitCompatibility.displayName(for: bare), "mirror.git")
    }

    /// A refusal names each open repository that holds the switch back, up
    /// to three, then counts the rest, with the first one's problem.
    func testSwitchProblemNamesUpToThreeBlockingRepositoriesAndCountsTheRest() {
        let directories = ["alpha", "beta", "gamma", "delta", "epsilon"].map { URL(fileURLWithPath: "/tmp/\($0)/.git", isDirectory: true) }
        let probes = ProbeLog(result: "fatal: unknown repository extension found: refstorage")
        let selection = GitBinarySelection(path: "/usr/local/bin/git", version: "2.39.5")
        func problem(_ count: Int) -> String? {
            RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: Array(directories.prefix(count)), probe: probes.probe)
        }

        XCTAssertEqual(problem(2), "Git 2.39.5 can’t operate on the open repositories “alpha” and “beta”: fatal: unknown repository extension found: refstorage")
        XCTAssertEqual(problem(3), "Git 2.39.5 can’t operate on the open repositories “alpha”, “beta” and “gamma”: fatal: unknown repository extension found: refstorage")
        XCTAssertEqual(problem(5), "Git 2.39.5 can’t operate on the open repositories “alpha”, “beta”, “gamma” and 2 more: fatal: unknown repository extension found: refstorage")
    }

    /// A repository can close while a switch checks the open ones. The
    /// refusal that check reaches is out of date, so the switch is retried
    /// at once, and goes through without showing the refusal.
    func testARepositoryThatClosesWhileASwitchIsCheckedLetsItThrough() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let repository = try PBGitRepository(url: fixture.url)
        let open = Mutex(true)
        defer {
            if open.withLock({ $0 }) {
                RepositoryGitCompatibility.repositoryDidClose(repository) {}
            }
        }
        let probe = Self.olderGitRefuses(fixture.url)
        XCTAssertNil(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: GitBinarySelection(path: "/old", version: "2.54.0"),
                                                          probe: probe))
        let (compatibility, paused, resume, checks) = Self.pausingCompatibility(probe: probe, pausingAt: 1)
        let preference = Mutex<String?>("/old")
        let refusals = Mutex(0)
        let switched = expectation(description: "The switch goes through once the repository has closed")
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in ["/old": "git version 2.54.0", "/older": "git version 2.39.5"][path] },
                                           locations: [], compatibility: compatibility,
                                           notify: { selection, rejected, _ in
                                               if rejected == "/older" {
                                                   refusals.withLock { $0 += 1 }
                                               }
                                               if selection?.path == "/older" {
                                                   switched.fulfill()
                                               }
                                           })
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/older" }
        discovery.start()
        XCTAssertEqual(paused.wait(timeout: .now() + 5), .success, "The switch looked at the open repositories")

        RepositoryGitCompatibility.repositoryDidClose(repository) { discovery.retryRefusedSwitch() }
        open.withLock { $0 = false }
        resume.signal()
        wait(for: [switched], timeout: 5)

        XCTAssertEqual(discovery.path, "/older")
        XCTAssertEqual(checks(), 2)
        XCTAssertEqual(refusals.withLock { $0 }, 0, "The out-of-date refusal is not shown")
    }

    /// A repository can also close while a retry, after another one closed,
    /// checks the rest. That close retries the switch again.
    func testARepositoryThatClosesWhileARetryIsCheckedRetriesAgain() throws {
        let first = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { first.remove() }
        let second = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { second.remove() }
        let repositories = try [PBGitRepository(url: first.url), PBGitRepository(url: second.url)]
        let open = Mutex([true, true])
        defer {
            for (index, repository) in repositories.enumerated() where open.withLock({ $0[index] }) {
                RepositoryGitCompatibility.repositoryDidClose(repository) {}
            }
        }
        let refusesFirst = Self.olderGitRefuses(first.url)
        let refusesSecond = Self.olderGitRefuses(second.url)
        let probe: RepositoryGitCompatibility.Probe = { path, gitDirectory in refusesFirst(path, gitDirectory) ?? refusesSecond(path, gitDirectory) }
        for (repository, fixture) in zip(repositories, [first, second]) {
            XCTAssertNil(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: GitBinarySelection(path: "/old", version: "2.54.0"),
                                                              probe: probe))
        }
        let (compatibility, paused, resume, checks) = Self.pausingCompatibility(probe: probe, pausingAt: 2)
        let preference = Mutex<String?>("/old")
        let refusals = Mutex(0)
        let refused = expectation(description: "Both open repositories refuse the switch")
        let switched = expectation(description: "The switch goes through once both have closed")
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in ["/old": "git version 2.54.0", "/older": "git version 2.39.5"][path] },
                                           locations: [], compatibility: compatibility,
                                           notify: { selection, rejected, _ in
                                               if rejected == "/older", refusals.withLock({ $0 += 1; return $0 }) == 1 {
                                                   refused.fulfill()
                                               }
                                               if selection?.path == "/older" {
                                                   switched.fulfill()
                                               }
                                           })
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/older" }
        discovery.start()
        wait(for: [refused], timeout: 5)

        RepositoryGitCompatibility.repositoryDidClose(repositories[0]) { discovery.retryRefusedSwitch() }
        open.withLock { $0[0] = false }
        XCTAssertEqual(paused.wait(timeout: .now() + 5), .success, "The retry looked at the repository still open")
        RepositoryGitCompatibility.repositoryDidClose(repositories[1]) { discovery.retryRefusedSwitch() }
        open.withLock { $0[1] = false }
        resume.signal()
        wait(for: [switched], timeout: 5)

        XCTAssertEqual(discovery.path, "/older")
        XCTAssertEqual(checks(), 3)
        XCTAssertEqual(refusals.withLock { $0 }, 1, "Only the first refusal is shown")
    }

    /// The real switch check, which pauses after its `pausingAt`th check
    /// until `resume` is signalled.
    private nonisolated static func pausingCompatibility(probe: @escaping RepositoryGitCompatibility.Probe, pausingAt pause: Int)
        -> (GitSwitchCompatibility, paused: DispatchSemaphore, resume: DispatchSemaphore, checks: @Sendable () -> Int)
    {
        let real = RepositoryGitCompatibility.switchCompatibility(probe: probe)
        let paused = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let checks = Mutex(0)
        let compatibility = GitSwitchCompatibility(reportingCheck: { selection, remaining, refused in
            let verdict = real.check(selection, remaining, refused)
            if checks.withLock({ $0 += 1; return $0 }) == pause {
                paused.signal()
                _ = resume.wait(timeout: .now() + 10)
            }
            return verdict
        }, commit: real.commit)
        return (compatibility, paused, resume, { checks.withLock { $0 } })
    }

    /// Each repository's probe gets the time validation has left, up to the
    /// usual 10 seconds. With no time left, the switch is refused rather
    /// than published unchecked.
    func testEachRepositoryProbeGetsAtMostTheTimeLeft() {
        let directories = ["alpha", "beta"].map { URL(fileURLWithPath: "/tmp/\($0)/.git", isDirectory: true) }
        let selection = GitBinarySelection(path: "/usr/local/bin/git", version: "2.39.5")
        let timeouts = Mutex<[TimeInterval]>([])
        let left = Mutex<[TimeInterval]>([30, 4])
        let probe: RepositoryGitCompatibility.BudgetedProbe = { _, _, timeout in
            timeouts.withLock { $0.append(timeout) }
            return .compatible
        }

        XCTAssertNil(RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: directories,
                                                              remaining: { left.withLock { $0.removeFirst() } }, probe: probe))
        XCTAssertEqual(timeouts.withLock { $0 }, [10, 4])

        let problem = RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: directories, remaining: { 0 }, probe: probe)

        XCTAssertEqual(problem, "Half Dark ran out of time checking whether Git 2.39.5 can operate on the open repository “alpha”.")
        XCTAssertEqual(timeouts.withLock { $0 }.count, 2, "Nothing is probed without time left")
    }

    /// Once one repository refuses a switch, the rest are checked only to be
    /// named, and only while more than a second is left, so that the refusal
    /// reaches discovery before validation's deadline. The first refusal is
    /// reported as soon as it is found.
    func testASwitchStopsNamingRefusingRepositoriesWhenTimeRunsLow() {
        let directories = ["alpha", "beta", "gamma"].map { URL(fileURLWithPath: "/tmp/\($0)/.git", isDirectory: true) }
        let selection = GitBinarySelection(path: "/usr/local/bin/git", version: "2.39.5")
        let timeouts = Mutex<[TimeInterval]>([])
        let left = Mutex<[TimeInterval]>([30, 1.5, 0.8])
        let refusals = Mutex<[String]>([])

        let problem = RepositoryGitCompatibility.switchProblem(
            for: selection, gitDirectories: directories, remaining: { left.withLock { $0.removeFirst() } },
            firstRefusal: { refusal in refusals.withLock { $0.append(refusal) } }
        ) { _, _, timeout in
            timeouts.withLock { $0.append(timeout) }
            return .refused("fatal: unknown repository extension found: refstorage")
        }

        XCTAssertEqual(timeouts.withLock { $0 }, [10, 0.5])
        XCTAssertEqual(problem, "Git 2.39.5 can’t operate on the open repositories “alpha” and “beta”: fatal: unknown repository extension found: refstorage")
        XCTAssertEqual(refusals.withLock { $0 }, ["Git 2.39.5 can’t operate on the open repository “alpha”: fatal: unknown repository extension found: refstorage"])
    }

    /// A probe that runs out of time says nothing about its repository. Once
    /// another repository has refused the switch, one whose shortened probe
    /// timed out is left out of the warning, and naming stops, rather than
    /// blaming it with the first repository's error. Before any refusal, a
    /// timeout still refuses: the switch must not go through unchecked.
    func testATimedOutProbeNeverNamesItsRepositoryAsRefusing() {
        let directories = ["alpha", "beta", "gamma"].map { URL(fileURLWithPath: "/tmp/\($0)/.git", isDirectory: true) }
        let selection = GitBinarySelection(path: "/usr/local/bin/git", version: "2.39.5")
        let left = Mutex<[TimeInterval]>([30, 1.5, 30])
        let probed = Mutex<[String]>([])

        let problem = RepositoryGitCompatibility.switchProblem(
            for: selection, gitDirectories: directories, remaining: { left.withLock { $0.removeFirst() } }
        ) { _, gitDirectory, _ in
            probed.withLock { $0.append(RepositoryGitCompatibility.displayName(for: gitDirectory)) }
            return gitDirectory == directories[0] ? .refused("fatal: unknown repository extension found: refstorage") : .timedOut
        }

        XCTAssertEqual(problem, "Git 2.39.5 can’t operate on the open repository “alpha”: fatal: unknown repository extension found: refstorage")
        XCTAssertEqual(probed.withLock { $0 }, ["alpha", "beta"], "Naming stops at the first inconclusive probe")

        let unchecked = RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: directories, remaining: { 30 }) { _, _, _ in
            .timedOut
        }
        XCTAssertEqual(unchecked, "Half Dark ran out of time checking whether Git 2.39.5 can operate on the open repository “alpha”.")
    }

    /// The probe of a real Git reports a timeout apart from a refusal.
    func testTheSwitchProbeTellsATimeoutFromARefusal() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXSlowGit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let slowGit = directory.appendingPathComponent("git")
        try Data("#!/bin/sh\nexec /bin/sleep 10\n".utf8).write(to: slowGit)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: slowGit.path)
        let olderGit = try makeOlderGit()
        defer { try? FileManager.default.removeItem(at: olderGit.deletingLastPathComponent()) }

        XCTAssertEqual(RepositoryGitCompatibility.switchProbe(gitPath: slowGit.path, gitDirectory: directory, timeout: 0.3), .timedOut)
        guard case let .refused(problem) = RepositoryGitCompatibility.switchProbe(gitPath: olderGit.path, gitDirectory: directory, timeout: 5) else {
            return XCTFail("A Git that fails refuses the switch")
        }
        XCTAssertTrue(problem.contains("unknown repository extension"), problem)
    }

    /// Opening a document checks the Git selected in Settings the same way,
    /// and refuses the repository with that explanation.
    func testADocumentIsNotOpenedWithAGitThatCannotReadItsFormat() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let olderGit = try makeOlderGit()
        let ready = expectation(description: "The shared facade has a validated selection")
        PBGitBinary.whenAvailable { _, error in XCTAssertNil(error); ready.fulfill() }
        wait(for: [ready], timeout: 5)
        let original = try XCTUnwrap(PBGitBinary.path())
        defer {
            XCTAssertTrue(PBGitBinary.accept(original) && PBGitBinary.path() == original)
            if GitBinaryTestIsolation.prepareToRemove(olderGit.deletingLastPathComponent()) {
                try? FileManager.default.removeItem(at: olderGit.deletingLastPathComponent())
            }
        }
        XCTAssertTrue(PBGitBinary.accept(olderGit.path))

        XCTAssertThrowsError(try PBGitRepositoryDocument(contentsOf: fixture.url, ofType: PBGitRepositoryDocumentType)) { error in
            let error = error as NSError
            XCTAssertEqual(error.domain, PBGitXErrorDomain)
            XCTAssertEqual(error.localizedDescription, "Half Dark can’t use the selected Git with “\(fixture.url.lastPathComponent)”")
            XCTAssertEqual(error.localizedRecoveryOptions, ["Open Settings…", "Cancel"])
            XCTAssertTrue(error.recoveryAttempter is RepositoryGitCompatibilityRecoveryAttempter)
        }
        XCTAssertFalse(RepositoryGitCompatibility.trackedGitDirectories.contains(standardized(fixture.url.appendingPathComponent(".git"))))
    }

    /// A switch checks the repositories open when it looks, then publishes
    /// only if none opened since. One that opens in between is checked too.
    func testARepositoryThatOpensWhileASwitchIsCheckedIsCheckedBeforeTheSwitch() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let repository = try PBGitRepository(url: fixture.url)
        defer { RepositoryGitCompatibility.repositoryDidClose(repository) {} }
        let probe = Self.olderGitRefuses(fixture.url)
        let real = RepositoryGitCompatibility.switchCompatibility(probe: probe)
        let paused = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let checks = Mutex(0)
        let compatibility = GitSwitchCompatibility(reportingCheck: { selection, remaining, refused in
            let verdict = real.check(selection, remaining, refused)
            if checks.withLock({ $0 += 1; return $0 }) == 1 {
                paused.signal()
                _ = resume.wait(timeout: .now() + 10)
            }
            return verdict
        }, commit: real.commit)
        let preference = Mutex<String?>("/old")
        let refused = expectation(description: "The switch is refused once the opened repository is checked")
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in ["/old": "git version 2.54.0", "/older": "git version 2.39.5"][path] },
                                           locations: [], compatibility: compatibility,
                                           notify: { selection, rejected, reason in
                                               guard rejected == "/older" else { return }
                                               XCTAssertEqual(selection?.path, "/old")
                                               XCTAssertNotNil(reason)
                                               refused.fulfill()
                                           })
        XCTAssertTrue(discovery.accept("/old"))
        preference.withLock { $0 = "/older" }
        discovery.start()
        XCTAssertEqual(paused.wait(timeout: .now() + 5), .success, "The switch looked at the open repositories")

        XCTAssertNil(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: { discovery.currentSelection }, probe: probe))
        resume.signal()
        wait(for: [refused], timeout: 5)

        XCTAssertEqual(discovery.path, "/old")
        XCTAssertEqual(checks.withLock { $0 }, 2)
    }

    /// An open probes the selected Git, then registers only if that Git is
    /// still selected. One that a switch replaced meanwhile is probed anew.
    func testAnOpenWhoseGitIsReplacedWhileProbingProbesTheNewGit() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let repository = try PBGitRepository(url: fixture.url)
        defer { RepositoryGitCompatibility.repositoryDidClose(repository) {} }
        let published = DispatchSemaphore(value: 0)
        let real = RepositoryGitCompatibility.switchCompatibility(probe: { _, _ in nil })
        let compatibility = GitSwitchCompatibility(reportingCheck: real.check, commit: { generation, publish in
            let committed = real.commit(generation, publish)
            published.signal()
            return committed
        })
        let preference = Mutex<String?>("/old")
        let discovery = GitBinaryDiscovery(preference: { preference.withLock { $0 } }, environment: [:],
                                           output: { path, _ in ["/old": "git version 2.54.0", "/older": "git version 2.39.5"][path] },
                                           locations: [], compatibility: compatibility)
        XCTAssertTrue(discovery.accept("/old"))
        let olderGitRefuses = Self.olderGitRefuses(fixture.url)
        let probed = Mutex<[String]>([])
        // The switch to /older starts and publishes while the open probes /old.
        let probe: RepositoryGitCompatibility.Probe = { path, gitDirectory in
            if probed.withLock({ $0.append(path); return $0.count }) == 1 {
                preference.withLock { $0 = "/older" }
                discovery.start()
                _ = published.wait(timeout: .now() + 5)
            }
            return olderGitRefuses(path, gitDirectory)
        }

        let error = RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: { discovery.currentSelection }, probe: probe)

        XCTAssertEqual(discovery.path, "/older")
        XCTAssertEqual(probed.withLock { $0 }, ["/old", "/older"])
        XCTAssertEqual(error?.localizedDescription, "Half Dark can’t use the selected Git with “\(fixture.url.lastPathComponent)”")
        XCTAssertFalse(RepositoryGitCompatibility.trackedGitDirectories.contains(standardized(fixture.url.appendingPathComponent(".git"))))
    }

    /// An open whose probe fails after a switch replaced the probed Git
    /// probes the new Git, rather than refusing for a Git no longer in use.
    func testAnOpenWhoseProbeFailsAfterItsGitWasReplacedProbesTheNewGit() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let repository = try PBGitRepository(url: fixture.url)
        defer { RepositoryGitCompatibility.repositoryDidClose(repository) {} }
        let selection = Mutex(GitBinarySelection(path: "/older", version: "2.39.5"))
        let probed = Mutex<[String]>([])

        let error = RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: { selection.withLock { $0 } }) { path, _ in
            probed.withLock { $0.append(path) }
            guard path == "/older" else { return nil }
            // A switch to a newer Git lands while the older one is probed.
            selection.withLock { $0 = GitBinarySelection(path: "/newer", version: "2.54.0") }
            return "fatal: unknown repository extension found: refstorage"
        }

        XCTAssertNil(error, error?.localizedFailureReason ?? "")
        XCTAssertEqual(probed.withLock { $0 }, ["/older", "/newer"])
        XCTAssertTrue(RepositoryGitCompatibility.trackedGitDirectories.contains(standardized(fixture.url.appendingPathComponent(".git"))))
    }

    func testAnOpenGivesUpWhileTheSelectedGitKeepsChanging() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let repository = try PBGitRepository(url: fixture.url)
        defer { RepositoryGitCompatibility.repositoryDidClose(repository) {} }
        let reads = Mutex(0)

        let error = try XCTUnwrap(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: {
            let read = reads.withLock { $0 += 1; return $0 }
            return GitBinarySelection(path: "/git\(read)", version: "2.54.0")
        }, probe: { _, _ in nil }))

        XCTAssertTrue(error.localizedFailureReason?.hasSuffix("The selected Git changed while the repository opened. Open it again.") == true,
                      error.localizedFailureReason ?? "")
        XCTAssertEqual(reads.withLock { $0 }, 2 * RepositoryGitCompatibility.openAttempts + 1)
        XCTAssertFalse(RepositoryGitCompatibility.trackedGitDirectories.contains(standardized(fixture.url.appendingPathComponent(".git"))))
    }

    /// Closing a tracked repository retries a switch it may have held back.
    func testClosingATrackedRepositoryRetriesARefusedSwitch() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let repository = try PBGitRepository(url: fixture.url)
        XCTAssertNil(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: capableGit, probe: { _, _ in nil }))
        var retries = 0

        RepositoryGitCompatibility.repositoryDidClose(repository) { retries += 1 }
        XCTAssertEqual(retries, 1)
        RepositoryGitCompatibility.repositoryDidClose(repository) { retries += 1 }
        XCTAssertEqual(retries, 1, "Only a repository that was tracked can have held a switch back")
    }

    /// Refuses the Git at "/older" in the working tree at `url`, as a Git
    /// older than 2.45 would refuse a reftable repository, and accepts
    /// everything else.
    private nonisolated static func olderGitRefuses(_ url: URL) -> RepositoryGitCompatibility.Probe {
        let refusedDirectory = url.appendingPathComponent(".git").standardizedFileURL.resolvingSymlinksInPath().path
        return { path, gitDirectory in
            path == "/older" && gitDirectory.standardizedFileURL.resolvingSymlinksInPath().path == refusedDirectory
                ? "fatal: unknown repository extension found:\n\trefstorage" : nil
        }
    }

    /// While an open repository keeps the Git named in Settings from
    /// replacing the active one, worktrees keep using the active Git too,
    /// instead of probing the refused one and turning themselves off.
    func testWorktreesKeepTheActiveGitWhileSettingsNamesARefusedOne() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let olderGit = try makeOlderGit()
        let ready = expectation(description: "The shared facade has a validated selection")
        PBGitBinary.whenAvailable { _, error in XCTAssertNil(error); ready.fulfill() }
        wait(for: [ready], timeout: 5)
        let original = try XCTUnwrap(PBGitBinary.path())
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "gitExecutable")
        let repository = try PBGitRepository(url: fixture.url)
        XCTAssertNil(RepositoryGitCompatibility.openError(for: repository, url: fixture.url, selection: GitBinaryDiscovery.shared.currentSelection,
                                                          probe: RepositoryGitCompatibility.probe))
        defer {
            // Settings first, so that closing does not retry the refused Git.
            defaults.set(previous, forKey: "gitExecutable")
            RepositoryGitCompatibility.repositoryDidClose(repository) {}
            XCTAssertTrue(PBGitBinary.accept(original) && PBGitBinary.path() == original)
            XCTAssertNil(GitBinaryDiscovery.shared.refusedPreference)
            if GitBinaryTestIsolation.prepareToRemove(olderGit.deletingLastPathComponent()) {
                try? FileManager.default.removeItem(at: olderGit.deletingLastPathComponent())
            }
        }
        XCTAssertEqual(Notification.Name.PBGitBinaryPreferenceRefused.rawValue, "PBGitBinaryPreferenceRefusedNotification")
        let refused = expectation(forNotification: .PBGitBinaryPreferenceRefused, object: nil)

        defaults.set(olderGit.path, forKey: "gitExecutable")
        wait(for: [refused], timeout: 10)

        XCTAssertEqual(GitBinaryDiscovery.shared.refusedPreference, olderGit.path)
        XCTAssertEqual(PBGitBinary.path(), original)
        XCTAssertEqual(PBRepositoryWorktreeService.selectedExecutable(), original)
    }

    func testRecoveryOpensSettingsOnlyForItsFirstOption() {
        let opened = Mutex(0)
        let attempter = RepositoryGitCompatibilityRecoveryAttempter { opened.withLock { $0 += 1 } }
        let error = NSError(domain: PBGitXErrorDomain, code: 0)

        XCTAssertFalse(attempter.attemptRecovery(fromError: error, optionIndex: 1))
        XCTAssertEqual(opened.withLock { $0 }, 0)
        XCTAssertFalse(attempter.attemptRecovery(fromError: error, optionIndex: RepositoryGitCompatibilityRecoveryAttempter.openSettingsOption))
        XCTAssertEqual(opened.withLock { $0 }, 1)
    }

    /// A Git script that fails like a Git older than 2.45 run in a reftable repository.
    private func makeOlderGit() throws -> URL {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXOlderGit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("git")
        // Like Git 2.39: it reports its version, and refuses a reftable repository.
        let body = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then echo "git version 2.39.5"; exit 0; fi
        printf 'fatal: unknown repository extension found:\\n\\trefstorage\\n' >&2
        exit 128

        """
        try Data(body.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    private func standardized(_ url: URL) -> URL {
        URL(fileURLWithPath: url.standardizedFileURL.resolvingSymlinksInPath().path, isDirectory: true)
    }
}

/// Records which git directories a probe was asked about.
// swift6-safety-justification: Tests call the probe synchronously on the main thread only.
private final nonisolated class ProbeLog: @unchecked Sendable {
    private(set) var calls: [String] = []
    private let result: String?
    private let failing: [String: String]

    init(result: String?, failing: [String: String] = [:]) {
        self.result = result
        self.failing = failing
    }

    var probe: RepositoryGitCompatibility.Probe {
        { [self] _, gitDirectory in
            calls.append(gitDirectory.path)
            return failing[gitDirectory.path] ?? result
        }
    }
}
