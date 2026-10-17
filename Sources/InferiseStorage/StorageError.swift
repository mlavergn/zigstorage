import CInferiseStorage
import Foundation

/// Every failure the storage API can surface, as a closed, typed set.
///
/// Backends translate their native failures into these at their own boundary, so
/// callers never see a backend-specific error type. `Equatable`, so a test can
/// assert an exact case rather than merely that something threw.
public enum StorageError: Error, Sendable, Equatable {
    /// Read, attributes, or delete of an asset that does not exist.
    case notFound
    /// A native path-already-exists failure. No operation raises it deliberately:
    /// a session always replaces, so this only surfaces when the filesystem itself
    /// reports the collision.
    case alreadyExists
    /// A malformed address, or a scheme no backend owns.
    case invalidURL
    /// Access denied.
    case permission
    /// A recursive-free removal of a directory that still has contents.
    case directoryNotEmpty
    /// A directory operation on a non-directory, or a body read on a directory.
    case notADirectory
    /// The backend does not implement the requested operation.
    case unsupported
    /// A retryable failure — timeout, throttling, interruption.
    case transient
    /// A failure that will not succeed on retry.
    case permanent
    /// The operation was cancelled before it completed.
    case cancelled
    /// Allocation failed.
    case outOfMemory
    /// The library was not initialised, or a required argument was missing.
    case invalidState
    /// The contents could not be flushed to the storage medium. Whether the asset
    /// changed depends on what was in flight: committing a session leaves the
    /// previous contents in place and a retry is safe, while making in-place
    /// mutations durable means they have already landed and are visible to readers.
    ///
    /// Deliberately off the `transient` / `permanent` retry axis — retrying an
    /// `append` that already landed would append twice.
    case notDurable

    /// A node in the operation has a session open, and the operation cannot wait for
    /// it. Only `move` reports this: every other overlapping call queues behind the
    /// session ahead of it, but a session commits by renaming its staged file onto
    /// the very path being moved, so waiting would commit onto an address the caller
    /// no longer means.
    case busy

    /// Rebuilds the typed case from the code the C boundary reports.
    ///
    /// Exists so the wrapper reconstructs its own typed error rather than inspecting
    /// strings: the C boundary is the one place the error set degrades to integers, and
    /// this is where it comes back. A code this wrapper does not recognise — one added
    /// to the core but not yet mirrored here — maps to `.invalidState`, so an unknown
    /// failure is never silently read as success.
    ///
    /// - Parameter code: The code the C boundary reported.
    /// - Returns: The matching typed error.
    static func from(_ code: inferise_storage_error) -> Self {
        switch code {
        case INFERISE_STORAGE_NOT_FOUND: .notFound
        case INFERISE_STORAGE_ALREADY_EXISTS: .alreadyExists
        case INFERISE_STORAGE_INVALID_URL: .invalidURL
        case INFERISE_STORAGE_PERMISSION: .permission
        case INFERISE_STORAGE_DIRECTORY_NOT_EMPTY: .directoryNotEmpty
        case INFERISE_STORAGE_NOT_A_DIRECTORY: .notADirectory
        case INFERISE_STORAGE_UNSUPPORTED: .unsupported
        case INFERISE_STORAGE_TRANSIENT: .transient
        case INFERISE_STORAGE_PERMANENT: .permanent
        case INFERISE_STORAGE_CANCELLED: .cancelled
        case INFERISE_STORAGE_OUT_OF_MEMORY: .outOfMemory
        case INFERISE_STORAGE_NOT_DURABLE: .notDurable
        case INFERISE_STORAGE_BUSY: .busy
        default: .invalidState
        }
    }
}
