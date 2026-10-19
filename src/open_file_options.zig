const std = @import("std");
const mod = @import("module.zig");

/// What an open file handle is for.
pub const OpenFileMode = enum {
    /// Read only, from the start of the file.
    read,
    /// Write only, from the start of the file, over whatever is there.
    write,
    /// Write only, from the end the file had when it was opened.
    ///
    /// End-at-open rather than `O_APPEND`: `std.Io` has no append flag, so the
    /// offset is placed once, and a second writer appending to the same file in
    /// the meantime is overwritten rather than followed. One writer per file, a
    /// log or a child process's stderr, is what this is for.
    append,
};

/// How `Node.openFile` opens the file behind an address.
///
/// A raw file handle writes in place, outside sessions and their atomic commit:
/// what reaches the file through it is visible at once and is as durable as the
/// filesystem makes it, no more.
pub const OpenFileOptions = struct {
    const Self = @This();

    /// What the handle is for.
    mode: mod.OpenFileMode = .read,
    /// Create the file, and any missing parent directory, when it is not there.
    /// Without it a missing file is `NotFound`.
    create: bool = false,
    /// Empty the file on opening. Honoured in `write` mode only.
    truncate: bool = false,

    /// Reports whether the handle writes.
    ///
    /// - Returns: Whether the mode is `write` or `append`.
    pub fn writes(self: *const Self) bool {
        return self.mode != .read;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "open file options read by default and write in the other two modes" {
    try std.testing.expect(!(mod.OpenFileOptions{}).writes());
    try std.testing.expect((mod.OpenFileOptions{ .mode = .write }).writes());
    try std.testing.expect((mod.OpenFileOptions{ .mode = .append }).writes());
}
