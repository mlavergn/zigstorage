const std = @import("std");
const log = std.log.scoped(.zigstorage_backend_conformance);
const mod = @import("module.zig");

/// A second writer that opens an exclusive session on a backend and a task of
/// its own, so a case can watch it wait.
///
/// - `Backend`: The backend type under test.
/// - Returns: The writer type bound to that backend.
fn ExclusiveWriter(comptime Backend: type) type {
    return struct {
        const Self = @This();

        backend: *Backend,
        allocator: std.mem.Allocator,
        io: std.Io,
        node: *mod.Node,
        /// Set once the session is open.
        opened: std.atomic.Value(bool) = .init(false),
        /// What the asset held when it opened, cut to the buffer.
        seen: [16]u8 = undefined,
        /// How much of `seen` is filled.
        seen_length: usize = 0,

        /// Opens the session, reads the asset, and ends it unsaved.
        ///
        /// - Returns: Nothing; the session's failure.
        fn run(self: *Self) mod.StorageError!void {
            try self.backend.openExclusive(self.io, self.node);
            defer self.backend.close(self.io);
            self.opened.store(true, .release);
            const bytes = try self.backend.read(self.io, self.node, .all);
            defer self.allocator.free(bytes);
            self.seen_length = @min(bytes.len, self.seen.len);
            @memcpy(self.seen[0..self.seen_length], bytes[0..self.seen_length]);
        }
    };
}

/// Binds the whole case set to one backend under test.
///
/// Bundles the four things every case needs so a case body is the behaviour it
/// asserts and nothing else. Generic over the backend because the point of this
/// suite is that one set of cases binds all of them.
///
/// - `Backend`: The backend type under test.
/// - Returns: The case type bound to that backend.
fn Context(comptime Backend: type) type {
    return struct {
        const Self = @This();

        backend: *Backend,
        allocator: std.mem.Allocator,
        io: std.Io,
        prefix: []const u8,

        /// Addresses `name` beneath the case's prefix.
        ///
        /// Every case addresses an asset beneath a prefix the caller chose, so building
        /// the address here is what lets the same case text run against a temp directory,
        /// a memory key, or a bundle.
        ///
        /// - `name`: The asset's name within the case's prefix.
        /// - Returns: A node addressing it; the caller must deinit it.
        fn node(self: *const Self, name: []const u8) !mod.Node {
            const url = try self.allocator.print("{s}/{s}", .{ self.prefix, name });
            defer self.allocator.free(url);
            return mod.Node.init(self.allocator, self.io, .{ .block = .empty }, url);
        }

        /// Creates `name` holding `bytes`, ready for a case to operate on.
        ///
        /// Committed through a session, because that is the only way to store
        /// something that does not exist yet — so a case asserting on existing
        /// contents starts from the same path a caller would use. Fails if the
        /// backend cannot store the asset, which aborts the case before it
        /// asserts anything.
        ///
        /// - `name`: The asset's name within the case's prefix.
        /// - `bytes`: The contents to store.
        /// - Returns: A node addressing it; the caller must deinit it.
        fn seed(self: *const Self, name: []const u8, bytes: []const u8) !mod.Node {
            var asset = try self.node(name);
            errdefer asset.deinit();
            try self.backend.open(self.io, &asset);
            try self.backend.append(self.io, &asset, bytes);
            try self.backend.save(self.io, &asset);
            return asset;
        }

        /// Stages `bytes` into `asset` a few at a time, then commits.
        ///
        /// Chunked deliberately: committing in one call would leave the incremental path
        /// untested, and building a body a piece at a time is the reason sessions exist.
        ///
        /// - `asset`: The asset to replace.
        /// - `bytes`: The contents to stage.
        fn streamInto(self: *const Self, asset: *mod.Node, bytes: []const u8) !void {
            try self.backend.open(self.io, asset);
            errdefer self.backend.close(self.io);

            // Deliberately several appends: what makes a session able to store
            // an asset larger than memory is that no call sees the whole body.
            const chunk: usize = 3;
            var offset: usize = 0;
            while (offset < bytes.len) {
                const end = @min(offset + chunk, bytes.len);
                try self.backend.append(self.io, asset, bytes[offset..end]);
                offset = end;
            }
            try self.backend.save(self.io, asset);
        }

        /// Reads the whole asset.
        ///
        /// The unbounded read, named so a case asserting on contents does not have to
        /// restate the range it does not care about.
        ///
        /// - `asset`: The asset to read.
        /// - Returns: Its bytes, owned by the caller.
        fn readAll(self: *const Self, asset: *mod.Node) ![]u8 {
            return self.backend.read(self.io, asset, .all);
        }

        /// Asserts that bytes a session commits come back byte-for-byte from
        /// `read`.
        ///
        /// The round trip everything else depends on. If a backend cannot return what it
        /// was given, no other guarantee here means anything.
        fn createAndRead(self: *const Self) !void {
            var asset = try self.seed("round-trip.bin", BackendConformance.payload);
            defer asset.deinit();

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
        }

        /// Asserts that a session over an existing asset substitutes the new
        /// contents.
        ///
        /// There is no non-replacing mode: overwriting is unconditional, and a
        /// caller that must not clobber checks `exists` first.
        fn sessionReplacesExisting(self: *const Self) !void {
            var asset = try self.seed("replace.bin", "first");
            defer asset.deinit();

            try self.backend.open(self.io, &asset);
            try self.backend.append(self.io, &asset, "second");
            try self.backend.save(self.io, &asset);
            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("second", bytes);
        }

        /// Asserts that a session can be built a chunk at a time.
        ///
        /// An asset larger than memory has to be storable, which is only true if the body
        /// never has to exist whole on the way in.
        fn sessionStreamsInChunks(self: *const Self) !void {
            var asset = try self.node("streamed.bin");
            defer asset.deinit();

            try self.streamInto(&asset, BackendConformance.payload);

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
        }

        /// Asserts that a streamed session replaces existing contents on the
        /// same terms as a single-shot one.
        ///
        /// Chunked and single-shot commits have to be indistinguishable to a reader, or
        /// the choice of how a body was built would leak into what is stored.
        fn streamedSessionReplacesExisting(self: *const Self) !void {
            var asset = try self.seed("streamed-existing.bin", "first");
            defer asset.deinit();

            try self.streamInto(&asset, "second");

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("second", bytes);
        }

        /// Asserts that reading an asset that was never stored fails with
        /// `NotFound`.
        ///
        /// Absent has to be distinguishable from empty. Answering with no bytes would
        /// make a missing asset look like a stored one that happens to hold nothing.
        fn readMissingIsNotFound(self: *const Self) !void {
            var asset = try self.node("absent.bin");
            defer asset.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.read(self.io, &asset, .all),
            );
        }

        /// Asserts that a ranged read hands back a zero-based slice.
        ///
        /// A slice is never handed back carrying the source's indices, so a
        /// caller reading at an offset indexes the result from zero rather than
        /// having to subtract the offset it asked for.
        fn readSliceIsRebased(self: *const Self) !void {
            var asset = try self.seed("slice.bin", BackendConformance.payload);
            defer asset.deinit();

            const bytes = try self.backend.read(self.io, &asset, .{
                .offset = 3,
                .length = 4,
            });
            defer self.allocator.free(bytes);
            // Zero-based, not offset-indexed — a slice is never handed back
            // carrying the source's indices.
            try std.testing.expectEqualStrings("3456", bytes);
        }

        /// Asserts that a read starting past the end yields no bytes rather
        /// than failing.
        ///
        /// Reading beyond the end is a question with an answer — there is nothing there —
        /// rather than a failure, so a caller walking an asset in slices stops naturally
        /// instead of having to predict the end.
        fn readPastEndIsEmpty(self: *const Self) !void {
            var asset = try self.seed("past-end.bin", BackendConformance.payload);
            defer asset.deinit();

            const bytes = try self.backend.read(self.io, &asset, .{ .offset = 99 });
            defer self.allocator.free(bytes);
            try std.testing.expectEqual(0, bytes.len);
        }

        /// Asserts that `streamTo` writes the same bytes a ranged `read` would
        /// return.
        ///
        /// The two reads are one contract with two shapes. A caller choosing the streamed
        /// one to bound memory must not be choosing different bytes.
        fn streamMatchesRead(self: *const Self) !void {
            var asset = try self.seed("stream.bin", BackendConformance.payload);
            defer asset.deinit();

            var sink: std.Io.Writer.Allocating = .init(self.allocator);
            defer sink.deinit();
            try self.backend.streamTo(self.io, &asset, &sink.writer, .{
                .offset = 2,
                .length = 3,
            });
            try std.testing.expectEqualStrings("234", sink.written());
        }

        /// Asserts that writing to an asset that does not exist fails with
        /// `NotFound`.
        ///
        /// A write never creates. Collapsing the two would let a typo'd address
        /// quietly become a brand-new asset instead of reporting that the one
        /// the caller named is not there.
        fn writeRequiresExisting(self: *const Self) !void {
            var asset = try self.node("write-missing.bin");
            defer asset.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.write(self.io, &asset, "x", 0, mod.Range.unlimited),
            );
        }

        /// Asserts that a write within the asset replaces those bytes and
        /// leaves the rest alone.
        ///
        /// Editing part of a large asset must not rewrite the rest, which is the whole
        /// reason the in-place mutations exist alongside sessions.
        fn writeOverwritesInPlace(self: *const Self) !void {
            var asset = try self.seed("write-inplace.bin", BackendConformance.payload);
            defer asset.deinit();

            try self.backend.write(self.io, &asset, "AB", 4, mod.Range.unlimited);
            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("0123AB6789", bytes);
        }

        /// Asserts that a write running past the end extends the asset rather
        /// than truncating at it.
        ///
        /// A write that runs off the end extends rather than clipping, so a caller
        /// appending at a known offset does not have to size the asset first.
        fn writeExtendsContiguously(self: *const Self) !void {
            var asset = try self.seed("write-extend.bin", "0123");
            defer asset.deinit();

            try self.backend.write(self.io, &asset, "ABCD", 2, mod.Range.unlimited);
            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("01ABCD", bytes);
        }

        /// Asserts that a write starting past the end fails rather than
        /// leaving a sparse hole.
        ///
        /// Refusing is what keeps a hole from being created silently: the alternative is
        /// an asset whose contents nobody wrote and whose size nobody intended.
        fn writeBeyondEndFails(self: *const Self) !void {
            var asset = try self.seed("write-hole.bin", "0123");
            defer asset.deinit();

            // No sparse holes: an offset past the end is an error, not a gap.
            try std.testing.expectError(
                mod.StorageError.Permanent,
                self.backend.write(self.io, &asset, "X", 99, mod.Range.unlimited),
            );
        }

        /// Asserts that a length cap bounds how much of the buffer a write
        /// lays down.
        ///
        /// The cap lets a caller lay down part of a buffer it already holds, without
        /// slicing it first — so the cap has to bound the write rather than being advice.
        fn writeHonoursLengthCap(self: *const Self) !void {
            var asset = try self.seed("write-cap.bin", BackendConformance.payload);
            defer asset.deinit();

            try self.backend.write(self.io, &asset, "ABCDEF", 0, 2);
            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("AB23456789", bytes);
        }

        /// Asserts that nothing a session stages is visible until it commits.
        ///
        /// This is the guarantee that makes a session worth having: a reader sees the old
        /// contents or the new ones, and a crash mid-build leaves the asset untouched.
        fn stagedContentsAreInvisibleUntilCommit(self: *const Self) !void {
            var asset = try self.seed("invisible.bin", "before");
            defer asset.deinit();

            try self.backend.open(self.io, &asset);
            try self.backend.append(self.io, &asset, "after");

            // Mid-session, a reader still sees what was committed last.
            const during = try self.readAll(&asset);
            defer self.allocator.free(during);
            try std.testing.expectEqualStrings("before", during);

            try self.backend.save(self.io, &asset);
            const after = try self.readAll(&asset);
            defer self.allocator.free(after);
            try std.testing.expectEqualStrings("after", after);
        }

        /// Asserts that closing a session leaves the asset exactly as it was.
        ///
        /// Abandoning a replacement is ordinary rather than exceptional, so the terminator
        /// that does it must be incapable of touching the asset.
        fn closeDiscardsAStagedWrite(self: *const Self) !void {
            var asset = try self.seed("aborted.bin", "kept");
            defer asset.deinit();

            try self.backend.open(self.io, &asset);
            try self.backend.append(self.io, &asset, "discarded");
            self.backend.close(self.io);

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("kept", bytes);
        }

        /// Asserts that a session starts empty rather than inheriting what is
        /// already there.
        ///
        /// Inheriting the existing body would make every whole-asset write remember to
        /// truncate first; editing what is there is what the in-place mutations are for.
        fn aSessionStartsEmpty(self: *const Self) !void {
            var asset = try self.seed("fresh.bin", "previous");
            defer asset.deinit();

            try self.backend.open(self.io, &asset);
            try self.backend.append(self.io, &asset, "new");
            try self.backend.save(self.io, &asset);

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("new", bytes);
        }

        /// Asserts that a session can replace an asset that does not exist yet.
        ///
        /// There is no `create`, so a session is the only way to store something new —
        /// which means it cannot require the asset to exist already.
        fn aSessionCreatesWhatIsAbsent(self: *const Self) !void {
            var asset = try self.node("brand-new.bin");
            defer asset.deinit();

            try std.testing.expect(!try self.backend.exists(self.io, &asset));
            try self.backend.open(self.io, &asset);
            try self.backend.append(self.io, &asset, "fresh");
            try self.backend.save(self.io, &asset);

            try std.testing.expect(try self.backend.exists(self.io, &asset));
        }

        /// Asserts that `isOpen` reports the session and that both terminators
        /// end it.
        ///
        /// A caller needs to know whether it opened one, and both terminators have to end
        /// it — a `close` that left the flag set would wedge the node against reopening.
        fn isOpenTracksTheSession(self: *const Self) !void {
            var asset = try self.node("is-open.bin");
            defer asset.deinit();

            try std.testing.expect(!self.backend.isOpen());

            try self.backend.open(self.io, &asset);
            try std.testing.expect(self.backend.isOpen());
            try self.backend.save(self.io, &asset);
            // A commit ends the session, so the next mutation edits in place
            // rather than silently landing in a still-open replacement.
            try std.testing.expect(!self.backend.isOpen());

            try self.backend.open(self.io, &asset);
            try std.testing.expect(self.backend.isOpen());
            self.backend.close(self.io);
            try std.testing.expect(!self.backend.isOpen());
        }

        /// Asserts that opening a second session fails rather than discarding
        /// the first.
        ///
        /// Failing is what protects the first session's staged bytes. Silently replacing
        /// it would discard work the caller never withdrew.
        fn aSecondSessionIsRejected(self: *const Self) !void {
            var asset = try self.seed("double-open.bin", "kept");
            defer asset.deinit();

            try self.backend.open(self.io, &asset);
            try self.backend.append(self.io, &asset, "staged");

            try std.testing.expectError(
                mod.StorageError.Permanent,
                self.backend.open(self.io, &asset),
            );
            // The rejection leaves the first session intact — it is the second
            // call that fails, not the session that was already running.
            try std.testing.expect(self.backend.isOpen());
            try self.backend.save(self.io, &asset);

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("staged", bytes);
        }

        /// Asserts that a committed session that staged nothing leaves a real,
        /// zero-length asset.
        ///
        /// The asset is present, readable, and empty — which is what
        /// `Node.isEmpty` rests on: absence and emptiness stay distinct,
        /// so a caller asking whether there is anything to read gets a different
        /// answer from one asking whether the asset is there at all.
        fn anEmptyAssetIsDistinctFromAMissingOne(self: *const Self) !void {
            var asset = try self.node("empty.bin");
            defer asset.deinit();

            // Missing: no size to report at all.
            try std.testing.expect(!try self.backend.exists(self.io, &asset));
            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.fetchAttributes(self.io, &asset),
            );

            try self.backend.open(self.io, &asset);
            try self.backend.save(self.io, &asset);

            // Empty: present, and reporting a size of zero rather than nothing.
            try std.testing.expect(try self.backend.exists(self.io, &asset));
            asset.clearAttributes();
            try self.backend.fetchAttributes(self.io, &asset);
            try std.testing.expectEqual(@as(?u64, 0), asset.size);

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqual(0, bytes.len);
        }

        /// Asserts that the in-place mutations compose on top of a committed
        /// session.
        ///
        /// A session lays down the whole body; `write`, `append`, and `truncate`
        /// then edit what it committed, which is the division of labour between
        /// the two — replacement through a session, editing in place.
        fn inPlaceMutationsFollowACommit(self: *const Self) !void {
            var asset = try self.node("composed.bin");
            defer asset.deinit();

            try self.backend.open(self.io, &asset);
            try self.backend.append(self.io, &asset, "0123456789");
            try self.backend.save(self.io, &asset);

            try self.backend.write(self.io, &asset, "AB", 0, mod.Range.unlimited);
            try self.backend.append(self.io, &asset, "xy");
            try self.backend.truncate(self.io, &asset, 6);

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("AB2345", bytes);
        }

        /// Asserts that a standalone `save` leaves the asset byte-for-byte
        /// unchanged.
        ///
        /// `save` is a durability barrier rather than a write: `file://` and
        /// `container://` flush the target, while `memory://` and `bundle://`
        /// have nothing to flush and succeed without acting. It has to succeed
        /// on all four, so a caller iterating mixed schemes never special-cases
        /// the two that cannot hold a pending write.
        fn saveLeavesContentsUnchanged(self: *const Self) !void {
            var asset = try self.seed("sync-barrier.bin", BackendConformance.payload);
            defer asset.deinit();

            try self.backend.save(self.io, &asset);

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);

            // Still a barrier after unsynced mutations, which is the case it
            // exists for: batch the writes, pay one device round trip.
            try self.backend.append(self.io, &asset, "xy");
            try self.backend.save(self.io, &asset);

            const after = try self.readAll(&asset);
            defer self.allocator.free(after);
            try std.testing.expectEqualStrings(BackendConformance.payload ++ "xy", after);
        }

        /// Asserts that appending to an asset that does not exist fails with
        /// `NotFound`.
        ///
        /// Append extends what is there; it is not a way to create. Collapsing the two
        /// would hide a typo'd address as a brand-new asset.
        fn appendRequiresExisting(self: *const Self) !void {
            var asset = try self.node("append-missing.bin");
            defer asset.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.append(self.io, &asset, "x"),
            );
        }

        /// Asserts that an append adds to the end and preserves what was
        /// already there.
        ///
        /// Extending without disturbing what precedes it is the whole contract, and the
        /// one a caller building a log depends on.
        fn appendExtends(self: *const Self) !void {
            var asset = try self.seed("append.bin", "abc");
            defer asset.deinit();

            try self.backend.append(self.io, &asset, "def");
            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("abcdef", bytes);
        }

        /// Asserts that truncating to a smaller length discards the bytes
        /// beyond it.
        ///
        /// The only way to make an asset smaller without rewriting it, which neither a
        /// session nor a write can express.
        fn truncateShrinks(self: *const Self) !void {
            var asset = try self.seed("truncate.bin", BackendConformance.payload);
            defer asset.deinit();

            try self.backend.truncate(self.io, &asset, 4);
            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("0123", bytes);
        }

        /// Asserts that truncating to a length at or past the size is a no-op.
        ///
        /// Truncation is shrink-only, never a zero-extension, so a caller
        /// capping an asset it has not measured cannot accidentally grow it.
        fn truncateNeverExtends(self: *const Self) !void {
            var asset = try self.seed("truncate-noop.bin", "abc");
            defer asset.deinit();

            // Shrink-only: a length at or past the size is a no-op, never a
            // zero-extension.
            try self.backend.truncate(self.io, &asset, 99);
            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("abc", bytes);
        }

        /// Asserts that truncating an asset that does not exist fails with
        /// `NotFound`.
        ///
        /// Shrinking something absent is a caller error, not a way to create an empty
        /// asset — the same reasoning as `append`.
        fn truncateRequiresExisting(self: *const Self) !void {
            var asset = try self.node("truncate-missing.bin");
            defer asset.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.truncate(self.io, &asset, 0),
            );
        }

        /// Moves `source` onto `dest` and addresses where it landed.
        ///
        /// The backends answer with an address rather than a node, because a C
        /// caller has no node to be handed — so the cases rebuild one here, which
        /// is also what asserts the address they returned is a usable one.
        ///
        /// - `source`: The asset to move.
        /// - `dest`: Where to move it.
        /// - Returns: A node at the address it landed at; the caller must deinit it.
        fn moveTo(self: *const Self, source: *mod.Node, dest: *mod.Node) !mod.Node {
            const landed = try self.backend.move(self.io, source, dest);
            defer self.allocator.free(landed);
            return mod.Node.init(self.allocator, self.io, .{ .block = .empty }, landed);
        }

        /// Asserts that a move onto an address holding nothing is a rename.
        ///
        /// The contents arrive whole at the new address and nothing is left at the
        /// old one, which is the whole of what a move promises.
        fn moveRenamesWhenTheTargetIsAbsent(self: *const Self) !void {
            var source = try self.seed("move-from.bin", BackendConformance.payload);
            defer source.deinit();
            var target = try self.node("move-to.bin");
            defer target.deinit();

            var landed = try self.moveTo(&source, &target);
            defer landed.deinit();
            try std.testing.expect(landed.eql(&target));

            const bytes = try self.readAll(&landed);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.read(self.io, &source, .all),
            );
        }

        /// Asserts that an existing target is replaced rather than refused.
        ///
        /// `rename(2)` replaces, and a check for an occupant could never be
        /// race-free anyway — the session design already rejected that guarantee
        /// as illusory, and the same reasoning holds here.
        fn moveReplacesAnExistingTarget(self: *const Self) !void {
            var source = try self.seed("replace-from.bin", BackendConformance.payload);
            defer source.deinit();
            var target = try self.seed("replace-to.bin", "displaced");
            defer target.deinit();

            var landed = try self.moveTo(&source, &target);
            defer landed.deinit();

            const bytes = try self.readAll(&landed);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
        }

        /// Asserts that a destination which is already a directory takes the asset
        /// inside it under its own name.
        ///
        /// `mv`'s rule. The address it lands at is one neither handle named, which
        /// is why a move answers with an address at all.
        fn moveNestsIntoAnExistingDirectory(self: *const Self) !void {
            var occupant = try self.seed("nest-dir/keep.bin", "keep");
            defer occupant.deinit();
            var source = try self.seed("nest-me.bin", BackendConformance.payload);
            defer source.deinit();
            var directory = try self.node("nest-dir/");
            defer directory.deinit();

            var landed = try self.moveTo(&source, &directory);
            defer landed.deinit();

            var expected = try self.node("nest-dir/nest-me.bin");
            defer expected.deinit();
            try std.testing.expect(landed.eql(&expected));

            const bytes = try self.readAll(&landed);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
        }

        /// Asserts that moving an asset onto its own address leaves it alone.
        ///
        /// What `rename(2)` answers, and not merely a convenience: the backends
        /// that copy before deleting would otherwise delete exactly what they had
        /// just written.
        fn moveOntoItselfDoesNothing(self: *const Self) !void {
            var source = try self.seed("move-self.bin", BackendConformance.payload);
            defer source.deinit();
            var same = try self.node("move-self.bin");
            defer same.deinit();

            var landed = try self.moveTo(&source, &same);
            defer landed.deinit();

            const bytes = try self.readAll(&landed);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
        }

        /// Asserts that a move will not create the directory above its target.
        ///
        /// `mv` refuses rather than building the tree, and so does this — which
        /// makes `move` stricter than a session, the one place the two disagree.
        fn moveOntoAnAbsentParentIsNotFound(self: *const Self) !void {
            var source = try self.seed("orphan.bin", BackendConformance.payload);
            defer source.deinit();
            var target = try self.node("no-such-directory/orphan.bin");
            defer target.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.move(self.io, &source, &target),
            );
        }

        /// Asserts that a file will not land on a directory address that does not
        /// exist.
        ///
        /// `mv f.txt d/` with `d` absent is an error, and so is this. Worth binding
        /// rather than leaving to each backend: on disk the platform refuses it, but
        /// `memory://` has no directory objects to refuse with, and without the rule
        /// it took the asset under a key that *is* a directory address — written,
        /// and then unreachable, because every byte operation on such an address is
        /// refused.
        fn moveOntoAnAbsentDirectoryIsNotFound(self: *const Self) !void {
            var source = try self.seed("into-nothing.bin", BackendConformance.payload);
            defer source.deinit();
            var target = try self.node("no-such-directory/");
            defer target.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.move(self.io, &source, &target),
            );

            // The asset stays where it was rather than vanishing into an address
            // nothing can read.
            const bytes = try self.readAll(&source);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
        }

        /// Asserts that moving something that is not there fails.
        fn moveMissingIsNotFound(self: *const Self) !void {
            var source = try self.node("absent-move.bin");
            defer source.deinit();
            var target = try self.node("absent-move-target.bin");
            defer target.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.move(self.io, &source, &target),
            );
        }

        /// Asserts that moving a directory takes everything beneath it.
        ///
        /// One `rename(2)` on disk and one hold of the store lock in memory, so
        /// the subtree arrives whole rather than entry by entry.
        fn moveRelocatesADirectoryTree(self: *const Self) !void {
            var leaf = try self.seed("tree-src/deep/leaf.bin", BackendConformance.payload);
            defer leaf.deinit();
            var source = try self.node("tree-src/");
            defer source.deinit();
            var target = try self.node("tree-dst/");
            defer target.deinit();

            var landed = try self.moveTo(&source, &target);
            defer landed.deinit();
            try std.testing.expect(landed.eql(&target));

            var moved = try self.node("tree-dst/deep/leaf.bin");
            defer moved.deinit();
            const bytes = try self.readAll(&moved);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.read(self.io, &leaf, .all),
            );
        }

        /// Asserts that a directory addressed without its trailing slash still moves
        /// as a directory.
        ///
        /// A trailing slash is what *marks* a directory address, but it is not the
        /// only way to name one: on disk the address resolves to a real directory,
        /// and in memory the keypath beneath it is populated — which is exactly what
        /// `exists` already answers true for. A move that only honoured the slash
        /// would disagree with `exists` about what one address names, and with the
        /// other backend about what the same call does.
        ///
        /// The nested spelling has to come from the medium too, so the address it
        /// lands at is a directory address whichever way the source was written.
        fn moveRelocatesADirectoryAddressedWithoutASlash(self: *const Self) !void {
            var leaf = try self.seed("bare-src/leaf.bin", BackendConformance.payload);
            defer leaf.deinit();
            var host = try self.seed("bare-dst/keep.bin", "keep");
            defer host.deinit();

            // No trailing slash on either end: the source names a directory all the
            // same, and the destination is one because something is already under it.
            var source = try self.node("bare-src");
            defer source.deinit();
            var target = try self.node("bare-dst");
            defer target.deinit();

            var landed = try self.moveTo(&source, &target);
            defer landed.deinit();

            var expected = try self.node("bare-dst/bare-src/");
            defer expected.deinit();
            try std.testing.expect(landed.eql(&expected));

            var moved = try self.node("bare-dst/bare-src/leaf.bin");
            defer moved.deinit();
            const bytes = try self.readAll(&moved);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.read(self.io, &leaf, .all),
            );
        }

        /// Asserts that nesting onto a populated directory of the same name fails.
        ///
        /// `mv` reports `Directory not empty` here, and `DirectoryNotEmpty` has sat
        /// in the error set for exactly this since before any operation raised it.
        fn moveOntoAPopulatedNestTargetIsRefused(self: *const Self) !void {
            var mine = try self.seed("busy-src/one.bin", "one");
            defer mine.deinit();
            var theirs = try self.seed("busy-dst/busy-src/two.bin", "two");
            defer theirs.deinit();

            var source = try self.node("busy-src/");
            defer source.deinit();
            var target = try self.node("busy-dst/");
            defer target.deinit();

            try std.testing.expectError(
                mod.StorageError.DirectoryNotEmpty,
                self.backend.move(self.io, &source, &target),
            );
        }

        /// Asserts that a removed asset is no longer readable.
        ///
        /// Deletion has to be observable through the ordinary read path, or a caller
        /// cannot tell a removal from a failure that quietly did nothing.
        fn removeDeletes(self: *const Self) !void {
            var asset = try self.seed("remove.bin", "gone");
            defer asset.deinit();

            try self.backend.remove(self.io, &asset);
            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.read(self.io, &asset, .all),
            );
        }

        /// Asserts that removing an asset that does not exist fails with
        /// `NotFound`.
        ///
        /// Failing tells a caller deleting something it believed existed that it did not;
        /// succeeding quietly would hide the disagreement.
        fn removeMissingIsNotFound(self: *const Self) !void {
            var asset = try self.node("remove-missing.bin");
            defer asset.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.remove(self.io, &asset),
            );
        }

        /// Asserts that `exists` distinguishes a stored asset from one that
        /// was never stored.
        ///
        /// Presence without moving bytes, so a caller can ask cheaply — and a wrong answer
        /// here sends it down the wrong branch before any error could surface.
        fn existsReportsPresence(self: *const Self) !void {
            var absent = try self.node("exists-absent.bin");
            defer absent.deinit();
            try std.testing.expect(!try self.backend.exists(self.io, &absent));

            var present = try self.seed("exists-present.bin", "x");
            defer present.deinit();
            try std.testing.expect(try self.backend.exists(self.io, &present));
        }

        /// Asserts that asking for free space beneath an address creates nothing.
        ///
        /// The question is meant for an address about to be created, so it is
        /// asked about one that is absent: the answer is a positive count or
        /// null for unknown, never zero, and the address is still absent after.
        fn availableSpaceCreatesNothing(self: *const Self) !void {
            var absent = try self.node("space-absent/leaf.bin");
            defer absent.deinit();
            if (try self.backend.availableSpace(self.io, &absent)) |free| {
                try std.testing.expect(free > 0);
            }
            try std.testing.expect(!try self.backend.exists(self.io, &absent));
        }

        /// Asserts that `fetchAttributes` fills in the size and modification
        /// time in place.
        ///
        /// Size and timestamps without reading the body, which is the entire reason to ask
        /// rather than read.
        fn fetchAttributesPopulatesSize(self: *const Self) !void {
            var asset = try self.seed("attrs.bin", BackendConformance.payload);
            defer asset.deinit();

            asset.clearAttributes();
            try self.backend.fetchAttributes(self.io, &asset);
            try std.testing.expectEqual(@as(?u64, BackendConformance.payload.len), asset.size);
            // Every backend records a modification time; only creation time
            // varies, so the suite asserts the one both can honour.
            try std.testing.expect(asset.modified != null);
        }

        /// Asserts that fetching attributes for an absent asset fails with
        /// `NotFound`.
        ///
        /// Attributes for something absent are not empty attributes; reporting zeroes
        /// would make a missing asset look like an empty one.
        fn fetchAttributesMissingIsNotFound(self: *const Self) !void {
            var asset = try self.node("attrs-missing.bin");
            defer asset.deinit();

            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.fetchAttributes(self.io, &asset),
            );
        }

        /// Asserts that enumeration is recursive rather than one level deep.
        ///
        /// Directories are a real hierarchy on disk and implicit prefixes in memory, so a
        /// walk that stopped at direct children would mean different things per backend.
        fn enumerateFindsAssetsUnderPrefix(self: *const Self) !void {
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

        /// Asserts that an exclusive session holds off another until it commits,
        /// and that the other then reads the commit.
        ///
        /// - `other`: A second backend of the same kind, for the second session.
        fn anExclusiveSessionHoldsOffAnotherUntilSaved(self: *const Self, other: *Backend) !void {
            var asset = try self.seed("excl/held.bin", "before");
            defer asset.deinit();
            var second = try self.node("excl/held.bin");
            defer second.deinit();

            try self.backend.openExclusive(self.io, &asset);
            defer self.backend.close(self.io);
            var writer: ExclusiveWriter(Backend) = .{
                .backend = other,
                .allocator = self.allocator,
                .io = self.io,
                .node = &second,
            };
            var task = try self.io.concurrent(ExclusiveWriter(Backend).run, .{&writer});
            // On a failure, the lock goes and the writer is waited out, so it never
            // outlives `writer` and `second`.
            errdefer {
                self.backend.close(self.io);
                task.await(self.io) catch |err| log.warn("second writer failed while unwinding [{any}]", .{err});
            }
            try self.backend.append(self.io, &asset, "after");
            try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(100), .clock = .awake }, self.io);
            try std.testing.expect(!writer.opened.load(.acquire));

            try self.backend.save(self.io, &asset);
            try task.await(self.io);
            try std.testing.expectEqualStrings("after", writer.seen[0..writer.seen_length]);
        }

        /// Asserts that closing an exclusive session lets the next one open, the
        /// asset untouched.
        ///
        /// - `other`: A second backend of the same kind, for the second session.
        fn closingAnExclusiveSessionLetsTheNextOpen(self: *const Self, other: *Backend) !void {
            var asset = try self.seed("excl/closed.bin", "kept");
            defer asset.deinit();
            var second = try self.node("excl/closed.bin");
            defer second.deinit();

            try self.backend.openExclusive(self.io, &asset);
            errdefer self.backend.close(self.io);
            var writer: ExclusiveWriter(Backend) = .{
                .backend = other,
                .allocator = self.allocator,
                .io = self.io,
                .node = &second,
            };
            var task = try self.io.concurrent(ExclusiveWriter(Backend).run, .{&writer});
            // On a failure, the lock goes and the writer is waited out, so it never
            // outlives `writer` and `second`.
            errdefer {
                self.backend.close(self.io);
                task.await(self.io) catch |err| log.warn("second writer failed while unwinding [{any}]", .{err});
            }
            try self.backend.append(self.io, &asset, "dropped");
            try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(100), .clock = .awake }, self.io);
            try std.testing.expect(!writer.opened.load(.acquire));

            self.backend.close(self.io);
            try task.await(self.io);
            try std.testing.expectEqualStrings("kept", writer.seen[0..writer.seen_length]);
        }

        /// Asserts that a node refuses a second session before waiting on its
        /// own lock, and that a directory has none.
        fn anExclusiveSessionIsRefusedWhereNoneCanOpen(self: *const Self) !void {
            var asset = try self.node("excl/twice.bin");
            defer asset.deinit();
            try self.backend.openExclusive(self.io, &asset);
            defer self.backend.close(self.io);
            try std.testing.expectError(mod.StorageError.Permanent, self.backend.openExclusive(self.io, &asset));

            var directory = try self.node("excl/");
            defer directory.deinit();
            try std.testing.expectError(mod.StorageError.NotADirectory, self.backend.openExclusive(self.io, &directory));
        }

        /// Asserts that an exclusive session's lock file is never an asset: an
        /// absent asset stays absent, and nothing extra lists or enumerates.
        fn aLockFileIsNotAnAsset(self: *const Self) !void {
            var kept = try self.seed("exls/kept.bin", "k");
            defer kept.deinit();
            var absent = try self.node("exls/absent.bin");
            defer absent.deinit();

            try self.backend.openExclusive(self.io, &absent);
            self.backend.close(self.io);
            try self.backend.openExclusive(self.io, &kept);
            self.backend.close(self.io);
            try std.testing.expect(!try self.backend.exists(self.io, &absent));

            const urls = try self.collectListing("exls/");
            defer self.freeListing(urls);
            try std.testing.expectEqual(1, urls.len);
            try std.testing.expect(std.mem.endsWith(u8, urls[0], "/exls/kept.bin"));

            var directory = try self.node("exls/");
            defer directory.deinit();
            var iterator = try self.backend.enumerate(self.io, &directory);
            defer iterator.close();
            var seen: usize = 0;
            while (try iterator.next()) |url| {
                try std.testing.expect(std.mem.endsWith(u8, url, "kept.bin"));
                seen += 1;
            }
            try std.testing.expectEqual(1, seen);
        }

        /// Asserts that enumeration matches on the path separator.
        ///
        /// A sibling sharing a name prefix with the directory — `pre.bin`
        /// alongside `pre/` — is not treated as being inside it, so a walk
        /// cannot yield an address the caller never asked about.
        fn enumerateDoesNotMatchSiblingNamePrefix(self: *const Self) !void {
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

        /// Asserts that an address ending in a separator is rejected by the
        /// asset operations.
        ///
        /// A trailing separator names a directory, and a directory holds no
        /// bytes, so the byte operations report `NotADirectory` rather than
        /// inventing contents for it. This is the guarantee `isDirectory` is
        /// load-bearing for on the four local backends.
        fn directoryAddressIsRejected(self: *const Self) !void {
            var directory = try self.node("a-directory/");
            defer directory.deinit();

            try std.testing.expectError(
                mod.StorageError.NotADirectory,
                self.backend.read(self.io, &directory, .all),
            );
            try std.testing.expectError(
                mod.StorageError.NotADirectory,
                self.backend.open(self.io, &directory),
            );
        }

        /// Opens a listing of `name` and collects every URL it yields.
        ///
        /// A listing's order is not part of the contract, so the cases assert on
        /// the collected set rather than on a sequence.
        ///
        /// - `name`: The directory's name within the case's prefix.
        /// - Returns: The yielded URLs, each owned by the caller, in the slice the
        ///   caller frees.
        fn collectListing(self: *const Self, name: []const u8) ![][]const u8 {
            var directory = try self.node(name);
            defer directory.deinit();

            var listing = try self.backend.list(self.io, &directory);
            defer listing.close();

            var urls: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (urls.items) |url| {
                    self.allocator.free(url);
                }
                urls.deinit(self.allocator);
            }
            while (try listing.next()) |url| {
                const copy = try self.allocator.dupe(u8, url);
                errdefer self.allocator.free(copy);
                try urls.append(self.allocator, copy);
            }
            return urls.toOwnedSlice(self.allocator);
        }

        /// Releases what `collectListing` handed back.
        ///
        /// - `urls`: The collected URLs.
        fn freeListing(self: *const Self, urls: [][]const u8) void {
            for (urls) |url| {
                self.allocator.free(url);
            }
            self.allocator.free(urls);
        }

        /// Asserts that creating a directory that is already there succeeds.
        ///
        /// A caller preparing a tree should not have to ask first, and asking first
        /// could never be race-free anyway. The mode is accepted either way; whether
        /// it is kept is the medium's business and is asserted where there is one.
        fn createDirectoryToleratesAnExistingOne(self: *const Self) !void {
            var directory = try self.node("mkdir/deep/leaf/");
            defer directory.deinit();

            try self.backend.createDirectory(self.io, &directory, null);
            try self.backend.createDirectory(self.io, &directory, null);
            try self.backend.createDirectory(self.io, &directory, 0o755);
        }

        /// Asserts that a directory will not be created where an asset stands,
        /// at the address itself or at any parent.
        ///
        /// A directory and an asset cannot share an address, and reporting the
        /// collision is what stops a caller building a tree it can never populate.
        fn createDirectoryRefusesAnAssetInTheWay(self: *const Self) !void {
            var asset = try self.seed("mkdir-occupied.bin", "x");
            defer asset.deinit();

            var leaf = try self.node("mkdir-occupied.bin/");
            defer leaf.deinit();
            try std.testing.expectError(
                mod.StorageError.NotADirectory,
                self.backend.createDirectory(self.io, &leaf, null),
            );

            var below = try self.node("mkdir-occupied.bin/below/");
            defer below.deinit();
            try std.testing.expectError(
                mod.StorageError.NotADirectory,
                self.backend.createDirectory(self.io, &below, null),
            );
        }

        /// Asserts that a created directory takes an asset and then lists it.
        ///
        /// Only what every backend guarantees: `memory://` stores nothing for an
        /// empty directory, so the directory is asserted once something is beneath
        /// it rather than the moment it is created.
        fn aCreatedDirectoryHoldsWhatIsStoredBeneathIt(self: *const Self) !void {
            var directory = try self.node("mkdir-tree/");
            defer directory.deinit();
            try self.backend.createDirectory(self.io, &directory, null);

            var leaf = try self.seed("mkdir-tree/leaf.bin", "leaf");
            defer leaf.deinit();
            try std.testing.expect(try self.backend.exists(self.io, &directory));

            const urls = try self.collectListing("mkdir-tree/");
            defer self.freeListing(urls);
            try std.testing.expectEqual(1, urls.len);
            try std.testing.expect(std.mem.endsWith(u8, urls[0], "/mkdir-tree/leaf.bin"));
        }

        /// Asserts that setting a mode needs something to set it on.
        ///
        /// Absent is `NotFound`, as for every other operation on something that is
        /// not there; an asset and a directory both take one.
        fn setPermissionsRequiresPresence(self: *const Self) !void {
            var missing = try self.node("chmod-missing.bin");
            defer missing.deinit();
            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.setPermissions(self.io, &missing, 0o600),
            );

            var asset = try self.seed("chmod/asset.bin", "x");
            defer asset.deinit();
            try self.backend.setPermissions(self.io, &asset, 0o600);

            var directory = try self.node("chmod/");
            defer directory.deinit();
            try self.backend.setPermissions(self.io, &directory, 0o700);
        }

        /// Asserts that a listing is one level deep and marks its directories.
        ///
        /// The difference from `enumerate` is the whole point: the immediate
        /// children, a subdirectory once however much is beneath it, and never
        /// anything further down. A child directory is spelled so that a node
        /// built from it answers `isDirectory` — which is what lets a caller
        /// descend by listing it in turn.
        fn listYieldsImmediateChildren(self: *const Self) !void {
            var one = try self.seed("ls/one.bin", "1");
            defer one.deinit();
            var two = try self.seed("ls/sub/two.bin", "2");
            defer two.deinit();
            var three = try self.seed("ls/sub/deeper/three.bin", "3");
            defer three.deinit();

            // With and without the trailing slash, which name the same directory.
            for ([_][]const u8{ "ls/", "ls" }) |name| {
                const urls = try self.collectListing(name);
                defer self.freeListing(urls);
                try std.testing.expectEqual(2, urls.len);

                var assets: usize = 0;
                var directories: usize = 0;
                for (urls) |url| {
                    var child = try mod.Node.init(self.allocator, self.io, .{ .block = .empty }, url);
                    defer child.deinit();
                    if (child.isDirectory()) {
                        try std.testing.expect(std.mem.endsWith(u8, url, "/ls/sub/"));
                        directories += 1;
                    } else {
                        try std.testing.expect(std.mem.endsWith(u8, url, "/ls/one.bin"));
                        assets += 1;
                    }
                }
                try std.testing.expectEqual(1, assets);
                try std.testing.expectEqual(1, directories);
            }
        }

        /// Asserts that a listing matches on the path separator.
        ///
        /// The same guarantee `enumerate` makes: `lsp.bin` shares a name prefix
        /// with `lsp/` without being inside it.
        fn listDoesNotMatchSiblingNamePrefix(self: *const Self) !void {
            var inside = try self.seed("lsp/inside.bin", "in");
            defer inside.deinit();
            var sibling = try self.seed("lsp.bin", "out");
            defer sibling.deinit();

            const urls = try self.collectListing("lsp/");
            defer self.freeListing(urls);
            try std.testing.expectEqual(1, urls.len);
            try std.testing.expect(std.mem.endsWith(u8, urls[0], "/lsp/inside.bin"));
        }

        /// Asserts that a listed address reaches the asset it names.
        ///
        /// A listing is only useful if what it yields can be addressed again, by
        /// this backend, without the caller rebuilding anything.
        fn listedAddressesRoundTrip(self: *const Self) !void {
            var asset = try self.seed("ls-trip/asset.bin", BackendConformance.payload);
            defer asset.deinit();

            const urls = try self.collectListing("ls-trip/");
            defer self.freeListing(urls);
            try std.testing.expectEqual(1, urls.len);

            var listed = try mod.Node.init(self.allocator, self.io, .{ .block = .empty }, urls[0]);
            defer listed.deinit();
            try std.testing.expect(listed.eql(&asset));
            const bytes = try self.readAll(&listed);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
        }

        /// Asserts that listing a directory that is not there fails with
        /// `NotFound`.
        ///
        /// An empty listing would make a typo'd address look like an empty
        /// directory.
        fn listMissingIsNotFound(self: *const Self) !void {
            var directory = try self.node("ls-absent/");
            defer directory.deinit();
            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.list(self.io, &directory),
            );
        }

        /// Asserts that removing a tree takes everything beneath it, however deep.
        ///
        /// The whole point of the recursive form: afterwards the directory is gone
        /// and so is every asset it held, with or without the trailing slash.
        fn removeTreeDeletesEverythingBeneath(self: *const Self) !void {
            for ([_][]const u8{ "rmtree-slash", "rmtree-bare" }) |root| {
                const shallow_name = try self.allocator.print("{s}/a.bin", .{root});
                defer self.allocator.free(shallow_name);
                const deep_name = try self.allocator.print("{s}/sub/deeper/b.bin", .{root});
                defer self.allocator.free(deep_name);
                var shallow = try self.seed(shallow_name, "a");
                defer shallow.deinit();
                var deep = try self.seed(deep_name, "b");
                defer deep.deinit();

                const spelled = if (std.mem.endsWith(u8, root, "slash"))
                    try self.allocator.print("{s}/", .{root})
                else
                    try self.allocator.dupe(u8, root);
                defer self.allocator.free(spelled);
                var directory = try self.node(spelled);
                defer directory.deinit();

                try self.backend.removeTree(self.io, &directory);
                try std.testing.expect(!try self.backend.exists(self.io, &directory));
                try std.testing.expectError(mod.StorageError.NotFound, self.backend.read(self.io, &shallow, .all));
                try std.testing.expectError(mod.StorageError.NotFound, self.backend.read(self.io, &deep, .all));
            }
        }

        /// Asserts that removing a tree matches on the path separator.
        ///
        /// `rmp.bin` shares a name prefix with `rmp/` without being inside it, so
        /// it has to survive the removal.
        fn removeTreeLeavesASiblingNamePrefix(self: *const Self) !void {
            var inside = try self.seed("rmp/in.bin", "in");
            defer inside.deinit();
            var sibling = try self.seed("rmp.bin", "out");
            defer sibling.deinit();

            var directory = try self.node("rmp/");
            defer directory.deinit();
            try self.backend.removeTree(self.io, &directory);

            const bytes = try self.readAll(&sibling);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings("out", bytes);
        }

        /// Asserts that removing a tree that is not there fails with `NotFound`.
        ///
        /// The same reasoning as `remove`: a caller deleting something it believed
        /// existed learns that it did not.
        fn removeTreeMissingIsNotFound(self: *const Self) !void {
            var directory = try self.node("rmtree-absent/");
            defer directory.deinit();
            try std.testing.expectError(
                mod.StorageError.NotFound,
                self.backend.removeTree(self.io, &directory),
            );
        }

        /// Asserts that removing a tree at an asset fails and leaves the asset.
        ///
        /// `remove` is the asset operation; a recursive removal aimed at a file is a
        /// caller who meant something else, and deleting it anyway would hide that.
        fn removeTreeOnAnAssetIsNotADirectory(self: *const Self) !void {
            var asset = try self.seed("rmtree-asset.bin", BackendConformance.payload);
            defer asset.deinit();
            try std.testing.expectError(
                mod.StorageError.NotADirectory,
                self.backend.removeTree(self.io, &asset),
            );

            const bytes = try self.readAll(&asset);
            defer self.allocator.free(bytes);
            try std.testing.expectEqualStrings(BackendConformance.payload, bytes);
        }

        /// Asserts that listing an asset fails with `NotADirectory`.
        ///
        /// An asset has no children, and saying so is different from saying it is
        /// not there.
        fn listAnAssetIsNotADirectory(self: *const Self) !void {
            var asset = try self.seed("ls-asset.bin", "x");
            defer asset.deinit();
            try std.testing.expectError(
                mod.StorageError.NotADirectory,
                self.backend.list(self.io, &asset),
            );
        }
    };
}

/// The behavioural specification the local backends must satisfy, executable.
///
/// Generic over the backend type and run unchanged against each one, so a
/// behavioural change has to hold everywhere rather than in whichever backend the
/// author had in mind.
///
/// **`http://` is deliberately not enrolled.** A remote endpoint cannot satisfy
/// this: it has no listing verb, no way to shrink an object to a chosen length,
/// and its ranged writes depend on server support. Splitting these cases into a
/// core every backend runs and an extended half only some do was rejected — it
/// would buy coverage by making the specification conditional, which is the one
/// thing it exists not to be. That backend gets focused tests of its own instead.
///
/// This is the Zig counterpart of the Swift package's `StorageServiceConformance`,
/// and per the port plan it is the *only* place the behavioural matrix lives — the
/// Swift wrapper's tests cover the FFI boundary, not these semantics.
///
/// It asserts only what every backend it binds guarantees. In particular it never
/// asserts that a write populates the node's attributes: memory does, disk
/// deliberately does not, and attributes are therefore always checked through
/// `fetchAttributes`.
pub const BackendConformance = struct {
    const Self = @This();

    /// Bytes used by the round-trip cases.
    const payload: []const u8 = "0123456789";

    /// Runs every case in the specification against `backend`.
    ///
    /// This is the entry point a backend's own test file calls, and the only one: the
    /// cases run in a fixed order and the first failure ends the run, so a report
    /// names the earliest broken guarantee rather than all of them. The prefix must
    /// address a location the backend can write to and that the caller is willing to
    /// see assets appear beneath — the cases seed and remove their own, but they do
    /// not clean up a directory they did not create. Fails with whatever the backend
    /// or an assertion reported.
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
        try context.sessionReplacesExisting();
        try context.sessionStreamsInChunks();
        try context.streamedSessionReplacesExisting();
        try context.readMissingIsNotFound();
        try context.readSliceIsRebased();
        try context.readPastEndIsEmpty();
        try context.streamMatchesRead();
        try context.writeRequiresExisting();
        try context.writeOverwritesInPlace();
        try context.writeExtendsContiguously();
        try context.writeBeyondEndFails();
        try context.writeHonoursLengthCap();
        try context.stagedContentsAreInvisibleUntilCommit();
        try context.closeDiscardsAStagedWrite();
        try context.aSessionStartsEmpty();
        try context.aSessionCreatesWhatIsAbsent();
        try context.isOpenTracksTheSession();
        try context.aSecondSessionIsRejected();
        try context.anEmptyAssetIsDistinctFromAMissingOne();
        try context.inPlaceMutationsFollowACommit();
        try context.saveLeavesContentsUnchanged();
        try context.appendRequiresExisting();
        try context.appendExtends();
        try context.truncateShrinks();
        try context.truncateNeverExtends();
        try context.truncateRequiresExisting();
        try context.removeDeletes();
        try context.removeMissingIsNotFound();
        try context.moveRenamesWhenTheTargetIsAbsent();
        try context.moveReplacesAnExistingTarget();
        try context.moveNestsIntoAnExistingDirectory();
        try context.moveOntoItselfDoesNothing();
        try context.moveOntoAnAbsentParentIsNotFound();
        try context.moveOntoAnAbsentDirectoryIsNotFound();
        try context.moveMissingIsNotFound();
        try context.moveRelocatesADirectoryTree();
        try context.moveRelocatesADirectoryAddressedWithoutASlash();
        try context.moveOntoAPopulatedNestTargetIsRefused();
        try context.existsReportsPresence();
        try context.availableSpaceCreatesNothing();
        try context.fetchAttributesPopulatesSize();
        try context.fetchAttributesMissingIsNotFound();
        try context.enumerateFindsAssetsUnderPrefix();
        try context.enumerateDoesNotMatchSiblingNamePrefix();
        try context.directoryAddressIsRejected();
        try context.createDirectoryToleratesAnExistingOne();
        try context.createDirectoryRefusesAnAssetInTheWay();
        try context.aCreatedDirectoryHoldsWhatIsStoredBeneathIt();
        try context.setPermissionsRequiresPresence();
        try context.listYieldsImmediateChildren();
        try context.listDoesNotMatchSiblingNamePrefix();
        try context.listedAddressesRoundTrip();
        try context.listMissingIsNotFound();
        try context.listAnAssetIsNotADirectory();
        try context.removeTreeDeletesEverythingBeneath();
        try context.removeTreeLeavesASiblingNamePrefix();
        try context.removeTreeMissingIsNotFound();
        try context.removeTreeOnAnAssetIsNotADirectory();
    }

    /// Runs the exclusive-session cases against `backend`: for the backends that
    /// keep a lock file beside an asset (`file://`, `container://`), on the same
    /// terms as `runAll`.
    ///
    /// - `Backend`: The backend type under test.
    /// - `backend`: The backend under test.
    /// - `other`: A second backend like it, for a second session at once (a
    ///   backend holds one session).
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation the operation runs under.
    /// - `prefix`: URL prefix such that `prefix ++ "/name"` addresses a writable asset.
    pub fn runExclusive(comptime Backend: type, backend: *Backend, other: *Backend, allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) !void {
        const context: Context(Backend) = .{
            .backend = backend,
            .allocator = allocator,
            .io = io,
            .prefix = prefix,
        };

        try context.anExclusiveSessionHoldsOffAnotherUntilSaved(other);
        try context.closingAnExclusiveSessionLetsTheNextOpen(other);
        try context.anExclusiveSessionIsRefusedWhereNoneCanOpen();
        try context.aLockFileIsNotAnAsset();
    }

    /// Asserts that a backend with no directories refuses every directory operation
    /// with `Unsupported`.
    ///
    /// The counterpart to `runAll` for `bundle://` and `http://`, which cannot run the
    /// full suite — one is read-only and the other has no listing — but must still
    /// answer them the same way wherever they are asked. Every spelling is tried, a
    /// mode and none, a directory address and an asset one, so no argument can slip
    /// a backend past the refusal. Fails with whatever the backend or an assertion
    /// reported.
    ///
    /// - `Backend`: The backend type under test.
    /// - `backend`: The backend under test.
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation the operation runs under.
    /// - `prefix`: URL prefix such that `prefix ++ "/name"` addresses the backend.
    pub fn runDirectoryUnsupported(comptime Backend: type, backend: *Backend, allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) !void {
        for ([_][]const u8{ "dir/", "asset.json" }) |name| {
            const url = try allocator.print("{s}/{s}", .{ prefix, name });
            defer allocator.free(url);
            var node = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
            defer node.deinit();

            try std.testing.expectError(mod.StorageError.Unsupported, backend.createDirectory(io, &node, null));
            try std.testing.expectError(mod.StorageError.Unsupported, backend.createDirectory(io, &node, 0o700));
            try std.testing.expectError(mod.StorageError.Unsupported, backend.setPermissions(io, &node, 0o600));
            try std.testing.expectError(mod.StorageError.Unsupported, backend.list(io, &node));
            try std.testing.expectError(mod.StorageError.Unsupported, backend.removeTree(io, &node));
            try std.testing.expectError(mod.StorageError.Unsupported, backend.removeTemps(io, &node, .fromSeconds(0)));
        }
    }

    /// Asserts that a backend with no files behind its addresses refuses a raw file
    /// handle, link resolution and an exclusive session with `Unsupported`, and
    /// answers free space with null.
    ///
    /// For `memory://`, `bundle://` and `http://`. Every mode is tried, created or
    /// not, on a directory address and an asset one, so no argument can slip a
    /// backend past the refusal.
    ///
    /// - `Backend`: The backend type under test.
    /// - `backend`: The backend under test.
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation the operation runs under.
    /// - `prefix`: URL prefix such that `prefix ++ "/name"` addresses the backend.
    pub fn runFileUnsupported(comptime Backend: type, backend: *Backend, allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) !void {
        for ([_][]const u8{ "dir/", "asset.json" }) |name| {
            const url = try allocator.print("{s}/{s}", .{ prefix, name });
            defer allocator.free(url);
            var node = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
            defer node.deinit();

            for ([_]mod.OpenFileMode{ .read, .write, .append }) |mode| {
                for ([_]bool{ false, true }) |create| {
                    try std.testing.expectError(mod.StorageError.Unsupported, backend.openFile(io, &node, .{ .mode = mode, .create = create }));
                }
            }
            try std.testing.expectError(mod.StorageError.Unsupported, backend.resolveLinks(io, &node));
            try std.testing.expectError(mod.StorageError.Unsupported, backend.openExclusive(io, &node));
            try std.testing.expectError(mod.StorageError.Unsupported, backend.readLink(io, &node));
            try std.testing.expectError(mod.StorageError.Unsupported, backend.createLink(io, &node, "elsewhere"));
            // Nor a volume: the free-space question has no answer here, which is
            // null rather than a refusal.
            try std.testing.expectEqual(@as(?u64, null), try backend.availableSpace(io, &node));
        }
    }
};
