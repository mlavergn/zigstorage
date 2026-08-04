import Foundation

/// The URL schemes the storage layer routes on — one per backend, and the single
/// source of truth for scheme strings.
public enum StorageScheme: String, Sendable, CaseIterable {
    /// Local filesystem — `file:///path`.
    case file
    /// In-memory store — `memory:///path`.
    case memory
    /// Local application container — `container:///Application Support/…`.
    case container
    /// Read-only bundled resource — `bundle:///Reference.json`.
    case bundle
}
