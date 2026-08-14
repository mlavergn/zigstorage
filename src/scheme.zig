const std = @import("std");

/// The URL schemes the storage layer routes on — one per backend, and the single
/// source of truth for scheme strings.
///
/// A `Node` reads its scheme from its URL and builds the backend that owns it.
/// Adding a backend adds a case here, which is also what keeps the `Backend`
/// union exhaustive at compile time.
pub const Scheme = enum {
    /// Local filesystem — `file:///path`.
    file,

    /// In-memory store — `memory:///path`.
    memory,

    /// Local application container — `container:///<path>`.
    container,

    /// Read-only bundled resource — `bundle:///Reference.json`.
    bundle,

    /// Parse a scheme string, or null when no backend owns it. Scheme comparison
    /// is case-insensitive per RFC 3986, so `FILE://` routes like `file://`.
    ///
    /// - `text`: The scheme text to parse.
    /// - Returns: The parsed value, or null when the text names none.
    pub fn parse(text: []const u8) ?Scheme {
        inline for (@typeInfo(Scheme).@"enum".fields) |field| {
            if (std.ascii.eqlIgnoreCase(text, field.name)) return @enumFromInt(field.value);
        }
        return null;
    }

    /// Render this scheme as it appears in a URL.
    ///
    /// The single source of the scheme strings, so a canonical address and the
    /// parser that reads it back can never fall out of step.
    /// - Returns: The canonical lowercase scheme string.
    pub fn toString(self: Scheme) []const u8 {
        return @tagName(self);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "scheme parses every routable scheme" {
    const mod = @import("module.zig");
    try std.testing.expectEqual(mod.Scheme.file, mod.Scheme.parse("file").?);
    try std.testing.expectEqual(mod.Scheme.memory, mod.Scheme.parse("memory").?);
    try std.testing.expectEqual(mod.Scheme.container, mod.Scheme.parse("container").?);
    try std.testing.expectEqual(mod.Scheme.bundle, mod.Scheme.parse("bundle").?);
}

test "scheme parsing is case insensitive" {
    const mod = @import("module.zig");
    try std.testing.expectEqual(mod.Scheme.file, mod.Scheme.parse("FILE").?);
    try std.testing.expectEqual(mod.Scheme.memory, mod.Scheme.parse("Memory").?);
}

test "scheme rejects unknown schemes" {
    const mod = @import("module.zig");
    try std.testing.expectEqual(@as(?mod.Scheme, null), mod.Scheme.parse("s3"));
    try std.testing.expectEqual(@as(?mod.Scheme, null), mod.Scheme.parse(""));
}

test "scheme round-trips through its string" {
    const mod = @import("module.zig");
    for (std.enums.values(mod.Scheme)) |scheme| {
        try std.testing.expectEqual(scheme, mod.Scheme.parse(scheme.toString()).?);
    }
}
