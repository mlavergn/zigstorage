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
/// The container and bundle backends forward to the file backend, so they borrow
/// a pointer to it. That borrow is bound on every dispatch rather than at
/// construction, which is what lets a `Storage` be returned by value, moved, or
/// copied without the borrow going stale.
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
        // The borrowed `file` pointers are left `undefined` here and bound by
        // `backendFor`. Taking `&self.file` at this point would address *this*
        // frame: `init` returns by value and Zig does not guarantee the copy is
        // elided, so the pointer would dangle the moment `init` returned.
        return .{
            .allocator = allocator,
            .io = io,
            .file = .init(allocator),
            .memory = .init(allocator),
            .container = .init(allocator, environ, undefined),
            .bundle = .init(allocator, undefined),
        };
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

    /// The backend owning this address's scheme.
    ///
    /// Public because the operations live on `Node`, which routes through this.
    /// An unroutable scheme fails here, on first use, rather than at construction.
    ///
    /// - `node`: The address whose scheme selects the backend.
    /// - Returns: The backend owning the address's scheme.
    pub fn backendFor(self: *Self, node: *mod.Node) mod.StorageError!mod.Backend {
        // Bind the borrows every dispatch rather than once in `init`. Two stores
        // is nothing next to the I/O that follows, and doing it here means the
        // pointers are always relative to wherever this `Storage` currently
        // lives — so the value stays freely movable instead of being silently
        // pinned to the address it was first written to.
        self.container.file = &self.file;
        self.bundle.file = &self.file;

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

    try node.create(&storage, "{}", false);
    const bytes = try node.read(&storage, .all);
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

    try std.testing.expectError(mod.StorageError.InvalidUrl, node.exists(&storage));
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
        bundle.create(&storage, "x", false),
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
    try std.testing.expectError(mod.StorageError.InvalidUrl, node.exists(&storage));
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

    try node.create(&storage, "{}", false);
    const bytes = try node.read(&storage, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{}", bytes);
}

test "storage enumerates through the iterator union" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var first = try storage.url("memory:///tree/a.bin");
    defer first.deinit();
    try first.create(&storage, "a", false);

    var second = try storage.url("memory:///tree/deep/b.bin");
    defer second.deinit();
    try second.create(&storage, "b", false);

    var directory = try storage.url("memory:///tree/");
    defer directory.deinit();

    var iterator = try directory.enumerate(&storage);
    defer iterator.close();

    var seen: usize = 0;
    while (try iterator.next()) |_| seen += 1;
    try std.testing.expectEqual(2, seen);
}

test "storage binds borrowed backends to its own address" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("container:///Application Support/probe.json");
    defer node.deinit();
    // The operation itself fails — an empty environment resolves no home — but
    // reaching the dispatch is what binds the borrow. Before this was bound here,
    // it pointed into the frame `init` returned from.
    _ = node.exists(&storage) catch {};

    try std.testing.expectEqual(&storage.file, storage.container.file);
    try std.testing.expectEqual(&storage.file, storage.bundle.file);
}

test "storage keeps working after being moved" {
    const allocator = std.testing.allocator;
    const original = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });

    // A by-value move is exactly what `init` itself does on return, and what any
    // caller storing a `Storage` into a longer-lived struct does again.
    var moved = original;
    defer moved.deinit();

    var node = try moved.url("memory:///moved.bin");
    defer node.deinit();
    try node.create(&moved, "still here", false);

    const bytes = try node.read(&moved, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("still here", bytes);

    var absent = try moved.url("container:///Application Support/absent.json");
    defer absent.deinit();
    _ = absent.exists(&moved) catch {};
    try std.testing.expectEqual(&moved.file, moved.container.file);
}

test "storage nodes outlive individual operations" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///reused.bin");
    defer node.deinit();

    try node.create(&storage, "one", false);
    try node.append(&storage, "two", false);
    try node.truncate(&storage, 4, false);

    const bytes = try node.read(&storage, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("onet", bytes);
}
