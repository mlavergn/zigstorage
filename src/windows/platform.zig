const std = @import("std");
const log = std.log.scoped(.zigstorage_windows_platform);
const mod = @import("module.zig");

/// What the library asks of Windows: drive and UNC paths, `%APPDATA%`, and the
/// places its filesystem diverges from POSIX.
///
/// One of three implementations of one interface — `mod.Platform` is whichever
/// the build targets, and a test in the library barrel holds the three to the same
/// declarations. **A replace is not atomic here**: the destination must be
/// unlinked before the rename, which leaves a window. There is no `CFBundle`, so
/// `bundle://` reports `Unsupported`, and no POSIX mode, so setting one does
/// nothing.
///
/// Its pure rules (paths, names, the container layout) are tested on every host;
/// none of the rest has run on Windows.
pub const Platform = struct {
    const Self = @This();

    /// Whether this is the Darwin platform, where `bundle://` is served through
    /// CoreFoundation. Elsewhere the bundle backend keeps its shape and reports
    /// `Unsupported`.
    pub const is_darwin: bool = false;

    /// Whether this is the Windows platform, where path and rename semantics
    /// diverge from POSIX.
    pub const is_windows: bool = true;

    /// Hands back the process environment.
    ///
    /// Needs no declaration: the block reads the process environment through the
    /// OS directly.
    ///
    /// - Returns: The process environment.
    pub fn processEnviron() std.process.Environ {
        return .{ .block = .global };
    }

    /// Spells the directory an application's container occupies.
    ///
    /// `%APPDATA%\<name>`, else `%USERPROFILE%\AppData\Roaming\<name>`, where
    /// roaming per-user data lives.
    ///
    /// - `allocator`: Allocator the directory is drawn from.
    /// - `environ`: The environment the data directory is read from.
    /// - `name`: The application's identifier, appended as the last component.
    /// - Returns: The directory, owned by the caller, or null when the environment names no home.
    pub fn containerDirectory(allocator: std.mem.Allocator, environ: std.process.Environ, name: []const u8) mod.zigstorage.StorageError!?[]const u8 {
        if (mod.zigstorage.FileBackend.environmentValue(allocator, environ, "APPDATA")) |appdata| {
            defer allocator.free(appdata);
            return try allocator.print("{s}\\{s}", .{ appdata, name });
        }
        const profile = mod.zigstorage.FileBackend.environmentValue(allocator, environ, "USERPROFILE") orelse return null;
        defer allocator.free(profile);
        return try allocator.print("{s}\\AppData\\Roaming\\{s}", .{ profile, name });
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

    /// Names an application after its executable's file name, without `.exe`.
    ///
    /// A directory called `app.exe` reads as a mistake, so the extension is
    /// dropped, in any case.
    ///
    /// - `name`: The executable's file name.
    /// - Returns: The application name, borrowed from `name`.
    pub fn executableStem(name: []const u8) []const u8 {
        if (std.ascii.endsWithIgnoreCase(name, ".exe")) return name[0 .. name.len - ".exe".len];
        return name;
    }

    /// Spells the filesystem path behind an unrooted `file://` address.
    ///
    /// A `localhost` authority is the local machine, and the path already opens with
    /// its drive. Any other authority is a UNC server — `file://server/share/f` is
    /// `\\server\share\f` — which `initPath` spells that way and which, read as a
    /// drive-relative path, named a different file on the current drive.
    ///
    /// - `allocator`: Allocator the path is drawn from.
    /// - `host`: The address's authority.
    /// - `path`: The address's path, without its leading slash.
    /// - Returns: The Windows path, owned by the caller; `InvalidUrl` for a local path without a drive.
    pub fn filesystemPath(allocator: std.mem.Allocator, host: []const u8, path: []const u8) mod.zigstorage.StorageError![]const u8 {
        if (std.ascii.eqlIgnoreCase(host, mod.zigstorage.NodeUrl.default_host)) {
            // A path without its drive (`initPath` of `\Windows`, or of a POSIX
            // spelling) would trip the absolute-path assertion of every `*Absolute`
            // call in std, so it is refused rather than passed on.
            if (!std.Io.Dir.path.isAbsoluteWindows(path)) {
                log.debug("{s}:{d} :: no drive in [{s}]", .{ @src().file, @src().line, path });
                return mod.zigstorage.StorageError.InvalidUrl;
            }
            return allocator.dupe(u8, path) catch mod.zigstorage.StorageError.OutOfMemory;
        }
        const spelled = allocator.print("\\\\{s}\\{s}", .{ host, path }) catch return mod.zigstorage.StorageError.OutOfMemory;
        std.mem.replaceScalar(u8, spelled, '/', '\\');
        return spelled;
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

    /// Renames `source` onto `dest`, replacing whatever is there.
    ///
    /// Atomic on NTFS from Windows 10 1607: the destination is replaced in one step
    /// with POSIX semantics, so a crash leaves the old contents or the new ones,
    /// never neither. On a filesystem without those semantics (FAT32, exFAT) the
    /// replace still happens in one call, but Windows promises no atomicity there.
    ///
    /// - `io`: I/O implementation the rename runs under.
    /// - `source`: The absolute path to move.
    /// - `dest`: The absolute path it lands at.
    pub fn replace(io: std.Io, source: []const u8, dest: []const u8) std.Io.Dir.RenameError!void {
        // 0.17's rename asks for `FileRenameInformationEx` with `REPLACE_IF_EXISTS`
        // and `POSIX_SEMANTICS`, falling back to plain `REPLACE_IF_EXISTS`, so no
        // unlink beforehand — that unlink was the window a crash fell through.
        return std.Io.Dir.renameAbsolute(source, dest, io);
    }

    /// Sets a path's access and modification times to now, logging a failure.
    ///
    /// Through an open handle: Zig 0.17's `Dir.setTimestamps` panics here ("TODO
    /// implement dirSetTimestamps windows"), while the handle-based call is
    /// implemented. A directory cannot be opened for writing and keeps its time.
    ///
    /// - `io`: I/O implementation the update runs under.
    /// - `path`: The absolute path to touch.
    pub fn touch(io: std.Io, path: []const u8) void {
        Self.touchThroughHandle(io, path) catch |err| {
            log.debug("{s}:{d} :: mtime not touched [{s}] [{t}]", .{ @src().file, @src().line, path, err });
        };
    }

    /// Converts permissions into their POSIX mode, which Windows does not have.
    ///
    /// - `permissions`: The permissions, as a stat reports them; unused.
    /// - Returns: Null, always.
    pub fn permissionMode(permissions: std.Io.File.Permissions) ?u32 {
        _ = permissions;
        return null;
    }

    /// Converts a POSIX mode into the permissions to create a file with: the
    /// default, since Windows has no POSIX mode.
    ///
    /// - `mode`: The POSIX mode, unused.
    /// - Returns: The default file permissions.
    pub fn filePermissions(mode: u32) std.Io.File.Permissions {
        _ = mode;
        return .default_file;
    }

    /// Sets a path's POSIX mode, which Windows does not have, so does nothing.
    ///
    /// - `io`: I/O implementation, unused.
    /// - `path`: The filesystem path, for the diagnostic.
    /// - `mode`: The POSIX mode, unused.
    pub fn setMode(io: std.Io, path: []const u8, mode: u32) mod.zigstorage.StorageError!void {
        _ = .{ io, mode };
        log.debug("{s}:{d} :: no POSIX mode on Windows [{s}]", .{ @src().file, @src().line, path });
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

    /// Sets a file's times to now through an open handle.
    ///
    /// Opened for writing because that is what grants the right to change its
    /// attributes; opening does not truncate.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: The absolute path to touch.
    fn touchThroughHandle(io: std.Io, path: []const u8) !void {
        var file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .write_only });
        defer file.close(io);
        try file.setTimestampsNow(io);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "windows platform spells an unrooted address as a drive path or a unc path" {
    const allocator = std.testing.allocator;
    const local = try mod.Platform.filesystemPath(allocator, "localhost", "C:/Users/me/a.json");
    defer allocator.free(local);
    try std.testing.expectEqualStrings("C:/Users/me/a.json", local);

    const shared = try mod.Platform.filesystemPath(allocator, "fileserver", "share/dir/f.txt");
    defer allocator.free(shared);
    try std.testing.expectEqualStrings("\\\\fileserver\\share\\dir\\f.txt", shared);

    try std.testing.expectError(mod.zigstorage.StorageError.InvalidUrl, mod.Platform.filesystemPath(allocator, "localhost", "Windows/system32;C/grok"));
}

test "windows platform names an application without its extension" {
    try std.testing.expectEqualStrings("app", mod.Platform.executableStem("app.exe"));
    try std.testing.expectEqualStrings("app", mod.Platform.executableStem("app.EXE"));
    try std.testing.expectEqualStrings("app", mod.Platform.executableStem("app"));
}

test "windows platform puts a container under the roaming application data" {
    // Windows itself has no environment block to stand in for.
    if (comptime mod.zigstorage.Platform.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const appdata: std.process.Environ = .{ .block = .{ .slice = &.{"APPDATA=C:\\Users\\me\\AppData\\Roaming"} } };
    const configured = (try mod.Platform.containerDirectory(allocator, appdata, "app")).?;
    defer allocator.free(configured);
    try std.testing.expectEqualStrings("C:\\Users\\me\\AppData\\Roaming\\app", configured);

    const profile: std.process.Environ = .{ .block = .{ .slice = &.{"USERPROFILE=C:\\Users\\me"} } };
    const defaulted = (try mod.Platform.containerDirectory(allocator, profile, "app")).?;
    defer allocator.free(defaulted);
    try std.testing.expectEqualStrings("C:\\Users\\me\\AppData\\Roaming\\app", defaulted);

    const homeless: std.process.Environ = .{ .block = .{ .slice = &.{} } };
    try std.testing.expectEqual(null, try mod.Platform.containerDirectory(allocator, homeless, "app"));
}
