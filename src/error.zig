const std = @import("std");

/// Every failure the storage API can surface, as a closed set.
///
/// Backends translate their native failures — `errno`, Windows status codes,
/// CoreFoundation misses — into these at their own boundary, so callers never see
/// a backend-specific error. The Swift package's equivalent cases carry payloads
/// (`reason`, `code`); here those are diagnostic only and go to the scoped logger,
/// because the consumer switches on the case and never reads the payload.
pub const StorageError = error{
    /// Read / attributes / delete of an asset that does not exist.
    NotFound,

    /// `create` with `replace = false` against an asset that already exists.
    AlreadyExists,

    /// A malformed address, or a scheme no backend owns.
    InvalidUrl,

    /// Access denied (`EACCES` / `EPERM`).
    Permission,

    /// A recursive-free directory removal against a non-empty directory.
    DirectoryNotEmpty,

    /// A directory operation on a non-directory, or a body read on a directory.
    NotADirectory,

    /// The backend does not implement the requested operation — every mutation on
    /// `bundle://`, and every `bundle://` operation off Darwin.
    Unsupported,

    /// A retryable failure — timeout, throttling, `EAGAIN`, `EINTR`.
    Transient,

    /// A failure that will not succeed on retry.
    Permanent,

    /// The operation was cancelled before it completed.
    Cancelled,

    /// Allocation failed.
    OutOfMemory,
};

// -----------------------------------------------------------------------------
// Unit Tests

test "storage error set is closed and distinct" {
    const mod = @import("module.zig");
    const fields = @typeInfo(mod.StorageError).error_set.?;
    try std.testing.expectEqual(11, fields.len);
}

test "storage errors are comparable" {
    const mod = @import("module.zig");
    const failure: mod.StorageError!void = mod.StorageError.NotFound;
    try std.testing.expectError(mod.StorageError.NotFound, failure);
}
