import AppKit
@testable import GitX
import XCTest

/// Characterizes how GitX opens and creates repositories through the bundled
/// ObjectiveGit/libgit2 for each on-disk format Git can produce: SHA-1 or
/// SHA-256 object IDs, and the `files` or `reftable` reference backends.
@MainActor
final class RepositoryFormatCompatibilityTests: XCTestCase {
    func testSHA256RepositoryIsRefusedAsUnsupportedWithoutChangingIt() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha256", refFormat: "files")
        defer { fixture.remove() }
        let before = try fixture.administrativeSnapshot()

        XCTAssertThrowsError(try PBGitRepository(url: fixture.url)) { error in
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            XCTAssertEqual(underlying?.domain, GTGitErrorDomain)
            XCTAssertEqual(underlying?.code, Int(GIT_ENOTSUPPORTED.rawValue))
        }
        XCTAssertThrowsError(try GTRepository(url: fixture.url)) { error in
            XCTAssertEqual((error as NSError).code, Int(GIT_ENOTSUPPORTED.rawValue))
        }
        XCTAssertEqual(try fixture.administrativeSnapshot(), before)
        XCTAssertEqual(try fixture.git(["rev-parse", "--show-object-format"]), "sha256")
    }

    func testSHA256OpenFailureExplainsTheFormatInTheAlertItPresents() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha256", refFormat: "files")
        defer { fixture.remove() }
        let explanation = "“\(fixture.url.lastPathComponent)” uses SHA-256 object IDs, which Half Dark doesn’t support yet. "
            + "You can still work with it using Git in Terminal."

        var thrown: Error?
        XCTAssertThrowsError(try PBGitRepository(url: fixture.url)) { thrown = $0 }
        let error = try XCTUnwrap(thrown) as NSError
        XCTAssertEqual(error.domain, PBGitXErrorDomain)
        XCTAssertEqual(error.localizedDescription, "Repository initialization failed")
        XCTAssertEqual(
            error.localizedFailureReason,
            "\(fixture.url.path) uses SHA-256 object IDs, which Half Dark doesn’t support yet."
        )
        XCTAssertEqual(error.localizedRecoverySuggestion, explanation)

        // NSApp.presentError shows the description and the recovery suggestion.
        let alert = NSAlert(error: error)
        XCTAssertEqual(alert.messageText, "Repository initialization failed")
        XCTAssertEqual(alert.informativeText, explanation)
        alert.layout()
        try attachScreenshot(of: alert.window, named: "SHA-256 repository open failure")
    }

    func testOpeningAFolderWithoutARepositoryKeepsTheGenericFailure() throws {
        let folder = try RepositoryFormatFixture.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        try XCTSkipIf(PBRepositoryFinder.gitDir(for: folder) != nil, "The test scratch folder is inside a repository")

        XCTAssertThrowsError(try PBGitRepository(url: folder)) { error in
            let error = error as NSError
            XCTAssertEqual(error.domain, PBGitXErrorDomain)
            XCTAssertEqual(error.localizedDescription, "Repository initialization failed")
            XCTAssertEqual(error.localizedFailureReason, "\(folder.path) does not appear to be a git repository.")
            XCTAssertNil(error.localizedRecoverySuggestion)
        }
    }

    func testOpenFailureKeepsTheGenericErrorForEveryOtherUnderlyingError() {
        let url = URL(fileURLWithPath: "/tmp/not-a-repository", isDirectory: true)
        let others: [NSError?] = [
            nil,
            NSError(domain: GTGitErrorDomain, code: Int(GIT_ENOTFOUND.rawValue)),
            NSError(domain: GTGitErrorDomain, code: -1),
            NSError(domain: NSCocoaErrorDomain, code: Int(GIT_ENOTSUPPORTED.rawValue)),
        ]
        for underlying in others {
            let error = GitX.RepositoryOpenFailure.error(for: url, underlyingError: underlying)
            XCTAssertEqual(error.domain, PBGitXErrorDomain)
            XCTAssertEqual(error.code, 0)
            XCTAssertEqual(error.localizedDescription, "Repository initialization failed")
            XCTAssertEqual(error.localizedFailureReason, "/tmp/not-a-repository does not appear to be a git repository.")
            XCTAssertNil(error.localizedRecoverySuggestion)
            XCTAssertEqual(error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying)
        }
    }

    func testOpenFailureExplainsSHA256AndKeepsTheUnderlyingError() {
        let url = URL(fileURLWithPath: "/tmp/sha256-repository", isDirectory: true)
        let underlying = NSError(domain: GTGitErrorDomain, code: Int(GIT_ENOTSUPPORTED.rawValue))

        let error = GitX.RepositoryOpenFailure.error(for: url, underlyingError: underlying)

        XCTAssertEqual(error.domain, PBGitXErrorDomain)
        XCTAssertEqual(error.localizedDescription, "Repository initialization failed")
        XCTAssertEqual(
            error.localizedFailureReason,
            "/tmp/sha256-repository uses SHA-256 object IDs, which Half Dark doesn’t support yet."
        )
        XCTAssertEqual(
            error.localizedRecoverySuggestion,
            "“sha256-repository” uses SHA-256 object IDs, which Half Dark doesn’t support yet. "
                + "You can still work with it using Git in Terminal."
        )
        XCTAssertEqual(error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying)
    }

    func testRepositoryFinderResolvesASHA256RepositoryThatObjectiveGitRefuses() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha256", refFormat: "files")
        defer { fixture.remove() }
        let checkout = fixture.url.standardizedFileURL.resolvingSymlinksInPath()

        XCTAssertEqual(PBRepositoryFinder.workDir(for: fixture.url)?.standardizedFileURL.resolvingSymlinksInPath(), checkout)
        XCTAssertEqual(PBRepositoryFinder.fileURL(for: fixture.url)?.standardizedFileURL.resolvingSymlinksInPath(), checkout)
        XCTAssertEqual(
            PBRepositoryFinder.gitDir(for: fixture.url)?.standardizedFileURL,
            fixture.url.appendingPathComponent(".git", isDirectory: true).standardizedFileURL
        )
    }

    func testReftableRepositoryOpensWithItsReferencesWithoutChangingThem() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let before = try fixture.administrativeSnapshot()

        let repository = try GitXTestGitRepository(url: fixture.url)

        try assertReferencesMatchGit(repository, fixture)
        XCTAssertEqual(PBRepositoryFinder.workDir(for: fixture.url)?.standardizedFileURL.resolvingSymlinksInPath(),
                       fixture.url.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(try fixture.administrativeSnapshot(), before)
        XCTAssertEqual(try fixture.git(["rev-parse", "--show-ref-format"]), "reftable")
    }

    func testReftableBranchesFromGitAndTagsFromLibgit2AreVisibleToBoth() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let repository = try GitXTestGitRepository(url: fixture.url)
        let head = try XCTUnwrap(repository.headRef()?.ref())

        try repository.createBranch("created", at: head)
        try repository.createTag("annotated", message: "Annotated through ObjectiveGit", at: head)
        repository.reloadRefs()

        XCTAssertEqual(try fixture.git(["rev-parse", "refs/heads/created"]), try fixture.git(["rev-parse", "HEAD"]))
        XCTAssertEqual(try fixture.git(["cat-file", "-t", "refs/tags/annotated"]), "tag")
        XCTAssertEqual(try fixture.git(["rev-parse", "refs/tags/annotated^{commit}"]), try fixture.git(["rev-parse", "HEAD"]))
        XCTAssertEqual(try fixture.git(["fsck", "--no-progress", "--no-dangling"]), "")
        try assertReferencesMatchGit(repository, fixture)
    }

    func testFilesBackedSHA1RepositoryOpensWithItsReferences() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "files")
        defer { fixture.remove() }

        let repository = try PBGitRepository(url: fixture.url)

        try assertReferencesMatchGit(repository, fixture)
    }

    private func assertReferencesMatchGit(
        _ repository: PBGitRepository, _ fixture: RepositoryFormatFixture,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(repository.headRef()?.ref()?.branchName, "main", file: file, line: line)
        XCTAssertEqual(
            Set(repository.branches.compactMap { $0.ref()?.ref }.filter { $0.hasPrefix("refs/") }),
            try fixture.gitReferenceNames(), file: file, line: line
        )
        XCTAssertEqual(repository.headOID()?.sha, try fixture.git(["rev-parse", "HEAD"]), file: file, line: line)
    }

    func testInitializingANewDirectoryCreatesANonBareRepositoryInsideDotGit() throws {
        let root = try RepositoryFormatFixture.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("created", isDirectory: true)

        let repository = try GTRepository.initializeEmpty(atFileURL: directory, options: nil)

        XCTAssertFalse(repository.isBare)
        XCTAssertEqual(repository.fileURL?.standardizedFileURL.resolvingSymlinksInPath(),
                       directory.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(repository.gitDirectoryURL?.standardizedFileURL.resolvingSymlinksInPath(),
                       directory.appendingPathComponent(".git", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(try RepositoryFormatFixture.git(["rev-parse", "--is-bare-repository"], in: directory), "false")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git/.git").path))
    }

    func testInitializingAnExistingRepositoryKeepsItsHeadConfigurationAndHistory() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "files")
        defer { fixture.remove() }
        try fixture.git(["config", "gitx.characterization", "kept"])
        let head = try fixture.git(["rev-parse", "HEAD"])
        let before = try fixture.administrativeSnapshot()

        let repository = try GTRepository.initializeEmpty(atFileURL: fixture.url, options: nil)

        XCTAssertFalse(repository.isBare)
        XCTAssertEqual(repository.gitDirectoryURL?.standardizedFileURL.resolvingSymlinksInPath(),
                       fixture.url.appendingPathComponent(".git", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["config", "gitx.characterization"]), "kept")
        XCTAssertEqual(try fixture.administrativeSnapshot()["HEAD"], before["HEAD"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent(".git/.git").path))
    }
}

/// Which repository formats the test Git can create, each probed once.
///
/// Only a missing capability may skip a test; every other fixture setup error
/// fails it. The shared correctness plan sets
/// `GITX_REQUIRE_REPOSITORY_FORMAT_TESTS=1`, which turns a missing capability
/// into a failure as well, so those runs always execute the format cases.
nonisolated enum GitXTestGitCapabilities {
    static let requirementVariable = "GITX_REQUIRE_REPOSITORY_FORMAT_TESTS"

    private static let reftableProbe = Result { try probe(["--ref-format=reftable"]) }
    private static let sha256Probe = Result { try probe(["--object-format=sha256"]) }

    static func requireReftable() throws {
        try require("reftable", failure: reftableProbe.get())
    }

    /// Requires only the formats that are not Git's defaults (sha1, files).
    static func require(objectFormat: String, refFormat: String) throws {
        switch objectFormat {
        case "sha1": break
        case "sha256": try require("SHA-256", failure: sha256Probe.get())
        default: try require(objectFormat, failure: probe(["--object-format=\(objectFormat)"]))
        }
        switch refFormat {
        case "files": break
        case "reftable": try requireReftable()
        default: try require(refFormat, failure: probe(["--ref-format=\(refFormat)"]))
        }
    }

    private static func require(_ capability: String, failure: String?) throws {
        guard let failure else { return }
        let message = "The test Git cannot create \(capability) repositories: \(failure)"
        if ProcessInfo.processInfo.environment[requirementVariable] == "1" {
            throw NSError(domain: "GitXTestGitCapabilities", code: 1, userInfo: [
                NSLocalizedDescriptionKey: message + " (\(requirementVariable)=1 requires these tests to run)",
            ])
        }
        throw XCTSkip(message)
    }

    /// Nil when `git init` accepts the options, or else Git's refusal. Only
    /// Git refusing the option or the format shows that the capability is
    /// missing. Anything else is a setup failure, and is thrown so that the
    /// test fails: a scratch directory that cannot be made or written, or a
    /// Git that cannot launch, times out or is killed.
    private static func probe(_ options: [String]) throws -> String? {
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitXCapability-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try probe(options, in: directory)
    }

    /// Whether Git's diagnostic is its own refusal of the option or the
    /// format, as opposed to a failure such as an unwritable directory.
    static func isMissingCapability(_ diagnostic: String) -> Bool {
        ["unknown option `ref-format", "unknown option `object-format", "unknown ref storage format", "unknown hash algorithm"]
            .contains { diagnostic.contains($0) }
    }

    /// Runs `git init` with `options` in the existing `directory`.
    static func probe(_ options: [String], in directory: URL) throws -> String? {
        do {
            try GitXTestGitFixture.run(["init", "--quiet"] + options, in: directory)
            return nil
        } catch {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            guard let underlying, underlying.domain == PBTaskErrorDomain, underlying.code == Int(PBTaskErrorCode.nonZeroExitCodeError.rawValue) else {
                NSLog("[GitXTests] Test Git could not probe init %@: %@", options.joined(separator: " "), String(describing: error))
                throw error
            }
            let diagnostic = String(describing: error)
            guard isMissingCapability(diagnostic) else {
                NSLog("[GitXTests] Test Git failed init %@ for a reason other than the format: %@", options.joined(separator: " "), diagnostic)
                throw error
            }
            NSLog("[GitXTests] Test Git refused init %@: %@", options.joined(separator: " "), diagnostic)
            return diagnostic
        }
    }
}

/// A disposable repository in the requested object and reference formats,
/// with one commit on `main`, a `topic` branch and a lightweight `v1` tag.
/// Default formats are left to Git, so an older Git still runs those cases.
final class RepositoryFormatFixture {
    let url: URL

    init(objectFormat: String, refFormat: String) throws {
        try GitXTestGitCapabilities.require(objectFormat: objectFormat, refFormat: refFormat)
        url = try Self.temporaryRoot()
        var initialize = ["init", "--quiet", "--initial-branch=main"]
        if objectFormat != "sha1" {
            initialize.append("--object-format=\(objectFormat)")
        }
        if refFormat != "files" {
            initialize.append("--ref-format=\(refFormat)")
        }
        do {
            try git(initialize)
            try Data("initial\n".utf8).write(to: url.appendingPathComponent("tracked.txt"))
            try git(["add", "tracked.txt"])
            try git(["commit", "--quiet", "-m", "initial"])
            try git(["branch", "topic"])
            try git(["tag", "v1"])
        } catch {
            remove()
            throw error
        }
    }

    static func temporaryRoot() throws -> URL {
        let directory = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("GitXRepositoryFormat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    /// The files a refused open must leave untouched.
    func administrativeSnapshot() throws -> [String: Data] {
        var snapshot: [String: Data] = [:]
        for name in ["HEAD", "config", "reftable/tables.list"] {
            let path = url.appendingPathComponent(".git").appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: path.path) {
                snapshot[name] = try Data(contentsOf: path)
            }
        }
        return snapshot
    }

    /// Every local branch and tag, as Git itself enumerates them.
    func gitReferenceNames() throws -> Set<String> {
        try Set(git(["for-each-ref", "--format=%(refname)", "refs/heads", "refs/tags"]).split(separator: "\n").map(String.init))
    }

    @discardableResult
    func git(_ arguments: [String]) throws -> String {
        try Self.git(arguments, in: url)
    }

    @discardableResult
    static func git(_ arguments: [String], in directory: URL) throws -> String {
        try GitXTestGitFixture.run(arguments, in: directory).standardOutput.trimmingCharacters(in: .newlines)
    }
}

final class GitXTestGitCapabilitiesTests: XCTestCase {
    /// A Git that cannot write its repository has not shown that it lacks a
    /// format, so the probe fails instead of letting the tests skip.
    func testInitThatFailsForAnotherReasonIsASetupFailure() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXCapabilityUnwritable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }

        // Plain init needs no capability, so this holds for every Git the
        // tests support; Git before 2.45 refuses --ref-format outright.
        for options in [[], ["--object-format=sha256"]] {
            XCTAssertThrowsError(try GitXTestGitCapabilities.probe(options, in: directory), "\(options)") { error in
                XCTAssertTrue(String(describing: error).contains("Permission denied"), String(describing: error))
            }
        }
    }

    func testOnlyGitsOwnRefusalsShowAMissingCapability() {
        for refusal in [
            "error: unknown option `ref-format=reftable'\nusage: git init [-q | --quiet]",
            "error: unknown option `object-format=sha256'",
            "fatal: unknown ref storage format 'reftable'",
            "fatal: unknown hash algorithm 'sha256'",
        ] {
            XCTAssertTrue(GitXTestGitCapabilities.isMissingCapability(refusal), refusal)
        }
        for failure in [
            "fatal: cannot mkdir .git: Permission denied",
            "error: could not lock config file .git/config: Permission denied",
            "fatal: unable to access '.git/': No space left on device",
            "",
        ] {
            XCTAssertFalse(GitXTestGitCapabilities.isMissingCapability(failure), failure)
        }
    }
}
