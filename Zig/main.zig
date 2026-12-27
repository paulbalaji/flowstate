extern fn sg_macos_run() void;

// Let the native host own the main run loop. The app and its checks share the same compiled engine.
export fn main() c_int {
    sg_macos_run();
    return 0;
}
