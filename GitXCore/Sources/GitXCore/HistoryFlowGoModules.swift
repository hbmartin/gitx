import Foundation

/// Where a Go file's package import path comes from: the module its nearest
/// `go.mod` declares, plus the file's folder below that `go.mod`. FlowDelta
/// resolves calls between Go packages by these paths.
public enum HistoryFlowGoModules {
    /// A repository path that compares and hashes by its UTF-8 bytes, as Git
    /// compares paths. Swift takes two spellings of one name, such as a
    /// precomposed and a decomposed é, for one string, but a revision can hold
    /// a file under one spelling and a folder under the other.
    public struct ExactPath: Hashable, Sendable, ExpressibleByStringLiteral {
        public let path: String

        public init(_ path: String) {
            self.path = path
        }

        public init(stringLiteral path: String) {
            self.path = path
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }

        public func hash(into hasher: inout Hasher) {
            for byte in path.utf8 {
                hasher.combine(byte)
            }
        }
    }

    /// Every `go.mod` that could own one of `paths`: one in each folder from
    /// the file's own up to the repository root, in Git's byte order and
    /// without repeats. A folder of one of `paths` is a folder on the
    /// revision that holds that path, so it is no candidate, even when it is
    /// named go.mod. Paths compare by their bytes, so a folder does not rule
    /// out a go.mod whose path only another spelling of its name shares.
    public static func manifestCandidates(for paths: [String]) -> [String] {
        let folders = Set(paths.flatMap(foldersAbove).map { ExactPath($0) })
        var candidates = Set<ExactPath>()
        for manifest in paths.flatMap(manifestsAbove) {
            let candidate = ExactPath(manifest)
            if !folders.contains(candidate) {
                candidates.insert(candidate)
            }
        }
        return candidates.map(\.path).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// The most argument bytes one manifest lookup passes Git: well within
    /// macOS's 1 MiB limit on arguments and environment together.
    public static let maximumArgumentBytes = 128 * 1024

    /// The arguments for `candidates`, in order, each candidate's from
    /// `arguments`, split so that no batch's arguments, each with its
    /// terminating NUL, take more than `maximumBytes`. A candidate's arguments
    /// stay together, and go alone when they take more than that.
    public static func batches(
        of candidates: [String],
        maximumBytes: Int,
        arguments: (String) -> [String] = { [$0] }
    ) -> [[String]] {
        var batches: [[String]] = []
        var batch: [String] = []
        var bytes = 0
        for candidate in candidates {
            let candidateArguments = arguments(candidate)
            let size = candidateArguments.reduce(0) { $0 + $1.utf8.count + 1 }
            if !batch.isEmpty, bytes + size > maximumBytes {
                batches.append(batch)
                batch = []
                bytes = 0
            }
            batch += candidateArguments
            bytes += size
        }
        if !batch.isEmpty {
            batches.append(batch)
        }
        return batches
    }

    /// Pathspecs that match only the index entry at `candidate`. Git matches a
    /// pathspec that names a folder to every entry below it, so the second
    /// leaves those out. Pass them without `--literal-pathspecs`, which would
    /// read their magic as part of the path.
    public static func exactIndexPathspecs(for candidate: String) -> [String] {
        [":(literal)" + candidate, ":(exclude,literal)" + candidate + "/"]
    }

    /// Where a Go file stands among the modules of a revision.
    public enum ModulePlacement: Equatable, Sendable {
        /// The nearest folder above the file that may hold a `go.mod` holds this one, whose module owns the file.
        case module(manifest: String)
        /// The nearest folder above the file that may hold a `go.mod` might hold this one: its presence could not
        /// be learned, so the file's module is unknown, whatever folders farther up hold.
        case undetermined(manifest: String)
        /// No folder above the file holds a `go.mod`.
        case outsideEveryModule
    }

    /// Where `path` stands, given the `go.mod` candidates a revision is
    /// known to have, `present`, and those whose presence could not be
    /// learned, `undetermined`. The Go command takes the nearest folder that
    /// holds a `go.mod` as the module's root, so the nearest candidate that
    /// is present or undetermined decides: a present one nearer than an
    /// undetermined one still owns the file, and an undetermined one nearer
    /// than a present one leaves its module unknown.
    public static func placement(
        of path: String,
        present: Set<ExactPath>,
        undetermined: Set<ExactPath>
    ) -> ModulePlacement {
        switch possibleOwners(of: path, present: present, undetermined: undetermined).first {
        case let .present(manifest)?: .module(manifest: manifest)
        case let .undetermined(manifest)?: .undetermined(manifest: manifest)
        case nil: .outsideEveryModule
        }
    }

    /// A `go.mod` that may own a file.
    public enum PossibleOwner: Equatable, Sendable {
        /// The revision has this one, which owns the file when no nearer one exists.
        case present(manifest: String)
        /// Whether the revision has this one could not be learned.
        case undetermined(manifest: String)
    }

    /// Each `go.mod` that may own `path`, nearest first: every one whose
    /// presence could not be learned, up to and with the nearest present one,
    /// which owns the file when none nearer exists. A `go.mod` farther up
    /// than that one owns no file below it. Empty when the file is outside
    /// every module.
    public static func possibleOwners(
        of path: String,
        present: Set<ExactPath>,
        undetermined: Set<ExactPath>
    ) -> [PossibleOwner] {
        var owners: [PossibleOwner] = []
        for manifest in manifestsAbove(path) {
            let candidate = ExactPath(manifest)
            if present.contains(candidate) {
                owners.append(.present(manifest: manifest))
                break
            }
            if undetermined.contains(candidate) {
                owners.append(.undetermined(manifest: manifest))
            }
        }
        return owners
    }

    /// The module path a `go.mod` declares, read as the Go command reads it:
    /// `//` comments end at the line's end, even right after a path; a
    /// `module ( … )` block holds the directive; a double-quoted path is
    /// unquoted with Go's escapes. Nil when the file declares no module, or
    /// declares one in a way the Go command refuses: without a path, more
    /// than once, with backquotes or a quote outside double quotes, with a
    /// `/*` comment, or with a path that is not a valid import path.
    public static func moduleName(in manifest: String) -> String? {
        guard let lines = GoModLexer.lines(of: manifest) else { return nil }
        // Each module directive's arguments.
        var directives: [[GoModLexer.Token]] = []
        var index = lines.startIndex
        while index < lines.endIndex {
            let line = lines[index]
            index += 1
            guard line.count == 2, line[1] == .open, case .word = line[0] else {
                if line.first == .word("module") {
                    directives.append(Array(line.dropFirst()))
                }
                continue
            }
            // A block holds its verb's arguments, one directive to a line.
            while index < lines.endIndex, lines[index] != [.close] {
                if line[0] == .word("module") {
                    directives.append(lines[index])
                }
                index += 1
            }
            guard index < lines.endIndex else { return nil }
            index += 1
        }
        guard directives.count == 1, directives[0].count == 1, let path = directives[0][0].modulePath,
              isValidImportPath(path)
        else { return nil }
        return path
    }

    /// Whether the go command accepts `path` as an import path, as it checks
    /// a main module's path before loading it (`module.CheckImportPath`):
    /// non-empty elements of ASCII letters, digits and `-._~+`, no leading
    /// dash, no element of only dots or ending in one, no Windows device
    /// name before an element's first dot, and no `~` followed only by digits.
    static func isValidImportPath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("-") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy(isValidImportPathElement)
    }

    private static let windowsDeviceNames: Set<String> = Set(
        ["CON", "PRN", "AUX", "NUL"] + (1 ... 9).flatMap { ["COM\($0)", "LPT\($0)"] }
    )

    private static func isValidImportPathElement(_ element: Substring) -> Bool {
        guard !element.isEmpty, !element.allSatisfy({ $0 == "." }), !element.hasSuffix(".") else { return false }
        let allowed = element.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || ("0" ... "9").contains(scalar) || "-._~+".unicodeScalars.contains(scalar))
        }
        guard allowed else { return false }
        let short = element.prefix { $0 != "." }
        guard !windowsDeviceNames.contains(short.uppercased()) else { return false }
        // Windows short names, such as PROGRA~1.
        if let tilde = short.lastIndex(of: "~"), short.index(after: tilde) < short.endIndex {
            return !short[short.index(after: tilde)...].allSatisfy { ("0" ... "9").contains($0) }
        }
        return true
    }

    /// The import path of the package holding `path`, a file below the
    /// `go.mod` at `manifest` that declares `module`.
    public static func importPath(of path: String, manifest: String, module: String) -> String {
        let relative = names(of: path).dropLast().dropFirst(names(of: manifest).count - 1).joined(separator: "/")
        return relative.isEmpty ? module : module + "/" + relative
    }

    /// `path` as named from the folder of the `go.mod` at `manifest`, which
    /// is above it: a Go profile names the file by the module's path and then
    /// this.
    public static func path(of path: String, below manifest: String) -> String {
        names(of: path).dropFirst(names(of: manifest).count - 1).joined(separator: "/")
    }

    /// The folders that hold `path`, from its own up, without the repository root.
    private static func foldersAbove(_ path: String) -> [String] {
        var folders = names(of: path).dropLast()
        var above: [String] = []
        while !folders.isEmpty {
            above.append(folders.joined(separator: "/"))
            folders.removeLast()
        }
        return above
    }

    /// The `go.mod` paths from `path`'s own folder up to the repository root, nearest first.
    private static func manifestsAbove(_ path: String) -> [String] {
        var folders = names(of: path).dropLast()
        var manifests = [manifest(in: folders.joined(separator: "/"))]
        while !folders.isEmpty {
            folders.removeLast()
            manifests.append(manifest(in: folders.joined(separator: "/")))
        }
        return manifests
    }

    private static func manifest(in folder: String) -> String {
        folder.isEmpty ? "go.mod" : folder + "/go.mod"
    }

    /// The names in `path`, split at each `/` byte, as Git and the Go command
    /// split a path. Swift takes a `/` and a combining mark after it for one
    /// Character, so splitting the String itself would miss that slash.
    private static func names(of path: String) -> [String] {
        path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
    }
}

/// Splits a `go.mod` into lines of tokens as the Go command's lexer does.
private enum GoModLexer {
    enum Token: Equatable {
        case word(String)
        /// A double-quoted string, unquoted, or nil when Go cannot unquote it.
        case quoted(String?)
        /// A backquoted string, which Go reserves.
        case backquoted
        case open
        case close
        /// `[`, `]`, `{`, `}` or `,`, as in a `retract` interval.
        case punctuation

        /// The path a `module` directive with this argument declares, or nil
        /// when the Go command refuses it.
        var modulePath: String? {
            switch self {
            case let .word(word):
                word.contains(where: { $0 == "\"" || $0 == "'" || $0 == "`" }) ? nil : word
            case let .quoted(text):
                text
            case .backquoted, .open, .close, .punctuation:
                nil
            }
        }
    }

    /// The lines that hold tokens, or nil when Go's lexer refuses the file:
    /// an unterminated string, or a `/*` comment.
    static func lines(of text: String) -> [[Token]]? {
        var lines: [[Token]] = []
        var line: [Token] = []
        var scalars = Substring(text).unicodeScalars
        while let scalar = scalars.first {
            if scalar == "\n" {
                scalars.removeFirst()
                lines.append(line)
                line = []
            } else if CharacterSet.whitespaces.contains(scalar) || scalar == "\r" {
                scalars.removeFirst()
            } else if scalars.starts(with: "//".unicodeScalars) {
                while let next = scalars.first, next != "\n" {
                    scalars.removeFirst()
                }
            } else if "()[]{},".unicodeScalars.contains(scalar) {
                scalars.removeFirst()
                line.append(scalar == "(" ? .open : scalar == ")" ? .close : .punctuation)
            } else if scalar == "\"" || scalar == "`" {
                guard let token = quotedString(&scalars) else { return nil }
                line.append(token)
            } else {
                var word = String.UnicodeScalarView()
                while let next = scalars.first, isWordScalar(next) {
                    if scalars.starts(with: "//".unicodeScalars) {
                        break
                    }
                    if scalars.starts(with: "/*".unicodeScalars) {
                        return nil
                    }
                    word.append(next)
                    scalars.removeFirst()
                }
                guard !word.isEmpty else { return nil }
                line.append(.word(String(word)))
            }
        }
        lines.append(line)
        return lines.filter { !$0.isEmpty }
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        !"()[]{},".unicodeScalars.contains(scalar) && !CharacterSet.whitespacesAndNewlines.contains(scalar)
            && scalar.properties.generalCategory != .control
    }

    /// The string at the start of `scalars`, which ends on its line.
    private static func quotedString(_ scalars: inout Substring.UnicodeScalarView) -> Token? {
        let quote = scalars.removeFirst()
        var body = String.UnicodeScalarView()
        while let scalar = scalars.first {
            guard scalar != "\n" else { return nil }
            scalars.removeFirst()
            if scalar == quote {
                return quote == "`" ? .backquoted : .quoted(unquoted(body))
            }
            body.append(scalar)
            if scalar == "\\", quote != "`" {
                guard let escaped = scalars.first, escaped != "\n" else { return nil }
                body.append(escaped)
                scalars.removeFirst()
            }
        }
        return nil
    }

    /// The text of a double-quoted Go string's `body`, with its escapes
    /// decoded as `strconv.Unquote` decodes them, or nil when one is invalid.
    private static func unquoted(_ body: String.UnicodeScalarView) -> String? {
        let single: [Unicode.Scalar: UInt8] = ["a": 7, "b": 8, "f": 12, "n": 10, "r": 13, "t": 9, "v": 11, "\\": 92, "\"": 34]
        var bytes: [UInt8] = []
        var scalars = Substring(String(body)).unicodeScalars
        while let scalar = scalars.popFirst() {
            // The lexer keeps a backslash only with the character it escapes.
            guard scalar == "\\", let escape = scalars.first else {
                bytes += Array(String(scalar).utf8)
                continue
            }
            if let byte = single[escape] {
                scalars.removeFirst()
                bytes.append(byte)
                continue
            }
            // \xHH and \OOO name a byte, \uHHHH and \UHHHHHHHH a character.
            let (skip, count, radix) = switch escape {
            case "x": (1, 2, 16)
            case "0" ... "7": (0, 3, 8)
            case "u": (1, 4, 16)
            case "U": (1, 8, 16)
            default: (0, 0, 0)
            }
            scalars.removeFirst(skip)
            // Only this escape's digits are read: counting the rest of the
            // token for each escape would make a long token quadratic.
            let digits = scalars.prefix(count)
            guard count > 0, let value = Self.value(of: digits, count: count, radix: UInt32(radix)) else { return nil }
            scalars.removeFirst(count)
            if count <= 3 {
                guard value <= 0xFF else { return nil }
                bytes.append(UInt8(value))
            } else {
                guard let character = Unicode.Scalar(value) else { return nil }
                bytes += Array(String(character).utf8)
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// The number `count` digits in `radix` spell, or nil when there are
    /// fewer or one is not a digit; a sign is not a digit.
    private static func value(of digits: Substring.UnicodeScalarView, count: Int, radix: UInt32) -> UInt32? {
        var value: UInt32 = 0
        var read = 0
        for scalar in digits {
            let digit: UInt32? = switch scalar {
            case "0" ... "9": scalar.value - 48
            case "a" ... "f": scalar.value - 87
            case "A" ... "F": scalar.value - 55
            default: nil
            }
            guard let digit, digit < radix else { return nil }
            value = value &* radix &+ digit
            read += 1
        }
        return read == count ? value : nil
    }
}
