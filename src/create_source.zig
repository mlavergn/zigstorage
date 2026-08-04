const std = @import("std");

/// Options for `createFrom`, which writes an asset from a stream.
pub const CreateSource = struct {
    const Self = @This();

    /// Where the bytes come from. Drained to end of stream.
    reader: *std.Io.Reader,

    /// When false, an existing asset fails with `AlreadyExists`.
    replace: bool = true,
};
