const std = @import("std");

/// The storage library this demo exercises.
pub const zigstorage = @import("zigstorage");

pub const Handler = @import("handler.zig").Handler;
pub const Reply = @import("handler.zig").Reply;
pub const Page = @import("page.zig").Page;
pub const Server = @import("server.zig").Server;

/// Address the demo's byte assets are stored beneath.
///
/// `memory://` so the demo owns nothing on disk and starts empty every run —
/// a browser refresh cannot leave a file behind on the machine running it.
pub const asset_prefix: []const u8 = "memory://localhost/demo";

/// Address of the one document the JSON store demo reads and writes.
///
/// A single document with several top-level keys, which is the arrangement the
/// format layer exists for: each key belongs to a different store, and writing
/// one leaves its siblings untouched.
pub const store_url: []const u8 = "memory://localhost/demo-store.json";

// -----------------------------------------------------------------------------
// Unit Tests

test {
    std.testing.refAllDecls(@This());
}
