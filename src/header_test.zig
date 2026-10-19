const std = @import("std");
const mod = @import("zigstorage");

/// The hand-written C header, as a C compiler sees it.
const c = @import("inferise_storage_h");

// -----------------------------------------------------------------------------
// Unit Tests
//
// Header drift. The header is maintained by hand, so nothing but a test keeps it
// honest. These link the real library and compare the C view against the Zig one:
// a struct that grows a field, an enum value that shifts, or a renamed export all
// fail here rather than silently mis-marshalling at a Swift call site.

test "header exports link and answer" {
    // Calling through the C declaration proves the symbol exists with this ABI,
    // which a comptime-only comparison would not.
    const version = c.inferise_storage_version();
    try std.testing.expectEqualStrings(mod.Version.string, std.mem.span(version));
}

test "header error codes match the exported enum" {
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.ok), c.INFERISE_STORAGE_OK);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.notFound), c.INFERISE_STORAGE_NOT_FOUND);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.alreadyExists), c.INFERISE_STORAGE_ALREADY_EXISTS);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.invalidUrl), c.INFERISE_STORAGE_INVALID_URL);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.permission), c.INFERISE_STORAGE_PERMISSION);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.directoryNotEmpty), c.INFERISE_STORAGE_DIRECTORY_NOT_EMPTY);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.notADirectory), c.INFERISE_STORAGE_NOT_A_DIRECTORY);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.unsupported), c.INFERISE_STORAGE_UNSUPPORTED);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.transient), c.INFERISE_STORAGE_TRANSIENT);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.permanent), c.INFERISE_STORAGE_PERMANENT);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.cancelled), c.INFERISE_STORAGE_CANCELLED);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.outOfMemory), c.INFERISE_STORAGE_OUT_OF_MEMORY);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.invalidState), c.INFERISE_STORAGE_INVALID_STATE);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.notDurable), c.INFERISE_STORAGE_NOT_DURABLE);
    try std.testing.expectEqual(@backingInt(mod.ffi.ErrorCode.busy), c.INFERISE_STORAGE_BUSY);
}

test "header log levels match the exported enum" {
    try std.testing.expectEqual(@backingInt(mod.LogLevel.debug), c.INFERISE_STORAGE_LOG_DEBUG);
    try std.testing.expectEqual(@backingInt(mod.LogLevel.info), c.INFERISE_STORAGE_LOG_INFO);
    try std.testing.expectEqual(@backingInt(mod.LogLevel.warn), c.INFERISE_STORAGE_LOG_WARN);
    try std.testing.expectEqual(@backingInt(mod.LogLevel.err), c.INFERISE_STORAGE_LOG_ERROR);
}

test "header enums are as wide as the exported ones" {
    // Passed by value across the boundary, so a narrower Zig representation is an
    // ABI mismatch even where every value agrees.
    try std.testing.expectEqual(@sizeOf(mod.LogLevel), @sizeOf(c.inferise_storage_log_level));
    try std.testing.expectEqual(@sizeOf(mod.ffi.OpenMode), @sizeOf(c.inferise_storage_open_mode));
    try std.testing.expectEqual(@sizeOf(mod.ffi.ErrorCode), @sizeOf(c.inferise_storage_error));
}

test "header open modes match the exported enum" {
    try std.testing.expectEqual(@backingInt(mod.ffi.OpenMode.read), c.INFERISE_STORAGE_OPEN_READ);
    try std.testing.expectEqual(@backingInt(mod.ffi.OpenMode.write), c.INFERISE_STORAGE_OPEN_WRITE);
    try std.testing.expectEqual(@backingInt(mod.ffi.OpenMode.append), c.INFERISE_STORAGE_OPEN_APPEND);
    try std.testing.expectEqual(@sizeOf(std.Io.File.Handle), @sizeOf(c.inferise_storage_file));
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
        @offsetOf(mod.ffi.Result, "present"),
        @offsetOf(c.inferise_storage_result, "present"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Result, "value"),
        @offsetOf(c.inferise_storage_result, "value"),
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
    // Appended after two pointers, so its offset is where padding rules would put
    // it rather than anywhere obvious — which is exactly what this compares.
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Options, "timeout_ms"),
        @offsetOf(c.inferise_storage_options, "timeout_ms"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Options, "has_timeout_ms"),
        @offsetOf(c.inferise_storage_options, "has_timeout_ms"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Options, "file_root"),
        @offsetOf(c.inferise_storage_options, "file_root"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Options, "max_body_bytes"),
        @offsetOf(c.inferise_storage_options, "max_body_bytes"),
    );
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Options, "has_max_body_bytes"),
        @offsetOf(c.inferise_storage_options, "has_max_body_bytes"),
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
    value: u64 = 0,

    /// Records one completion for the test to assert on.
    ///
    /// The C surface reports through a callback, so a test has to park the outcome
    /// somewhere it can be examined after the operation has finished.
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
        self.value = result.?.value;
    }
};

test "c surface opens a session over the boundary" {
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
    };
    // Only the submission is checked here. Submissions run concurrently, so
    // driving a session end to end means chaining `append` and `save` from this
    // call's completion — which is what the Swift wrapper's `await` does, and where
    // that behaviour is covered. This test exists for the ABI.
    try std.testing.expectEqual(
        c.INFERISE_STORAGE_OK,
        @as(c_int, @intCast(c.inferise_storage_open(node, &write_request, &written, Capture.receive))),
    );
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

    // Deliberately not canonical: an empty authority and a raw space, so this
    // asserts what crosses the boundary is the canonical spelling rather than
    // whatever the caller happened to write.
    const node = c.inferise_storage_node_create("memory:///ffi/url name.txt");
    defer c.inferise_storage_node_free(node);

    var length: usize = 0;
    const bytes = c.inferise_storage_node_url(node, &length);
    try std.testing.expectEqualStrings("memory://localhost/ffi/url%20name.txt", bytes[0..length]);
}

test "c surface exposes every address component" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const node = c.inferise_storage_node_create("memory:///ffi/parts/data.json");
    defer c.inferise_storage_node_free(node);

    var length: usize = 0;
    try std.testing.expectEqualStrings("memory", c.inferise_storage_node_scheme(node, &length)[0..length]);
    try std.testing.expectEqualStrings("localhost", c.inferise_storage_node_host(node, &length)[0..length]);
    try std.testing.expectEqualStrings("ffi/parts/data.json", c.inferise_storage_node_path(node, &length)[0..length]);
    try std.testing.expectEqualStrings("application/json", c.inferise_storage_node_inferred_content_type(node, &length)[0..length]);
    try std.testing.expect(!c.inferise_storage_node_is_directory(node));

    const directory = c.inferise_storage_node_create("memory:///ffi/parts/");
    defer c.inferise_storage_node_free(directory);
    try std.testing.expect(c.inferise_storage_node_is_directory(directory));
}

test "c surface folds two spellings of one address" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const spaced = c.inferise_storage_node_create("memory:///ffi/one two.txt");
    defer c.inferise_storage_node_free(spaced);
    const escaped = c.inferise_storage_node_create("memory:///ffi/one%20two.txt");
    defer c.inferise_storage_node_free(escaped);

    // Identity crosses the boundary rather than being rebuilt on the far side, so
    // a caller cannot disagree with the library about what is the same asset.
    try std.testing.expect(c.inferise_storage_node_equals(spaced, escaped));
    try std.testing.expectEqual(c.inferise_storage_node_hash(spaced), c.inferise_storage_node_hash(escaped));

    var length: usize = 0;
    const decoded = c.inferise_storage_node_absolute_string(spaced, &length);
    try std.testing.expectEqualStrings("memory://localhost/ffi/one two.txt", decoded[0..length]);
}

test "c surface empties the shared memory store" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    var writer = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///ffi/reset.bin");
    defer writer.deinit();
    try writer.open();
    try writer.append("x");
    try writer.save();
    try std.testing.expect(try writer.exists());

    c.inferise_storage_memory_reset();
    try std.testing.expect(!try writer.exists());
}

test "c surface answers is_empty separately from exists" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    var seeded = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///ffi/empty.bin");
    defer seeded.deinit();
    try seeded.open();
    try seeded.save();

    const node = c.inferise_storage_node_create("memory:///ffi/empty.bin");
    defer c.inferise_storage_node_free(node);

    var capture: Capture = .{};
    _ = c.inferise_storage_is_empty(node, null, &capture, Capture.receive);
    c.inferise_storage_deinit();

    // A zero-length asset exists and is empty; `exists` alone cannot say so.
    try std.testing.expect(capture.called);
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, capture.code);
    try std.testing.expect(capture.present);
}

test "c surface stores a json document, normalised" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const node = c.inferise_storage_node_create("memory:///ffi/json/doc.json");
    defer c.inferise_storage_node_free(node);

    // Deliberately unsorted and unindented: the layer normalises on the way in,
    // so what lands is what the Zig entries would have written.
    const document = "{\"b\":2,\"a\":1}";
    var saved: Capture = .{};
    _ = c.inferise_storage_json_save(node, document.ptr, document.len, null, &saved, Capture.receive);
    // Submissions run concurrently; draining the runtime is what orders them.
    c.inferise_storage_deinit();

    try std.testing.expect(saved.called);
    try std.testing.expect(saved.present);

    const allocator = std.testing.allocator;
    var reader = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///ffi/json/doc.json");
    defer reader.deinit();
    const bytes = try reader.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{\n  \"a\": 1,\n  \"b\": 2\n}", bytes);
}

test "c surface reads a json document back" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    var seed = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///ffi/json/read.json");
    defer seed.deinit();
    try std.testing.expect(mod.JsonFormat.saveData(&seed, "{\"a\":1}"));

    const node = c.inferise_storage_node_create("memory:///ffi/json/read.json");
    defer c.inferise_storage_node_free(node);

    var loaded: Capture = .{};
    _ = c.inferise_storage_json_load(node, null, &loaded, Capture.receive);
    c.inferise_storage_deinit();

    try std.testing.expect(loaded.called);
    try std.testing.expect(loaded.present);
    defer c.inferise_storage_free(loaded.bytes, loaded.length);
    try std.testing.expectEqualStrings("{\n  \"a\": 1\n}", loaded.bytes.?[0..loaded.length]);
}

test "c surface reads a missing json document as absent, not an error" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const node = c.inferise_storage_node_create("memory:///ffi/json/absent.json");
    defer c.inferise_storage_node_free(node);

    var loaded: Capture = .{};
    _ = c.inferise_storage_json_load(node, null, &loaded, Capture.receive);
    c.inferise_storage_deinit();

    // Best-effort: the format layer resolves a miss to nothing, not `NOT_FOUND`.
    try std.testing.expect(loaded.called);
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, loaded.code);
    try std.testing.expect(!loaded.present);
    try std.testing.expect(loaded.bytes == null);
}

test "c surface updates one json key and preserves its siblings" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    var seed = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///ffi/json/shared.json");
    defer seed.deinit();
    try std.testing.expect(mod.JsonFormat.setKeyData(&seed, "editor", "{\"theme\":\"dark\"}"));

    const node = c.inferise_storage_node_create("memory:///ffi/json/shared.json");
    defer c.inferise_storage_node_free(node);

    const viewer = "{\"theme\":\"light\"}";
    var written: Capture = .{};
    _ = c.inferise_storage_json_set_key(node, "viewer", viewer.ptr, viewer.len, null, &written, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expect(written.present);

    // The write through C must not have dropped the key seeded before it.
    const editor = mod.JsonFormat.getKeyData(&seed, "editor").?;
    defer allocator.free(editor);
    try std.testing.expectEqualStrings("{\n  \"theme\": \"dark\"\n}", editor);
}

test "c surface applies a call's options to that call alone" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    // Port 1 on the loopback refuses at once, so nothing waits on a network.
    const node = c.inferise_storage_node_create("https://127.0.0.1:1/report.bin");
    try std.testing.expect(node != null);
    defer c.inferise_storage_node_free(node);

    // The handle is opaque to C, so this reaches through it the way the library
    // does: what a call carries lands on the backend the node owns, for that call.
    const handle: *mod.Node = @ptrCast(@alignCast(node));
    try std.testing.expectEqual(@as(u64, 0), handle.backend.https.timeout_ms);

    var bounded: c.inferise_storage_options = .{ .container_root = null, .bundle_path = null, .timeout_ms = 2_500, .has_timeout_ms = true, .file_root = null, .max_body_bytes = 4096, .has_max_body_bytes = true };
    var first: Capture = .{};
    _ = c.inferise_storage_exists(node, &bounded, &first, Capture.receive);
    try std.testing.expectEqual(@as(u64, 2_500), handle.backend.https.timeout_ms);
    try std.testing.expectEqual(@as(u64, 4096), handle.backend.https.max_body_bytes);

    // A call that says nothing runs under the process defaults, not the previous
    // call's override — and neither does one carrying a timeout it did not flag.
    var unflagged: c.inferise_storage_options = .{ .container_root = null, .bundle_path = null, .timeout_ms = 9_000, .has_timeout_ms = false, .file_root = null, .max_body_bytes = 0, .has_max_body_bytes = false };
    var second: Capture = .{};
    _ = c.inferise_storage_exists(node, &unflagged, &second, Capture.receive);
    try std.testing.expectEqual(@as(u64, 0), handle.backend.https.timeout_ms);
    var third: Capture = .{};
    _ = c.inferise_storage_exists(node, null, &third, Capture.receive);
    try std.testing.expectEqual(@as(u64, 0), handle.backend.https.timeout_ms);
    try std.testing.expectEqual(@as(u64, 0), handle.backend.https.max_body_bytes);

    // Drained before the node is freed: an operation in flight still holds it.
    c.inferise_storage_deinit();
    try std.testing.expect(first.called and second.called and third.called);
}

test "c surface drops a container override once a call stops carrying it" {
    if (mod.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kept.txt", .data = "kept" });
    const root = try allocator.dupeSentinel(u8, scratch.base, 0);
    defer allocator.free(root);

    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();
    const node = c.inferise_storage_node_create("container:///kept.txt");
    defer c.inferise_storage_node_free(node);
    const handle: *mod.Node = @ptrCast(@alignCast(node));

    var configured: c.inferise_storage_options = .{ .container_root = root.ptr, .bundle_path = null, .timeout_ms = 0, .has_timeout_ms = false, .file_root = null, .max_body_bytes = 0, .has_max_body_bytes = false };
    var found: Capture = .{};
    _ = c.inferise_storage_exists(node, &configured, &found, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expect(found.present);

    // The next call carries no root, so the node is back on the derived container.
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    var plain: Capture = .{};
    _ = c.inferise_storage_exists(node, null, &plain, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), try handle.backend.container.rootOverride(std.testing.io));
}

test "c surface confines file:// beneath a root and reports port and query" {
    if (mod.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "inside.txt", .data = "in" });
    const root = try allocator.dupeSentinel(u8, scratch.base, 0);
    defer allocator.free(root);

    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    var confined: c.inferise_storage_options = .{ .container_root = null, .bundle_path = null, .timeout_ms = 0, .has_timeout_ms = false, .file_root = root.ptr, .max_body_bytes = 0, .has_max_body_bytes = false };
    const inside = c.inferise_storage_node_create("file:///inside.txt");
    defer c.inferise_storage_node_free(inside);
    const escape = c.inferise_storage_node_create("file:///../inside.txt");
    defer c.inferise_storage_node_free(escape);
    var present: Capture = .{};
    _ = c.inferise_storage_exists(inside, &confined, &present, Capture.receive);
    var refused: Capture = .{};
    _ = c.inferise_storage_exists(escape, &confined, &refused, Capture.receive);
    const remote = c.inferise_storage_node_create("https://example.com:8443/a?x=1&y=%20");
    try std.testing.expect(remote != null);
    defer c.inferise_storage_node_free(remote);
    c.inferise_storage_deinit();
    try std.testing.expect(present.present);
    try std.testing.expectEqual(c.INFERISE_STORAGE_INVALID_URL, refused.code);
    var port: u16 = 0;
    try std.testing.expect(c.inferise_storage_node_port(remote, &port));
    try std.testing.expectEqual(@as(u16, 8443), port);
    var length: usize = 0;
    const query = c.inferise_storage_node_query(remote, &length);
    try std.testing.expectEqualStrings("x=1&y=%20", query[0..length]);
    try std.testing.expect(!c.inferise_storage_node_port(inside, &port));
    try std.testing.expect(c.inferise_storage_node_query(inside, &length) == null);
}

test "c surface refuses an enum value it does not name" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();
    const node = c.inferise_storage_node_create("memory:///ffi/enum.bin");
    defer c.inferise_storage_node_free(node);

    var handle: c.inferise_storage_file = undefined;
    try std.testing.expectEqual(c.INFERISE_STORAGE_INVALID_STATE, @as(c_int, @intCast(c.inferise_storage_open_file(node, @as(c.inferise_storage_open_mode, 7), false, false, null, &handle))));
    // Ignored rather than stored: the level in force is unchanged.
    const before = mod.Logger.level();
    c.inferise_storage_set_log_level(@as(c.inferise_storage_log_level, 42));
    try std.testing.expectEqual(before, mod.Logger.level());
}

test "c surface creates a directory, sets its mode, and lists it" {
    if (mod.is_windows) return error.SkipZigTest;
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    const root: []const u8 = scratch.base;

    const made = try scratch.url("made/");
    defer allocator.free(made);
    const url = try allocator.dupeSentinel(u8, made, 0);
    defer allocator.free(url);
    const node = c.inferise_storage_node_create(url.ptr);
    try std.testing.expect(node != null);
    defer c.inferise_storage_node_free(node);

    // Submissions run concurrently, so each is drained before the next is sent:
    // re-initialising after a deinit is how these tests order two operations.
    var created: Capture = .{};
    _ = c.inferise_storage_create_directory(node, 0o700, true, null, &created, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, created.code);

    const leaf = try allocator.print("{s}/made", .{root});
    defer allocator.free(leaf);
    const stat = try std.Io.Dir.cwd().statFile(io, leaf, .{});
    try std.testing.expectEqual(@as(u32, 0o700), @as(u32, stat.permissions.toMode()) & 0o7777);

    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    var permitted: Capture = .{};
    _ = c.inferise_storage_set_permissions(node, 0o750, null, &permitted, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, permitted.code);
    const after = try std.Io.Dir.cwd().statFile(io, leaf, .{});
    try std.testing.expectEqual(@as(u32, 0o750), @as(u32, after.permissions.toMode()) & 0o7777);

    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    const parent_text = try scratch.url("");
    defer allocator.free(parent_text);
    const parent_url = try allocator.dupeSentinel(u8, parent_text, 0);
    defer allocator.free(parent_url);
    const parent = c.inferise_storage_node_create(parent_url.ptr);
    defer c.inferise_storage_node_free(parent);

    var listing: ?*c.inferise_storage_iterator = null;
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_list_open(parent, null, &listing))));
    defer c.inferise_storage_enumerate_close(listing);

    var bytes: [*c]const u8 = null;
    var length: usize = 0;
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_enumerate_next(listing, &bytes, &length))));
    // The child directory crosses as a directory address.
    try std.testing.expect(std.mem.endsWith(u8, bytes[0..length], "/made/"));
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_enumerate_next(listing, &bytes, &length))));
    try std.testing.expectEqual(0, length);
}

test "c surface reports the directory operations' failures" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const node = c.inferise_storage_node_create("memory:///ffi/directories/absent/");
    defer c.inferise_storage_node_free(node);

    var permitted: Capture = .{};
    _ = c.inferise_storage_set_permissions(node, 0o700, null, &permitted, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_NOT_FOUND, permitted.code);

    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    var listing: ?*c.inferise_storage_iterator = null;
    try std.testing.expectEqual(c.INFERISE_STORAGE_NOT_FOUND, @as(c_int, @intCast(c.inferise_storage_list_open(node, null, &listing))));
    try std.testing.expect(listing == null);

    const remote = c.inferise_storage_node_create("https://example.com/dir/");
    defer c.inferise_storage_node_free(remote);
    var refused: Capture = .{};
    _ = c.inferise_storage_create_directory(remote, 0, false, null, &refused, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_UNSUPPORTED, refused.code);
}

test "c surface removes a tree and refuses an asset" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    var seeded = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///ffi/tree/deep/leaf.bin");
    defer seeded.deinit();
    try seeded.open();
    try seeded.save();

    const asset = c.inferise_storage_node_create("memory:///ffi/tree/deep/leaf.bin");
    defer c.inferise_storage_node_free(asset);
    var refused: Capture = .{};
    _ = c.inferise_storage_remove_tree(asset, null, &refused, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_NOT_A_DIRECTORY, refused.code);

    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    const tree = c.inferise_storage_node_create("memory:///ffi/tree/");
    defer c.inferise_storage_node_free(tree);
    var removed: Capture = .{};
    _ = c.inferise_storage_remove_tree(tree, null, &removed, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, removed.code);
    try std.testing.expect(!try seeded.exists());
}

test "c surface addresses a path, opens its file, and resolves a link to it" {
    if (mod.is_windows) return error.SkipZigTest;
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.symLink(io, "100% real.txt", "alias", .{});

    // A path with a `%` and a space: as a URL it would name another file.
    const path = try allocator.printSentinel("{s}/100% real.txt", .{scratch.base}, 0);
    defer allocator.free(path);
    const node = c.inferise_storage_node_create_path(path.ptr);
    try std.testing.expect(node != null);
    defer c.inferise_storage_node_free(node);

    var missing: c.inferise_storage_file = -1;
    try std.testing.expectEqual(c.INFERISE_STORAGE_NOT_FOUND, @as(c_int, @intCast(c.inferise_storage_open_file(node, c.INFERISE_STORAGE_OPEN_WRITE, false, false, null, &missing))));
    try std.testing.expectEqual(@as(c.inferise_storage_file, -1), missing);

    var handle: c.inferise_storage_file = -1;
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_open_file(node, c.INFERISE_STORAGE_OPEN_WRITE, true, false, null, &handle))));
    {
        const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
        defer file.close(io);
        // SAFETY: the writer fills its buffer before flushing it.
        var buffer: [16]u8 = undefined;
        var writer = file.writerStreaming(io, &buffer);
        try writer.interface.writeAll("through c");
        try writer.interface.flush();
    }
    const written = try scratch.tmp.dir.readFileAlloc(io, "100% real.txt", allocator, .limited(64));
    defer allocator.free(written);
    try std.testing.expectEqualStrings("through c", written);

    const alias_path = try allocator.printSentinel("{s}/alias", .{scratch.base}, 0);
    defer allocator.free(alias_path);
    const alias = c.inferise_storage_node_create_path(alias_path.ptr);
    defer c.inferise_storage_node_free(alias);
    var resolved: Capture = .{};
    _ = c.inferise_storage_resolve(alias, null, &resolved, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, resolved.code);
    const address = resolved.bytes.?[0..resolved.length];
    defer c.inferise_storage_free(resolved.bytes, resolved.length);
    // The link resolves to the very file the path named.
    var url_length: usize = 0;
    const url = c.inferise_storage_node_url(node, &url_length);
    try std.testing.expectEqualStrings(url[0..url_length], address);
}

test "c surface reports available space, and unknown where there is no volume" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    const path = try allocator.dupeSentinel(u8, scratch.base, 0);
    defer allocator.free(path);
    const disk = c.inferise_storage_node_create_path(path.ptr);
    defer c.inferise_storage_node_free(disk);
    const memory = c.inferise_storage_node_create("memory:///ffi/space.bin");
    defer c.inferise_storage_node_free(memory);

    var measured: Capture = .{};
    _ = c.inferise_storage_available_space(disk, null, &measured, Capture.receive);
    var unknown: Capture = .{};
    _ = c.inferise_storage_available_space(memory, null, &unknown, Capture.receive);
    c.inferise_storage_deinit();

    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, measured.code);
    try std.testing.expectEqual(mod.is_darwin, measured.present);
    if (mod.is_darwin) try std.testing.expect(measured.value > 0);
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, unknown.code);
    try std.testing.expect(!unknown.present);
}

test "c surface keeps a node's container root through a deinit" {
    if (mod.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kept.txt", .data = "kept" });
    const root = try allocator.dupeSentinel(u8, scratch.base, 0);
    defer allocator.free(root);

    var defaults: c.inferise_storage_options = .{ .container_root = root.ptr, .bundle_path = null, .timeout_ms = 0, .has_timeout_ms = false, .file_root = null, .max_body_bytes = 0, .has_max_body_bytes = false };
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(&defaults))));
    const node = c.inferise_storage_node_create("container:///kept.txt");
    try std.testing.expect(node != null);
    defer c.inferise_storage_node_free(node);

    // The runtime's copy of the root goes with it; the node keeps its own, and the
    // next runtime's defaults are copied in afresh by the next call.
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(&defaults))));
    defer c.inferise_storage_deinit();

    const handle: *mod.Node = @ptrCast(@alignCast(node));
    const kept = (try handle.backend.container.rootOverride(std.testing.io)).?;
    defer handle.allocator.free(kept);
    try std.testing.expectEqualStrings(scratch.base, kept);

    var probe: Capture = .{};
    _ = c.inferise_storage_exists(node, null, &probe, Capture.receive);
    c.inferise_storage_deinit();
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, probe.code);
    try std.testing.expect(probe.present);
}

test "c surface leaves the content type alone when an open is refused" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const node = c.inferise_storage_node_create("memory:///ffi/refused-open.bin");
    defer c.inferise_storage_node_free(node);

    // No completion, so nothing is submitted — and nothing should be recorded.
    const request: c.inferise_storage_write_request = .{ .content_type = "application/json" };
    try std.testing.expectEqual(c.INFERISE_STORAGE_INVALID_STATE, @as(c_int, @intCast(c.inferise_storage_open(node, &request, null, null))));

    var attributes: c.inferise_storage_attributes = undefined;
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_node_attributes(node, &attributes))));
    try std.testing.expect(attributes.content_type == null);
}

/// Calls `inferise_storage_deinit` from inside a completion, as a caller must not.
const Reentrant = struct {
    const Self = @This();

    /// Whether the completion ran, and so whether the refused call returned.
    var returned: std.atomic.Value(bool) = .init(false);

    /// Tries to tear the library down from within its own callback.
    ///
    /// - `context`: Unused.
    /// - `result`: Unused.
    fn receive(context: ?*anyopaque, result: ?*const c.inferise_storage_result) callconv(.c) void {
        _ = .{ context, result };
        c.inferise_storage_deinit();
        returned.store(true, .release);
    }
};

test "c surface refuses a deinit from inside a callback rather than deadlocking" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    const node = c.inferise_storage_node_create("memory:///ffi/reentrant.bin");
    defer c.inferise_storage_node_free(node);

    // The refusal is a warning by design; the build runner reports a test writing
    // to stderr as a failed command, so the expected line is silenced.
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;

    _ = c.inferise_storage_exists(node, null, null, Reentrant.receive);
    // This drain would never end had the callback's own call been allowed to wait.
    c.inferise_storage_deinit();
    try std.testing.expect(Reentrant.returned.load(.acquire));
}

test "c surface lists a directory off the caller's thread" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    for ([_][*:0]const u8{ "memory:///ffi/listed/a.bin", "memory:///ffi/listed/sub/b.bin" }) |url| {
        const asset = c.inferise_storage_node_create(url);
        defer c.inferise_storage_node_free(asset);
        const handle: *mod.Node = @ptrCast(@alignCast(asset));
        try handle.open();
        try handle.append("x");
        try handle.save();
    }

    const directory = c.inferise_storage_node_create("memory:///ffi/listed/");
    defer c.inferise_storage_node_free(directory);
    var listed: Capture = .{};
    _ = c.inferise_storage_list(directory, null, &listed, Capture.receive);
    c.inferise_storage_deinit();

    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, listed.code);
    defer c.inferise_storage_free(listed.bytes, listed.length);
    const text = listed.bytes.?[0..listed.length];
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(std.mem.startsWith(u8, line, "memory://localhost/ffi/listed/"));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}
