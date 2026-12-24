import Foundation
import GitXCore
import XCTest

final class GitBlobReaderTests: XCTestCase {
    private let commit = String(repeating: "1", count: 40)

    func testOnlyExactObjectNamesAreAdmitted() throws {
        for name in ["", ".", "dir/..", "dir//file", "./relative", "/absolute", "name\0suffix"] {
            XCTAssertNil(GitBlobReader(source: .commit(commit), path: GitPath(name)), name)
        }
        XCTAssertNil(GitBlobReader(source: .index, path: GitPath(bytes: Data([0xFF]))))
        XCTAssertNil(GitBlobReader(source: .commit("HEAD"), path: GitPath("file")))
        XCTAssertNil(GitBlobReader(objectID: "--batch"))
        let id = String(repeating: "f", count: 64)
        let resolved = try XCTUnwrap(GitBlobReader(objectID: id))
        XCTAssertEqual(resolved.arguments(for: .contents).last, id)
        let index = try XCTUnwrap(GitBlobReader(source: .index, path: GitPath(":3:file")))
        XCTAssertEqual(index.arguments(for: .contents).last, ":0::3:file")
    }

    func testRevisionReadsAllowHeadAndAbbreviatedIDsWithoutAcceptingExpressions() throws {
        let path = GitPath("New..swift")
        for revision in ["HEAD", "abcdef12", commit] {
            let reader = try XCTUnwrap(GitBlobReader(source: .revision(revision), path: path))
            XCTAssertEqual(reader.arguments(for: .contents), ["-c", "core.precomposeUnicode=false", "cat-file", "blob", "\(revision):New..swift"])
        }
        for revision in ["", "abc", "HEAD^", "main", "--batch", "HEAD:path", "abcd..def0"] {
            XCTAssertNil(GitBlobReader(source: .revision(revision), path: path))
        }
    }

    func testReadPassesExactNamesAndBoundsToTheRunner() async throws {
        for name in ["New..swift", "a[1]", "\u{FEFF}file", "caf\u{E9}", "cafe\u{301}"] {
            let reader = try XCTUnwrap(GitBlobReader(source: .commit(commit), path: GitPath(name)))
            let payload = Data([0, 0xFF, 10])
            var steps: [GitBlobReader.Part] = []
            let bytes = try await reader.read(maximumBytes: payload.count) { part, arguments, limit in
                steps.append(part)
                XCTAssertEqual(arguments.dropLast(), ["-c", "core.precomposeUnicode=false", "cat-file", part == .size ? "-s" : "blob"])
                XCTAssertEqual(try Data(XCTUnwrap(arguments.last).utf8), Data("\(self.commit):\(name)".utf8))
                XCTAssertEqual(limit, part == .size ? 4096 : payload.count)
                return part == .size ? Data("3\n".utf8) : payload
            }
            XCTAssertEqual(steps, [.size, .contents])
            XCTAssertEqual(bytes, payload)
        }
    }

    func testCancellationAfterSizeDoesNotStartAContentRead() async throws {
        let reader = try XCTUnwrap(GitBlobReader(source: .commit(commit), path: GitPath("file")))
        let operation = Task {
            try await reader.read(maximumBytes: 1) { part, _, _ in
                XCTAssertEqual(part, .size)
                withUnsafeCurrentTask { $0?.cancel() }
                return Data("1".utf8)
            }
        }
        do {
            _ = try await operation.value
            XCTFail("A cancelled read returned data")
        } catch is CancellationError {}
    }

    func testSizeErrorsAndBothLimits() async throws {
        XCTAssertThrowsError(try GitBlobReader.size(from: Data([0xFF]))) {
            XCTAssertEqual($0 as? GitBlobReader.ReadError, .invalidSizeEncoding)
        }
        XCTAssertThrowsError(try GitBlobReader.size(from: Data("-1\n".utf8))) {
            XCTAssertEqual($0 as? GitBlobReader.ReadError, .invalidSize("-1"))
        }
        let reader = try XCTUnwrap(GitBlobReader(source: .index, path: GitPath("file")))
        for declared in [0, 2] {
            var steps: [GitBlobReader.Part] = []
            do {
                _ = try await reader.read(maximumBytes: 1) { part, _, _ in
                    steps.append(part)
                    return part == .size ? Data("\(declared)".utf8) : Data([0, 1])
                }
                XCTFail("Accepted an oversized blob")
            } catch {
                XCTAssertEqual(error as? GitBlobReader.ReadError, .exceedsLimit(actual: 2))
            }
            XCTAssertEqual(steps, declared == 0 ? [.size, .contents] : [.size])
        }
    }
}
