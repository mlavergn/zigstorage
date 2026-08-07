import Foundation
import os

/// Diagnostics for the best-effort failures this layer otherwise swallows.
private let jsonLog: Logger = Logger(subsystem: "com.inferise.storage", category: "StorageJSONFormat")

/// The `.json` implementation of `StorageFormat`: `Codable` persistence over a node.
///
/// Layered on the byte API, so the same persistence works over every backend
/// rather than only disk. It never throws: a missing or corrupt asset, an absent
/// key, or a decode failure resolves to `nil` or `false` with a diagnostic, so
/// callers can write `loadKey(...) ?? .default`.
///
/// Output is byte-stable and diffable — the Zig core sorts keys and indents, so
/// re-saving unchanged values reproduces identical bytes.
public enum StorageJSONFormat {
    /// An encoder configured for byte-stable, human-diffable output.
    ///
    /// Sorted keys and indentation, matching what the Zig core writes — so a value
    /// saved through either face produces the same bytes and re-saving an
    /// unchanged value churns no diff.
    private static var encoder: JSONEncoder {
        let encoder: JSONEncoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    /// Decode a `T` from the node's whole body, or nil when absent or undecodable.
    /// - Parameters:
    ///   - type: The type to decode into.
    ///   - from: The asset to decode.
    /// - Returns: The decoded value, or nil when absent or undecodable.
    public static func load<T: Decodable>(_ type: T.Type, from node: StorageNode) async -> T? {
        do {
            let data: Data = try await node.read()
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            jsonLog.debug("load \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Encode `value` as the node's whole body. Returns whether the write landed.
    ///
    /// The write is staged and committed rather than applied in place, so a reader
    /// sees the previous document or the new one and never a partial. A half-written
    /// configuration file is exactly the failure this layer exists to prevent.
    /// - Parameters:
    ///   - value: The value to encode.
    ///   - to: The asset to write.
    /// - Returns: Whether the write landed.
    @discardableResult
    public static func save<T: Encodable>(_ value: T, to node: StorageNode) async -> Bool {
        do {
            let data: Data = try Self.encoder.encode(value)
            try await node.replace(data: data)
            return true
        } catch {
            jsonLog.debug("save \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Decode the value stored under top-level `key`, or nil when it is absent.
    /// - Parameters:
    ///   - type: The type to decode into.
    ///   - forKey: The top-level key to read.
    ///   - from: The asset to read the key from.
    /// - Returns: The decoded value, or nil when the asset or key is absent.
    public static func loadKey<T: Decodable>(_ type: T.Type, forKey key: String, from node: StorageNode) async -> T? {
        let object: [String: Any] = await Self.readObject(from: node)
        guard let slice = object[key] else { return nil }
        do {
            let sliceData: Data = try JSONSerialization.data(withJSONObject: slice, options: [.fragmentsAllowed])
            return try JSONDecoder().decode(T.self, from: sliceData)
        } catch {
            jsonLog.debug("loadKey \(key, privacy: .public) in \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Set top-level `key`, preserving every sibling key, and write the object back.
    ///
    /// Lets several stores share one file, each owning one top-level key.
    /// Last-write-wins: atomicity and durability both belong to the backend, not to
    /// this layer. As with `save`, the write is staged and committed atomically.
    /// - Parameters:
    ///   - value: The value to encode.
    ///   - forKey: The top-level key to set.
    ///   - in: The asset to update.
    /// - Returns: Whether the write landed.
    @discardableResult
    public static func updateKey<T: Encodable>(_ value: T, forKey key: String, in node: StorageNode) async -> Bool {
        var object: [String: Any] = await Self.readObject(from: node)
        let data: Data
        do {
            let valueData: Data = try Self.encoder.encode(value)
            object[key] = try JSONSerialization.jsonObject(with: valueData, options: [.fragmentsAllowed])
            data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        } catch {
            jsonLog.debug("updateKey encode \(key, privacy: .public) in \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }

        do {
            try await node.replace(data: data)
            return true
        } catch {
            jsonLog.debug("updateKey write \(key, privacy: .public) in \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Read the node's body as a JSON object, or an empty one when it is absent,
    /// unreadable, or not an object.
    ///
    /// `[String: Any]` is the one schema-free boundary in the package, and it is
    /// the only way to carry sibling keys another store owns through a rewrite.
    /// It is cast out immediately and never stored.
    /// - Parameter from: The asset to read.
    /// - Returns: The parsed object, or an empty one when absent or unreadable.
    private static func readObject(from node: StorageNode) async -> [String: Any] {
        let data: Data
        do {
            data = try await node.read()
        } catch {
            // Absence is the normal empty-store case, not a failure worth surfacing.
            return [:]
        }
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return object
        } catch {
            jsonLog.debug("readObject \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return [:]
        }
    }
}
