const mod = @import("module.zig");

/// The backend that owns a scheme.
///
/// A closed tagged union rather than a vtable: the scheme set is fixed, so
/// dispatch is a `switch` with no allocation and no indirect call, and adding a
/// backend cannot compile until every dispatch site handles it.
///
pub const Backend = union(mod.Scheme) {
    const Self = @This();

    file: *mod.FileBackend,
    memory: *mod.MemoryBackend,
    container: *mod.ContainerBackend,
    bundle: *mod.BundleBackend,
};
