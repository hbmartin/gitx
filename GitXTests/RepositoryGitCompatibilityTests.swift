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

    func testSwitchProblemNamesTheFirstOpenRepositoryTheGitCannotUse() {
        let readable = URL(fileURLWithPath: "/tmp/readable/.git", isDirectory: true)
        let unreadable = URL(fileURLWithPath: "/tmp/widgets/.git", isDirectory: true)
        let bare = URL(fileURLWithPath: "/tmp/mirror.git", isDirectory: true)
        let probes = ProbeLog(result: nil, failing: [unreadable.path: "fatal: unknown repository extension found:\n\trefstorage"])
        let selection = GitBinarySelection(path: "/usr/local/bin/git", version: "2.39.5")

        XCTAssertEqual(
            RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: [readable, unreadable, bare], probe: probes.probe),
            "Git 2.39.5 can’t operate on the open repository “widgets”: fatal: unknown repository extension found:\n\trefstorage"
        )
        XCTAssertEqual(probes.calls, [readable.path, unreadable.path])
        XCTAssertNil(RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: [readable, bare], probe: probes.probe))
        XCTAssertNil(RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: [], probe: probes.probe))
        XCTAssertEqual(RepositoryGitCompatibility.displayName(for: bare), "mirror.git")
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
            return nil
        }

        XCTAssertNil(RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: directories,
                                                              remaining: { left.withLock { $0.removeFirst() } }, probe: probe))
        XCTAssertEqual(timeouts.withLock { $0 }, [10, 4])

        let problem = RepositoryGitCompatibility.switchProblem(for: selection, gitDirectories: directories, remaining: { 0 }, probe: probe)

        XCTAssertEqual(problem, "Half Dark ran out of time checking whether Git 2.39.5 can operate on the open repository “alpha”.")
        XCTAssertEqual(timeouts.withLock { $0 }.count, 2, "Nothing is probed without time left")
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
        let compatibility = GitSwitchCompatibility(check: { selection, remaining in
            let verdict = real.check(selection, remaining)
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
        let compatibility = GitSwitchCompatibility(check: real.check, commit: { generation, publish in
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
