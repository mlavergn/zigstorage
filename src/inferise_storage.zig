//! Zig Storage — byte storage over scheme-routed backends (memory, file,
//! container, bundle) behind one interface, with a JSON format layer above it.
//!
//! This file exists so the generated documentation can find a root: Zig's autodoc
//! identifies a module's root by the source file whose basename matches the
//! artifact name, and ZIGSTYLE requires the barrel itself to be `module.zig`.
//! Nothing imports this file — the library and the CLI both go through the
//! barrel — so it re-exports rather than duplicating.

/// The library barrel: every public type and compile-time constant.
pub const storage = @import("module.zig");
