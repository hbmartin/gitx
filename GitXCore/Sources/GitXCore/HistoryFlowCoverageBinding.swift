import Foundation

/// The bounds on a coverage file GitX loads into a History window.
public enum HistoryFlowCoveragePolicy {
    /// The largest coverage file GitX reads.
    public static let maximumBytes = 64 * 1024 * 1024
    /// The most line and branch entries its parse may produce, which bounds the memory a small profile of wide Go
    /// blocks could take.
    public static let maximumEntries = 4_000_000
}

/// Which working tree files loaded coverage describes, and the text each had when it was loaded.
///
/// Coverage records hits by line, so it describes only the text its tests ran. A review applies it to a changed
/// file only when the file's text there is the text the coverage was loaded for: the staged text of a file edited
/// since, an older commit's text or a file edited after loading has unknown coverage instead of marks on the wrong
/// lines. Fingerprints are opaque: the app hashes the texts.
public struct HistoryFlowCoverageBinding: Equatable, Sendable {
    /// What loading the coverage learned about one file it describes.
    public enum FileState: Equatable, Sendable {
        /// The file's text when the coverage was loaded.
        case loaded(fingerprint: String)
        /// The file changed after the coverage file was written, so its tests may have run another text.
        case modifiedAfterCoverage
        /// The file could not be read when the coverage was loaded, for the reason given.
        case unreadable(String)
        /// The file's text was read, but not when it was last modified, so it may not be what the tests ran.
        case unverifiable
        /// The coverage records each line's checksum, and the 0-based `line` of the file's text is not the line
        /// its tests ran.
        case differsFromCoverage(line: Int)
    }

    /// Why a changed file's coverage is unknown.
    public enum UnknownReason: Equatable, Sendable {
        case notInCoverage
        case differsFromLoadedText
        case modifiedAfterCoverage
        case unreadable(String)
        case unverifiable
        case differsFromCoverage(line: Int)

        /// A clause completing "path: ".
        public var explanation: String {
            switch self {
            case .notInCoverage:
                "the coverage does not include it"
            case .differsFromLoadedText:
                "its text differs from the file the coverage was loaded for"
            case .modifiedAfterCoverage:
                "it was modified after the coverage was written"
            case let .unreadable(reason):
                "it could not be read when the coverage was loaded: \(reason)"
            case .unverifiable:
                "GitX could not tell whether it changed after the coverage was written"
            case let .differsFromCoverage(line):
                "line \(line + 1) differs from the line the coverage was recorded for"
            }
        }
    }

    /// Each described file's state, by repository-relative path.
    public let states: [String: FileState]
    /// How many files the coverage names that match no file in the working tree.
    public let unmatchedCoveragePathCount: Int
    /// The loaded files whose coverage records the source its tests ran, a checksum of every line, and agrees
    /// with their text. The others are unverified: they are taken as what the tests ran because they were not
    /// modified after the coverage was written.
    public let verifiedPaths: Set<String>

    public init(states: [String: FileState], unmatchedCoveragePathCount: Int, verifiedPaths: Set<String> = []) {
        self.states = states
        self.unmatchedCoveragePathCount = unmatchedCoveragePathCount
        self.verifiedPaths = verifiedPaths
    }

    /// Nil when the coverage describes `path` with the text whose fingerprint is `fingerprint`; otherwise why its
    /// coverage is unknown.
    public func unknownReason(forPath path: String, fingerprint: String) -> UnknownReason? {
        switch states[path] {
        case nil:
            .notInCoverage
        case let .loaded(loaded):
            loaded == fingerprint ? nil : .differsFromLoadedText
        case .modifiedAfterCoverage:
            .modifiedAfterCoverage
        case let .unreadable(reason):
            .unreadable(reason)
        case .unverifiable:
            .unverifiable
        case let .differsFromCoverage(line):
            .differsFromCoverage(line: line)
        }
    }

    /// The path a Go cover profile names a file by: the import path of its package, then its file name.
    public static func goCoveragePath(forRepositoryPath path: String, packageImportPath: String) -> String {
        let name = path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
        return "\(packageImportPath)/\(name)"
    }

    /// Lines for the Flow diagnostics banner naming the changed files whose coverage is unknown, sorted by path,
    /// at most `maximumDetails` of them, and how many coverage files matched nothing; then, when coverage applies
    /// to `unverifiedFileCount` changed files it does not record the source of, that it is unverified. None when
    /// every changed file has known, verified coverage.
    public static func notes(
        fileName: String,
        unknown: [(path: String, reason: UnknownReason)],
        unmatchedCoveragePathCount: Int,
        unverifiedFileCount: Int = 0,
        maximumDetails: Int = 3
    ) -> [String] {
        let unverified = unverifiedFileCount == 0 ? [] : [unverifiedNote(fileName: fileName, count: unverifiedFileCount)]
        guard !unknown.isEmpty else { return unverified }
        let sorted = unknown.sorted { $0.path < $1.path }
        let files = sorted.count == 1 ? "1 changed file" : "\(sorted.count) changed files"
        var lines = ["Coverage from “\(fileName)” is unknown for \(files):"]
        lines += sorted.prefix(maximumDetails).map { file in
            let line = "\(file.path): \(file.reason.explanation)"
            return line.hasSuffix(".") ? line : line + "."
        }
        if sorted.count > maximumDetails {
            lines.append("… and \(sorted.count - maximumDetails) more.")
        }
        if unmatchedCoveragePathCount > 0 {
            let count = unmatchedCoveragePathCount == 1 ? "1 file" : "\(unmatchedCoveragePathCount) files"
            let verb = unmatchedCoveragePathCount == 1 ? "matches" : "match"
            lines.append("\(count) in the coverage \(verb) no file in this working tree.")
        }
        return lines + unverified
    }

    /// Says that coverage from `fileName` applies to `count` changed files without recording the source its tests
    /// ran, as a Go profile never does and an lcov tracefile written without checksums does not.
    static func unverifiedNote(fileName: String, count: Int) -> String {
        let files = count == 1 ? "1 changed file" : "\(count) changed files"
        return "Coverage from “\(fileName)” is unverified for \(files): it does not record the source its tests ran, "
            + "so GitX assumes files not modified since it was written are that source."
    }
}
