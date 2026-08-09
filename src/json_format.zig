const std = @import("std");
const log = std.log.scoped(.zigstorage_json_format);
const mod = @import("module.zig");

/// JSON persistence over the byte layer.
///
/// The format layer sits *on top of* storage rather than beside it: every helper
/// goes through a `Node`, so the same JSON persistence works over `memory://`,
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
    /// - `node`: The asset to decode.
    /// - Returns: The decoded value and the arena owning it, or null when the
    ///   asset is absent, unreadable, or not valid `T`.
    pub fn load(comptime T: type, node: *mod.Node) ?std.json.Parsed(T) {
        const bytes = node.read(.all) catch |err| {
            log.debug("{s}:{d} :: load read [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return null;
        };
        defer node.allocator.free(bytes);

        return std.json.parseFromSlice(T, node.allocator, bytes, .{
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
    /// The write is always fsynced: a JSON asset is configuration a caller expects
    /// to survive a crash, and there is no opt-out because a half-written config
    /// file is exactly the failure this layer exists to prevent.
    ///
    /// - `value`: The value to encode.
    /// - `node`: The asset to write.
    /// - Returns: Whether the write landed.
    pub fn save(value: anytype, node: *mod.Node) bool {
        const bytes = Self.encode(node.allocator, value) catch |err| {
            log.debug("{s}:{d} :: save encode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        defer node.allocator.free(bytes);

        Self.replace(node, bytes) catch |err| {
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
    /// - `node`: The asset to decode from.
    /// - `key`: The top-level key whose value is decoded.
    /// - Returns: The decoded value and the arena owning it, or null when the
    ///   asset, the key, or the decode is missing.
    pub fn loadKey(comptime T: type, node: *mod.Node, key: []const u8) ?std.json.Parsed(T) {
        // A read failure is indistinguishable from a miss to this caller: nothing
        // is written either way, so both resolve to null.
        var object = (Self.readObject(node) catch return null) orelse return null;
        defer object.deinit();

        const slice = object.value.object.get(key) orelse return null;
        return std.json.parseFromValue(T, node.allocator, slice, .{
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
    /// As with `save`, the write is always fsynced.
    ///
    /// An asset that is absent, or holds something other than a JSON object, is
    /// reset: a damaged file cannot wedge a store forever. An asset that could not
    /// be *read* is a different matter and refuses the write, because this rewrites
    /// the whole document — treating an unreadable file as an empty one would drop
    /// every sibling key on a failure that says nothing about their contents.
    ///
    /// - `value`: The value to encode.
    /// - `node`: The asset to update.
    /// - `key`: The top-level key to set.
    /// - Returns: Whether the write landed.
    pub fn updateKey(value: anytype, node: *mod.Node, key: []const u8) bool {
        const allocator = node.allocator;

        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        var object: std.json.Value = blk: {
            var parsed = (Self.readObject(node) catch |err| {
                log.debug("{s}:{d} :: updateKey read [{s}] [{t}]", .{
                    @src().file, @src().line, node.path(), err,
                });
                return false;
            }) orelse break :blk .{ .object = .empty };
            defer parsed.deinit();
            // A copy that cannot be made is not an empty document either: resetting
            // here would discard siblings that were read back perfectly well.
            break :blk Self.cloneValue(scratch, parsed.value) catch |err| {
                log.debug("{s}:{d} :: updateKey clone [{s}] [{t}]", .{
                    @src().file, @src().line, node.path(), err,
                });
                return false;
            };
        };

        const parsed_value = Self.toValue(scratch, value) catch |err| {
            log.debug("{s}:{d} :: updateKey encode [{s}] [{t}]", .{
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

        Self.replace(node, bytes) catch |err| {
            log.debug("{s}:{d} :: updateKey write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// Replace the asset's whole body with `bytes`, atomically.
    ///
    /// A reader sees the previous document or the new one and never a partial —
    /// a half-written configuration file is the failure this layer exists to
    /// prevent. A failure part-way through leaves the asset untouched.
    ///
    /// - `node`: The asset to replace.
    /// - `bytes`: The contents to store.
    fn replace(node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        try node.open();
        errdefer node.close();
        try node.append(bytes);
        try node.save();
    }

    /// Read the asset as a JSON object.
    ///
    /// Null means "no document to build on": the asset is absent, or holds
    /// something that is not a JSON object. Both are ordinary empty-store cases.
    ///
    /// A read that *fails* is reported as an error instead, because a caller that
    /// rewrites the whole document has to tell the two apart — a permission or
    /// resource failure says nothing about what the file holds, and treating it as
    /// an empty document silently discards it.
    ///
    /// - `node`: The asset to read.
    /// - Returns: The parsed object and the arena owning it, or null when the
    ///   asset is absent or does not hold a JSON object.
    fn readObject(node: *mod.Node) mod.StorageError!?std.json.Parsed(std.json.Value) {
        const bytes = node.read(.all) catch |err| switch (err) {
            mod.StorageError.NotFound => return null,
            else => return err,
        };
        defer node.allocator.free(bytes);

        const parsed = std.json.parseFromSlice(std.json.Value, node.allocator, bytes, .{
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
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        return Self.encodeValue(allocator, try Self.toValue(arena.allocator(), value));
    }

    /// The dynamic tree a value encodes to, which is what the sorted emitter walks.
    ///
    /// A value that is *already* a tree is handed straight back, so nothing is
    /// copied for the common case. Allocates into `allocator` without freeing, so
    /// pass an arena.
    ///
    /// - `allocator`: Arena the tree is built in.
    /// - `value`: The value to convert.
    /// - Returns: The value as a dynamic tree, owned by `allocator`.
    fn toValue(allocator: std.mem.Allocator, value: anytype) !std.json.Value {
        if (@TypeOf(value) == std.json.Value) return value;

        // A typed value reaches the tree through text because `std.json.Stringify`
        // writes struct fields in declaration order and offers no sorted-keys
        // option — the sort has to happen over a tree, which a dynamic value
        // already is and a typed one is not.
        var compact: std.Io.Writer.Allocating = .init(allocator);
        defer compact.deinit();
        try std.json.Stringify.value(value, .{}, &compact.writer);

        return std.json.parseFromSliceLeaky(std.json.Value, allocator, compact.written(), .{
            .allocate = .alloc_always,
        });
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///settings.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.save(Settings{ .theme = "dark", .scale = 2 }, &node));

    const loaded = mod.JsonFormat.load(Settings, &node).?;
    defer loaded.deinit();
    try std.testing.expectEqualStrings("dark", loaded.value.theme);
    try std.testing.expectEqual(2, loaded.value.scale);
}

test "json format output is sorted and indented" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///stable.json");
    defer node.deinit();

    // Declaration order is theme-then-scale; the output must be sorted anyway.
    try std.testing.expect(mod.JsonFormat.save(Settings{ .theme = "dark", .scale = 2 }, &node));

    const bytes = try node.read(.all);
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///absent.json");
    defer node.deinit();

    try std.testing.expectEqual(@as(?std.json.Parsed(Settings), null), mod.JsonFormat.load(Settings, &node));
}

test "json format load returns null for corrupt json" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///corrupt.json");
    defer node.deinit();
    try node.open();
    try node.append("{not json");
    try node.save();

    try std.testing.expectEqual(@as(?std.json.Parsed(Settings), null), mod.JsonFormat.load(Settings, &node));
}

test "json format save reports failure rather than throwing" {
    const allocator = std.testing.allocator;

    // A bundle is read-only, so the write cannot land — and must say so instead
    // of propagating an error into a best-effort API.
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Reference.json");
    defer node.deinit();

    try std.testing.expect(!mod.JsonFormat.save(Settings{ .theme = "dark", .scale = 1 }, &node));
}

test "json format partial keys preserve siblings" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared.json");
    defer node.deinit();

    // Two stores sharing one file, each owning one top-level key.
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 2 }, &node, "editor"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "light", .scale = 1 }, &node, "viewer"));

    const editor = mod.JsonFormat.loadKey(Settings, &node, "editor").?;
    defer editor.deinit();
    try std.testing.expectEqualStrings("dark", editor.value.theme);

    const viewer = mod.JsonFormat.loadKey(Settings, &node, "viewer").?;
    defer viewer.deinit();
    try std.testing.expectEqualStrings("light", viewer.value.theme);
}

test "json format updateKey overwrites only its own key" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///overwrite.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 2 }, &node, "a"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "light", .scale = 1 }, &node, "b"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "solar", .scale = 3 }, &node, "a"));

    const a = mod.JsonFormat.loadKey(Settings, &node, "a").?;
    defer a.deinit();
    try std.testing.expectEqualStrings("solar", a.value.theme);

    const b = mod.JsonFormat.loadKey(Settings, &node, "b").?;
    defer b.deinit();
    try std.testing.expectEqualStrings("light", b.value.theme);
}

test "json format loadKey returns null for an absent key" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///keys.json");
    defer node.deinit();
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 2 }, &node, "present"));

    try std.testing.expectEqual(
        @as(?std.json.Parsed(Settings), null),
        mod.JsonFormat.loadKey(Settings, &node, "absent"),
    );
}

test "json format updateKey resets a corrupt asset rather than failing" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///damaged.json");
    defer node.deinit();
    try node.open();
    try node.append("}{ broken");
    try node.save();

    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 2 }, &node, "fresh"));

    const fresh = mod.JsonFormat.loadKey(Settings, &node, "fresh").?;
    defer fresh.deinit();
    try std.testing.expectEqualStrings("dark", fresh.value.theme);
}

test "json format tells an absent asset from an unreadable one" {
    const allocator = std.testing.allocator;

    // Absent is an empty store — null, so a caller starts a fresh document.
    var absent = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///nothing.json");
    defer absent.deinit();
    try std.testing.expectEqual(
        @as(?std.json.Parsed(std.json.Value), null),
        try mod.JsonFormat.readObject(&absent),
    );

    // A read that fails is not an empty store, and must not be reported as one:
    // `updateKey` rewrites the whole document off the back of this answer.
    var directory = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a-directory/");
    defer directory.deinit();
    try std.testing.expectError(
        mod.StorageError.NotADirectory,
        mod.JsonFormat.readObject(&directory),
    );
}

test "json format updateKey keeps siblings when the asset cannot be read" {
    if (mod.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var seed: [8]u8 = undefined;
    io.random(&seed);
    const directory = try std.fmt.allocPrint(allocator, "/tmp/zigstorage-unreadable-{x}", .{
        std.mem.readInt(u64, &seed, .little),
    });
    defer allocator.free(directory);
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch |err| {
        log.warn("{s}:{d} :: leaked temp dir [{t}]", .{ @src().file, @src().line, err });
    };

    const url = try std.fmt.allocPrint(allocator, "file://{s}/shared.json", .{directory});
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 1 }, &node, "alpha"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "light", .scale = 2 }, &node, "beta"));

    // Unreadable but still replaceable: the session stages a sibling temp file in
    // a directory that is perfectly writable, so a reset here would land.
    //
    // The handle is opened first and held for the whole test, because a mode-0
    // file cannot be reopened by path — restoring the mode has to go through a
    // descriptor that predates it.
    const path = url["file://".len..];
    var handle = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only });
    defer handle.close(io);
    try handle.setPermissions(io, .fromMode(0));
    defer handle.setPermissions(io, .fromMode(0o644)) catch {};

    // Running as root defeats the mode, and there is nothing to characterise then.
    if (node.read(.all)) |bytes| {
        allocator.free(bytes);
        return error.SkipZigTest;
    } else |_| {}

    // The write is refused rather than resetting the document to just this key.
    try std.testing.expect(!mod.JsonFormat.updateKey(Settings{ .theme = "solar", .scale = 3 }, &node, "gamma"));

    try handle.setPermissions(io, .fromMode(0o644));

    const alpha = mod.JsonFormat.loadKey(Settings, &node, "alpha").?;
    defer alpha.deinit();
    try std.testing.expectEqualStrings("dark", alpha.value.theme);

    const beta = mod.JsonFormat.loadKey(Settings, &node, "beta").?;
    defer beta.deinit();
    try std.testing.expectEqualStrings("light", beta.value.theme);

    try std.testing.expectEqual(
        @as(?std.json.Parsed(Settings), null),
        mod.JsonFormat.loadKey(Settings, &node, "gamma"),
    );
}

test "json format updateKey output stays byte-stable across rewrites" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///churn.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 1 }, &node, "zulu"));
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 1 }, &node, "alpha"));
    const first = try node.read(.all);
    defer allocator.free(first);

    // Rewriting the same values must reproduce the same bytes, whatever order the
    // keys were introduced in — otherwise every save churns the diff.
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 1 }, &node, "zulu"));
    const second = try node.read(.all);
    defer allocator.free(second);

    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.indexOf(u8, first, "alpha").? < std.mem.indexOf(u8, first, "zulu").?);
}

test "json format works over the file backend" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    // The format layer is backend-agnostic: identical calls, different scheme.
    try std.testing.expect(mod.JsonFormat.updateKey(Settings{ .theme = "dark", .scale = 4 }, &node, "editor"));

    const loaded = mod.JsonFormat.loadKey(Settings, &node, "editor").?;
    defer loaded.deinit();
    try std.testing.expectEqual(4, loaded.value.scale);
}
