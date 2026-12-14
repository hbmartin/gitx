@testable import GitX
import XCTest

@MainActor
final class RepositoryFocusRefreshCoordinatorTests: XCTestCase {
    /// `cherry-pick --quit` removes only the operation marker. The refs,
    /// remotes, worktrees and porcelain status the snapshot reads all stay
    /// byte-for-byte the same, so the snapshot must include the operation.
    func testFocusRefreshNoticesAnOperationThatEndsWithoutChangingStatus() throws {
        for refFormat in ["files", "reftable"] {
            if refFormat == "reftable" {
                try GitXTestGitCapabilities.requireReftable()
            }
            let fixture = try ReflogGitFixture(refFormat: refFormat == "files" ? nil : refFormat)
            defer { fixture.remove() }
            try fixture.git(["switch", "--quiet", "-c", "side"])
            try fixture.write("tracked.txt", "side\n")
            try fixture.git(["commit", "--quiet", "-am", "side"])
            try fixture.git(["switch", "--quiet", "main"])
            try fixture.write("tracked.txt", "main\n")
            try fixture.git(["commit", "--quiet", "-am", "main"])
            XCTAssertThrowsError(try fixture.git(["cherry-pick", "side"]), refFormat)
            try fixture.write("tracked.txt", "resolved\n")
            try fixture.git(["add", "tracked.txt"])
            let repository = try XCTUnwrap(PBGitRepository(url: fixture.url))
            // The snapshot gains `worktree list` once the asynchronous Git
            // version check enables worktrees; let that settle first, so the
            // operation is the only difference between the two snapshots.
            let worktrees = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in repository.worktreeFeatureAvailable }, object: nil)
            wait(for: [worktrees], timeout: 10)
            var refreshes = 0
            let coordinator = RepositoryFocusRefreshCoordinator(repository: repository, gitExecutablePath: "/usr/bin/git") {
                refreshes += 1
            }
            defer { coordinator.cancel() }
            var evaluated = expectation(description: "\(refFormat) baseline snapshot")
            coordinator.snapshotEvaluated = { evaluated.fulfill() }
            coordinator.updatePreference(enabled: true)
            wait(for: [evaluated], timeout: 10)
            XCTAssertEqual(refreshes, 0, refFormat)

            try fixture.git(["cherry-pick", "--quit"])
            evaluated = expectation(description: "\(refFormat) activation snapshot")
            coordinator.applicationDidBecomeActive()
            wait(for: [evaluated], timeout: 10)

            XCTAssertEqual(refreshes, 1, "\(refFormat): the ended cherry-pick must refresh the window")
        }
    }
}
