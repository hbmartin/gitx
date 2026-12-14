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
