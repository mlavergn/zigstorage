import CInferiseStorage
import Foundation

/// Copies text the core lends out into Swift strings.
///
/// Every address and listing entry crosses the boundary as a pointer and a length,
/// borrowed from the core and not NUL-terminated, so the one decoding rule lives
/// here rather than at each place that reads one.
enum StorageTextService {
    /// Copies borrowed UTF-8 bytes into a string.
    /// - Parameters:
    ///   - bytes: The borrowed bytes.
    ///   - length: How many bytes there are.
    /// - Returns: The text, or an empty string when the bytes are not UTF-8.
    static func copy(_ bytes: UnsafePointer<UInt8>, length: Int) -> String {
        String(bytes: UnsafeBufferPointer(start: bytes, count: length), encoding: .utf8) ?? ""
    }

    /// Copies a string out of one of a node's address accessors.
    ///
    /// Every address accessor returns a pointer into the node, valid until the node is
    /// freed; this copies at each call rather than caching, because a cache is exactly
    /// the Swift-side state `StorageNode` is meant not to hold.
    /// - Parameters:
    ///   - accessor: The C entry point to read from.
    ///   - handle: The node to read.
    /// - Returns: The text, or an empty string when the core returned nothing.
    static func text(_ accessor: (OpaquePointer?, UnsafeMutablePointer<Int>?) -> UnsafePointer<UInt8>?, _ handle: OpaquePointer) -> String {
        var length: Int = 0
        guard let bytes = accessor(handle, &length) else { return "" }
        return Self.copy(bytes, length: length)
    }
}
