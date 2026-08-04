const std = @import("std");
const mod = @import("module.zig");

/// The package version, originating in `build.zig.zon` and threaded through
/// `build.zig` as a compile-time option.
///
/// A namespace, not a value type: nothing here needs an instance, and keeping it
/// a struct means the C-FFI and the Swift wrapper read the same declaration
/// rather than each restating a literal.
pub const Version = struct {
    const Self = @This();

    /// The semantic version, e.g. `1.0.3`.
    pub const string: []const u8 = mod.build_options.version;

    /// The version as a C string, for the FFI accessor.
    pub const c_string: [:0]const u8 = mod.build_options.version ++ "";
};

// -----------------------------------------------------------------------------
// Unit Tests

test "version is a non-empty semantic version" {
    try std.testing.expect(mod.Version.string.len > 0);
    var parts = std.mem.splitScalar(u8, mod.Version.string, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        _ = try std.fmt.parseInt(u32, part, 10);
        count += 1;
    }
    try std.testing.expectEqual(3, count);
}

test "c string matches the slice" {
    try std.testing.expectEqualStrings(mod.Version.string, mod.Version.c_string);
}
