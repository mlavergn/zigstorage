import Foundation

/// The URL schemes the storage layer routes on — one per backend, and the single
/// source of truth for scheme strings.
public enum StorageScheme: String, Sendable, CaseIterable {
    /// Local filesystem — `file:///path`.
    case file
    /// In-memory store — `memory:///path`.
    case memory
    /// Local application container — `container:///…`.
    case container
    /// Read-only bundled resource — `bundle:///Reference.json`.
    case bundle
    /// Remote resource over HTTP — `http://example.com/report.bin`.
    case http
    /// Remote resource over HTTPS — `https://example.com/report.bin`.
    ///
    /// Distinct from `http` rather than a flag on it, because the scheme is what
    /// the core rebuilds a canonical address from: folding the two would spell
    /// every `https://` address as `http://`. Both reach the same backend.
    case https
}
