/// The package version, as declared in `build.zig.zon`.
///
/// Kept as a top-level constant so callers ported from the Swift package find the
/// name they already used. It is no longer a literal: the value crosses from the
/// Zig core, which reads it from `build.zig.zon` at build time, so the Zig API,
/// the C-FFI, and this wrapper can never report different versions.
///
/// Reading it needs no running core: the C entry point hands back a static string
/// and touches no runtime state.
public let packageVersion: String = StorageRuntimeService.version
