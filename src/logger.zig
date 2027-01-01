const std = @import("std");
const mod = @import("module.zig");

/// Severity as it crosses the C boundary, ordered least to most severe so a
/// consumer can filter numerically.
///
/// Backed by `c_int` because the C enum is, and the callback passes one by value:
/// a narrower Zig representation only worked while every ABI happened to widen it.
pub const LogLevel = enum(c_int) {
    debug = 0,
    info = 1,
    warn = 2,
    err = 3,

    /// Maps a `std.log.Level` onto the FFI representation.
    ///
    /// The library logs through `std.log`, but a host sees only these four levels,
    /// so the two vocabularies meet in one place.
    ///
    /// - `level`: The severity to map.
    /// - Returns: The matching level.
    pub fn fromStd(level: std.log.Level) LogLevel {
        return switch (level) {
            .debug => .debug,
            .info => .info,
            .warn => .warn,
            .err => .err,
        };
    }
};

/// The C callback a host installs to receive diagnostics. `scope` and `message`
/// are borrowed for the duration of the call only — the callee must copy what it
/// needs and must never retain either pointer.
pub const LogCallback = *const fn (level: LogLevel, scope: [*:0]const u8, message: [*:0]const u8) callconv(.c) void;

/// Routes the library's scoped diagnostics either to an installed host callback
/// (the Swift wrapper forwards them into `os.Logger`) or to stderr.
///
/// A namespace over process-global state, because `std_options.logFn` is a
/// compile-time function pointer with no instance to hang off. The state is a
/// single atomic pointer plus an atomic level, so installing a callback from one
/// thread while another logs is safe.
pub const Logger = struct {
    const Self = @This();

    /// Longest message rendered through the callback path; longer messages are
    /// truncated rather than allocated for, since logging must never fail.
    const message_max: usize = 2048;

    /// The installed host callback, or null while diagnostics go to stderr.
    var callback: std.atomic.Value(?LogCallback) = .init(null);

    /// The level in force until a host sets one: everything in a debug build,
    /// warnings and errors otherwise.
    const default_threshold: LogLevel = if (mod.is_debug) .debug else .warn;

    /// Messages below this level are dropped before formatting.
    var threshold: std.atomic.Value(LogLevel) = .init(Self.default_threshold);

    /// Installs the host callback, or removes it when passed null.
    ///
    /// How diagnostics reach a host's own logging rather than stderr — which for a
    /// library embedded in an application is usually the only place they are
    /// visible at all.
    ///
    /// - `new_callback`: The sink to install, or null to return to stderr.
    pub fn setCallback(new_callback: ?LogCallback) void {
        Self.callback.store(new_callback, .release);
    }

    /// Sets the minimum level that reaches the callback or stderr.
    ///
    /// Filtering here rather than in the host means a suppressed message costs
    /// nothing but the comparison.
    ///
    /// - `new_level`: The minimum severity to emit.
    pub fn setLevel(new_level: LogLevel) void {
        Self.threshold.store(new_level, .release);
    }

    /// Reports the minimum severity currently being emitted.
    ///
    /// Lets a caller skip building a message that would be dropped, which is the one
    /// cost filtering cannot remove on its own. The value is read without
    /// synchronising against an in-flight `setLevel`, so it is advisory: a level
    /// changed concurrently may or may not be reflected.
    ///
    /// - Returns: The current minimum severity.
    pub fn level() LogLevel {
        return Self.threshold.load(.acquire);
    }

    /// Routes one log record to the installed callback, or to `std`'s own logger.
    ///
    /// This is the function an executable names in `std_options`, so every scoped
    /// diagnostic in the library arrives here. A record below the configured level is
    /// dropped before it is formatted, and one above it is rendered into a fixed
    /// buffer and truncated rather than allocated for, because logging must never
    /// fail. Nothing is retained: the scope and message a callback receives are
    /// borrowed for the duration of that call only.
    ///
    /// - `message_level`: Severity of the message.
    /// - `scope`: Logging scope the message came from.
    /// - `format`: Format string.
    /// - `args`: Arguments to call it with.
    pub fn logFn(comptime message_level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
        const mapped: LogLevel = .fromStd(message_level);
        if (@backingInt(mapped) < @backingInt(Self.level())) {
            return;
        }

        const installed = Self.callback.load(.acquire) orelse {
            std.log.defaultLog(message_level, scope, format, args);
            return;
        };

        // Rendered into a stack buffer rather than an allocation: the logger has no
        // allocator, and a log call must not be able to fail. The final byte is
        // reserved for the sentinel the C side requires.
        //
        // Through a fixed writer rather than `bufPrint`, so the truncated length is
        // observed rather than assumed. `bufPrint` reports the overflow without
        // saying how much it wrote, so recovering by emitting the buffer's full
        // width is only safe as long as it happens to fill greedily — which it
        // does today, and which nothing in its contract promises. `buffered` is
        // exactly the prefix that was written, whatever the writer did.
        var buffer: [Self.message_max]u8 = undefined;
        var writer: std.Io.Writer = .fixed(buffer[0 .. buffer.len - 1]);
        writer.print(format, args) catch {};
        const rendered = writer.buffered();
        buffer[rendered.len] = 0;

        installed(mapped, @tagName(scope), @ptrCast(rendered.ptr));
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// Records the last message delivered to the callback, so a test can assert on
/// exactly what a host would receive.
///
/// Process-global rather than an instance, because `LogCallback` is a bare C
/// function pointer with nowhere to hang a context.
const Capture = struct {
    const Self = @This();

    var length: usize = 0;
    var text: [Logger.message_max]u8 = undefined;

    /// Records one delivered message for a test to assert on.
    ///
    /// The message is copied rather than borrowed onward: the callback owns it only
    /// for the duration of the call, which is exactly the contract a real consumer
    /// has to honour, so recording it any other way would test a promise the C
    /// surface does not make. The severity and scope are ignored, since the tests
    /// assert on the rendered text.
    ///
    /// - `level`: Severity of the message.
    /// - `scope`: Logging scope the message came from.
    /// - `message`: The rendered text, borrowed for the call.
    fn receive(level: LogLevel, scope: [*:0]const u8, message: [*:0]const u8) callconv(.c) void {
        _ = .{ level, scope };
        const span = std.mem.span(message);
        Self.length = span.len;
        @memcpy(Self.text[0..span.len], span);
    }

    /// Reports the text recorded by the last delivery.
    ///
    /// Spans the length the callback actually saw rather than the buffer's, which is
    /// what makes a truncated message distinguishable from a padded one. Empty until
    /// a message has been delivered.
    ///
    /// - Returns: The recorded message, borrowed from the capture buffer.
    fn recorded() []const u8 {
        return Self.text[0..Self.length];
    }
};

test "logger truncates an overlong message to what was actually rendered" {
    const original = mod.Logger.level();
    defer mod.Logger.setLevel(original);
    defer mod.Logger.setCallback(null);

    Capture.length = 0;
    mod.Logger.setCallback(Capture.receive);
    mod.Logger.setLevel(.debug);

    // Comfortably wider than the render buffer, so the message has to be cut.
    const overlong: []const u8 = &@as([Logger.message_max * 2]u8, @splat('x'));
    mod.Logger.logFn(.debug, .zigstorage_logger_capture, "{s}", .{overlong});

    // Every delivered byte came from the message, and the result is a prefix of
    // what was asked for rather than the buffer's full width padded with whatever
    // the renderer left behind.
    try std.testing.expect(Capture.length > 0);
    try std.testing.expect(Capture.length < Logger.message_max);
    try std.testing.expect(std.mem.startsWith(u8, overlong, Capture.recorded()));
}

test "logger delivers a short message whole" {
    const original = mod.Logger.level();
    defer mod.Logger.setLevel(original);
    defer mod.Logger.setCallback(null);

    Capture.length = 0;
    mod.Logger.setCallback(Capture.receive);
    mod.Logger.setLevel(.debug);

    mod.Logger.logFn(.warn, .zigstorage_logger_capture, "count {d}", .{42});
    try std.testing.expectEqualStrings("count 42", Capture.recorded());
}

test "logger level defaults to build mode" {
    const expected: mod.LogLevel = if (mod.is_debug) .debug else .warn;
    try std.testing.expectEqual(expected, mod.Logger.level());
}

test "logger level round-trips" {
    const original = mod.Logger.level();
    defer mod.Logger.setLevel(original);

    mod.Logger.setLevel(.err);
    try std.testing.expectEqual(mod.LogLevel.err, mod.Logger.level());
}

test "log level maps from std" {
    try std.testing.expectEqual(mod.LogLevel.debug, mod.LogLevel.fromStd(.debug));
    try std.testing.expectEqual(mod.LogLevel.err, mod.LogLevel.fromStd(.err));
}
