const std = @import("std");
const log = std.log.scoped(.zigstorage_web_server);
const mod = @import("module.zig");

/// The demo's HTTP front end.
///
/// Deliberately the plainest server that can exercise the library: on the loopback
/// interface, with no TLS and no authentication. It exists to show what the storage
/// module does, and every request it serves turns into library calls the moment it
/// has been routed.
///
/// **Not a production server, and it is not trying to be.** Each connection is
/// served in a task of its own. Serving them one at a time once let a browser's idle
/// keep-alive socket — or a speculative preconnect that never sent a request — hold
/// the only slot while every other request waited behind it; the library is
/// thread-safe, so nothing about concurrent connections needs guarding here.
pub const Server = struct {
    const Self = @This();

    /// Head and body buffers per connection. Large enough for the page and for a
    /// pasted document, and small enough to sit on the stack.
    const buffer_size: usize = 64 * 1024;

    /// Largest request body the demo accepts, so a stray upload cannot exhaust
    /// memory on a machine someone is only trying the library on.
    const body_max: usize = 4 * 1024 * 1024;

    /// Longest disk key the demo accepts, decoded.
    const key_max: usize = 1024;

    /// How long to wait after a failed `accept` before trying again.
    const accept_backoff_ms: i64 = 100;

    /// The IANA user port range, inclusive: below it needs privileges, and above it
    /// is the ephemeral range the OS hands out to outbound connections.
    pub const min_port: u16 = 1024;
    pub const max_port: u16 = 49151;

    /// Environment variable the port is read from.
    pub const port_variable: []const u8 = "ZIGSTORAGE_WEB_PORT";

    /// Environment variable that suppresses the browser launch when set to `0`.
    pub const open_variable: []const u8 = "ZIGSTORAGE_WEB_OPEN";

    allocator: std.mem.Allocator,
    io: std.Io,
    handler: mod.Handler,
    port: u16,

    /// Creates a server bound to nothing yet.
    ///
    /// Binding happens in `run`, so a caller that only wants to know the
    /// configuration never takes the port.
    ///
    /// - `allocator`: Allocator replies and nodes are drawn from.
    /// - `io`: I/O implementation the socket and every storage call run under.
    /// - `environ`: Process environment handed to each node.
    /// - `port`: TCP port to listen on, or null to pick one at random.
    /// - Returns: The initialised value; fails when the working directory is unresolvable.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, port: ?u16) !Self {
        return Self{
            .allocator = allocator,
            .io = io,
            .handler = try .init(allocator, io, environ),
            .port = port orelse Self.randomPort(io),
        };
    }

    /// Releases the server.
    ///
    /// The listening socket is closed by `run`, which is the only thing that opens
    /// one, so there is nothing left here but the API surface.
    pub fn deinit(self: *Self) void {
        self.handler.deinit();
    }

    /// Binds the port and serves until the process is stopped.
    ///
    /// Never returns on its own: a demo runs until someone interrupts it. A
    /// connection that fails mid-request is logged and dropped rather than taking
    /// the server down with it, so a browser that gives up on a request does not
    /// end the session.
    ///
    /// - `out`: Where the startup banner is written.
    /// - `environ`: Process environment, read for the browser opt-out.
    /// - Returns: Fails only when the port cannot be bound.
    pub fn run(self: *Self, out: *std.Io.Writer, environ: std.process.Environ) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        var listener = try address.listen(self.io, .{ .reuse_address = true });
        defer listener.socket.close(self.io);

        try out.print("zigstorage demo on http://127.0.0.1:{d}\n", .{self.port});
        try out.print("  assets  {s}/<key>\n", .{mod.asset_prefix});
        try out.print("  store   {s}\n", .{mod.store_url});
        try out.print("  stop    ctrl-c\n\n", .{});
        try out.flush();

        // After the banner, not before: if the launch fails the operator still has
        // the address on screen, which is the whole fallback.
        if (Self.wantsBrowser(self.allocator, environ)) {
            var url_buffer: [64]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/", .{self.port}) catch return;
            self.openInBrowser(url);
        }

        // Never awaited: the server runs until the process is stopped, and a task
        // releases its own resources when it finishes.
        var connections: std.Io.Group = .init;
        while (true) {
            const stream = listener.accept(self.io) catch |err| {
                log.debug("{s}:{d} :: accept failed [{t}]", .{ @src().file, @src().line, err });
                // A failure that persists — out of descriptors, say — would
                // otherwise spin a core retrying it. Cancellation is the only
                // failure, and it ends the server as it would anywhere else.
                try self.io.sleep(.fromMilliseconds(Self.accept_backoff_ms), .awake);
                continue;
            };
            connections.concurrent(self.io, Self.connection, .{ self, stream }) catch {
                // No task to give it: served here instead, holding the loop for its
                // duration as every connection once did.
                Self.connection(self, stream);
            };
        }
    }

    /// Serves one connection to its end, then closes it.
    ///
    /// - `self`: The server.
    /// - `stream`: The accepted connection, owned from here on.
    fn connection(self: *Self, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);
        self.serve(stream) catch |err| {
            log.debug("{s}:{d} :: connection ended [{t}]", .{ @src().file, @src().line, err });
        };
    }

    /// Reports the port the demo should bind.
    ///
    /// A port is a per-machine value, so there is no default worth hardcoding: an
    /// environment naming none asks for a random one instead. Anything unparseable
    /// is treated the same way, so a typo costs a different port rather than a demo
    /// that will not start.
    ///
    /// - `allocator`: Allocator the environment value is read into.
    /// - `environ`: Process environment the port is read from.
    /// - Returns: The port named, or null to pick one at random.
    pub fn portFrom(allocator: std.mem.Allocator, environ: std.process.Environ) ?u16 {
        const text = environ.getAlloc(allocator, Self.port_variable) catch return null;
        defer allocator.free(text);
        const port = std.fmt.parseInt(u16, text, 10) catch return null;
        // Zero would bind wherever the OS chose while the banner and the browser
        // said `:0`, and a privileged port needs rights the demo should not ask for.
        if (port < Self.min_port or port > Self.max_port) {
            return null;
        }
        return port;
    }

    /// Serves every request on one connection.
    ///
    /// Keep-alive is honoured, so a browser loading the page and then calling the
    /// API reuses the connection rather than reconnecting per request.
    ///
    /// - `stream`: The accepted connection.
    fn serve(self: *Self, stream: std.Io.net.Stream) !void {
        var read_buffer: [Self.buffer_size]u8 = undefined;
        var write_buffer: [Self.buffer_size]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var writer = stream.writer(self.io, &write_buffer);

        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (http.reader.state == .ready) {
            var request = http.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                else => return err,
            };
            try self.dispatch(&request);
        }
    }

    /// Routes one request and writes its answer.
    ///
    /// The whole routing table, kept in one function so the demo's surface can be
    /// read top to bottom. Anything unrecognised is a `404` rather than a hang.
    ///
    /// - `request`: The request to answer.
    fn dispatch(self: *Self, request: *std.http.Server.Request) !void {
        const target = request.head.target;
        const path = Self.pathOf(target);
        const method = request.head.method;
        // A disk key arrives percent-encoded, since it may carry separators the
        // route would otherwise swallow. Decoded into this call's own buffer.
        var decoded: [Self.key_max]u8 = undefined;

        if (std.mem.eql(u8, path, "/") and method == .GET) {
            return request.respond(mod.Page.html, .{
                .extra_headers = &.{.{ .name = "content-type", .value = mod.Page.contentType() }},
            });
        }

        if (std.mem.eql(u8, path, "/api/assets")) {
            if (method != .GET) {
                return Self.fail(request, .method_not_allowed, "listing takes GET");
            }
            return self.answer(request, self.handler.list());
        }

        if (Self.suffixOf(path, "/api/assets/")) |key| {
            if (key.len == 0) {
                return Self.fail(request, .bad_request, "an asset needs a key");
            }
            return switch (method) {
                .GET => self.answer(request, self.handler.read(key)),
                .PUT, .POST => {
                    // The head's slices point into a buffer the body reader reuses,
                    // so anything still needed afterwards is copied out first.
                    const owned_key = try self.allocator.dupe(u8, key);
                    defer self.allocator.free(owned_key);
                    const owned_kind = if (request.head.content_type) |kind|
                        try self.allocator.dupe(u8, kind)
                    else
                        null;
                    defer if (owned_kind) |kind| {
                        self.allocator.free(kind);
                    };

                    const body = self.readBody(request) catch |err| return Self.bodyFailed(request, err);
                    defer self.allocator.free(body);
                    return self.answer(request, self.handler.replace(owned_key, body, owned_kind));
                },
                .DELETE => self.answer(request, self.handler.remove(key)),
                else => Self.fail(request, .method_not_allowed, "an asset takes GET, PUT, POST, or DELETE"),
            };
        }

        if (Self.suffixOf(path, "/api/move/")) |key| {
            if (key.len == 0) {
                return Self.fail(request, .bad_request, "a move needs a key");
            }
            if (method != .PUT and method != .POST) {
                return Self.fail(request, .method_not_allowed, "a move takes PUT or POST");
            }
            // Copied before the body is read: the head's slices point into a buffer
            // the body reader reuses.
            const owned_key = try self.allocator.dupe(u8, key);
            defer self.allocator.free(owned_key);

            const body = self.readBody(request) catch |err| return Self.bodyFailed(request, err);
            defer self.allocator.free(body);
            const destination = std.mem.trim(u8, body, " \t\r\n");
            if (destination.len == 0) {
                return Self.fail(request, .bad_request, "a move needs a destination");
            }
            return self.answer(request, self.handler.move(owned_key, destination));
        }

        if (std.mem.eql(u8, path, "/api/store")) {
            if (method != .GET) {
                return Self.fail(request, .method_not_allowed, "the store takes GET");
            }
            return self.answer(request, self.handler.storeLoad());
        }

        if (Self.suffixOf(path, "/api/store/")) |raw| {
            if (raw.len == 0) {
                return Self.fail(request, .bad_request, "a store key cannot be empty");
            }
            // The page sends `encodeURIComponent(key)`, so `my key` arrives as
            // `my%20key` and has to be decoded to be stored as what was typed.
            const key = Self.decode(&decoded, raw) orelse {
                return Self.fail(request, .bad_request, "the key is not valid percent-encoding");
            };
            if (method != .PUT and method != .POST) {
                return Self.fail(request, .method_not_allowed, "a store key takes PUT or POST");
            }
            // Copied for the same reason as above: reading the body invalidates it.
            const owned_key = try self.allocator.dupe(u8, key);
            defer self.allocator.free(owned_key);

            const body = self.readBody(request) catch |err| return Self.bodyFailed(request, err);
            defer self.allocator.free(body);
            return self.answer(request, self.handler.storeSet(owned_key, body));
        }

        if (std.mem.eql(u8, path, "/api/disk")) {
            return switch (method) {
                .GET => self.answer(request, self.handler.diskStatus()),
                .PUT, .POST => {
                    const body = self.readBody(request) catch |err| return Self.bodyFailed(request, err);
                    defer self.allocator.free(body);
                    // Anything but an explicit "true" turns it off, so a malformed
                    // body can only ever close the gate.
                    const on = std.mem.find(u8, body, "true") != null;
                    return self.answer(request, self.handler.diskEnable(on));
                },
                else => Self.fail(request, .method_not_allowed, "the disk gate takes GET, PUT, or POST"),
            };
        }

        if (std.mem.eql(u8, path, "/api/disk/files")) {
            if (method != .GET) {
                return Self.fail(request, .method_not_allowed, "listing takes GET");
            }
            return self.answer(request, self.handler.diskList());
        }

        if (Self.suffixOf(path, "/api/disk/move/")) |raw| {
            if (raw.len == 0) {
                return Self.fail(request, .bad_request, "a move needs a key");
            }
            const key = Self.decode(&decoded, raw) orelse {
                return Self.fail(request, .bad_request, "the key is not valid percent-encoding");
            };
            if (method != .PUT and method != .POST) {
                return Self.fail(request, .method_not_allowed, "a move takes PUT or POST");
            }
            const owned_key = try self.allocator.dupe(u8, key);
            defer self.allocator.free(owned_key);

            const body = self.readBody(request) catch |err| return Self.bodyFailed(request, err);
            defer self.allocator.free(body);
            const destination = std.mem.trim(u8, body, " \t\r\n");
            if (destination.len == 0) {
                return Self.fail(request, .bad_request, "a move needs a destination");
            }
            return self.answer(request, self.handler.diskMove(owned_key, destination));
        }

        if (Self.suffixOf(path, "/api/disk/files/")) |raw| {
            if (raw.len == 0) {
                return Self.fail(request, .bad_request, "a file needs a key");
            }
            const key = Self.decode(&decoded, raw) orelse {
                return Self.fail(request, .bad_request, "the key is not valid percent-encoding");
            };
            return switch (method) {
                .GET => self.answer(request, self.handler.diskRead(key)),
                .PUT, .POST => {
                    const owned_key = try self.allocator.dupe(u8, key);
                    defer self.allocator.free(owned_key);
                    const owned_kind = if (request.head.content_type) |kind|
                        try self.allocator.dupe(u8, kind)
                    else
                        null;
                    defer if (owned_kind) |kind| {
                        self.allocator.free(kind);
                    };

                    const body = self.readBody(request) catch |err| return Self.bodyFailed(request, err);
                    defer self.allocator.free(body);
                    return self.answer(request, self.handler.diskReplace(owned_key, body, owned_kind));
                },
                .DELETE => self.answer(request, self.handler.diskRemove(key)),
                else => Self.fail(request, .method_not_allowed, "a file takes GET, PUT, POST, or DELETE"),
            };
        }

        return Self.fail(request, .not_found, "no such route");
    }

    /// Writes a handler's outcome, whichever way it went.
    ///
    /// The one place a storage error becomes a status, so no handler writes a
    /// response of its own and the mapping cannot drift between routes.
    ///
    /// - `request`: The request being answered.
    /// - `outcome`: What the handler produced.
    fn answer(self: *Self, request: *std.http.Server.Request, outcome: mod.zigstorage.StorageError!mod.Reply) !void {
        var reply = outcome catch |err| {
            return Self.fail(request, mod.Handler.statusFor(err), @errorName(err));
        };
        defer reply.deinit(self.allocator);

        try request.respond(reply.body, .{
            .status = reply.status,
            .extra_headers = &.{.{ .name = "content-type", .value = reply.content_type }},
        });
    }

    /// Writes an error as JSON.
    ///
    /// JSON rather than plain text so a client parses one shape whatever happened,
    /// which is what lets the page report a failure without a second code path.
    ///
    /// - `request`: The request being answered.
    /// - `status`: The status to report.
    /// - `reason`: A short human-readable explanation.
    fn fail(request: *std.http.Server.Request, status: std.http.Status, reason: []const u8) !void {
        var buffer: [256]u8 = undefined;
        const body = std.fmt.bufPrint(&buffer, "{{\"error\":\"{s}\"}}", .{reason}) catch "{\"error\":\"failed\"}";
        try request.respond(body, .{
            .status = status,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }

    /// Reads a request's whole body.
    ///
    /// **Invalidates every slice in `request.head`**, including the target and the
    /// content type, because the body reader reuses the buffer they point into.
    /// Anything still needed afterwards must be copied before this is called.
    ///
    /// Bounded, so a stray upload cannot exhaust memory on a machine someone is
    /// only trying the library on. The demo's writes take the body whole because
    /// that is what a form submission is; the library itself does not have to, and
    /// a session is how a caller avoids it.
    ///
    /// - `request`: The request whose body is read.
    /// - Returns: The body, owned by the caller.
    fn readBody(self: *Self, request: *std.http.Server.Request) ![]u8 {
        var buffer: [Self.buffer_size]u8 = undefined;
        const reader = try request.readerExpectContinue(&buffer);
        return reader.allocRemaining(self.allocator, .limited(Self.body_max));
    }

    /// Answers a body that could not be read, or passes the failure on.
    ///
    /// A body past the limit is `413` rather than a dropped connection, which a page
    /// can only report as a network error. The connection closes after it, since the
    /// rest of the body is still unread on it.
    ///
    /// - `request`: The request whose body failed.
    /// - `err`: Why reading it failed.
    fn bodyFailed(request: *std.http.Server.Request, err: anyerror) !void {
        if (err != error.StreamTooLong) {
            return err;
        }
        try request.respond("{\"error\":\"the body is larger than the demo accepts\"}", .{
            .status = .payload_too_large,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }

    /// Reports whether the demo should open a browser at startup.
    ///
    /// On by default, because a demo that makes the operator copy a URL out of the
    /// terminal has an avoidable step in it. Off when `ZIGSTORAGE_WEB_OPEN` is `0`,
    /// which is what a headless host, a scripted run, or anyone who simply wants the
    /// server and not a new tab will want.
    ///
    /// - `allocator`: Allocator the environment value is read into.
    /// - `environ`: Process environment the setting is read from.
    /// - Returns: Whether a browser should be launched.
    fn wantsBrowser(allocator: std.mem.Allocator, environ: std.process.Environ) bool {
        const text = environ.getAlloc(allocator, Self.open_variable) catch return true;
        defer allocator.free(text);
        return !std.mem.eql(u8, text, "0");
    }

    /// Launches the system browser at the demo page, best effort.
    ///
    /// Failure is deliberately not fatal: a headless host has no browser to launch,
    /// the launcher may not be on `PATH`, and the server is perfectly usable without
    /// one — the address is already on screen either way.
    ///
    /// - `url`: The address to open.
    fn openInBrowser(self: *const Self, url: []const u8) void {
        const argv: []const []const u8 = if (mod.zigstorage.Platform.is_darwin)
            &.{ "open", url }
        else if (mod.zigstorage.Platform.is_windows)
            // The empty argument is the window title `start` expects before a URL;
            // without it the url is consumed as the title and nothing opens.
            &.{ "cmd", "/c", "start", "", url }
        else
            &.{ "xdg-open", url };

        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            log.warn("{s}:{d} :: could not launch a browser for [{s}] [{t}]", .{
                @src().file, @src().line, url, err,
            });
            return;
        };

        // The launcher exits as soon as it has handed the url off; waiting reaps it
        // rather than leaving a zombie for the lifetime of the server.
        _ = child.wait(self.io) catch |err| {
            log.warn("{s}:{d} :: browser launcher did not exit cleanly [{t}]", .{
                @src().file, @src().line, err,
            });
        };
    }

    /// Picks a port at random from the user range.
    ///
    /// Random rather than fixed so several demos can run side by side, and so a
    /// port left open by an earlier run is not the one the next one wants. Drawn
    /// from `io.random`, the seeded generator rather than `randomSecure`: the port
    /// only has to be unlikely to collide, and nothing about it is a secret.
    ///
    /// A collision is still possible, and shows up as a bind failure at startup
    /// rather than as anything subtler — `ZIGSTORAGE_WEB_PORT` is the way out.
    ///
    /// - `io`: I/O implementation supplying the entropy.
    /// - Returns: A port in `min_port...max_port`.
    fn randomPort(io: std.Io) u16 {
        var bytes: [2]u8 = undefined;
        io.random(&bytes);

        const span: u32 = @as(u32, Self.max_port) - Self.min_port + 1;
        const value: u32 = std.mem.readInt(u16, &bytes, .little);
        return @intCast(Self.min_port + value % span);
    }

    /// Percent-decodes a route key into `buffer`.
    ///
    /// Disk keys carry separators, so a client encodes them and the route decodes
    /// once, here. Decoding is deliberately *not* where traversal is refused —
    /// `Disk` does that on the resolved path, because that is the only place the
    /// library's own decoding has already happened.
    ///
    /// - `buffer`: Where the decoded key is written.
    /// - `raw`: The key as it appeared in the target.
    /// - Returns: The decoded key, or null when it is malformed or too long.
    fn decode(buffer: *[Self.key_max]u8, raw: []const u8) ?[]const u8 {
        var length: usize = 0;
        var index: usize = 0;
        while (index < raw.len) {
            if (length >= buffer.len) {
                return null;
            }
            const char = raw[index];
            if (char != '%') {
                buffer[length] = char;
                length += 1;
                index += 1;
                continue;
            }
            if (index + 3 > raw.len) {
                return null;
            }
            const high = std.fmt.charToDigit(raw[index + 1], 16) catch return null;
            const low = std.fmt.charToDigit(raw[index + 2], 16) catch return null;
            buffer[length] = @intCast(high * 16 + low);
            length += 1;
            index += 3;
        }
        return buffer[0..length];
    }

    /// Reports the path part of a request target, without any query.
    ///
    /// The demo routes on the path alone; a query is the client's business and is
    /// never part of which route answers.
    ///
    /// - `target`: The request target as sent.
    /// - Returns: The path, borrowed from `target`.
    fn pathOf(target: []const u8) []const u8 {
        const mark = std.mem.findScalar(u8, target, '?') orelse return target;
        return target[0..mark];
    }

    /// Reports what follows `prefix` in `path`, when the path starts with it.
    ///
    /// How every route carrying a key is recognised and split in one step, so the
    /// dispatch table reads as a list of prefixes rather than a chain of length
    /// arithmetic. A path equal to the prefix yields an empty remainder rather than
    /// null, which is what lets a missing key be reported as a bad request instead
    /// of falling through to the not-found case.
    ///
    /// - `path`: The request path.
    /// - `prefix`: The route prefix to match.
    /// - Returns: The remainder, or null when the path does not start with it.
    fn suffixOf(path: []const u8, prefix: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, path, prefix)) {
            return null;
        }
        return path[prefix.len..];
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "a server with no port named picks one in the user range" {
    var server = try Server.init(std.testing.allocator, std.testing.io, .{ .block = .empty }, null);
    defer server.deinit();

    try std.testing.expect(server.port >= Server.min_port);
    try std.testing.expect(server.port <= Server.max_port);
}

test "a server binds the port it is given" {
    var server = try Server.init(std.testing.allocator, std.testing.io, .{ .block = .empty }, 8080);
    defer server.deinit();

    try std.testing.expectEqual(@as(u16, 8080), server.port);
}

test "path drops a query" {
    try std.testing.expectEqualStrings("/api/assets", Server.pathOf("/api/assets?x=1"));
    try std.testing.expectEqualStrings("/api/assets", Server.pathOf("/api/assets"));
}

test "suffix matches only its own prefix" {
    try std.testing.expectEqualStrings("a.txt", Server.suffixOf("/api/assets/a.txt", "/api/assets/").?);
    try std.testing.expectEqual(@as(?[]const u8, null), Server.suffixOf("/api/store/a", "/api/assets/"));
}

test "every storage error maps onto a status" {
    // Exhaustive by construction: a case added to the error set fails to compile
    // here until it has a status, which is what stops a new error becoming a 500.
    inline for (comptime @typeInfo(mod.zigstorage.StorageError).error_set.error_names.?) |name| {
        const err = @field(mod.zigstorage.StorageError, name);
        const status = mod.Handler.statusFor(err);
        try std.testing.expect(@backingInt(status) >= 400);
    }
}

test "a configured port outside the user range is ignored" {
    // A stand-in environment is a POSIX block; Windows can only name the real one.
    if (comptime mod.zigstorage.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const Case = struct {
        const Self = @This();

        text: [:0]const u8,
        port: ?u16,
    };
    for ([_]Case{
        .{ .text = "ZIGSTORAGE_WEB_PORT=8080", .port = 8080 },
        .{ .text = "ZIGSTORAGE_WEB_PORT=0", .port = null },
        .{ .text = "ZIGSTORAGE_WEB_PORT=80", .port = null },
        .{ .text = "ZIGSTORAGE_WEB_PORT=60000", .port = null },
    }) |case| {
        var entries = [_:null]?[*:0]const u8{case.text.ptr};
        const environ: std.process.Environ = .{ .block = .{ .slice = &entries } };
        try std.testing.expectEqual(case.port, Server.portFrom(allocator, environ));
    }
}
