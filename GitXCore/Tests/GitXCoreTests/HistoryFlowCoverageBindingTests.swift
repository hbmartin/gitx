import Foundation
import GitXCore
import XCTest

final class HistoryFlowCoverageBindingTests: XCTestCase {
    private let binding = HistoryFlowCoverageBinding(
        states: [
            "Sources/Cart.swift": .loaded(fingerprint: "cart-b"),
            "Sources/Edited.swift": .modifiedAfterCoverage,
            "Sources/Huge.swift": .unreadable("It is larger than 2 MB."),
            "Sources/Link.swift": .unverifiable,
            "Sources/Stamped.swift": .differsFromCoverage(line: 4),
        ],
        unmatchedCoveragePathCount: 2
    )

    /// Coverage describes only the text its tests ran: the file's text when it was loaded.
    func testCoverageAppliesOnlyToTheTextItWasLoadedFor() {
        XCTAssertNil(binding.unknownReason(forPath: "Sources/Cart.swift", fingerprint: "cart-b"))
        XCTAssertEqual(
            binding.unknownReason(forPath: "Sources/Cart.swift", fingerprint: "cart-a"),
            .differsFromLoadedText,
            "The staged text of a file edited since, or an older commit's"
        )
        XCTAssertEqual(binding.unknownReason(forPath: "Sources/Edited.swift", fingerprint: "edited"), .modifiedAfterCoverage)
        XCTAssertEqual(
            binding.unknownReason(forPath: "Sources/Huge.swift", fingerprint: "huge"),
            .unreadable("It is larger than 2 MB.")
        )
        XCTAssertEqual(binding.unknownReason(forPath: "Sources/Link.swift", fingerprint: "link"), .unverifiable)
        XCTAssertEqual(
            binding.unknownReason(forPath: "Sources/Stamped.swift", fingerprint: "stamped"),
            .differsFromCoverage(line: 4)
        )
        XCTAssertEqual(
            HistoryFlowCoverageBinding.UnknownReason.differsFromCoverage(line: 4).explanation,
            "line 5 differs from the line the coverage was recorded for"
        )
        XCTAssertEqual(
            HistoryFlowCoverageBinding.UnknownReason.unverifiable.explanation,
            "GitX could not tell whether it changed after the coverage was written"
        )
        XCTAssertEqual(
            HistoryFlowCoverageBinding.UnknownReason.staleCoverage.explanation,
            "its coverage does not fit its text, as when it records a line past the end"
        )
        XCTAssertEqual(binding.unknownReason(forPath: "Sources/New.swift", fingerprint: "new"), .notInCoverage)
        XCTAssertEqual(binding.unknownReason(forPath: "sources/cart.swift", fingerprint: "cart-b"), .notInCoverage,
                       "Paths compare exactly")
    }

    /// A coverage path's names are its last component's, read with `/` alone separating and with `\` too, after
    /// empty and `.` components drop and `..` removes the one before it, as FlowDelta reads it. A changed file's
    /// name is what follows its path's last `/` or `\`.
    func testCoveragePathsAreLookedForByTheNamesFlowDeltaReadsThemWith() {
        let names = HistoryFlowCoverageBinding.fileNames(ofCoveragePath:)
        XCTAssertEqual(names("src/foo.swift"), ["foo.swift"])
        XCTAssertEqual(names("/ci/checkout/src/foo.swift"), ["foo.swift"])
        XCTAssertEqual(names("C:\\ci\\src\\foo.swift"), ["foo.swift"])
        XCTAssertEqual(names("src\\foo.swift"), ["foo.swift"])
        XCTAssertEqual(names("src/foo.swift/"), ["foo.swift"])
        XCTAssertEqual(names("src/foo.swift/."), ["foo.swift"])
        XCTAssertEqual(names("src/foo.swift/build/.."), ["foo.swift"])
        XCTAssertEqual(names("src/./sub/../foo.swift"), ["foo.swift"])
        XCTAssertEqual(names("a/b\\.."), ["..", "a"], "Read as Git reads it, `b\\..` is one component")
        XCTAssertEqual(names("../foo.swift"), ["foo.swift"])
        XCTAssertEqual(names(".."), [".."])
        XCTAssertEqual(names("/"), [])
        XCTAssertEqual(names(""), [])

        let name = HistoryFlowCoverageBinding.fileName(ofRepositoryPath:)
        XCTAssertEqual(name("src/foo.swift"), "foo.swift")
        XCTAssertEqual(name("foo.swift"), "foo.swift")
        XCTAssertEqual(name("src\\foo.swift"), "foo.swift")
        XCTAssertEqual(name("src/"), "")
    }

    func testAGoProfileNamesAFileByItsPackageImportPath() {
        XCTAssertEqual(
            HistoryFlowCoverageBinding.goCoveragePath(
                forRepositoryPath: "tools/lint/lint.go", packageImportPath: "example.com/tools/lint"
            ),
            "example.com/tools/lint/lint.go"
        )
        XCTAssertEqual(
            HistoryFlowCoverageBinding.goCoveragePath(forRepositoryPath: "cart.go", packageImportPath: "example.com/shop"),
            "example.com/shop/cart.go"
        )
    }

    /// The Go command names a file after the last `/` byte of its path, though Swift takes that `/` and a combining
    /// mark that starts the file's name for one Character.
    /// A Go record and a repository path name a file by what follows their last `/` byte, which a Character-based
    /// cut misses when a combining mark starts the name.
    func testGoFileNamesFollowTheLastSlashByte() {
        func bytes(_ name: Substring) -> [UInt8] {
            Array(name.utf8)
        }
        let name = Array("\u{301}a.go".utf8)
        XCTAssertEqual(bytes(HistoryFlowCoverageBinding.goFileName(ofPath: "example.com/lib/\u{301}a.go")), name)
        XCTAssertEqual(bytes(HistoryFlowCoverageBinding.goFileName(ofPath: "other/\u{301}a.go")), name)
        XCTAssertEqual(bytes(HistoryFlowCoverageBinding.goFileName(ofPath: "\u{301}a.go")), name)
        XCTAssertEqual(bytes(HistoryFlowCoverageBinding.goFileName(ofPath: "cmd/main.go")), Array("main.go".utf8))
        XCTAssertEqual(bytes(HistoryFlowCoverageBinding.goFileName(ofPath: "dir\\main.go")), Array("dir\\main.go".utf8))
    }

    func testAGoProfileNamesAFileStartingWithACombiningMarkAfterItsSlash() {
        let coveragePath = HistoryFlowCoverageBinding.goCoveragePath(
            forRepositoryPath: "lib/\u{301}a.go", packageImportPath: "example.com/lib"
        )
        XCTAssertEqual(Array(coveragePath.utf8), Array("example.com/lib/\u{301}a.go".utf8))
    }

    func testNotesNameTheFilesWithUnknownCoverageAndWhy() {
        XCTAssertEqual(
            HistoryFlowCoverageBinding.notes(fileName: "lcov.info", unknown: [], unmatchedCoveragePathCount: 4),
            [],
            "Nothing to explain while every changed file has known coverage"
        )
        XCTAssertEqual(
            HistoryFlowCoverageBinding.notes(
                fileName: "lcov.info",
                unknown: [("B.swift", .modifiedAfterCoverage), ("A.swift", .differsFromLoadedText)],
                unmatchedCoveragePathCount: 1
            ),
            [
                "Coverage from “lcov.info” is unknown for 2 changed files:",
                "A.swift: its text differs from the file the coverage was loaded for.",
                "B.swift: it was modified after the coverage was written.",
                "1 file in the coverage matches no file in this working tree.",
            ]
        )
        XCTAssertEqual(
            HistoryFlowCoverageBinding.notes(
                fileName: "cover.out",
                unknown: [("D.go", .notInCoverage), ("C.go", .unreadable("It is not UTF-8 text.")), ("E.go", .notInCoverage)],
                unmatchedCoveragePathCount: 3,
                maximumDetails: 2
            ),
            [
                "Coverage from “cover.out” is unknown for 3 changed files:",
                "C.go: it could not be read when the coverage was loaded: It is not UTF-8 text.",
                "D.go: the coverage does not include it.",
                "… and 1 more.",
                "3 files in the coverage match no file in this working tree.",
            ]
        )
        XCTAssertEqual(
            HistoryFlowCoverageBinding.notes(fileName: "x", unknown: [("A.swift", .notInCoverage)], unmatchedCoveragePathCount: 0),
            ["Coverage from “x” is unknown for 1 changed file:", "A.swift: the coverage does not include it."]
        )
    }

    func testCoverageFilesAndTheirEntriesAreBounded() {
        XCTAssertEqual(HistoryFlowCoveragePolicy.maximumBytes, 64 * 1024 * 1024)
        XCTAssertEqual(HistoryFlowCoveragePolicy.maximumEntries, 4_000_000)
    }

    /// Coverage that does not identify the whole source its tests ran says so once it applies to a changed file, after
    /// any unknown files, and also when every changed file has coverage.
    func testUnverifiedCoverageIsNoted() {
        let note = "Coverage from “cover.out” is unverified for 2 changed files: it does not identify the whole "
            + "source its tests ran, so GitX assumes files not modified since it was written are that source."
        XCTAssertEqual(
            HistoryFlowCoverageBinding.notes(
                fileName: "cover.out", unknown: [], unmatchedCoveragePathCount: 3, unverifiedFileCount: 2
            ),
            [note],
            "Unmatched coverage files are counted only beside unknown ones"
        )
        let notes = HistoryFlowCoverageBinding.notes(
            fileName: "cover.out",
            unknown: [("New.go", .notInCoverage)],
            unmatchedCoveragePathCount: 0,
            unverifiedFileCount: 1
        )
        XCTAssertEqual(notes.first, "Coverage from “cover.out” is unknown for 1 changed file:")
        XCTAssertEqual(notes.last?.hasPrefix("Coverage from “cover.out” is unverified for 1 changed file:"), true)
        XCTAssertEqual(
            HistoryFlowCoverageBinding.notes(fileName: "lcov.info", unknown: [], unmatchedCoveragePathCount: 0),
            []
        )
    }
}
