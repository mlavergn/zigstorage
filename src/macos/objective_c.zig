const std = @import("std");
const builtin = @import("builtin");

/// The few Objective-C runtime calls the library makes, found at run time.
///
/// Nothing links libobjc or Foundation: CoreFoundation, which the library
/// links, already loads the runtime, so its functions are looked up in the
/// process (`dlsym`), and Foundation, whose classes an app on UIKit or AppKit
/// has loaded already, is opened only when a class is missing. A process where
/// none of this resolves gets null, never a crash.
pub const ObjectiveC = struct {
    const Self = @This();

    /// Foundation, opened when a class it defines is not yet loaded.
    pub const foundation_path = "/System/Library/Frameworks/Foundation.framework/Foundation";

    /// `objc_getClass`.
    get_class: *const fn ([*:0]const u8) callconv(.c) ?*anyopaque,
    /// `sel_registerName`.
    register_selector: *const fn ([*:0]const u8) callconv(.c) ?*anyopaque,
    /// `objc_msgSend`, cast to each call's own signature.
    message: *const anyopaque,
    /// `objc_autoreleasePoolPush`.
    pool_push: *const fn () callconv(.c) ?*anyopaque,
    /// `objc_autoreleasePoolPop`.
    pool_pop: *const fn (?*anyopaque) callconv(.c) void,

    /// Finds the runtime's functions in the process.
    ///
    /// - Returns: The runtime, or null when it is not loaded.
    pub fn init() ?Self {
        return Self{
            .get_class = @ptrCast(@alignCast(Self.symbol("objc_getClass") orelse return null)),
            .register_selector = @ptrCast(@alignCast(Self.symbol("sel_registerName") orelse return null)),
            .message = Self.symbol("objc_msgSend") orelse return null,
            .pool_push = @ptrCast(@alignCast(Self.symbol("objc_autoreleasePoolPush") orelse return null)),
            .pool_pop = @ptrCast(@alignCast(Self.symbol("objc_autoreleasePoolPop") orelse return null)),
        };
    }

    /// Returns a Foundation class, opening Foundation when it is not yet loaded.
    ///
    /// - `self`: The runtime.
    /// - `name`: The class's name.
    /// - Returns: The class, or null when it does not exist.
    pub fn foundationClass(self: *const Self, name: [*:0]const u8) ?*anyopaque {
        if (self.get_class(name)) |class| {
            return class;
        }
        _ = std.c.dlopen(foundation_path, .{ .LAZY = true, .GLOBAL = true }) orelse return null;
        return self.get_class(name);
    }

    /// Sends a message with no argument.
    ///
    /// - `self`: The runtime.
    /// - `receiver`: The object or class.
    /// - `selector`: The message's name.
    /// - Returns: What it answers, or null.
    pub fn send(self: *const Self, receiver: *anyopaque, selector: [*:0]const u8) ?*anyopaque {
        const function: *const fn (*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque = @ptrCast(@alignCast(self.message));
        return function(receiver, self.register_selector(selector));
    }

    /// Sends a message with one object argument.
    ///
    /// - `self`: The runtime.
    /// - `receiver`: The object or class.
    /// - `selector`: The message's name, ending in `:`.
    /// - `argument`: The argument.
    /// - Returns: What it answers, or null.
    pub fn sendWith(self: *const Self, receiver: *anyopaque, selector: [*:0]const u8, argument: *anyopaque) ?*anyopaque {
        const function: *const fn (*anyopaque, ?*anyopaque, *anyopaque) callconv(.c) ?*anyopaque = @ptrCast(@alignCast(self.message));
        return function(receiver, self.register_selector(selector), argument);
    }

    /// Opens an autorelease pool, for the objects a call hands back autoreleased.
    ///
    /// - `self`: The runtime.
    /// - Returns: The pool, which `popPool` drains.
    pub fn pushPool(self: *const Self) ?*anyopaque {
        return self.pool_push();
    }

    /// Drains a pool `pushPool` opened.
    ///
    /// - `self`: The runtime.
    /// - `pool`: The pool.
    pub fn popPool(self: *const Self, pool: ?*anyopaque) void {
        self.pool_pop(pool);
    }

    /// Looks a symbol up among everything the process has loaded.
    ///
    /// - `name`: The symbol.
    /// - Returns: Its address, or null.
    fn symbol(name: [*:0]const u8) ?*const anyopaque {
        // `RTLD_DEFAULT` on Darwin.
        const everything: *anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
        return std.c.dlsym(everything, name);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "objective c runtime resolves in a process that links CoreFoundation" {
    if (comptime !builtin.os.tag.isDarwin()) {
        return error.SkipZigTest;
    }
    const runtime = ObjectiveC.init() orelse return error.TestUnexpectedResult;
    const pool = runtime.pushPool();
    defer runtime.popPool(pool);
    try std.testing.expect(runtime.foundationClass("NSFileManager") != null);
    try std.testing.expect(runtime.foundationClass("ZigstorageNoSuchClass") == null);
}
