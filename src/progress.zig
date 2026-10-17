const std = @import("std");
const mod = @import("module.zig");

/// How far one transfer has got, shared between the task moving the bytes and any
/// task watching them.
///
/// Two counters and nothing else, so the watcher polls rather than being called:
/// a callback would run on the transferring task, leaving whoever drew from it to
/// lock against that task, and no allocation or lock is needed to read two
/// numbers that only the transfer writes. The caller owns it, hands a node a
/// pointer through `Node.progress`, and reads it from wherever it likes for as
/// long as the transfer runs.
///
/// **The counts are of the bytes as they travel, not as they are stored.** A body
/// sent compressed is counted before it is decoded, because that is the length a
/// server announces — so `transferred` reaches `expected` exactly, and both are
/// smaller than the asset they deliver.
///
/// Only `http://` and `https://` report today: the other schemes are local, and
/// fast enough that nothing has asked. A node whose scheme does not report leaves
/// the counters as it found them.
///
/// Zig-only for now; the C and Swift surfaces do not carry it yet.
pub const Progress = struct {
    const Self = @This();

    /// The counters are `usize`, not `u64`: 32-bit targets (the Android consumers)
    /// have no native 64-bit atomics, and `@atomicStore`/`@atomicRmw` reject a type
    /// wider than a register. `usize` is u32 there and u64 on 64-bit hosts, which is
    /// where HTTP transfers (the only reporter) actually run, so no real transfer
    /// loses range. Values at the API boundary stay `u64` to match `Content-Length`.
    const Count = usize;

    /// Bytes received so far, as they travelled.
    transferred: std.atomic.Value(Count) = .init(0),

    /// How many bytes the transfer announced it would carry; zero while that is
    /// unknown, which a server sending no `Content-Length` leaves it.
    expected: std.atomic.Value(Count) = .init(0),

    /// Starts counting a new transfer from nothing.
    ///
    /// Called once a response has answered, after any redirect, so the length is
    /// the one the bytes will actually arrive under.
    ///
    /// - `expected`: What the transfer announced, or null when it announced nothing.
    pub fn begin(self: *Self, expected: ?u64) void {
        self.transferred.store(0, .release);
        // Saturate rather than wrap on a 32-bit target asked to count past 4 GiB.
        self.expected.store(std.math.cast(Count, expected orelse 0) orelse std.math.maxInt(Count), .release);
    }

    /// Counts bytes that have just arrived, saturating rather than wrapping.
    ///
    /// The counters are `usize`, so on a 32-bit target a transfer past 4 GiB would
    /// otherwise wrap and send `fraction` back towards zero — `begin` already
    /// saturates `expected` for the same reason.
    ///
    /// - `count`: How many arrived.
    pub fn advance(self: *Self, count: usize) void {
        var current = self.transferred.load(.monotonic);
        while (true) {
            const next = std.math.add(usize, current, count) catch std.math.maxInt(usize);
            current = self.transferred.cmpxchgWeak(current, next, .acq_rel, .monotonic) orelse return;
        }
    }

    /// Reports how much of the transfer is done.
    ///
    /// - Returns: The fraction from 0 to 1, or null while the length is unknown.
    pub fn fraction(self: *const Self) ?f64 {
        const expected = self.expected.load(.acquire);
        if (expected == 0) return null;
        const transferred = self.transferred.load(.acquire);
        // A server that sent more than it announced is still finished, not past it.
        return @min(1.0, @as(f64, @floatFromInt(transferred)) / @as(f64, @floatFromInt(expected)));
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "progress knows no fraction until a length is announced" {
    var progress: mod.Progress = .{};
    try std.testing.expectEqual(@as(?f64, null), progress.fraction());

    progress.begin(null);
    progress.advance(10);
    try std.testing.expectEqual(@as(?f64, null), progress.fraction());
    try std.testing.expectEqual(@as(usize, 10), progress.transferred.load(.acquire));
}

test "progress counts toward the announced length and never past it" {
    var progress: mod.Progress = .{};
    progress.begin(200);
    progress.advance(50);
    try std.testing.expectEqual(@as(?f64, 0.25), progress.fraction());
    progress.advance(250);
    try std.testing.expectEqual(@as(?f64, 1.0), progress.fraction());

    // A new transfer starts from nothing.
    progress.begin(8);
    try std.testing.expectEqual(@as(?f64, 0.0), progress.fraction());
}

test "progress saturates rather than wrapping" {
    var progress: mod.Progress = .{};
    progress.begin(std.math.maxInt(usize));
    progress.advance(std.math.maxInt(usize) - 1);
    progress.advance(5);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), progress.transferred.load(.acquire));
    try std.testing.expectEqual(@as(?f64, 1.0), progress.fraction());
}
