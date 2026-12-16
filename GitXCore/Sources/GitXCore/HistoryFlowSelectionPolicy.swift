import Foundation

/// Translates History selection state into one deterministic external-analysis request.
public struct HistoryFlowCommitInput: Equatable, Sendable {
    public let sha: String
    public let firstParentSHA: String?
    public let isWorkingState: Bool

    public init(sha: String, firstParentSHA: String?, isWorkingState: Bool) {
        self.sha = sha
        self.firstParentSHA = firstParentSHA
        self.isWorkingState = isWorkingState
    }
}

/// One side of a Flow comparison.
public enum HistoryFlowEndpoint: Hashable, Sendable {
    /// A commit, by its hash or any name Git resolves to one.
    case commit(String)
    /// The commit HEAD names, or the empty tree while HEAD is unborn.
    case head
    /// The staged contents.
    case index
    /// The files on disk, with untracked files that are not ignored.
    case workingTree

    /// Whether this side holds changes no commit records yet.
    public var isUncommitted: Bool {
        self == .index || self == .workingTree
    }

    /// A short name for progress text and logs.
    public var displayName: String {
        switch self {
        case let .commit(revision): String(revision.prefix(8))
        case .head: "HEAD"
        case .index: "the index"
        case .workingTree: "the working tree"
        }
    }
}

/// Which uncommitted changes the Flow tab reviews when the Uncommitted Changes row is selected.
public enum HistoryFlowUncommittedScope: String, CaseIterable, Sendable {
    /// Staged and unstaged changes and untracked files, as the row counts them: HEAD to the working tree.
    case all
    /// What the next commit would record: HEAD to the index.
    case staged
    /// What is not staged yet: the index to the working tree.
    case unstaged

    public var base: HistoryFlowEndpoint {
        self == .unstaged ? .index : .head
    }

    public var target: HistoryFlowEndpoint {
        self == .staged ? .index : .workingTree
    }

    public var menuTitle: String {
        switch self {
        case .all: "All Changes"
        case .staged: "Staged Changes"
        case .unstaged: "Unstaged Changes"
        }
    }
}

public extension HistoryFlowUncommittedScope {
    /// The scope whose comparison `request` makes, or nil when it compares commits.
    init?(request: HistoryFlowRevisionRequest) {
        switch (request.base, request.target) {
        case (.index, .workingTree): self = .unstaged
        case (_, .index): self = .staged
        case (_, .workingTree): self = .all
        default: return nil
        }
    }
}

public struct HistoryFlowRevisionRequest: Equatable, Sendable {
    public let repositoryURL: URL
    public let base: HistoryFlowEndpoint
    public let target: HistoryFlowEndpoint

    public init(repositoryURL: URL, base: HistoryFlowEndpoint, target: HistoryFlowEndpoint) {
        self.repositoryURL = repositoryURL
        self.base = base
        self.target = target
    }

    /// Two commits.
    public init(repositoryURL: URL, base: String, target: String) {
        self.init(repositoryURL: repositoryURL, base: .commit(base), target: .commit(target))
    }

    /// Whether either side can change without a commit, so the review reloads when the index refreshes.
    public var isUncommitted: Bool {
        base.isUncommitted || target.isUncommitted
    }
}

/// What the Flow tab says when a comparison changes no file Flow can analyze.
public enum HistoryFlowEmptyReport {
    /// The first line for `request`, or for a commit when no request is known.
    public static func summary(for request: HistoryFlowRevisionRequest?) -> String {
        switch (request?.base, request?.target) {
        case (.index?, _): "There are no unstaged changes to files Flow can analyze."
        case (_, .index?): "There are no staged changes to files Flow can analyze."
        case (_, .workingTree?): "There are no uncommitted changes to files Flow can analyze."
        default: "This commit changes no files Flow can analyze."
        }
    }
}

public enum HistoryFlowSelectionDecision: Equatable, Sendable {
    case inactive
    case message(String)
    case load(HistoryFlowRevisionRequest)
}

public struct HistoryFlowSelectionPolicy: Sendable {
    public init() {}

    /// The comparison for the selected rows. The Uncommitted Changes row compares the sides `uncommittedScope`
    /// names; a commit compares its first parent with itself.
    public func decision(
        repositoryURL: URL?,
        commits: [HistoryFlowCommitInput],
        uncommittedScope: HistoryFlowUncommittedScope = .all
    ) -> HistoryFlowSelectionDecision {
        guard commits.count == 1, let commit = commits.first else {
            return .message("Select one commit to review its flow delta.")
        }
        if commit.isWorkingState {
            guard let repositoryURL else {
                return .message("The repository working directory is unavailable.")
            }
            return .load(HistoryFlowRevisionRequest(
                repositoryURL: repositoryURL,
                base: uncommittedScope.base,
                target: uncommittedScope.target
            ))
        }
        guard let base = commit.firstParentSHA else {
            return .message("This root commit has no parent revision to compare.")
        }
        guard let repositoryURL else {
            return .message("The repository working directory is unavailable.")
        }
        return .load(HistoryFlowRevisionRequest(repositoryURL: repositoryURL, base: base, target: commit.sha))
    }
}
