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
/// `setKey` would rewrite the file in a different order and churn diffs.
pub const JsonFormat = struct {
    const Self = @This();

    /// The format this type implements.
    pub const format: mod.Format = .json;

    /// Byte-stable output settings.
    const stringify_options: std.json.Stringify.Options = .{ .whitespace = .indent_2 };

    /// Decodes the whole asset as `T`, or null when it is absent, unreadable, or
    /// does not decode.
    ///
    /// The result owns an arena and **must** be `deinit`ed. This is the one place
    /// the Swift ergonomics cannot be reproduced exactly: Swift returns a plain
    /// `T?` because its values are reference-counted.
    ///
    /// - `node`: The asset to decode.
    /// - `T`: The type to decode into.
    /// - Returns: The value and the arena owning it, or null when it cannot be read.
    pub fn load(node: *mod.Node, comptime T: type) ?std.json.Parsed(T) {
        const data = node.read(.all) catch |err| {
            log.debug("{s}:{d} :: load read [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return null;
        };
        defer node.allocator.free(data);

        return std.json.parseFromSlice(T, node.allocator, data, .{
            .allocate = .alloc_always,
            // As Swift's `JSONDecoder` does: a field a newer writer added is not a
            // reason to read the whole value as absent — and so overwrite it with
            // defaults on the next save.
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .use_last,
        }) catch |err| {
            log.debug("{s}:{d} :: load decode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return null;
        };
    }

    /// Encodes `value` as the asset's whole body.
    ///
    /// Replaces the document outright, so any key it previously held is gone —
    /// `setKey` is what preserves siblings. Reports whether the write landed rather
    /// than failing, matching the rest of this layer, so a caller branches on a bool
    /// instead of handling a typed error. The write is always fsynced: a JSON asset
    /// is configuration a caller expects to survive a crash, and there is no opt-out
    /// because a half-written config file is exactly the failure this layer exists to
    /// prevent.
    ///
    /// - `node`: The asset to write.
    /// - `value`: The value to encode.
    /// - Returns: Whether the write landed.
    pub fn save(node: *mod.Node, value: anytype) bool {
        const data = Self.encode(node.allocator, value) catch |err| {
            log.debug("{s}:{d} :: save encode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        defer node.allocator.free(data);

        Self.replace(node, data) catch |err| {
            log.debug("{s}:{d} :: save write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// Decodes the value stored under top-level `key`.
    ///
    /// The read half of letting several stores share one file, each owning one
    /// top-level key: a caller gets back only its own and never parses the siblings.
    /// Best-effort throughout — an absent asset, an unreadable one, a document that is
    /// not an object, a missing key, and a value that will not decode as `T` all
    /// resolve to null, so a caller substitutes its own default rather than handling
    /// errors. Writes nothing, so a read failure costs nothing to collapse into a
    /// miss. The result owns its own arena, which the caller must release.
    ///
    /// - `node`: The asset to decode from.
    /// - `key`: The top-level key whose value is decoded.
    /// - `T`: The type to decode into.
    /// - Returns: The value and the arena owning it, or null when the key cannot be read.
    pub fn getKey(node: *mod.Node, key: []const u8, comptime T: type) ?std.json.Parsed(T) {
        // A read failure is indistinguishable from a miss to this caller: nothing
        // is written either way, so both resolve to null.
        var object = (Self.readObject(node) catch return null) orelse return null;
        defer object.deinit();

        const slice = object.value.object.get(key) orelse return null;
        return std.json.parseFromValue(T, node.allocator, slice, .{
            .allocate = .alloc_always,
            // As `load`: a field a newer writer added must not turn the key into a
            // miss, which a caller would answer with `setKey` and defaults.
            .ignore_unknown_fields = true,
        }) catch |err| {
            log.debug("{s}:{d} :: getKey [{s}] in [{s}] [{t}]", .{
                @src().file, @src().line, key, node.path(), err,
            });
            return null;
        };
    }

    /// Sets top-level `key` to `value`, preserving every sibling key.
    ///
    /// Reports whether the write landed rather than failing, matching the rest of this
    /// layer.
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
    /// - `node`: The asset to update.
    /// - `key`: The top-level key to set.
    /// - `value`: The value to encode.
    /// - Returns: Whether the write landed.
    pub fn setKey(node: *mod.Node, key: []const u8, value: anytype) bool {
        const allocator = node.allocator;

        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        var object: std.json.Value = blk: {
            var parsed = (Self.readObject(node) catch |err| {
                log.debug("{s}:{d} :: setKey read [{s}] [{t}]", .{
                    @src().file, @src().line, node.path(), err,
                });
                return false;
            }) orelse break :blk .{ .object = .empty };
            defer parsed.deinit();
            // A copy that cannot be made is not an empty document either: resetting
            // here would discard siblings that were read back perfectly well.
            break :blk Self.cloneValue(scratch, parsed.value) catch |err| {
                log.debug("{s}:{d} :: setKey clone [{s}] [{t}]", .{
                    @src().file, @src().line, node.path(), err,
                });
                return false;
            };
        };

        const parsed_value = Self.toValue(scratch, value) catch |err| {
            log.debug("{s}:{d} :: setKey encode [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
            return false;
        };

        object.object.put(scratch, key, parsed_value) catch return false;

        const document = Self.encodeValue(allocator, object) catch |err| {
            log.debug("{s}:{d} :: setKey serialize [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
            return false;
        };
        defer allocator.free(document);

        Self.replace(node, document) catch |err| {
            log.debug("{s}:{d} :: setKey write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    // -------------------------------------------------------------------------
    // The same four operations over JSON data
    //
    // The typed entries above are generic over a Zig type, which cannot cross C.
    // These take and return the document instead, so a caller that owns its own
    // encoder — the Swift wrapper, whose types are `Codable` — can still reach
    // this layer's rules rather than reimplementing them: byte-stable sorted
    // output, best-effort reads, and `setKey`'s refusal to write when the
    // document could not be read. Every one of them delegates to the same
    // helpers the typed entries use, so the two can never disagree.

    /// Reads the stored document as JSON text.
    ///
    /// Best-effort, exactly like `load`: absent, unreadable, and malformed all
    /// resolve to null, so a caller substitutes its own default rather than
    /// handling errors.
    ///
    /// - `node`: The asset to read.
    /// - Returns: The document, owned by the caller, or null.
    pub fn loadData(node: *mod.Node) ?[]u8 {
        const data = node.read(.all) catch |err| {
            log.debug("{s}:{d} :: loadData read [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return null;
        };
        errdefer node.allocator.free(data);

        // Validated before it is handed back, because the typed loader would have
        // failed here too — a corrupt document is a miss, not a payload.
        var parsed = std.json.parseFromSlice(std.json.Value, node.allocator, data, .{}) catch |err| {
            log.debug("{s}:{d} :: loadData decode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            node.allocator.free(data);
            return null;
        };
        parsed.deinit();
        return data;
    }

    /// Stores `data` as the whole document, atomically.
    ///
    /// The text is normalised before it lands — parsed and rewritten with sorted
    /// keys and two-space indentation — so a document written through here is
    /// byte-identical to one written by `save`, whatever encoder produced it.
    ///
    /// - `node`: The asset to replace.
    /// - `data`: The document to store.
    /// - Returns: Whether the document was stored.
    pub fn saveData(node: *mod.Node, data: []const u8) bool {
        var parsed = std.json.parseFromSlice(std.json.Value, node.allocator, data, .{}) catch |err| {
            log.debug("{s}:{d} :: saveData decode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        defer parsed.deinit();

        const normalised = Self.encodeValue(node.allocator, parsed.value) catch |err| {
            log.debug("{s}:{d} :: saveData serialize [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        defer node.allocator.free(normalised);

        Self.replace(node, normalised) catch |err| {
            log.debug("{s}:{d} :: saveData write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// Reads one top-level key's value as JSON text.
    ///
    /// The read half of letting several stores share one file: a caller gets back
    /// only the key it owns, and never has to parse the siblings.
    ///
    /// - `node`: The asset holding the document.
    /// - `key`: The top-level key to read.
    /// - Returns: The key's value as JSON, owned by the caller, or null.
    pub fn getKeyData(node: *mod.Node, key: []const u8) ?[]u8 {
        // A read failure is indistinguishable from a miss to this caller: nothing
        // is written either way, so both resolve to null.
        var object = (Self.readObject(node) catch return null) orelse return null;
        defer object.deinit();

        const slice = object.value.object.get(key) orelse return null;
        return Self.encodeValue(node.allocator, slice) catch |err| {
            log.debug("{s}:{d} :: getKeyData [{s}] in [{s}] [{t}]", .{
                @src().file, @src().line, key, node.path(), err,
            });
            return null;
        };
    }

    /// Merges `data` in under `key`, leaving every sibling key untouched.
    ///
    /// Refuses to write when the document could not be read, on the same terms as
    /// `setKey`: an absent or non-object asset resets, while a permission or
    /// resource failure returns false and leaves the asset alone. Collapsing the
    /// two would drop every sibling on a failure that says nothing about them.
    ///
    /// - `node`: The asset holding the document.
    /// - `key`: The top-level key to write.
    /// - `data`: The key's new value, as JSON.
    /// - Returns: Whether the document was rewritten.
    pub fn setKeyData(node: *mod.Node, key: []const u8, data: []const u8) bool {
        const allocator = node.allocator;

        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        var object: std.json.Value = blk: {
            var parsed = (Self.readObject(node) catch |err| {
                log.debug("{s}:{d} :: setKeyData read [{s}] [{t}]", .{
                    @src().file, @src().line, node.path(), err,
                });
                return false;
            }) orelse break :blk .{ .object = .empty };
            defer parsed.deinit();
            // A copy that cannot be made is not an empty document either: resetting
            // here would discard siblings that were read back perfectly well.
            break :blk Self.cloneValue(scratch, parsed.value) catch |err| {
                log.debug("{s}:{d} :: setKeyData clone [{s}] [{t}]", .{
                    @src().file, @src().line, node.path(), err,
                });
                return false;
            };
        };

        // Parsed into the arena, so the value outlives the parse without a clone.
        const parsed_value = std.json.parseFromSliceLeaky(std.json.Value, scratch, data, .{}) catch |err| {
            log.debug("{s}:{d} :: setKeyData decode [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
            return false;
        };

        object.object.put(scratch, key, parsed_value) catch return false;

        const document = Self.encodeValue(allocator, object) catch |err| {
            log.debug("{s}:{d} :: setKeyData serialize [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
            return false;
        };
        defer allocator.free(document);

        Self.replace(node, document) catch |err| {
            log.debug("{s}:{d} :: setKeyData write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// Replaces the asset's whole body with `data`, atomically.
    ///
    /// A reader sees the previous document or the new one and never a partial —
    /// a half-written configuration file is the failure this layer exists to
    /// prevent. A failure part-way through leaves the asset untouched.
    ///
    /// - `node`: The asset to replace.
    /// - `data`: The contents to store.
    fn replace(node: *mod.Node, data: []const u8) mod.StorageError!void {
        try node.open();
        errdefer node.close();
        try node.append(data);
        try node.save();
    }

    /// Reads the asset as a JSON object.
    ///
    /// Null means "no document to build on": the asset is absent, or holds
    /// something that is not a JSON object. Both are ordinary empty-store cases.
    ///
    /// A read that *fails* is reported as an error instead, because a caller that
    /// rewrites the whole document has to tell the two apart — a permission or
    /// resource failure says nothing about what the file holds, and treating it as
    /// an empty document silently discards it. Running out of memory while parsing
    /// is such a failure too: it says nothing about the document either. A repeated
    /// key is not, and the last one wins, as it does in Swift's `JSONSerialization`.
    ///
    /// - `node`: The asset to read.
    /// - Returns: The object and the arena owning it, or null when there is none.
    fn readObject(node: *mod.Node) mod.StorageError!?std.json.Parsed(std.json.Value) {
        const data = node.read(.all) catch |err| switch (err) {
            mod.StorageError.NotFound => return null,
            else => return err,
        };
        defer node.allocator.free(data);

        const parsed = std.json.parseFromSlice(std.json.Value, node.allocator, data, .{
            .allocate = .alloc_always,
            .duplicate_field_behavior = .use_last,
        }) catch |err| {
            log.debug("{s}:{d} :: readObject [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            // The one parse failure that says nothing about the bytes: a large,
            // valid document that did not fit is not a missing one, and resetting
            // it would write the new key over every sibling.
            if (err == error.OutOfMemory) return mod.StorageError.OutOfMemory;
            return null;
        };
        if (parsed.value != .object) {
            parsed.deinit();
            return null;
        }
        return parsed;
    }

    /// Encodes any value to byte-stable JSON, sorted keys included.
    ///
    /// The one encoder, so a value written through any entry point produces the
    /// same bytes and re-saving an unchanged value churns no diff.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `value`: The value to encode.
    /// - Returns: The encoded JSON, owned by the caller.
    fn encode(allocator: std.mem.Allocator, value: anytype) ![]u8 {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        return Self.encodeValue(allocator, try Self.toValue(arena.allocator(), value));
    }

    /// Converts a value into the dynamic tree the sorted emitter walks.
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

    /// Serializes a dynamic value with sorted keys and two-space indentation.
    ///
    /// The counterpart to `encode` for a document already parsed into a tree,
    /// which is what a partial write rebuilds.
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

    /// Emits a value, writing object keys in sorted order.
    ///
    /// Exists because `std.json.Stringify` has no sorted-keys option and the value
    /// map preserves insertion order — without this every partial write would
    /// reorder the file.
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

    /// Deep-copies a dynamic value into `allocator`, so it can outlive its parse.
    ///
    /// A partial write reads the document, then edits it; the parse that produced
    /// it is released in between, so the tree has to be moved somewhere that
    /// outlives it.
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

    /// Orders two object keys lexicographically.
    ///
    /// Byte order rather than locale order, because the guarantee is that the same
    /// values reproduce the same bytes anywhere.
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

/// A small `Codable`-shaped value, for exercising the typed entries.
///
/// Two fields of different types, which is the least that shows a round trip
/// preserving both rather than stringifying everything.
const Settings = struct {
    const Self = @This();

    theme: []const u8,
    scale: u32,
};

test "json format round-trips a typed value" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///settings.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.save(&node, Settings{ .theme = "dark", .scale = 2 }));

    const loaded = mod.JsonFormat.load(&node, Settings).?;
    defer loaded.deinit();
    try std.testing.expectEqualStrings("dark", loaded.value.theme);
    try std.testing.expectEqual(2, loaded.value.scale);
}

test "json format output is sorted and indented" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///stable.json");
    defer node.deinit();

    // Declaration order is theme-then-scale; the output must be sorted anyway.
    try std.testing.expect(mod.JsonFormat.save(&node, Settings{ .theme = "dark", .scale = 2 }));

    const data = try node.read(.all);
    defer allocator.free(data);
    try std.testing.expectEqualStrings(
        \\{
        \\  "scale": 2,
        \\  "theme": "dark"
        \\}
    , data);
}

test "json format load returns null for a missing asset" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///absent.json");
    defer node.deinit();

    try std.testing.expectEqual(@as(?std.json.Parsed(Settings), null), mod.JsonFormat.load(&node, Settings));
}

test "json format load returns null for corrupt json" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///corrupt.json");
    defer node.deinit();
    try node.open();
    try node.append("{not json");
    try node.save();

    try std.testing.expectEqual(@as(?std.json.Parsed(Settings), null), mod.JsonFormat.load(&node, Settings));
}

test "json format save reports failure rather than throwing" {
    const allocator = std.testing.allocator;

    // A bundle is read-only, so the write cannot land — and must say so instead
    // of propagating an error into a best-effort API.
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Reference.json");
    defer node.deinit();

    try std.testing.expect(!mod.JsonFormat.save(&node, Settings{ .theme = "dark", .scale = 1 }));
}

test "json format partial keys preserve siblings" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared.json");
    defer node.deinit();

    // Two stores sharing one file, each owning one top-level key.
    try std.testing.expect(mod.JsonFormat.setKey(&node, "editor", Settings{ .theme = "dark", .scale = 2 }));
    try std.testing.expect(mod.JsonFormat.setKey(&node, "viewer", Settings{ .theme = "light", .scale = 1 }));

    const editor = mod.JsonFormat.getKey(&node, "editor", Settings).?;
    defer editor.deinit();
    try std.testing.expectEqualStrings("dark", editor.value.theme);

    const viewer = mod.JsonFormat.getKey(&node, "viewer", Settings).?;
    defer viewer.deinit();
    try std.testing.expectEqualStrings("light", viewer.value.theme);
}

test "json format setKey overwrites only its own key" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///overwrite.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.setKey(&node, "a", Settings{ .theme = "dark", .scale = 2 }));
    try std.testing.expect(mod.JsonFormat.setKey(&node, "b", Settings{ .theme = "light", .scale = 1 }));
    try std.testing.expect(mod.JsonFormat.setKey(&node, "a", Settings{ .theme = "solar", .scale = 3 }));

    const a = mod.JsonFormat.getKey(&node, "a", Settings).?;
    defer a.deinit();
    try std.testing.expectEqualStrings("solar", a.value.theme);

    const b = mod.JsonFormat.getKey(&node, "b", Settings).?;
    defer b.deinit();
    try std.testing.expectEqualStrings("light", b.value.theme);
}

test "json format getKey returns null for an absent key" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///keys.json");
    defer node.deinit();
    try std.testing.expect(mod.JsonFormat.setKey(&node, "present", Settings{ .theme = "dark", .scale = 2 }));

    try std.testing.expectEqual(
        @as(?std.json.Parsed(Settings), null),
        mod.JsonFormat.getKey(&node, "absent", Settings),
    );
}

test "json format setKey resets a corrupt asset rather than failing" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///damaged.json");
    defer node.deinit();
    try node.open();
    try node.append("}{ broken");
    try node.save();

    try std.testing.expect(mod.JsonFormat.setKey(&node, "fresh", Settings{ .theme = "dark", .scale = 2 }));

    const fresh = mod.JsonFormat.getKey(&node, "fresh", Settings).?;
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
    // `setKey` rewrites the whole document off the back of this answer.
    var directory = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a-directory/");
    defer directory.deinit();
    try std.testing.expectError(
        mod.StorageError.NotADirectory,
        mod.JsonFormat.readObject(&directory),
    );
}

test "json format setKey keeps siblings when the asset cannot be read" {
    if (mod.Platform.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var node = try scratch.node("shared.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.setKey(&node, "alpha", Settings{ .theme = "dark", .scale = 1 }));
    try std.testing.expect(mod.JsonFormat.setKey(&node, "beta", Settings{ .theme = "light", .scale = 2 }));

    // Unreadable but still replaceable: the session stages a sibling temp file in
    // a directory that is perfectly writable, so a reset here would land.
    //
    // The handle is opened first and held for the whole test, because a mode-0
    // file cannot be reopened by path — restoring the mode has to go through a
    // descriptor that predates it.
    const path = try scratch.path("shared.json");
    defer allocator.free(path);
    var handle = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only });
    defer handle.close(io);
    try handle.setPermissions(io, .fromMode(0));
    defer handle.setPermissions(io, .fromMode(0o644)) catch {};

    // Running as root defeats the mode, and there is nothing to characterise then.
    if (node.read(.all)) |data| {
        allocator.free(data);
        return error.SkipZigTest;
    } else |_| {}

    // The write is refused rather than resetting the document to just this key.
    try std.testing.expect(!mod.JsonFormat.setKey(&node, "gamma", Settings{ .theme = "solar", .scale = 3 }));

    try handle.setPermissions(io, .fromMode(0o644));

    const alpha = mod.JsonFormat.getKey(&node, "alpha", Settings).?;
    defer alpha.deinit();
    try std.testing.expectEqualStrings("dark", alpha.value.theme);

    const beta = mod.JsonFormat.getKey(&node, "beta", Settings).?;
    defer beta.deinit();
    try std.testing.expectEqualStrings("light", beta.value.theme);

    try std.testing.expectEqual(
        @as(?std.json.Parsed(Settings), null),
        mod.JsonFormat.getKey(&node, "gamma", Settings),
    );
}

test "json format setKey output stays byte-stable across rewrites" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///churn.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.setKey(&node, "zulu", Settings{ .theme = "dark", .scale = 1 }));
    try std.testing.expect(mod.JsonFormat.setKey(&node, "alpha", Settings{ .theme = "dark", .scale = 1 }));
    const first = try node.read(.all);
    defer allocator.free(first);

    // Rewriting the same values must reproduce the same bytes, whatever order the
    // keys were introduced in — otherwise every save churns the diff.
    try std.testing.expect(mod.JsonFormat.setKey(&node, "zulu", Settings{ .theme = "dark", .scale = 1 }));
    const second = try node.read(.all);
    defer allocator.free(second);

    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.find(u8, first, "alpha").? < std.mem.find(u8, first, "zulu").?);
}

test "json format works over the file backend" {
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var node = try scratch.node("settings.json");
    defer node.deinit();

    // The format layer is backend-agnostic: identical calls, different scheme.
    try std.testing.expect(mod.JsonFormat.setKey(&node, "editor", Settings{ .theme = "dark", .scale = 4 }));

    const loaded = mod.JsonFormat.getKey(&node, "editor", Settings).?;
    defer loaded.deinit();
    try std.testing.expectEqual(4, loaded.value.scale);
}

test "json data api round-trips a document" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json-data/doc.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.saveData(&node, "{\"b\":2,\"a\":1}"));

    const data = mod.JsonFormat.loadData(&node).?;
    defer allocator.free(data);
    // Normalised on the way in, so the caller's encoder cannot change what lands.
    try std.testing.expectEqualStrings("{\n  \"a\": 1,\n  \"b\": 2\n}", data);
}

test "json data api agrees with the typed api" {
    const allocator = std.testing.allocator;
    var typed = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json-data/typed.json");
    defer typed.deinit();
    var raw = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json-data/raw.json");
    defer raw.deinit();

    // The two entries exist so a caller with its own encoder reaches the same
    // rules; byte-identical output is what "the same rules" has to mean.
    try std.testing.expect(mod.JsonFormat.save(&typed, Settings{ .theme = "dark", .scale = 2 }));
    try std.testing.expect(mod.JsonFormat.saveData(&raw, "{\"scale\":2,\"theme\":\"dark\"}"));

    const from_typed = try typed.read(.all);
    defer allocator.free(from_typed);
    const from_data = try raw.read(.all);
    defer allocator.free(from_data);
    try std.testing.expectEqualStrings(from_typed, from_data);
}

test "json data api resolves a missing or corrupt document to null" {
    const allocator = std.testing.allocator;
    var absent = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json-data/absent.json");
    defer absent.deinit();
    try std.testing.expectEqual(@as(?[]u8, null), mod.JsonFormat.loadData(&absent));

    var corrupt = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json-data/corrupt.json");
    defer corrupt.deinit();
    try corrupt.open();
    try corrupt.append("not json at all");
    try corrupt.save();
    // Best-effort: a document that cannot be parsed is a miss, not a payload.
    try std.testing.expectEqual(@as(?[]u8, null), mod.JsonFormat.loadData(&corrupt));
}

test "json data api refuses a value that is not json" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json-data/reject.json");
    defer node.deinit();

    try std.testing.expect(!mod.JsonFormat.saveData(&node, "{oops"));
    try std.testing.expect(!mod.JsonFormat.setKeyData(&node, "k", "{oops"));
    // Nothing was written, so the asset is still absent rather than half-formed.
    try std.testing.expect(!try node.exists());
}

test "json data api preserves siblings and reads one key back" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json-data/shared.json");
    defer node.deinit();

    try std.testing.expect(mod.JsonFormat.setKeyData(&node, "editor", "{\"theme\":\"dark\"}"));
    try std.testing.expect(mod.JsonFormat.setKeyData(&node, "viewer", "{\"theme\":\"light\"}"));

    const editor = mod.JsonFormat.getKeyData(&node, "editor").?;
    defer allocator.free(editor);
    try std.testing.expectEqualStrings("{\n  \"theme\": \"dark\"\n}", editor);

    try std.testing.expectEqual(@as(?[]u8, null), mod.JsonFormat.getKeyData(&node, "absent"));
}

/// An allocator that refuses exactly one allocation and then carries on.
///
/// `std.testing.FailingAllocator` keeps failing once it has started, which hides
/// the case that matters here: a parse that runs out of memory followed by a much
/// smaller write that would succeed.
const FailOnce = struct {
    const Self = @This();

    /// Where every allocation but the targeted one comes from.
    backing: std.mem.Allocator,
    /// The allocation to refuse, counting from zero.
    target: usize,
    /// How many allocations have been asked for so far.
    index: usize = 0,

    /// Hands back the allocator interface over this state.
    ///
    /// - Returns: The allocator.
    fn allocator(self: *Self) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = Self.alloc,
            .resize = Self.resize,
            .remap = Self.remap,
            .free = Self.free,
        } };
    }

    /// Allocates from the backing allocator, except for the one targeted call.
    ///
    /// - `context`: This state.
    /// - `len`: Bytes wanted.
    /// - `alignment`: Alignment wanted.
    /// - `ret_addr`: The caller's return address.
    /// - Returns: The memory, or null for the targeted call.
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(context));
        defer self.index += 1;
        if (self.index == self.target) return null;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    /// Resizes through the backing allocator.
    ///
    /// - `context`: This state.
    /// - `memory`: The allocation to resize.
    /// - `alignment`: Its alignment.
    /// - `new_len`: The length wanted.
    /// - `ret_addr`: The caller's return address.
    /// - Returns: Whether it was resized in place.
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    /// Remaps through the backing allocator.
    ///
    /// - `context`: This state.
    /// - `memory`: The allocation to remap.
    /// - `alignment`: Its alignment.
    /// - `new_len`: The length wanted.
    /// - `ret_addr`: The caller's return address.
    /// - Returns: The new address, or null when it cannot move.
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    /// Frees through the backing allocator.
    ///
    /// - `context`: This state.
    /// - `memory`: The allocation to free.
    /// - `alignment`: Its alignment.
    /// - `ret_addr`: The caller's return address.
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "json format setKey never drops a sibling, wherever an allocation fails" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var seed = try mod.Node.init(allocator, io, .{ .block = .empty }, "memory:///json/failing.json");
    defer seed.deinit();
    try std.testing.expect(mod.JsonFormat.saveData(&seed, "{\"a\":[1,2,3,4,5,6,7,8],\"b\":{\"x\":\"y\"}}"));

    // Every allocation point in turn: a parse that ran out of memory is not an
    // absent document, so it must refuse the write rather than reset the file to
    // the one key being set.
    var target: usize = 0;
    while (target < 128) : (target += 1) {
        var failing: FailOnce = .{ .backing = allocator, .target = target };
        var node = mod.Node.init(failing.allocator(), io, .{ .block = .empty }, "memory:///json/failing.json") catch continue;
        defer node.deinit();
        _ = mod.JsonFormat.setKey(&node, "c", @as(i64, 3));

        const document = mod.JsonFormat.loadData(&seed) orelse return error.TestUnexpectedResult;
        defer allocator.free(document);
        try std.testing.expect(std.mem.find(u8, document, "\"a\"") != null);
        try std.testing.expect(std.mem.find(u8, document, "\"b\"") != null);
    }
}

test "json format keeps siblings of a document repeating a key" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json/repeated.json");
    defer node.deinit();
    try node.open();
    try node.append("{\"a\":1,\"a\":2,\"b\":3}");
    try node.save();

    try std.testing.expect(mod.JsonFormat.setKey(&node, "c", @as(i64, 4)));

    // The last of the repeated key wins, as it does in Swift.
    const a = mod.JsonFormat.getKey(&node, "a", i64).?;
    defer a.deinit();
    try std.testing.expectEqual(@as(i64, 2), a.value);
    const b = mod.JsonFormat.getKey(&node, "b", i64).?;
    defer b.deinit();
    try std.testing.expectEqual(@as(i64, 3), b.value);
}

test "json format reads a value carrying fields it does not know" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///json/newer.json");
    defer node.deinit();

    // Written by a newer build with a field this one has never heard of.
    try std.testing.expect(mod.JsonFormat.saveData(&node, "{\"editor\":{\"theme\":\"dark\",\"scale\":2,\"ligatures\":true}}"));

    const whole = mod.JsonFormat.load(&node, struct { editor: Settings }).?;
    defer whole.deinit();
    try std.testing.expectEqualStrings("dark", whole.value.editor.theme);

    const editor = mod.JsonFormat.getKey(&node, "editor", Settings).?;
    defer editor.deinit();
    try std.testing.expectEqual(@as(u32, 2), editor.value.scale);
}
