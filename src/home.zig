const std = @import("std");
const mod = @import("module.zig");

/// The user's home directory, as the environment names it.
///
/// `USERPROFILE` on Windows, `HOME` everywhere else. Windows never sets `HOME`:
/// only a ported shell (Git Bash, MSYS2, Cygwin) or the user does, and MSYS2's is
/// `C:\msys64\home\<user>`, so reading it would give a program one home when
/// started from that shell and another from Explorer. An empty value counts as absent.
///
/// Public so that every consumer resolves a home by the one rule `file://~` does:
/// a consumer that reads `HOME` alone finds nothing in a stock Windows shell.
pub const Home = struct {
    const Self = @This();

    /// Reads the home directory from the process environment.
    ///
    /// - `allocator`: Allocates the result and a transient copy of the environment.
    /// - `environ`: The process environment.
    /// - Returns: The home directory, owned by the caller, or null when the
    ///   environment names none.
    pub fn alloc(allocator: std.mem.Allocator, environ: std.process.Environ) std.process.Environ.CreateMapError!?[]u8 {
        var environ_map = try environ.createMap(allocator);
        defer environ_map.deinit();
        const home = Self.fromMap(&environ_map) orelse return null;
        return try allocator.dupe(u8, home);
    }

    /// Reads the home directory from an environment map.
    ///
    /// - `environ_map`: The environment to read.
    /// - Returns: The home directory, borrowed from `environ_map`, or null when it
    ///   names none.
    pub fn fromMap(environ_map: *const std.process.Environ.Map) ?[]const u8 {
        return Self.lookup(environ_map, mod.Platform.is_windows);
    }

    /// Applies the rule with the platform as a parameter, so both branches are
    /// tested on any host.
    ///
    /// - `environ_map`: The environment to read.
    /// - `windows`: Whether the home is `USERPROFILE` rather than `HOME`.
    /// - Returns: The home directory, borrowed from `environ_map`, or null.
    fn lookup(environ_map: *const std.process.Environ.Map, windows: bool) ?[]const u8 {
        const variable = if (windows) "USERPROFILE" else "HOME";
        return Self.nonEmpty(environ_map.get(variable));
    }

    /// Treats an empty value as an absent one.
    ///
    /// - `value`: The value read, if any.
    /// - Returns: `value`, or null when it is missing or empty.
    fn nonEmpty(value: ?[]const u8) ?[]const u8 {
        const present = value orelse return null;
        return if (present.len == 0) null else present;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "home is USERPROFILE on Windows and HOME elsewhere" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try environ_map.put("USERPROFILE", "C:\\Users\\someone");

    try std.testing.expectEqualStrings("C:\\Users\\someone", Home.lookup(&environ_map, true).?);
    try std.testing.expectEqual(@as(?[]const u8, null), Home.lookup(&environ_map, false));

    // A HOME a ported shell sets on Windows is never the home there.
    try environ_map.put("HOME", "C:\\msys64\\home\\someone");
    try std.testing.expectEqualStrings("C:\\Users\\someone", Home.lookup(&environ_map, true).?);
    try std.testing.expectEqualStrings("C:\\msys64\\home\\someone", Home.lookup(&environ_map, false).?);
}

test "home treats an empty value as absent" {
    const allocator = std.testing.allocator;

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try environ_map.put("HOME", "");
    try std.testing.expectEqual(@as(?[]const u8, null), Home.lookup(&environ_map, false));

    try environ_map.put("USERPROFILE", "C:\\Users\\someone");
    try std.testing.expectEqualStrings("C:\\Users\\someone", Home.lookup(&environ_map, true).?);

    try environ_map.put("USERPROFILE", "");
    try std.testing.expectEqual(@as(?[]const u8, null), Home.lookup(&environ_map, true));
}

test "home reads the process environment" {
    // Windows has no environment block to stand in for; see `fakeEnviron`.
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;

    const environ: std.process.Environ = .{ .block = .{ .slice = &.{"HOME=/home/tester"} } };
    const home = (try Home.alloc(allocator, environ)).?;
    defer allocator.free(home);
    try std.testing.expectEqualStrings("/home/tester", home);

    const empty: std.process.Environ = .{ .block = .empty };
    try std.testing.expectEqual(@as(?[]u8, null), try Home.alloc(allocator, empty));
}
