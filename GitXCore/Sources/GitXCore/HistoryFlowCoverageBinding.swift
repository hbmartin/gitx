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
        /// The file's text was read, but when it was last modified or when the coverage file was written is
        /// unknown, so it may not be what the tests ran.
        case unverifiable
        /// A line checksum the coverage records differs from the 0-based `line` of the file's text, so its tests
        /// ran another text. Checksums cover only the lines the tests instrumented, so agreeing ones vouch for
        /// nothing.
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
        /// FlowDelta found the coverage stale for the file's text, as when it records a line past the end, and
        /// left it out.
        case staleCoverage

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
            case .staleCoverage:
                "its coverage does not fit its text, as when it records a line past the end"
            }
        }
    }

    /// Each described file's state, by repository-relative path.
    public let states: [String: FileState]
    /// How many files the coverage names that match no file in the working tree.
    public let unmatchedCoveragePathCount: Int

    public init(states: [String: FileState], unmatchedCoveragePathCount: Int) {
        self.states = states
        self.unmatchedCoveragePathCount = unmatchedCoveragePathCount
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

    /// The names a changed file's path can end with for FlowDelta to match it to the coverage path `path`. FlowDelta
    /// reads a coverage path two ways: as Git reads a path, with `/` alone separating its components, and with `\`
    /// separating them too. Either way it drops empty and `.` components and lets `..` remove the one before it. Each
    /// reading's last component, cut after its last `/` or `\` as `fileName(ofRepositoryPath:)` cuts a changed
    /// file's path, is a name; a file whose name is neither cannot match.
    public static func fileNames(ofCoveragePath path: String) -> Set<String> {
        var names: Set<String> = []
        for splitsBackslashes in [false, true] {
            var components: [Substring] = []
            for component in path.split(whereSeparator: { $0 == "/" || splitsBackslashes && $0 == "\\" })
                where component != "."
            {
                if component == "..", let last = components.last, last != ".." {
                    components.removeLast()
                } else {
                    components.append(component)
                }
            }
            if let last = components.last {
                names.insert(String(fileName(ofRepositoryPath: String(last))))
            }
        }
        return names
    }

    /// The part of `path`, a changed file's repository path, after its last `/` or `\`, without copying it: a
    /// working tree can list a million paths.
    public static func fileName(ofRepositoryPath path: String) -> Substring {
        guard let separator = path.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return Substring(path) }
        return path[path.index(after: separator)...]
    }

    /// The path a Go cover profile names a file by: the import path of its package, then its file name.
    public static func goCoveragePath(forRepositoryPath path: String, packageImportPath: String) -> String {
        "\(packageImportPath)/\(goFileName(ofPath: path))"
    }

    /// The part of `path`, a Go cover profile's path or a repository path, after its last `/` byte, which is where
    /// Go and Git end a file's folder. Swift takes that `/` and a combining mark that starts the name for one
    /// Character, which `fileName(ofRepositoryPath:)` does not cut at, so this cuts at the path's scalars.
    public static func goFileName(ofPath path: String) -> Substring {
        let scalars = path.unicodeScalars
        guard let slash = scalars.lastIndex(of: "/") else { return Substring(path) }
        return Substring(scalars[scalars.index(after: slash)...])
    }

    /// Lines for the Flow diagnostics banner naming the changed files whose coverage is unknown, sorted by path,
    /// at most `maximumDetails` of them, and how many coverage files matched nothing; then, when coverage applies
    /// to `unverifiedFileCount` changed files without identifying their whole source, that it is unverified. None
    /// when no changed file has unknown or unverified coverage.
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

    /// Says that coverage from `fileName` applies to `count` changed files without identifying the whole source its
    /// tests ran, as no Go profile or lcov tracefile does: lcov's line checksums cover only instrumented lines.
    static func unverifiedNote(fileName: String, count: Int) -> String {
        let files = count == 1 ? "1 changed file" : "\(count) changed files"
        return "Coverage from “\(fileName)” is unverified for \(files): it does not identify the whole source its "
            + "tests ran, so GitX assumes files not modified since it was written are that source."
    }
}
