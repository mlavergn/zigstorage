const std = @import("std");

/// The storage library this platform serves.
pub const zigstorage = @import("../module.zig");

pub const Platform = @import("platform.zig").Platform;

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
}
