const std = @import("std");
const log = std.log.scoped(.zigstorage_json_format);
const mod = @import("module.zig");

/// JSON persistence over the byte layer.
///
/// The format layer sits *on top of* storage rather than beside it: every helper
/// goes through `Storage`, so the same JSON persistence works over `memory://`,
/// `file://`, `container://`, and read-only `bundle://` alike. It is not a
/// backend and must never become one.
///
/// **Best-effort: nothing here fails.** A missing, unreadable, or undecodable
/// asset resolves to null; a failed write returns false. Callers substitute their
/// own default (`load(...) orelse .default`) rather than handling errors, and the
/// reason is logged rather than propagated. This deliberately diverges from the
/// byte layer's typed errors, matching the Swift package.
///
/// Output is byte-stable and diffable: two-space indentation with **sorted keys**.
/// `std.json.Stringify` has no sorted-keys option and `std.json.Value`'s object
/// map preserves insertion order, so the sort is done here — without it every
/// `updateKey` would rewrite the file in a different order and churn diffs.
pub const JsonFormat = struct {
    const Self = @This();

    /// The format this type implements.
    pub const format: mod.Format = .json;

    /// Byte-stable output settings.
    const stringify_options: std.json.Stringify.Options = .{ .whitespace = .indent_2 };

    /// Decode the whole asset as `T`, or null when it is absent, unreadable, or
    /// does not decode.
    ///
    /// The result owns an arena and **must** be `deinit`ed. This is the one place
    /// the Swift ergonomics cannot be reproduced exactly: Swift returns a plain
    /// `T?` because its values are reference-counted.
    ///
    /// - `T`: The type to decode into.
    /// - `storage`: The storage the operation goes through.
    /// - `node`: The asset to decode.
    /// - Returns: The decoded value and the arena owning it, or null when the
    ///   asset is absent, unreadable, or not valid `T`.
    pub fn load(comptime T: type, storage: *mod.Storage, node: *mod.Node) ?std.json.Parsed(T) {
        const bytes = storage.read(node, .all) catch |err| {
            log.debug("{s}:{d} :: load read [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return null;
        };
        defer storage.allocator.free(bytes);

        return std.json.parseFromSlice(T, storage.allocator, bytes, .{
            .allocate = .alloc_always,
        }) catch |err| {
            log.debug("{s}:{d} :: load decode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return null;
        };
    }

    /// Encode `value` as the asset's whole body. Returns whether it landed.
    ///
    /// The write is always durable: a JSON asset is configuration a caller expects
    /// to survive a crash, and there is no opt-out because a half-written config
    /// file is exactly the failure this layer exists to prevent.
    ///
    /// - `value`: The value to encode.
    /// - `storage`: The storage the operation goes through.
    /// - `node`: The asset to write.
    /// - Returns: Whether the write landed.
    pub fn save(value: anytype, storage: *mod.Storage, node: *mod.Node) bool {
        const bytes = Self.encode(storage.allocator, value) catch |err| {
            log.debug("{s}:{d} :: save encode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        defer storage.allocator.free(bytes);

        storage.create(node, bytes, true) catch |err| {
            log.debug("{s}:{d} :: save write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// Decode the value stored under top-level `key`, or null when the asset, the
    /// key, or the decode is missing.
    ///
    /// - `T`: The type to decode into.
    /// - `storage`: The storage the operation goes through.
    /// - `node`: The asset to decode from.
    /// - `key`: The top-level key whose value is decoded.
    /// - Returns: The decoded value and the arena owning it, or null when the
    ///   asset, the key, or the decode is missing.
    pub fn loadKey(comptime T: type, storage: *mod.Storage, node: *mod.Node, key: []const u8) ?std.json.Parsed(T) {
        var object = Self.readObject(storage, node) orelse return null;
        defer object.deinit();

        const slice = object.value.object.get(key) orelse return null;
        return std.json.parseFromValue(T, storage.allocator, slice, .{
            .allocate = .alloc_always,
        }) catch |err| {
            log.debug("{s}:{d} :: loadKey [{s}] in [{s}] [{t}]", .{
                @src().file, @src().line, key, node.path(), err,
            });
            return null;
        };
    }

    /// Set top-level `key` to `value`, preserving every sibling key, and write the
    /// object back. Returns whether it landed.
    ///
    /// Lets several stores share one file, each owning one top-level key.
    /// Last-write-wins: atomicity and durability both belong to the backend, and
    /// there is no lock here because JSON is I/O, not a concurrency mechanism.
    /// As with `save`, the write is always durable.
    ///
    /// - `value`: The value to encode.
    /// - `storage`: The storage the operation goes through.
    /// - `node`: The asset to update.
    /// - `key`: The top-level key to set.
    /// - Returns: Whether the write landed.
    pub fn updateKey(value: anytype, storage: *mod.Storage, node: *mod.Node, key: []const u8) bool {
        const allocator = storage.allocator;

        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        // A corrupt or absent asset resets rather than failing, so a damaged file
        // cannot wedge a store forever.
        var object: std.json.Value = blk: {
            var parsed = Self.readObject(storage, node) orelse {
                break :blk .{ .object = .empty };
            };
            defer parsed.deinit();
            break :blk Self.cloneValue(scratch, parsed.value) catch {
                break :blk .{ .object = .empty };
            };
        };

        const encoded = Self.encode(scratch, value) catch |err| {
            log.debug("{s}:{d} :: updateKey encode [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
            return false;
        };
        const parsed_value = std.json.parseFromSliceLeaky(std.json.Value, scratch, encoded, .{
            .allocate = .alloc_always,
        }) catch |err| {
            log.debug("{s}:{d} :: updateKey reparse [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
            return false;
        };

        object.object.put(scratch, key, parsed_value) catch return false;

        const bytes = Self.encodeValue(allocator, object) catch |err| {
            log.debug("{s}:{d} :: updateKey serialize [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
            return false;
        };
        defer allocator.free(bytes);

        storage.create(node, bytes, true) catch |err| {
            log.debug("{s}:{d} :: updateKey write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// Read the asset as a JSON object, or null when it is absent, unreadable, or
    /// not an object. Absence is the normal empty-store case, not an error.
    ///
    /// - `storage`: The storage the operation goes through.
    /// - `node`: The asset to read.
    /// - Returns: The parsed object and the arena owning it, or null when the
    ///   asset is absent, unreadable, or not a JSON object.
    fn readObject(storage: *mod.Storage, node: *mod.Node) ?std.json.Parsed(std.json.Value) {
        const bytes = storage.read(node, .all) catch return null;
        defer storage.allocator.free(bytes);

        const parsed = std.json.parseFromSlice(std.json.Value, storage.allocator, bytes, .{
            .allocate = .alloc_always,
        }) catch |err| {
            log.debug("{s}:{d} :: readObject [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return null;
        };
        if (parsed.value != .object) {
            parsed.deinit();
            return null;
        }
        return parsed;
    }

    /// Encode any value to byte-stable JSON, sorted keys included.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `value`: The value to encode.
    /// - Returns: The encoded JSON, owned by the caller.
    fn encode(allocator: std.mem.Allocator, value: anytype) ![]u8 {
        // Route through the dynamic tree so field order is sorted rather than
        // declaration order — the same guarantee for typed and dynamic writes.
        var compact: std.Io.Writer.Allocating = .init(allocator);
        defer compact.deinit();
        try std.json.Stringify.value(value, .{}, &compact.writer);

        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const tree = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena.allocator(),
            compact.written(),
            .{ .allocate = .alloc_always },
        );
        return Self.encodeValue(allocator, tree);
    }

    /// Serialize a dynamic value with sorted keys and two-space indentation.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `value`: The value to encode.
    /// - Returns: The encoded JSON, owned by the caller.
    fn encodeValue(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
        var output: std.Io.Writer.Allocating = .init(allocator);
        errdefer output.deinit();

        var stringify: std.json.Stringify = .{
            .writer = &output.writer,
            .options = Self.stringify_options,
        };
        try Self.writeSorted(allocator, &stringify, value);
        return output.toOwnedSlice();
    }

    /// Emit a value, writing object keys in sorted order.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `stringify`: The emitter to write through.
    /// - `value`: The value to encode.
    fn writeSorted(allocator: std.mem.Allocator, stringify: *std.json.Stringify, value: std.json.Value) !void {
        switch (value) {
            .object => |map| {
                try stringify.beginObject();

                const keys = try allocator.dupe([]const u8, map.keys());
                defer allocator.free(keys);
                std.mem.sort([]const u8, keys, {}, Self.lessThan);

                for (keys) |key| {
                    try stringify.objectField(key);
                    try Self.writeSorted(allocator, stringify, map.get(key).?);
                }
                try stringify.endObject();
            },
            .array => |items| {
                try stringify.beginArray();
                for (items.items) |item| try Self.writeSorted(allocator, stringify, item);
                try stringify.endArray();
            },
            else => try stringify.write(value),
        }
    }

    /// Deep-copy a dynamic value into `allocator`, so it can outlive its parse.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `value`: The value to copy.
    /// - Returns: A copy owned by `allocator`.
    fn cloneValue(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Value {
        return switch (value) {
            .object => |map| blk: {
                var copy: std.json.ObjectMap = .empty;
                var entries = map.iterator();
                while (entries.next()) |entry| {
                    try copy.put(
                        allocator,
                        try allocator.dupe(u8, entry.key_ptr.*),
                        try Self.cloneValue(allocator, entry.value_ptr.*),
                    );
                }
                break :blk .{ .object = copy };
            },
            .array => |items| blk: {
                var copy: std.json.Array = .init(allocator);
                for (items.items) |item| try copy.append(try Self.cloneValue(allocator, item));
                break :blk .{ .array = copy };
            },
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
            .number_string => |text| .{ .number_string = try allocator.dupe(u8, text) },
            else => value,
        };
    }

    /// Lexicographic key order.
    ///
    /// - `left`: The first value to order.
    /// - `right`: The second value to order.
    /// - Returns: Whether `left` orders before `right`.
    fn lessThan(_: void, left: []const u8, right: []const u8) bool {
        return std.mem.order(u8, left, right) == .lt;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

const Settings = struct {
    theme: []const u8,
    scale: u32,
};

test "json format round-trips a typed value" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///settings.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.save(Settings{ .theme = "dark", .scale = 2 }, &storage, &node));

    const loaded = mod.JsonFormat.load(Settings, &storage, &node).?;
    defer loaded.deinit();
    try std.testing.expectEqualStrings("dark", loaded.value.theme);
    try std.testing.expectEqual(2, loaded.value.scale);
}

test "json format output is sorted and indented" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///stable.json");
    defer node.deinit();

    // Declaration order is theme-then-scale; the output must be sorted anyway.
    try std.testing.expect(mod.JsonFormat.save(Settings{ .theme = "dark", .scale = 2 }, &storage, &node));

    const bytes = try storage.read(&node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings(
        \\{
        \\  "scale": 2,
        \\  "theme": "dark"
        \\}
    , bytes);
}

test "json format load returns null for a missing asset" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///absent.json");
    defer node.deinit();

    try std.testing.expectEqual(@as(?std.json.Parsed(Settings), null), mod.JsonFormat.load(Settings, &storage, &node));
}

test "json format load returns null for corrupt json" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///corrupt.json");
    defer node.deinit();
    try storage.create(&node, "{not json", false);

    try std.testing.expectEqual(@as(?std.json.Parsed(Settings), null), mod.JsonFormat.load(Settings, &storage, &node));
}

test "json format save reports failure rather than throwing" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    // A bundle is read-only, so the write cannot land — and must say so instead
    // of propagating an error into a best-effort API.
    var node = try storage.url("bundle:///Reference.json");
    defer node.deinit();

    try std.testing.expect(!mod.JsonFormat.save(Settings{ .theme = "dark", .scale = 1 }, &storage, &node));
}

test "json format partial keys preserve siblings" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///shared.json");
    defer node.deinit();

    // Two stores sharing one file, each owning one top-level key.
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 2 }, &storage, &node, "editor"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "light", .scale = 1 }, &storage, &node, "viewer"));

    const editor = mod.JsonFormat.loadKey(Settings, &storage, &node, "editor").?;
    defer editor.deinit();
    try std.testing.expectEqualStrings("dark", editor.value.theme);

    const viewer = mod.JsonFormat.loadKey(Settings, &storage, &node, "viewer").?;
    defer viewer.deinit();
    try std.testing.expectEqualStrings("light", viewer.value.theme);
}

test "json format updateKey overwrites only its own key" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///overwrite.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 2 }, &storage, &node, "a"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "light", .scale = 1 }, &storage, &node, "b"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "solar", .scale = 3 }, &storage, &node, "a"));

    const a = mod.JsonFormat.loadKey(Settings, &storage, &node, "a").?;
    defer a.deinit();
    try std.testing.expectEqualStrings("solar", a.value.theme);

    const b = mod.JsonFormat.loadKey(Settings, &storage, &node, "b").?;
    defer b.deinit();
    try std.testing.expectEqualStrings("light", b.value.theme);
}

test "json format loadKey returns null for an absent key" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///keys.json");
    defer node.deinit();
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 2 }, &storage, &node, "present"));

    try std.testing.expectEqual(
        @as(?std.json.Parsed(Settings), null),
        mod.JsonFormat.loadKey(Settings, &storage, &node, "absent"),
    );
}

test "json format updateKey resets a corrupt asset rather than failing" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///damaged.json");
    defer node.deinit();
    try storage.create(&node, "}{ broken", false);

    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 2 }, &storage, &node, "fresh"));

    const fresh = mod.JsonFormat.loadKey(Settings, &storage, &node, "fresh").?;
    defer fresh.deinit();
    try std.testing.expectEqualStrings("dark", fresh.value.theme);
}

test "json format updateKey output stays byte-stable across rewrites" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///churn.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 1 }, &storage, &node, "zulu"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 1 }, &storage, &node, "alpha"));
    const first = try storage.read(&node, .all);
    defer allocator.free(first);

    // Rewriting the same values must reproduce the same bytes, whatever order the
    // keys were introduced in — otherwise every save churns the diff.
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 1 }, &storage, &node, "zulu"));
    const second = try storage.read(&node, .all);
    defer allocator.free(second);

    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.indexOf(u8, first, "alpha").? < std.mem.indexOf(u8, first, "zulu").?);
}

test "json format works over the file backend" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var storage = mod.Storage.init(allocator, io, .{ .block = .empty });
    defer storage.deinit();

    var seed: [8]u8 = undefined;
    io.random(&seed);
    const directory = try std.fmt.allocPrint(allocator, "/tmp/zigstorage-json-{x}", .{
        std.mem.readInt(u64, &seed, .little),
    });
    defer allocator.free(directory);
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch |err| {
        log.warn("{s}:{d} :: leaked temp dir [{t}]", .{ @src().file, @src().line, err });
    };

    const url = try std.fmt.allocPrint(allocator, "file://{s}/settings.json", .{directory});
    defer allocator.free(url);

    var node = try storage.url(url);
    defer node.deinit();

    // The format layer is backend-agnostic: identical calls, different scheme.
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 4 }, &storage, &node, "editor"));

    const loaded = mod.JsonFormat.loadKey(Settings, &storage, &node, "editor").?;
    defer loaded.deinit();
    try std.testing.expectEqual(4, loaded.value.scale);
}
