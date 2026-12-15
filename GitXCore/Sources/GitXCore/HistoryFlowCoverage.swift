import Foundation

/// The format of a coverage file, as far as GitX's choices about it care.
public enum HistoryFlowCoverageFormat: Equatable, Sendable {
    /// LCOV tracefiles, which name files by path, usually absolute.
    case lcov
    /// Go cover profiles, which name files by import path.
    case goProfile
}

/// When coverage loaded into a History window describes the comparison on screen, and how its paths begin.
public enum HistoryFlowCoveragePolicy {
    /// The largest coverage file GitX reads.
    public static let maximumBytes = 64 * 1024 * 1024

    /// Whether coverage applies to a comparison with `target`, which resolved to `resolvedTarget`, while HEAD is
    /// `head`. Tests ran against the files on disk, so coverage describes the working tree, and the index or HEAD
    /// as far as they match it. Any other commit's code may differ from what the tests ran, and its untested
    /// marks could point at the wrong lines.
    public static func applies(to target: HistoryFlowEndpoint, resolvedTarget: String, head: String?) -> Bool {
        switch target {
        case .index, .workingTree, .head:
            true
        case .commit:
            head == resolvedTarget
        }
    }

    /// What coverage paths start with before the repository-relative path. LCOV tools usually write absolute
    /// paths in the working directory; a Go profile names files by import path, in the module the root go.mod
    /// declares, if it declares one.
    public static func root(for format: HistoryFlowCoverageFormat, workingDirectory: URL, rootGoModule: String?) -> String? {
        switch format {
        case .lcov:
            workingDirectory.standardizedFileURL.path
        case .goProfile:
            rootGoModule
        }
    }
}
