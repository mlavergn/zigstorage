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

    /// A native path-already-exists failure. No operation raises it deliberately:
    /// a session always replaces, so this only surfaces when the filesystem itself
    /// reports the collision — a directory in the way of a parent chain, say.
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

    /// The operation's effect on the asset is unknown.
    ///
    /// Two situations reach this, and they share the property that matters: the
    /// library cannot tell whether the bytes landed. On disk it is a flush that
    /// failed — the contents never reached the storage medium. Over `http://` it is
    /// a deadline that expired mid-request, where the server may have applied the
    /// body before the connection was cut and there is no way from here to find out.
    ///
    /// Whether the asset changed depends on which operation returned this.
    /// Committing a session leaves the destination untouched, so a retry is safe.
    /// An in-place mutation may already have landed and be visible to readers, so
    /// only its durability is unknown — retrying the `append` behind it would
    /// append twice.
    ///
    /// Deliberately off the `Transient` / `Permanent` axis: it is not a retry
    /// hint, and treating it as one is how a caller corrupts an asset that was
    /// merely at risk.
    NotDurable,
};

// -----------------------------------------------------------------------------
// Unit Tests

test "storage error set is closed and distinct" {
    const mod = @import("module.zig");
    const fields = @typeInfo(mod.StorageError).error_set.?;
    try std.testing.expectEqual(12, fields.len);
}

test "storage errors are comparable" {
    const mod = @import("module.zig");
    const failure: mod.StorageError!void = mod.StorageError.NotFound;
    try std.testing.expectError(mod.StorageError.NotFound, failure);
}
