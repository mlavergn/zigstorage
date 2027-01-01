const std = @import("std");
const mod = @import("zigstorage");

/// Locates the directory the walkthrough writes its scratch assets into.
///
/// Read from the environment rather than hardcoded, because a scratch directory is
/// a per-platform, per-user value — `/tmp` does not exist on Windows. `TMPDIR`,
/// `TEMP`, and `TMP` are consulted in that order, and an environment naming none of
/// them falls back to the working directory rather than failing, since the only
/// caller is a demo. Fails only when the returned copy cannot be allocated.
///
/// - `allocator`: Allocator to draw from.
/// - `environ`: Process environment the location is read from.
/// - Returns: The directory path, owned by the caller.
fn temporaryDirectory(allocator: std.mem.Allocator, environ: std.process.Environ) ![]const u8 {
    for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |key| {
        const value = environ.getAlloc(allocator, key) catch continue;
        defer allocator.free(value);
        // macOS sets TMPDIR with a trailing separator; joining onto it unchecked
        // yields a doubled one.
        const trimmed = std.mem.trimEnd(u8, value, "/\\");
        if (trimmed.len > 0) {
            return allocator.dupe(u8, trimmed);
        }
    }
    // The working directory always exists and is writable often enough for a demo,
    // which is the only caller.
    return allocator.dupe(u8, ".");
}

/// Addresses `name` inside the demo directory by its filesystem path.
///
/// Through `Node.initPath` rather than a formatted `file://` URL: a temp directory
/// can hold a space or a `%`, a Windows one a drive letter and backslashes, and the
/// working-directory fallback is relative — every one of which a formatted URL
/// misreads, the last as a host.
///
/// - `allocator`: Allocator to draw from.
/// - `io`: I/O implementation the node runs under.
/// - `environ`: Process environment the node is built with.
/// - `directory`: The demo directory's path.
/// - `name`: The path beneath it, or empty for the directory itself.
/// - `is_directory`: Whether to address a directory, with a trailing separator.
/// - Returns: The node; the caller must deinit it.
fn demoNode(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, directory: []const u8, name: []const u8, is_directory: bool) !mod.Node {
    const joined = try std.Io.Dir.path.join(allocator, &.{ directory, name });
    defer allocator.free(joined);
    if (!is_directory) {
        return mod.Node.initPath(allocator, io, environ, joined);
    }
    const marked = try allocator.print("{s}{c}", .{ joined, std.Io.Dir.path.sep });
    defer allocator.free(marked);
    return mod.Node.initPath(allocator, io, environ, marked);
}

/// Sample document for the format-layer walkthrough.
const Palette = struct {
    const Self = @This();

    theme: []const u8,
    scale: u32,
};

pub const std_options: std.Options = .{
    .log_level = if (mod.is_debug) .debug else .warn,
    .logFn = mod.Logger.logFn,
};

/// Runs the `make cli` walkthrough over a scratch directory it cleans up after.
///
/// Exercises a write session, the in-place mutations, an attribute fetch, a
/// recursive walk, and the JSON format layer, printing what each one produced.
///
/// - `init`: Runtime-supplied process state.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;

    try out.print("Zig Storage {s}\n\n", .{mod.Version.string});

    // The walkthrough runs over `file://`, so what it leaves behind can be looked at
    // on disk; every call below would read the same over `memory://`, whose store is
    // shared process-wide just as the filesystem is.
    var seed: [8]u8 = undefined;
    io.random(&seed);
    // Read from the environment rather than hardcoded: a scratch directory is a
    // per-platform, per-user value, and `/tmp` does not exist on Windows.
    const scratch = try temporaryDirectory(alloc, init.minimal.environ);
    defer alloc.free(scratch);
    const directory_name = try alloc.print("zigstorage-demo-{x}", .{std.mem.readInt(u64, &seed, .little)});
    defer alloc.free(directory_name);
    const directory_path = try std.Io.Dir.path.join(alloc, &.{ scratch, directory_name });
    defer alloc.free(directory_path);
    defer std.Io.Dir.cwd().deleteTree(io, directory_path) catch |err| {
        std.log.warn("{s}:{d} :: leaked demo dir [{t}]", .{ @src().file, @src().line, err });
    };

    // Every operation goes through the same API regardless of backend; only the
    // scheme differs.
    var node = try demoNode(alloc, io, init.minimal.environ, directory_path, "greeting.txt", false);
    defer node.deinit();

    try node.open();

    try node.append("hello");

    try node.save();
    try node.append(", storage");
    try node.fetchAttributes();

    const bytes = try node.read(.all);
    defer alloc.free(bytes);

    try out.print("{s}\n", .{node.urlString()});
    try out.print("  content  {s}\n", .{bytes});
    try out.print("  size     {d}\n", .{node.size.?});
    try out.print("  type     {s}\n", .{node.content_type.?});
    try out.print("  etag     {s}\n\n", .{node.etag.?});

    // A move is one `rename(2)` on this backend: the bytes never move, and the
    // address the asset lands at comes back rather than being guessed. The
    // destination here is a directory, so `mv`'s rule takes the asset inside it
    // under its own name — and the directory has to exist first, because a move
    // will not build one where a session would.
    var index_note = try demoNode(alloc, io, init.minimal.environ, directory_path, "archive/index.txt", false);
    defer index_note.deinit();
    try index_note.open();
    try index_note.append("archived assets\n");
    try index_note.save();

    var archive = try demoNode(alloc, io, init.minimal.environ, directory_path, "archive", true);
    defer archive.deinit();

    var moved = try node.moveTo(&archive);
    defer moved.deinit();
    try out.print("moved   {s}\n     -> {s}\n\n", .{ node.urlString(), moved.urlString() });

    var directory = try demoNode(alloc, io, init.minimal.environ, directory_path, "", true);
    defer directory.deinit();
    var walk = try directory.enumerate();
    defer walk.close();
    while (try walk.next()) |url| try out.print("  under the demo directory: {s}\n", .{url});

    // The format layer sits on top of the byte layer, so it works over any
    // backend — the calls would be identical for container:// or memory://.
    var settings = try demoNode(alloc, io, init.minimal.environ, directory_path, "settings.json", false);
    defer settings.deinit();
    _ = mod.JsonFormat.setKey(&settings, "editor", Palette{ .theme = "dark", .scale = 2 });
    _ = mod.JsonFormat.setKey(&settings, "viewer", Palette{ .theme = "light", .scale = 1 });

    const document = try settings.read(.all);
    defer alloc.free(document);
    try out.print("\n{s}\n{s}\n", .{ settings.urlString(), document });

    try out.print("\nbackends: memory, file, container, bundle\n", .{});
    const availability = if (mod.Platform.is_darwin) "available on this platform" else "unavailable on this platform";
    try out.print("bundle:// resolves through CoreFoundation: {s}\n", .{availability});
    try out.flush();
}
