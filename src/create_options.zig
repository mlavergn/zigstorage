/// Options for `create`, which writes an asset whole.
pub const CreateOptions = struct {
    const Self = @This();

    /// The bytes to store.
    bytes: []const u8,

    /// When false, an existing asset fails with `AlreadyExists` instead of being
    /// replaced.
    replace: bool = true,
};
