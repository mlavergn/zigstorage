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
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }
    // The working directory always exists and is writable often enough for a demo,
    // which is the only caller.
    return allocator.dupe(u8, ".");
}

/// Sample document for the format-layer walkthrough.
const Palette = struct {
    theme: []const u8,
    scale: u32,
};

pub const std_options: std.Options = .{
    .log_level = if (mod.is_debug) .debug else .warn,
    .logFn = mod.Logger.logFn,
};

/// Runs the `make demo` walkthrough over a scratch directory it cleans up after.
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

    // A node owns the backend its scheme names, so the walkthrough runs over
    // `file://`, whose state is the filesystem and therefore shared between the
    // several nodes below. Under `memory://` each node would be its own store and
    // the enumeration would find nothing.
    var seed: [8]u8 = undefined;
    io.random(&seed);
    // Read from the environment rather than hardcoded: a scratch directory is a
    // per-platform, per-user value, and `/tmp` does not exist on Windows.
    const scratch = try temporaryDirectory(alloc, init.minimal.environ);
    defer alloc.free(scratch);
    const directory_path = try std.fmt.allocPrint(alloc, "{s}/zigstorage-demo-{x}", .{
        scratch, std.mem.readInt(u64, &seed, .little),
    });
    defer alloc.free(directory_path);
    defer std.Io.Dir.cwd().deleteTree(io, directory_path) catch |err| {
        std.log.warn("{s}:{d} :: leaked demo dir [{t}]", .{ @src().file, @src().line, err });
    };

    const greeting_url = try std.fmt.allocPrint(alloc, "file://{s}/greeting.txt", .{directory_path});
    defer alloc.free(greeting_url);

    // Every operation goes through the same API regardless of backend; only the
    // scheme differs.
    var node = try mod.Node.init(alloc, io, init.minimal.environ, greeting_url);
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
    const index_url = try std.fmt.allocPrint(alloc, "file://{s}/archive/index.txt", .{directory_path});
    defer alloc.free(index_url);
    var index_note = try mod.Node.init(alloc, io, init.minimal.environ, index_url);
    defer index_note.deinit();
    try index_note.open();
    try index_note.append("archived assets\n");
    try index_note.save();

    const archive_url = try std.fmt.allocPrint(alloc, "file://{s}/archive/", .{directory_path});
    defer alloc.free(archive_url);
    var archive = try mod.Node.init(alloc, io, init.minimal.environ, archive_url);
    defer archive.deinit();

    var moved = try node.moveTo(&archive);
    defer moved.deinit();
    try out.print("moved   {s}\n     -> {s}\n\n", .{ node.urlString(), moved.urlString() });

    const directory_url = try std.fmt.allocPrint(alloc, "file://{s}/", .{directory_path});
    defer alloc.free(directory_url);
    var directory = try mod.Node.init(alloc, io, init.minimal.environ, directory_url);
    defer directory.deinit();
    var walk = try directory.enumerate();
    defer walk.close();
    while (try walk.next()) |url| try out.print("  under the demo directory: {s}\n", .{url});

    // The format layer sits on top of the byte layer, so it works over any
    // backend — the calls would be identical for container:// or memory://.
    const settings_url = try std.fmt.allocPrint(alloc, "file://{s}/settings.json", .{directory_path});
    defer alloc.free(settings_url);
    var settings = try mod.Node.init(alloc, io, init.minimal.environ, settings_url);
    defer settings.deinit();
    _ = mod.JsonFormat.setKey(&settings, "editor", Palette{ .theme = "dark", .scale = 2 });
    _ = mod.JsonFormat.setKey(&settings, "viewer", Palette{ .theme = "light", .scale = 1 });

    const document = try settings.read(.all);
    defer alloc.free(document);
    try out.print("\n{s}\n{s}\n", .{ settings.urlString(), document });

    try out.print("\nbackends: memory, file, container, bundle\n", .{});
    try out.print("bundle:// resolves through CoreFoundation: {s}\n", .{
        if (mod.is_darwin) "available on this platform" else "unavailable on this platform",
    });
    try out.flush();
}
