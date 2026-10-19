/// The slice of CoreFoundation the library needs.
///
/// `std` ships no CoreFoundation bindings, so these are hand-declared. Nothing
/// cross-checks them against the real framework headers — a wrong signature is a
/// runtime crash, not a compile error — so the set is kept as small as possible
/// and every `Create`/`Copy` result is released exactly once, per the Create Rule.
///
/// One set for every caller, all of them in this folder: `Platform` is the only
/// code that reaches a framework call, so a binding still sits beside the calls
/// that depend on its signature.
pub const CoreFoundation = struct {
    const Self = @This();

    /// `kCFStringEncodingUTF8`.
    pub const utf8: u32 = 0x0800_0100;

    pub extern "c" fn CFRelease(cf: *anyopaque) void;
    pub extern "c" fn CFStringCreateWithBytes(alloc: ?*anyopaque, bytes: [*]const u8, num_bytes: c_long, encoding: u32, is_external_representation: bool) ?*anyopaque;
    pub extern "c" fn CFStringGetCString(string: *anyopaque, buffer: [*]u8, buffer_size: c_long, encoding: u32) bool;
    pub extern "c" fn CFURLCreateFromFileSystemRepresentation(alloc: ?*anyopaque, buffer: [*]const u8, buf_len: c_long, is_directory: bool) ?*anyopaque;
    pub extern "c" fn CFURLGetFileSystemRepresentation(url: *anyopaque, resolve_against_base: bool, buffer: [*]u8, max_buf_len: c_long) bool;
    pub extern "c" fn CFBundleCreate(alloc: ?*anyopaque, bundle_url: *anyopaque) ?*anyopaque;
    pub extern "c" fn CFBundleGetMainBundle() ?*anyopaque;
    pub extern "c" fn CFBundleGetIdentifier(bundle: *anyopaque) ?*anyopaque;
    pub extern "c" fn CFBundleGetBundleWithIdentifier(bundle_id: *anyopaque) ?*anyopaque;
    pub extern "c" fn CFBundleCopyResourceURL(bundle: *anyopaque, resource_name: *anyopaque, resource_type: ?*anyopaque, sub_dir_name: ?*anyopaque) ?*anyopaque;
};
