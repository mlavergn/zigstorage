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
    /// `create(replace: false)` against an asset that already exists.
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

    /// Rebuild the typed case from the code the C boundary reports.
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
        default: .invalidState
        }
    }
}
