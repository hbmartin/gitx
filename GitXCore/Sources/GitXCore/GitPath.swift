import Foundation

/// A name from Git. Keep the bytes even when no Swift string can name the entry.
/// Equality and hashing use those bytes, including any leading BOM.
public struct GitPath: Hashable, Comparable, Sendable {
    public let bytes: Data

    public init(bytes: Data) {
        self.bytes = bytes
    }

    public init(_ path: String) {
        bytes = Data(path.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        // Older Foundation versions hash only the length and first 80 bytes of Data.
        // Paths in a deep directory can differ only in the final filename bytes.
        hasher.combine(bytes.count)
        bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
    }

    /// Foundation's encoding initializer can consume a leading BOM. Reject
    /// replacement characters introduced by decoding malformed input.
    public var string: String? {
        let text = String(decoding: bytes, as: UTF8.self)
        return text.utf8.elementsEqual(bytes) ? text : nil
    }

    /// Argument transport requires a nonempty, NUL-free spelling. The caller
    /// still chooses the Git operation and its literal-path policy.
    public var argument: String? {
        guard !bytes.isEmpty, !bytes.contains(0) else { return nil }
        return string
    }

    /// A combining mark after a slash can make it part of a Swift Character.
    /// Preserve empty components for callers validating a relative path.
    public var components: [GitPath] {
        bytes.split(separator: 0x2F, omittingEmptySubsequences: false).map(GitPath.init(bytes:))
    }
}
