const std = @import("std");
const log = std.log.scoped(.zigstorage_web_handler);
const mod = @import("module.zig");

/// One answer, ready to be written to a client.
///
/// Carries the body it owns rather than borrowing it, because every handler
/// builds its answer from bytes the storage layer allocated and the socket write
/// happens after those have been released.
pub const Reply = struct {
    const Self = @This();

    status: std.http.Status = .ok,
    content_type: []const u8 = "application/json",
    /// Owned by whoever built the reply, and freed with `deinit`.
    body: []u8,

    /// Releases the reply's body.
    ///
    /// Every handler allocates its body from the caller's allocator, so a caller
    /// that has written the reply releases it the same way regardless of which
    /// handler produced it.
    ///
    /// - `allocator`: The allocator the body was drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        self.body = &.{};
    }
};

/// The demo's HTTP surface over the storage module.
///
/// Every route below is one call into the library and nothing else — the point of
/// the demo is that a create is `open`/`append`/`save`, a list is `enumerate`, and
/// a partial JSON update is `setKeyData`, with no logic of its own in between.
///
/// It addresses `memory://`, so a run owns nothing on disk and starts empty. That
/// also makes the demo a live illustration of the shared-store rule: every request
/// builds its own `Node` at the same address and they all see one asset.
pub const Handler = struct {
    const Self = @This();

    /// Most entries one disk listing reports. A working directory can hold a great
    /// many files, and a demo listing is not the place to find that out.
    const disk_list_max: usize = 500;

    /// Subdirectory of the working directory that writes are confined to.
    pub const scratch_name: []const u8 = "zigstorage-demo";

    allocator: std.mem.Allocator,
    io: std.Io,
    /// Only `container://` reads this, and the demo addresses `memory://` and
    /// `file://`, but a node takes one at `init` regardless.
    environ: std.process.Environ,
    /// Absolute path of the working directory, resolved once at startup. Reads and
    /// listings are confined to it.
    disk_root: []const u8,
    /// Absolute path of the one directory writes and deletes may touch.
    disk_scratch: []const u8,
    /// Whether the disk routes answer at all. Off until a caller turns them on.
    ///
    /// Atomic because connections are served concurrently, and one may turn the
    /// gate while another is checking it.
    disk_enabled: std.atomic.Value(bool) = .init(false),

    /// Creates the API surface.
    ///
    /// Holds no storage state of its own: the assets live in the process-wide
    /// `memory://` store, which outlives every node any handler builds.
    ///
    /// - `allocator`: Allocator replies and nodes are drawn from.
    /// - `io`: I/O implementation every storage operation runs under.
    /// - `environ`: Process environment handed to each node.
    /// - Returns: The initialised value, with disk access off.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !Self {
        // Resolved once, at startup, so the roots are fixed for the process: one
        // that re-read the working directory per request could be moved out from
        // under its own confinement.
        const root = blk: {
            const current = try std.process.currentPathAlloc(io, allocator);
            // Freed on every path out of this block, success included — an `errdefer`
            // beside an explicit free once released it twice when the next
            // allocation failed.
            defer allocator.free(current);
            const trimmed = std.mem.trimEnd(u8, current, "/\\");
            const directory = if (trimmed.len == 0) current else trimmed;
            break :blk try allocator.dupe(u8, directory);
        };
        errdefer allocator.free(root);

        const scratch = try allocator.print("{s}/{s}", .{ root, Self.scratch_name });
        return Self{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .disk_root = root,
            .disk_scratch = scratch,
        };
    }

    /// Releases the API surface.
    ///
    /// The `memory://` assets belong to the process-wide store and outlive this
    /// value, which is the whole reason a handler can build a node per request and
    /// still see what the last one wrote. Only the resolved roots are freed; nothing
    /// on disk is touched.
    pub fn deinit(self: *Self) void {
        self.allocator.free(self.disk_scratch);
        self.allocator.free(self.disk_root);
    }

    /// Lists every asset the demo holds, with its size.
    ///
    /// Walks the store rather than tracking what it has written, so the listing is
    /// whatever is actually stored — including anything a second client added. An
    /// empty store lists nothing rather than failing.
    ///
    /// - Returns: A JSON array of `{ "key", "url", "size" }`, owned by the caller.
    pub fn list(self: *const Self) mod.zigstorage.StorageError!Reply {
        var directory = try self.node("");
        defer directory.deinit();

        var walk = try directory.enumerate();
        defer walk.close();

        var body: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body.deinit();
        var writer = std.json.Stringify{ .writer = &body.writer, .options = .{ .whitespace = .indent_2 } };

        Self.begin(&writer, .array) catch return mod.zigstorage.StorageError.OutOfMemory;
        while (try walk.next()) |url| {
            // A fresh node per entry: the walk yields addresses, and an address is
            // all a node needs to answer for the asset behind it.
            var entry = mod.zigstorage.Node.init(self.allocator, self.io, self.environ, url) catch continue;
            defer entry.deinit();
            // Advisory: an entry whose attributes cannot be read is still listed,
            // with a null size, rather than failing the whole listing.
            entry.fetchAttributes() catch |err| {
                log.debug("{s}:{d} :: listing attributes [{s}] [{t}]", .{
                    @src().file, @src().line, url, err,
                });
            };

            Self.writeEntry(&writer, &entry) catch return mod.zigstorage.StorageError.OutOfMemory;
        }
        writer.endArray() catch return mod.zigstorage.StorageError.OutOfMemory;

        return Reply{ .body = body.toOwnedSlice() catch return mod.zigstorage.StorageError.OutOfMemory };
    }

    /// Reads one asset's bytes.
    ///
    /// The bytes are returned as stored, under the content type the asset was
    /// created with, so what a browser gets back is what was put in.
    ///
    /// - `key`: The asset's key beneath the demo prefix.
    /// - Returns: The asset's bytes, owned by the caller.
    pub fn read(self: *const Self, key: []const u8) mod.zigstorage.StorageError!Reply {
        var asset = try self.node(key);
        defer asset.deinit();

        const bytes = try asset.read(.all);
        errdefer self.allocator.free(bytes);
        // Advisory: the bytes are already in hand, so a failure here costs the
        // recorded content type and nothing else.
        asset.fetchAttributes() catch |err| {
            log.debug("{s}:{d} :: read attributes [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
        };

        // Mapped onto a static string, which is what lets the reply outlive the
        // node whose attribute it was read from.
        const kind = Self.remember(asset.effectiveContentType());

        return Reply{ .body = bytes, .content_type = kind };
    }

    /// Replaces one asset's whole body, creating it when it is not there.
    ///
    /// A session — `open`, `append`, `save` — so a reader sees the previous
    /// contents or the new ones and never a half-written asset, which is what the
    /// demo is here to show. There is no separate create: replacing something
    /// absent stores it.
    ///
    /// - `key`: The asset's key beneath the demo prefix.
    /// - `bytes`: The new contents.
    /// - `content_type`: Type to record, or null to infer it from the key.
    /// - Returns: A JSON summary of what was stored, owned by the caller.
    pub fn replace(self: *const Self, key: []const u8, bytes: []const u8, content_type: ?[]const u8) mod.zigstorage.StorageError!Reply {
        var asset = try self.node(key);
        defer asset.deinit();

        if (content_type) |kind| {
            try asset.setContentType(kind);
        }

        try asset.open();
        errdefer asset.close();
        try asset.append(bytes);
        try asset.save();

        // Advisory: the commit already landed, so a failure here costs the size in
        // the reply rather than the write.
        asset.fetchAttributes() catch |err| {
            log.debug("{s}:{d} :: post-commit attributes [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
        };
        return self.describe(&asset);
    }

    /// Deletes one asset.
    ///
    /// Fails rather than succeeding quietly when the key holds nothing, so a demo
    /// client deleting something it believed was there is told that it was not.
    ///
    /// - `key`: The asset's key beneath the demo prefix.
    /// - Returns: An empty JSON object, owned by the caller.
    pub fn remove(self: *const Self, key: []const u8) mod.zigstorage.StorageError!Reply {
        var asset = try self.node(key);
        defer asset.deinit();

        try asset.remove();
        return Reply{ .body = self.allocator.dupe(u8, "{}") catch {
            return mod.zigstorage.StorageError.OutOfMemory;
        } };
    }

    /// Moves an asset within the shared `memory://` store.
    ///
    /// One call into `Node`, like every other route. A destination that is already a
    /// populated keypath takes the asset inside it under its own name, so the address
    /// it lands at is not always the one asked for — which is why the reply carries
    /// it back rather than the caller assuming.
    ///
    /// - `key`: The asset to move.
    /// - `destination`: Where to move it, as a key beneath the same store.
    /// - Returns: The address it landed at, as JSON; the caller owns the body.
    pub fn move(self: *const Self, key: []const u8, destination: []const u8) mod.zigstorage.StorageError!Reply {
        var asset = try self.node(key);
        defer asset.deinit();
        var target = try self.node(destination);
        defer target.deinit();

        return self.moved(&asset, &target);
    }

    /// Reads the whole JSON store document.
    ///
    /// Best-effort, exactly as the format layer is: a store nothing has written
    /// yet reads as an empty object rather than an error, so a client has nothing
    /// to special-case on first load.
    ///
    /// - Returns: The document, owned by the caller.
    pub fn storeLoad(self: *const Self) mod.zigstorage.StorageError!Reply {
        var document = try self.storeNode();
        defer document.deinit();

        const data = mod.zigstorage.JsonFormat.loadData(&document) orelse {
            return Reply{ .body = self.allocator.dupe(u8, "{}") catch {
                return mod.zigstorage.StorageError.OutOfMemory;
            } };
        };
        return Reply{ .body = data };
    }

    /// Writes one top-level key of the JSON store, leaving its siblings alone.
    ///
    /// The operation the format layer exists for: several stores share one
    /// document, each owning one key. A document that could not be read is not
    /// overwritten — that refusal is what stops one failed read from dropping
    /// every other key.
    ///
    /// - `key`: The top-level key to write.
    /// - `json`: The key's new value, as JSON text.
    /// - Returns: The whole document as it now stands, owned by the caller.
    pub fn storeSet(self: *const Self, key: []const u8, json: []const u8) mod.zigstorage.StorageError!Reply {
        // The client's mistake, not the store's, so it is `400` rather than the `500`
        // a refused write maps to.
        const valid = std.json.validate(self.allocator, json) catch return mod.zigstorage.StorageError.OutOfMemory;
        if (!valid) {
            const body = self.allocator.dupe(u8, "{\"error\":\"the value is not JSON\"}") catch return mod.zigstorage.StorageError.OutOfMemory;
            return Reply{ .status = .bad_request, .body = body };
        }

        var document = try self.storeNode();
        defer document.deinit();

        if (!mod.zigstorage.JsonFormat.setKeyData(&document, key, json)) {
            log.debug("{s}:{d} :: store refused key [{s}]", .{ @src().file, @src().line, key });
            return mod.zigstorage.StorageError.Permanent;
        }
        return self.storeLoad();
    }

    /// Reports whether disk access is on, and which directories it covers.
    ///
    /// Always answers, even while disk access is off, because a client needs to
    /// know what it would be turning on before it does.
    ///
    /// - Returns: A JSON object describing the gate, owned by the caller.
    pub fn diskStatus(self: *const Self) mod.zigstorage.StorageError!Reply {
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body.deinit();
        var writer = std.json.Stringify{ .writer = &body.writer, .options = .{ .whitespace = .indent_2 } };

        self.writeStatus(&writer) catch return mod.zigstorage.StorageError.OutOfMemory;
        return Reply{ .body = body.toOwnedSlice() catch return mod.zigstorage.StorageError.OutOfMemory };
    }

    /// Turns disk access on or off.
    ///
    /// The gate is server-side: the page's checkbox calls this rather than deciding
    /// for itself, because a control in a page is a convenience and never a
    /// boundary.
    ///
    /// - `on`: Whether the disk routes should answer.
    /// - Returns: The gate's new state, owned by the caller.
    pub fn diskEnable(self: *Self, on: bool) mod.zigstorage.StorageError!Reply {
        self.setDiskEnabled(on);
        return self.diskStatus();
    }

    /// Lists what is on disk beneath the working directory.
    ///
    /// The same `enumerate` the `memory://` listing uses, over a different scheme —
    /// which is the point: one call answers for both. A large working directory
    /// produces a large listing, since the walk is recursive. Refused with
    /// `Permission` while disk access is off.
    ///
    /// - Returns: A JSON array of `{ "key", "url", "size" }`, owned by the caller.
    pub fn diskList(self: *const Self) mod.zigstorage.StorageError!Reply {
        // An empty key addresses the root itself, which is the directory the walk
        // runs over.
        var directory = try self.confined(self.disk_root, "");
        defer directory.deinit();

        var walk = try directory.enumerate();
        defer walk.close();

        var body: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body.deinit();
        var writer = std.json.Stringify{ .writer = &body.writer, .options = .{ .whitespace = .indent_2 } };

        Self.begin(&writer, .array) catch return mod.zigstorage.StorageError.OutOfMemory;
        var seen: usize = 0;
        while (try walk.next()) |found| {
            // Bounded: a working directory can hold a great many files, and a demo
            // listing is not the place to discover that.
            if (seen >= Self.disk_list_max) {
                break;
            }
            seen += 1;

            var entry = self.entryNode(found) catch continue;
            defer entry.deinit();
            entry.fetchAttributes() catch |err| {
                log.debug("{s}:{d} :: disk listing attributes [{s}] [{t}]", .{
                    @src().file, @src().line, found, err,
                });
            };
            self.writeDiskEntry(&writer, &entry) catch {
                return mod.zigstorage.StorageError.OutOfMemory;
            };
        }
        writer.endArray() catch return mod.zigstorage.StorageError.OutOfMemory;

        return Reply{ .body = body.toOwnedSlice() catch return mod.zigstorage.StorageError.OutOfMemory };
    }

    /// Reads one file beneath the working directory.
    ///
    /// The read half of what disk access is for: it answers with the file's own
    /// bytes under its own content type, so a caller sees what is actually stored
    /// rather than a rendering of it. The whole working directory is readable, not
    /// just the scratch subdirectory writes are confined to. Refused with
    /// `Permission` while disk access is off, with `InvalidUrl` when the key would
    /// leave the root, and with `NotFound` when there is no such file.
    ///
    /// - `key`: The path beneath the working directory.
    /// - Returns: The file's bytes, owned by the caller.
    pub fn diskRead(self: *const Self, key: []const u8) mod.zigstorage.StorageError!Reply {
        var asset = try self.confined(self.disk_root, key);
        defer asset.deinit();

        const bytes = try asset.read(.all);
        errdefer self.allocator.free(bytes);
        asset.fetchAttributes() catch |err| {
            log.debug("{s}:{d} :: disk read attributes [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
        };

        // Static, so the reply outlives the node the attribute was read from.
        const kind = Self.remember(asset.effectiveContentType());
        return Reply{ .body = bytes, .content_type = kind };
    }

    /// Replaces one file beneath the scratch directory.
    ///
    /// A session, exactly as the `memory://` route is, so the file is replaced by a
    /// flush and a rename rather than in place: a reader sees the previous contents
    /// or the new ones and never a half-written file. The parent directory is
    /// created when it is missing, so a first write needs no setup. Refused with
    /// `Permission` while disk access is off, and with `InvalidUrl` when the key
    /// would leave the scratch directory.
    ///
    /// - `key`: The path beneath the scratch directory.
    /// - `bytes`: The new contents.
    /// - `content_type`: Type to record, or null to infer it from the key.
    /// - Returns: A JSON summary of what was stored, owned by the caller.
    pub fn diskReplace(self: *const Self, key: []const u8, bytes: []const u8, content_type: ?[]const u8) mod.zigstorage.StorageError!Reply {
        var asset = try self.confined(self.disk_scratch, key);
        defer asset.deinit();

        if (content_type) |kind| {
            try asset.setContentType(kind);
        }

        try asset.open();
        errdefer asset.close();
        try asset.append(bytes);
        try asset.save();

        asset.fetchAttributes() catch |err| {
            log.debug("{s}:{d} :: disk post-commit attributes [{s}] [{t}]", .{
                @src().file, @src().line, key, err,
            });
        };

        var body: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body.deinit();
        var writer = std.json.Stringify{ .writer = &body.writer, .options = .{ .whitespace = .indent_2 } };
        self.writeDiskEntry(&writer, &asset) catch {
            return mod.zigstorage.StorageError.OutOfMemory;
        };
        return Reply{ .body = body.toOwnedSlice() catch return mod.zigstorage.StorageError.OutOfMemory };
    }

    /// Deletes one file beneath the scratch directory.
    ///
    /// Confined to the scratch directory rather than the whole working directory,
    /// because a demo that could delete any path beneath the directory it was
    /// launched from could delete the source tree that launched it.
    ///
    /// - `key`: The path beneath the scratch directory.
    /// - Returns: An empty JSON object, owned by the caller.
    pub fn diskRemove(self: *const Self, key: []const u8) mod.zigstorage.StorageError!Reply {
        var asset = try self.confined(self.disk_scratch, key);
        defer asset.deinit();

        try asset.remove();
        return Reply{ .body = self.allocator.dupe(u8, "{}") catch {
            return mod.zigstorage.StorageError.OutOfMemory;
        } };
    }

    /// Moves a file, with both addresses confined to the writable demo root.
    ///
    /// Both ends, not just the destination: a move deletes its source, and deleting
    /// is already confined to `zigstorage-demo/` rather than to the wider directory
    /// the reads and the listing cover. A move whose source were merely readable
    /// would be a delete through the back door.
    ///
    /// - `key`: The file to move, relative to the writable root.
    /// - `destination`: Where to move it, relative to the same root.
    /// - Returns: The address it landed at, as JSON; the caller owns the body.
    pub fn diskMove(self: *const Self, key: []const u8, destination: []const u8) mod.zigstorage.StorageError!Reply {
        var asset = try self.confined(self.disk_scratch, key);
        defer asset.deinit();
        var target = try self.confined(self.disk_scratch, destination);
        defer target.deinit();

        return self.moved(&asset, &target);
    }

    /// Turns disk access on or off.
    ///
    /// Server-side rather than a client-side preference: a checkbox in a page is a
    /// convenience, never a boundary, so the gate that actually refuses the routes
    /// lives here. It guards against reaching the filesystem by accident, and **not**
    /// against anything hostile that can already reach the port — any local client
    /// can turn it back on.
    ///
    /// - `on`: Whether the disk routes should answer.
    pub fn setDiskEnabled(self: *Self, on: bool) void {
        if (self.disk_enabled.swap(on, .acq_rel) != on) {
            const state = if (on) "enabled" else "disabled";
            log.warn("{s}:{d} :: disk access {s} for [{s}]", .{ @src().file, @src().line, state, self.disk_root });
        }
    }

    /// Maps a storage error onto the status a client sees.
    ///
    /// The one place the library's typed errors become HTTP, so a handler never
    /// picks a status of its own. The split that matters to a caller is theirs to
    /// act on: a `404` means ask for something else, a `503` means try again.
    ///
    /// - `err`: The storage error to map.
    /// - Returns: The matching status.
    pub fn statusFor(err: mod.zigstorage.StorageError) std.http.Status {
        return switch (err) {
            mod.zigstorage.StorageError.NotFound => .not_found,
            mod.zigstorage.StorageError.AlreadyExists => .conflict,
            mod.zigstorage.StorageError.InvalidUrl => .bad_request,
            mod.zigstorage.StorageError.Permission => .forbidden,
            mod.zigstorage.StorageError.NotADirectory => .bad_request,
            mod.zigstorage.StorageError.DirectoryNotEmpty => .conflict,
            mod.zigstorage.StorageError.Unsupported => .not_implemented,
            mod.zigstorage.StorageError.Transient => .service_unavailable,
            mod.zigstorage.StorageError.Cancelled => .service_unavailable,
            mod.zigstorage.StorageError.OutOfMemory => .insufficient_storage,
            mod.zigstorage.StorageError.NotDurable => .internal_server_error,
            // A session is open on one of the two nodes, so the move was refused
            // rather than queued. Retrying once the session ends is exactly right,
            // which is what `409` tells a client.
            mod.zigstorage.StorageError.Busy => .conflict,
            mod.zigstorage.StorageError.Permanent => .internal_server_error,
        };
    }

    /// Addresses `key` beneath the demo's prefix.
    ///
    /// One place builds the address, so a handler names a key and never a URL —
    /// which is also what keeps a key from escaping the demo's own prefix.
    ///
    /// - `key`: The key beneath the prefix, without a leading slash.
    /// - Returns: A node addressing it; the caller must deinit it.
    fn node(self: *const Self, key: []const u8) mod.zigstorage.StorageError!mod.zigstorage.Node {
        const url = self.allocator.print("{s}/{s}", .{ mod.asset_prefix, key }) catch {
            return mod.zigstorage.StorageError.OutOfMemory;
        };
        defer self.allocator.free(url);
        return mod.zigstorage.Node.init(self.allocator, self.io, self.environ, url);
    }

    /// Addresses the JSON store's document.
    ///
    /// One document for the whole demo, so the store routes all name the same asset
    /// and a write to one key is visible to a read of another. Built per call rather
    /// than held, because a node is cheap and holding one would outlive the request
    /// that wanted it.
    ///
    /// - Returns: A node addressing it; the caller must deinit it.
    fn storeNode(self: *const Self) mod.zigstorage.StorageError!mod.zigstorage.Node {
        return mod.zigstorage.Node.init(self.allocator, self.io, self.environ, mod.store_url);
    }

    /// Performs a move and reports the address the asset landed at.
    ///
    /// Shared by the two move routes so the reply's shape is written once. The
    /// address is a canonical URL, which percent-encodes every byte that is not
    /// path-safe — a quote or a backslash among them — so it needs no further
    /// escaping to sit inside a JSON string.
    ///
    /// - `asset`: The asset to move.
    /// - `target`: Where to move it.
    /// - Returns: The address it landed at, as JSON; the caller owns the body.
    fn moved(self: *const Self, asset: *mod.zigstorage.Node, target: *mod.zigstorage.Node) mod.zigstorage.StorageError!Reply {
        var landed = try asset.moveTo(target);
        defer landed.deinit();

        return Reply{ .body = self.allocator.print("{{\"url\":\"{s}\"}}", .{
            landed.urlString(),
        }) catch {
            return mod.zigstorage.StorageError.OutOfMemory;
        } };
    }

    /// Builds a node addressing `key`, with its backend confined to `root`.
    ///
    /// The address is relative on purpose: a confined `FileBackend` resolves it
    /// beneath its own root, so the root never appears in the URL and one that would
    /// climb out is refused by the library rather than here. Confining the node's
    /// *own* backend is safe precisely because a node owns it — no other node is
    /// affected, and there is nothing shared for two requests to race over.
    ///
    /// - `root`: The directory the node's backend is confined to.
    /// - `key`: The path beneath it, or empty to address the root itself.
    /// - Returns: The confined node; the caller must deinit it.
    fn confined(self: *const Self, root: []const u8, key: []const u8) mod.zigstorage.StorageError!mod.zigstorage.Node {
        if (!self.disk_enabled.load(.acquire)) {
            return mod.zigstorage.StorageError.Permission;
        }

        // The key arrives decoded, so each segment is escaped again rather than
        // formatted in: formatted, `a%20b.txt` decoded twice into `a b.txt`, `100%.txt`
        // was a malformed escape, and a `?` or `#` was read as a delimiter.
        var url: std.Io.Writer.Allocating = .init(self.allocator);
        defer url.deinit();
        mod.zigstorage.NodeUrl.writePathUrl(&url.writer, "file", key, std.mem.endsWith(u8, key, "/")) catch {
            return mod.zigstorage.StorageError.OutOfMemory;
        };

        // Named `placed` rather than `node`: Zig forbids shadowing a container-level
        // declaration, and this type has a `node` helper.
        var placed = try mod.zigstorage.Node.init(self.allocator, self.io, self.environ, url.written());
        errdefer placed.deinit();

        switch (placed.backend) {
            .file => |*file| try file.setRoot(self.io, root),
            // Only `file://` addresses reach here; anything else is a routing bug.
            else => return mod.zigstorage.StorageError.InvalidUrl,
        }
        return placed;
    }

    /// Builds a node for one entry a disk walk yielded.
    ///
    /// The walk yields absolute `file://` addresses, so its entries are addressed
    /// directly rather than beneath a root — they came from inside it, and the walk
    /// itself was confined.
    ///
    /// - `url`: The address the walk yielded.
    /// - Returns: The node; the caller must deinit it.
    fn entryNode(self: *const Self, url: []const u8) mod.zigstorage.StorageError!mod.zigstorage.Node {
        return mod.zigstorage.Node.init(self.allocator, self.io, self.environ, url);
    }

    /// Reports the key part of a disk path, relative to the working directory.
    ///
    /// The root is the demo's and means nothing to a client, so it is trimmed here
    /// rather than at each call site.
    ///
    /// - `path`: A node's decoded path.
    /// - Returns: The path relative to the root, or the whole path when outside it.
    fn diskKeyOf(self: *const Self, path: []const u8) []const u8 {
        const root = std.mem.trimStart(u8, self.disk_root, "/");
        if (!std.mem.startsWith(u8, path, root)) {
            return path;
        }
        return std.mem.trimStart(u8, path[root.len..], "/");
    }

    /// Describes one asset as the JSON a client lists it by.
    ///
    /// Shares its shape with the listing on purpose: a client parses one entry
    /// format whether it asked for every asset or just wrote one, so a write can
    /// update a row without a second decoder.
    ///
    /// - `asset`: The asset to describe; its attributes should already be fetched.
    /// - Returns: The description, owned by the caller.
    fn describe(self: *const Self, asset: *mod.zigstorage.Node) mod.zigstorage.StorageError!Reply {
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body.deinit();
        var writer = std.json.Stringify{ .writer = &body.writer, .options = .{ .whitespace = .indent_2 } };

        Self.writeEntry(&writer, asset) catch return mod.zigstorage.StorageError.OutOfMemory;
        return Reply{ .body = body.toOwnedSlice() catch return mod.zigstorage.StorageError.OutOfMemory };
    }

    /// Writes one asset's description into an open JSON stream.
    ///
    /// Shared by the listing and the single-asset reply so the two cannot describe
    /// the same asset differently.
    ///
    /// - `writer`: The JSON stream to write into.
    /// - `asset`: The asset to describe.
    fn writeEntry(writer: *std.json.Stringify, asset: *mod.zigstorage.Node) !void {
        try writer.beginObject();
        try writer.objectField("key");
        try writer.write(Self.keyOf(asset.path()));
        try writer.objectField("url");
        try writer.write(asset.urlString());
        try writer.objectField("contentType");
        try writer.write(asset.effectiveContentType());
        try writer.objectField("size");
        if (asset.size) |value| {
            try writer.write(value);
        } else {
            try writer.write(null);
        }
        try writer.endObject();
    }

    /// Writes the gate's state as JSON.
    ///
    /// Reports the roots alongside the flag, because a client deciding whether to
    /// open the gate needs to know which directories it is opening — the answer
    /// depends on where the demo was launched from, so it cannot be assumed.
    ///
    /// - `writer`: The JSON stream to write into.
    fn writeStatus(self: *const Self, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        try writer.objectField("enabled");
        try writer.write(self.disk_enabled.load(.acquire));
        try writer.objectField("root");
        try writer.write(self.disk_root);
        try writer.objectField("writableRoot");
        try writer.write(self.disk_scratch);
        try writer.endObject();
    }

    /// Writes one disk entry's description into an open JSON stream.
    ///
    /// Separate from `writeEntry` only because a disk key is relative to the
    /// working directory rather than to the demo's own prefix.
    ///
    /// - `writer`: The JSON stream to write into.
    /// - `asset`: The file to describe.
    fn writeDiskEntry(self: *const Self, writer: *std.json.Stringify, asset: *mod.zigstorage.Node) !void {
        try writer.beginObject();
        try writer.objectField("key");
        try writer.write(self.diskKeyOf(asset.path()));
        try writer.objectField("url");
        try writer.write(asset.urlString());
        try writer.objectField("contentType");
        try writer.write(asset.effectiveContentType());
        try writer.objectField("size");
        if (asset.size) |value| {
            try writer.write(value);
        } else {
            try writer.write(null);
        }
        try writer.endObject();
    }

    /// Reports the key part of a stored asset's path.
    ///
    /// The prefix is the demo's own and means nothing to a client, so it is
    /// trimmed here rather than at each call site.
    ///
    /// - `path`: The node's path within its container.
    /// - Returns: The key beneath the demo prefix.
    fn keyOf(path: []const u8) []const u8 {
        const marker = "demo/";
        const found = std.mem.find(u8, path, marker) orelse return path;
        return path[found + marker.len ..];
    }

    /// Opens a JSON container of the given shape.
    ///
    /// Names the two containers the replies use so a handler states which one it is
    /// building rather than reaching for the matching begin call, which is the pair
    /// easiest to mismatch against its close.
    ///
    /// - `writer`: The JSON stream to open on.
    /// - `shape`: Which container to open.
    fn begin(writer: *std.json.Stringify, shape: enum { array, object }) !void {
        switch (shape) {
            .array => try writer.beginArray(),
            .object => try writer.beginObject(),
        }
    }

    /// Reports a content type that outlives the node it came from.
    ///
    /// The table is the small fixed set the demo can serve; anything else is sent
    /// as bytes. Returning a static string rather than a copy is what lets a reply
    /// outlive the node whose attribute it was read from.
    ///
    /// - `kind`: The content type read from the asset.
    /// - Returns: A static equivalent, or the generic type.
    fn remember(kind: []const u8) []const u8 {
        const known = [_][]const u8{
            "application/json",
            "text/plain",
            "text/markdown",
            "text/html",
            "image/png",
            "image/jpeg",
            "application/pdf",
        };
        // Matched on the media type alone: `text/plain; charset=utf-8` is still text,
        // and serving it as bytes made a browser download it.
        const media = std.mem.trim(u8, kind[0 .. std.mem.findScalar(u8, kind, ';') orelse kind.len], " \t");
        for (known) |candidate| {
            if (std.ascii.eqlIgnoreCase(candidate, media)) {
                return candidate;
            }
        }
        return "application/octet-stream";
    }
};

// -----------------------------------------------------------------------------
// Unit Tests
//
// Keys are unique per case: `memory://` is one process-wide store, so two cases
// sharing a key would see each other's assets and fail for a reason that has
// nothing to do with what they are checking.

test "a replaced asset reads back byte for byte" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    var stored = try api.replace("api-round-trip.txt", "hello", "text/plain");
    stored.deinit(allocator);

    var reply = try api.read("api-round-trip.txt");
    defer reply.deinit(allocator);
    try std.testing.expectEqualStrings("hello", reply.body);
    try std.testing.expectEqualStrings("text/plain", reply.content_type);
}

test "a replace substitutes the previous contents" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    var first = try api.replace("api-replace.txt", "before", null);
    first.deinit(allocator);
    var second = try api.replace("api-replace.txt", "after", null);
    second.deinit(allocator);

    var reply = try api.read("api-replace.txt");
    defer reply.deinit(allocator);
    try std.testing.expectEqualStrings("after", reply.body);
}

test "reading an asset that was never stored is not found" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    try std.testing.expectError(mod.zigstorage.StorageError.NotFound, api.read("api-absent.txt"));
}

test "a removed asset is gone, and removing it again is not found" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    var stored = try api.replace("api-remove.txt", "x", null);
    stored.deinit(allocator);

    var removed = try api.remove("api-remove.txt");
    removed.deinit(allocator);

    try std.testing.expectError(mod.zigstorage.StorageError.NotFound, api.read("api-remove.txt"));
    try std.testing.expectError(mod.zigstorage.StorageError.NotFound, api.remove("api-remove.txt"));
}

test "the listing reports what was stored, nested keys included" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    var stored = try api.replace("api-list/deep/one.json", "{}", null);
    stored.deinit(allocator);

    var reply = try api.list();
    defer reply.deinit(allocator);

    // Recursive: a nested key is listed, not just what sits at the top.
    try std.testing.expect(std.mem.find(u8, reply.body, "api-list/deep/one.json") != null);
    // The content type is inferred from the key when the caller states none.
    try std.testing.expect(std.mem.find(u8, reply.body, "application/json") != null);
}

test "writing one store key leaves its siblings alone" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    var first = try api.storeSet("api-editor", "{\"scale\":2}");
    first.deinit(allocator);
    var second = try api.storeSet("api-viewer", "{\"scale\":1}");
    defer second.deinit(allocator);

    // The whole point of the format layer: the second write preserved the first.
    try std.testing.expect(std.mem.find(u8, second.body, "api-editor") != null);
    try std.testing.expect(std.mem.find(u8, second.body, "api-viewer") != null);
}

test "an empty store reads as an empty object rather than failing" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    var reply = try api.storeLoad();
    defer reply.deinit(allocator);
    // Best-effort, exactly as the format layer is: never an error.
    try std.testing.expect(reply.body.len >= 2);
}

test "disk routes refuse everything while the gate is shut" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    // Shut by default: a demo that reached the filesystem before being asked would
    // be a surprise, not a demo.
    try std.testing.expect(!api.disk_enabled.load(.acquire));
    try std.testing.expectError(mod.zigstorage.StorageError.Permission, api.diskList());
    try std.testing.expectError(mod.zigstorage.StorageError.Permission, api.diskRead("a.txt"));
    try std.testing.expectError(mod.zigstorage.StorageError.Permission, api.diskReplace("a.txt", "x", null));
    try std.testing.expectError(mod.zigstorage.StorageError.Permission, api.diskRemove("a.txt"));
}

test "the gate reports its state without opening it" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    var shut = try api.diskStatus();
    defer shut.deinit(allocator);
    try std.testing.expect(std.mem.find(u8, shut.body, "\"enabled\": false") != null);
    // Reporting the state must not change it.
    try std.testing.expect(!api.disk_enabled.load(.acquire));
}

test "an opened gate refuses a key that leaves the root" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    // Opening the gate warns by design; the build runner reports any test that
    // writes to stderr as a failed command, so the expected line is silenced.
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;

    var opened = try api.diskEnable(true);
    opened.deinit(allocator);

    // Every spelling of a traversal. The server decodes a request path once, so
    // `%2e%2e` arrives here as `..`; a key still spelled with escapes at this point
    // is a file literally named so, and is stored as one.
    for ([_][]const u8{
        "../outside.txt",
        "../../etc/passwd",
        "a/../../outside.txt",
    }) |key| {
        try std.testing.expectError(mod.zigstorage.StorageError.InvalidUrl, api.diskRead(key));
        try std.testing.expectError(mod.zigstorage.StorageError.InvalidUrl, api.diskReplace(key, "x", null));
        try std.testing.expectError(mod.zigstorage.StorageError.InvalidUrl, api.diskRemove(key));
    }
}

test "every storage error maps onto a client status" {
    try std.testing.expectEqual(std.http.Status.not_found, Handler.statusFor(mod.zigstorage.StorageError.NotFound));
    try std.testing.expectEqual(std.http.Status.forbidden, Handler.statusFor(mod.zigstorage.StorageError.Permission));
    try std.testing.expectEqual(std.http.Status.not_implemented, Handler.statusFor(mod.zigstorage.StorageError.Unsupported));
    try std.testing.expectEqual(std.http.Status.service_unavailable, Handler.statusFor(mod.zigstorage.StorageError.Transient));
}

test "a disk key is stored under exactly the name it arrived with" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();
    var scratch = try mod.zigstorage.Scratch.init();
    defer scratch.deinit();
    allocator.free(api.disk_scratch);
    api.disk_scratch = try allocator.dupe(u8, scratch.base);

    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    var opened = try api.diskEnable(true);
    opened.deinit(allocator);

    // Keys arrive decoded. Formatted into a URL they were decoded a second time:
    // the first named `a b.txt`, the second was a malformed escape, the third a
    // query.
    for ([_][]const u8{ "a%20b.txt", "100% real.txt", "what?.txt" }) |key| {
        var stored = try api.diskReplace(key, key, null);
        stored.deinit(allocator);
        const bytes = try scratch.tmp.dir.readFileAlloc(std.testing.io, key, allocator, .limited(64));
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings(key, bytes);
    }
}

test "a store value that is not JSON is the client's error" {
    const allocator = std.testing.allocator;
    var api = try Handler.init(allocator, std.testing.io, .{ .block = .empty });
    defer api.deinit();

    var refused = try api.storeSet("handler-test-not-json", "{ not json");
    defer refused.deinit(allocator);
    try std.testing.expectEqual(std.http.Status.bad_request, refused.status);
}

test "a content type with parameters is served as its media type" {
    try std.testing.expectEqualStrings("text/plain", Handler.remember("text/plain; charset=utf-8"));
    try std.testing.expectEqualStrings("application/json", Handler.remember("Application/JSON"));
    try std.testing.expectEqualStrings("application/octet-stream", Handler.remember("application/x-unknown"));
}
