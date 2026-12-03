const std = @import("std");
const log = std.log.scoped(.zigstorage_linux_platform);
const mod = @import("module.zig");

/// What the library asks of Linux and every other POSIX target that is not Darwin:
/// libc's `environ` and the XDG base-directory layout.
///
/// One of three implementations of one interface — `mod.Platform` is whichever
/// the build targets, and a test in the library barrel holds the three to the same
/// declarations. There is no `CFBundle` here, so `bundle://` reports `Unsupported`,
/// and no volume measurement yet, so free space is unknown.
pub const Platform = struct {
    const Self = @This();

    /// Whether this is the Darwin platform, where `bundle://` is served through
    /// CoreFoundation. Elsewhere the bundle backend keeps its shape and reports
    /// `Unsupported`.
    pub const is_darwin: bool = false;

    /// Whether this is the Windows platform, where path and rename semantics
    /// diverge from POSIX.
    pub const is_windows: bool = false;

    /// Hands back the process environment, as libc publishes it.
    ///
    /// **Hand-declared, because 0.17 leaves no other route.** `std.process.Environ`
    /// is only produced by `std.process.Init`, which belongs to the host's `main` — and
    /// a library linked into someone else's program never sees one.
    /// Nothing cross-checks the declaration at compile time, so a wrong one is a
    /// runtime fault rather than a build failure.
    ///
    /// - Returns: The process environment.
    pub fn processEnviron() std.process.Environ {
        return .{ .block = .{ .slice = std.mem.span(Self.environ_block.*) } };
    }

    /// Spells the directory an application's container occupies.
    ///
    /// `$XDG_DATA_HOME/<name>`, else `~/.local/share/<name>`, as the XDG
    /// base-directory layout puts per-user data.
    ///
    /// - `allocator`: Allocator the directory is drawn from.
    /// - `environ`: The environment the data directory is read from.
    /// - `name`: The application's identifier, appended as the last component.
    /// - Returns: The directory, owned by the caller, or null when the environment names no home.
    pub fn containerDirectory(allocator: std.mem.Allocator, environ: std.process.Environ, name: []const u8) mod.zigstorage.StorageError!?[]const u8 {
        if (mod.zigstorage.FileBackend.environmentValue(allocator, environ, "XDG_DATA_HOME")) |data_home| {
            defer allocator.free(data_home);
            return try allocator.print("{s}/{s}", .{ data_home, name });
        }
        const home = mod.zigstorage.FileBackend.environmentValue(allocator, environ, "HOME") orelse return null;
        defer allocator.free(home);
        return try allocator.print("{s}/.local/share/{s}", .{ home, name });
    }

    /// Reads the main bundle's identifier into `buffer`.
    ///
    /// There is no bundle here, so the caller always falls through to the
    /// executable name.
    ///
    /// - `buffer`: Where the identifier would be written, unused.
    /// - Returns: Always null.
    pub fn applicationIdentifier(buffer: []u8) ?[]const u8 {
        _ = buffer;
        return null;
    }

    /// Names an application after its executable's file name.
    ///
    /// The name as it stands: nothing here decorates an executable's name.
    ///
    /// - `name`: The executable's file name.
    /// - Returns: The application name, borrowed from `name`.
    pub fn executableStem(name: []const u8) []const u8 {
        return name;
    }

    /// Spells the filesystem path behind an unrooted `file://` address.
    ///
    /// The path is rooted at `/`; an authority names no machine here, so it is
    /// ignored.
    ///
    /// - `allocator`: Allocator the path is drawn from.
    /// - `host`: The address's authority, unused.
    /// - `path`: The address's path, without its leading slash.
    /// - Returns: The path, owned by the caller.
    pub fn filesystemPath(allocator: std.mem.Allocator, host: []const u8, path: []const u8) mod.zigstorage.StorageError![]const u8 {
        _ = host;
        return allocator.print("/{s}", .{path});
    }

    /// Reports the bytes free to this user on the volume holding the path.
    ///
    /// Not measured here yet, so the answer is always unknown.
    ///
    /// - `allocator`: Allocator a measurement would draw from, unused.
    /// - `path`: The absolute path whose volume to measure, unused.
    /// - Returns: Always null.
    pub fn availableSpace(allocator: std.mem.Allocator, path: []const u8) mod.zigstorage.StorageError!?u64 {
        _ = .{ allocator, path };
        return null;
    }

    /// Names the folder an app group shares between an app and its extensions.
    ///
    /// App groups are an Apple notion, so there is none here.
    ///
    /// - `allocator`: Allocator a folder's name would be drawn from, unused.
    /// - `identifier`: The group (`group.com.example.app`), unused.
    /// - Returns: Always null.
    pub fn appGroupDirectory(allocator: std.mem.Allocator, identifier: []const u8) mod.zigstorage.StorageError!?[]const u8 {
        _ = .{ allocator, identifier };
        return null;
    }

    /// Renames `source` onto `dest`, replacing whatever is there in one step.
    ///
    /// Atomic: a reader sees the previous contents or the new ones, never neither.
    ///
    /// - `io`: I/O implementation the rename runs under.
    /// - `source`: The absolute path to move.
    /// - `dest`: The absolute path it lands at.
    pub fn replace(io: std.Io, source: []const u8, dest: []const u8) std.Io.Dir.RenameError!void {
        return std.Io.Dir.renameAbsolute(source, dest, io);
    }

    /// Sets a path's access and modification times to now, logging a failure.
    ///
    /// - `io`: I/O implementation the update runs under.
    /// - `path`: The path to touch.
    pub fn touch(io: std.Io, path: []const u8) void {
        std.Io.Dir.cwd().setTimestamps(io, path, .{
            .access_timestamp = .now,
            .modify_timestamp = .now,
        }) catch |err| {
            log.debug("{s}:{d} :: mtime not touched [{s}] [{t}]", .{ @src().file, @src().line, path, err });
        };
    }

    /// Converts permissions, as a stat reports them, into their POSIX mode: the
    /// permission bits (`0o7777`).
    ///
    /// - `permissions`: The permissions.
    /// - Returns: The mode.
    pub fn permissionMode(permissions: std.Io.File.Permissions) ?u32 {
        return @as(u32, permissions.toMode()) & 0o7777;
    }

    /// Converts a POSIX mode into the permissions to create a file with.
    ///
    /// Only the permission bits (`0o7777`) count, as in `setMode`.
    ///
    /// - `mode`: The POSIX mode.
    /// - Returns: The permissions to create the file with.
    pub fn filePermissions(mode: u32) std.Io.File.Permissions {
        const bits: std.posix.mode_t = @intCast(mode & 0o7777);
        return .fromMode(bits);
    }

    /// Sets a path's POSIX mode.
    ///
    /// Only the permission bits (`0o7777`) are applied, so a caller passing a full
    /// `st_mode` cannot smuggle a file-type bit into the call.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: The filesystem path whose mode is set.
    /// - `mode`: The POSIX mode to apply.
    pub fn setMode(io: std.Io, path: []const u8, mode: u32) mod.zigstorage.StorageError!void {
        const bits: std.posix.mode_t = @intCast(mode & 0o7777);
        std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(bits), .{}) catch |err| {
            log.debug("{s}:{d} :: cannot set mode [{s}] [{t}]", .{ @src().file, @src().line, path, err });
            return mod.zigstorage.FileBackend.mapError(err);
        };
    }

    /// Resolves a bundle resource to a filesystem path.
    ///
    /// There is no `CFBundle` to resolve against, so `bundle://` keeps its shape
    /// and reports `Unsupported` rather than failing to link.
    ///
    /// - `identifier`: A bundle identifier, unused.
    /// - `bundle_path`: The default bundle's directory, unused.
    /// - `path`: The decoded resource path, unused.
    /// - `buffer`: Where the resolved path would be written, unused.
    /// - Returns: Always `Unsupported`.
    pub fn bundleResource(identifier: ?[]const u8, bundle_path: ?[]const u8, path: []const u8, buffer: []u8) mod.zigstorage.StorageError![]const u8 {
        _ = .{ identifier, bundle_path, path, buffer };
        log.debug("{s}:{d} :: bundle:// requires CoreFoundation", .{ @src().file, @src().line });
        return mod.zigstorage.StorageError.Unsupported;
    }

    /// The POSIX environment block, as libc publishes it under `environ` — bound
    /// by name so the symbol does not shadow the `environ` parameters above.
    const environ_block = @extern(*const [*:null]?[*:0]const u8, .{ .name = "environ" });
};

// -----------------------------------------------------------------------------
// Unit Tests

test "linux platform puts a container under the xdg data directory" {
    // Windows has no environment block to stand in for.
    if (comptime mod.zigstorage.Platform.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const xdg: std.process.Environ = .{ .block = .{ .slice = &.{ "HOME=/home/tester", "XDG_DATA_HOME=/data" } } };
    const configured = (try mod.Platform.containerDirectory(allocator, xdg, "app")).?;
    defer allocator.free(configured);
    try std.testing.expectEqualStrings("/data/app", configured);

    // An empty value is absent, so the home's default takes over.
    const fallback: std.process.Environ = .{ .block = .{ .slice = &.{ "HOME=/home/tester", "XDG_DATA_HOME=" } } };
    const defaulted = (try mod.Platform.containerDirectory(allocator, fallback, "app")).?;
    defer allocator.free(defaulted);
    try std.testing.expectEqualStrings("/home/tester/.local/share/app", defaulted);

    const homeless: std.process.Environ = .{ .block = .{ .slice = &.{} } };
    try std.testing.expectEqual(null, try mod.Platform.containerDirectory(allocator, homeless, "app"));
}
