const std = @import("std");

/// The single page the demo serves, embedded rather than read from disk.
///
/// Embedded so the executable is the whole demo: `make demo` builds one binary
/// that serves a working page with no working directory, no asset path, and
/// nothing to install. The page talks to the same JSON API a non-browser client
/// would, so what it exercises is the API rather than a private back channel.
pub const Page = struct {
    const Self = @This();

    /// The page's markup, script, and styling, as one document.
    pub const html: []const u8 = @embedFile("index.html");

    /// Reports the content type the page is served with.
    ///
    /// Named here rather than spelled at the response site so the page and its
    /// type cannot drift apart, and stated with a charset because a browser that
    /// guesses one will occasionally guess wrong.
    ///
    /// - Returns: The `Content-Type` header value for `html`.
    pub fn contentType() []const u8 {
        return "text/html; charset=utf-8";
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "page is embedded and not empty" {
    try std.testing.expect(Page.html.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, Page.html, "<!doctype html>") != null);
}
