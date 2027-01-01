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

    /// Remote resource over HTTP — `http://example.com/report.bin`.
    http,

    /// Remote resource over HTTPS — `https://example.com/report.bin`.
    ///
    /// A separate case rather than a flag on `http`, because the tag is what
    /// `NodeUrl` writes back into the canonical address: folding the two would
    /// spell every `https://` address as `http://`. Both route to the same
    /// backend, which reads the transport from the address itself.
    https,

    /// Parses a scheme string, or reports that no backend owns it.
    ///
    /// This is how an address picks its backend, so a text naming a scheme this
    /// library does not route — `s3`, or a typo — is answered with null rather than
    /// an error, leaving the caller to decide what an unroutable address means.
    /// Comparison is case-insensitive per RFC 3986, so `FILE://` routes like
    /// `file://`, and empty text names nothing.
    ///
    /// - `text`: The scheme text to parse.
    /// - Returns: The parsed value, or null when the text names none.
    pub fn parse(text: []const u8) ?Scheme {
        inline for (@typeInfo(Scheme).@"enum".field_names) |name| {
            if (std.ascii.eqlIgnoreCase(text, name)) {
                return @field(Scheme, name);
            }
        }
        return null;
    }

    /// Renders this scheme as it appears in a URL.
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
    try std.testing.expectEqual(mod.Scheme.http, mod.Scheme.parse("http").?);
    try std.testing.expectEqual(mod.Scheme.https, mod.Scheme.parse("https").?);
}

test "scheme keeps http and https distinct" {
    const mod = @import("module.zig");

    // Folding the two would spell an `https://` address as `http://`, because
    // the tag is what the canonical address is rebuilt from.
    try std.testing.expect(mod.Scheme.parse("https").? != mod.Scheme.http);
    try std.testing.expectEqualStrings("https", mod.Scheme.https.toString());
    try std.testing.expectEqualStrings("http", mod.Scheme.http.toString());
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
