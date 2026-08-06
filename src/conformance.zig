const std = @import("std");
const mod = @import("module.zig");

/// The behavioural specification every backend must satisfy, executable.
///
/// Generic over the backend type and run unchanged against each one, so a
/// behavioural change has to hold everywhere rather than in whichever backend the
/// author had in mind. This is the Zig counterpart of the Swift package's
/// `StorageServiceConformance`, and per the port plan it is the *only* place the
/// behavioural matrix lives — the Swift wrapper's tests cover the FFI boundary,
/// not these semantics.
///
/// It asserts only what every backend guarantees. In particular it never asserts
/// that a write populates the node's attributes: memory does, disk deliberately
/// does not, and attributes are therefore always checked through
/// `fetchAttributes`.
pub const Conformance = struct {
    const Self = @This();

    /// Bytes used by the round-trip cases.
    const payload: []const u8 = "0123456789";

    /// Run every case against `backend`. `prefix` is a URL prefix such that
    /// `prefix ++ "/name"` addresses a writable asset, e.g. `memory://` or
    /// `file:///tmp/somewhere`.
    ///
    /// - `Backend`: The backend type under test.
    /// - `backend`: The backend under test.
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation the operation runs under.
    /// - `prefix`: URL prefix such that `prefix ++ "/name"` addresses a writable asset.
    pub fn runAll(comptime Backend: type, backend: *Backend, allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) !void {
        const context: Context(Backend) = .{
            .backend = backend,
            .allocator = allocator,
            .io = io,
            .prefix = prefix,
        };

        try context.createAndRead();
        try context.createReplacesExisting();
        try context.createFromDrainsAReader();
        try context.createFromReplacesExisting();
        try context.readMissingIsNotFound();
        try context.readSliceIsRebased();
        try context.readPastEndIsEmpty();
        try context.streamMatchesRead();
        try context.writeRequiresExisting();
        try context.writeOverwritesInPlace();
        try context.writeExtendsContiguously();
        try context.writeBeyondEndFails();
        try context.writeHonoursLengthCap();
        try context.syncedWritesMatchUnsynced();
        try context.syncLeavesContentsUnchanged();
        try context.appendRequiresExisting();
        try context.appendExtends();
        try context.truncateShrinks();
        try context.truncateNeverExtends();
        try context.truncateRequiresExisting();
        try context.removeDeletes();
        try context.removeMissingIsNotFound();
        try context.existsReportsPresence();
        try context.fetchAttributesPopulatesSize();
        try context.fetchAttributesMissingIsNotFound();
        try context.enumerateFindsAssetsUnderPrefix();
        try context.enumerateDoesNotMatchSiblingNamePrefix();
        try context.directoryAddressIsRejected();
    }

    /// One backend under test, with the plumbing every case needs.
    ///
    /// - `Backend`: The backend type under test.
    /// - Returns: The case type bound to that backend.
    fn Context(comptime Backend: type) type {
        return struct {
            const Case = @This();

            backend: *Backend,
            allocator: std.mem.Allocator,
            io: std.Io,
            prefix: []const u8,

            /// Address `name` beneath the prefix. The caller deinits.
            ///
            /// - `name`: The asset's name within the case's prefix.
            /// - Returns: A node addressing it; the caller must deinit it.
            fn node(self: Case, name: []const u8) !mod.Node {
                const url = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.prefix, name });
                defer self.allocator.free(url);
                return mod.Node.init(self.allocator, url);
            }

            /// Create `name` holding `bytes`, ready for a case to operate on.
            ///
            /// - `name`: The asset's name within the case's prefix.
            /// - `bytes`: The contents to store.
            /// - Returns: A node addressing the stored asset; the caller must
            ///   deinit it.
            fn seed(self: Case, name: []const u8, bytes: []const u8) !mod.Node {
                var asset = try self.node(name);
                errdefer asset.deinit();
                try self.backend.create(self.io, &asset, bytes, false);
                return asset;
            }

            /// Read the whole asset.
            ///
            /// - `asset`: The asset to read.
            /// - Returns: Its bytes, owned by the caller.
            fn readAll(self: Case, asset: *mod.Node) ![]u8 {
                return self.backend.read(self.io, asset, .all);
            }

            /// Bytes stored by `create` come back byte-for-byte from `read`.
            fn createAndRead(self: Case) !void {
                var asset = try self.seed("round-trip.bin", Self.payload);
                defer asset.deinit();

                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings(Self.payload, bytes);
            }

            /// A `create` over an existing asset substitutes the new contents.
            /// There is no non-replacing mode: overwriting is unconditional, and a
            /// caller that must not clobber checks `exists` first.
            fn createReplacesExisting(self: Case) !void {
                var asset = try self.seed("replace.bin", "first");
                defer asset.deinit();

                try self.backend.create(self.io, &asset, "second", false);
                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("second", bytes);
            }

            /// `createFrom` stores everything the reader yields, to end of stream.
            fn createFromDrainsAReader(self: Case) !void {
                var asset = try self.node("create-from.bin");
                defer asset.deinit();

                var reader: std.Io.Reader = .fixed(Self.payload);
                try self.backend.createFrom(self.io, &asset, &reader, false);

                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings(Self.payload, bytes);
            }

            /// `createFrom` over an existing asset substitutes the new contents,
            /// on the same unconditional terms as `create`.
            fn createFromReplacesExisting(self: Case) !void {
                var asset = try self.seed("create-from-existing.bin", "first");
                defer asset.deinit();

                var reader: std.Io.Reader = .fixed("second");
                try self.backend.createFrom(self.io, &asset, &reader, false);

                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("second", bytes);
            }

            /// Reading an asset that was never stored fails with `NotFound`.
            fn readMissingIsNotFound(self: Case) !void {
                var asset = try self.node("absent.bin");
                defer asset.deinit();

                try std.testing.expectError(
                    mod.StorageError.NotFound,
                    self.backend.read(self.io, &asset, .all),
                );
            }

            /// A ranged read hands back a zero-based slice, not one carrying the
            /// source's indices.
            fn readSliceIsRebased(self: Case) !void {
                var asset = try self.seed("slice.bin", Self.payload);
                defer asset.deinit();

                const bytes = try self.backend.read(self.io, &asset, .{
                    .offset = 3,
                    .length = .{ .bytes = 4 },
                });
                defer self.allocator.free(bytes);
                // Zero-based, not offset-indexed — a slice is never handed back
                // carrying the source's indices.
                try std.testing.expectEqualStrings("3456", bytes);
            }

            /// A read starting past the end yields no bytes rather than failing.
            fn readPastEndIsEmpty(self: Case) !void {
                var asset = try self.seed("past-end.bin", Self.payload);
                defer asset.deinit();

                const bytes = try self.backend.read(self.io, &asset, .{ .offset = 99 });
                defer self.allocator.free(bytes);
                try std.testing.expectEqual(0, bytes.len);
            }

            /// `streamTo` writes the same bytes a ranged `read` would return.
            fn streamMatchesRead(self: Case) !void {
                var asset = try self.seed("stream.bin", Self.payload);
                defer asset.deinit();

                var sink: std.Io.Writer.Allocating = .init(self.allocator);
                defer sink.deinit();
                try self.backend.streamTo(self.io, &asset, &sink.writer, .{
                    .offset = 2,
                    .length = .{ .bytes = 3 },
                });
                try std.testing.expectEqualStrings("234", sink.written());
            }

            /// Writing to an asset that does not exist fails with `NotFound` — a write
            /// never creates.
            fn writeRequiresExisting(self: Case) !void {
                var asset = try self.node("write-missing.bin");
                defer asset.deinit();

                try std.testing.expectError(
                    mod.StorageError.NotFound,
                    self.backend.write(self.io, &asset, "x", 0, .unlimited, false),
                );
            }

            /// A write within the asset replaces those bytes and leaves the rest alone.
            fn writeOverwritesInPlace(self: Case) !void {
                var asset = try self.seed("write-inplace.bin", Self.payload);
                defer asset.deinit();

                try self.backend.write(self.io, &asset, "AB", 4, .unlimited, false);
                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("0123AB6789", bytes);
            }

            /// A write running past the end extends the asset rather than truncating at it.
            fn writeExtendsContiguously(self: Case) !void {
                var asset = try self.seed("write-extend.bin", "0123");
                defer asset.deinit();

                try self.backend.write(self.io, &asset, "ABCD", 2, .unlimited, false);
                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("01ABCD", bytes);
            }

            /// A write starting past the end fails rather than leaving a sparse hole.
            fn writeBeyondEndFails(self: Case) !void {
                var asset = try self.seed("write-hole.bin", "0123");
                defer asset.deinit();

                // No sparse holes: an offset past the end is an error, not a gap.
                try std.testing.expectError(
                    mod.StorageError.Permanent,
                    self.backend.write(self.io, &asset, "X", 99, .unlimited, false),
                );
            }

            /// A length cap bounds how much of the buffer a write lays down.
            fn writeHonoursLengthCap(self: Case) !void {
                var asset = try self.seed("write-cap.bin", Self.payload);
                defer asset.deinit();

                try self.backend.write(self.io, &asset, "ABCDEF", 0, .{ .bytes = 2 }, false);
                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("AB23456789", bytes);
            }

            /// An fsynced write produces exactly what the same unsynced write
            /// produces. `fsync` buys a crash guarantee and changes nothing a
            /// caller can observe, which is what makes it safe to pass anywhere —
            /// including to backends that have no medium and ignore it.
            fn syncedWritesMatchUnsynced(self: Case) !void {
                var asset = try self.node("synced.bin");
                defer asset.deinit();

                try self.backend.create(self.io, &asset, "0123456789", true);
                try self.backend.write(self.io, &asset, "AB", 0, .unlimited, true);
                try self.backend.append(self.io, &asset, "xy", true);
                try self.backend.truncate(self.io, &asset, 6, true);

                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("AB2345", bytes);

                // The same sequence unsynced, for a byte-for-byte comparison
                // rather than a hardcoded expectation on one path only.
                var mirror = try self.node("unsynced.bin");
                defer mirror.deinit();

                try self.backend.create(self.io, &mirror, "0123456789", false);
                try self.backend.write(self.io, &mirror, "AB", 0, .unlimited, false);
                try self.backend.append(self.io, &mirror, "xy", false);
                try self.backend.truncate(self.io, &mirror, 6, false);

                const mirrored = try self.readAll(&mirror);
                defer self.allocator.free(mirrored);
                try std.testing.expectEqualStrings(mirrored, bytes);
            }

            /// A standalone `sync` succeeds on every backend and leaves the asset
            /// byte-for-byte unchanged. It is a durability barrier, not a write:
            /// `file://` and `container://` flush the target, while `memory://`
            /// and `bundle://` have nothing to flush and succeed without acting.
            fn syncLeavesContentsUnchanged(self: Case) !void {
                var asset = try self.seed("sync-barrier.bin", Self.payload);
                defer asset.deinit();

                try self.backend.sync(self.io, &asset);

                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings(Self.payload, bytes);

                // Still a barrier after unsynced mutations, which is the case it
                // exists for: batch the writes, pay one device round trip.
                try self.backend.append(self.io, &asset, "xy", false);
                try self.backend.sync(self.io, &asset);

                const after = try self.readAll(&asset);
                defer self.allocator.free(after);
                try std.testing.expectEqualStrings(Self.payload ++ "xy", after);
            }

            /// Appending to an asset that does not exist fails with `NotFound`.
            fn appendRequiresExisting(self: Case) !void {
                var asset = try self.node("append-missing.bin");
                defer asset.deinit();

                try std.testing.expectError(
                    mod.StorageError.NotFound,
                    self.backend.append(self.io, &asset, "x", false),
                );
            }

            /// An append adds to the end and preserves what was already there.
            fn appendExtends(self: Case) !void {
                var asset = try self.seed("append.bin", "abc");
                defer asset.deinit();

                try self.backend.append(self.io, &asset, "def", false);
                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("abcdef", bytes);
            }

            /// Truncating to a smaller length discards the bytes beyond it.
            fn truncateShrinks(self: Case) !void {
                var asset = try self.seed("truncate.bin", Self.payload);
                defer asset.deinit();

                try self.backend.truncate(self.io, &asset, 4, false);
                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("0123", bytes);
            }

            /// Truncating to a length at or past the size is a no-op, never a
            /// zero-extension.
            fn truncateNeverExtends(self: Case) !void {
                var asset = try self.seed("truncate-noop.bin", "abc");
                defer asset.deinit();

                // Shrink-only: a length at or past the size is a no-op, never a
                // zero-extension.
                try self.backend.truncate(self.io, &asset, 99, false);
                const bytes = try self.readAll(&asset);
                defer self.allocator.free(bytes);
                try std.testing.expectEqualStrings("abc", bytes);
            }

            /// Truncating an asset that does not exist fails with `NotFound`.
            fn truncateRequiresExisting(self: Case) !void {
                var asset = try self.node("truncate-missing.bin");
                defer asset.deinit();

                try std.testing.expectError(
                    mod.StorageError.NotFound,
                    self.backend.truncate(self.io, &asset, 0, false),
                );
            }

            /// A removed asset is no longer readable.
            fn removeDeletes(self: Case) !void {
                var asset = try self.seed("remove.bin", "gone");
                defer asset.deinit();

                try self.backend.remove(self.io, &asset);
                try std.testing.expectError(
                    mod.StorageError.NotFound,
                    self.backend.read(self.io, &asset, .all),
                );
            }

            /// Removing an asset that does not exist fails with `NotFound`.
            fn removeMissingIsNotFound(self: Case) !void {
                var asset = try self.node("remove-missing.bin");
                defer asset.deinit();

                try std.testing.expectError(
                    mod.StorageError.NotFound,
                    self.backend.remove(self.io, &asset),
                );
            }

            /// `exists` distinguishes a stored asset from one that was never stored.
            fn existsReportsPresence(self: Case) !void {
                var absent = try self.node("exists-absent.bin");
                defer absent.deinit();
                try std.testing.expect(!try self.backend.exists(self.io, &absent));

                var present = try self.seed("exists-present.bin", "x");
                defer present.deinit();
                try std.testing.expect(try self.backend.exists(self.io, &present));
            }

            /// `fetchAttributes` fills in the size and modification time in place.
            fn fetchAttributesPopulatesSize(self: Case) !void {
                var asset = try self.seed("attrs.bin", Self.payload);
                defer asset.deinit();

                asset.clearAttributes();
                try self.backend.fetchAttributes(self.io, &asset);
                try std.testing.expectEqual(@as(?u64, Self.payload.len), asset.size);
                // Every backend records a modification time; only creation time
                // varies, so the suite asserts the one both can honour.
                try std.testing.expect(asset.modified != null);
            }

            /// Fetching attributes for an asset that does not exist fails with `NotFound`.
            fn fetchAttributesMissingIsNotFound(self: Case) !void {
                var asset = try self.node("attrs-missing.bin");
                defer asset.deinit();

                try std.testing.expectError(
                    mod.StorageError.NotFound,
                    self.backend.fetchAttributes(self.io, &asset),
                );
            }

            /// Enumeration is recursive: it yields nested assets, not just direct children.
            fn enumerateFindsAssetsUnderPrefix(self: Case) !void {
                var first = try self.seed("walk/one.bin", "1");
                defer first.deinit();
                var second = try self.seed("walk/nested/two.bin", "2");
                defer second.deinit();

                var directory = try self.node("walk/");
                defer directory.deinit();

                var iterator = try self.backend.enumerate(self.io, &directory);
                defer iterator.close();

                var seen: usize = 0;
                while (try iterator.next()) |url| {
                    try std.testing.expect(std.mem.endsWith(u8, url, "one.bin") or
                        std.mem.endsWith(u8, url, "two.bin"));
                    seen += 1;
                }
                // Recursive: the nested asset counts too.
                try std.testing.expectEqual(2, seen);
            }

            /// Enumeration matches on the path separator, so a sibling sharing a name
            /// prefix is not treated as being inside the directory.
            fn enumerateDoesNotMatchSiblingNamePrefix(self: Case) !void {
                var inside = try self.seed("pre/inside.bin", "in");
                defer inside.deinit();
                var sibling = try self.seed("pre.bin", "out");
                defer sibling.deinit();

                var directory = try self.node("pre");
                defer directory.deinit();

                var iterator = try self.backend.enumerate(self.io, &directory);
                defer iterator.close();

                var seen: usize = 0;
                while (try iterator.next()) |url| {
                    // `pre.bin` shares a name prefix with `pre/` but is not under
                    // it — the trailing separator is what keeps them apart.
                    try std.testing.expect(std.mem.endsWith(u8, url, "inside.bin"));
                    seen += 1;
                }
                try std.testing.expectEqual(1, seen);
            }

            /// An address ending in a separator names a directory and is rejected by the
            /// asset operations.
            fn directoryAddressIsRejected(self: Case) !void {
                var directory = try self.node("a-directory/");
                defer directory.deinit();

                try std.testing.expectError(
                    mod.StorageError.NotADirectory,
                    self.backend.read(self.io, &directory, .all),
                );
                try std.testing.expectError(
                    mod.StorageError.NotADirectory,
                    self.backend.create(self.io, &directory, "x", false),
                );
            }
        };
    }
};
