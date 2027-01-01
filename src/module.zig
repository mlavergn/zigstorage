const std = @import("std");
const builtin = @import("builtin");

// -----------------------------------------------------------------------------
// Compile-time invariants

/// Whether this is a debug build. Drives the default log level, among others.
pub const is_debug: bool = builtin.mode == .debug;

/// Constants supplied by `build.zig`, sourced from `build.zig.zon`.
pub const build_options = @import("build_options");

/// The logging configuration of the static library, whose root module this is.
///
/// `std.log` reads `std_options` from the root module alone, so without this the
/// shipped library logs through `std.log.defaultLog` to the host's stderr and
/// `zigstorage_set_log_callback` never hears a thing. Every level is compiled
/// in and `Logger`'s runtime threshold does the filtering, so a host can turn
/// diagnostics up without a rebuild. An executable importing this module as a
/// dependency is its own root and keeps its own `std_options`.
pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = Logger.logFn,
};

// -----------------------------------------------------------------------------
// Library types

pub const AppGroup = @import("app_group.zig").AppGroup;
pub const Backend = @import("backend.zig").Backend;
/// The behavioural specification, exercised from each backend's own tests.
///
/// Exported because ZIGSTYLE routes every import through this barrel, so the tests
/// cannot reach it any other way — not because a consumer should call it. `runAll`
/// is generic over the backend, so nothing is instantiated outside a test build and
/// none of it reaches the shipped library.
pub const BackendConformance = @import("backend_conformance.zig").BackendConformance;
pub const BundleBackend = @import("bundle_backend.zig").BundleBackend;
pub const ContainerBackend = @import("container_backend.zig").ContainerBackend;
pub const StorageError = @import("error.zig").StorageError;
/// The C-FFI surface. Referenced in a `comptime` block below so its `export fn`
/// declarations are analysed and emitted into the static library — an imported
/// file's decls are otherwise lazy, which silently produces a library with no
/// exported symbols.
pub const ffi = @import("ffi.zig");
pub const FileBackend = @import("file_backend.zig").FileBackend;
pub const Format = @import("format.zig").Format;
pub const Home = @import("home.zig").Home;
pub const HttpBackend = @import("http_backend.zig").HttpBackend;
pub const JsonFormat = @import("json_format.zig").JsonFormat;
pub const LogCallback = @import("logger.zig").LogCallback;
pub const LogLevel = @import("logger.zig").LogLevel;
pub const Logger = @import("logger.zig").Logger;
pub const MemoryBackend = @import("memory_backend.zig").MemoryBackend;
pub const Mime = @import("mime.zig").Mime;
pub const Node = @import("node.zig").Node;
pub const Completion = @import("node_async.zig").Completion;
pub const NodeAsync = @import("node_async.zig").NodeAsync;
pub const NodeIterator = @import("node_iterator.zig").NodeIterator;
pub const NodePinnedReader = @import("node_pinned_reader.zig").NodePinnedReader;
pub const NodeReader = @import("node_reader.zig").NodeReader;
pub const NodeUrl = @import("node_url.zig").NodeUrl;
pub const NodeWriter = @import("node_writer.zig").NodeWriter;
pub const OpenFileMode = @import("open_file_options.zig").OpenFileMode;
pub const OpenFileOptions = @import("open_file_options.zig").OpenFileOptions;
pub const Progress = @import("progress.zig").Progress;
pub const Range = @import("range.zig").Range;
pub const Scheme = @import("scheme.zig").Scheme;
/// Test-only: a temporary directory addressed by its real path, shared by every
/// test that touches disk. Exported because a sibling test's only route to it is
/// the barrel; nothing references it outside a test build.
pub const Scratch = @import("scratch.zig").Scratch;
pub const Version = @import("version.zig").Version;
pub const ZonFormat = @import("zon_format.zig").ZonFormat;

// -----------------------------------------------------------------------------
// Platforms

/// Linux and every other non-Darwin POSIX target: libc's `environ` and the XDG layout.
pub const linux = @import("linux/module.zig");
/// Darwin: CoreFoundation, the Objective-C runtime, `statfs`, and the `~/Library/Application Support` layout.
pub const macos = @import("macos/module.zig");
/// Windows: drive and UNC paths, `%APPDATA%`, and no POSIX mode.
pub const windows = @import("windows/module.zig");

/// The platform this build targets, chosen at compile time.
///
/// Everything the library asks of an operating system goes through here, so no
/// other file branches on which one it is running on — only the address grammar,
/// which takes the platform as a parameter so every host tests every spelling.
/// All three are always importable: what does not touch the OS is tested on every
/// host, and the rest is analysed only where it is selected. Which one was chosen
/// is `Platform.is_darwin` / `Platform.is_windows`, each platform declaring its own.
pub const Platform = if (builtin.os.tag == .windows)
    windows.Platform
else if (builtin.os.tag.isDarwin())
    macos.Platform
else
    linux.Platform;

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

/// Whether a platform's declaration can stand in for the reference platform's.
///
/// - `Reference`: The declaration's type on the reference platform.
/// - `Other`: The same declaration's type on another platform.
/// - Returns: True for the same type, or for a function differing only in an empty
///   error set (`error{}`), which is how a platform says it cannot fail.
fn standsIn(comptime Reference: type, comptime Other: type) bool {
    if (Reference == Other) {
        return true;
    }
    if (@typeInfo(Reference) != .@"fn" or @typeInfo(Other) != .@"fn") {
        return false;
    }
    const reference = @typeInfo(Reference).@"fn";
    const other = @typeInfo(Other).@"fn";
    const Expected = reference.return_type orelse return false;
    const Actual = other.return_type orelse return false;
    if (@typeInfo(Expected) != .error_union or @typeInfo(Actual) != .error_union) {
        return false;
    }
    const actual = @typeInfo(Actual).error_union;
    if (actual.error_set != error{} or actual.payload != @typeInfo(Expected).error_union.payload) {
        return false;
    }
    // With the return type settled, the rest has to match exactly.
    return std.meta.eql(reference.attrs, other.attrs) and
        std.mem.eql(?type, reference.param_types, other.param_types);
}

test "a platform's function stands in only by its own type or an empty error set" {
    const Reference = fn (u8) StorageError!?u64;
    try std.testing.expect(comptime standsIn(Reference, Reference));
    try std.testing.expect(comptime standsIn(Reference, fn (u8) error{}!?u64));
    try std.testing.expect(comptime !standsIn(Reference, fn (u8) ?u64));
    try std.testing.expect(comptime !standsIn(Reference, fn (u8) error{Other}!?u64));
    try std.testing.expect(comptime !standsIn(Reference, fn (u8) error{}!u64));
    try std.testing.expect(comptime !standsIn(Reference, fn (u16) error{}!?u64));
    try std.testing.expect(comptime !standsIn(Reference, fn () error{}!?u64));
}

test "every platform declares one interface" {
    // Compared by type, not just by name, so a signature drifting on one platform
    // fails here on every host rather than at a cross-compile. A platform that
    // cannot fail may say so with `error{}`, which callers handle unchanged.
    const reference = comptime std.meta.declarations(macos.Platform);
    inline for (.{ linux.Platform, windows.Platform }) |Other| {
        try std.testing.expectEqual(reference.len, comptime std.meta.declarations(Other).len);
        inline for (reference) |name| {
            try std.testing.expect(@hasDecl(Other, name));
            try std.testing.expect(comptime standsIn(@TypeOf(@field(macos.Platform, name)), @TypeOf(@field(Other, name))));
        }
    }
}
