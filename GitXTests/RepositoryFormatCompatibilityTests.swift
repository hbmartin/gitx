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

/// A disposable repository in the requested object and reference formats,
/// with one commit on `main`, a `topic` branch and a lightweight `v1` tag.
final class RepositoryFormatFixture {
    let url: URL

    init(objectFormat: String, refFormat: String) throws {
        url = try Self.temporaryRoot()
        do {
            try git(["init", "--quiet", "--initial-branch=main", "--object-format=\(objectFormat)", "--ref-format=\(refFormat)"])
        } catch {
            remove()
            throw XCTSkip("The test Git cannot create \(objectFormat)/\(refFormat) repositories: \(error)")
        }
        try Data("initial\n".utf8).write(to: url.appendingPathComponent("tracked.txt"))
        try git(["add", "tracked.txt"])
        try git(["commit", "--quiet", "-m", "initial"])
        try git(["branch", "topic"])
        try git(["tag", "v1"])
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
