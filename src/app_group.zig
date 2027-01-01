const std = @import("std");
const mod = @import("module.zig");

/// The folder an Apple app group shares between an app and its extensions.
///
/// On iOS and tvOS an app keeps what its extensions (a Top Shelf, a widget)
/// also read in its group's container, and only there may two apps signed
/// into one group share files. The folder exists only for a group the app is
/// signed with (its `com.apple.security.application-groups` entitlement), so
/// an unsigned or ad hoc build gets null and falls back to its own container.
/// A Mac answers for any group, under `~/Library/Group Containers`. Elsewhere
/// there are no app groups, and the answer is null.
///
/// Public so a host can root its storage there: the folder is a value it
/// hands on (`file://` addresses beneath it), as `Home` is.
pub const AppGroup = struct {
    const Self = @This();

    /// Names the group's folder.
    ///
    /// - `allocator`: Allocator the folder's name is drawn from.
    /// - `identifier`: The group (`group.com.example.app`).
    /// - Returns: The folder, owned by the caller, or null when the platform has
    ///   no app groups, the app is not in this group, or `identifier` is empty
    ///   or not UTF-8; `StorageError.OutOfMemory`.
    pub fn directory(allocator: std.mem.Allocator, identifier: []const u8) mod.StorageError!?[]const u8 {
        return mod.Platform.appGroupDirectory(allocator, identifier);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "app group names no folder for an empty identifier" {
    try std.testing.expectEqual(null, try AppGroup.directory(std.testing.allocator, ""));
}

test "app group names no folder for an identifier that is not utf-8" {
    try std.testing.expectEqual(null, try AppGroup.directory(std.testing.allocator, "group.\xff"));
}

test "app group names no folder off Apple" {
    // A Mac answers for any group and may create its folder, outside the test's
    // scratch directory, so the call itself is checked only off Apple.
    if (comptime mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    try std.testing.expectEqual(null, try AppGroup.directory(std.testing.allocator, "group.com.example.app"));
}
