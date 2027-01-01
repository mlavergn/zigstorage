const std = @import("std");
const log = std.log.scoped(.zigstorage_zon_format);
const mod = @import("module.zig");

/// One ZON value as a document spells it: a top-level field, or a whole
/// document's root (whose name is empty).
const ZonField = struct {
    const Self = @This();

    /// The field's name, decoded (`@"a b"` is `a b`).
    name: []const u8,

    /// The value from its first token to the end of its last, so no comment
    /// before or after it comes along.
    text: []const u8,

    /// The value's node, for a typed decode.
    node: std.zig.Zoir.Node.Index,

    /// Whether `text` ends in a multiline string line, which runs to the end
    /// of its line and would take any comma written after it as content.
    multiline: bool,

    /// Orders two fields by name, in byte order.
    ///
    /// - `left`: The first field.
    /// - `right`: The second field.
    /// - Returns: Whether `left` orders before `right`.
    fn lessThan(_: void, left: Self, right: Self) bool {
        return std.mem.order(u8, left.name, right.name) == .lt;
    }
};

/// A ZON document parsed whole: its source, syntax tree, intermediate
/// representation, root value and, where that root is a struct, its
/// top-level fields.
///
/// The one parse every entry goes through, so validating, loading and
/// merging can never disagree about what is valid ZON (string escapes
/// included). The value text of each field is sliced from the source, so a
/// partial write can carry every sibling over byte for byte without a dynamic
/// value tree, which ZON (unlike `std.json.Value`) does not have.
const ZonDocument = struct {
    const Self = @This();

    /// Allocator of everything the document holds.
    allocator: std.mem.Allocator,

    /// A copy of the parsed text, which the tree and every field's text borrow.
    source: [:0]const u8,

    /// The syntax tree.
    ast: std.zig.Ast,

    /// The intermediate representation the typed decoder reads.
    zoir: std.zig.Zoir,

    /// The root value, with an empty name.
    root: ZonField,

    /// The top-level fields in document order; null when the root is not a
    /// struct, empty for `.{}`.
    fields: ?[]ZonField,

    /// Parses `data` as one ZON value.
    ///
    /// - `allocator`: Allocates the source copy, the tree, the representation,
    ///   and the fields.
    /// - `data`: The document.
    /// - Returns: The document, or null when it is not valid ZON.
    fn parse(allocator: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?Self {
        return Self.build(allocator, data) catch |err| switch (err) {
            error.NotZon => null,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// Releases everything the document holds.
    ///
    /// - `self`: The document.
    fn deinit(self: *Self) void {
        if (self.fields) |fields| {
            self.allocator.free(fields);
        }
        self.zoir.deinit(self.allocator);
        self.ast.deinit(self.allocator);
        self.allocator.free(self.source);
    }

    /// The top-level field named `name`.
    ///
    /// - `self`: The document.
    /// - `name`: The field's decoded name.
    /// - Returns: The field, or null when the document has none of that name.
    fn find(self: *const Self, name: []const u8) ?ZonField {
        for (self.fields orelse &.{}) |each| {
            if (std.mem.eql(u8, each.name, name)) {
                return each;
            }
        }
        return null;
    }

    /// Parses `data`, reporting invalid ZON as an error so that every exit
    /// shares one set of `errdefer`s.
    ///
    /// - `allocator`: Allocates everything the document holds.
    /// - `data`: The document.
    /// - Returns: The document; `NotZon` when `data` is not valid ZON.
    fn build(allocator: std.mem.Allocator, data: []const u8) error{ OutOfMemory, NotZon }!Self {
        const source = try allocator.dupeSentinel(u8, data, 0);
        errdefer allocator.free(source);
        var ast = try std.zig.Ast.parse(allocator, source, .{ .mode = .zon });
        errdefer ast.deinit(allocator);
        if (ast.errors.len > 0) {
            return error.NotZon;
        }
        var zoir = try std.zig.ZonGen.generate(allocator, ast, .{});
        errdefer zoir.deinit(allocator);
        if (zoir.hasCompileErrors()) {
            return error.NotZon;
        }
        const fields: ?[]ZonField = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
            .empty_literal => &.{},
            .struct_literal => |literal| blk: {
                const list = try allocator.alloc(ZonField, literal.names.len);
                for (list, literal.names, 0..) |*field, name, at| {
                    field.* = Self.spell(&ast, &zoir, name.get(&zoir), literal.vals.at(@intCast(at)));
                }
                break :blk list;
            },
            else => null,
        };
        return Self{
            .allocator = allocator,
            .source = source,
            .ast = ast,
            .zoir = zoir,
            .root = Self.spell(&ast, &zoir, "", .root),
            .fields = fields,
        };
    }

    /// A value as the document spells it.
    ///
    /// - `ast`: The tree.
    /// - `zoir`: The representation.
    /// - `name`: The value's field name.
    /// - `node`: The value's node.
    /// - Returns: The value, its text borrowed from the tree's source.
    fn spell(ast: *const std.zig.Ast, zoir: *const std.zig.Zoir, name: []const u8, node: std.zig.Zoir.Node.Index) ZonField {
        const ast_node = node.getAstNode(zoir);
        const first = ast.firstToken(ast_node);
        const last = ast.lastToken(ast_node);
        const end = ast.tokenStart(last) + ast.tokenSlice(last).len;
        return ZonField{
            .name = name,
            .text = ast.source[ast.tokenStart(first)..end],
            .node = node,
            .multiline = ast.tokenTag(last) == .multiline_string_literal_line,
        };
    }
};

/// Builds the type `ZonFormat.Parsed(T)` names: a decoded value and the arena
/// that owns it.
///
/// At file level rather than inside `ZonFormat`, so the struct it returns can
/// name itself `Self`.
///
/// - `T`: The decoded type.
/// - Returns: The result type.
fn ZonParsed(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Owns `value` and everything it points to.
        arena: *std.heap.ArenaAllocator,

        /// The decoded value.
        value: T,

        /// Releases the value.
        ///
        /// - `self`: The result.
        pub fn deinit(self: *const Self) void {
            const child = self.arena.child_allocator;
            self.arena.deinit();
            child.destroy(self.arena);
        }
    };
}

/// ZON persistence over the byte layer, beside `JsonFormat`.
///
/// The same shape and rules as `JsonFormat`, so a caller moves between the two
/// by name: it sits on top of a `Node` (any scheme), it is best-effort (a
/// missing, unreadable, or undecodable asset resolves to null and a failed write
/// returns false, the reason logged), every write replaces the asset atomically
/// and is fsynced, a typed read ignores fields it does not know and fills the
/// ones it lacks from their defaults, and `setKey` refuses to write a document it
/// could not read but resets one that is absent or not a ZON struct.
///
/// Output is Zig's own style: four-space indentation, a trailing comma on each
/// wrapped field, and a final newline. A typed `save` writes fields in
/// declaration order (deterministic already); `setKey` writes the top-level
/// fields sorted by name and carries each sibling's text over as it was, so
/// rewriting the same values reproduces the same bytes. Comments and blank lines
/// between top-level fields are not kept by a partial write.
///
/// A partial write never leaves a document the next one would reset: a key ZON
/// cannot spell (empty, or holding a NUL byte) is refused, and the merged
/// document is parsed back before it is written. A duplicated field makes a
/// document invalid ZON, so unlike `JsonFormat` it is reset rather than read
/// last-wins.
///
/// ZON has no dynamic value tree, so the `*Data` entries take and return ZON
/// text and only validate it: unlike JSON's, they do not re-serialize it.
pub const ZonFormat = struct {
    const Self = @This();

    /// The format this type implements.
    pub const format: mod.Format = .zon;

    /// A decoded value and the arena that owns it, as `std.json.Parsed` is for
    /// `JsonFormat`.
    ///
    /// - `T`: The decoded type.
    /// - Returns: The result type.
    pub fn Parsed(comptime T: type) type {
        return ZonParsed(T);
    }

    /// Decodes the whole asset as `T`, or null when it is absent, unreadable, or
    /// does not decode.
    ///
    /// The result owns an arena and **must** be `deinit`ed.
    ///
    /// - `node`: The asset to decode.
    /// - `T`: The type to decode into.
    /// - Returns: The value and the arena owning it, or null when it cannot be read.
    pub fn load(node: *mod.Node, comptime T: type) ?Parsed(T) {
        const data = node.read(.all) catch |err| {
            log.debug("{s}:{d} :: load read [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return null;
        };
        defer node.allocator.free(data);
        // Scratch only: the decoder copies every string it hands back into the arena.
        const source = node.allocator.dupeSentinel(u8, data, 0) catch |err| {
            log.debug("{s}:{d} :: load copy [{s}] [{t}]", .{ @src().file, @src().line, node.path(), err });
            return null;
        };
        defer node.allocator.free(source);

        const result = Self.newResult(T, node.allocator) catch |err| {
            log.debug("{s}:{d} :: load arena [{s}] [{t}]", .{ @src().file, @src().line, node.path(), err });
            return null;
        };
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const value = std.zon.parse.fromSlice(T, .{
            .gpa = node.allocator,
            .arena = result.arena.allocator(),
            .source = source,
            .diagnostics = &diagnostics,
            // As `JsonFormat`: a field a newer writer added is not a reason to
            // read the whole value as absent, and so overwrite it with defaults.
            .ignore_unknown_fields = true,
        }) catch |err| {
            log.debug("{s}:{d} :: load decode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            result.deinit();
            return null;
        };
        return Parsed(T){ .arena = result.arena, .value = value };
    }

    /// Encodes `value` as the asset's whole body.
    ///
    /// Replaces the document outright, so any field it previously held is gone;
    /// `setKey` is what preserves siblings. Reports whether the write landed. The
    /// write is always fsynced.
    ///
    /// - `node`: The asset to write.
    /// - `value`: The value to encode.
    /// - Returns: Whether the write landed.
    pub fn save(node: *mod.Node, value: anytype) bool {
        const data = Self.encode(node.allocator, value, 0) catch |err| {
            log.debug("{s}:{d} :: save encode [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        defer node.allocator.free(data);

        node.replaceWith(&.{data}) catch |err| {
            log.debug("{s}:{d} :: save write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// Decodes the value stored under top-level field `key`.
    ///
    /// Best-effort, as `JsonFormat.getKey`: an absent or unreadable asset, a
    /// document that is not a ZON struct, a missing field, and a value that will
    /// not decode as `T` all resolve to null. The result owns its own arena.
    ///
    /// - `node`: The asset to decode from.
    /// - `key`: The top-level field whose value is decoded.
    /// - `T`: The type to decode into.
    /// - Returns: The value and the arena owning it, or null when the field cannot be read.
    pub fn getKey(node: *mod.Node, key: []const u8, comptime T: type) ?Parsed(T) {
        // A read failure is indistinguishable from a miss to this caller: nothing
        // is written either way, so both resolve to null.
        var document = (Self.readDocument(node) catch |err| {
            log.debug("{s}:{d} :: getKey read [{s}] [{t}]", .{ @src().file, @src().line, node.path(), err });
            return null;
        }) orelse return null;
        defer document.deinit();
        const found = document.find(key) orelse return null;

        const result = Self.newResult(T, node.allocator) catch |err| {
            log.debug("{s}:{d} :: getKey arena [{s}] [{t}]", .{ @src().file, @src().line, node.path(), err });
            return null;
        };
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const value = std.zon.parse.fromZoir(T, .{
            .arena = result.arena.allocator(),
            .ast = &document.ast,
            .zoir = &document.zoir,
            .node = found.node,
            .diagnostics = &diagnostics,
            .ignore_unknown_fields = true,
        }) catch |err| {
            log.debug("{s}:{d} :: getKey [{s}] in [{s}] [{t}]", .{
                @src().file, @src().line, key, node.path(), err,
            });
            result.deinit();
            return null;
        };
        return Parsed(T){ .arena = result.arena, .value = value };
    }

    /// Sets top-level field `key` to `value`, preserving every sibling field.
    ///
    /// Reports whether the write landed. Last-write-wins, as `JsonFormat.setKey`;
    /// the write is always fsynced. An absent asset, or one that is not a ZON
    /// struct, is reset; one that could not be *read* refuses the write, since
    /// this rewrites the whole document. A key ZON cannot spell (empty, or
    /// holding a NUL byte) is refused.
    ///
    /// - `node`: The asset to update.
    /// - `key`: The top-level field to set.
    /// - `value`: The value to encode.
    /// - Returns: Whether the write landed.
    pub fn setKey(node: *mod.Node, key: []const u8, value: anytype) bool {
        const text = Self.encode(node.allocator, value, 1) catch |err| {
            log.debug("{s}:{d} :: setKey encode [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
            return false;
        };
        defer node.allocator.free(text);
        // `encode` ends the document with a newline; a field's value has none,
        // and the serializer never writes a multiline string.
        return Self.merge("setKey", node, .{
            .name = key,
            .text = text[0 .. text.len - 1],
            .node = .root,
            .multiline = false,
        });
    }

    // -------------------------------------------------------------------------
    // The same four operations over ZON text

    /// Reads the stored document as ZON text.
    ///
    /// Best-effort, exactly like `load`: absent, unreadable, and malformed all
    /// resolve to null.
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
        // Validated before it is handed back: a corrupt document is a miss.
        if (!(Self.isZon(node.allocator, data, false) catch false)) {
            log.debug("{s}:{d} :: loadData decode [{s}]", .{ @src().file, @src().line, node.path() });
            node.allocator.free(data);
            return null;
        }
        return data;
    }

    /// Stores `data` as the whole document, atomically, once it parses as ZON.
    ///
    /// Stored as given, with a final newline added when it has none: ZON has no
    /// dynamic tree to re-serialize it through.
    ///
    /// - `node`: The asset to replace.
    /// - `data`: The document to store.
    /// - Returns: Whether the document was stored.
    pub fn saveData(node: *mod.Node, data: []const u8) bool {
        if (!(Self.isZon(node.allocator, data, false) catch false)) {
            log.debug("{s}:{d} :: saveData decode [{s}]", .{ @src().file, @src().line, node.path() });
            return false;
        }
        const newline = data.len == 0 or data[data.len - 1] != '\n';
        const parts: []const []const u8 = if (newline) &.{ data, "\n" } else &.{data};
        node.replaceWith(parts) catch |err| {
            log.debug("{s}:{d} :: saveData write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// Reads one top-level field's value as ZON text, as the document spells it.
    ///
    /// - `node`: The asset holding the document.
    /// - `key`: The top-level field to read.
    /// - Returns: The field's value, owned by the caller, or null.
    pub fn getKeyData(node: *mod.Node, key: []const u8) ?[]u8 {
        var document = (Self.readDocument(node) catch |err| {
            log.debug("{s}:{d} :: getKeyData read [{s}] [{t}]", .{ @src().file, @src().line, node.path(), err });
            return null;
        }) orelse return null;
        defer document.deinit();
        const found = document.find(key) orelse return null;
        return node.allocator.dupe(u8, found.text) catch |err| {
            log.debug("{s}:{d} :: getKeyData copy [{s}] [{t}]", .{ @src().file, @src().line, key, err });
            return null;
        };
    }

    /// Merges `data` in under `key`, leaving every sibling field untouched.
    ///
    /// Refuses `data` that is not a ZON value, and refuses to write on the same
    /// terms as `setKey`. A comment before or after the value is dropped.
    ///
    /// - `node`: The asset holding the document.
    /// - `key`: The top-level field to write.
    /// - `data`: The field's new value, as ZON.
    /// - Returns: Whether the document was rewritten.
    pub fn setKeyData(node: *mod.Node, key: []const u8, data: []const u8) bool {
        // Inserted as it spans from its first token to its last: a trailing line
        // comment carried along would swallow the comma written after it.
        const parsed = ZonDocument.parse(node.allocator, data) catch |err| {
            log.debug("{s}:{d} :: setKeyData parse [{s}] [{t}]", .{ @src().file, @src().line, key, err });
            return false;
        };
        var value = parsed orelse {
            log.debug("{s}:{d} :: setKeyData decode [{s}]", .{ @src().file, @src().line, key });
            return false;
        };
        defer value.deinit();
        var field = value.root;
        field.name = key;
        return Self.merge("setKeyData", node, field);
    }

    /// An empty result: its arena, made on `allocator`.
    ///
    /// - `T`: The decoded type.
    /// - `allocator`: The arena's backing allocator.
    /// - Returns: The result with an undefined value; propagates allocation failure.
    fn newResult(comptime T: type, allocator: std.mem.Allocator) error{OutOfMemory}!Parsed(T) {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(allocator);
        return Parsed(T){ .arena = arena, .value = undefined };
    }

    /// Rewrites the document with `field` set, siblings carried over.
    ///
    /// - `entry`: The public entry merging, which names it in the log.
    /// - `node`: The asset to update.
    /// - `field`: The top-level field to set, its value laid out for the first
    ///   indentation level.
    /// - Returns: Whether the write landed.
    fn merge(comptime entry: []const u8, node: *mod.Node, field: ZonField) bool {
        const allocator = node.allocator;
        if (field.name.len == 0 or std.mem.findScalar(u8, field.name, 0) != null) {
            log.debug("{s}:{d} :: " ++ entry ++ " key [{s}] cannot name a ZON field", .{
                @src().file, @src().line, field.name,
            });
            return false;
        }
        var document = Self.readDocument(node) catch |err| {
            log.debug("{s}:{d} :: " ++ entry ++ " read [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        defer if (document) |*held| {
            held.deinit();
        };

        const kept: []const ZonField = if (document) |held| held.fields orelse &.{} else &.{};
        var fields: std.ArrayList(ZonField) = .empty;
        defer fields.deinit(allocator);
        fields.ensureTotalCapacity(allocator, kept.len + 1) catch |err| {
            log.debug("{s}:{d} :: " ++ entry ++ " fields [{s}] [{t}]", .{ @src().file, @src().line, field.name, err });
            return false;
        };
        for (kept) |each| {
            if (!std.mem.eql(u8, each.name, field.name)) {
                fields.appendAssumeCapacity(each);
            }
        }
        fields.appendAssumeCapacity(field);
        std.mem.sort(ZonField, fields.items, {}, ZonField.lessThan);

        const out = Self.writeFields(allocator, fields.items) catch |err| {
            log.debug("{s}:{d} :: " ++ entry ++ " serialize [{s}] [{t}]", .{
                @src().file, @src().line, field.name, err,
            });
            return false;
        };
        defer allocator.free(out);
        // Every field is spelled to be safe; this parse is what guarantees it, since
        // a document written invalid is reset, siblings and all, by the next write.
        if (!(Self.isZon(allocator, out, true) catch false)) {
            log.debug("{s}:{d} :: " ++ entry ++ " [{s}] would not parse back", .{
                @src().file, @src().line, field.name,
            });
            return false;
        }

        node.replaceWith(&.{out}) catch |err| {
            log.debug("{s}:{d} :: " ++ entry ++ " write [{s}] [{t}]", .{
                @src().file, @src().line, node.path(), err,
            });
            return false;
        };
        return true;
    }

    /// A ZON struct of `fields`, each value written as its text.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `fields`: The fields, in the order written.
    /// - Returns: The document, owned by the caller.
    fn writeFields(allocator: std.mem.Allocator, fields: []const ZonField) ![]u8 {
        var output: std.Io.Writer.Allocating = .init(allocator);
        errdefer output.deinit();
        var serializer: std.zon.Serializer = .{ .writer = &output.writer };
        var container = try serializer.beginStruct(.{ .whitespace_style = .{ .wrap = true } });
        for (fields) |each| {
            try container.fieldPrefix(each.name);
            try output.writer.writeAll(each.text);
            // The comma that follows goes on a line of its own, as `zig fmt` puts
            // it, or it would join the string.
            if (each.multiline) {
                try output.writer.writeAll("\n    ");
            }
        }
        try container.end();
        try output.writer.writeByte('\n');
        return output.toOwnedSlice();
    }

    /// Reads the asset as a ZON struct.
    ///
    /// Null means "no document to build on": the asset is absent, or holds
    /// something that is not a ZON struct. A read that *fails* is an error, as in
    /// `JsonFormat`, so a whole-document rewrite never drops siblings it could not
    /// see; running out of memory while parsing is such a failure too.
    ///
    /// - `node`: The asset to read.
    /// - Returns: The document, owned by the caller, or null when there is none.
    fn readDocument(node: *mod.Node) mod.StorageError!?ZonDocument {
        const data = node.read(.all) catch |err| switch (err) {
            mod.StorageError.NotFound => return null,
            else => return err,
        };
        defer node.allocator.free(data);
        var document = (ZonDocument.parse(node.allocator, data) catch return mod.StorageError.OutOfMemory) orelse {
            log.debug("{s}:{d} :: readDocument [{s}] not ZON", .{ @src().file, @src().line, node.path() });
            return null;
        };
        if (document.fields == null) {
            log.debug("{s}:{d} :: readDocument [{s}] not a ZON struct", .{ @src().file, @src().line, node.path() });
            document.deinit();
            return null;
        }
        return document;
    }

    /// Whether `data` is one valid ZON value.
    ///
    /// - `allocator`: Scratch allocator.
    /// - `data`: The text.
    /// - `require_struct`: Whether the value must also be a struct.
    /// - Returns: Whether it parses (as a struct, if required); propagates
    ///   allocation failure.
    fn isZon(allocator: std.mem.Allocator, data: []const u8, require_struct: bool) error{OutOfMemory}!bool {
        var document = (try ZonDocument.parse(allocator, data)) orelse return false;
        defer document.deinit();
        return !require_struct or document.fields != null;
    }

    /// Encodes a value as ZON in Zig's style, with a final newline.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `value`: The value to encode.
    /// - `indent_level`: The indentation level the value starts at (1 for a
    ///   top-level field's value).
    /// - Returns: The encoded ZON, owned by the caller.
    fn encode(allocator: std.mem.Allocator, value: anytype, indent_level: u8) ![]u8 {
        var output: std.Io.Writer.Allocating = .init(allocator);
        errdefer output.deinit();
        var serializer: std.zon.Serializer = .{ .writer = &output.writer, .indent_level = indent_level };
        try serializer.value(value, .{});
        try output.writer.writeByte('\n');
        return output.toOwnedSlice();
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// A small settings value, for exercising the typed entries.
const Settings = struct {
    const Self = @This();

    theme: []const u8,
    scale: u32,
};

/// A value whose every field has a default, for reads that fill what is missing.
const Defaults = struct {
    const Self = @This();

    wrap: bool = false,
    ignore_space: bool = false,
    width: u32 = 80,
};

test "zon format round-trips a typed value" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///settings.zon");
    defer node.deinit();

    try std.testing.expect(mod.ZonFormat.save(&node, Settings{ .theme = "dark", .scale = 2 }));

    const loaded = mod.ZonFormat.load(&node, Settings).?;
    defer loaded.deinit();
    try std.testing.expectEqualStrings("dark", loaded.value.theme);
    try std.testing.expectEqual(2, loaded.value.scale);
}

test "zon format writes Zig's style with a final newline" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///style.zon");
    defer node.deinit();

    try std.testing.expect(mod.ZonFormat.save(&node, struct { theme: []const u8, scale: u32, dark: bool }{ .theme = "dark", .scale = 2, .dark = true }));
    const data = try node.read(.all);
    defer allocator.free(data);
    try std.testing.expectEqualStrings(
        \\.{
        \\    .theme = "dark",
        \\    .scale = 2,
        \\    .dark = true,
        \\}
        \\
    , data);
}

test "zon format fills missing fields from defaults and ignores unknown ones" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///partial.zon");
    defer node.deinit();
    try std.testing.expect(mod.ZonFormat.saveData(&node, ".{ .wrap = true, .newer = \"x\" }"));

    const loaded = mod.ZonFormat.load(&node, Defaults).?;
    defer loaded.deinit();
    try std.testing.expect(loaded.value.wrap);
    try std.testing.expect(!loaded.value.ignore_space);
    try std.testing.expectEqual(80, loaded.value.width);
}

test "zon format load returns null for a missing or corrupt asset" {
    const allocator = std.testing.allocator;
    var absent = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///absent.zon");
    defer absent.deinit();
    try std.testing.expect(mod.ZonFormat.load(&absent, Settings) == null);

    var corrupt = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///corrupt.zon");
    defer corrupt.deinit();
    try corrupt.open();
    try corrupt.append(".{ .theme = ");
    try corrupt.save();
    try std.testing.expect(mod.ZonFormat.load(&corrupt, Settings) == null);
    try std.testing.expect(mod.ZonFormat.getKey(&corrupt, "theme", []const u8) == null);
    try std.testing.expectEqual(@as(?[]u8, null), mod.ZonFormat.loadData(&corrupt));
}

test "zon format save reports failure rather than throwing" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Reference.zon");
    defer node.deinit();
    try std.testing.expect(!mod.ZonFormat.save(&node, Settings{ .theme = "dark", .scale = 1 }));
}

test "zon format partial keys preserve siblings, sorted and byte-stable" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared.zon");
    defer node.deinit();

    try std.testing.expect(mod.ZonFormat.setKey(&node, "viewer", Settings{ .theme = "light", .scale = 1 }));
    try std.testing.expect(mod.ZonFormat.setKey(&node, "editor", Defaults{ .wrap = true }));
    const first = try node.read(.all);
    defer allocator.free(first);
    try std.testing.expectEqualStrings(
        \\.{
        \\    .editor = .{
        \\        .wrap = true,
        \\        .ignore_space = false,
        \\        .width = 80,
        \\    },
        \\    .viewer = .{ .theme = "light", .scale = 1 },
        \\}
        \\
    , first);

    // Rewriting a value reproduces the bytes, and only its own field changes.
    try std.testing.expect(mod.ZonFormat.setKey(&node, "viewer", Settings{ .theme = "light", .scale = 1 }));
    const second = try node.read(.all);
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);

    const editor = mod.ZonFormat.getKey(&node, "editor", Defaults).?;
    defer editor.deinit();
    try std.testing.expect(editor.value.wrap);
    const viewer = mod.ZonFormat.getKey(&node, "viewer", Settings).?;
    defer viewer.deinit();
    try std.testing.expectEqualStrings("light", viewer.value.theme);
    try std.testing.expect(mod.ZonFormat.getKey(&node, "absent", Settings) == null);
}

test "zon format setKey resets a corrupt asset rather than failing" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///damaged.zon");
    defer node.deinit();
    try node.open();
    try node.append("}{ broken");
    try node.save();

    try std.testing.expect(mod.ZonFormat.setKey(&node, "fresh", @as(u32, 7)));
    const fresh = mod.ZonFormat.getKey(&node, "fresh", u32).?;
    defer fresh.deinit();
    try std.testing.expectEqual(7, fresh.value);
}

test "zon format tells an absent asset from an unreadable one" {
    const allocator = std.testing.allocator;
    var absent = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///nothing.zon");
    defer absent.deinit();
    try std.testing.expect(try mod.ZonFormat.readDocument(&absent) == null);

    var directory = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a-directory/");
    defer directory.deinit();
    try std.testing.expectError(mod.StorageError.NotADirectory, mod.ZonFormat.readDocument(&directory));
}

test "zon data api validates, reads one key back and keeps siblings" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///zon-data/shared.zon");
    defer node.deinit();

    try std.testing.expect(!mod.ZonFormat.saveData(&node, ".{ oops"));
    try std.testing.expect(!mod.ZonFormat.setKeyData(&node, "k", ".{ oops"));
    // Nothing was written, so the asset is still absent rather than half-formed.
    try std.testing.expect(!try node.exists());

    try std.testing.expect(mod.ZonFormat.setKeyData(&node, "editor", ".{ .theme = \"dark\" }"));
    try std.testing.expect(mod.ZonFormat.setKeyData(&node, "count", "3"));
    const editor = mod.ZonFormat.getKeyData(&node, "editor").?;
    defer allocator.free(editor);
    try std.testing.expectEqualStrings(".{ .theme = \"dark\" }", editor);

    const whole = mod.ZonFormat.loadData(&node).?;
    defer allocator.free(whole);
    try std.testing.expectEqualStrings(".{\n    .count = 3,\n    .editor = .{ .theme = \"dark\" },\n}\n", whole);
    try std.testing.expectEqual(@as(?[]u8, null), mod.ZonFormat.getKeyData(&node, "absent"));
}

test "zon format refuses a key ZON cannot spell and keeps the siblings" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///zon-keys/shared.zon");
    defer node.deinit();
    try std.testing.expect(mod.ZonFormat.setKey(&node, "sibling", @as(u32, 1)));

    try std.testing.expect(!mod.ZonFormat.setKey(&node, "", @as(u32, 2)));
    try std.testing.expect(!mod.ZonFormat.setKey(&node, "a\x00b", @as(u32, 2)));
    try std.testing.expect(!mod.ZonFormat.setKeyData(&node, "", "2"));
    // A key that needs quoting is still a key.
    try std.testing.expect(mod.ZonFormat.setKey(&node, "a b", @as(u32, 3)));

    try std.testing.expect(mod.ZonFormat.setKey(&node, "other", @as(u32, 4)));
    const sibling = mod.ZonFormat.getKey(&node, "sibling", u32).?;
    defer sibling.deinit();
    try std.testing.expectEqual(1, sibling.value);
    const quoted = mod.ZonFormat.getKey(&node, "a b", u32).?;
    defer quoted.deinit();
    try std.testing.expectEqual(3, quoted.value);
}

test "zon format setKeyData drops a comment that would swallow the comma" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///zon-comment/shared.zon");
    defer node.deinit();
    try std.testing.expect(mod.ZonFormat.setKey(&node, "b", @as(u32, 2)));

    // `a` sorts before `b`, so the comma after its value is followed by a field.
    try std.testing.expect(mod.ZonFormat.setKeyData(&node, "a", "// leading\n1 // trailing"));
    const whole = mod.ZonFormat.loadData(&node).?;
    defer allocator.free(whole);
    try std.testing.expectEqualStrings(".{\n    .a = 1,\n    .b = 2,\n}\n", whole);
}

test "zon format carries a multiline string over without joining the comma to it" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///zon-multiline/shared.zon");
    defer node.deinit();
    try std.testing.expect(mod.ZonFormat.saveData(&node,
        \\.{
        \\    .s =
        \\    \\line one
        \\    \\line two
        \\    ,
        \\}
    ));

    try std.testing.expect(mod.ZonFormat.setKey(&node, "t", @as(u32, 1)));
    try std.testing.expect(mod.ZonFormat.setKeyData(&node, "r", "\\\\new\n\\\\value"));
    try std.testing.expect(mod.ZonFormat.setKey(&node, "u", @as(u32, 2)));

    const s = mod.ZonFormat.getKey(&node, "s", []const u8).?;
    defer s.deinit();
    try std.testing.expectEqualStrings("line one\nline two", s.value);
    const r = mod.ZonFormat.getKey(&node, "r", []const u8).?;
    defer r.deinit();
    try std.testing.expectEqualStrings("new\nvalue", r.value);
    const t = mod.ZonFormat.getKey(&node, "t", u32).?;
    defer t.deinit();
    try std.testing.expectEqual(1, t.value);
}

test "zon format validates string escapes the same way everywhere" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///zon-escape/shared.zon");
    defer node.deinit();
    try std.testing.expect(!mod.ZonFormat.saveData(&node, ".{ .a = \"\\q\" }"));
    try std.testing.expect(!mod.ZonFormat.setKeyData(&node, "a", "\"\\q\""));

    // A document written behind the format's back is invalid to every entry.
    try node.open();
    try node.append(".{ .a = \"\\q\", .b = 1 }");
    try node.save();
    try std.testing.expectEqual(@as(?[]u8, null), mod.ZonFormat.loadData(&node));
    try std.testing.expectEqual(@as(?[]u8, null), mod.ZonFormat.getKeyData(&node, "b"));
    try std.testing.expect(mod.ZonFormat.getKey(&node, "b", u32) == null);
}

test "zon format works over the file backend and creates the asset's directory" {
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var node = try scratch.node("nested/zgit/settings.zon");
    defer node.deinit();

    try std.testing.expect(mod.ZonFormat.setKey(&node, "diff", Defaults{ .ignore_space = true }));
    const loaded = mod.ZonFormat.getKey(&node, "diff", Defaults).?;
    defer loaded.deinit();
    try std.testing.expect(loaded.value.ignore_space);
}

test "zon format setKey keeps the file when the asset cannot be read" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var node = try scratch.node("shared.zon");
    defer node.deinit();
    try std.testing.expect(mod.ZonFormat.setKey(&node, "alpha", @as(u32, 1)));

    const path = try scratch.path("shared.zon");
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

    try std.testing.expect(!mod.ZonFormat.setKey(&node, "beta", @as(u32, 2)));
    try handle.setPermissions(io, .fromMode(0o644));
    const alpha = mod.ZonFormat.getKey(&node, "alpha", u32).?;
    defer alpha.deinit();
    try std.testing.expectEqual(1, alpha.value);
    try std.testing.expect(mod.ZonFormat.getKey(&node, "beta", u32) == null);
}
