const std = @import("std");
const mod = @import("module.zig");

/// The backend factory: turns a scheme into the backend that owns it.
///
/// Holds no state and owns nothing. The Swift package reaches its backends through
/// lazily-initialised `.shared` singletons; Zig has no lazy statics without a
/// process-global allocator, and global mutable state fights the project's
/// ownership rules — so nothing is shared here at all. Each `Node` asks for the
/// backend its scheme names and keeps it as a member, which is what lets an address
/// be the only thing a caller ever handles.
///
/// This type is an implementation detail of `Node` and does not appear in any
/// operation. `Node.init` is its only caller.
///
/// Manufacturing is a `switch` over a closed union, so a new scheme cannot compile
/// until this and every dispatch site handles it.
pub const Storage = struct {
    const Self = @This();

    /// The backend owning `scheme`, ready to use and owned by the caller.
    ///
    /// - `allocator`: Allocator the backend draws from.
    /// - `environ`: Process environment, which `container://` resolves its base
    ///   directory from. Ignored by every other scheme.
    /// - `scheme`: The scheme whose backend is wanted.
    /// - Returns: The backend owning `scheme`; the caller must deinit it.
    pub fn forScheme(allocator: std.mem.Allocator, environ: std.process.Environ, scheme: mod.Scheme) mod.Backend {
        return switch (scheme) {
            .file => .{ .file = .init(allocator) },
            .memory => .{ .memory = .init(allocator) },
            .container => .{ .container = .init(allocator, environ) },
            .bundle => .{ .bundle = .init(allocator) },
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "storage manufactures the backend a scheme names" {
    const allocator = std.testing.allocator;

    var memory = mod.Storage.forScheme(allocator, .{ .block = .empty }, .memory);
    defer memory.deinit();
    try std.testing.expect(memory == .memory);

    var file = mod.Storage.forScheme(allocator, .{ .block = .empty }, .file);
    defer file.deinit();
    try std.testing.expect(file == .file);

    var container = mod.Storage.forScheme(allocator, .{ .block = .empty }, .container);
    defer container.deinit();
    try std.testing.expect(container == .container);

    var bundle = mod.Storage.forScheme(allocator, .{ .block = .empty }, .bundle);
    defer bundle.deinit();
    try std.testing.expect(bundle == .bundle);
}

test "each manufactured memory backend is its own store" {
    const allocator = std.testing.allocator;

    // A node owns its backend, so two nodes at one `memory://` address are two
    // separate stores. Deliberate: the bytes live in the instance, and nothing
    // about an address says which instance owns them.
    var writer = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///isolated.bin");
    defer writer.deinit();
    try writer.open();
    try writer.append("{}");
    try writer.sync();

    var reader = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///isolated.bin");
    defer reader.deinit();
    try std.testing.expect(!try reader.exists());
}
