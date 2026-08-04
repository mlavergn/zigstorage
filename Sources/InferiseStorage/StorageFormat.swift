import Foundation

/// The serialization formats a node's bytes can carry.
///
/// A taxonomy of identifiers only; the persistence for a format lives in its own
/// type. Only `.json` is implemented, and unimplemented cases are deliberately
/// absent rather than declared as promises the package does not keep.
public enum StorageFormat: String, Sendable, CaseIterable {
    /// JSON — implemented by `StorageJSONFormat`.
    case json
}
