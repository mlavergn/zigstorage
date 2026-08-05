const std = @import("std");
const log = std.log.scoped(.zigstorage_storage);
const mod = @import("module.zig");

/// The root of the storage layer: owns every backend and routes each address to
/// the one that owns its scheme.
///
/// The Swift package reaches its backends through lazily-initialised `.shared`
/// singletons. Zig has no lazy statics without a process-global allocator, and
/// global mutable state fights the project's ownership rules — so the caller owns
/// a `Storage`, hands it an allocator and an `Io`, and every operation goes
/// through it. The C-FFI holds a single process-global instance, which is what
/// restores the standalone-node shape the Swift wrapper presents.
///
/// Routing is a `switch` over a closed union, so a new scheme cannot compile until
/// every dispatch site handles it. Schemes whose backends have not landed report
/// `Unsupported` rather than silently doing nothing.
pub const Storage = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    /// Stored rather than passed per call: every operation needs it, and the
    /// struct outlives any single call.
    io: std.Io,
    file: mod.FileBackend,
    memory: mod.MemoryBackend,
    container: mod.ContainerBackend,
    bundle: mod.BundleBackend,

    /// `environ` is a capability like the allocator and `Io`: `std.Io` exposes no
    /// environment access, and `container://` has to resolve a home directory.
    /// Pass `.{ .block = .empty }` when no container addresses will be used.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation the operation runs under.
    /// - `environ`: Process environment the base directory is resolved from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) Self {
        var self: Self = .{
            .allocator = allocator,
            .io = io,
            .file = .init(allocator),
            .memory = .init(allocator),
            .container = undefined,
            .bundle = undefined,
        };
        // The container backend forwards to the file backend, so it borrows a
        // pointer that must outlive it — both live in this struct.
        self.container = .init(allocator, environ, &self.file);
        self.bundle = .init(allocator, &self.file);
        return self;
    }

    /// Release every backend this storage owns.
    pub fn deinit(self: *Self) void {
        self.bundle.deinit();
        self.container.deinit();
        self.memory.deinit();
        self.file.deinit();
    }

    /// A node for `url_text`. The node carries no back-pointer to this `Storage`,
    /// so it can outlive a call and be reused freely.
    ///
    /// - `url_text`: The URL the node addresses.
    /// - Returns: A node addressing `url_text`; the caller must deinit it.
    pub fn url(self: *Self, url_text: []const u8) mod.StorageError!mod.Node {
        return mod.Node.init(self.allocator, url_text);
    }

    /// Read up to `range` bytes. The result is owned by the caller and freed with
    /// this `Storage`'s allocator.
    ///
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - Returns: The bytes read, zero-based and owned by the caller.
    pub fn read(self: *Self, node: *mod.Node, range: mod.Range) mod.StorageError![]u8 {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.read(self.io, node, range),
            .memory => |backend| backend.read(self.io, node, range),
            .container => |backend| backend.read(self.io, node, range),
            .bundle => |backend| backend.read(self.io, node, range),
        };
    }

    /// Stream up to `range` bytes into `writer`, without materialising a copy.
    ///
    /// - `node`: The asset to stream.
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, node: *mod.Node, writer: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.streamTo(self.io, node, writer, range),
            .memory => |backend| backend.streamTo(self.io, node, writer, range),
            .container => |backend| backend.streamTo(self.io, node, writer, range),
            .bundle => |backend| backend.streamTo(self.io, node, writer, range),
        };
    }

    /// Write an asset whole.
    ///
    /// - `node`: The asset to write.
    /// - `bytes`: The contents to store.
    /// - `replace`: Whether an existing asset is overwritten; when false, one
    ///   already there fails with `AlreadyExists`.
    pub fn create(self: *Self, node: *mod.Node, bytes: []const u8, replace: bool) mod.StorageError!void {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.create(self.io, node, bytes, replace),
            .memory => |backend| backend.create(self.io, node, bytes, replace),
            .container => |backend| backend.create(self.io, node, bytes, replace),
            .bundle => |backend| backend.create(self.io, node, bytes, replace),
        };
    }

    /// Write an asset whole by draining a reader.
    ///
    /// - `node`: The asset to write.
    /// - `reader`: Where the contents come from; drained to end of stream.
    /// - `replace`: Whether an existing asset is overwritten; when false, one
    ///   already there fails with `AlreadyExists`.
    pub fn createFrom(self: *Self, node: *mod.Node, reader: *std.Io.Reader, replace: bool) mod.StorageError!void {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.createFrom(self.io, node, reader, replace),
            .memory => |backend| backend.createFrom(self.io, node, reader, replace),
            .container => |backend| backend.createFrom(self.io, node, reader, replace),
            .bundle => |backend| backend.createFrom(self.io, node, reader, replace),
        };
    }

    /// Overwrite part of an asset that must already exist.
    ///
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts. Must be within the asset —
    ///   writing past the end fails rather than leaving a hole.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, node: *mod.Node, bytes: []const u8, offset: u64, length: mod.RangeLength) mod.StorageError!void {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.write(self.io, node, bytes, offset, length),
            .memory => |backend| backend.write(self.io, node, bytes, offset, length),
            .container => |backend| backend.write(self.io, node, bytes, offset, length),
            .bundle => |backend| backend.write(self.io, node, bytes, offset, length),
        };
    }

    /// Append to an asset that must already exist.
    ///
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.append(self.io, node, bytes),
            .memory => |backend| backend.append(self.io, node, bytes),
            .container => |backend| backend.append(self.io, node, bytes),
            .bundle => |backend| backend.append(self.io, node, bytes),
        };
    }

    /// Shrink an asset. Never extends.
    ///
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, node: *mod.Node, length: u64) mod.StorageError!void {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.truncate(self.io, node, length),
            .memory => |backend| backend.truncate(self.io, node, length),
            .container => |backend| backend.truncate(self.io, node, length),
            .bundle => |backend| backend.truncate(self.io, node, length),
        };
    }

    /// Open a walk over every asset beneath the address. The caller must `close`
    /// the returned iterator.
    ///
    /// - `node`: The directory whose contents are walked.
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self, node: *mod.Node) mod.StorageError!mod.StorageIterator {
        return switch (try self.backendFor(node)) {
            .file => |backend| .{ .file = try backend.enumerate(self.io, node) },
            .memory => |backend| .{ .memory = try backend.enumerate(self.io, node) },
            .container => |backend| .{ .container = try backend.enumerate(self.io, node) },
            .bundle => |backend| .{ .bundle = try backend.enumerate(self.io, node) },
        };
    }

    /// Populate the node's attributes in place.
    ///
    /// - `node`: The asset whose attributes are filled in.
    pub fn fetchAttributes(self: *Self, node: *mod.Node) mod.StorageError!void {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.fetchAttributes(self.io, node),
            .memory => |backend| backend.fetchAttributes(self.io, node),
            .container => |backend| backend.fetchAttributes(self.io, node),
            .bundle => |backend| backend.fetchAttributes(self.io, node),
        };
    }

    /// Delete an asset, failing if it is not there.
    ///
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, node: *mod.Node) mod.StorageError!void {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.remove(self.io, node),
            .memory => |backend| backend.remove(self.io, node),
            .container => |backend| backend.remove(self.io, node),
            .bundle => |backend| backend.remove(self.io, node),
        };
    }

    /// Whether anything exists at the address.
    ///
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, node: *mod.Node) mod.StorageError!bool {
        return switch (try self.backendFor(node)) {
            .file => |backend| backend.exists(self.io, node),
            .memory => |backend| backend.exists(self.io, node),
            .container => |backend| backend.exists(self.io, node),
            .bundle => |backend| backend.exists(self.io, node),
        };
    }

    /// The backend owning this address's scheme.
    ///
    /// An unroutable scheme fails here, on first use, rather than at construction.
    ///
    /// - `node`: The address whose scheme selects the backend.
    /// - Returns: The backend owning the address's scheme.
    fn backendFor(self: *Self, node: *mod.Node) mod.StorageError!mod.Backend {
        const scheme = node.scheme() orelse {
            log.debug("{s}:{d} :: no backend for [{s}://]", .{
                @src().file, @src().line, node.schemeText(),
            });
            return mod.StorageError.InvalidUrl;
        };
        return switch (scheme) {
            .file => .{ .file = &self.file },
            .memory => .{ .memory = &self.memory },
            .container => .{ .container = &self.container },
            .bundle => .{ .bundle = &self.bundle },
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "storage routes memory addresses to the memory backend" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///routed.json");
    defer node.deinit();

    try storage.create(&node, "{}", true);
    const bytes = try storage.read(&node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{}", bytes);
}

test "storage rejects an unroutable scheme on use, not construction" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    // Construction succeeds — the address is well-formed, just unowned.
    var node = try storage.url("s3://bucket/key");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.InvalidUrl, storage.exists(&node));
}

test "storage rejects mutations through bundle addresses" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    // A bundle is immutable at runtime, whichever route reaches it.
    var bundle = try storage.url("bundle:///Reference.json");
    defer bundle.deinit();
    try std.testing.expectError(
        mod.StorageError.Unsupported,
        storage.create(&bundle, "x", true),
    );
}

test "storage container addresses need a resolvable home directory" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    // With an empty environment there is no home to resolve against, so the
    // address is rejected rather than silently landing somewhere unexpected.
    var node = try storage.url("container:///Application Support/app.json");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, storage.exists(&node));
}

test "storage routes file addresses to the file backend" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var storage = mod.Storage.init(allocator, io, .{ .block = .empty });
    defer storage.deinit();

    var seed: [8]u8 = undefined;
    io.random(&seed);
    const directory = try std.fmt.allocPrint(allocator, "/tmp/zigstorage-routing-{x}", .{
        std.mem.readInt(u64, &seed, .little),
    });
    defer allocator.free(directory);
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch |err| {
        log.warn("{s}:{d} :: leaked temp dir [{t}]", .{ @src().file, @src().line, err });
    };

    const url = try std.fmt.allocPrint(allocator, "file://{s}/routed.json", .{directory});
    defer allocator.free(url);

    var node = try storage.url(url);
    defer node.deinit();

    try storage.create(&node, "{}", true);
    const bytes = try storage.read(&node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{}", bytes);
}

test "storage enumerates through the iterator union" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var first = try storage.url("memory:///tree/a.bin");
    defer first.deinit();
    try storage.create(&first, "a", true);

    var second = try storage.url("memory:///tree/deep/b.bin");
    defer second.deinit();
    try storage.create(&second, "b", true);

    var directory = try storage.url("memory:///tree/");
    defer directory.deinit();

    var iterator = try storage.enumerate(&directory);
    defer iterator.close();

    var seen: usize = 0;
    while (try iterator.next()) |_| seen += 1;
    try std.testing.expectEqual(2, seen);
}

test "storage nodes outlive individual operations" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///reused.bin");
    defer node.deinit();

    try storage.create(&node, "one", true);
    try storage.append(&node, "two");
    try storage.truncate(&node, 4);

    const bytes = try storage.read(&node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("onet", bytes);
}
