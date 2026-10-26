import Foundation
import os

/// Diagnostics for the best-effort failures this layer otherwise swallows.
private let jsonLog: Logger = Logger(subsystem: "com.marclavergne.storage", category: "StorageJSONFormat")

/// The `.json` implementation of `StorageFormat`: `Codable` persistence over a node.
///
/// **A translator, not an implementation.** Every document rule lives in the Zig
/// core and is reached through the C surface: sorted-key output, the best-effort
/// treatment of a missing or corrupt document, and `set_key`'s refusal to write a
/// document it could not read. What stays here is the one thing that cannot move
/// — `Codable` to and from `Data`, which is Foundation's.
///
/// It never throws: a missing or corrupt asset, an absent key, or a decode failure
/// resolves to `nil` or `false` with a diagnostic, so callers can write
/// `loadKey(...) ?? .default`.
///
/// Output is byte-stable and diffable. The core normalises whatever it is handed,
/// so a document written from here is byte-identical to one written from Zig,
/// whichever encoder produced it.
public enum StorageJSONFormat {
    /// Decodes a `T` from the node's whole body, or nil when absent or undecodable.
    ///
    /// For the store that owns a whole file. `loadKey` is for the one that shares.
    /// - Parameters:
    ///   - type: The type to decode into.
    ///   - from: The asset to decode.
    ///   - service: The service whose configuration the call carries, or nil for the defaults.
    /// - Returns: The decoded value, or nil when absent or undecodable.
    public static func load<T: Decodable>(_ type: T.Type, from node: StorageNode, using service: (any StorageServiceProtocol)? = nil) async -> T? {
        do {
            // Absent, unreadable, and malformed all arrive as no data: the core
            // draws that line so both layers cannot draw it differently.
            guard let data: Data = try await StorageOperationService.jsonLoad(node, options: service?.options ?? .none) else { return nil }
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            jsonLog.debug("load \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Encodes `value` as the node's whole body.
    ///
    /// Replaces the document outright, so any key it previously held is gone —
    /// `updateKey` is what preserves siblings. Reports whether the write landed rather
    /// than throwing, matching the rest of this layer, so a caller branches on a bool.
    ///
    /// The write is staged and committed rather than applied in place, so a reader
    /// sees the previous document or the new one and never a partial. A half-written
    /// configuration file is exactly the failure this layer exists to prevent.
    /// - Parameters:
    ///   - value: The value to encode.
    ///   - to: The asset to write.
    ///   - service: The service whose configuration the call carries, or nil for the defaults.
    /// - Returns: Whether the write landed.
    @discardableResult
    public static func save<T: Encodable>(_ value: T, to node: StorageNode, using service: (any StorageServiceProtocol)? = nil) async -> Bool {
        do {
            // Plain encoder: the core re-serialises what it is given, so formatting
            // is decided in exactly one place rather than agreed in two.
            let data: Data = try JSONEncoder().encode(value)
            return try await StorageOperationService.jsonSave(node, data: data, options: service?.options ?? .none)
        } catch {
            jsonLog.debug("save \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Decodes the value stored under top-level `key`, or nil when it is absent.
    ///
    /// Lets several stores share one file, each reading only the key it owns and
    /// never parsing the siblings.
    /// - Parameters:
    ///   - type: The type to decode into.
    ///   - forKey: The top-level key to read.
    ///   - from: The asset to read the key from.
    ///   - service: The service whose configuration the call carries, or nil for the defaults.
    /// - Returns: The decoded value, or nil when the asset or key is absent.
    public static func loadKey<T: Decodable>(_ type: T.Type, forKey key: String, from node: StorageNode, using service: (any StorageServiceProtocol)? = nil) async -> T? {
        do {
            guard let data: Data = try await StorageOperationService.jsonGetKey(node, key: key, options: service?.options ?? .none) else { return nil }
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            jsonLog.debug("loadKey \(key, privacy: .public) in \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Sets top-level `key`, preserving every sibling key, and writes the object back.
    ///
    /// Lets several stores share one file, each owning one top-level key.
    /// Last-write-wins: atomicity and durability both belong to the backend, not to
    /// this layer. As with `save`, the write is staged and committed atomically.
    ///
    /// An asset that could not be *read* refuses the write rather than resetting,
    /// because the whole document is rewritten — treating an unreadable file as an
    /// empty one would drop every sibling key on a failure that says nothing about
    /// their contents. The core draws that line.
    /// - Parameters:
    ///   - value: The value to encode.
    ///   - forKey: The top-level key to set.
    ///   - in: The asset to update.
    ///   - service: The service whose configuration the call carries, or nil for the defaults.
    /// - Returns: Whether the write landed.
    @discardableResult
    public static func updateKey<T: Encodable>(_ value: T, forKey key: String, in node: StorageNode, using service: (any StorageServiceProtocol)? = nil) async -> Bool {
        do {
            let data: Data = try JSONEncoder().encode(value)
            return try await StorageOperationService.jsonSetKey(node, key: key, data: data, options: service?.options ?? .none)
        } catch {
            jsonLog.debug("updateKey \(key, privacy: .public) in \(node.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
