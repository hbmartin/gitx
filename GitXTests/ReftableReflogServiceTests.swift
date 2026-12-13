@testable import GitX
import GitXCore
import XCTest

/// Reftable repositories keep reflogs and root refs such as ORIG_HEAD,
/// CHERRY_PICK_HEAD and REVERT_HEAD in their table stacks, not in `logs/`
/// or loose files. Each test mirrors a files-backend case in ReflogServiceTests.
final class ReftableReflogServiceTests: XCTestCase {
    private func makeFixture() throws -> ReflogGitFixture {
        do {
            return try ReflogGitFixture(refFormat: "reftable")
        } catch {
            throw XCTSkip("The test Git cannot create reftable repositories: \(error)")
        }
    }

    func testFixtureKeepsNoReflogOrRootRefFiles() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        try fixture.git(["reset", "--soft", "HEAD~1"])
        XCTAssertEqual(try fixture.git(["rev-parse", "--show-ref-format"]), "reftable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent(".git/logs/HEAD").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent(".git/ORIG_HEAD").path))
        XCTAssertFalse(try fixture.git(["rev-parse", "--verify", "ORIG_HEAD"]).isEmpty)
    }

    func testHeadAndBranchPagesMatchGit() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let original = try fixture.git(["rev-parse", "HEAD"])
        try fixture.write("tracked.txt", "new\n")
        try fixture.git(["commit", "--amend", "-am", "replacement"])
        try fixture.git(["branch", "topic"])
        let repository = try GitXTestGitRepository(url: fixture.url)
        let service = try RepositoryReflogService(repository: repository)

        let page = try service.page()
        XCTAssertEqual(page.entries.map(\.objectID), try fixture.git(["reflog", "show", "--format=%H", "HEAD"]).split(separator: "\n").map(String.init))
        XCTAssertEqual(page.entries.first?.subject, "replacement")
        XCTAssertTrue(page.entries.contains { $0.objectID == original })
        XCTAssertNotNil(page.fingerprint)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(try service.page(reference: "refs/heads/topic").entries.map(\.objectID), try [fixture.git(["rev-parse", "topic"])])
        XCTAssertEqual(try service.branches(), ["refs/heads/main", "refs/heads/topic"])
    }

    func testReferenceWithoutAReflogHasAnEmptyPage() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try fixture.git(["-c", "core.logAllRefUpdates=false", "branch", "unlogged"])
        XCTAssertThrowsError(try fixture.git(["reflog", "exists", "refs/heads/unlogged"]))
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

        let page = try service.page(reference: "refs/heads/unlogged")

        XCTAssertEqual(page.entries, [])
        XCTAssertNil(page.fingerprint)
        XCTAssertFalse(page.hasMore)
    }

    func testPaginationRejectsChangedEvidenceAndExpiredReflogIsEmpty() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let repository = try GitXTestGitRepository(url: fixture.url)
        let service = try RepositoryReflogService(repository: repository)
        let first = try service.page()
        XCTAssertEqual(try service.page(offset: first.entries.count, expectedFingerprint: first.fingerprint).entries, [])
        try fixture.git(["commit", "--allow-empty", "-m", "new event"])
        XCTAssertThrowsError(try service.page(offset: first.entries.count, expectedFingerprint: first.fingerprint)) { error in
            guard case RepositoryReflogError.changed = error else { return XCTFail("Expected a changed-evidence refusal, got \(error)") }
        }
        try fixture.git(["reflog", "expire", "--expire=all", "--all"])
        XCTAssertEqual(try service.page().entries, [])
    }

    func testLinkedWorktreeHeadIsolation() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let linkedURL = fixture.url.appendingPathComponent("linked")
        try fixture.git(["worktree", "add", "-b", "linked-topic", linkedURL.path])
        try fixture.git(["-C", linkedURL.path, "commit", "--allow-empty", "-m", "linked-only"])
        let linkedHead = try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"])
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))
        let linked = try RepositoryReflogService(repository: GitXTestGitRepository(url: linkedURL))

        XCTAssertFalse(try service.page().entries.contains { $0.objectID == linkedHead })
        XCTAssertEqual(try linked.page().entries.first?.objectID, linkedHead)
        XCTAssertEqual(try service.page(reference: "refs/heads/linked-topic").entries.first?.objectID, linkedHead)
        XCTAssertEqual(try linked.page(reference: "refs/heads/linked-topic").entries.first?.objectID, linkedHead)
    }

    func testEveryResetModeVerifiesItsOutcomeAndBacksUpPreviousHead() throws {
        for mode in ReflogResetMode.allCases {
            let fixture = try makeFixture()
            defer { fixture.remove() }
            let target = try fixture.git(["rev-parse", "HEAD"])
            try fixture.write("tracked.txt", "second\n")
            try fixture.git(["commit", "-am", "second"])
            let previous = try fixture.git(["rev-parse", "HEAD"])
            let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

            let backup = try service.reset(confirmed: service.preview(target: target, mode: mode), discardConfirmed: true)

            XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), target, "\(mode)")
            XCTAssertEqual(try fixture.git(["rev-parse", "ORIG_HEAD"]), previous, "\(mode)")
            XCTAssertEqual(try fixture.git(["rev-parse", backup]), previous, "\(mode)")
        }
    }

    func testResetWithoutReflogsUsesTheActualOrigHeadEvidence() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let target = try fixture.git(["rev-parse", "HEAD"])
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        let previous = try fixture.git(["rev-parse", "HEAD"])
        try fixture.git(["config", "core.logAllRefUpdates", "false"])
        try fixture.git(["reflog", "expire", "--expire=all", "--all"])
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))
        XCTAssertEqual(try service.page().entries, [])

        let backup = try service.reset(confirmed: service.preview(target: target, mode: .soft), discardConfirmed: false)

        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), target)
        XCTAssertEqual(try fixture.git(["rev-parse", backup]), previous)
    }

    func testResolvedCherryPickAndRevertStillBlockThePreview() throws {
        for operation in ["cherry-pick", "revert"] {
            let fixture = try makeFixture()
            defer { fixture.remove() }
            let base = try fixture.git(["rev-parse", "HEAD"])
            try fixture.git(["switch", "--quiet", "-c", "side"])
            try fixture.write("tracked.txt", "side\n")
            try fixture.git(["commit", "--quiet", "-am", "side"])
            let side = try fixture.git(["rev-parse", "HEAD"])
            try fixture.git(["switch", "--quiet", "main"])
            if operation == "revert" {
                try fixture.git(["merge", "--quiet", "--ff-only", "side"])
            }
            try fixture.write("tracked.txt", "main\n")
            try fixture.git(["commit", "--quiet", "-am", "main"])
            // Conflict, then resolve: the marker ref outlives the unmerged index.
            XCTAssertThrowsError(try fixture.git([operation, side]))
            try fixture.write("tracked.txt", "resolved\n")
            try fixture.git(["add", "tracked.txt"])
            let marker = operation == "revert" ? "REVERT_HEAD" : "CHERRY_PICK_HEAD"
            XCTAssertEqual(try fixture.git(["ls-files", "--unmerged"]), "")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent(".git/" + marker).path))
            XCTAssertEqual(try fixture.git(["rev-parse", "--verify", marker]), side)
            let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

            XCTAssertThrowsError(try service.preview(target: base, mode: .soft), operation) { error in
                XCTAssertEqual(error.localizedDescription, "Finish or abort the current Git operation before resetting.", operation)
            }
        }
    }
}
