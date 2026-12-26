//! Input to the offline ISO 100 R6 Mark III detail calibration.
const std = @import("std");
const container = @import("r6_container.zig");
const identity = @import("r6_identity.zig");
const crx = @import("r6_crx.zig");

pub export fn sg_r6_samples(bytes: [*]const u8, len: usize, output: [*]u16, count: usize, wide: *bool) bool {
    const file = container.parse(bytes[0..len]) catch return false;
    const size = file.layout;
    if (count != @as(usize, size.width) * size.height) return false;
    const full = size.width == container.Layout.full.width;
    // Only the full frame has calibrated lens geometry. For the crop,
    // validate the recording layout without applying a full-frame map.
    const planes, const is_wide = if (full) blk: {
        const frame = @import("r6_cr3.zig").fromContainer(file) catch return false;
        if (frame.cal.rotation != .none) return false;
        break :blk .{ frame.planes, frame.geometry.wide };
    } else blk: {
        const camera = identity.read(file) catch return false;
        if (camera.rotation != .none) return false;
        break :blk .{ crx.parse(file.raw, file.compressed) catch return false, camera.prime == 20 };
    };
    const allocator = std.heap.page_allocator;
    const samples = if (full)
        crx.decode(allocator, planes) catch return false
    else
        crx.decodeSensor(allocator, planes, container.Layout.crop.sensor_width, container.Layout.crop.sensor_height) catch return false;
    defer allocator.free(samples);
    for (0..size.height) |y| {
        const start = (y + size.top) * size.sensor_width + size.left;
        @memcpy(output[y * size.width ..][0..size.width], samples[start..][0..size.width]);
    }
    wide.* = is_wide;
    return true;
}

test "reject unrelated bytes or wrong size before writing samples" {
    var sample: u16 = 37;
    var wide = true;
    try std.testing.expect(!sg_r6_samples("cr3", 3, @ptrCast(&sample), 1, &wide));
    try std.testing.expect(!sg_r6_samples("cr3", 3, @ptrCast(&sample), 6960 * 4640, &wide));
    try std.testing.expectEqual(@as(u16, 37), sample);
    try std.testing.expect(wide);
}
