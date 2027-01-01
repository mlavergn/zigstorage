const std = @import("std");
const log = std.log.scoped(.zigstorage_http_backend);
const mod = @import("module.zig");

/// An HTTP date, reduced to the Unix seconds the attribute layer stores.
///
/// Only IMF-fixdate — `Sun, 06 Nov 1994 08:49:37 GMT` — is read. RFC 9110 names
/// two obsolete alternatives a recipient must also accept, but nothing written
/// this century emits them, and an unparsed timestamp is missing metadata rather
/// than a failed read: the alternatives resolve to null and the operation stands.
const HttpDate = struct {
    const Self = @This();

    /// Days before the first of each month in a non-leap year.
    const month_offsets: [12]u16 = .{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };

    /// The three-letter month abbreviations, in the order IMF-fixdate spells them.
    const month_names: [12][]const u8 = .{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };

    /// Reads an IMF-fixdate into Unix seconds.
    ///
    /// Exists because `std` has no HTTP-date reader and `Response.Head` parses
    /// only the four headers it needs for framing, so `Last-Modified` arrives as
    /// raw text.
    ///
    /// - `text`: The header value to read.
    /// - Returns: The time in Unix seconds, or null when the text is not an IMF-fixdate.
    fn parse(text: []const u8) ?i64 {
        // "Sun, 06 Nov 1994 08:49:37 GMT" — fixed width throughout, which is what
        // makes fixed offsets safe rather than merely convenient.
        if (text.len < 29) {
            return null;
        }
        if (text[3] != ',' or text[4] != ' ') {
            return null;
        }

        const day = Self.number(text[5..7]) orelse return null;
        const month = Self.monthIndex(text[8..11]) orelse return null;
        const year = Self.number(text[12..16]) orelse return null;
        const hour = Self.number(text[17..19]) orelse return null;
        const minute = Self.number(text[20..22]) orelse return null;
        const second = Self.number(text[23..25]) orelse return null;

        if (year < 1970 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) {
            return null;
        }

        const days = Self.daysFromEpoch(year, month, day) orelse return null;
        return @as(i64, days) * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + @as(i64, second);
    }

    /// Reads a fixed-width run of digits.
    ///
    /// Refusing a non-digit is the point rather than a nicety: every field of a
    /// date is read this way, so a byte that is not a digit is how a text that
    /// merely resembles an IMF-fixdate is told apart from one, before it can
    /// become a plausible but wrong timestamp.
    ///
    /// - `text`: The digits to read.
    /// - Returns: The value, or null when any byte is not a digit.
    fn number(text: []const u8) ?u32 {
        var value: u32 = 0;
        for (text) |char| {
            if (!std.ascii.isDigit(char)) {
                return null;
            }
            value = value * 10 + (char - '0');
        }
        return value;
    }

    /// Maps a three-letter month abbreviation onto its index.
    ///
    /// The month is the one field of a date that is not a number, so this is where
    /// a text in some other date format stops looking like an IMF-fixdate — the
    /// obsolete forms this parser declines to read spell their months the same way
    /// but arrange everything around them differently.
    ///
    /// - `text`: The abbreviation to map.
    /// - Returns: The zero-based month, or null when the text names none.
    fn monthIndex(text: []const u8) ?u32 {
        for (Self.month_names, 0..) |name, index| {
            if (std.mem.eql(u8, name, text)) {
                return @intCast(index);
            }
        }
        return null;
    }

    /// Days from the Unix epoch to a calendar date.
    ///
    /// The whole of the calendar arithmetic, in one place: an HTTP date names a
    /// civil date and the attribute layer stores an instant, and nothing in `std`
    /// converts between the two. Dates before the epoch are refused rather than
    /// wrapped, since a stored timestamp is unsigned in every consumer of it.
    ///
    /// - `year`: The four-digit year.
    /// - `month`: The zero-based month.
    /// - `day`: The one-based day of the month.
    /// - Returns: Whole days since 1970-01-01, or null when the date is before it.
    fn daysFromEpoch(year: u32, month: u32, day: u32) ?u32 {
        if (month > 11) {
            return null;
        }
        var days: u32 = 0;
        var walked: u32 = 1970;
        while (walked < year) : (walked += 1) days += if (Self.isLeap(walked)) 366 else 365;
        days += Self.month_offsets[month];
        if (month > 1 and Self.isLeap(year)) {
            days += 1;
        }
        return days + day - 1;
    }

    /// Reports whether a year carries a leap day.
    ///
    /// February's length is the only thing that varies between years, so this is
    /// the entire difference between a correct day count and one that drifts by a
    /// day for a quarter of all dates.
    ///
    /// - `year`: The year to test.
    /// - Returns: Whether the year is a leap year.
    fn isLeap(year: u32) bool {
        return (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
    }
};

/// What one request came back with: an answer, or a redirect to follow.
const Hop = union(enum) {
    /// The exchange is over.
    done: Exchange,
    /// The `Location` to follow, copied out of the response before it was released.
    redirect: []const u8,
};

/// What one HTTP exchange reports back to the operation that ran it.
///
/// Deliberately scalars only. Every header value borrows from the response head,
/// which is invalidated the moment the body stream initialises and freed with the
/// request — so anything a caller needs beyond the status is copied onto the node
/// while the head is still alive, inside the exchange, rather than handed back as
/// a slice that has already expired.
const Exchange = struct {
    const Self = @This();

    /// The response status, which is what every error mapping keys on.
    status: std.http.Status,

    /// `Content-Length`, when the response carried one for a body sent as stored;
    /// a compressed body's is the encoding's length, so it is null for one.
    content_length: ?u64,
};

/// Counts a response body into a node's `Progress` as it arrives.
///
/// Shaped as the hasher `std.Io.Reader.Hashed` drives, which passes every byte it
/// reads through `update` — so the count sits beneath the decompressor and sees
/// the bytes as they travelled, the same bytes `Content-Length` measured.
const ProgressCounter = struct {
    const Self = @This();

    /// Where the count goes; borrowed from the node.
    progress: *mod.Progress,

    /// Counts bytes that have just been read.
    ///
    /// - `bytes`: The bytes read.
    pub fn update(self: *Self, bytes: []const u8) void {
        self.progress.advance(bytes.len);
    }
};

/// One HTTP request, described by the operation that wants it.
///
/// Bundled rather than passed as parameters because the exchange helper takes six
/// values that vary independently, and a caller setting one of them should not
/// have to spell the other five.
const RequestSpec = struct {
    const Self = @This();

    /// The verb to send.
    method: std.http.Method,

    /// The body to send, or null for a bodiless request.
    body: ?[]const u8 = null,

    /// The byte range to ask for, or null to ask for the whole asset.
    range: ?mod.Range = null,

    /// The offset a partial write lands at, or null when the write is whole.
    /// Sends `Content-Range`, which is what makes a `PUT` partial.
    write_offset: ?u64 = null,

    /// Whether to send the node's content type.
    send_content_type: bool = false,

    /// A content type to send in place of the node's, borrowed for the request.
    content_type: ?[]const u8 = null,

    /// Whether to copy the response headers onto the node.
    apply_attributes: bool = false,

    /// Whether a range the server cannot satisfy is an empty result rather than a
    /// failure. True for the reads, where "past the end" is an empty answer on
    /// every other backend and has to stay one here.
    empty_when_unsatisfiable: bool = false,

    /// The most bytes the response body may decode to; zero means no cap. Copied
    /// from the backend by `exchange`, so the static request path can see it.
    max_body_bytes: u64 = 0,

    /// What a deadline expiring during this request reports.
    ///
    /// Defaults to the retryable answer, which is right for a read and for a
    /// session commit — a commit replaces, so repeating it is safe. Every
    /// out-of-session mutation sets `NotDurable` instead — `write`, `append`,
    /// `truncate`, `remove`, and both halves of `move` — because whether the server
    /// applied it before the deadline is unknowable from here, and retrying an
    /// `append` that already landed would append twice.
    on_timeout: mod.StorageError = mod.StorageError.Transient,
};

/// One process-wide client, for one `Io`.
///
/// Kept per `Io` rather than once per process: a client does every connection's I/O
/// and its certificate rescans through the `Io` it was built with, so one shared
/// client ran every later caller's requests through whichever `Io` came first — the
/// wrong one for a caller with its own, and a dangling one once that `Io` was gone.
const SharedClient = struct {
    const Self = @This();

    /// The `Io` the client was built with, compared by identity.
    io: std.Io,
    /// The client itself, at a stable address: the connection pool holds intrusive
    /// lists into it, so it must never move once a connection has been made.
    client: std.http.Client,
    /// When the trust store was last checked for staleness, in whole seconds since
    /// the epoch. A `u32` because 32-bit targets have no 64-bit atomic
    /// read-modify-write; it lasts until 2106.
    trust_checked: std.atomic.Value(u32),
    /// The next client in the process-wide list.
    next: ?*Self,
};

/// Which idle connections `HttpBackend.dropIdle` closes.
const IdleDrop = enum {
    const Self = @This();

    /// Every idle connection.
    all,
    /// Only those whose server has hung up.
    hungUp,
};

/// The `http://` and `https://` backend: the byte API over HTTP verbs.
///
/// An HTTP endpoint is **not a filesystem**. It is closest to an object store —
/// whole-object `PUT`, `Content-Range` partial writes where the server supports
/// them, and no listing at all — so `enumerate` reports `Unsupported` and a
/// non-zero `truncate` has no verb to become.
///
/// **A session is the natural shape here, not an adaptation.** `open` stages an
/// empty body in memory, `write`/`append`/`truncate` build it without touching the
/// network, and `save` sends the whole thing as one `PUT`. That single request is
/// the commit point, so atomicity costs nothing: no byte is visible to a reader
/// until it lands, and `close` discards a body that was never sent. Outside a
/// session the same mutators act on the resource directly, through ranged requests
/// that depend on server support.
///
/// The cost of committing in one request is that the whole body is held in memory
/// first, exactly as `memory://` does and unlike `file://`, which stages to a temp
/// file. An asset larger than memory cannot be written through this backend.
///
/// **The client is process-wide; the session is not.** One `std.http.Client`
/// serves every node, because a connection pool and a certificate bundle that did
/// not outlive a single request would be neither, and it is never torn down — the
/// same reasoning as `memory://`'s shared store. `staged` is an ordinary field,
/// because a session belongs to the node that opened it.
///
/// Both schemes route here. The transport is read from the address rather than
/// carried as a flag: `std.http.Client` selects TLS from the scheme itself, so
/// `http` and `https` differ only in the URL they were built from.
///
/// **A trailing slash is an ordinary address here.** `Node.isDirectory` still
/// reports true for one, but this backend does not refuse the byte operations on
/// it the way the local four do — `GET https://host/docs/` is a real request, and
/// refusing it would block a legitimate URL to preserve a filesystem concept a
/// remote endpoint does not have. The operation the distinction exists to route
/// to, `enumerate`, is `Unsupported` here anyway, so `isDirectory` is advisory on
/// this backend and load-bearing on the others.
///
/// **Reads follow up to three redirects; the mutations never do.** A `GET` or
/// `HEAD` follows within `http`/`https`, and never from `https` down to `http`. A
/// `PUT` or `DELETE` reaches the address it names or fails `Permanent` — which is
/// what stops a write, or a deletion, landing somewhere the caller did not
/// choose. The following is done here rather than by `std.http.Client`, which
/// would follow a `DELETE` since it carries no body. A redirected read keeps the
/// node's address unchanged, so identity and content diverge for that call rather
/// than the address drifting.
pub const HttpBackend = struct {
    const Self = @This();

    /// The scheme this backend owns.
    ///
    /// Nominal only. Two schemes route here, and dispatch is by union tag rather
    /// than by reading this, so it names the secure one as the default spelling.
    pub const scheme: mod.Scheme = .https;

    /// How much of a response body is held while streaming it onward.
    const transfer_buffer_size: usize = std.heap.page_size_min;

    /// Room for one redirect's `Location`, and the resolution built beside it.
    ///
    /// RFC 9110 recommends servers accept at least 8000 bytes of request line, and
    /// this holds a hop's address rather than any body.
    const redirect_buffer_size: usize = 8192;

    /// How many redirects a read follows before it gives up.
    ///
    /// The bound `std.http.Client` applies by default, kept now that the following
    /// is done here.
    const max_redirects: u8 = 3;

    /// Where the shared client's own allocations are drawn from.
    ///
    /// Process-wide and never torn down, like the client it feeds. Thread-safe by
    /// construction, which `std.http.Client` requires of it.
    var client_allocator: std.mem.Allocator = std.heap.smp_allocator;

    /// Guards `clients`, the list of process-wide clients.
    ///
    /// Taken shared to find a client, which is every request after the first per
    /// `Io`, and exclusively only to add one — an exclusive hold on every request was
    /// a process-wide choke point.
    var client_lock: std.Io.RwLock = .init;

    /// Every client built so far, one per `Io`. Never torn down: `Client.deinit`
    /// asserts no connection is in use, and a backend being released says nothing
    /// about what other nodes are doing.
    var clients: ?*SharedClient = null;

    /// How long the certificate store, and the time certificates are judged
    /// against, may stand before they are refreshed, in seconds.
    ///
    /// `std.http.Client` scans the store once and records that moment as the time
    /// every later certificate is checked against, for the client's whole life —
    /// and these clients live as long as the process. Without a refresh a renewed
    /// certificate is refused as not yet valid, and an expired one still accepted.
    const trust_refresh_seconds: u32 = 60 * 60;

    /// The node's allocator — for results the caller frees, and nothing else.
    allocator: std.mem.Allocator,

    /// Guards this node's staged session.
    ///
    /// Per backend rather than shared: unlike `memory://`, nothing here is
    /// process-wide except the client, which does its own locking. This serialises
    /// a node's own session so two operations cannot race the staged buffer.
    lock: std.Io.RwLock = .init,

    /// Contents being staged by an open session, or null when none is open.
    staged: ?std.ArrayList(u8) = null,

    /// How long a single request may take, in milliseconds; `0` means no bound.
    ///
    /// Per request rather than per session: a session is several calls, and each
    /// gets its own. Left at `0` an operation can block indefinitely on a server
    /// that accepts a connection and then stalls — the caller's choice to make,
    /// but a choice rather than an accident.
    timeout_ms: u64 = 0,

    /// The most bytes a response body may decode to; `0` means no cap.
    ///
    /// Counted after decompression, so one bound covers a plain body and a
    /// compressed one alike — a whole-body `GET` accepts `gzip`, at which a server
    /// sending a megabyte can ask for a gigabyte. A body that exceeds it is
    /// `Permanent`; what was streamed before the cap was reached has already gone to
    /// the sink, and a `read` discards it.
    max_body_bytes: u64 = 0,

    /// Creates a backend over the process-wide client.
    ///
    /// Takes only the node's allocator, because that is the only thing this backend
    /// owns: the client, its lock, and the memory behind them are process-wide, so
    /// there is nothing per-node to configure and nothing for two nodes to contend
    /// over except the session each opens for itself.
    ///
    /// - `allocator`: Allocator results handed to the caller are drawn from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{ .allocator = allocator };
    }

    /// Discards any staged replacement.
    ///
    /// The client is process-wide and shared, so nothing here releases it.
    pub fn deinit(self: *Self) void {
        // Unlocked, unlike `close`: the backend is being destroyed, so anything
        // still holding a reference is a caller error no lock could rescue.
        self.discard();
    }

    /// Reads up to `range` bytes.
    ///
    /// The range is the caller's contract, not a request the server is free to
    /// reinterpret: a server may answer a ranged ask with the whole asset, and the
    /// result is the bytes that were asked for regardless. A range starting past
    /// the end reads empty, as it does on every other backend, rather than failing.
    ///
    /// **A redirect is followed, up to three of them, so the bytes may come from an
    /// address other than this node's.** The node keeps the address the caller
    /// asked for either way — it is not quietly rewritten to wherever the server
    /// pointed — so identity and content diverge for that call.
    ///
    /// A range asking for no bytes is answered with an empty result and makes no
    /// request at all, so it reports neither a missing asset nor a refusal.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read.
    /// - Returns: The bytes read, owned by the caller.
    pub fn read(self: *Self, io: std.Io, node: *mod.Node, range: mod.Range) mod.StorageError![]u8 {
        // No bytes were asked for, so none are fetched. HTTP has no spelling for an
        // empty range — `bytes=0--1` is what the arithmetic would produce — and a
        // request omitting the header would fetch the whole asset to discard it.
        if (range.length == 0) {
            return self.allocator.alloc(u8, 0) catch mod.StorageError.OutOfMemory;
        }

        var collected: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer collected.deinit();

        _ = try self.exchange(io, node, .{
            .method = .GET,
            .range = range,
            // A range starting past the end is an empty read on every other
            // backend. The server reports it rather than returning nothing, but
            // the question the caller asked has the same answer.
            .empty_when_unsatisfiable = true,
        }, &collected.writer);

        // The range is already the caller's: a `200` that ignored it and a `206`
        // longer than it are both cut to it as the body arrives.
        return collected.toOwnedSlice() catch mod.StorageError.OutOfMemory;
    }

    /// Streams up to `range` bytes into `sink`.
    ///
    /// The read that never holds the asset whole, so one larger than memory can
    /// still be handed out — the transfer runs straight from the response body into
    /// the caller's writer.
    ///
    /// A server free to ignore `Range` answers `200` with everything, and the caller's
    /// range is cut from it as it arrives — the bytes before the offset are read and
    /// dropped, so such a server costs the transfer but never hands over more.
    ///
    /// Redirects are followed on the same terms as `read`, so the bytes may come
    /// from an address other than this node's while the node keeps its own.
    ///
    /// A range asking for no bytes writes nothing and makes no request, on the same
    /// terms as `read`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to stream.
    /// - `sink`: Where the bytes are written.
    /// - `range`: The byte range to stream.
    pub fn streamTo(self: *Self, io: std.Io, node: *mod.Node, sink: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        // Nothing was asked for, so nothing is written. Unlike `read` this cannot be
        // corrected after the fact: a request that fetched the whole asset would
        // already have handed it to the caller's writer.
        if (range.length == 0) {
            return;
        }

        _ = try self.exchange(io, node, .{
            .method = .GET,
            .range = range,
            .empty_when_unsatisfiable = true,
        }, sink);
    }

    /// Begins replacing this asset's contents, staged until `save`.
    ///
    /// Nothing reaches the network here: the staged body starts empty and lives in
    /// memory until the commit, which is what lets `close` discard it.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to replace.
    pub fn open(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = node;
        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        if (self.staged != null) {
            log.debug("{s}:{d} :: a session is already open", .{ @src().file, @src().line });
            return mod.StorageError.Permanent;
        }
        self.staged = .empty;
    }

    /// Ends the write session without committing it, leaving the asset untouched.
    ///
    /// Nothing was sent, so nothing can be half-written — the staged bytes are
    /// simply dropped. Does nothing when no session is open.
    ///
    /// - `io`: I/O implementation the operation runs under.
    pub fn close(self: *Self, io: std.Io) void {
        self.lockExclusive(io) catch return;
        defer self.lock.unlock(io);
        self.discard();
    }

    /// Reports whether a replacement is staged and awaiting `save`.
    ///
    /// Advisory, and deliberately unlocked: another operation may commit or discard
    /// the session the instant this returns.
    ///
    /// - Returns: Whether a session is open.
    pub fn isOpen(self: *const Self) bool {
        return self.staged != null;
    }

    /// Overwrites bytes at `offset`.
    ///
    /// Inside a session this edits the staged body and sends nothing. Outside one
    /// it is a `PUT` carrying `Content-Range`, which a server is free not to
    /// support — the failure comes back as its status rather than being predicted.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// An empty payload is a no-op outside a session: nothing is sent, so it reports
    /// neither a missing asset nor a refusal. Inside one the offset is still checked.
    ///
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, offset: u64, length: u64) mod.StorageError!void {
        const count = mod.Range.cap(length, bytes.len);
        {
            try self.lockExclusive(io);
            defer self.lock.unlock(io);

            if (self.staged) |*staged| {
                if (offset > staged.items.len) {
                    log.debug("{s}:{d} :: staged write offset {d} beyond end {d}", .{
                        @src().file, @src().line, offset, staged.items.len,
                    });
                    return mod.StorageError.Permanent;
                }
                const start: usize = @intCast(offset);
                const needed = start + count;
                if (needed > staged.items.len) {
                    staged.resize(self.allocator, needed) catch return mod.StorageError.OutOfMemory;
                }
                @memcpy(staged.items[start..][0..count], bytes[0..count]);
                return;
            }
        }

        // An empty payload changes nothing, and there is no request that says so:
        // a `PUT` carrying no body and no `Content-Range` replaces the whole asset
        // with nothing, which is the opposite of what was asked for.
        if (count == 0) {
            return;
        }

        _ = try self.exchange(io, node, .{
            .method = .PUT,
            .body = bytes[0..count],
            .write_offset = offset,
            .send_content_type = true,
            .on_timeout = mod.StorageError.NotDurable,
        }, null);
    }

    /// Appends to the end of this asset.
    ///
    /// Inside a session this extends the staged body, which is how a body is built
    /// a piece at a time. Outside one the backend has to discover the end first —
    /// `append` carries no offset — so it asks with `HEAD` and then writes at the
    /// length that came back, which is two round trips and races any other writer.
    /// A server that announces no length leaves no end to write at, which is
    /// `Permanent`.
    ///
    /// Appending nothing is a no-op: neither request is made, so it reports neither a
    /// missing asset nor a refusal.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        {
            try self.lockExclusive(io);
            defer self.lock.unlock(io);

            if (self.staged) |*staged| {
                staged.appendSlice(self.allocator, bytes) catch return mod.StorageError.OutOfMemory;
                return;
            }
        }

        // An empty append extends nothing, so neither request is worth making — and
        // appending nothing at offset zero has no `Content-Range` to spell either.
        if (bytes.len == 0) {
            return;
        }

        const head = try self.exchange(io, node, .{ .method = .HEAD }, null);
        const end = head.content_length orelse {
            log.debug("{s}:{d} :: append needs a content length [{s}]", .{
                @src().file, @src().line, node.urlString(),
            });
            // `Permanent`, as the Swift package has it: the server could append, it
            // just did not say where the end is, and asking again will not tell it.
            return mod.StorageError.Permanent;
        };
        _ = try self.exchange(io, node, .{
            .method = .PUT,
            .body = bytes,
            .write_offset = end,
            .send_content_type = true,
            .on_timeout = mod.StorageError.NotDurable,
        }, null);
    }

    /// Shrinks this asset to at most `length` bytes.
    ///
    /// Truncation is shrink-only: a length at or past the current size is a no-op
    /// rather than a zero-extension.
    ///
    /// Emptying an asset is expressible over HTTP; shrinking one to a chosen length
    /// is not. Reporting `Unsupported` is honest where emulating it — read the head
    /// of the asset, write it back — would be a race dressed up as an operation,
    /// since another writer can land between the two halves.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, io: std.Io, node: *mod.Node, length: u64) mod.StorageError!void {
        {
            try self.lockExclusive(io);
            defer self.lock.unlock(io);

            if (self.staged) |*staged| {
                if (length < staged.items.len) {
                    staged.shrinkRetainingCapacity(@intCast(length));
                }
                return;
            }
        }

        if (length != 0) {
            log.debug("{s}:{d} :: cannot truncate to {d} over http", .{ @src().file, @src().line, length });
            return mod.StorageError.Unsupported;
        }
        _ = try self.exchange(io, node, .{
            .method = .PUT,
            .body = "",
            .send_content_type = true,
            .on_timeout = mod.StorageError.NotDurable,
        }, null);
    }

    /// Deletes this asset, failing if it is not there.
    ///
    /// Not durable, and nothing here can make it so: HTTP offers no equivalent of
    /// the directory sync a durable unlink would need.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = try self.exchange(io, node, .{ .method = .DELETE, .on_timeout = mod.StorageError.NotDurable }, null);
    }

    /// Moves the asset to `dest`, returning the address it landed at.
    ///
    /// HTTP has no move verb, so this is a `PUT` of the body followed by a `DELETE`
    /// of the source — two requests with a window between them, and the one backend
    /// where a move is **not** atomic. A crash or a failure in between leaves the
    /// asset at both addresses, which is the safe direction of the two.
    ///
    /// When the `PUT` lands and the `DELETE` does not, this reports the `DELETE`'s
    /// error even though the destination now holds the bytes. Removing the source is
    /// the only half that is safe to repeat, so a caller retries `remove` on the
    /// source rather than the move.
    ///
    /// There is no nesting here and no directory move: nothing can list a remote
    /// endpoint, so no address can be known to be a directory, and a trailing slash
    /// is an ordinary address on this backend rather than a directory marker.
    ///
    /// The body is held whole while it crosses, exactly as a session's is — an asset
    /// larger than memory cannot be moved this way.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to move.
    /// - `dest`: Where to move it.
    /// - Returns: The canonical address the asset landed at, owned by the caller.
    pub fn move(self: *Self, io: std.Io, node: *mod.Node, dest: *mod.Node) mod.StorageError![]u8 {
        if (dest.scheme() != node.scheme()) {
            return mod.StorageError.InvalidUrl;
        }

        // A move onto its own address would `PUT` the body and then `DELETE` what it
        // had just written, so the no-op is not a convenience here — it is what stops
        // the operation destroying the asset.
        if (std.mem.eql(u8, dest.urlString(), node.urlString())) {
            return self.allocator.dupe(u8, node.urlString()) catch mod.StorageError.OutOfMemory;
        }

        // Fetched with its attributes, so the type the source was stored under goes
        // with it: inferring one from the destination's name re-typed `a.dat` stored
        // as JSON into an octet stream the moment it moved.
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        defer body.deinit();
        _ = try self.exchange(io, node, .{ .method = .GET, .apply_attributes = true }, &body.writer);
        const kind = try node.contentTypeCopy(self.allocator);
        defer self.allocator.free(kind);

        _ = try self.exchange(io, dest, .{
            .method = .PUT,
            .body = body.written(),
            .content_type = kind,
            .on_timeout = mod.StorageError.NotDurable,
        }, null);

        // Only after the destination holds the bytes.
        _ = try self.exchange(io, node, .{ .method = .DELETE, .on_timeout = mod.StorageError.NotDurable }, null);

        return self.allocator.dupe(u8, dest.urlString()) catch mod.StorageError.OutOfMemory;
    }

    /// Commits a staged replacement, or does nothing when none is staged.
    ///
    /// **With a session open this is the commit point**: the staged body goes out
    /// as one `PUT`, so a reader sees the previous contents or the new ones and
    /// never a partial asset. The session ends either way, and a failure leaves the
    /// asset untouched.
    ///
    /// **With no session open it does nothing and succeeds.** There is no pending
    /// write to flush — an in-place mutation here already reached the server — so a
    /// caller iterating mixed schemes never has to special-case this backend.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to commit.
    pub fn save(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        // Held across the commit, the one request a session sends: released before
        // it, an `append` racing the commit saw no session, read the old length, and
        // landed its `Content-Range` at a stale offset after the new body.
        // Serialising the session is the semantics, as on the other backends.
        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        var committing = self.staged orelse return;
        self.staged = null;
        defer committing.deinit(self.allocator);

        _ = try self.exchange(io, node, .{
            .method = .PUT,
            .body = committing.items,
            .send_content_type = true,
        }, null);
    }

    /// Refuses to walk a remote endpoint, which HTTP cannot express.
    ///
    /// There is no standard listing verb, and inventing one — parsing an index
    /// page, or requiring WebDAV — would make the answer depend on what the server
    /// happens to serve rather than on the protocol.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose contents would be walked.
    /// - Returns: Always fails with `Unsupported`.
    pub fn enumerate(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        _ = self;
        _ = io;
        log.debug("{s}:{d} :: http cannot enumerate [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Populates this node's attributes in place.
    ///
    /// Size, type, and timestamps without moving the body, which is the whole reason
    /// to ask rather than read. `created` is always null: no HTTP header carries a
    /// creation time, the same divergence `file://` already documents.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset whose attributes are filled in.
    pub fn fetchAttributes(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = try self.exchange(io, node, .{ .method = .HEAD, .apply_attributes = true }, null);
    }

    /// Reports whether anything exists at this address.
    ///
    /// A miss is `false` rather than an error, which is what makes this a question
    /// instead of an attempt.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to test for.
    /// - Returns: Whether the server has anything at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        _ = self.exchange(io, node, .{ .method = .HEAD }, null) catch |err| switch (err) {
            mod.StorageError.NotFound => return false,
            else => return err,
        };
        return true;
    }

    /// Refuses to create a directory on a remote endpoint, which has none.
    ///
    /// An object store has no directory objects to create, and a trailing slash is
    /// an ordinary address here, so there is nothing this could honestly mean.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory that would be created.
    /// - `mode`: The mode it would have taken.
    /// - Returns: Always fails with `Unsupported`.
    pub fn createDirectory(self: *Self, io: std.Io, node: *mod.Node, mode: ?u32) mod.StorageError!void {
        _ = .{ self, io, mode };
        log.debug("{s}:{d} :: http has no directories [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses to set a POSIX mode over HTTP, which has no verb for one.
    ///
    /// Permissions on a remote object are the server's policy rather than a mode a
    /// client sets, so reporting is honest where inventing a header would not be.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset whose mode would change.
    /// - `mode`: The mode it would have taken.
    /// - Returns: Always fails with `Unsupported`.
    pub fn setPermissions(self: *Self, io: std.Io, node: *mod.Node, mode: u32) mod.StorageError!void {
        _ = .{ self, io, mode };
        log.debug("{s}:{d} :: http cannot set a mode [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses to remove a tree from a remote endpoint, which has no directories.
    ///
    /// Emulating one would need the listing HTTP does not have, so there is nothing
    /// to walk and nothing this could honestly delete.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory that would be removed.
    /// - Returns: Always fails with `Unsupported`.
    pub fn removeTree(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = .{ self, io };
        log.debug("{s}:{d} :: http cannot remove a tree [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses a raw file handle: http:// has no file behind an address.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - `options`: The mode asked for.
    /// - Returns: `Unsupported`, always.
    pub fn openFile(self: *Self, io: std.Io, node: *mod.Node, options: mod.OpenFileOptions) mod.StorageError!std.Io.File {
        _ = .{ self, io, options };
        log.debug("{s}:{d} :: http has no file to open [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses an exclusive session: http:// keeps no lock.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: `Unsupported`, always.
    pub fn openExclusive(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = .{ self, io };
        log.debug("{s}:{d} :: http has no exclusive session [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses reading a link: http:// has no symbolic links.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: `Unsupported`, always.
    pub fn readLink(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!?[]u8 {
        _ = .{ self, io };
        log.debug("{s}:{d} :: http has no links [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses making a link: http:// has no symbolic links.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - `target`: The target asked for.
    /// - Returns: `Unsupported`, always.
    pub fn createLink(self: *Self, io: std.Io, node: *mod.Node, target: []const u8) mod.StorageError!void {
        _ = .{ self, io, target };
        log.debug("{s}:{d} :: http has no links [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses link resolution: http:// has no symbolic links.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: `Unsupported`, always.
    pub fn resolveLinks(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]u8 {
        _ = .{ self, io };
        log.debug("{s}:{d} :: http has no links to resolve [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Reports no available space: http:// has no volume to measure.
    ///
    /// A server reports no free space through any standard verb, so the answer is
    /// unknown rather than refused.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: Null, always, for unknown.
    pub fn availableSpace(self: *Self, io: std.Io, node: *mod.Node) error{}!?u64 {
        _ = .{ self, io, node };
        return null;
    }

    /// Refuses to sweep temp files: an http:// session stages its body in memory,
    /// never on disk, and there is no listing to sweep.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory that would be swept.
    /// - `older_than`: Unused.
    /// - Returns: Always fails with `Unsupported`.
    pub fn removeTemps(self: *Self, io: std.Io, node: *mod.Node, older_than: std.Io.Duration) mod.StorageError!usize {
        _ = .{ self, io, older_than };
        log.debug("{s}:{d} :: http cannot remove temps [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses to list a remote endpoint, for the reason `enumerate` does.
    ///
    /// There is no standard listing verb, and one level of a listing is still a
    /// listing.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose children would be listed.
    /// - Returns: Always fails with `Unsupported`.
    pub fn list(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        _ = .{ self, io };
        log.debug("{s}:{d} :: http cannot list [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Maps an HTTP status onto the storage error set.
    ///
    /// The backend's boundary: every status a server can answer with becomes one of
    /// the errors a caller already handles, so nothing HTTP-specific escapes.
    /// Public because the exchange helper and the tests both key on it.
    ///
    /// - `status`: The status the server answered with.
    /// - Returns: The error the status maps to, or null when it is a success.
    pub fn mapStatus(status: std.http.Status) ?mod.StorageError {
        // Any 2xx, as the Swift package and HTTP itself have it: a proxy's `203` or a
        // server's `207` is still the request having worked.
        return if (status.class() == .success) null else Self.mapFailure(status);
    }

    /// Closes every idle connection the process-wide client for `io` keeps.
    ///
    /// Each request already closes the ones whose server has hung up, but only
    /// as it ends, so one dropped after the last request waits in CLOSE_WAIT
    /// until the next. A host that is done with the network for a while (an
    /// import or a download finished) calls this instead of leaving them.
    /// Connections in use are never touched; the client stays, and opens
    /// fresh ones on its next request.
    ///
    /// - `io`: I/O implementation the client runs under.
    pub fn closeIdle(io: std.Io) void {
        const entry = found: {
            Self.client_lock.lockShared(io) catch return;
            defer Self.client_lock.unlockShared(io);
            break :found Self.findClient(io) orelse return;
        };
        Self.dropIdle(io, &entry.client, .all);
    }

    /// Maps a status that is not a success onto the storage error set.
    ///
    /// - `status`: A status outside 2xx.
    /// - Returns: The error it maps to.
    fn mapFailure(status: std.http.Status) mod.StorageError {
        return switch (status) {
            .not_found, .gone => mod.StorageError.NotFound,
            .unauthorized, .forbidden => mod.StorageError.Permission,
            // "Not implemented" is wholesale equivalent to unsupported. "Method not
            // allowed" is not: it refuses a verb on one resource, which says
            // nothing about the backend's capabilities.
            .not_implemented => mod.StorageError.Unsupported,
            .conflict, .precondition_failed => mod.StorageError.AlreadyExists,
            .request_timeout, .too_many_requests => mod.StorageError.Transient,
            .bad_gateway, .service_unavailable, .gateway_timeout => mod.StorageError.Transient,
            else => mod.StorageError.Permanent,
        };
    }

    /// Hands back the process-wide client for `io`, building it on first use.
    ///
    /// Process-wide because a connection pool and a certificate bundle that did not
    /// outlive one request would be neither; one per `Io` because a client runs all
    /// its I/O through the one it was built with.
    ///
    /// - `io`: I/O implementation the client runs under.
    /// - Returns: The client for `io`.
    fn sharedClient(io: std.Io) mod.StorageError!*std.http.Client {
        // Read before the lock is taken: the clock is reached through `Io`, and a
        // lock is never held across an `Io` operation.
        const now = Self.epochSeconds(std.Io.Clock.real.now(io));
        const entry = found: {
            {
                Self.client_lock.lockShared(io) catch return mod.StorageError.Cancelled;
                defer Self.client_lock.unlockShared(io);
                if (Self.findClient(io)) |existing| {
                    break :found existing;
                }
            }
            Self.client_lock.lock(io) catch return mod.StorageError.Cancelled;
            defer Self.client_lock.unlock(io);
            // Another caller may have added it between the two holds.
            if (Self.findClient(io)) |existing| {
                break :found existing;
            }
            const created = Self.client_allocator.create(SharedClient) catch return mod.StorageError.OutOfMemory;
            created.* = .{
                .io = io,
                .client = .{ .allocator = Self.client_allocator, .io = io },
                .trust_checked = .init(now),
                .next = Self.clients,
            };
            Self.clients = created;
            break :found created;
        };

        // Claimed with a compare-and-swap, so one caller refreshes and the rest go on.
        const checked = entry.trust_checked.load(.monotonic);
        if (now -% checked >= Self.trust_refresh_seconds) {
            if (entry.trust_checked.cmpxchgStrong(checked, now, .monotonic, .monotonic) == null) {
                Self.refreshTrust(io, &entry.client);
            }
        }
        return &entry.client;
    }

    /// Finds the client built for `io`. Must be called with `client_lock` held.
    ///
    /// - `io`: The `Io` to match, by identity.
    /// - Returns: Its client, or null when none has been built.
    fn findClient(io: std.Io) ?*SharedClient {
        var cursor = Self.clients;
        while (cursor) |entry| : (cursor = entry.next) {
            if (entry.io.userdata == io.userdata and entry.io.vtable == io.vtable) {
                return entry;
            }
        }
        return null;
    }

    /// Closes idle connections in a client's pool: every one, or only those
    /// whose server has hung up. Connections in use are never touched.
    ///
    /// - `io`: I/O implementation the client runs under.
    /// - `client`: The client.
    /// - `which`: Which idle connections close.
    fn dropIdle(io: std.Io, client: *std.http.Client, which: IdleDrop) void {
        const pool = &client.connection_pool;
        var closing: std.DoublyLinkedList = .{};
        {
            pool.mutex.lockUncancelable(io);
            defer pool.mutex.unlock(io);
            var next = pool.free.first;
            while (next) |node| {
                next = node.next;
                const connection: *std.http.Client.Connection = @fieldParentPtr("pool_node", node);
                if (which == .hungUp and !Self.hungUp(connection)) {
                    continue;
                }
                pool.free.remove(node);
                pool.free_len -= 1;
                closing.append(node);
            }
        }
        // Outside the pool's lock: closing is I/O.
        while (closing.popFirst()) |node| {
            const connection: *std.http.Client.Connection = @fieldParentPtr("pool_node", node);
            log.debug("{s}:{d} :: closing an idle connection to {s}", .{ @src().file, @src().line, connection.host().bytes });
            connection.destroy(io);
        }
    }

    /// Whether an idle pooled connection's server has hung up.
    ///
    /// An idle HTTP/1.1 connection has nothing to read, so a readable one holds
    /// the server's FIN (or bytes no request asked for) and can never be
    /// reused. A zero-timeout `std.posix.poll`, since `std.Io` has no readiness
    /// check; Windows, which has no `std.posix.poll`, never says so (`closeIdle`
    /// still closes them there).
    ///
    /// - `connection`: A connection in the pool's free list.
    /// - Returns: True when it cannot be reused.
    fn hungUp(connection: *std.http.Client.Connection) bool {
        if (mod.Platform.is_windows) {
            return false;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = connection.stream_reader.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 0) catch return false;
        return ready > 0;
    }

    /// Reduces a timestamp to whole seconds since the epoch, saturating.
    ///
    /// - `timestamp`: The time to reduce.
    /// - Returns: The seconds, clamped to what a `u32` holds.
    fn epochSeconds(timestamp: std.Io.Timestamp) u32 {
        const seconds = @divTrunc(timestamp.nanoseconds, std.time.ns_per_s);
        return std.math.cast(u32, @max(seconds, 0)) orelse std.math.maxInt(u32);
    }

    /// Rescans the certificate store and moves the client's clock to now.
    ///
    /// Best effort: a failed scan keeps the store and the time it had. Does
    /// nothing before the client has made its own first scan, which it does on
    /// its first `https://` request anyway. The client's time is replaced but
    /// never cleared — `std.http.Client` reads it unlocked while connecting, and
    /// would trip on a null.
    ///
    /// - `io`: I/O implementation the scan runs under.
    /// - `shared`: The client whose store is refreshed.
    fn refreshTrust(io: std.Io, shared: *std.http.Client) void {
        if (comptime std.http.Client.disable_tls) {
            return;
        }
        {
            shared.ca_bundle_lock.lockShared(io) catch return;
            defer shared.ca_bundle_lock.unlockShared(io);
            if (shared.now == null) {
                return;
            }
        }

        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(shared.allocator);
        const now = std.Io.Clock.real.now(io);
        bundle.rescan(shared.allocator, io, now) catch |err| {
            log.debug("{s}:{d} :: certificate rescan failed [{t}]", .{ @src().file, @src().line, err });
            return;
        };

        shared.ca_bundle_lock.lock(io) catch return;
        defer shared.ca_bundle_lock.unlock(io);
        shared.now = now;
        // The old store comes out here and is released by the `defer` above.
        std.mem.swap(std.crypto.Certificate.Bundle, &shared.ca_bundle, &bundle);
    }

    /// Runs one request, bounded by the node's timeout when it has one.
    ///
    /// The deadline is built here because `std.http.Client` has none: its
    /// `RequestOptions` carries no timeout, and the connect-level one it does have
    /// is unreachable from `request`. Racing the whole exchange is also the more
    /// useful bound — it covers a server that accepts a connection and then stalls,
    /// which a connect timeout would not.
    ///
    /// With no timeout set nothing is spawned and the request runs on the calling
    /// thread, so the cost of the machinery falls only on callers who asked for a
    /// bound.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset the request addresses.
    /// - `request_spec`: What to send and what to do with the answer; the cap is filled in here.
    /// - `sink`: Where the response body is written, or null to discard it.
    /// - Returns: The status and content length the server answered with.
    fn exchange(self: *Self, io: std.Io, node: *mod.Node, request_spec: RequestSpec, sink: ?*std.Io.Writer) mod.StorageError!Exchange {
        var spec = request_spec;
        spec.max_body_bytes = self.max_body_bytes;
        if (self.timeout_ms == 0) {
            return Self.transact(io, node, spec, sink);
        }

        var event: std.Io.Event = .unset;
        var future = io.concurrent(Self.signalling, .{ io, node, spec, sink, &event }) catch |err| {
            // The caller asked for a bound this cannot honour. Saying so is
            // retryable and honest; running unbounded anyway would block a caller
            // who explicitly asked not to be, and never tell them.
            log.debug("{s}:{d} :: no concurrency for a bounded request [{t}]", .{ @src().file, @src().line, err });
            return mod.StorageError.Transient;
        };

        // Saturated rather than cast: a C caller spelling "effectively forever" as
        // `UINT64_MAX` must get a very long bound, not a panic.
        const bound = std.math.cast(i64, self.timeout_ms) orelse std.math.maxInt(i64);
        event.waitTimeout(io, .{
            .duration = .{
                .raw = .fromMilliseconds(bound),
                // Monotonic: a wall clock stepped by NTP or by hand would stretch the
                // bound or cut it short.
                .clock = .awake,
            },
        }) catch |err| switch (err) {
            error.Timeout => {
                // The result is whatever the request had managed by the time it
                // was interrupted, and the caller is getting the deadline error
                // instead — so both arms are deliberately empty.
                if (future.cancel(io)) |_| {} else |_| {}
                log.debug("{s}:{d} :: request exceeded {d}ms [{s}]", .{
                    @src().file, @src().line, self.timeout_ms, node.urlString(),
                });
                return spec.on_timeout;
            },
            error.Canceled => {
                if (future.cancel(io)) |_| {} else |_| {}
                return mod.StorageError.Cancelled;
            },
        };
        return future.await(io);
    }

    /// Runs one request and signals `event` when it is finished, however it ended.
    ///
    /// The half of the deadline that runs on the pool: `Future` has no timed await,
    /// so completion is published through an event the waiter can time out on.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset the request addresses.
    /// - `spec`: What to send and what to do with the answer.
    /// - `sink`: Where the response body is written, or null to discard it.
    /// - `event`: Signalled once the request has finished.
    /// - Returns: The status and content length the server answered with.
    fn signalling(io: std.Io, node: *mod.Node, spec: RequestSpec, sink: ?*std.Io.Writer, event: *std.Io.Event) mod.StorageError!Exchange {
        defer event.set(io);
        return Self.transact(io, node, spec, sink);
    }

    /// Sends one request, following a read's redirects, and reads its answer.
    ///
    /// Redirects are followed here rather than by `std.http.Client`, which would
    /// follow them for every bodiless method — a `DELETE` among them — and would
    /// let an `https://` read fall back to plain `http://`. A `GET` or `HEAD`
    /// follows up to `max_redirects` hops, within the two network schemes and never
    /// from `https` down to `http`; every other method reports a redirect as the
    /// failure it is for a mutation, `Permanent`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset the request addresses.
    /// - `spec`: What to send and what to do with the answer.
    /// - `sink`: Where the response body is written, or null to discard it.
    /// - Returns: The status and content length the server answered with.
    fn transact(io: std.Io, node: *mod.Node, spec: RequestSpec, sink: ?*std.Io.Writer) mod.StorageError!Exchange {
        const shared = try Self.sharedClient(io);
        // Once every hop's request has gone back to the pool: no connection a
        // server has hung up on is kept, to wait in CLOSE_WAIT for the process's life.
        defer Self.dropIdle(io, shared, .hungUp);
        var uri = std.Uri.parse(node.urlString()) catch |err| {
            log.debug("{s}:{d} :: canonical address is not a uri [{s}] [{t}]", .{
                @src().file, @src().line, node.urlString(), err,
            });
            return mod.StorageError.InvalidUrl;
        };

        // Header values borrow these, and `extra_headers` must outlive the request
        // — which these do, sharing its frame.
        var range_buffer: [64]u8 = undefined;
        var content_range_buffer: [80]u8 = undefined;
        var headers: [2]std.http.Header = undefined;
        var header_count: usize = 0;
        var ranged = false;

        if (spec.range) |wanted| {
            if (Self.rangeHeader(&range_buffer, wanted)) |value| {
                headers[header_count] = .{ .name = "Range", .value = value };
                header_count += 1;
                ranged = true;
            }
        }
        if (spec.write_offset) |offset| {
            const body_len = if (spec.body) |bytes| bytes.len else 0;
            // `bytes <first>-<last>/*`: the total is unknown to us and the server
            // is the one that knows it, which is what `*` says. An empty body has
            // no last byte, and an offset that leaves no room for this one has no
            // spelling either — both are refused rather than wrapped.
            const last = if (body_len == 0) null else std.math.add(u64, offset, body_len - 1) catch null;
            const end = last orelse {
                log.debug("{s}:{d} :: no content range for {d} bytes at {d}", .{ @src().file, @src().line, body_len, offset });
                return mod.StorageError.Permanent;
            };
            const value = std.fmt.bufPrint(&content_range_buffer, "bytes {d}-{d}/*", .{
                offset, end,
            }) catch return mod.StorageError.Permanent;
            headers[header_count] = .{ .name = "Content-Range", .value = value };
            header_count += 1;
        }

        // Copied for the request's life rather than borrowed: another operation on
        // this node may replace the type while this one is still sending it.
        const copied: ?[]u8 = if (spec.content_type == null and spec.send_content_type) try node.contentTypeCopy(node.allocator) else null;
        defer if (copied) |text| {
            node.allocator.free(text);
        };
        const content_type: ?[]const u8 = spec.content_type orelse copied;

        // Reset before anything is sent, so a request that fails before a body
        // arrives never leaves the previous transfer's counts on show.
        if (sink != null) {
            if (node.progress) |progress| {
                progress.begin(null);
            }
        }

        const follows = spec.method == .GET or spec.method == .HEAD;
        // Each hop's address is re-spelled into its own allocation: a resolved
        // location can keep slices of the address it was resolved against, so no
        // buffer may be reused while a later hop still points into it.
        var hop_text: ?[]u8 = null;
        defer if (hop_text) |text| {
            node.allocator.free(text);
        };
        // SAFETY: each hop's `Location` is copied in before anything reads it.
        var location_buffer: [Self.redirect_buffer_size]u8 = undefined;

        var hops: u8 = 0;
        while (true) : (hops += 1) {
            const outcome = try Self.attempt(shared, node, spec, sink, uri, headers[0..header_count], content_type, ranged, follows, &location_buffer);
            const location = switch (outcome) {
                .done => |answer| return answer,
                .redirect => |text| text,
            };
            if (hops == Self.max_redirects) {
                log.debug("{s}:{d} :: more than {d} redirects [{s}]", .{ @src().file, @src().line, Self.max_redirects, node.urlString() });
                return mod.StorageError.Permanent;
            }

            var unused: []u8 = &location_buffer;
            const next = uri.resolveInPlace(location.len, &unused) catch |err| {
                log.debug("{s}:{d} :: unusable redirect [{t}]", .{ @src().file, @src().line, err });
                return mod.StorageError.Permanent;
            };
            const from = mod.Scheme.parse(uri.scheme);
            const to = mod.Scheme.parse(next.scheme);
            if (to != .http and to != .https) {
                log.debug("{s}:{d} :: redirect leaves the network schemes [{s}]", .{ @src().file, @src().line, next.scheme });
                return mod.StorageError.Permanent;
            }
            // A read the caller addressed over TLS is never quietly fetched in the
            // clear: the node keeps its `https` address, so the bytes would pass
            // for authenticated when they were not.
            if (from == .https and to == .http) {
                log.debug("{s}:{d} :: refusing a redirect from https to http [{s}]", .{ @src().file, @src().line, node.urlString() });
                return mod.StorageError.Permanent;
            }

            // Userinfo and a fragment are left out: neither is ever sent, and a
            // credential named by a server's `Location` is not one the caller gave.
            const respelled = std.fmt.allocPrint(node.allocator, "{f}", .{next.fmt(.{
                .scheme = true,
                .authority = true,
                .path = true,
                .query = true,
            })}) catch return mod.StorageError.OutOfMemory;
            if (hop_text) |previous| {
                node.allocator.free(previous);
            }
            hop_text = respelled;
            uri = std.Uri.parse(respelled) catch return mod.StorageError.Permanent;
        }
    }

    /// Sends one request and reads its answer, or hands back where it redirects.
    ///
    /// The whole of one exchange, in one frame deliberately: `Response` points back
    /// at its `Request`, and the header slices point into a buffer the request
    /// owns, so neither can outlive this call. Anything the caller needs from a
    /// header is therefore copied onto the node here, while it is still valid — and
    /// a redirect's `Location` into `location_buffer`.
    ///
    /// - `shared`: The process-wide client.
    /// - `node`: The asset the request addresses.
    /// - `spec`: What to send and what to do with the answer.
    /// - `sink`: Where the response body is written, or null to discard it.
    /// - `uri`: The address this hop is sent to.
    /// - `headers`: The `Range` or `Content-Range` to send, if any.
    /// - `content_type`: The content type to send, or null to send none.
    /// - `ranged`: Whether a `Range` is among `headers`.
    /// - `follows`: Whether a redirect is followed rather than refused.
    /// - `location_buffer`: Where a redirect's `Location` is copied.
    /// - Returns: The answer, or the location to follow.
    fn attempt(shared: *std.http.Client, node: *mod.Node, spec: RequestSpec, sink: ?*std.Io.Writer, uri: std.Uri, headers: []const std.http.Header, content_type: ?[]const u8, ranged: bool, follows: bool, location_buffer: []u8) mod.StorageError!Hop {
        // Only a whole body may travel compressed, and it is decoded on arrival. A
        // range or a size is of the asset's own bytes, and a server asked for one
        // of an encoding would answer about the encoding instead.
        const compressible = spec.method == .GET and sink != null and !ranged;

        var request = shared.request(spec.method, uri, .{
            .extra_headers = headers,
            .headers = .{
                .content_type = if (content_type) |text| .{ .override = text } else .default,
                .accept_encoding = if (compressible) .default else .{ .override = "identity" },
            },
            // Every redirect comes back here, to be followed by `transact` or
            // refused — never followed by the client on a method's behalf.
            .redirect_behavior = .unhandled,
        }) catch |err| return Self.mapTransport(err);
        defer request.deinit();
        if (!compressible) {
            // A server that compresses anyway is refused rather than misread.
            request.accept_encoding = @splat(false);
            request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        }

        if (spec.body) |bytes| {
            request.transfer_encoding = .{ .content_length = bytes.len };
            var body_buffer: [64]u8 = undefined;
            var body = request.sendBody(&body_buffer) catch |err| return Self.mapTransport(err);
            body.writer.writeAll(bytes) catch |err| return Self.mapTransport(err);
            body.end() catch |err| return Self.mapTransport(err);
        } else {
            request.sendBodiless() catch |err| return Self.mapTransport(err);
        }

        var response = request.receiveHead(&.{}) catch |err| return Self.mapTransport(err);

        const status = response.head.status;
        if (follows and Self.isFollowedRedirect(status)) {
            const location = response.head.location orelse {
                log.debug("{s}:{d} :: redirect without a location [{s}]", .{ @src().file, @src().line, node.urlString() });
                return mod.StorageError.Permanent;
            };
            if (location.len > location_buffer.len) {
                log.debug("{s}:{d} :: redirect location too long [{d}]", .{ @src().file, @src().line, location.len });
                return mod.StorageError.Permanent;
            }
            @memcpy(location_buffer[0..location.len], location);
            return Hop{ .redirect = location_buffer[0..location.len] };
        }
        if (spec.empty_when_unsatisfiable and status == .range_not_satisfiable) {
            return Hop{ .done = .{ .status = status, .content_length = 0 } };
        }
        if (Self.mapStatus(status)) |err| {
            log.debug("{s}:{d} :: {s} {s} answered {d}", .{
                @src().file, @src().line, @tagName(spec.method), node.urlString(), @backingInt(status),
            });
            return err;
        }

        const content_length = response.head.content_length;
        // While the head is still alive: the slices below point into a buffer the
        // request owns, and initialising the body stream invalidates them.
        if (spec.apply_attributes) {
            try Self.applyAttributes(node, &response);
        }

        // A compressed body's length is the encoding's, which nothing here reports.
        const encoded = response.head.content_encoding != .identity;

        if (sink) |writer| {
            // A body announcing more than the cap is refused before a byte of it is
            // read; a compressed one only says how long the encoding is, so it is
            // counted as it decodes instead.
            if (spec.max_body_bytes > 0 and !encoded) {
                if (content_length) |announced| {
                    if (announced > spec.max_body_bytes) {
                        log.debug("{s}:{d} :: body of {d} bytes exceeds the cap of {d}", .{ @src().file, @src().line, announced, spec.max_body_bytes });
                        return mod.StorageError.Permanent;
                    }
                }
            }
            // Only what `accept_encoding` offered gets past `receiveHead`, so the
            // encoding is one `std.http.Decompress` can take.
            const encoding = response.head.content_encoding;
            const window = node.allocator.alloc(u8, encoding.minBufferCapacity()) catch return mod.StorageError.OutOfMemory;
            defer node.allocator.free(window);

            var transfer_buffer: [Self.transfer_buffer_size]u8 = undefined;
            var arriving = response.reader(&transfer_buffer);

            // SAFETY: the counter's buffer; the hashed reader fills before it reads.
            var counted_buffer: [Self.transfer_buffer_size]u8 = undefined;
            // SAFETY: initialised below whenever `arriving` is pointed at it.
            var counted: std.Io.Reader.Hashed(ProgressCounter) = undefined;
            if (node.progress) |progress| {
                // After any redirect, so the length is the one the bytes arrive under.
                progress.begin(content_length);
                counted = .init(arriving, .{ .progress = progress }, &counted_buffer);
                arriving = &counted.reader;
            }

            // SAFETY: initialised by `init` before anything reads it.
            var decompress: std.http.Decompress = undefined;
            const reader = decompress.init(arriving, window, encoding);
            // A `200` to a ranged request ignored the range, and a `206` may send more
            // than it was asked for; either way the caller's range is cut from the
            // body as it arrives, so the sink never holds more than it asked for.
            const wanted: mod.Range = if (ranged) spec.range orelse .all else .all;
            const skip: u64 = if (status == .ok) wanted.offset else 0;
            const limit: ?u64 = if (wanted.length == mod.Range.unlimited) null else wanted.length;
            Self.streamBody(reader, writer, spec.max_body_bytes, skip, limit) catch |err| {
                log.debug("{s}:{d} :: response body failed [{t}]", .{ @src().file, @src().line, err });
                // A failed sink is the caller's writer refusing, which a retry cannot
                // fix and which every other backend reports as `Permanent`; so is a
                // body past the cap, which the same server will send again.
                return switch (err) {
                    error.WriteFailed, error.BodyTooLarge => mod.StorageError.Permanent,
                    // A failure of the connection is worth retrying; one the
                    // connection did not report is the decoder refusing a corrupt
                    // body, which the same server will send again.
                    error.ReadFailed => if (response.bodyErr() != null) mod.StorageError.Transient else mod.StorageError.Permanent,
                };
            };
        } else if (spec.body != null) {
            // The client closes a connection whose request carried a body unless
            // the response was read to its end, so every `PUT` would otherwise pay
            // for a fresh connection — and a TLS handshake — on the next request.
            // The body is the server's commentary on a success; a failure to drain
            // it costs only the connection.
            var drained = response.reader(&.{});
            _ = drained.discardRemaining() catch |err| {
                log.debug("{s}:{d} :: response body not drained [{t}]", .{ @src().file, @src().line, err });
            };
        }
        return Hop{ .done = .{ .status = status, .content_length = if (encoded) null else content_length } };
    }

    /// Streams a decoded body into `writer`: `skip` bytes dropped, then at most
    /// `limit` delivered, failing once more than `cap` would be.
    ///
    /// The range is a silent stop — the rest of the body is simply not read, which
    /// costs the connection rather than the caller — while the cap is a failure:
    /// exactly `cap` bytes are allowed, and one more is `BodyTooLarge`, found by
    /// peeking so nothing past it is buffered for the sink.
    ///
    /// - `reader`: The decoded body.
    /// - `writer`: Where it goes.
    /// - `cap`: The most bytes allowed; zero means no cap.
    /// - `skip`: Bytes to drop first, for a server that ignored the range's offset.
    /// - `limit`: The most bytes to deliver, or null for the rest of the body.
    fn streamBody(reader: *std.Io.Reader, writer: *std.Io.Writer, cap: u64, skip: u64, limit: ?u64) (error{ ReadFailed, WriteFailed, BodyTooLarge })!void {
        var to_skip = skip;
        while (to_skip > 0) {
            to_skip -= reader.discard(.limited64(to_skip)) catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => return error.ReadFailed,
            };
        }

        const capped: ?u64 = if (cap > 0) cap else null;
        const stop: ?u64 = if (limit) |wanted| @min(wanted, capped orelse wanted) else capped;
        var remaining = stop orelse {
            _ = try reader.streamRemaining(writer);
            return;
        };
        while (remaining > 0) {
            remaining -= reader.stream(writer, .limited64(remaining)) catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed, error.WriteFailed => |failure| return failure,
            };
        }
        // Stopped by the range rather than the cap: what follows is not wanted.
        if (limit) |wanted| {
            if (capped == null or wanted <= capped.?) {
                return;
            }
        }
        _ = reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => return,
            error.ReadFailed => return error.ReadFailed,
        };
        return error.BodyTooLarge;
    }

    /// Reports whether a status is a redirect a read follows.
    ///
    /// The five that name a new location for the same request; `304` is a cache
    /// answer to a conditional request, which nothing here sends, and `300` offers
    /// a choice rather than making one.
    ///
    /// - `status`: The status the server answered with.
    /// - Returns: Whether it is followed.
    fn isFollowedRedirect(status: std.http.Status) bool {
        return switch (status) {
            .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => true,
            else => false,
        };
    }

    /// Copies the attributes a response carries onto the node.
    ///
    /// Called while the response head is still valid, because every value here is
    /// a slice into it — the node's setters take their own copies, which is what
    /// lets the response be released immediately afterwards.
    ///
    /// - `node`: The asset whose attributes are filled in.
    /// - `response`: The response to read them from.
    fn applyAttributes(node: *mod.Node, response: *std.http.Client.Response) mod.StorageError!void {
        // A compressed body's length is the encoding's, not the asset's — which is the
        // size every other operation reports — so it is left unknown instead.
        node.size = if (response.head.content_encoding == .identity) response.head.content_length else null;
        // No HTTP header carries a creation time, so it stays unset — the same
        // divergence `file://` already documents.
        node.created = null;
        node.modified = null;
        try node.setEtag(null);
        if (response.head.content_type) |value| {
            try node.setContentType(value);
        }

        var headers = response.head.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "etag")) {
                // Verbatim, quotes and any `W/` included: they are part of the
                // entity tag, and a value stripped of them cannot be handed back to
                // a server in a conditional request.
                try node.setEtag(header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "last-modified")) {
                node.modified = HttpDate.parse(header.value);
            }
        }
    }

    /// Renders a `Range` header, or null when the range asks for everything.
    ///
    /// Answering null for a whole-asset read matters: a server that sees any
    /// `Range` at all may answer `206` with different framing, so asking for
    /// everything explicitly would make the ordinary read take the partial path for
    /// no gain. The header is sent only when the caller actually wants a slice.
    ///
    /// - `buffer`: Where the value is rendered.
    /// - `wanted`: The range to ask for.
    /// - Returns: The header value, or null when no header is needed.
    fn rangeHeader(buffer: []u8, wanted: mod.Range) ?[]const u8 {
        if (wanted.offset == 0 and wanted.length == mod.Range.unlimited) {
            return null;
        }
        if (wanted.length == mod.Range.unlimited) {
            return std.fmt.bufPrint(buffer, "bytes={d}-", .{wanted.offset}) catch null;
        }
        // Saturating: the length is the caller's, and one large enough to overflow
        // the sum is still a range running to the end of the asset. A zero length
        // never reaches here — the operations answer it without a request.
        return std.fmt.bufPrint(buffer, "bytes={d}-{d}", .{
            wanted.offset, wanted.offset +| wanted.length -| 1,
        }) catch null;
    }

    /// Maps a transport failure onto the storage error set.
    ///
    /// The other half of the boundary from `mapStatus`: a request that never
    /// reached a status still has to arrive as an error a caller already handles.
    /// The split that matters is retryable from not — a refused connection may
    /// succeed later, a rejected certificate will not.
    ///
    /// - `err`: The failure to map.
    /// - Returns: The storage error it becomes.
    fn mapTransport(err: anyerror) mod.StorageError {
        log.debug("{s}:{d} :: transport failed [{t}]", .{ @src().file, @src().line, err });
        return switch (err) {
            error.Canceled => mod.StorageError.Cancelled,
            error.OutOfMemory => mod.StorageError.OutOfMemory,
            error.UnsupportedUriScheme, error.UriMissingHost => mod.StorageError.InvalidUrl,
            error.ConnectionRefused,
            error.ConnectionResetByPeer,
            error.ConnectionTimedOut,
            error.NetworkUnreachable,
            error.HostLacksNetworkAddresses,
            error.TemporaryNameServerFailure,
            error.UnknownHostName,
            error.WriteFailed,
            error.ReadFailed,
            => mod.StorageError.Transient,
            else => mod.StorageError.Permanent,
        };
    }

    /// Takes the session lock, mapping cancellation onto the storage error set.
    ///
    /// Serialises a node's session so two operations cannot race the staged body —
    /// concurrent appends losing each other's bytes, or a `close` dropping what an
    /// append is still writing.
    ///
    /// - `io`: I/O implementation the operation runs under.
    fn lockExclusive(self: *Self, io: std.Io) mod.StorageError!void {
        self.lock.lock(io) catch return mod.StorageError.Cancelled;
    }

    /// Drops any staged replacement without committing it.
    ///
    /// Split from `close` so `deinit` can reach it without taking the lock.
    fn discard(self: *Self) void {
        if (self.staged) |*staged| {
            staged.deinit(self.allocator);
        }
        self.staged = null;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// The fixture the wire tests talk to: a small Python object store.
///
/// `std.http.Client` offers no seam to intercept, so covering the request path at
/// all means talking to a real server. Running that server out of process — see
/// `scripts/http_fixture.py` — is what keeps an HTTP server implementation out of
/// a storage library, which has no business containing one.
///
/// `make test-zig` starts it and publishes its port in the environment; a test run
/// that bypasses the Makefile finds the variable unset and fails saying so, rather
/// than passing quietly without having tested anything.
const Fixture = struct {
    const Self = @This();

    /// The environment variable `make test-zig` publishes the fixture's port in.
    ///
    /// An ephemeral port rather than a fixed one, so a developer already using the
    /// number does not get a mysterious failure. It travels in the environment
    /// rather than a file so the tests depend on neither a working directory nor a
    /// path inside the tree.
    const port_variable: []const u8 = "ZIGSTORAGE_HTTP_FIXTURE_PORT";

    /// Allocator every result this fixture hands back is drawn from.
    allocator: std.mem.Allocator,
    /// I/O implementation every request runs under.
    io: std.Io,
    /// The base address of the running fixture, e.g. `http://127.0.0.1:51869`.
    base: []const u8,

    /// Finds the running fixture and clears anything a previous test left in it.
    ///
    /// The single place a test learns where the fixture is, so a run that forgot to
    /// start one fails here with an actionable message rather than as a connection
    /// error from whichever case happened to run first. Resetting on the way in
    /// rather than on the way out is what keeps a case that failed midway from
    /// poisoning the next one.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation the operation runs under.
    /// - Returns: The located fixture; the caller must release it.
    fn connect(allocator: std.mem.Allocator, io: std.Io) !Self {
        const text = std.testing.environ.getAlloc(allocator, Self.port_variable) catch |err| {
            log.err("the http:// tests need the Python fixture `make test-zig` starts; {s} is unset [{t}] — run `make test-zig` rather than `zig build test`", .{
                Self.port_variable, err,
            });
            return error.FixtureNotRunning;
        };
        defer allocator.free(text);

        const port = try std.fmt.parseInt(u16, std.mem.trim(u8, text, " \n\r\t"), 10);
        const base = try allocator.print("http://127.0.0.1:{d}", .{port});
        errdefer allocator.free(base);

        const self: Self = .{ .allocator = allocator, .io = io, .base = base };
        try self.reset();
        return self;
    }

    /// Releases the fixture's address.
    ///
    /// The address is the only thing a fixture owns — the server itself belongs to
    /// the Makefile, and outlives every test in the run.
    fn deinit(self: *Self) void {
        self.allocator.free(self.base);
    }

    /// Empties the fixture's store and request log.
    ///
    /// Called on connect rather than on teardown, so a test that fails midway
    /// still leaves the next one a clean fixture.
    fn reset(self: *const Self) !void {
        // Named `handle` rather than `node`: Zig forbids shadowing the `node`
        // method just below it.
        var handle = try self.node("control/reset");
        defer handle.deinit();
        _ = try handle.exists();
    }

    /// Addresses `path` on the running fixture.
    ///
    /// Every case addresses the same server on a port only discovered at run time,
    /// so joining the base here is what keeps that detail out of the cases and lets
    /// them read as the behaviour they are checking.
    ///
    /// - `path`: The path to address, without a leading slash.
    /// - Returns: The node; the caller must release it.
    fn node(self: *const Self, path: []const u8) !mod.Node {
        var buffer: [256]u8 = undefined;
        const url = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ self.base, path });
        return mod.Node.init(self.allocator, self.io, .{ .block = .empty }, url);
    }

    /// Reads everything the fixture has been asked, as the JSON it reports.
    ///
    /// This is what lets a test assert on the headers that were *sent* rather than
    /// only on what came back — the out-of-process equivalent of reaching into the
    /// server and reading what it saw.
    ///
    /// - Returns: The request journal as JSON text, owned by the caller.
    fn journal(self: *const Self) ![]u8 {
        var handle = try self.node("control/log");
        defer handle.deinit();
        return handle.read(.all);
    }
};

test "http date reads an imf-fixdate and refuses the obsolete forms" {
    try std.testing.expectEqual(@as(?i64, 784_111_777), HttpDate.parse("Sun, 06 Nov 1994 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, 0), HttpDate.parse("Thu, 01 Jan 1970 00:00:00 GMT"));

    // RFC 9110 names two obsolete formats a recipient must also accept. Reading
    // them would be three parsers for one field; an unparsed timestamp is missing
    // metadata rather than a failed read, so these resolve to null instead.
    try std.testing.expectEqual(@as(?i64, null), HttpDate.parse("Sunday, 06-Nov-94 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, null), HttpDate.parse("Sun Nov  6 08:49:37 1994"));
    try std.testing.expectEqual(@as(?i64, null), HttpDate.parse("nonsense"));
}

test "http status maps onto the storage error set" {
    try std.testing.expectEqual(@as(?mod.StorageError, null), mod.HttpBackend.mapStatus(.ok));
    try std.testing.expectEqual(@as(?mod.StorageError, null), mod.HttpBackend.mapStatus(.partial_content));
    try std.testing.expectEqual(mod.StorageError.NotFound, mod.HttpBackend.mapStatus(.not_found).?);
    try std.testing.expectEqual(mod.StorageError.Permission, mod.HttpBackend.mapStatus(.forbidden).?);
    try std.testing.expectEqual(mod.StorageError.Transient, mod.HttpBackend.mapStatus(.too_many_requests).?);
    try std.testing.expectEqual(mod.StorageError.Permanent, mod.HttpBackend.mapStatus(.internal_server_error).?);

    // "Not implemented" is wholesale equivalent to unsupported. "Method not
    // allowed" is not: it refuses a verb on one resource, which says nothing about
    // what the backend can do.
    try std.testing.expectEqual(mod.StorageError.Unsupported, mod.HttpBackend.mapStatus(.not_implemented).?);
    try std.testing.expectEqual(mod.StorageError.Permanent, mod.HttpBackend.mapStatus(.method_not_allowed).?);
}

test "http cannot truncate to a non-zero length" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "http://127.0.0.1:1/report.bin");
    defer node.deinit();

    // No HTTP verb shrinks an object to a chosen length, and emulating one with a
    // read-modify-write could not be atomic. Nothing is sent, so this needs no
    // server to prove it.
    try std.testing.expectError(mod.StorageError.Unsupported, node.truncate(5));
}

test "http cannot enumerate" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "https://example.com/dir/");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.Unsupported, node.enumerate());
}

test "http refuses the directory operations" {
    const allocator = std.testing.allocator;

    var backend = mod.HttpBackend.init(allocator);
    defer backend.deinit();

    // Decided before any request would be built, so no server is needed.
    try mod.BackendConformance.runDirectoryUnsupported(mod.HttpBackend, &backend, allocator, std.testing.io, "https://example.com");
    try mod.BackendConformance.runFileUnsupported(mod.HttpBackend, &backend, allocator, std.testing.io, "https://example.com");
}

test "http sends nothing while a session is being built" {
    const allocator = std.testing.allocator;

    // Port 1 has nothing listening, so any request would fail outright. That is
    // the assertion: everything before the commit is local, which is what lets
    // `close` promise the asset is untouched.
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "http://127.0.0.1:1/settings.json");
    defer node.deinit();

    try node.open();
    try node.append("discarded");
    try std.testing.expect(node.isOpen());
    node.close();
    try std.testing.expect(!node.isOpen());
}

test "http commits a session as one put and reads it back" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/settings.json");
    defer node.deinit();

    // Building the body sends nothing; `save` is the single request that commits.
    try node.open();
    try node.append("{\"a\":");
    try node.append("1}");
    try node.save();
    try std.testing.expect(!node.isOpen());

    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("{\"a\":1}", stored);

    const seen = try fixture.journal();
    defer allocator.free(seen);
    // One PUT for the commit, carrying the type the address implies.
    try std.testing.expect(std.mem.find(u8, seen, "\"method\": \"PUT\"") != null);
    try std.testing.expect(std.mem.find(u8, seen, "application/json") != null);
}

test "http asks for a range and honours a partial answer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/report.bin");
    defer node.deinit();
    try node.open();
    try node.append("0123456789");
    try node.save();

    const slice = try node.read(.{ .offset = 2, .length = 3 });
    defer allocator.free(slice);
    try std.testing.expectEqualStrings("234", slice);

    const seen = try fixture.journal();
    defer allocator.free(seen);
    try std.testing.expect(std.mem.find(u8, seen, "bytes=2-4") != null);
}

test "http slices client-side when the server ignores the range" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    // This path answers `200` with the whole body however the range was asked,
    // which a server is free to do. The caller's contract is its range regardless.
    var node = try fixture.node("control/ignore");
    defer node.deinit();

    const slice = try node.read(.{ .offset = 2, .length = 3 });
    defer allocator.free(slice);
    try std.testing.expectEqualStrings("234", slice);
}

test "http turns an unsatisfiable range into an empty read" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/report.bin");
    defer node.deinit();
    try node.open();
    try node.append("short");
    try node.save();

    // Reading past the end is an empty result on every other backend. The server
    // reports it as a refusal, but the answer to the caller's question is the same.
    const nothing = try node.read(.{ .offset = 500 });
    defer allocator.free(nothing);
    try std.testing.expectEqualStrings("", nothing);
}

test "http maps a missing asset onto not found" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/absent.bin");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.NotFound, node.read(.all));
    try std.testing.expect(!try node.exists());
    try std.testing.expectError(mod.StorageError.NotFound, node.remove());
}

test "http maps a refused status onto the matching error" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    const cases = [_]struct { path: []const u8, expected: mod.StorageError }{
        .{ .path = "control/status/403", .expected = mod.StorageError.Permission },
        .{ .path = "control/status/429", .expected = mod.StorageError.Transient },
        .{ .path = "control/status/500", .expected = mod.StorageError.Permanent },
        .{ .path = "control/status/501", .expected = mod.StorageError.Unsupported },
        .{ .path = "control/status/405", .expected = mod.StorageError.Permanent },
    };
    for (cases) |case| {
        var node = try fixture.node(case.path);
        defer node.deinit();
        try std.testing.expectError(case.expected, node.read(.all));
    }
}

test "http answers a zero-length read without asking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/zero-read.bin");
    defer node.deinit();
    try node.open();
    try node.append("0123456789");
    try node.save();

    const bytes = try node.read(.{ .offset = 0, .length = 0 });
    defer allocator.free(bytes);
    try std.testing.expectEqual(0, bytes.len);

    // No range can spell "no bytes", so the only correct request is none at all —
    // one omitting the header would have fetched the whole asset to discard it.
    // The commit above is the only request this address should have seen.
    const seen = try fixture.journal();
    defer allocator.free(seen);
    var requests: usize = 0;
    var cursor: usize = 0;
    while (std.mem.findPos(u8, seen, cursor, "/store/zero-read.bin")) |found| {
        requests += 1;
        cursor = found + 1;
    }
    try std.testing.expectEqual(1, requests);
}

test "http streams a zero-length range without asking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/zero-stream.bin");
    defer node.deinit();
    try node.open();
    try node.append("0123456789");
    try node.save();

    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try node.streamTo(&sink.writer, .{ .offset = 0, .length = 0 });
    try std.testing.expectEqual(0, sink.written().len);
}

test "http writing nothing leaves the asset alone" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/zero-write.bin");
    defer node.deinit();
    try node.open();
    try node.append("0123456789");
    try node.save();

    // Offset zero is the case with no `Content-Range` to build: an empty `PUT`
    // without one would replace the whole asset with nothing.
    try node.write("", 0, mod.Range.unlimited);
    try node.append("");

    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("0123456789", stored);
}

test "http bounds a range whose length would overflow the sum" {
    var buffer: [64]u8 = undefined;
    const value = HttpBackend.rangeHeader(&buffer, .{
        .offset = 10,
        .length = std.math.maxInt(u64) - 5,
    }).?;
    // Saturating rather than wrapping: still a range running to the end.
    try std.testing.expect(std.mem.startsWith(u8, value, "bytes=10-"));
}

test "http writes a range out of session" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/report.bin");
    defer node.deinit();
    try node.open();
    try node.append("0123456789");
    try node.save();

    try node.write("XY", 4, mod.Range.unlimited);

    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("0123XY6789", stored);

    const seen = try fixture.journal();
    defer allocator.free(seen);
    // The header is what makes a `PUT` partial rather than a replacement.
    try std.testing.expect(std.mem.find(u8, seen, "bytes 4-5/*") != null);
}

test "http appends by discovering the end first" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/log.txt");
    defer node.deinit();
    try node.open();
    try node.append("first");
    try node.save();

    // `append` carries no offset, so out of session the backend has to ask where
    // the end is before it can write there.
    try node.append("-second");

    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("first-second", stored);

    const seen = try fixture.journal();
    defer allocator.free(seen);
    try std.testing.expect(std.mem.find(u8, seen, "\"method\": \"HEAD\"") != null);
    try std.testing.expect(std.mem.find(u8, seen, "bytes 5-11/*") != null);
}

test "http truncating to zero empties the asset" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/report.bin");
    defer node.deinit();
    try node.open();
    try node.append("0123456789");
    try node.save();

    try node.truncate(0);
    try std.testing.expect(try node.isEmpty());
}

test "http removes an asset" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/doomed.bin");
    defer node.deinit();
    try node.open();
    try node.append("x");
    try node.save();
    try std.testing.expect(try node.exists());

    try node.remove();
    try std.testing.expect(!try node.exists());
}

test "http moves an asset with a put and a delete" {
    const allocator = std.testing.allocator;

    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var source = try fixture.node("store/move-from.bin");
    defer source.deinit();
    try source.open();
    try source.append("relocated");
    try source.save();

    var dest = try fixture.node("store/move-to.bin");
    defer dest.deinit();

    // Two requests rather than one verb: HTTP has no move, so the copy lands and
    // only then does the source go.
    var landed = try source.moveTo(&dest);
    defer landed.deinit();
    try std.testing.expect(landed.eql(&dest));

    const bytes = try landed.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("relocated", bytes);
    try std.testing.expect(!try source.exists());

    try landed.remove();
}

test "http reads attributes from a head response" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/report.json");
    defer node.deinit();
    try node.open();
    try node.append("{}");
    try node.save();

    try node.fetchAttributes();

    try std.testing.expectEqual(@as(?u64, 2), node.size);
    // Verbatim, quotes included: they are part of the entity tag, and a value
    // stripped of them cannot be handed back in a conditional request.
    try std.testing.expectEqualStrings("\"abc123\"", node.etag.?);
    try std.testing.expectEqual(@as(?i64, 784_111_777), node.modified);
    // No HTTP header carries a creation time.
    try std.testing.expectEqual(@as(?i64, null), node.created);

    const seen = try fixture.journal();
    defer allocator.free(seen);
    try std.testing.expect(std.mem.find(u8, seen, "\"method\": \"HEAD\"") != null);
}

test "http streams a body without holding it whole" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/stream.bin");
    defer node.deinit();
    try node.open();
    try node.append("streamed through");
    try node.save();

    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try node.streamTo(&sink.writer, .all);
    try std.testing.expectEqualStrings("streamed through", sink.written());
}

test "http takes a whole body compressed and hands out the bytes as stored" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    // The fixture compresses whenever it is allowed to, as a CDN does.
    var node = try fixture.node("control/gzip");
    defer node.deinit();

    const bytes = try node.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("as stored", bytes);

    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try node.streamTo(&sink.writer, .all);
    try std.testing.expectEqualStrings("as stored", sink.written());

    const journal = try fixture.journal();
    defer allocator.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"accept_encoding\": \"gzip, deflate\"") != null);
}

test "http asks for a range and a size of the bytes as stored" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/gzip");
    defer node.deinit();

    // A range of a compressed encoding is not a range of the asset, so a slice is
    // asked for uncompressed; the fixture ignores `Range`, and the read rebases.
    const slice = try node.read(.{ .offset = 3, .length = 6 });
    defer allocator.free(slice);
    try std.testing.expectEqualStrings("stored", slice);

    // Likewise a size: an encoding's length is not the asset's.
    try node.fetchAttributes();
    try std.testing.expectEqual(@as(?u64, "as stored".len), node.size);

    const journal = try fixture.journal();
    defer allocator.free(journal);
    const Entry = struct {
        const Self = @This();

        method: []const u8,
        path: []const u8,
        accept_encoding: []const u8,
    };
    const entries = try std.json.parseFromSlice([]const Entry, allocator, journal, .{ .ignore_unknown_fields = true });
    defer entries.deinit();
    // The journal's own read is a whole GET, so only this node's requests count.
    var asked: usize = 0;
    for (entries.value) |entry| {
        if (!std.mem.eql(u8, entry.path, "/control/gzip")) {
            continue;
        }
        try std.testing.expectEqualStrings("identity", entry.accept_encoding);
        asked += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), asked);
}

test "http downloads into a file through a node writer, counting as it goes" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    // Several transfer buffers long, so the count is made of many reads.
    // SAFETY: every byte is written by the loop below before anything reads it.
    var payload: [5 * HttpBackend.transfer_buffer_size + 7]u8 = undefined;
    for (&payload, 0..) |*byte, i| {
        byte.* = @truncate(i *% 31);
    }
    var source = try fixture.node("store/download.bin");
    defer source.deinit();
    try source.open();
    try source.append(&payload);
    try source.save();

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var dest = try scratch.node("download.bin");
    defer dest.deinit();

    var progress: mod.Progress = .{};
    source.progress = &progress;
    // SAFETY: the writer fills the prefix it reports; nothing else is read.
    var buffer: [4096]u8 = undefined;
    var into = try dest.writer(&buffer);
    defer into.deinit();
    try source.streamTo(&into.interface, .all);
    try into.finish();

    const stored = try dest.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualSlices(u8, &payload, stored);
    try std.testing.expectEqual(@as(u64, payload.len), progress.expected.load(.acquire));
    try std.testing.expectEqual(@as(u64, payload.len), progress.transferred.load(.acquire));
    try std.testing.expectEqual(@as(?f64, 1.0), progress.fraction());
}

test "http counts a compressed body as it travelled" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/gzip");
    defer node.deinit();
    var progress: mod.Progress = .{};
    node.progress = &progress;

    const bytes = try node.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("as stored", bytes);

    // The announced length is the encoding's, and the count reaches it exactly.
    const expected = progress.expected.load(.acquire);
    try std.testing.expect(expected != 0 and expected != "as stored".len);
    try std.testing.expectEqual(expected, progress.transferred.load(.acquire));
}

test "http counts a body of unknown length without a fraction" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/chunked");
    defer node.deinit();
    var progress: mod.Progress = .{};
    node.progress = &progress;

    const bytes = try node.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("in pieces", bytes);
    try std.testing.expectEqual(@as(u64, "in pieces".len), progress.transferred.load(.acquire));
    try std.testing.expectEqual(@as(?f64, null), progress.fraction());
}

test "http clears a previous transfer's count when the next one fails" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/never-stored.bin");
    defer node.deinit();
    // As a finished download would leave it.
    var progress: mod.Progress = .{};
    progress.begin(4);
    progress.advance(4);
    node.progress = &progress;

    try std.testing.expectError(mod.StorageError.NotFound, node.read(.all));
    try std.testing.expectEqual(@as(u64, 0), progress.transferred.load(.acquire));
    try std.testing.expectEqual(@as(?f64, null), progress.fraction());
}

test "http reports a sink that refuses the body as permanent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/chunked");
    defer node.deinit();
    // Too small for the body: the caller's writer fails, not the network.
    // SAFETY: the writer fills the prefix it reports; nothing else is read.
    var storage: [2]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&storage);
    try std.testing.expectError(mod.StorageError.Permanent, node.streamTo(&sink, .all));
}

test "http leaves a file as it was when its download fails" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var dest = try scratch.node("kept.bin");
    defer dest.deinit();
    var before: std.Io.Reader = .fixed("before");
    try dest.streamFrom(&before);

    var source = try fixture.node("store/missing.bin");
    defer source.deinit();
    {
        // SAFETY: the writer fills the prefix it reports; nothing else is read.
        var buffer: [64]u8 = undefined;
        var into = try dest.writer(&buffer);
        defer into.deinit();
        try std.testing.expectError(mod.StorageError.NotFound, source.streamTo(&into.interface, .all));
    }

    const stored = try dest.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("before", stored);
}

test "http bounds a request with a deadline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/stall/2000");
    defer node.deinit();

    // The bound `std.http.Client` does not offer: a server that accepts and then
    // stalls is exactly what a connect-level timeout would miss.
    node.backend.http.timeout_ms = 40;
    try std.testing.expectError(mod.StorageError.Transient, node.read(.all));
}

test "http reports an interrupted in-place mutation as not durable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/stall/2000");
    defer node.deinit();
    node.backend.http.timeout_ms = 40;

    // The request may or may not have been applied before the deadline, and the
    // library cannot tell which. `Transient` would invite a retry that appends
    // twice for the neighbouring `append`; this is the ambiguity `NotDurable`
    // exists to carry, so it stays off the retry axis.
    try std.testing.expectError(mod.StorageError.NotDurable, node.write("XY", 0, mod.Range.unlimited));
}

test "http reports an interrupted commit as transient" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/stall/2000");
    defer node.deinit();
    node.backend.http.timeout_ms = 40;

    try node.open();
    try node.append("{}");

    // A commit replaces the whole asset, so repeating it lands the same bytes —
    // which is what makes retrying safe here and not for the in-place case above.
    try std.testing.expectError(mod.StorageError.Transient, node.save());
}

test "http follows redirects without changing the node's address" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/hops/2");
    defer node.deinit();
    const before = try allocator.dupe(u8, node.urlString());
    defer allocator.free(before);

    const bytes = try node.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("arrived", bytes);

    // The bytes came from somewhere else, but the node still names what the
    // caller asked for: identity and content diverge for the call, and the
    // address is not quietly rewritten underneath them.
    try std.testing.expectEqualStrings(before, node.urlString());
}

test "http gives up on a redirect chain that will not end" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    // One hop past what the client follows, so the limit is a real bound rather
    // than a number nothing tests.
    var node = try fixture.node("control/hops/4");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.Permanent, node.read(.all));
}

test "http treats a trailing slash as an ordinary address" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/docs/");
    defer node.deinit();

    // The local backends refuse the byte operations on an address ending in `/`
    // — `backend_conformance.zig` binds them to it. HTTP has no directories, so refusing
    // here would make a perfectly ordinary URL unaddressable.
    try std.testing.expect(node.isDirectory());
    try node.open();
    try node.append("an index page");
    try node.save();

    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("an index page", stored);
}

test "http never follows a redirect for a deletion" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    // A `DELETE` carries no body, so the client would have followed it to the next
    // hop and deleted whatever the server pointed at.
    var node = try fixture.node("control/hops/1");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.Permanent, node.remove());

    const seen = try fixture.journal();
    defer allocator.free(seen);
    try std.testing.expect(std.mem.find(u8, seen, "/control/hops/0") == null);
}

test "http follows a redirect for a head request as a read does" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/hops/2");
    defer node.deinit();
    // `read` arrives; `exists` must agree rather than report the redirect itself.
    try std.testing.expect(try node.exists());
}

test "http refuses a redirect out of the network schemes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/elsewhere");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.Permanent, node.read(.all));
}

test "http hands back no more than the range asked for, whatever the server sends" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/oversize");
    defer node.deinit();
    const bytes = try node.read(.{ .offset = 0, .length = 64 });
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 64), bytes.len);
}

test "http refuses a partial write whose last byte has no offset" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/edge.bin");
    defer node.deinit();
    // `offset + len - 1` past `u64`: refused before anything is sent, not wrapped
    // or trapped.
    try std.testing.expectError(mod.StorageError.Permanent, node.write("xy", std.math.maxInt(u64), 2));
}

test "http takes the largest timeout as a bound rather than a fault" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/hops/0");
    defer node.deinit();
    node.backend.http.timeout_ms = std.math.maxInt(u64);
    const bytes = try node.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("arrived", bytes);
}

test "http refuses a body past its cap, however it is framed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    // Exactly the cap is allowed: "arrived" is seven bytes.
    var plain = try fixture.node("control/hops/0");
    defer plain.deinit();
    plain.backend.http.max_body_bytes = 7;
    const exact = try plain.read(.all);
    defer allocator.free(exact);
    try std.testing.expectEqualStrings("arrived", exact);

    // One past it is refused — from the announced length, before reading.
    plain.backend.http.max_body_bytes = 6;
    try std.testing.expectError(mod.StorageError.Permanent, plain.read(.all));

    // A body with no length is counted as it arrives.
    var chunked = try fixture.node("control/chunked");
    defer chunked.deinit();
    chunked.backend.http.max_body_bytes = 5;
    try std.testing.expectError(mod.StorageError.Permanent, chunked.read(.all));

    // A compressed one is counted as it decodes, which is what bounds its expansion.
    var compressed = try fixture.node("control/gzip");
    defer compressed.deinit();
    compressed.backend.http.max_body_bytes = 4;
    try std.testing.expectError(mod.StorageError.Permanent, compressed.read(.all));
    compressed.backend.http.max_body_bytes = 64;
    const decoded = try compressed.read(.all);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("as stored", decoded);
}

test "http keeps the source's content type across a move" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var source = try fixture.node("store/typed.dat");
    defer source.deinit();
    try source.setContentType("application/json");
    try source.open();
    try source.append("{}");
    try source.save();

    // Inferred from its name, the destination would be an octet stream.
    var dest = try fixture.node("store/moved.dat");
    defer dest.deinit();
    var landed = try source.moveTo(&dest);
    defer landed.deinit();
    try landed.fetchAttributes();
    try std.testing.expectEqualStrings("application/json", landed.content_type.?);
}

test "http counts every 2xx as success" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    for ([_][]const u8{ "control/status/203", "control/status/207" }) |path| {
        var node = try fixture.node(path);
        defer node.deinit();
        try std.testing.expect(try node.exists());
    }
}

test "http streams only the range asked for when the server ignores it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    // The fixture answers `200` with "0123456789" however the range was asked.
    var node = try fixture.node("control/ignore");
    defer node.deinit();
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try node.streamTo(&sink.writer, .{ .offset = 2, .length = 3 });
    try std.testing.expectEqualStrings("234", sink.written());

    var oversize = try fixture.node("control/oversize");
    defer oversize.deinit();
    var bounded: std.Io.Writer.Allocating = .init(allocator);
    defer bounded.deinit();
    try oversize.streamTo(&bounded.writer, .{ .offset = 0, .length = 16 });
    try std.testing.expectEqual(@as(usize, 16), bounded.written().len);
}

test "http keeps one client per io and reuses it" {
    const first = try HttpBackend.sharedClient(std.testing.io);
    const again = try HttpBackend.sharedClient(std.testing.io);
    try std.testing.expectEqual(first, again);
}

test "http reports an append the server cannot place as permanent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    // Chunked, so a `HEAD` announces no length and there is no end to append at.
    var node = try fixture.node("control/chunked");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.Permanent, node.append("more"));
}

test "http reports a body it cannot decode as permanent, not retryable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/corrupt");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.Permanent, node.read(.all));
}

test "http reports a deletion cut off by its deadline as of unknown effect" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("control/stall/1000");
    defer node.deinit();
    node.backend.http.timeout_ms = 50;
    try std.testing.expectError(mod.StorageError.NotDurable, node.remove());
}

test "http closes the idle connections a host is done with" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try Fixture.connect(allocator, io);
    defer fixture.deinit();

    var node = try fixture.node("store/idle.json");
    defer node.deinit();
    try node.open();
    try node.append("{}");
    try node.save();
    const stored = try node.read(.all);
    allocator.free(stored);

    HttpBackend.closeIdle(io);
    const shared = try HttpBackend.sharedClient(io);
    try std.testing.expectEqual(@as(usize, 0), shared.connection_pool.free_len);
}
