import XCTest

/// Characterizes how GitX opens and creates repositories through the bundled
/// ObjectiveGit/libgit2 for each on-disk format Git can produce: SHA-1 or
/// SHA-256 object IDs, and the `files` or `reftable` reference backends.
@MainActor
final class RepositoryFormatCompatibilityTests: XCTestCase {
    func testSHA256RepositoryIsRefusedWithoutChangingIt() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha256", refFormat: "files")
        defer { fixture.remove() }
        let before = try fixture.administrativeSnapshot()

        XCTAssertThrowsError(try PBGitRepository(url: fixture.url)) { error in
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            XCTAssertEqual(underlying?.domain, GTGitErrorDomain)
        }
        XCTAssertNil(try? GTRepository(url: fixture.url))
        XCTAssertEqual(try fixture.administrativeSnapshot(), before)
        XCTAssertEqual(try fixture.git(["rev-parse", "--show-object-format"]), "sha256")
    }

    func testRepositoryFinderDoesNotResolveASHA256Repository() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha256", refFormat: "files")
        defer { fixture.remove() }

        XCTAssertNil(PBRepositoryFinder.workDir(for: fixture.url))
        XCTAssertNil(PBRepositoryFinder.fileURL(for: fixture.url))
        XCTAssertEqual(
            PBRepositoryFinder.gitDir(for: fixture.url)?.standardizedFileURL,
            fixture.url.appendingPathComponent(".git", isDirectory: true).standardizedFileURL
        )
    }

    func testReftableRepositoryIsRefusedWithoutChangingIt() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "reftable")
        defer { fixture.remove() }
        let before = try fixture.administrativeSnapshot()

        XCTAssertThrowsError(try PBGitRepository(url: fixture.url)) { error in
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            XCTAssertEqual(underlying?.domain, GTGitErrorDomain)
        }
        XCTAssertNil(PBRepositoryFinder.workDir(for: fixture.url))
        XCTAssertEqual(try fixture.administrativeSnapshot(), before)
        XCTAssertEqual(try fixture.git(["rev-parse", "--show-ref-format"]), "reftable")
    }

    func testFilesBackedSHA1RepositoryOpensWithItsReferences() throws {
        let fixture = try RepositoryFormatFixture(objectFormat: "sha1", refFormat: "files")
        defer { fixture.remove() }

        let repository = try PBGitRepository(url: fixture.url)

        XCTAssertEqual(repository.headRef()?.ref()?.branchName, "main")
        XCTAssertEqual(Set(repository.branches.compactMap { $0.ref()?.ref }.filter { $0.hasPrefix("refs/") }), try fixture.gitReferenceNames())
        XCTAssertEqual(repository.headOID()?.sha, try fixture.git(["rev-parse", "HEAD"]))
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
