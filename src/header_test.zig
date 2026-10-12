const std = @import("std");
const log = std.log.scoped(.zigstorage_header_test);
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

test "header open modes match the exported enum" {
    try std.testing.expectEqual(@backingInt(mod.ffi.OpenMode.read), c.INFERISE_STORAGE_OPEN_READ);
    try std.testing.expectEqual(@backingInt(mod.ffi.OpenMode.write), c.INFERISE_STORAGE_OPEN_WRITE);
    try std.testing.expectEqual(@backingInt(mod.ffi.OpenMode.append), c.INFERISE_STORAGE_OPEN_APPEND);
    try std.testing.expectEqual(@sizeOf(mod.ffi.FileHandle), @sizeOf(c.inferise_storage_file));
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
    // Appended after two pointers, so its offset is where padding rules would put
    // it rather than anywhere obvious — which is exactly what this compares.
    try std.testing.expectEqual(
        @offsetOf(mod.ffi.Options, "timeout_ms"),
        @offsetOf(c.inferise_storage_options, "timeout_ms"),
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

test "c surface carries a request timeout onto the node's backend" {
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const node = c.inferise_storage_node_create("https://example.com/report.bin");
    defer c.inferise_storage_node_free(node);

    // The handle is opaque to C, so this reaches through it the way the library
    // does: the point is that a value set in `Options` lands on the backend the
    // node owns, which is what makes the bound per node rather than shared.
    const handle: *mod.Node = @ptrCast(@alignCast(node));
    try std.testing.expectEqual(@as(u64, 0), handle.backend.https.timeout_ms);

    var options: c.inferise_storage_options = .{ .container_root = null, .bundle_path = null, .timeout_ms = 2_500 };
    var probe: Capture = .{};
    _ = c.inferise_storage_exists(node, &options, &probe, Capture.receive);
    try std.testing.expectEqual(@as(u64, 2_500), handle.backend.https.timeout_ms);
}

test "c surface creates a directory, sets its mode, and lists it" {
    if (mod.is_windows) return error.SkipZigTest;
    try std.testing.expectEqual(c.INFERISE_STORAGE_OK, @as(c_int, @intCast(c.inferise_storage_init(null))));
    defer c.inferise_storage_deinit();

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // SAFETY: filled by `io.random` on the next line, before anything reads it.
    var seed: [8]u8 = undefined;
    io.random(&seed);
    const root = try allocator.print("/tmp/zigstorage-ffi-dir-{x}", .{std.mem.readInt(u64, &seed, .little)});
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err| {
        log.warn("{s}:{d} :: leaked temp dir [{s}] [{t}]", .{ @src().file, @src().line, root, err });
    };

    const url = try allocator.printSentinel("file://{s}/made/", .{root}, 0);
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
    const parent_url = try allocator.printSentinel("file://{s}", .{root}, 0);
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    try tmp.dir.symLink(io, "100% real.txt", "alias", .{});

    // A path with a `%` and a space: as a URL it would name another file.
    const path = try allocator.printSentinel("{s}/100% real.txt", .{base}, 0);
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
    const written = try tmp.dir.readFileAlloc(io, "100% real.txt", allocator, .limited(64));
    defer allocator.free(written);
    try std.testing.expectEqualStrings("through c", written);

    const alias_path = try allocator.printSentinel("{s}/alias", .{base}, 0);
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
