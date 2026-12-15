import Foundation
@testable import GitXCore
import XCTest

final class HistoryFlowChangeSetTests: XCTestCase {
    private func nameStatus(_ fields: [String]) -> Data {
        Data((fields.joined(separator: "\0") + "\0").utf8)
    }

    private func isSwift(_ path: String) -> Bool {
        path.hasSuffix(".swift")
    }

    func testReducesRenamesAcrossTheSupportedBoundaryToTheLoadableSide() throws {
        let data = nameStatus([
            "R100", "Foo.swift", "Foo.swift.bak",
            "R087", "Bar.txt", "Bar.swift",
            "R100", "Both.swift", "Renamed.swift",
        ])

        let files = try HistoryFlowChangeSet.changedFiles(nameStatus: data, isAnalyzable: isSwift)

        XCTAssertEqual(files, [
            HistoryFlowChangedFile(oldPath: "Foo.swift", newPath: nil),
            HistoryFlowChangedFile(oldPath: nil, newPath: "Bar.swift"),
            HistoryFlowChangedFile(oldPath: "Both.swift", newPath: "Renamed.swift"),
        ])
    }

    func testDropsRecordsWithoutAnAnalyzableSide() throws {
        let data = nameStatus([
            "M", "README.md",
            "A", "Added.swift",
            "D", "Deleted.swift",
            "R100", "Old.txt", "New.txt",
            "M", "Changed.swift",
            "C075", "Source.swift", "Copy.swift",
            "T", "Link.swift",
        ])

        let files = try HistoryFlowChangeSet.changedFiles(nameStatus: data, isAnalyzable: isSwift)

        XCTAssertEqual(files, [
            HistoryFlowChangedFile(oldPath: nil, newPath: "Added.swift"),
            HistoryFlowChangedFile(oldPath: "Deleted.swift", newPath: nil),
            HistoryFlowChangedFile(oldPath: "Changed.swift", newPath: "Changed.swift"),
            HistoryFlowChangedFile(oldPath: "Source.swift", newPath: "Copy.swift"),
            HistoryFlowChangedFile(oldPath: "Link.swift", newPath: "Link.swift"),
        ])
    }

    func testEmptyOutputYieldsNoFiles() throws {
        XCTAssertEqual(try HistoryFlowChangeSet.changedFiles(nameStatus: Data(), isAnalyzable: isSwift), [])
    }

    func testRejectsTruncatedAndNonUTF8Records() {
        XCTAssertThrowsError(
            try HistoryFlowChangeSet.changedFiles(nameStatus: nameStatus(["R100", "Only.swift"]), isAnalyzable: isSwift)
        ) { error in
            XCTAssertEqual(error as? HistoryFlowChangeSetError, .malformedNameStatus)
        }
        XCTAssertThrowsError(
            try HistoryFlowChangeSet.changedFiles(nameStatus: nameStatus(["A"]), isAnalyzable: isSwift)
        ) { error in
            XCTAssertEqual(error as? HistoryFlowChangeSetError, .malformedNameStatus)
        }
        for status in ["D", "M", "T"] {
            XCTAssertThrowsError(
                try HistoryFlowChangeSet.changedFiles(nameStatus: nameStatus([status]), isAnalyzable: isSwift)
            ) { error in
                XCTAssertEqual(error as? HistoryFlowChangeSetError, .malformedNameStatus)
            }
        }
        XCTAssertThrowsError(
            try HistoryFlowChangeSet.changedFiles(nameStatus: Data([0x4D, 0x00, 0xFF, 0xFE, 0x00]), isAnalyzable: isSwift)
        ) { error in
            XCTAssertEqual(error as? HistoryFlowChangeSetError, .invalidUTF8)
        }
    }

    func testErrorsDescribeTheMalformedGitOutput() {
        XCTAssertEqual(
            HistoryFlowChangeSetError.invalidUTF8.description,
            "Git returned non-UTF-8 name-status data."
        )
        XCTAssertEqual(
            HistoryFlowChangeSetError.malformedNameStatus.description,
            "Git returned malformed NUL-delimited name-status data."
        )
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
