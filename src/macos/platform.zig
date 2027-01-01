const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.zigstorage_macos_platform);
const mod = @import("module.zig");

/// Darwin's `struct statfs` in its 64-bit-inode layout — the only one on arm64,
/// and the `$INODE64` variant on x86_64. Block counts are 64-bit here, unlike
/// `statvfs`, whose 32-bit counts saturate on a large volume.
const DarwinStatfs = extern struct {
    const Self = @This();

    f_bsize: u32,
    f_iosize: i32,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_owner: u32,
    f_type: u32,
    f_flags: u32,
    f_fssubtype: u32,
    f_fstypename: [16]u8,
    f_mntonname: [1024]u8,
    f_mntfromname: [1024]u8,
    f_flagext: u32,
    f_reserved: [7]u32,
};

/// Darwin's `statfs(2)`, by the symbol that carries the layout above.
const darwinStatfs = @extern(*const fn (path: [*:0]const u8, buffer: *DarwinStatfs) callconv(.c) c_int, .{
    .name = if (builtin.cpu.arch == .x86_64) "statfs$INODE64" else "statfs",
});

/// A bundle resource address split the way `CFBundleCopyResourceURL` wants it.
const ResourceKey = struct {
    const Self = @This();

    /// The filename without its extension.
    name: []const u8,
    /// The extension, or null when the filename has none — `bundle:///incode`
    /// must look up a bare name rather than an empty extension.
    extension: ?[]const u8,
    /// The leading path components, or null when the resource sits at the root.
    subdirectory: ?[]const u8,

    /// Splits a decoded path into its lookup parts.
    ///
    /// `CFBundleCopyResourceURL` takes a name, an extension, and a subdirectory
    /// separately rather than a path, so an address has to be taken apart before
    /// bundle search can be asked about it.
    ///
    /// - `path`: The decoded resource path.
    /// - Returns: The parsed value, or `InvalidUrl` when the text names none.
    fn parse(path: []const u8) mod.zigstorage.StorageError!Self {
        if (path.len == 0) {
            return mod.zigstorage.StorageError.InvalidUrl;
        }

        const separator = std.mem.findScalarLast(u8, path, '/');
        const filename = if (separator) |index| path[index + 1 ..] else path;
        if (filename.len == 0) {
            return mod.zigstorage.StorageError.InvalidUrl;
        }

        const subdirectory = if (separator) |index| blk: {
            break :blk if (index == 0) null else path[0..index];
        } else null;

        const dot = std.mem.findScalarLast(u8, filename, '.');
        if (dot == null or dot.? == 0) {
            return Self{ .name = filename, .extension = null, .subdirectory = subdirectory };
        }
        return Self{
            .name = filename[0..dot.?],
            .extension = filename[dot.? + 1 ..],
            .subdirectory = subdirectory,
        };
    }
};

/// The bundle an address selected, and whether the selecting call owns it.
///
/// Carried together because ownership depends on which route the lookup took —
/// `CFBundleCreate` follows the Create Rule, the two lookups the Get Rule — and the
/// route cannot be re-derived afterwards: the override that decided it may have
/// changed in the meantime.
const SelectedBundle = struct {
    const Self = @This();

    /// The selected bundle.
    bundle: *anyopaque,
    /// Whether the caller must release `bundle`.
    owned: bool,
};

/// What the library asks of Darwin: CoreFoundation, `statfs`, and the
/// `~/Library/Application Support` layout.
///
/// One of three implementations of one interface — `mod.Platform` is whichever
/// the build targets, and a test in the library barrel holds the three to the same
/// declarations. Serves every Darwin target, not only macOS.
pub const Platform = struct {
    const Self = @This();

    /// Whether this is the Darwin platform, where `bundle://` is served through
    /// CoreFoundation. Elsewhere the bundle backend keeps its shape and reports
    /// `Unsupported`.
    pub const is_darwin: bool = true;

    /// Whether this is the Windows platform, where path and rename semantics
    /// diverge from POSIX.
    pub const is_windows: bool = false;

    /// Upper bound on a bundle identifier, which is a reverse-DNS name.
    const identifier_max: usize = 512;

    /// Hands back the process environment, as libc publishes it.
    ///
    /// **Hand-declared, because 0.17 leaves no other route.** `std.process.Environ`
    /// is only produced by `std.process.Init`, which belongs to the host's `main` — and
    /// a library linked into someone else's program never sees one. Read through
    /// `_NSGetEnviron` rather than the `environ` symbol, which is not reliably
    /// available to code that ends up in a shared image here.
    /// Nothing cross-checks the declaration at compile time, so a wrong one is a
    /// runtime fault rather than a build failure.
    ///
    /// - Returns: The process environment.
    pub fn processEnviron() std.process.Environ {
        return std.process.Environ{ .block = .{ .slice = std.mem.span(Self._NSGetEnviron().*) } };
    }

    /// Spells the directory an application's container occupies.
    ///
    /// `~/Library/Application Support/<name>`. On a sandboxed process `HOME`
    /// already points inside the sandbox container, which is what resolves these
    /// addresses there with no separate branch.
    ///
    /// - `allocator`: Allocator the directory is drawn from.
    /// - `environ`: The environment the home is read from.
    /// - `name`: The application's identifier, appended as the last component.
    /// - Returns: The directory, owned by the caller, or null when the environment names no home.
    pub fn containerDirectory(allocator: std.mem.Allocator, environ: std.process.Environ, name: []const u8) mod.zigstorage.StorageError!?[]const u8 {
        const home = mod.zigstorage.FileBackend.environmentValue(allocator, environ, "HOME") orelse return null;
        defer allocator.free(home);
        return try allocator.print("{s}/Library/Application Support/{s}", .{ home, name });
    }

    /// Reads the main bundle's identifier into `buffer`.
    ///
    /// The preferred name for the container directory, because it is the identity the
    /// platform already assigns a shipped application. Answers null rather than
    /// failing whenever there is nothing to read — a process with no bundle, a bundle
    /// declaring no identifier, or an identifier that does not fit — so the caller
    /// falls through to the executable name.
    ///
    /// - `buffer`: Where the identifier is written.
    /// - Returns: The identifier, written into `buffer`, or null when there is none.
    pub fn applicationIdentifier(buffer: []u8) ?[]const u8 {
        const bundle = mod.CoreFoundation.CFBundleGetMainBundle() orelse return null;
        const identifier = mod.CoreFoundation.CFBundleGetIdentifier(bundle) orelse return null;
        const size = @min(buffer.len, Self.identifier_max);
        if (!mod.CoreFoundation.CFStringGetCString(identifier, buffer.ptr, @intCast(size), mod.CoreFoundation.utf8)) {
            return null;
        }
        const text = std.mem.sliceTo(buffer, 0);
        return if (text.len == 0) null else text;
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
    /// A path that does not exist yet (a directory about to be created) reports
    /// its nearest existing ancestor's volume. A path the process cannot reach is
    /// `Permission` rather than a measurement of some ancestor, which could sit on
    /// a different volume.
    ///
    /// - `allocator`: Allocator the terminated path is drawn from.
    /// - `path`: The absolute path whose volume to measure.
    /// - Returns: The available bytes, or null when no ancestor exists.
    pub fn availableSpace(allocator: std.mem.Allocator, path: []const u8) mod.zigstorage.StorageError!?u64 {
        // `statfs` has no `std.Io` spelling, so the measurement is a plain blocking
        // syscall.
        var current: []const u8 = path;
        while (true) {
            const terminated = allocator.dupeSentinel(u8, current, 0) catch return mod.zigstorage.StorageError.OutOfMemory;
            defer allocator.free(terminated);
            var stats: DarwinStatfs = undefined;
            const status = darwinStatfs(terminated.ptr, &stats);
            if (status == 0) {
                return std.math.mul(u64, stats.f_bavail, stats.f_bsize) catch std.math.maxInt(u64);
            }
            // Only absence walks up: an ancestor measures the volume a missing path
            // would be created on, which is not true of a path that is there but
            // unreachable — a mount point beneath it may be another volume.
            switch (std.c.errno(status)) {
                .NOENT, .NOTDIR => {},
                .ACCES, .PERM => return mod.zigstorage.StorageError.Permission,
                else => |code| {
                    log.debug("{s}:{d} :: statfs failed [{s}] [{t}]", .{ @src().file, @src().line, current, code });
                    return mod.zigstorage.StorageError.Permanent;
                },
            }
            current = std.Io.Dir.path.dirname(current) orelse return null;
        }
    }

    /// Names the folder an app group shares between an app and its extensions.
    ///
    /// Asked of Foundation (`NSFileManager`'s
    /// `containerURLForSecurityApplicationGroupIdentifier:`), through the
    /// Objective-C runtime found at run time. iOS and tvOS answer only for a
    /// group the app is signed with (its `application-groups` entitlement); a
    /// Mac answers for any group, under `~/Library/Group Containers`, and the
    /// system may create the folder as it answers.
    ///
    /// - `allocator`: Allocator the folder's name is drawn from.
    /// - `identifier`: The group (`group.com.example.app`).
    /// - Returns: The folder, owned by the caller, or null when the group is not
    ///   granted, the identifier is empty or not UTF-8, or the runtime is not
    ///   loaded; `StorageError.OutOfMemory`.
    pub fn appGroupDirectory(allocator: std.mem.Allocator, identifier: []const u8) mod.zigstorage.StorageError!?[]const u8 {
        if (identifier.len == 0) {
            return null;
        }
        const runtime = mod.ObjectiveC.init() orelse {
            log.debug("{s}:{d} :: objective-c runtime not loaded [{s}]", .{ @src().file, @src().line, identifier });
            return null;
        };
        // The URL comes back autoreleased.
        const pool = runtime.pushPool();
        defer runtime.popPool(pool);
        const manager_class = runtime.foundationClass("NSFileManager") orelse return null;
        const manager = runtime.send(manager_class, "defaultManager") orelse return null;
        // A CFString is an NSString, and the NSURL answered a CFURL (toll-free bridged).
        // No group is named by invalid UTF-8, which `string` refuses.
        const name = Self.string(identifier) catch |err| switch (err) {
            mod.zigstorage.StorageError.InvalidUrl => return null,
            else => return err,
        };
        defer mod.CoreFoundation.CFRelease(name);
        const url = runtime.sendWith(manager, "containerURLForSecurityApplicationGroupIdentifier:", name) orelse {
            log.debug("{s}:{d} :: app group not granted [{s}]", .{ @src().file, @src().line, identifier });
            return null;
        };
        // SAFETY: CFURLGetFileSystemRepresentation fills it, NUL-terminated, before it is read.
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (!mod.CoreFoundation.CFURLGetFileSystemRepresentation(url, true, &buffer, buffer.len)) {
            return null;
        }
        const directory = std.mem.sliceTo(&buffer, 0);
        return allocator.dupe(u8, directory) catch return mod.zigstorage.StorageError.OutOfMemory;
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

    /// Resolves a bundle resource to a filesystem path written into `buffer`.
    ///
    /// Goes through `CFBundle` rather than scanning a directory so bundle search
    /// is the real thing — localisation, platform variants, and the flattening
    /// that makes a nested address findable at the resource root: the addressed
    /// subdirectory is tried first, then the root, and only a miss on both is
    /// `NotFound`.
    ///
    /// - `identifier`: A bundle identifier to look up among the loaded bundles, or null for the default bundle.
    /// - `bundle_path`: The default bundle's directory, or null for the main bundle.
    /// - `path`: The decoded resource path.
    /// - `buffer`: Where the resolved path is written.
    /// - Returns: The resolved path, written into `buffer`.
    pub fn bundleResource(identifier: ?[]const u8, bundle_path: ?[]const u8, path: []const u8, buffer: []u8) mod.zigstorage.StorageError![]const u8 {
        // Uniform with the other rooted schemes. CoreFoundation resolves the lookup
        // rather than a join, so this is defence in depth rather than the only
        // guard — but a read-only escape is still an escape.
        if (!mod.zigstorage.FileBackend.isConfined(path)) {
            log.debug("{s}:{d} :: address escapes the bundle [{s}]", .{ @src().file, @src().line, path });
            return mod.zigstorage.StorageError.InvalidUrl;
        }

        const key = try ResourceKey.parse(path);

        // Released on what this call actually took, never on a second look at the
        // override: one set meanwhile would turn a borrowed main bundle into one
        // this call released.
        const selected = try Self.selectBundle(identifier, bundle_path);
        defer if (selected.owned) {
            mod.CoreFoundation.CFRelease(selected.bundle);
        };
        const bundle = selected.bundle;

        const name = try Self.string(key.name);
        defer mod.CoreFoundation.CFRelease(name);

        var extension: ?*anyopaque = null;
        defer if (extension) |value| {
            mod.CoreFoundation.CFRelease(value);
        };
        if (key.extension) |text| {
            extension = try Self.string(text);
        }

        var resource: ?*anyopaque = null;
        if (key.subdirectory) |text| {
            const subdirectory = try Self.string(text);
            defer mod.CoreFoundation.CFRelease(subdirectory);
            resource = mod.CoreFoundation.CFBundleCopyResourceURL(bundle, name, extension, subdirectory);
        }
        if (resource == null) {
            resource = mod.CoreFoundation.CFBundleCopyResourceURL(bundle, name, extension, null);
        }
        const url = resource orelse {
            log.debug("{s}:{d} :: resource not bundled [{s}]", .{ @src().file, @src().line, path });
            return mod.zigstorage.StorageError.NotFound;
        };
        defer mod.CoreFoundation.CFRelease(url);

        if (!mod.CoreFoundation.CFURLGetFileSystemRepresentation(url, true, buffer.ptr, @intCast(buffer.len))) {
            log.debug("{s}:{d} :: resource path too long [{s}]", .{ @src().file, @src().line, path });
            return mod.zigstorage.StorageError.Permanent;
        }
        return std.mem.sliceTo(buffer, 0);
    }

    /// Selects the bundle a lookup runs against.
    ///
    /// An identifier is looked up among the loaded bundles; otherwise the default
    /// bundle is the override when one was set, else the process's main bundle. An
    /// identifier no loaded bundle carries is `InvalidUrl`, as is a default path
    /// that does not name a bundle, since neither can be resolved against.
    ///
    /// - `identifier`: A bundle identifier, or null for the default bundle.
    /// - `bundle_path`: The default bundle's directory, or null for the main bundle.
    /// - Returns: The selected bundle, and whether this call must release it.
    fn selectBundle(identifier: ?[]const u8, bundle_path: ?[]const u8) mod.zigstorage.StorageError!SelectedBundle {
        if (identifier) |text| {
            const cf_identifier = try Self.string(text);
            defer mod.CoreFoundation.CFRelease(cf_identifier);
            // The Get Rule: borrowed, never released.
            const found = mod.CoreFoundation.CFBundleGetBundleWithIdentifier(cf_identifier) orelse {
                log.debug("{s}:{d} :: no loaded bundle with identifier [{s}]", .{ @src().file, @src().line, text });
                return mod.zigstorage.StorageError.InvalidUrl;
            };
            return SelectedBundle{ .bundle = found, .owned = false };
        }

        if (bundle_path) |path| {
            const url = mod.CoreFoundation.CFURLCreateFromFileSystemRepresentation(null, path.ptr, @intCast(path.len), true) orelse return mod.zigstorage.StorageError.InvalidUrl;
            defer mod.CoreFoundation.CFRelease(url);
            // The Create Rule: owned, released by the caller.
            const created = mod.CoreFoundation.CFBundleCreate(null, url) orelse {
                log.debug("{s}:{d} :: not a bundle [{s}]", .{ @src().file, @src().line, path });
                return mod.zigstorage.StorageError.InvalidUrl;
            };
            return SelectedBundle{ .bundle = created, .owned = true };
        }

        const main = mod.CoreFoundation.CFBundleGetMainBundle() orelse return mod.zigstorage.StorageError.InvalidUrl;
        return SelectedBundle{ .bundle = main, .owned = false };
    }

    /// Builds a CoreFoundation string from UTF-8 bytes.
    ///
    /// Every CoreFoundation call here takes strings rather than slices, so the
    /// conversion and its Create Rule obligation live in one place.
    ///
    /// - `text`: UTF-8 text to convert.
    /// - Returns: A CoreFoundation string; the caller must release it.
    fn string(text: []const u8) mod.zigstorage.StorageError!*anyopaque {
        // CoreFoundation answers null for invalid UTF-8 and for exhausted memory
        // alike; checked first, so `bundle:///%FF.json` is the malformed address it
        // is rather than an allocation failure.
        if (!std.unicode.utf8ValidateSlice(text)) {
            return mod.zigstorage.StorageError.InvalidUrl;
        }
        return mod.CoreFoundation.CFStringCreateWithBytes(null, text.ptr, @intCast(text.len), mod.CoreFoundation.utf8, false) orelse mod.zigstorage.StorageError.OutOfMemory;
    }

    /// Reads the environment block on Darwin, where the `environ` symbol is not
    /// reliably linkable and libc publishes this accessor instead.
    extern "c" fn _NSGetEnviron() *[*:null]?[*:0]const u8;
};

// -----------------------------------------------------------------------------
// Unit Tests

test "macos platform splits a bundle path for lookup" {
    const root = try ResourceKey.parse("Reference.json");
    try std.testing.expectEqualStrings("Reference", root.name);
    try std.testing.expectEqualStrings("json", root.extension.?);
    try std.testing.expectEqual(@as(?[]const u8, null), root.subdirectory);

    const nested = try ResourceKey.parse("Config/defaults.json");
    try std.testing.expectEqualStrings("defaults", nested.name);
    try std.testing.expectEqualStrings("json", nested.extension.?);
    try std.testing.expectEqualStrings("Config", nested.subdirectory.?);

    const bare = try ResourceKey.parse("incode");
    try std.testing.expectEqualStrings("incode", bare.name);
    try std.testing.expectEqual(@as(?[]const u8, null), bare.extension);

    const deep = try ResourceKey.parse("a/b/c.txt");
    try std.testing.expectEqualStrings("a/b", deep.subdirectory.?);
}

test "macos platform refuses a bundle path naming no resource" {
    try std.testing.expectError(mod.zigstorage.StorageError.InvalidUrl, ResourceKey.parse(""));
    try std.testing.expectError(mod.zigstorage.StorageError.InvalidUrl, ResourceKey.parse("dir/"));
}

test "macos platform puts a container under application support" {
    // Windows has no environment block to stand in for.
    if (comptime mod.zigstorage.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;

    const environ: std.process.Environ = .{ .block = .{ .slice = &.{"HOME=/Users/tester"} } };
    const directory = (try mod.Platform.containerDirectory(allocator, environ, "com.example.App")).?;
    defer allocator.free(directory);
    try std.testing.expectEqualStrings("/Users/tester/Library/Application Support/com.example.App", directory);

    const homeless: std.process.Environ = .{ .block = .{ .slice = &.{} } };
    try std.testing.expectEqual(null, try mod.Platform.containerDirectory(allocator, homeless, "com.example.App"));
}
