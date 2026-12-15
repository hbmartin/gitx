import Foundation
import GitXCore
import XCTest

final class HistoryFlowCoveragePolicyTests: XCTestCase {
    /// Tests ran against the files on disk, so coverage describes the working tree, and the index or HEAD as far
    /// as they match it; another commit's lines may differ from what the tests ran.
    func testCoverageAppliesToTheWorkingTreeTheIndexAndHead() {
        XCTAssertTrue(HistoryFlowCoveragePolicy.applies(to: .workingTree, resolvedTarget: "WORKTREE", head: nil))
        XCTAssertTrue(HistoryFlowCoveragePolicy.applies(to: .index, resolvedTarget: "INDEX", head: "abc"))
        XCTAssertTrue(HistoryFlowCoveragePolicy.applies(to: .head, resolvedTarget: "abc", head: "abc"))
        XCTAssertTrue(HistoryFlowCoveragePolicy.applies(to: .commit("main"), resolvedTarget: "abc", head: "abc"),
                      "A commit under review that is HEAD")
        XCTAssertFalse(HistoryFlowCoveragePolicy.applies(to: .commit("main~1"), resolvedTarget: "def", head: "abc"))
        XCTAssertFalse(HistoryFlowCoveragePolicy.applies(to: .commit("main"), resolvedTarget: "abc", head: nil),
                       "Before the first commit nothing is HEAD")
    }

    func testCoveragePathsStartInTheWorkingDirectoryOrTheRootModule() {
        let workingDirectory = URL(fileURLWithPath: "/Users/ada/src/./shop", isDirectory: true)
        XCTAssertEqual(
            HistoryFlowCoveragePolicy.root(for: .lcov, workingDirectory: workingDirectory, rootGoModule: "example.com/shop"),
            "/Users/ada/src/shop"
        )
        XCTAssertEqual(
            HistoryFlowCoveragePolicy.root(for: .goProfile, workingDirectory: workingDirectory, rootGoModule: "example.com/shop"),
            "example.com/shop"
        )
        XCTAssertNil(HistoryFlowCoveragePolicy.root(for: .goProfile, workingDirectory: workingDirectory, rootGoModule: nil))
        XCTAssertEqual(HistoryFlowCoveragePolicy.maximumBytes, 64 * 1024 * 1024)
    }
}
