import Foundation
import GitXCore
import XCTest

final class GitPathTests: XCTestCase {
    func testEqualLengthPathsHashBytesBeyondALongCommonPrefix() {
        let prefix = "services/payments/src/main/java/com/example/payments/gateway/internal/generated/model/"
        XCTAssertGreaterThan(prefix.utf8.count, 80)
        let names = (1000 ..< 1256).map { "\(prefix)Record\($0).java" }
        let keys = names.map { GitPath(bytes: Data("root/\($0)".utf8).dropFirst(5)) }
        let flowKeys = names.map { HistoryFlowGoModules.ExactPath($0) }

        // Allow ordinary collisions, but catch a whole directory hashing to one value.
        XCTAssertGreaterThan(Set(keys.map(\.hashValue)).count, names.count / 2)
        XCTAssertGreaterThan(Set(flowKeys.map(\.hashValue)).count, names.count / 2)
    }

    func testByteKeysSurviveStringEquivalenceAndNonzeroSliceOffsets() {
        let composed = GitPath("caf\u{E9}")
        let decomposed = GitPath("cafe\u{301}")
        let slice = GitPath(bytes: Data("prefix/caf\u{E9}".utf8).dropFirst(7))
        XCTAssertEqual(composed.string, decomposed.string)
        XCTAssertEqual(Set([composed, decomposed, slice]).count, 2)
        var values = [composed: 1]
        values[decomposed] = 2
        XCTAssertEqual(values[slice], 1)
        XCTAssertEqual(values[decomposed], 2)
        XCTAssertEqual([composed, decomposed].sorted(), [decomposed, composed])
    }

    func testOnlyExactSpellingsBecomeArguments() {
        for name in ["\u{FEFF}", "\u{FEFF}File.swift", "\u{FFFD}", "f\\xFF", "a[1]\n.swift"] {
            XCTAssertEqual(GitPath(name).argument.map { Data($0.utf8) }, Data(name.utf8))
        }
        let invalid = GitPath(bytes: Data([0x66, 0xFF]))
        XCTAssertNil(invalid.string)
        XCTAssertNil(invalid.argument)
        XCTAssertNotEqual(invalid, GitPath("f\\xFF"))
        XCTAssertNil(GitPath("").argument)
        XCTAssertNil(GitPath("a\0b").argument)
    }

    func testComponentsSplitOnEachSlashByte() {
        XCTAssertEqual(GitPath("folder/\u{301}file").components, [GitPath("folder"), GitPath("\u{301}file")])
        XCTAssertEqual(GitPath("/a//").components, [GitPath(""), GitPath("a"), GitPath(""), GitPath("")])
        XCTAssertEqual(GitPath(bytes: Data([0xFF, 0x2F, 0x61])).components, [GitPath(bytes: Data([0xFF])), GitPath("a")])
    }
}
