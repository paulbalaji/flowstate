const std = @import("std");

extern fn sg_macos_run() void;

// Let the native host own the main run loop. The app and its checks share the same compiled engine.
export fn main(count: c_int, arguments: [*]const [*:0]const u8) c_int {
    // The app had its checks inside until 0.5.2. A script from then must not open the user's catalogue.
    for (arguments[1..@intCast(count)]) |argument| {
        if (std.mem.startsWith(u8, std.mem.span(argument), "--check-")) {
            std.debug.print("The checks are in AppChecks. See docs/zig.md.\n", .{});
            return 2;
        }
    }
    sg_macos_run();
    return 0;
}
