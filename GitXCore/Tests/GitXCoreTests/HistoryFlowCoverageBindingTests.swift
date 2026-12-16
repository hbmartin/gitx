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
            HistoryFlowCoverageBinding.UnknownReason.unverifiable.explanation,
            "GitX could not tell whether it changed after the coverage was written"
        )
        XCTAssertEqual(binding.unknownReason(forPath: "Sources/New.swift", fingerprint: "new"), .notInCoverage)
        XCTAssertEqual(binding.unknownReason(forPath: "sources/cart.swift", fingerprint: "cart-b"), .notInCoverage,
                       "Paths compare exactly")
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
}
