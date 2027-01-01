const std = @import("std");
const log = std.log.scoped(.zigstorage_node);
const mod = @import("module.zig");

/// The central type of the library: a URL you operate on directly.
///
/// Everything drives from here. Every operation is a method on a node, which
/// owns the backend its scheme names and hands the work to it — so a caller states
/// an address and an operation, and never dispatches by scheme by hand. No other
/// type in the library carries a verb.
///
/// **The address is canonicalised at construction, not kept verbatim.** Every
/// percent escape is decoded on the way in and re-encoded on the way out by one
/// rule, so `a b.json` and `a%20b.json` name the same node and `url` reads back
/// as the escaped spelling either way. `absoluteString` is the decoded form, for
/// display. Both are frozen for the node's lifetime, and there is no way to
/// readdress a node: the address is the identity, so changing it would silently
/// turn one node into a different one while every reference kept pointing at it.
///
/// Two defaults make an address complete rather than optional. A text naming no
/// scheme — or one no backend owns — is a `file://` address; an empty authority
/// is `localhost`. So `scheme` and `host` are never null.
///
/// What an address may *carry* is narrower than what a URL may spell. A port and
/// a query are kept for the network schemes and refused for the local ones, which
/// resolve through the path and cannot see either; userinfo and a fragment are
/// refused everywhere, since neither is ever transmitted. Each of these was once
/// dropped in silence, which let two spellings name one asset while reading as
/// two different nodes — so they are `InvalidUrl` at construction instead.
///
/// The mutable attributes (`size`, `content_type`, `etag`, timestamps, `owner`)
/// are filled in place by `fetchAttributes` or `enumerate`, matching the Swift
/// package's reference semantics.
///
/// The backend is manufactured at `init` from the scheme and is private to the
/// node, but the *state* it reaches is not: `file://`, `container://` and
/// `bundle://` keep theirs in the filesystem, and `memory://` keeps its store in
/// one process-wide static. Two nodes at one address therefore always see the
/// same asset, whatever the scheme.
pub const Node = struct {
    const Self = @This();

    /// How much of a streamed source is held at once: one page.
    ///
    /// The buffer is a stack array on whatever context the operation runs on, so
    /// its size is a stack cost rather than a heap one — a page is the granularity
    /// the OS already moves memory in, and it keeps the frame small enough not to
    /// matter. Comptime-known, which a stack array requires; `pageSize()` is
    /// runtime and cannot size one.
    ///
    /// The trade is one `append` per page rather than per 64 KiB, and on
    /// `memory://` each append takes the process-wide lock. Chunking is a
    /// throughput knob, never a correctness one: the loop reads to end of stream
    /// whatever the size.
    const stream_chunk: usize = std.heap.page_size_min;

    // Identity
    allocator: std.mem.Allocator,
    /// I/O implementation every operation runs under.
    io: std.Io,
    /// Process environment, kept so a node can build one at another address.
    ///
    /// Only `container://` ever reads it, and only while a backend is being
    /// manufactured — but `move` returns a node at the address the asset landed
    /// at, which means building one, which means having the capability that
    /// `init` demanded in the first place.
    environ: std.process.Environ,
    /// The backend this node's scheme names, manufactured at `init` and owned.
    backend: mod.Backend,
    /// Where this node points. Owns every spelling of the address and every rule
    /// about it; the node itself holds none.
    url: mod.NodeUrl,

    // Attributes, populated in place by the backends
    size: ?u64 = null,
    content_type: ?[:0]const u8 = null,
    etag: ?[:0]const u8 = null,
    /// Creation time, Unix seconds. Always null for `file://` — `std.Io.File.Stat`
    /// exposes no creation time, a documented divergence from the Swift package.
    created: ?i64 = null,
    /// Last-modified time, Unix seconds.
    modified: ?i64 = null,
    owner: ?[:0]const u8 = null,
    /// Guards the three attribute strings, and nothing else.
    ///
    /// Overlapping operations on one node each populate the attributes — the FFI
    /// submits them concurrently — so two replacements of one string would
    /// otherwise free the same old value twice. Held for a swap or a copy, never
    /// across an `Io` operation. A string read straight off the field is still
    /// borrowed and dies at the next replacement; `contentTypeCopy` is the form for
    /// a caller holding it across one.
    attributes_lock: std.Io.Mutex = .init,

    /// The POSIX mode an asset gets when an operation on this node creates it,
    /// or null for the platform's default (`0o666` less the umask).
    ///
    /// Applies to every file the node creates: a session's commit (`open`,
    /// `openExclusive`, `streamFrom`, `writer`) of an asset that did not exist,
    /// and `openFile` with `create`. The file is created with it, so a private
    /// one is never readable by others, even while a session stages it. An asset
    /// that already exists keeps its own mode, as a commit always does;
    /// `setPermissions` changes it. An exclusive session's lock file is read and
    /// write for the owner and for whichever of group and others may write the
    /// asset (by its own mode, else this one, else the umask's default), and
    /// nothing for the rest. Only the permission bits (`0o7777`) count. Ignored on Windows, which has no POSIX
    /// mode, and by the schemes with no files behind them.
    create_mode: ?u32 = null,

    /// Where a transfer through this node reports how far it has got, or null.
    ///
    /// Borrowed, and must outlive every operation started while it is set. Only
    /// `http://` and `https://` report, on each read that brings a body back.
    progress: ?*mod.Progress = null,

    /// Creates a node addressing `url_text`, owning the backend its scheme names.
    ///
    /// The address is canonicalised rather than kept verbatim: escapes are decoded
    /// and re-encoded by one rule, a text naming no routable scheme becomes a
    /// `file://` address, and an empty authority becomes `localhost`. Fails with
    /// `InvalidUrl` on a malformed percent escape, on userinfo or a fragment, and
    /// on a port or query given to a scheme that cannot carry one.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation every operation runs under.
    /// - `environ`: Process environment; only `container://` reads it.
    /// - `url_text`: The URL to address.
    /// - Returns: A node owning its own copies of the address and its own backend.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, url_text: []const u8) mod.StorageError!Self {
        var url = try mod.NodeUrl.init(allocator, url_text);
        errdefer url.deinit();

        return Self{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .backend = Self.backendFor(allocator, environ, url.scheme()),
            .url = url,
        };
    }

    /// Creates a `file://` node from a filesystem path rather than a URL.
    ///
    /// `init` reads its argument as a URL, which is wrong for a path from a command
    /// line or a config file in two ways: a `%` in a file name is taken for an
    /// escape, and a relative path resolves from the root (`notes.txt` becomes
    /// `/notes.txt`). This resolves the path against the current directory and
    /// percent-encodes it by `NodeUrl.encodePath`, so the node names exactly the
    /// file the path does. A trailing separator is kept, addressing a directory.
    /// No `~` expansion: a shell already expanded it, and a literal `~` here is a
    /// directory of that name — use `init` with `file://~/…` for the home.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation every operation runs under.
    /// - `environ`: Process environment, as for `init`.
    /// - `fs_path`: Absolute or relative filesystem path. Empty is `InvalidUrl`.
    /// - Returns: A node addressing that path.
    pub fn initPath(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, fs_path: []const u8) mod.StorageError!Self {
        if (fs_path.len == 0) {
            return mod.StorageError.InvalidUrl;
        }
        const is_directory = std.Io.Dir.path.isSep(fs_path[fs_path.len - 1]);

        // An absolute path needs no working directory, so none is read: that is a
        // syscall per node, and one that can fail when the directory is gone.
        const absolute = if (std.Io.Dir.path.isAbsolute(fs_path))
            std.Io.Dir.path.resolveAlloc(allocator, &.{fs_path}) catch return mod.StorageError.OutOfMemory
        else blk: {
            const cwd = std.process.currentPathAlloc(io, allocator) catch |err| {
                log.debug("{s}:{d} :: cannot read the current directory [{t}]", .{ @src().file, @src().line, err });
                return mod.StorageError.Permanent;
            };
            defer allocator.free(cwd);
            break :blk std.Io.Dir.path.resolveAlloc(allocator, &.{ cwd, fs_path }) catch return mod.StorageError.OutOfMemory;
        };
        defer allocator.free(absolute);

        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        mod.NodeUrl.writeFileUrl(&text.writer, absolute, is_directory) catch return mod.StorageError.OutOfMemory;
        return Self.init(allocator, io, environ, text.written());
    }

    /// Releases the backend, the address, and any populated attributes.
    ///
    /// Discards an open session rather than committing it: a staged replacement
    /// was never promised to anyone, so dropping a node must not publish one.
    pub fn deinit(self: *Self) void {
        // Dropping an uncommitted session rather than committing it is the safe
        // default: a staged replacement was never promised to anyone.
        self.close();
        self.backend.deinit();
        self.clearAttributes();
        self.url.deinit();
    }

    /// Reports the canonical address: decoded, then re-encoded by one rule.
    ///
    /// The spelling to store, hand to another process, or address again — and not
    /// necessarily the one passed to `init`, since `a b.json` and `a%20b.json`
    /// canonicalise to one address. Borrowed rather than owned, so a caller keeping it
    /// past the node's life must copy it.
    ///
    /// - Returns: The canonical address, borrowed until this node is released.
    pub fn urlString(self: *const Self) []const u8 {
        return self.url.text;
    }

    /// Reports which backend this address routes to.
    ///
    /// Never absent: text naming no routable scheme is read as a `file://` address, so
    /// every node routes somewhere. The scheme is fixed at `init` and selects the
    /// backend, so it never changes over a node's life.
    ///
    /// - Returns: The scheme that owns this address.
    pub fn scheme(self: *const Self) mod.Scheme {
        return self.url.scheme();
    }

    /// Reports the container within the scheme.
    ///
    /// A remote authority for the network schemes, and `localhost` for the local ones.
    /// Never absent and never empty: an address whose authority is missing or empty
    /// resolves to `localhost`.
    ///
    /// - Returns: The container within the scheme, borrowed until this node is released.
    pub fn host(self: *const Self) []const u8 {
        return self.url.host();
    }

    /// Reports the port the address named, never a scheme default.
    ///
    /// - Returns: The port, or null when the address named none.
    pub fn port(self: *const Self) ?u16 {
        return self.url.port();
    }

    /// Reports the query exactly as written, without its leading `?`.
    ///
    /// Never decoded, since folding an escape would re-spell one parameter as two.
    ///
    /// - Returns: The query, borrowed until this node is released, or null when there is none.
    pub fn query(self: *const Self) ?[]const u8 {
        return self.url.query();
    }

    /// Reports the address with every escape decoded, for display.
    ///
    /// **Not an address to pass back in.** Decoding is lossy for the characters
    /// that delimit a URL: the decoded form of `memory:///a%23b.json` carries a
    /// literal `#`, which now fails to parse at all rather than quietly naming a
    /// different node — an improvement, but still not a round trip. `url` is the
    /// spelling to store, hand to another process, or feed to `init`.
    ///
    /// - Returns: The decoded address, borrowed until this node is released.
    pub fn absoluteString(self: *const Self) []const u8 {
        return self.url.absoluteString();
    }

    /// Reports the key within the container, decoded and without a leading slash.
    ///
    /// The form every backend resolves against, which is why it is decoded — a
    /// filesystem path and a map key are bytes rather than a URL. A `container://` or
    /// `bundle://` key is relative to a root the address never spells, so this is not
    /// the path the asset occupies on disk.
    ///
    /// - Returns: The key within the container, borrowed until this node is released.
    pub fn path(self: *const Self) []const u8 {
        return self.url.path();
    }

    /// Reports whether this address denotes a directory rather than an asset.
    ///
    /// A directory is an address a caller enumerates rather than reads, and the local
    /// backends refuse the byte operations on one, so the distinction has to be
    /// answerable before either is attempted. Answered from the address alone — a
    /// trailing separator is the only marker — so no backend is consulted and nothing
    /// is read. `http://` is the exception: a remote endpoint has no directories, so a
    /// trailing slash is an ordinary address there and this answer is advisory rather
    /// than binding.
    ///
    /// - Returns: Whether the address denotes a directory.
    pub fn isDirectory(self: *const Self) bool {
        return self.url.isDirectory();
    }

    /// Infers a content type from the address alone.
    ///
    /// Reads only the path's extension, so it answers without touching the asset and
    /// says nothing about what is actually stored. The table is deliberately small,
    /// and an extension it does not carry infers the generic type rather than failing.
    ///
    /// - Returns: The type the extension implies, or `application/octet-stream` for none.
    pub fn inferredContentType(self: *const Self) []const u8 {
        return mod.Mime.forPath(self.path());
    }

    /// Reports the content type a commit will record for this asset.
    ///
    /// The caller's own type when `setContentType` supplied one, and otherwise the
    /// one the URL implies — so a backend committing a session never has to decide
    /// between them. Borrowed: a caller-supplied type is invalidated by
    /// `clearAttributes` or by setting another.
    ///
    /// - Returns: The caller's content type, or the one implied by the URL.
    pub fn effectiveContentType(self: *const Self) []const u8 {
        return self.content_type orelse self.inferredContentType();
    }

    /// Copies the content type a commit will record for this asset.
    ///
    /// `effectiveContentType` as an owned value, for a caller that holds it across
    /// I/O: another operation on this node may replace the borrowed one meanwhile.
    ///
    /// - `allocator`: Allocator the copy is drawn from.
    /// - Returns: The content type, owned by the caller.
    pub fn contentTypeCopy(self: *Self, allocator: std.mem.Allocator) mod.StorageError![]u8 {
        self.attributes_lock.lockUncancelable(self.io);
        defer self.attributes_lock.unlock(self.io);
        return allocator.dupe(u8, self.effectiveContentType()) catch mod.StorageError.OutOfMemory;
    }

    /// Reports whether two nodes address the same asset.
    ///
    /// The canonical address is the whole identity, so two spellings of one address
    /// compare equal and nothing else about either node is consulted — neither the
    /// backend nor the attributes each happens to have read.
    ///
    /// - `other`: The address to compare against.
    /// - Returns: Whether both name the same asset.
    pub fn eql(self: *const Self, other: *const Self) bool {
        return self.url.eql(&other.url);
    }

    /// Hashes the identity, for keying a node by address.
    ///
    /// Exists so a caller can key a map on a node without rebuilding an identity of
    /// its own — one that would drift the moment canonicalisation changed. Agrees
    /// with `eql`, and is stable for a node's whole life since the address is frozen
    /// at `init`.
    ///
    /// - Returns: A hash of the canonical address.
    pub fn hash(self: *const Self) u64 {
        return self.url.hash();
    }

    /// Overrides the content type a commit records for this asset.
    ///
    /// Without one, the type is inferred from the path extension. Setting it is how
    /// a caller stores a body whose type the URL does not state — JSON under a
    /// `.dat` name, say. `value` need not outlive the call. A control character is
    /// `Permanent`: the type travels as an HTTP header, where a CR or LF would end
    /// it and begin another.
    ///
    /// - `value`: The new content type, or null to fall back to the URL's.
    pub fn setContentType(self: *Self, value: ?[]const u8) mod.StorageError!void {
        if (value) |text| {
            for (text) |byte| {
                if (std.ascii.isControl(byte)) {
                    log.debug("{s}:{d} :: control character in a content type", .{ @src().file, @src().line });
                    return mod.StorageError.Permanent;
                }
            }
        }
        try self.replaceOwned(&self.content_type, value);
    }

    /// Records the entity tag a backend read for this asset.
    ///
    /// Part of the attribute snapshot rather than a caller-facing knob: backends
    /// call this while populating attributes, and nothing a caller sets here
    /// reaches the store. `value` need not outlive the call.
    ///
    /// - `value`: The observed entity tag, or null to clear.
    pub fn setEtag(self: *Self, value: ?[]const u8) mod.StorageError!void {
        try self.replaceOwned(&self.etag, value);
    }

    /// Records the owning account a backend read for this asset.
    ///
    /// Part of the attribute snapshot rather than a caller-facing knob: backends
    /// call this while populating attributes, and nothing a caller sets here
    /// reaches the store. `value` need not outlive the call.
    ///
    /// - `value`: The observed owner, or null to clear.
    pub fn setOwner(self: *Self, value: ?[]const u8) mod.StorageError!void {
        try self.replaceOwned(&self.owner, value);
    }

    /// Forgets everything known about the stored asset, leaving every attribute
    /// unset.
    ///
    /// Attributes are a snapshot taken by the last `fetchAttributes` or
    /// `enumerate`, never a live view: a write through another node — or another
    /// process, for `file://` — leaves them stale with nothing to signal it.
    /// Clearing is how a caller says it no longer trusts them, so a reader sees
    /// "unknown" rather than a value that was true earlier.
    ///
    /// Invalidates any `content_type`, `etag`, or `owner` slice previously read
    /// from this node.
    pub fn clearAttributes(self: *Self) void {
        self.size = null;
        self.created = null;
        self.modified = null;
        self.attributes_lock.lockUncancelable(self.io);
        const strings = [_]?[:0]const u8{ self.content_type, self.etag, self.owner };
        self.content_type = null;
        self.etag = null;
        self.owner = null;
        self.attributes_lock.unlock(self.io);
        for (strings) |held| {
            if (held) |value| {
                self.allocator.free(value);
            }
        }
    }

    // -------------------------------------------------------------------------
    // Operations
    //
    // Hosted here so a caller reads `node.read(.all)` — the address is the subject
    // of the sentence, and nothing else appears in it. Each dispatches to the
    // backend the node owns, which its scheme selected at `init`.

    /// Reads up to `range` bytes of this asset.
    ///
    /// The result is owned by the caller and freed with the allocator this node was
    /// built with. A range wider than the asset yields what is there rather than
    /// failing, and one starting at or past the end yields no bytes at all — reading
    /// beyond the end is a question with an answer, not an error. Fails with
    /// `NotFound` when nothing is stored, which is what keeps a missing asset
    /// distinguishable from an empty one, and with `NotADirectory` on an address
    /// ending in a separator. A `file://` address that is a named pipe is
    /// `Unsupported`: it stores nothing, and opening one waits for a writer. While a
    /// session is open this still returns the previously committed contents, never
    /// what the session has staged.
    ///
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - Returns: The bytes read, zero-based and owned by the caller.
    pub fn read(self: *Self, range: mod.Range) mod.StorageError![]u8 {
        return switch (self.backend) {
            inline else => |*backend| backend.read(self.io, self, range),
        };
    }

    /// Streams up to `range` bytes into `sink`, without materialising a copy.
    ///
    /// The read that never holds the asset whole, so one larger than memory can
    /// still be handed out. It also cannot straddle a commit, which repeated
    /// ranged reads could: a rename between two of them would splice old contents
    /// onto new. Fails as `read` does.
    ///
    /// - `sink`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, sink: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.streamTo(self.io, self, sink, range),
        };
    }

    /// Replaces this asset's contents with everything `source` yields, atomically.
    ///
    /// The corollary to `streamTo`: that one hands an asset out a chunk at a time,
    /// this one takes one in the same way, so neither ever holds the whole body.
    /// An asset larger than memory can be stored through it. `source` is drained to
    /// end of stream — there is no length to give, which is why this takes no range
    /// where `streamTo` does.
    ///
    /// Either the new contents land or the previous ones survive: nothing is
    /// visible to a reader until the commit, and a failure anywhere — including in
    /// `source` itself — discards the session and leaves the asset untouched.
    ///
    /// - `source`: The source to drain, read to end of stream.
    pub fn streamFrom(self: *Self, source: *std.Io.Reader) mod.StorageError!void {
        // Composed from a session rather than dispatched to a backend, which is
        // what keeps `streamTo`'s symmetry from being a hazard. A backend-level
        // version would hold its lock for the whole transfer to match `streamTo`,
        // and for `memory://` that lock is process-wide — a slow or stalled source
        // would freeze every `memory://` operation in the process. Draining through
        // `append` takes the lock per chunk, so a stalled source blocks nothing but
        // this node's own session.
        //
        // That session is `NodeWriter`'s, rather than a second copy of it here: it
        // opens, appends a page per drain, commits at `finish`, and discards on any
        // failure — the source's included.
        // SAFETY: the writer fills the prefix it reports; nothing else is read.
        var buffer: [Self.stream_chunk]u8 = undefined;
        var into = try self.writer(&buffer);
        defer into.deinit();
        _ = source.streamRemaining(&into.interface) catch |err| switch (err) {
            error.ReadFailed => {
                log.debug("{s}:{d} :: stream source failed [{s}]", .{ @src().file, @src().line, self.urlString() });
                return mod.StorageError.Permanent;
            },
            error.WriteFailed => return into.err orelse mod.StorageError.Permanent,
        };
        try into.finish();
    }

    /// Replaces this asset's contents with `parts`, concatenated, atomically.
    ///
    /// The whole-body write the format layer makes: either the new contents land,
    /// fsynced, or the previous ones survive. Taking the body in parts lets a caller
    /// add a terminator without copying the body to do it.
    ///
    /// - `parts`: The new contents, in order.
    pub fn replaceWith(self: *Self, parts: []const []const u8) mod.StorageError!void {
        // A session, as `streamFrom` is, so across C it is the session in full.
        try self.open();
        errdefer self.close();
        for (parts) |part| {
            try self.append(part);
        }
        try self.save();
    }

    /// Begins replacing this asset's contents, staged until `save`.
    ///
    /// The staged contents start empty: this is a replacement, not an edit of what
    /// is already there, and the asset need not exist. `write`, `append`, and
    /// `truncate` build the new contents while the session is open, `read` keeps
    /// returning the previous ones, and `save` commits — atomically, so a reader
    /// sees the old contents or the new ones and never a partial asset.
    ///
    /// `close` ends the session without committing, as does `deinit`. Opening a
    /// second session on one node fails rather than silently discarding the first,
    /// and `bundle://` reports `Unsupported`, being read-only.
    pub fn open(self: *Self) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.open(self.io, self),
        };
    }

    /// Begins an exclusive session: `open`, once no other exclusive session on
    /// this asset is open, in this process or any other.
    ///
    /// For a read-modify-write that loses nothing when several writers run at
    /// once (a settings file, an index):
    ///
    ///     try node.openExclusive(); // waits for the asset's lock
    ///     defer node.close();       // discards, and lets the lock go, unless saved
    ///     const current = try node.read(.all); // no other exclusive writer changes it now
    ///     try node.append(try edit(current));
    ///     try node.save();          // commits atomically and lets the lock go
    ///
    /// A plain session is atomic too, but two that each read, edit and commit
    /// lose the first commit; an exclusive one waits for the other's to end. The
    /// lock is an OS lock on a hidden lock file beside the asset, so it holds
    /// between processes and between nodes in one, and a holder that dies lets it
    /// go — like an editor's swap file, but never stale. Advisory: a plain session
    /// or an in-place write is not held off. A cancelled wait ends with
    /// `Cancelled` where the `Io` interrupts a blocked call, as `std.Io.Threaded`
    /// does on POSIX. A lock file that is a link is refused with `Permission`.
    /// `file://` and `container://` only; the other schemes report `Unsupported`.
    /// A node with a session already open fails with `Permanent` before waiting.
    /// Zig-only so far.
    pub fn openExclusive(self: *Self) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.openExclusive(self.io, self),
        };
    }

    /// Ends the write session without committing it, leaving the asset untouched.
    ///
    /// The counterpart to `save`, and not an error path: closing a session a caller
    /// decided not to keep is ordinary. Whatever was staged is discarded — nothing
    /// here can overwrite the asset. Does nothing when no session is open, so it is
    /// safe to call unconditionally, including while unwinding an error.
    ///
    /// **Blocks until any session operation already running on this node finishes**
    /// — otherwise it would discard the staged contents from under one. That makes
    /// it as slow as the operation it is waiting for, which for a large staged
    /// append is not instant.
    pub fn close(self: *Self) void {
        switch (self.backend) {
            inline else => |*backend| backend.close(self.io),
        }
    }

    /// Reports whether a replacement is staged and awaiting `save`.
    ///
    /// Advisory only, and deliberately unlocked: another operation may commit or
    /// discard the session the instant this returns, so it answers "did I open
    /// one" rather than gating anything.
    ///
    /// - Returns: Whether a session is open on this node.
    pub fn isOpen(self: *const Self) bool {
        return switch (self.backend) {
            inline else => |*backend| backend.isOpen(),
        };
    }

    /// Overwrites part of this asset, which must already exist.
    ///
    /// The in-place counterpart to a session: it edits what is stored rather than
    /// staging a replacement, so editing part of a large asset does not rewrite the
    /// rest. A write is neither atomic nor durable on its own — a reader on another
    /// node can see it part-way, and `save` is what makes it survive a crash. Inside
    /// a session the same call builds the staged contents instead. Fails with
    /// `NotFound` when the asset does not exist, since a write never creates, and
    /// with `Permanent` at an offset past the end rather than leaving a sparse hole.
    ///
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts; must be within the asset.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, bytes: []const u8, offset: u64, length: u64) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.write(self.io, self, bytes, offset, length),
        };
    }

    /// Appends to this asset, which must already exist.
    ///
    /// Extends without reading what is already stored, and inside a session it is
    /// how a body is built a piece at a time — which is what lets an asset larger
    /// than memory be written.
    ///
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, bytes: []const u8) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.append(self.io, self, bytes),
        };
    }

    /// Shrinks this asset to at most `length` bytes.
    ///
    /// The only way to make an asset smaller in place, and shrink-only: extending is
    /// `write` or `append`, so a length at or past the end is a no-op rather than a
    /// zero-extension. Neither atomic nor durable on its own — `save` is what makes it
    /// survive a crash. Fails with `NotFound` when the asset does not exist, and with
    /// `Unsupported` on `bundle://`, or on `http://` for a non-zero length.
    ///
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, length: u64) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.truncate(self.io, self, length),
        };
    }

    /// Commits a staged replacement, or makes this asset durable when none is staged.
    ///
    /// **With a session open this is the commit point.** The staged contents become
    /// visible and durable together: a reader sees either the previous contents or
    /// the new ones, never a partial asset and never neither. The session ends
    /// either way, and a failure leaves the asset untouched, so a retry is safe.
    /// `close` is the other way to end one, and commits nothing.
    ///
    /// **With no session open** it writes nothing and only makes writes that already
    /// landed durable — the one way `write`, `append`, and `truncate` survive a
    /// crash, since they carry no durability option of their own. Batching several
    /// under one call pays a single device round trip rather than one per mutation,
    /// and the asset must already exist.
    ///
    /// `memory://` and `bundle://` succeed without acting when nothing is staged,
    /// since neither can hold a pending write, so a caller iterating mixed schemes
    /// never has to special-case them.
    pub fn save(self: *Self) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.save(self.io, self),
        };
    }

    /// Opens a walk over every asset beneath this address.
    ///
    /// Hands back an iterator rather than an array because a disk walk recurses and
    /// one page of results can be arbitrarily large. The walk is recursive, yields
    /// only assets and never the directories between them, and each URL it hands back
    /// is borrowed until the following `next` or `close`. `http://` reports
    /// `Unsupported`, having no listing verb at all.
    ///
    /// - Returns: An open walk; the caller must close it, even when abandoning it early.
    pub fn enumerate(self: *Self) mod.StorageError!mod.NodeIterator {
        return switch (self.backend) {
            inline else => |*backend| backend.enumerate(self.io, self),
        };
    }

    /// Populates this node's attributes in place.
    ///
    /// Size, type, and timestamps without reading the bytes, which is the whole
    /// reason to ask. Populating in place rather than returning a struct matches
    /// the Swift package's reference semantics.
    pub fn fetchAttributes(self: *Self) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.fetchAttributes(self.io, self),
        };
    }

    /// Deletes this asset, failing if it is not there.
    ///
    /// Failing rather than succeeding silently tells a caller deleting something
    /// it believed existed that it did not. Not durable: making an unlink survive
    /// a crash needs a directory sync this library does not do.
    pub fn remove(self: *Self) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.remove(self.io, self),
        };
    }

    /// Moves this asset to `dest`, returning a node at the address it landed at.
    ///
    /// `mv`'s rule: a destination that already exists **as a directory** takes this
    /// asset inside it, and anything else is a rename onto the destination itself.
    /// The choice is made from the destination's state at the moment of the call, so
    /// two addresses alone do not determine which of the two happens.
    ///
    /// **This node is finished on success.** An address is frozen at `init` because
    /// it is the identity, so it cannot follow the asset — the returned node is the
    /// live handle, and operations on this one fail as `NotFound` once the asset has
    /// gone. Both nodes must name the same scheme; moving between two of them is a
    /// copy the caller writes, not a move.
    ///
    /// Atomic wherever the medium allows it — one `rename(2)` on `file://` and
    /// `container://`, one hold of the store lock on `memory://`. On `http://` it is
    /// a `PUT` and then a `DELETE`, so it is not, and a failure between the two
    /// leaves the asset at both addresses. Never durable: making a rename survive a
    /// crash needs the parent-directory sync this library does not do.
    ///
    /// The modification time is touched, so a move registers as a mutation and the
    /// etag moves with it — deliberately unlike `mv`, which preserves it.
    ///
    /// Refused rather than queued when either node has a session open. Every other
    /// overlapping call waits, because waiting gets the caller the result they asked
    /// for; here it would not, since a session commits by renaming onto the very
    /// path being moved.
    ///
    /// - `dest`: Where to move the asset; a directory address takes it inside.
    /// - Returns: A node at the address the asset landed at, owned by the caller.
    pub fn moveTo(self: *Self, dest: *Self) mod.StorageError!Self {
        // Ordered so the answer never depends on timing: the structural refusals
        // decide without touching the medium and so cannot race, contention comes
        // next, and only then does anything look at what is actually stored.
        if (self.scheme() != dest.scheme()) {
            log.debug("{s}:{d} :: move across schemes [{s}] [{s}]", .{
                @src().file, @src().line, self.urlString(), dest.urlString(),
            });
            return mod.StorageError.InvalidUrl;
        }
        if (self.isOpen() or dest.isOpen()) {
            return mod.StorageError.Busy;
        }

        // Moving onto the address it already names does nothing. The backends check
        // this again after resolving, because nesting can make two addresses that
        // differ here converge on one asset.
        const landed = if (self.eql(dest))
            self.allocator.dupe(u8, self.urlString()) catch return mod.StorageError.OutOfMemory
        else switch (self.backend) {
            inline else => |*backend| try backend.move(self.io, self, dest),
        };
        defer self.allocator.free(landed);

        var arrived = try Self.init(self.allocator, self.io, self.environ, landed);
        errdefer arrived.deinit();
        try self.inheritConfinement(&arrived);
        return arrived;
    }

    /// Reports whether anything exists at this address.
    ///
    /// Presence without moving bytes. A zero-length asset exists, so a caller
    /// deciding whether there is anything worth reading wants `isEmpty`.
    ///
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self) mod.StorageError!bool {
        return switch (self.backend) {
            inline else => |*backend| backend.exists(self.io, self),
        };
    }

    /// Reports the bytes free to this user on the volume holding this address.
    ///
    /// `file://` and `container://` measure the filesystem (on Darwin; elsewhere
    /// they report null), using the nearest existing ancestor when the address does
    /// not exist yet, so a caller can ask before creating a directory. A path that
    /// exists but cannot be reached is `Permission`. `memory://`, `bundle://` and
    /// `http://` report null: none has a volume to measure.
    ///
    /// - Returns: The available bytes, or null when unknown.
    pub fn availableSpace(self: *Self) mod.StorageError!?u64 {
        return switch (self.backend) {
            inline else => |*backend| backend.availableSpace(self.io, self),
        };
    }

    /// Creates the directory this address names, and every missing parent above it.
    ///
    /// Succeeds when the directory is already there, so a caller preparing a tree
    /// never has to ask first. A non-null `mode` is applied to the leaf exactly —
    /// set after creation, so the umask cannot narrow it — and to an existing leaf
    /// too; the parents take the platform default. Only the permission bits
    /// (`0o7777`) are applied, and Windows ignores the mode entirely. Fails with
    /// `NotADirectory` when an asset occupies the address or one of its parents.
    ///
    /// `memory://` stores nothing for a directory — they are implicit prefixes there
    /// — so it only checks that no asset is in the way, and the directory becomes
    /// observable once something is stored beneath it. `bundle://` and `http://`
    /// report `Unsupported`.
    ///
    /// - `mode`: The POSIX mode for the leaf directory, or null for the default.
    pub fn createDirectory(self: *Self, mode: ?u32) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.createDirectory(self.io, self, mode),
        };
    }

    /// Sets the POSIX mode of the asset or directory this address names.
    ///
    /// Only the permission bits (`0o7777`) are applied. Fails with `NotFound` when
    /// nothing is there. Windows has no POSIX mode, so there it succeeds without
    /// acting once the address is known to exist; `memory://` does the same on every
    /// platform, keeping no mode at all. `bundle://` and `http://` report
    /// `Unsupported`.
    ///
    /// - `mode`: The POSIX mode to apply.
    pub fn setPermissions(self: *Self, mode: u32) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.setPermissions(self.io, self, mode),
        };
    }

    /// Removes the directory this address names and everything beneath it.
    ///
    /// The recursive counterpart to `remove`, which stays asset-only. Fails with
    /// `NotFound` when nothing is there and with `NotADirectory` when the address
    /// names an asset — including a symbolic link, which is never followed. Inside the
    /// tree a link is unlinked rather than descended, so nothing outside the directory
    /// is touched. An address whose path is empty names a root — the filesystem, a
    /// home, a container, or the whole `memory://` store — and is refused with
    /// `InvalidUrl`. Not atomic on disk: a failure part-way leaves what it had not
    /// yet reached, and not durable, for the reason `remove` is not.
    ///
    /// `memory://` removes every stored key beneath the prefix in one hold of its
    /// lock, and reports `NotFound` when there is none. `bundle://` and `http://`
    /// report `Unsupported`.
    pub fn removeTree(self: *Self) mod.StorageError!void {
        return switch (self.backend) {
            inline else => |*backend| backend.removeTree(self.io, self),
        };
    }

    /// Opens a snapshot of the immediate children of the directory this address names.
    ///
    /// One level only, unlike `enumerate`, and directories are included: a child
    /// directory is yielded with a trailing separator, so a node built from it
    /// answers `isDirectory` true. Every URL is built from this node's own address,
    /// so a `container://` or rooted `file://` directory yields addresses that stay
    /// in its scheme and beneath its root. The children are collected when the
    /// listing opens and come back in no guaranteed order. Fails with `NotFound`
    /// when the directory does not exist — on `memory://`, when nothing is stored
    /// beneath it — and with `NotADirectory` when an asset occupies the address.
    /// `bundle://` and `http://` report `Unsupported`.
    ///
    /// - Returns: An open listing; the caller must close it.
    pub fn list(self: *Self) mod.StorageError!mod.NodeIterator {
        return switch (self.backend) {
            inline else => |*backend| backend.list(self.io, self),
        };
    }

    /// Removes the session temp files a crashed or killed process left in this
    /// directory.
    ///
    /// A session stages its writes in a hidden temp file beside the asset and
    /// renames it into place on `save`, or deletes it on `close` or `deinit`.
    /// A process that dies in between — killed, or replaced by `exec` — leaves
    /// the temp file for good, invisible to `list` and `enumerate`. Only temp
    /// files last modified more than `older_than` ago go, so a session still
    /// open in another process is left alone. One level only, like `list`.
    /// `memory://` has nothing on disk and removes none; `bundle://` and
    /// `http://` report `Unsupported`.
    ///
    /// - `older_than`: How long a temp file must have gone unmodified.
    /// - Returns: How many were removed.
    pub fn removeTemps(self: *Self, older_than: std.Io.Duration) mod.StorageError!usize {
        return switch (self.backend) {
            inline else => |*backend| backend.removeTemps(self.io, self, older_than),
        };
    }

    /// Reads this asset as a pull `std.Io.Reader`, from `offset` to its end.
    ///
    /// For code written against `std.Io.Reader` — a decompressor, a parser — where
    /// `streamTo`, which pushes, does not fit. Each fill is one ranged `read`, so
    /// the asset is never held whole and reading can begin in the middle of it.
    /// The reader keeps a storage failure in its `err`, since the interface can
    /// only report `ReadFailed`. Zig-only: across C and Swift the ranged read is
    /// the same capability.
    ///
    /// - `offset`: The first byte to read.
    /// - `buffer`: The reader's buffer, which bounds each ranged read; borrowed.
    /// - Returns: The reader, to keep at one address and read as `&reader.interface`.
    pub fn reader(self: *Self, offset: u64, buffer: []u8) mod.NodeReader {
        return mod.NodeReader.init(self, offset, buffer);
    }

    /// Reads this asset as a pull `std.Io.Reader` that stays open until its
    /// `deinit`, from `offset`: `reader`, for a reader kept across a whole parse.
    ///
    /// Where the backend has a file (`file://`, `container://`) it is held open:
    /// fills are positional reads straight into the caller's bytes, `seekTo` moves
    /// without reopening, and the file opened is the one read throughout (a
    /// commit's rename does not reach it; bytes appended in place do). Elsewhere
    /// (`memory://`, `bundle://`, `http://`) it reads by ranges, as `reader` does.
    /// Zig-only, as `reader` is.
    ///
    /// - `offset`: The first byte to read.
    /// - `buffer`: The reader's buffer, which bounds each fill; borrowed.
    /// - Returns: The reader, to keep at one address, read as `&reader.interface`
    ///   and close with `deinit`; fails as `openFile` does (a missing file is
    ///   `NotFound` here, not at the first read).
    pub fn pinnedReader(self: *Self, offset: u64, buffer: []u8) mod.StorageError!mod.NodePinnedReader {
        return mod.NodePinnedReader.init(self, offset, buffer);
    }

    /// Replaces this asset through a push `std.Io.Writer`, committed by its `finish`.
    ///
    /// For streaming one node into another — `source.streamTo(&into.interface, …)`
    /// — where `streamFrom`, which pulls, does not fit. Opens a session, so it is
    /// atomic as every session is: nothing is visible until `finish`, and a writer
    /// released without it leaves the asset untouched. The writer keeps a storage
    /// failure in its `err`, since the interface can only report `WriteFailed`.
    /// Zig-only: across C and Swift the session is the same capability.
    ///
    /// - `buffer`: The writer's buffer, which sizes each `append`; borrowed.
    /// - Returns: The writer, to keep at one address and write as `&writer.interface`; fails as `open` does.
    pub fn writer(self: *Self, buffer: []u8) mod.StorageError!mod.NodeWriter {
        return mod.NodeWriter.init(self, buffer);
    }

    /// Opens the file behind this address as a raw `std.Io.File`, which the caller closes.
    ///
    /// For what needs a real file rather than bytes: a child process's stderr, or
    /// a log appended to record by record. `read` reads from the start, `write`
    /// writes from the start over what is there (`truncate` empties it first), and
    /// `append` writes from the end the file had when it was opened. With `create`
    /// a missing file, and any missing parent directory, is made; without it a
    /// missing file is `NotFound`. A directory address is `NotADirectory`.
    ///
    /// The handle writes in place, outside sessions: nothing is staged, nothing is
    /// atomic, and a write is as durable as the filesystem makes it. So while a
    /// session is open on this node, `write` and `append` refuse with `Busy` — the
    /// commit would rename over what the handle wrote — and `read` is allowed.
    ///
    /// `file://` and `container://` (confined to the container) open a file;
    /// `memory://`, `bundle://` and `http://` report `Unsupported`.
    ///
    /// - `options`: The mode, and whether to create or truncate.
    /// - Returns: The open file; the caller must close it.
    pub fn openFile(self: *Self, options: mod.OpenFileOptions) mod.StorageError!std.Io.File {
        if (options.writes() and self.isOpen()) {
            return mod.StorageError.Busy;
        }
        return switch (self.backend) {
            inline else => |*backend| backend.openFile(self.io, self, options),
        };
    }

    /// Reads the target of the symbolic link at this address, without following it.
    ///
    /// `file://` only, rooted or not; the other schemes report `Unsupported`.
    /// A directory address is `NotADirectory`, nothing there `NotFound`.
    ///
    /// - Returns: The target as stored, owned by the caller; null when the entry
    ///   is not a link.
    pub fn readLink(self: *Self) mod.StorageError!?[]u8 {
        return switch (self.backend) {
            inline else => |*backend| backend.readLink(self.io, self),
        };
    }

    /// Makes this address a symbolic link to `target`, atomically replacing
    /// a link or asset already there (a directory is `NotADirectory`).
    ///
    /// `target` is stored as given and need not exist. Unrooted `file://`
    /// only: a rooted one and the other schemes report `Unsupported`, since a
    /// link's target is not confined. `Busy` while this node has a session
    /// open, whose commit would rename its staged asset over the link.
    ///
    /// - `target`: What the link points at, relative or absolute; empty is `InvalidUrl`.
    pub fn createLink(self: *Self, target: []const u8) mod.StorageError!void {
        if (self.isOpen()) {
            return mod.StorageError.Busy;
        }
        return switch (self.backend) {
            inline else => |*backend| backend.createLink(self.io, self, target),
        };
    }

    /// Returns a node at this address's canonical form, every symbolic link followed.
    ///
    /// The address the asset is really at, which a caller running a file it found
    /// on `PATH` or through a link wants rather than the link. The result keeps
    /// this node's scheme and confinement: a `container://` address resolves to a
    /// `container://` address, and one whose links lead out of the container is
    /// `InvalidUrl`. `NotFound` when nothing is there, a dangling link included.
    /// `memory://`, `bundle://` and `http://` report `Unsupported`.
    ///
    /// - Returns: A node at the resolved address, owned by the caller.
    pub fn resolve(self: *Self) mod.StorageError!Self {
        const resolved = switch (self.backend) {
            inline else => |*backend| try backend.resolveLinks(self.io, self),
        };
        defer self.allocator.free(resolved);

        var arrived = try Self.init(self.allocator, self.io, self.environ, resolved);
        errdefer arrived.deinit();
        try self.inheritConfinement(&arrived);
        return arrived;
    }

    /// Reports whether the asset is present but holds no bytes.
    ///
    /// The question `exists` cannot answer: a zero-length asset exists, so a caller
    /// deciding whether there is anything to read needs this rather than that.
    /// Fails with `NotFound` when nothing is there, which keeps "absent" and "empty"
    /// distinct instead of collapsing both to true.
    ///
    /// Populates this node's attributes on the way, since the size is what answers
    /// the question.
    ///
    /// - Returns: Whether the asset is present and zero-length.
    pub fn isEmpty(self: *Self) mod.StorageError!bool {
        try self.fetchAttributes();
        return (self.size orelse 0) == 0;
    }

    /// Copies this node's confinement onto a node built from an address it produced.
    ///
    /// A rooted backend resolves *beneath* its root, so the root never appears in the
    /// URL — which means an address a rooted node produced is meaningless without it.
    /// `init` builds a default backend from the scheme alone, so a node built from
    /// that text would resolve it against the whole filesystem instead: the handle
    /// `move` hands back would silently address somewhere its source could not, which
    /// is a hole in the confinement rather than merely a surprise.
    ///
    /// Only the two rooted schemes carry anything. `container://` re-derives its own
    /// directory at `init` and needs this only for an explicit override, which is what
    /// the FFI and the tests set.
    ///
    /// - `arrived`: The node built from the address this one produced.
    fn inheritConfinement(self: *Self, arrived: *Self) mod.StorageError!void {
        // The inner arms cannot miss: `arrived` was built from an address this node
        // produced, so it routes to the same scheme. They are written as a `switch`
        // rather than an assertion because a mismatch that cannot happen is not worth
        // a crash path.
        switch (self.backend) {
            .file => |*source| {
                // Copied out under the source's lock, as for `container://` below.
                const root = try source.rootCopy(self.io) orelse return;
                defer self.allocator.free(root);
                switch (arrived.backend) {
                    .file => |*target| try target.setRoot(arrived.io, root),
                    else => {},
                }
            },
            .container => |*source| {
                // Copied out under the source's lock: a per-call override may be
                // replacing it on another thread.
                const root = try source.rootOverride(self.io) orelse return;
                defer self.allocator.free(root);
                switch (arrived.backend) {
                    .container => |*target| try target.setRoot(arrived.io, root),
                    else => {},
                }
            },
            else => {},
        }
    }

    /// Builds the backend that owns a scheme.
    ///
    /// The whole of the scheme-to-backend mapping: a scheme cannot be added without
    /// being handled here as well as at every dispatch site.
    ///
    /// - `allocator`: Allocator the backend draws from.
    /// - `environ`: Process environment; only `container://` reads it.
    /// - `owner`: The scheme whose backend is wanted.
    /// - Returns: The backend owning the scheme; the caller must deinit it.
    fn backendFor(allocator: std.mem.Allocator, environ: std.process.Environ, owner: mod.Scheme) mod.Backend {
        // Named `owner` rather than `scheme`: Zig forbids a parameter shadowing a
        // container-level declaration, and this type has a `scheme` method.
        return switch (owner) {
            .file => mod.Backend{ .file = .init(allocator, environ) },
            .memory => mod.Backend{ .memory = .init(allocator) },
            .container => mod.Backend{ .container = .init(allocator, environ) },
            .bundle => mod.Backend{ .bundle = .init(allocator) },
            .http => mod.Backend{ .http = .init(allocator) },
            .https => mod.Backend{ .https = .init(allocator) },
        };
    }

    /// Replaces an owned optional string with a copy of `value`.
    ///
    /// The previous value survives when the copy cannot be made, so a failed set
    /// never leaves an attribute dangling or half-assigned. `value` need not outlive
    /// the call. An equal value changes nothing, so the old text stays valid;
    /// otherwise it is invalidated once the copy succeeds.
    ///
    /// - `field`: The attribute field to replace.
    /// - `value`: The replacement text, or null to clear.
    fn replaceOwned(self: *Self, field: *?[:0]const u8, value: ?[]const u8) mod.StorageError!void {
        const replacement: ?[:0]const u8 = if (value) |text| try self.allocator.dupeSentinel(u8, text, 0) else null;
        self.attributes_lock.lockUncancelable(self.io);
        // Refetching an unchanged asset is the common case, and keeping the string
        // it already had leaves every borrow of it valid.
        const unchanged = if (field.*) |current|
            replacement != null and std.mem.eql(u8, current, replacement.?)
        else
            replacement == null;
        const previous = if (unchanged) replacement else field.*;
        if (!unchanged) {
            field.* = replacement;
        }
        self.attributes_lock.unlock(self.io);
        if (previous) |old| {
            self.allocator.free(old);
        }
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "node infers content type from the path" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "file:///tmp/data.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("application/json", node.inferredContentType());
    try std.testing.expectEqualStrings("application/json", node.effectiveContentType());

    try node.setContentType("text/plain");
    try std.testing.expectEqualStrings("text/plain", node.effectiveContentType());
}

test "node attributes round-trip and clear" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a.bin");
    defer node.deinit();

    node.size = 42;
    node.modified = 1_700_000_000;
    try node.setEtag("7");
    try node.setOwner("mlavergn");

    try std.testing.expectEqual(@as(?u64, 42), node.size);
    try std.testing.expectEqualStrings("7", node.etag.?);
    try std.testing.expectEqualStrings("mlavergn", node.owner.?);

    node.clearAttributes();
    try std.testing.expectEqual(@as(?u64, null), node.size);
    try std.testing.expectEqual(@as(?[]const u8, null), node.etag);
    try std.testing.expectEqual(@as(?[]const u8, null), node.owner);
}

test "node replacing an attribute frees the previous value" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a.bin");
    defer node.deinit();

    try node.setEtag("first");
    try node.setEtag("second");
    try std.testing.expectEqualStrings("second", node.etag.?);

    try node.setEtag(null);
    try std.testing.expectEqual(@as(?[]const u8, null), node.etag);
}

test "a node builds the backend its scheme names" {
    const allocator = std.testing.allocator;

    var memory = mod.Node.backendFor(allocator, .{ .block = .empty }, .memory);
    defer memory.deinit();
    try std.testing.expect(memory == .memory);

    var file = mod.Node.backendFor(allocator, .{ .block = .empty }, .file);
    defer file.deinit();
    try std.testing.expect(file == .file);

    var container = mod.Node.backendFor(allocator, .{ .block = .empty }, .container);
    defer container.deinit();
    try std.testing.expect(container == .container);

    var bundle = mod.Node.backendFor(allocator, .{ .block = .empty }, .bundle);
    defer bundle.deinit();
    try std.testing.expect(bundle == .bundle);

    // Two tags over one backend type. The tag has to survive, because it is what
    // the canonical address is rebuilt from — folding them would spell every
    // `https://` address as `http://`.
    var insecure = mod.Node.backendFor(allocator, .{ .block = .empty }, .http);
    defer insecure.deinit();
    try std.testing.expect(insecure == .http);

    var secure = mod.Node.backendFor(allocator, .{ .block = .empty }, .https);
    defer secure.deinit();
    try std.testing.expect(secure == .https);
}

test "an https address keeps its scheme through canonicalisation" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "https://example.com/report.bin");
    defer node.deinit();

    // The consequence of the two tags being distinct, stated where a reader of
    // `backendFor` will look for it.
    try std.testing.expectEqual(mod.Scheme.https, node.scheme());
    try std.testing.expectEqualStrings("https://example.com/report.bin", node.urlString());
    try std.testing.expect(node.backend == .https);
}

test "two nodes at one memory address share a store" {
    const allocator = std.testing.allocator;

    // A node owns its backend, but not the bytes: the store is process-wide, so
    // an address alone is enough to reach what another node wrote.
    var writer = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared/asset.bin");
    defer writer.deinit();
    try writer.open();
    try writer.append("{}");
    try writer.save();

    var reader = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared/asset.bin");
    defer reader.deinit();
    try std.testing.expect(try reader.exists());

    const bytes = try reader.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{}", bytes);

    try reader.remove();
}

test "a session stays private to the node that opened it" {
    const allocator = std.testing.allocator;

    var first = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared/session.bin");
    defer first.deinit();
    try first.open();
    try first.append("original");
    try first.save();

    // The store is shared but the staging is not, so a second node can open its
    // own session, and neither reader sees the other's uncommitted bytes.
    var second = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared/session.bin");
    defer second.deinit();
    try second.open();
    try second.append("replacement");
    try std.testing.expect(first.isOpen() == false);

    const before = try first.read(.all);
    defer allocator.free(before);
    try std.testing.expectEqualStrings("original", before);

    try second.save();
    const after = try first.read(.all);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("replacement", after);

    try first.remove();
}

test "a stored asset outlives the node that wrote it" {
    const allocator = std.testing.allocator;

    // The store's allocator is not the node's, so releasing the writer cannot
    // strand the bytes it committed.
    {
        var writer = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared/outlives.bin");
        defer writer.deinit();
        try writer.open();
        try writer.append("durable");
        try writer.save();
    }

    var reader = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared/outlives.bin");
    defer reader.deinit();
    const bytes = try reader.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("durable", bytes);

    try reader.remove();
}

test "isEmpty separates an empty asset from a missing one" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///empty.bin");
    defer node.deinit();

    // Absent is not empty: the two must stay distinguishable.
    try std.testing.expectError(mod.StorageError.NotFound, node.isEmpty());

    try node.open();
    try node.save();
    try std.testing.expect(try node.isEmpty());
    try std.testing.expect(try node.exists());

    try node.append("x");
    try std.testing.expect(!try node.isEmpty());
}

test "node identity is the url" {
    const allocator = std.testing.allocator;
    var one = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a.bin");
    defer one.deinit();
    var same = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a.bin");
    defer same.deinit();
    var other = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///b.bin");
    defer other.deinit();

    try std.testing.expect(one.eql(&same));
    try std.testing.expect(!one.eql(&other));
    try std.testing.expectEqual(one.hash(), same.hash());
}

test "node owns its url text" {
    const allocator = std.testing.allocator;
    var buffer: [32]u8 = undefined;
    const borrowed = try std.fmt.bufPrint(&buffer, "memory:///{s}", .{"scratch.bin"});

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, borrowed);
    defer node.deinit();

    // Scribble over the caller's buffer; the node must be unaffected.
    @memset(&buffer, 'x');
    try std.testing.expectEqualStrings("memory://localhost/scratch.bin", node.urlString());
    try std.testing.expectEqualStrings("scratch.bin", node.path());
}

// The Swift package documents that keys with URL-hostile characters cannot
// round-trip byte-for-byte through `Foundation.URL`. These characterise how
// `std.Uri` behaves for the same inputs, so any divergence is visible rather than
// discovered by a caller.

test "node streams an asset in from a reader" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///stream/in.bin");
    defer node.deinit();

    // Larger than one chunk, so the loop runs more than once and the boundary is
    // exercised rather than assumed.
    const payload = try allocator.alloc(u8, 150 * 1024);
    defer allocator.free(payload);
    for (payload, 0..) |*byte, index| {
        byte.* = @truncate(index);
    }

    var source: std.Io.Reader = .fixed(payload);
    try node.streamFrom(&source);

    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualSlices(u8, payload, stored);
}

test "node stream round-trips through both directions" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///stream/round-trip.bin");
    defer node.deinit();

    const payload = "in one side and out the other";
    var source: std.Io.Reader = .fixed(payload);
    try node.streamFrom(&source);

    // `streamTo` is the corollary, so what one takes in the other must hand back.
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try node.streamTo(&sink.writer, .all);
    try std.testing.expectEqualStrings(payload, sink.written());
}

test "node stream in replaces rather than extends" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///stream/replace.bin");
    defer node.deinit();

    var first: std.Io.Reader = .fixed("the original contents");
    try node.streamFrom(&first);

    var second: std.Io.Reader = .fixed("shorter");
    try node.streamFrom(&second);

    // A session stages empty, so the second body replaces the first outright
    // rather than appending to it or leaving a tail behind.
    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("shorter", stored);
}

test "node stream in leaves the asset untouched when the source fails" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///stream/failing.bin");
    defer node.deinit();

    var seed: std.Io.Reader = .fixed("survivor");
    try node.streamFrom(&seed);

    var failing: std.Io.Reader = .failing;
    try std.testing.expectError(mod.StorageError.Permanent, node.streamFrom(&failing));

    // The session is discarded on the way out, so the previous contents stand and
    // no session is left open to wedge the node.
    try std.testing.expect(!node.isOpen());
    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("survivor", stored);
}

test "node streams an empty source in" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///stream/empty.bin");
    defer node.deinit();

    var source: std.Io.Reader = .fixed("");
    try node.streamFrom(&source);

    // An empty source still commits: the asset exists and holds nothing, which is
    // distinct from never having been written.
    try std.testing.expect(try node.exists());
    try std.testing.expect(try node.isEmpty());
}

test "node replaces an asset with its parts concatenated" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///replace/parts.txt");
    defer node.deinit();

    try node.replaceWith(&.{"the original contents"});
    try node.replaceWith(&.{ "short", "er", "\n" });

    // Replaced outright, not extended, and no session is left open.
    try std.testing.expect(!node.isOpen());
    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("shorter\n", stored);
}

test "node replace leaves the asset untouched when it cannot commit" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Reference.json");
    defer node.deinit();

    // `bundle://` is read-only, so the session never opens and nothing is left open.
    try std.testing.expectError(mod.StorageError.Unsupported, node.replaceWith(&.{"new"}));
    try std.testing.expect(!node.isOpen());
}

test "node moves an asset and hands back the address it landed at" {
    const allocator = std.testing.allocator;

    var source = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///moves/from.bin");
    defer source.deinit();
    try source.open();
    try source.append("payload");
    try source.save();

    var dest = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///moves/to.bin");
    defer dest.deinit();

    var landed = try source.moveTo(&dest);
    defer landed.deinit();
    try std.testing.expect(landed.eql(&dest));

    const bytes = try landed.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("payload", bytes);

    // The source node is finished: the address is the identity and cannot follow
    // the asset, so what it names is simply no longer there.
    try std.testing.expect(!try source.exists());
    try landed.remove();
}

test "node refuses a move between two schemes" {
    const allocator = std.testing.allocator;

    var source = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///moves/scheme.bin");
    defer source.deinit();
    var dest = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "file:///tmp/zigstorage-scheme.bin");
    defer dest.deinit();

    // Refused before anything is read, so a cross-scheme move never half-happens.
    try std.testing.expectError(mod.StorageError.InvalidUrl, source.moveTo(&dest));
}

test "node refuses a move while a session is open" {
    const allocator = std.testing.allocator;

    var source = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///moves/busy.bin");
    defer source.deinit();
    try source.open();
    try source.append("staged");
    try source.save();

    var dest = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///moves/busy-target.bin");
    defer dest.deinit();

    // A session commits by renaming onto the path being moved, so waiting for it
    // would commit onto an address the caller no longer means.
    try source.open();
    try std.testing.expectError(mod.StorageError.Busy, source.moveTo(&dest));
    try std.testing.expectError(mod.StorageError.Busy, dest.moveTo(&source));
    source.close();

    try source.remove();
}

test "initPath encodes a name a URL would misread" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.initPath(allocator, std.testing.io, .{ .block = .empty }, "/tmp/zig storage/100%.txt");
    defer node.deinit();

    try std.testing.expectEqual(mod.Scheme.file, node.scheme());
    try std.testing.expectEqualStrings("tmp/zig storage/100%.txt", node.path());
    try std.testing.expect(!node.isDirectory());
}

test "initPath resolves a relative path against the current directory" {
    const allocator = std.testing.allocator;

    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const expected = try std.Io.Dir.path.join(allocator, &.{ cwd[1..], "sub", "notes.txt" });
    defer allocator.free(expected);

    var node = try mod.Node.initPath(allocator, std.testing.io, .{ .block = .empty }, "sub/./notes.txt");
    defer node.deinit();
    try std.testing.expectEqualStrings(expected, node.path());
}

test "initPath keeps a trailing separator as a directory" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.initPath(allocator, std.testing.io, .{ .block = .empty }, "/tmp/media/");
    defer node.deinit();
    try std.testing.expect(node.isDirectory());
    try std.testing.expectEqualStrings("tmp/media/", node.path());

    try std.testing.expectError(
        mod.StorageError.InvalidUrl,
        mod.Node.initPath(allocator, std.testing.io, .{ .block = .empty }, ""),
    );
}

test "initPath writes the file its path names" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var seed: [8]u8 = undefined;
    io.random(&seed);
    const dir = try allocator.print("/tmp/zigstorage-initpath-{x}", .{std.mem.readInt(u64, &seed, .little)});
    defer allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const file_path = try allocator.print("{s}/a%20b c.bin", .{dir});
    defer allocator.free(file_path);

    var node = try mod.Node.initPath(allocator, io, .{ .block = .empty }, file_path);
    defer node.deinit();
    try node.open();
    try node.append("literal");
    try node.save();

    // The literal name exists on disk: `%20` was not decoded into a space.
    const stat = try std.Io.Dir.cwd().statFile(io, file_path, .{});
    try std.testing.expectEqual(@as(u64, 7), stat.size);
}

test "initPath normalises an absolute path without reading the working directory" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.initPath(allocator, std.testing.io, .{ .block = .empty }, "/tmp/a/../b/./c.txt");
    defer node.deinit();
    try std.testing.expectEqualStrings("tmp/b/c.txt", node.path());
}

test "a windows drive path is spelled with the root slash a url needs" {
    const allocator = std.testing.allocator;

    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try mod.NodeUrl.writeFileUrl(&text.writer, "C:/a b/c", false);
    try std.testing.expectEqualStrings("file:///C:/a%20b/c", text.written());
}

/// Writes a whole slice through a raw handle.
///
/// - `file`: The handle.
/// - `bytes`: What to write.
fn writeThrough(file: std.Io.File, bytes: []const u8) !void {
    // SAFETY: the writer fills its buffer before flushing it.
    var buffer: [64]u8 = undefined;
    var writer = file.writerStreaming(std.testing.io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

test "openFile creates, refuses a missing file without create, and reads back what it wrote" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    const path = try scratch.path("deep/er/log.txt");
    defer allocator.free(path);

    var node = try mod.Node.initPath(allocator, io, .{ .block = .empty }, path);
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.NotFound, node.openFile(.{ .mode = .write }));

    const made = try node.openFile(.{ .mode = .write, .create = true });
    try writeThrough(made, "hello");
    made.close(io);

    const read = try node.read(.all);
    defer allocator.free(read);
    try std.testing.expectEqualStrings("hello", read);

    // Read mode hands back the same bytes.
    const reading = try node.openFile(.{});
    defer reading.close(io);
    // SAFETY: the reader fills the prefix it reports.
    var buffer: [16]u8 = undefined;
    var reader = reading.readerStreaming(io, &buffer);
    const seen = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(seen);
    try std.testing.expectEqualStrings("hello", seen);
}

test "openFile writes from the start, truncates on request, and appends from the end" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    const path = try scratch.path("modes.txt");
    defer allocator.free(path);

    var node = try mod.Node.initPath(allocator, io, .{ .block = .empty }, path);
    defer node.deinit();
    const first = try node.openFile(.{ .mode = .write, .create = true });
    try writeThrough(first, "abcdef");
    first.close(io);

    // Write over the start, keeping the rest.
    const over = try node.openFile(.{ .mode = .write });
    try writeThrough(over, "XY");
    over.close(io);
    const kept = try node.read(.all);
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("XYcdef", kept);

    // Two appends, each from the end the file had when it was opened.
    for ([_][]const u8{ "1", "2" }) |piece| {
        const tail = try node.openFile(.{ .mode = .append });
        try writeThrough(tail, piece);
        tail.close(io);
    }
    const appended = try node.read(.all);
    defer allocator.free(appended);
    try std.testing.expectEqualStrings("XYcdef12", appended);

    const emptied = try node.openFile(.{ .mode = .write, .truncate = true });
    emptied.close(io);
    try std.testing.expect(try node.isEmpty());
}

test "openFile hands a child process a file to write its stderr into" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    const path = try scratch.path("child-stderr.log");
    defer allocator.free(path);

    var node = try mod.Node.initPath(allocator, io, .{ .block = .empty }, path);
    defer node.deinit();
    const before = try node.openFile(.{ .mode = .write, .create = true });
    try writeThrough(before, "start\n");
    before.close(io);

    const log_file = try node.openFile(.{ .mode = .append });
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "echo from-child >&2" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .{ .file = log_file },
    });
    _ = try child.wait(io);
    log_file.close(io);

    const text = try node.read(.all);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("start\nfrom-child\n", text);
}

test "openFile refuses to write under a session, reads beside one, and refuses a directory" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    const path = try scratch.path("busy.txt");
    defer allocator.free(path);

    var node = try mod.Node.initPath(allocator, io, .{ .block = .empty }, path);
    defer node.deinit();
    try node.open();
    try node.append("staged");
    try node.save();

    try node.open();
    defer node.close();
    try std.testing.expectError(mod.StorageError.Busy, node.openFile(.{ .mode = .write }));
    try std.testing.expectError(mod.StorageError.Busy, node.openFile(.{ .mode = .append }));
    const reading = try node.openFile(.{});
    reading.close(io);

    const dir_path = try allocator.print("{s}/", .{scratch.base});
    defer allocator.free(dir_path);
    var directory = try mod.Node.initPath(allocator, io, .{ .block = .empty }, dir_path);
    defer directory.deinit();
    try std.testing.expectError(mod.StorageError.NotADirectory, directory.openFile(.{}));
}

test "resolve follows a link, a chain of them, and refuses a dangling one" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "real file.txt", .data = "x" });
    try scratch.tmp.dir.symLink(io, "real file.txt", "first", .{});
    try scratch.tmp.dir.symLink(io, "first", "second", .{});
    try scratch.tmp.dir.symLink(io, "nowhere", "dangling", .{});

    const real_path = try scratch.path("real file.txt");
    defer allocator.free(real_path);
    var real = try mod.Node.initPath(allocator, io, .{ .block = .empty }, real_path);
    defer real.deinit();

    for ([_][]const u8{ "real file.txt", "first", "second" }) |name| {
        const link_path = try scratch.path(name);
        defer allocator.free(link_path);
        var link = try mod.Node.initPath(allocator, io, .{ .block = .empty }, link_path);
        defer link.deinit();
        var resolved = try link.resolve();
        defer resolved.deinit();
        try std.testing.expect(resolved.eql(&real));
    }

    const dangling_path = try scratch.path("dangling");
    defer allocator.free(dangling_path);
    var dangling = try mod.Node.initPath(allocator, io, .{ .block = .empty }, dangling_path);
    defer dangling.deinit();
    try std.testing.expectError(mod.StorageError.NotFound, dangling.resolve());
}

test "createLink makes and replaces a link, readLink reads one without following it" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "real file.txt", .data = "x" });
    try scratch.tmp.dir.createDirPath(io, "a dir");

    const link_path = try scratch.path("the link");
    defer allocator.free(link_path);
    var link = try mod.Node.initPath(allocator, io, .{ .block = .empty }, link_path);
    defer link.deinit();
    try std.testing.expectError(mod.StorageError.NotFound, link.readLink());
    try std.testing.expectError(mod.StorageError.InvalidUrl, link.createLink(""));

    // Made, read back as stored, and followed by a read.
    try link.createLink("real file.txt");
    const target = (try link.readLink()).?;
    defer allocator.free(target);
    try std.testing.expectEqualStrings("real file.txt", target);
    const through = try link.read(.all);
    defer allocator.free(through);
    try std.testing.expectEqualStrings("x", through);

    // Replaced in one step, dangling or not.
    try link.createLink("/nowhere/at/all");
    const dangling = (try link.readLink()).?;
    defer allocator.free(dangling);
    try std.testing.expectEqualStrings("/nowhere/at/all", dangling);

    // A plain file is no link. A session open on it refuses a link, whose commit
    // would rename the staged asset over it; with none open, a link replaces it.
    const file_path = try scratch.path("real file.txt");
    defer allocator.free(file_path);
    var file = try mod.Node.initPath(allocator, io, .{ .block = .empty }, file_path);
    defer file.deinit();
    try std.testing.expectEqual(@as(?[]u8, null), try file.readLink());
    try file.open();
    try std.testing.expectError(mod.StorageError.Busy, file.createLink("a dir"));
    file.close();
    try file.createLink("a dir");
    const replaced = (try file.readLink()).?;
    defer allocator.free(replaced);
    try std.testing.expectEqualStrings("a dir", replaced);

    // A directory is refused.
    const dir_path = try scratch.path("a dir");
    defer allocator.free(dir_path);
    var dir = try mod.Node.initPath(allocator, io, .{ .block = .empty }, dir_path);
    defer dir.deinit();
    try std.testing.expectError(mod.StorageError.NotADirectory, dir.createLink("real file.txt"));

    // Nothing left beside it: the temp name went with the rename.
    var listing = try scratch.tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer listing.close(io);
    var entries = listing.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 3), count);

    // A rooted backend makes none: a link's target is not confined. It still reads
    // one, as stored, even a target outside the root.
    var rooted = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///rooted-link");
    defer rooted.deinit();
    try rooted.backend.file.setRoot(io, scratch.base);
    try std.testing.expectError(mod.StorageError.Unsupported, rooted.createLink("real file.txt"));
    var rooted_link = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///the%20link");
    defer rooted_link.deinit();
    try rooted_link.backend.file.setRoot(io, scratch.base);
    const rooted_target = (try rooted_link.readLink()).?;
    defer allocator.free(rooted_target);
    try std.testing.expectEqualStrings("/nowhere/at/all", rooted_target);
}

test "concurrent attribute fetches on one node never free a value twice" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "memory:///node/attributes-contended.bin");
    defer node.deinit();
    try node.open();
    try node.append("contended");
    try node.save();

    // The FFI submits operations on one node concurrently, and each repopulates the
    // attribute strings; a write between fetches changes the etag every time.
    const Worker = struct {
        const Self = @This();

        /// Fetches repeatedly from a task of its own.
        ///
        /// - `target`: The node every task fetches through.
        fn run(target: *mod.Node) void {
            var index: usize = 0;
            while (index < 200) : (index += 1) {
                target.fetchAttributes() catch {};
                const content_type = if (index % 2 == 0) "text/plain" else "application/json";
                target.setContentType(content_type) catch {};
            }
        }
    };

    var group: std.Io.Group = .init;
    var workers: usize = 0;
    while (workers < 4) : (workers += 1) {
        group.concurrent(io, Worker.run, .{&node}) catch Worker.run(&node);
    }
    var writes: usize = 0;
    while (writes < 50) : (writes += 1) try node.append("x");
    group.await(io) catch group.cancel(io);

    try node.fetchAttributes();
    try std.testing.expect(node.etag != null);
}

test "a content type carrying a control character is refused" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node/header.bin");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.Permanent, node.setContentType("text/plain\r\nX-Injected: yes"));
    try std.testing.expectEqual(@as(?[:0]const u8, null), node.content_type);
    try node.setContentType("text/plain; charset=utf-8");
}

/// Adds one to a decimal counter in an asset, `rounds` times, each in an
/// exclusive session on a node of its own: the work of one of several processes.
const ExclusiveCounter = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    /// The counter's filesystem path.
    path: []const u8,
    /// How many times to add one.
    rounds: usize,

    /// Adds one to the counter `rounds` times, each in an exclusive session.
    ///
    /// - Returns: Nothing; the first failure.
    fn run(self: *const Self) (mod.StorageError || std.fmt.ParseIntError || std.fmt.BufPrintError)!void {
        for (0..self.rounds) |_| {
            var node = try mod.Node.initPath(self.allocator, self.io, .{ .block = .empty }, self.path);
            defer node.deinit();
            try node.openExclusive();
            defer node.close();
            const count = if (node.read(.all)) |text| blk: {
                defer self.allocator.free(text);
                break :blk try std.fmt.parseInt(u32, text, 10);
            } else |err| switch (err) {
                mod.StorageError.NotFound => 0,
                else => return err,
            };
            var buffer: [16]u8 = undefined;
            try node.append(try std.fmt.bufPrint(&buffer, "{d}", .{count + 1}));
            try node.save();
        }
    }
};

test "exclusive sessions running at once lose nothing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    const path = try scratch.path("count.txt");
    defer allocator.free(path);

    const workers = 6;
    const rounds = 20;
    const counter: ExclusiveCounter = .{
        .allocator = allocator,
        .io = io,
        .path = path,
        .rounds = rounds,
    };
    var tasks: [workers]std.Io.Future((mod.StorageError || std.fmt.ParseIntError || std.fmt.BufPrintError)!void) = undefined;
    var started: usize = 0;
    // Every task started is finished before `counter` goes out of scope, on a
    // failure too; after `await` this is a no-op.
    defer for (tasks[0..started]) |*task| {
        task.cancel(io) catch {};
    };
    while (started < workers) : (started += 1) tasks[started] = try io.concurrent(ExclusiveCounter.run, .{&counter});
    for (&tasks) |*task| {
        try task.await(io);
    }

    var node = try mod.Node.initPath(allocator, io, .{ .block = .empty }, path);
    defer node.deinit();
    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqual(@as(u32, workers * rounds), try std.fmt.parseInt(u32, stored, 10));
}

test "an exclusive session needs a scheme that keeps a lock" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory://exclusive/settings.zon");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.Unsupported, node.openExclusive());
}
