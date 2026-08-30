const std = @import("std");
const mod = @import("module.zig");

pub const std_options: std.Options = .{
    .log_level = if (mod.zigstorage.is_debug) .debug else .warn,
    .logFn = mod.zigstorage.Logger.logFn,
};

/// Serves the storage demo over HTTP until the process is stopped.
///
/// The whole demo is one binary: it binds a loopback port, serves a page that
/// exercises the library's CRUD, listing, and JSON-store operations, and stores
/// everything in `memory://` so a run leaves nothing behind on the machine.
///
/// The port comes from `ZIGSTORAGE_WEB_PORT` when it is set, because a fixed port
/// is exactly the kind of value that is already taken on someone else's machine.
///
/// - `init`: Runtime-supplied process state.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);

    const port = mod.Server.portFrom(allocator, init.minimal.environ);

    var server: mod.Server = try .init(allocator, io, init.minimal.environ, port);
    defer server.deinit();

    try server.run(&stdout.interface, init.minimal.environ);
}
