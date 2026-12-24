import Foundation

/// One blob, addressed without revision-range parsing. Callers own their
/// repository context, subprocess lifetime and presentation of the bytes.
public struct GitBlobReader: Sendable {
    public enum Source: Sendable {
        case commit(String)
        /// Compatibility for callers that have HEAD or a possibly abbreviated commit hash.
        case revision(String)
        case index
    }

    public enum Part: Sendable {
        case size
        case contents
    }

    public enum ReadError: Error, Equatable {
        case invalidSizeEncoding
        case invalidSize(String)
        case exceedsLimit(actual: Int)
    }

    public static let exactPathOptions = ["-c", "core.precomposeUnicode=false"]
    private let options: [String]
    private let object: String

    public init?(source: Source, path: GitPath) {
        guard let name = path.argument,
              path.components.allSatisfy({ !$0.bytes.isEmpty && $0 != GitPath(".") && $0 != GitPath("..") })
        else { return nil }
        options = Self.exactPathOptions
        switch source {
        case let .commit(id):
            guard ReflogParser.isObjectID(id) else { return nil }
            object = "\(id):\(name)"
        case let .revision(revision):
            guard revision == "HEAD" || ((4 ... 64).contains(revision.utf8.count) && revision.allSatisfy(\.isHexDigit)) else { return nil }
            object = "\(revision):\(name)"
        case .index:
            // Use explicit stage zero even for a filename such as 3:file.
            object = ":0:\(name)"
        }
    }

    /// Callers that verified the tree entry can stream by object identifier.
    public init?(objectID: String) {
        guard ReflogParser.isObjectID(objectID) else { return nil }
        options = []
        object = objectID
    }

    public func arguments(for part: Part) -> [String] {
        // Unlike show, cat-file never parses <commit>:New..swift as a range.
        options + ["cat-file", part == .size ? "-s" : "blob", object]
    }

    public static func size(from data: Data) throws -> Int {
        guard let text = String(data: data, encoding: .utf8) else { throw ReadError.invalidSizeEncoding }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(trimmed), count >= 0 else { throw ReadError.invalidSize(trimmed) }
        return count
    }

    /// The runner must enforce the limit while draining stdout. A size
    /// preflight alone cannot bound a subsequent read of a mutable index.
    public func read(
        maximumBytes: Int,
        run: (Part, [String], Int) async throws -> Data
    ) async throws -> Data {
        let metadata = try await run(.size, arguments(for: .size), 4096)
        let count = try Self.size(from: metadata)
        guard count <= maximumBytes else { throw ReadError.exceedsLimit(actual: count) }
        try Task.checkCancellation()
        let data = try await run(.contents, arguments(for: .contents), maximumBytes)
        guard data.count <= maximumBytes else { throw ReadError.exceedsLimit(actual: data.count) }
        return data
    }
}
