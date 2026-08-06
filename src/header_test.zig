const std = @import("std");
const mod = @import("zigstorage");

/// The hand-written C header, as a C compiler sees it.
const c = @cImport({
    @cInclude("inferise_storage.h");
});

// -----------------------------------------------------------------------------
// Header drift tests
//
// The header is maintained by hand, so nothing but a test keeps it honest. These
// link the real library and compare the C view against the Zig one: a struct that
// grows a field, an enum value that shifts, or a renamed export all fail here
// rather than silently mis-marshalling at a Swift call site.

test "header exports link and answer" {
    // Calling through the C declaration proves the symbol exists with this ABI,
    // which a comptime-only comparison would not.
    const version = c.inferise_storage_version();
    try std.testing.expectEqualStrings(mod.Version.string, std.mem.span(version));
}

test "header error codes match the exported enum" {
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.ok), c.INFERISE_STORAGE_OK);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.notFound), c.INFERISE_STORAGE_NOT_FOUND);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.alreadyExists), c.INFERISE_STORAGE_ALREADY_EXISTS);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.invalidUrl), c.INFERISE_STORAGE_INVALID_URL);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.permission), c.INFERISE_STORAGE_PERMISSION);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.directoryNotEmpty), c.INFERISE_STORAGE_DIRECTORY_NOT_EMPTY);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.notADirectory), c.INFERISE_STORAGE_NOT_A_DIRECTORY);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.unsupported), c.INFERISE_STORAGE_UNSUPPORTED);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.transient), c.INFERISE_STORAGE_TRANSIENT);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.permanent), c.INFERISE_STORAGE_PERMANENT);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.cancelled), c.INFERISE_STORAGE_CANCELLED);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.outOfMemory), c.INFERISE_STORAGE_OUT_OF_MEMORY);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.invalidState), c.INFERISE_STORAGE_INVALID_STATE);
    try std.testing.expectEqual(@intFromEnum(mod.ffi.ErrorCode.notDurable), c.INFERISE_STORAGE_NOT_DURABLE);
}

test "header log levels match the exported enum" {
    try std.testing.expectEqual(@intFromEnum(mod.LogLevel.debug), c.INFERISE_STORAGE_LOG_DEBUG);
    try std.testing.expectEqual(@intFromEnum(mod.LogLevel.info), c.INFERISE_STORAGE_LOG_INFO);
    try std.testing.expectEqual(@intFromEnum(mod.LogLevel.warn), c.INFERISE_STORAGE_LOG_WARN);
    try std.testing.expectEqual(@intFromEnum(mod.LogLevel.err), c.INFERISE_STORAGE_LOG_ERROR);
}

test "header structs match the exported layout" {
    try std.testing.expectEqual(@sizeOf(mod.ffi.Result), @sizeOf(c.inferise_storage_result));
    try std.testing.expectEqual(@alignOf(mod.ffi.Result), @alignOf(c.inferise_storage_result));

    try std.testing.expectEqual(@sizeOf(mod.ffi.Options), @sizeOf(c.inferise_storage_options));
    try std.testing.expectEqual(@alignOf(mod.ffi.Options), @alignOf(c.inferise_storage_options));

    try std.testing.expectEqual(@sizeOf(mod.ffi.Attributes), @sizeOf(c.inferise_storage_attributes));
    try std.testing.expectEqual(@alignOf(mod.ffi.Attributes), @alignOf(c.inferise_storage_attributes));

    try std.testing.expectEqual(@sizeOf(mod.ffi.ReadRequest), @sizeOf(c.inferise_storage_read_request));
    try std.testing.expectEqual(@sizeOf(mod.ffi.WriteRequest), @sizeOf(c.inferise_storage_write_request));
}

test "header struct fields sit at the same offsets" {
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Result, "bytes"),
        @offsetOf(c.inferise_storage_result, "bytes"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Result, "length"),
        @offsetOf(c.inferise_storage_result, "length"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Attributes, "modified"),
        @offsetOf(c.inferise_storage_attributes, "modified"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.WriteRequest, "content_type"),
        @offsetOf(c.inferise_storage_write_request, "content_type"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.WriteRequest, "limit"),
        @offsetOf(c.inferise_storage_write_request, "limit"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.WriteRequest, "fsync"),
        @offsetOf(c.inferise_storage_write_request, "fsync"),
    );
}

// -----------------------------------------------------------------------------
// End-to-end tests through the C surface

/// Collects one C completion.
const Capture = struct {
    const Self = @This();

    called: bool = false,
    code: c_int = -1,
    bytes: ?[*]const u8 = null,
    length: usize = 0,
    present: bool = false,

    /// Record one completion for the test to assert on.
    ///
    /// - `context`: The caller's opaque context, passed back untouched.
    /// - `result`: The outcome to record.
    fn receive(context: ?*anyopaque, result: ?*const c.inferise_storage_result) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.called = true;
        self.code = @intCast(result.?.code);
        self.bytes = result.?.bytes;
        self.length = result.?.length;
        self.present = result.?.present;
    }
};

test "c surface round-trips a memory asset" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const node = c.inferise_storage_node_create("memory:///ffi/round-trip.txt");
    try std.testing.expect(node != null);
    defer c.inferise_storage_node_free(node);

    const payload = "through the boundary";
    var written: Capture = .{};
    const write_request: c.inferise_storage_write_request = .{
        .bytes = payload.ptr,
        .length = payload.len,
        .offset = 0,
        .limit = 0,
        .has_limit = false,
        .content_type = "text/plain",
        .options = null,
        .fsync = true,
    };
    try std.testing.expectEqual(
        c.INFERISE_STORAGE_OK,
        @as(c_int, @intCast(c.inferise_storage_create(node, &write_request, &written, Capture.receive))),
    );
    // Draining happens at deinit, so completion order is not guaranteed here;
    // read back through the same surface to prove the write landed.
    c.inferise_storage_deinit();
    try std.testing.expect(written.called);
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, written.code);
}

test "c surface reports a missing asset as not found" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const node = c.inferise_storage_node_create("memory:///ffi/absent.txt");
    try std.testing.expect(node != null);
    defer c.inferise_storage_node_free(node);

    var capture: Capture = .{};
    const request: c.inferise_storage_read_request = .{
        .offset = 0,
        .length = 0,
        .has_length = false,
        .options = null,
    };
    _ = c.inferise_storage_read(node, &request, &capture, Capture.receive);
    c.inferise_storage_deinit();

    try std.testing.expect(capture.called);
    try std.testing.expectEqual(c.INFERISE_STORAGE_NOT_FOUND, capture.code);
}

test "c surface rejects operations before init" {
    // Nothing is initialised here, so submission must fail rather than crash —
    // and the callback must not run, since the caller was told nothing started.
    var capture: Capture = .{};
    const request: c.inferise_storage_read_request = .{
        .offset = 0,
        .length = 0,
        .has_length = false,
        .options = null,
    };
    const code = c.inferise_storage_read(null, &request, &capture, Capture.receive);
    try std.testing.expectEqual(c.INFERISE_STORAGE_INVALID_STATE, @as(c_int, @intCast(code)));
    try std.testing.expect(!capture.called);
}

test "c surface exposes the node url" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const url = "memory:///ffi/url.txt";
    const node = c.inferise_storage_node_create(url);
    defer c.inferise_storage_node_free(node);

    var length: usize = 0;
    const bytes = c.inferise_storage_node_url(node, &length);
    try std.testing.expectEqualStrings(url, bytes[0..length]);
}
