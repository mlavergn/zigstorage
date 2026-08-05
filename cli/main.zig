const std = @import("std");
const mod = @import("zigstorage");

/// Sample document for the format-layer walkthrough.
const Palette = struct {
    theme: []const u8,
    scale: u32,
};

pub const std_options: std.Options = .{
    .log_level = if (mod.is_debug) .debug else .warn,
    .logFn = mod.Logger.logFn,
};

/// The `make demo` walkthrough. It grows into a full tour of the storage API as
/// the backends land; for now it reports what the library is and what it can do.
///
/// - `init`: Runtime-supplied process state.
pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;

    try out.print("Zig Storage {s}\n\n", .{mod.Version.string});

    var storage = mod.Storage.init(init.gpa, io, init.minimal.environ);
    defer storage.deinit();

    // Every operation goes through the same API regardless of backend; only the
    // scheme differs.
    var node = try storage.url("memory:///demo/greeting.txt");
    defer node.deinit();

    try storage.create(&node, "hello", false);
    try storage.append(&node, ", storage", false);
    try storage.fetchAttributes(&node);

    const bytes = try storage.read(&node, .all);
    defer init.gpa.free(bytes);

    try out.print("{s}\n", .{node.url});
    try out.print("  content  {s}\n", .{bytes});
    try out.print("  size     {d}\n", .{node.size.?});
    try out.print("  type     {s}\n", .{node.content_type.?});
    try out.print("  etag     {s}\n\n", .{node.etag.?});

    var directory = try storage.url("memory:///demo/");
    defer directory.deinit();
    var walk = try storage.enumerate(&directory);
    defer walk.close();
    while (try walk.next()) |url| try out.print("  under demo/: {s}\n", .{url});

    // The format layer sits on top of the byte layer, so it works over any
    // backend — here memory, but the calls would be identical for file://.
    var settings = try storage.url("memory:///demo/settings.json");
    defer settings.deinit();
    _ = mod.JsonFormat.updateKey(Palette{ .theme = "dark", .scale = 2 }, &storage, &settings, "editor");
    _ = mod.JsonFormat.updateKey(Palette{ .theme = "light", .scale = 1 }, &storage, &settings, "viewer");

    const document = try storage.read(&settings, .all);
    defer init.gpa.free(document);
    try out.print("\n{s}\n{s}\n", .{ settings.url, document });

    try out.print("\nbackends: memory, file, container, bundle\n", .{});
    try out.print("bundle:// resolves through CoreFoundation: {s}\n", .{
        if (mod.is_darwin) "available on this platform" else "unavailable on this platform",
    });
    try out.flush();
}
