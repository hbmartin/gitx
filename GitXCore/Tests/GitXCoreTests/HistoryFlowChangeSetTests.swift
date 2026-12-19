import Foundation
@testable import GitXCore
import XCTest

final class HistoryFlowChangeSetTests: XCTestCase {
    /// `git diff --raw -z` output for name-status style `fields`: each status
    /// becomes a raw header between two regular files.
    private func raw(_ fields: [String]) -> Data {
        let statuses: Set<Character> = ["A", "C", "D", "M", "R", "T"]
        let raw = fields.map { field in
            field.count <= 4 && field.first.map(statuses.contains) == true
                ? ":100644 100644 \(String(repeating: "0", count: 40)) \(String(repeating: "1", count: 40)) \(field)"
                : field
        }
        return Data((raw.joined(separator: "\0") + "\0").utf8)
    }

    private func isSwift(_ path: String) -> Bool {
        path.hasSuffix(".swift")
    }

    func testReducesRenamesAcrossTheSupportedBoundaryToTheLoadableSide() throws {
        let data = raw([
            "R100", "Foo.swift", "Foo.swift.bak",
            "R087", "Bar.txt", "Bar.swift",
            "R100", "Both.swift", "Renamed.swift",
        ])

        let files = try HistoryFlowChangeSet.changedFiles(raw: data, isAnalyzable: isSwift)

        XCTAssertEqual(files, [
            HistoryFlowChangedFile(oldPath: "Foo.swift", newPath: nil),
            HistoryFlowChangedFile(oldPath: nil, newPath: "Bar.swift"),
            HistoryFlowChangedFile(oldPath: "Both.swift", newPath: "Renamed.swift"),
        ])
    }

    func testDropsRecordsWithoutAnAnalyzableSide() throws {
        let data = raw([
            "M", "README.md",
            "A", "Added.swift",
            "D", "Deleted.swift",
            "R100", "Old.txt", "New.txt",
            "M", "Changed.swift",
            "C075", "Source.swift", "Copy.swift",
            "T", "Link.swift",
        ])

        let files = try HistoryFlowChangeSet.changedFiles(raw: data, isAnalyzable: isSwift)

        XCTAssertEqual(files, [
            HistoryFlowChangedFile(oldPath: nil, newPath: "Added.swift"),
            HistoryFlowChangedFile(oldPath: "Deleted.swift", newPath: nil),
            HistoryFlowChangedFile(oldPath: "Changed.swift", newPath: "Changed.swift"),
            HistoryFlowChangedFile(oldPath: "Source.swift", newPath: "Copy.swift"),
            HistoryFlowChangedFile(oldPath: "Link.swift", newPath: "Link.swift"),
        ])
    }

    /// A submodule's commit is not among the repository's objects, so a side
    /// that is a submodule is left out: a file that became one is a deletion,
    /// one that became a file is an addition, and a change between
    /// submodules, or of a submodule, has no side to load.
    func testSubmoduleSidesAreLeftOut() throws {
        let zero = String(repeating: "0", count: 40)
        let object = String(repeating: "1", count: 40)
        let records = [
            ":100644 160000 \(object) \(object) T", "Library.swift",
            ":160000 100644 \(object) \(object) T", "Vendored.swift",
            ":160000 160000 \(object) \(object) M", "Module.swift",
            ":000000 160000 \(zero) \(object) A", "Added.swift",
            ":120000 100644 \(object) \(object) T", "Link.swift",
            ":xyz", "Bad.swift",
        ]
        let data = Data((records.dropLast(2).joined(separator: "\0") + "\0").utf8)

        let files = try HistoryFlowChangeSet.changedFiles(raw: data, isAnalyzable: isSwift)

        XCTAssertEqual(files, [
            HistoryFlowChangedFile(oldPath: "Library.swift", newPath: nil),
            HistoryFlowChangedFile(oldPath: nil, newPath: "Vendored.swift"),
            HistoryFlowChangedFile(oldPath: "Link.swift", newPath: "Link.swift"),
        ])
        XCTAssertThrowsError(
            try HistoryFlowChangeSet.changedFiles(raw: Data((records.suffix(2).joined(separator: "\0") + "\0").utf8), isAnalyzable: isSwift)
        ) { error in
            XCTAssertEqual(error as? HistoryFlowChangeSetError, .malformedNameStatus, "A header needs five fields")
        }
    }

    func testLeadingBOMIsPartOfTheFilename() throws {
        let name = "\u{FEFF}File.swift"
        let changes = try HistoryFlowChangeSet.changedFiles(raw: raw(["A", name, "A", "File.swift"]), isAnalyzable: isSwift)
        XCTAssertEqual(changes.compactMap { $0.newPath.map { Data($0.utf8) } }, [Data(name.utf8), Data("File.swift".utf8)])
    }

    func testEmptyOutputYieldsNoFiles() throws {
        XCTAssertEqual(try HistoryFlowChangeSet.changedFiles(raw: Data(), isAnalyzable: isSwift), [])
    }

    func testRejectsTruncatedAndNonUTF8Records() {
        XCTAssertThrowsError(
            try HistoryFlowChangeSet.changedFiles(raw: raw(["R100", "Only.swift"]), isAnalyzable: isSwift)
        ) { error in
            XCTAssertEqual(error as? HistoryFlowChangeSetError, .malformedNameStatus)
        }
        XCTAssertThrowsError(
            try HistoryFlowChangeSet.changedFiles(raw: raw(["A"]), isAnalyzable: isSwift)
        ) { error in
            XCTAssertEqual(error as? HistoryFlowChangeSetError, .malformedNameStatus)
        }
        for status in ["D", "M", "T"] {
            XCTAssertThrowsError(
                try HistoryFlowChangeSet.changedFiles(raw: raw([status]), isAnalyzable: isSwift)
            ) { error in
                XCTAssertEqual(error as? HistoryFlowChangeSetError, .malformedNameStatus)
            }
        }
        XCTAssertThrowsError(
            try HistoryFlowChangeSet.changedFiles(raw: Data([0x3A, 0x00, 0xFF, 0xFE, 0x00]), isAnalyzable: isSwift)
        ) { error in
            XCTAssertEqual(error as? HistoryFlowChangeSetError, .invalidUTF8)
        }
    }

    func testErrorsDescribeTheMalformedGitOutput() {
        XCTAssertEqual(
            HistoryFlowChangeSetError.invalidUTF8.description,
            "Git returned non-UTF-8 changed-file data."
        )
        XCTAssertEqual(
            HistoryFlowChangeSetError.malformedNameStatus.description,
            "Git returned malformed NUL-delimited changed-file data."
        )
    }

    /// An untracked file reconciles only with a listed file whose path has
    /// its bytes, as Git compares paths, and not with one that Swift spells
    /// alike, whose accent is composed otherwise.
    func testUntrackedFilesReconcileOnlyWithTheirOwnSpelling() {
        let precomposed = "caf\u{e9}.swift"
        let decomposed = "cafe\u{301}.swift"
        func bytes(_ files: [HistoryFlowChangedFile]) -> [[[UInt8]?]] {
            files.map { [$0.oldPath.map { Array($0.utf8) }, $0.newPath.map { Array($0.utf8) }] }
        }

        let deletion = HistoryFlowChangeSet.reconciling(
            untracked: [.init(decomposed)],
            with: [HistoryFlowChangedFile(oldPath: precomposed, newPath: nil)],
            isAnalyzable: { _ in true }
        )
        // A rename that only composes the accent otherwise, whose source is back on disk.
        let rename = HistoryFlowChangeSet.reconciling(
            untracked: [.init(precomposed)],
            with: [HistoryFlowChangedFile(oldPath: precomposed, newPath: decomposed)],
            isAnalyzable: { _ in true }
        )

        XCTAssertEqual(bytes(deletion), [[Array(precomposed.utf8), nil], [nil, Array(decomposed.utf8)]])
        XCTAssertEqual(bytes(rename), [[nil, Array(decomposed.utf8)], [Array(precomposed.utf8), Array(precomposed.utf8)]])
    }

    /// Git compares the working tree through the index, so files on disk at
    /// paths the index dropped are reconciled with the listed changes.
    func testUntrackedFilesAreReconciledWithTheChangesGitListed() {
        func file(_ old: String?, _ new: String?) -> HistoryFlowChangedFile {
            HistoryFlowChangedFile(oldPath: old, newPath: new)
        }
        let listed = [
            file("Old.swift", "New.swift"), // a staged rename whose source is back on disk
            file("Gone.swift", nil), // a staged deletion that is back on disk
            file("Moved.swift", "Elsewhere.swift"), // a rename whose source stays gone
            file("Kept.swift", "Kept.swift"),
        ]
        let reconciled = HistoryFlowChangeSet.reconciling(
            untracked: ["Old.swift", "Gone.swift", "Added.swift", "notes.txt"],
            with: listed,
            isAnalyzable: { $0.hasSuffix(".swift") }
        )

        XCTAssertEqual(reconciled, [
            file(nil, "New.swift"),
            file("Gone.swift", "Gone.swift"),
            file("Moved.swift", "Elsewhere.swift"),
            file("Kept.swift", "Kept.swift"),
            file(nil, "Added.swift"),
            file("Old.swift", "Old.swift"),
        ])
        XCTAssertEqual(
            HistoryFlowChangeSet.reconciling(untracked: [], with: listed, isAnalyzable: { _ in true }),
            listed,
            "Nothing untracked changes nothing"
        )
    }
}
