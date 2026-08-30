const mod = @import("module.zig");

/// The backend that owns a scheme, owned by value.
///
/// A closed tagged union rather than a vtable: the scheme set is fixed, so
/// dispatch is a `switch` with no allocation and no indirect call, and adding a
/// backend cannot compile until every dispatch site handles it.
///
/// The variants hold backends rather than pointers to them, because a `Node` owns
/// the one its scheme names. Every backend is a small value whose real state is
/// either external — the filesystem, a bundle — or, for `memory://`, private to
/// the instance.
pub const Backend = union(mod.Scheme) {
    const Self = @This();

    file: mod.FileBackend,
    memory: mod.MemoryBackend,
    container: mod.ContainerBackend,
    bundle: mod.BundleBackend,
    // Two tags, one type. The union is keyed by `Scheme`, so each scheme needs a
    // variant — and the tag is what the canonical address is rebuilt from, so
    // folding these two would spell every `https://` address as `http://`. The
    // backend reads its transport from the address rather than from which variant
    // it happens to be in, so one type serves both.
    http: mod.HttpBackend,
    https: mod.HttpBackend,

    /// Releases whichever backend this holds.
    ///
    /// Dispatches to the active variant so a node can drop its backend without
    /// knowing which scheme it turned out to be.
    pub fn deinit(self: *Self) void {
        switch (self.*) {
            inline else => |*backend| backend.deinit(),
        }
    }
};
