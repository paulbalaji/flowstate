// Stands in for preview.m where there is no macOS SDK. Drawing with Metal
// reports that it is unavailable and tests that need it skip.
export fn sg_metal_available() bool {
    return false;
}
export fn sg_metal_prepare(_: usize, _: usize, _: ?*anyopaque, _: usize, _: ?*anyopaque, _: *anyopaque, _: *anyopaque, _: *anyopaque, _: ?*anyopaque) ?*anyopaque {
    return null;
}
export fn sg_metal_render(_: *anyopaque, _: *const anyopaque, _: *const anyopaque, _: usize, _: *f64, _: ?*anyopaque) bool {
    return false;
}
export fn sg_metal_release(_: *anyopaque) void {}
export fn sg_brush_buffer(_: u32, _: u32, _: ?*const anyopaque, _: *anyopaque, _: *anyopaque, _: *anyopaque) ?*anyopaque {
    return null;
}
export fn sg_brush_free(_: *anyopaque) void {}
export fn sg_brush_encode(_: *anyopaque, _: *const anyopaque, _: usize, _: u32, _: bool) bool {
    return false;
}
export fn sg_brush_submit(_: *anyopaque) bool {
    return false;
}
export fn sg_metal_lend(_: *anyopaque, _: *const anyopaque) void {}
export fn sg_metal_pair(_: *anyopaque, _: *const anyopaque) void {}
export fn sg_limit_render(_: *anyopaque, _: *?*anyopaque, _: *const anyopaque, _: u32, _: *const anyopaque, _: usize, _: u32, _: u32) bool {
    return false;
}
