const std = @import("std");
const builtin = @import("builtin");

// -----------------------------------------------------------------------------
// Compile-time invariants

/// Whether this is a debug build. Drives the default log level, among others.
pub const is_debug: bool = builtin.mode == .Debug;

/// True where `bundle://` can be served through CoreFoundation. Elsewhere the
/// bundle backend keeps its shape and reports `Unsupported`.
pub const is_darwin: bool = builtin.os.tag.isDarwin();

/// True on Windows, where path and rename semantics diverge from POSIX.
pub const is_windows: bool = builtin.os.tag == .windows;

/// Constants supplied by `build.zig`, sourced from `build.zig.zon`.
pub const build_options = @import("build_options");

// -----------------------------------------------------------------------------
// Library types

pub const AsyncStorage = @import("async_storage.zig").AsyncStorage;
pub const Backend = @import("backend.zig").Backend;
pub const Completion = @import("async_storage.zig").Completion;
pub const BundleBackend = @import("bundle_backend.zig").BundleBackend;
pub const Conformance = @import("conformance.zig").Conformance;
pub const FileBackend = @import("file_backend.zig").FileBackend;
pub const FileIterator = @import("file_iterator.zig").FileIterator;
pub const ContainerBackend = @import("container_backend.zig").ContainerBackend;
pub const CreateOptions = @import("create_options.zig").CreateOptions;
pub const CreateSource = @import("create_source.zig").CreateSource;
/// The C-FFI surface. Referenced in a `comptime` block below so its `export fn`
/// declarations are analysed and emitted into the static library — an imported
/// file's decls are otherwise lazy, which silently produces a library with no
/// exported symbols.
pub const ffi = @import("ffi.zig");
pub const Format = @import("format.zig").Format;
pub const JsonFormat = @import("json_format.zig").JsonFormat;
pub const LogLevel = @import("logger.zig").LogLevel;
pub const LogCallback = @import("logger.zig").LogCallback;
pub const Logger = @import("logger.zig").Logger;
pub const MemoryBackend = @import("memory_backend.zig").MemoryBackend;
pub const MemoryIterator = @import("memory_iterator.zig").MemoryIterator;
pub const Mime = @import("mime.zig").Mime;
pub const Range = @import("range.zig").Range;
pub const RangeLength = @import("range.zig").RangeLength;
pub const WriteOptions = @import("write_options.zig").WriteOptions;
pub const Node = @import("node.zig").Node;
pub const Scheme = @import("scheme.zig").Scheme;
pub const Storage = @import("storage.zig").Storage;
pub const StorageIterator = @import("storage_iterator.zig").StorageIterator;
pub const StorageError = @import("error.zig").StorageError;
pub const Version = @import("version.zig").Version;

// -----------------------------------------------------------------------------
// Symbol emission

comptime {
    _ = ffi;
}

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
}
