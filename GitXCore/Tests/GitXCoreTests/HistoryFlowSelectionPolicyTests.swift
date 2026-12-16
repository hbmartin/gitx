import Foundation
@testable import GitXCore
import XCTest

final class HistoryFlowSelectionPolicyTests: XCTestCase {
    private let policy = HistoryFlowSelectionPolicy()
    private let repositoryURL = URL(fileURLWithPath: "/tmp/repository")

    func testLoadsOnlyOneCommittedRevisionWithAParent() {
        let commit = HistoryFlowCommitInput(sha: "target", firstParentSHA: "base", isWorkingState: false)

        XCTAssertEqual(
            policy.decision(repositoryURL: repositoryURL, commits: [commit]),
            .load(HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: "base", target: "target"))
        )
    }

    /// The Uncommitted Changes row compares the sides its scope names: everything it counts by default, or only
    /// what is staged or unstaged.
    func testUncommittedChangesCompareTheSidesTheirScopeNames() {
        let working = HistoryFlowCommitInput(sha: "", firstParentSHA: nil, isWorkingState: true)

        XCTAssertEqual(
            policy.decision(repositoryURL: repositoryURL, commits: [working]),
            .load(HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: .head, target: .workingTree))
        )
        XCTAssertEqual(
            policy.decision(repositoryURL: repositoryURL, commits: [working], uncommittedScope: .staged),
            .load(HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: .head, target: .index))
        )
        XCTAssertEqual(
            policy.decision(repositoryURL: repositoryURL, commits: [working], uncommittedScope: .unstaged),
            .load(HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: .index, target: .workingTree))
        )
        XCTAssertEqual(
            policy.decision(repositoryURL: nil, commits: [working]),
            .message("The repository working directory is unavailable.")
        )
    }

    func testEndpointsAndScopesDescribeThemselves() {
        XCTAssertEqual(HistoryFlowEndpoint.commit("39d18d4b9960adf8").displayName, "39d18d4b")
        XCTAssertEqual(HistoryFlowEndpoint.head.displayName, "HEAD")
        XCTAssertEqual(HistoryFlowEndpoint.index.displayName, "the index")
        XCTAssertEqual(HistoryFlowEndpoint.workingTree.displayName, "the working tree")
        XCTAssertEqual(
            [HistoryFlowEndpoint.commit("c"), .head, .index, .workingTree].map(\.isUncommitted),
            [false, false, true, true]
        )
        XCTAssertEqual(HistoryFlowUncommittedScope.allCases.map(\.menuTitle), ["All Changes", "Staged Changes", "Unstaged Changes"])
        XCTAssertEqual(HistoryFlowUncommittedScope.allCases.map(\.rawValue), ["all", "staged", "unstaged"])
        XCTAssertTrue(HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: .head, target: .index).isUncommitted)
        XCTAssertTrue(HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: .index, target: .workingTree).isUncommitted)
        XCTAssertFalse(HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: "a", target: "b").isUncommitted)
        XCTAssertEqual(
            HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: "a", target: "b"),
            HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: .commit("a"), target: .commit("b"))
        )
    }

    func testTheEmptyStateNamesWhatWasCompared() {
        let url = repositoryURL
        XCTAssertEqual(HistoryFlowEmptyReport.summary(for: nil), "This commit changes no files Flow can analyze.")
        XCTAssertEqual(
            HistoryFlowEmptyReport.summary(for: HistoryFlowRevisionRequest(repositoryURL: url, base: "a", target: "b")),
            "This commit changes no files Flow can analyze."
        )
        XCTAssertEqual(
            HistoryFlowEmptyReport.summary(for: HistoryFlowRevisionRequest(repositoryURL: url, base: .head, target: .workingTree)),
            "There are no uncommitted changes to files Flow can analyze."
        )
        XCTAssertEqual(
            HistoryFlowEmptyReport.summary(for: HistoryFlowRevisionRequest(repositoryURL: url, base: .head, target: .index)),
            "There are no staged changes to files Flow can analyze."
        )
        XCTAssertEqual(
            HistoryFlowEmptyReport.summary(for: HistoryFlowRevisionRequest(repositoryURL: url, base: .index, target: .workingTree)),
            "There are no unstaged changes to files Flow can analyze."
        )
    }

    func testExplainsUnsupportedSelectionStates() {
        let commit = HistoryFlowCommitInput(sha: "target", firstParentSHA: "base", isWorkingState: false)

        XCTAssertEqual(
            policy.decision(repositoryURL: repositoryURL, commits: []),
            .message("Select one commit to review its flow delta.")
        )
        XCTAssertEqual(
            policy.decision(repositoryURL: repositoryURL, commits: [commit, commit]),
            .message("Select one commit to review its flow delta.")
        )
        XCTAssertEqual(
            policy.decision(
                repositoryURL: repositoryURL,
                commits: [HistoryFlowCommitInput(sha: "root", firstParentSHA: nil, isWorkingState: false)]
            ),
            .message("This root commit has no parent revision to compare.")
        )
        XCTAssertEqual(
            policy.decision(repositoryURL: nil, commits: [commit]),
            .message("The repository working directory is unavailable.")
        )
    }

    /// A window's Uncommitted Changes checkmark follows the comparison it
    /// shows, which another window's choice may not have reloaded yet.
    func testARequestNamesTheScopeItCompares() {
        let url = URL(fileURLWithPath: "/repo")
        for scope in HistoryFlowUncommittedScope.allCases {
            let request = HistoryFlowRevisionRequest(repositoryURL: url, base: scope.base, target: scope.target)
            XCTAssertEqual(HistoryFlowUncommittedScope(request: request), scope)
        }
        XCTAssertEqual(
            HistoryFlowUncommittedScope(request: .init(repositoryURL: url, base: .commit("abc"), target: .workingTree)),
            .all
        )
        XCTAssertNil(HistoryFlowUncommittedScope(request: .init(repositoryURL: url, base: "abc", target: "def")))
    }

    /// A failed load stays represented, so selecting it again or an index
    /// refresh retries it; a loaded one is not loaded twice.
    func testTheRepresentedRequestRetriesAfterAFailure() {
        let url = URL(fileURLWithPath: "/repo")
        let commits = HistoryFlowRevisionRequest(repositoryURL: url, base: "abc", target: "def")
        let uncommitted = HistoryFlowRevisionRequest(repositoryURL: url, base: .head, target: .workingTree)
        var state = HistoryFlowRequestState()
        XCTAssertNil(state.requestReloadedByIndexRefresh)

        XCTAssertTrue(state.admit(commits))
        XCTAssertFalse(state.admit(commits), "The same comparison is not loaded twice")
        XCTAssertNil(state.requestReloadedByIndexRefresh, "Commits do not change when the index does")
        state.noteFailure()
        XCTAssertTrue(state.hasFailed)
        XCTAssertTrue(state.admit(commits), "Selecting a failed comparison again retries it")
        XCTAssertFalse(state.hasFailed)

        XCTAssertTrue(state.admit(uncommitted))
        XCTAssertEqual(state.requestReloadedByIndexRefresh, uncommitted)
        state.noteFailure()
        XCTAssertEqual(state.request, uncommitted, "A failure keeps the request")
        XCTAssertEqual(state.requestReloadedByIndexRefresh, uncommitted, "An index refresh retries it")

        state.clear()
        XCTAssertEqual(state, HistoryFlowRequestState())
        state.noteFailure()
        XCTAssertFalse(state.hasFailed, "Nothing represented cannot fail")
    }
}
