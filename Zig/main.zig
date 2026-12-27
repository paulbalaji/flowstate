const std = @import("std");

extern fn sg_macos_run() void;
extern fn sg_macos_check(controls: bool) c_int;

// macOS supplies the process arguments. Let the native host own the main
// run loop; the app and CLI share the same compiled engine.
export fn main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    if (argc == 2) {
        const argument = std.mem.span(argv[1]);
        if (std.mem.eql(u8, argument, "--check-workspace")) return sg_macos_check(false);
        // Apart from the others, since it takes as long as all of them.
        if (std.mem.eql(u8, argument, "--check-controls")) return sg_macos_check(true);
    }
    sg_macos_run();
    return 0;
}
