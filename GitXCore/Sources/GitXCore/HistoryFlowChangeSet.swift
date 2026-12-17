import Foundation

/// One changed path pair from `git diff --raw -z`, reduced to the sides a
/// flow analysis can actually load.
public struct HistoryFlowChangedFile: Equatable, Sendable {
    /// The pre-image path; `nil` for an addition or a rename from an unsupported file.
    public let oldPath: String?
    /// The post-image path; `nil` for a deletion or a rename to an unsupported file.
    public let newPath: String?

    public init(oldPath: String?, newPath: String?) {
        precondition(oldPath != nil || newPath != nil, "A changed file needs at least one side")
        self.oldPath = oldPath
        self.newPath = newPath
    }
}

public enum HistoryFlowChangeSetError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidUTF8
    case malformedNameStatus

    public var description: String {
        switch self {
        case .invalidUTF8: "Git returned non-UTF-8 changed-file data."
        case .malformedNameStatus: "Git returned malformed NUL-delimited changed-file data."
        }
    }
}

/// Parses `git diff --raw -z --find-renames` output into the files a flow
/// analysis should load.
public enum HistoryFlowChangeSet {
    /// The mode Git gives a submodule: a commit of another repository, which
    /// has no text here.
    static let submoduleMode = "160000"

    /// Returns the changed files whose remaining sides all satisfy
    /// `isAnalyzable`, leaving out every side that is a submodule.
    ///
    /// A rename or copy that straddles the supported-language boundary is
    /// reduced to the side that can be loaded: `Foo.swift -> Foo.swift.bak`
    /// becomes a deletion of `Foo.swift`, and `Foo.txt -> Foo.swift` an addition
    /// of `Foo.swift`. In the same way a file that became a submodule is a
    /// deletion, and a submodule that became a file an addition: the
    /// submodule's commit is not among this repository's objects. Records with
    /// no analyzable side are dropped, so nothing that is returned can point at
    /// a path the caller cannot load.
    public static func changedFiles(
        raw data: Data,
        isAnalyzable: (String) -> Bool
    ) throws -> [HistoryFlowChangedFile] {
        let fields = try data.split(separator: 0, omittingEmptySubsequences: true).map { field in
            guard let text = String(data: field, encoding: .utf8) else {
                throw HistoryFlowChangeSetError.invalidUTF8
            }
            return text
        }

        var index = 0
        var files: [HistoryFlowChangedFile] = []
        while index < fields.count {
            // `:<old mode> <new mode> <old object> <new object> <status>`
            let header = fields[index].split(separator: " ", omittingEmptySubsequences: false)
            guard header.count == 5, header[0].first == ":", let status = header[4].first else {
                throw HistoryFlowChangeSetError.malformedNameStatus
            }
            index += 1
            let record: (oldPath: String?, newPath: String?)
            switch status {
            case "R", "C":
                // Renames and copies carry a similarity score and two paths.
                guard index + 1 < fields.count else { throw HistoryFlowChangeSetError.malformedNameStatus }
                record = (fields[index], fields[index + 1])
                index += 2
            case "A":
                guard index < fields.count else { throw HistoryFlowChangeSetError.malformedNameStatus }
                record = (nil, fields[index])
                index += 1
            case "D":
                guard index < fields.count else { throw HistoryFlowChangeSetError.malformedNameStatus }
                record = (fields[index], nil)
                index += 1
            default:
                // M, and any single-path status the caller's diff filter lets
                // through (such as a type change), name one path on both sides.
                guard index < fields.count else { throw HistoryFlowChangeSetError.malformedNameStatus }
                record = (fields[index], fields[index])
                index += 1
            }

            let oldPath = header[0].dropFirst() == submoduleMode ? nil : record.oldPath.flatMap { isAnalyzable($0) ? $0 : nil }
            let newPath = header[1] == submoduleMode ? nil : record.newPath.flatMap { isAnalyzable($0) ? $0 : nil }
            guard oldPath != nil || newPath != nil else { continue }
            files.append(HistoryFlowChangedFile(oldPath: oldPath, newPath: newPath))
        }
        return files
    }
}

public extension HistoryFlowChangeSet {
    /// `files`, from comparing a commit with the working tree, with the
    /// `untracked` files Git lists apart from them. Git compares the working
    /// tree through the index, so a file on disk at a path the index no
    /// longer has goes unseen by `files`:
    ///
    /// - A deleted path that is back on disk compares the commit's file with
    ///   the one on disk.
    /// - A rename's source that is back on disk does the same, and the
    ///   rename's target is an addition: in the working tree the source was
    ///   never moved, only copied.
    /// - Any other analyzable untracked file is an addition.
    ///
    /// Paths compare by their bytes, as Git compares them: an untracked path
    /// with an accent precomposed is no deleted path with it decomposed.
    static func reconciling(
        untracked: Set<HistoryFlowGoModules.ExactPath>,
        with files: [HistoryFlowChangedFile],
        isAnalyzable: (String) -> Bool
    ) -> [HistoryFlowChangedFile] {
        var files = files
        for path in untracked.map(\.path).sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) })
            where isAnalyzable(path)
        {
            guard let index = files.firstIndex(where: { $0.oldPath?.utf8.elementsEqual(path.utf8) == true }) else {
                files.append(HistoryFlowChangedFile(oldPath: nil, newPath: path))
                continue
            }
            if let target = files[index].newPath, !target.utf8.elementsEqual(path.utf8) {
                files[index] = HistoryFlowChangedFile(oldPath: nil, newPath: target)
                files.append(HistoryFlowChangedFile(oldPath: path, newPath: path))
            } else {
                files[index] = HistoryFlowChangedFile(oldPath: path, newPath: path)
            }
        }
        return files
    }
}
