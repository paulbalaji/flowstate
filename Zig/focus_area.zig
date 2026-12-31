const std = @import("std");
const tiff = @import("dng_warp.zig");
const Ifd = tiff.Ifd;

// Canon AFInfo2 (ExifTool, Canon tag tables). EOS coordinates start
// at the image centre with positive Y upwards. The first mask records focus.
// The next records the photographer's selection.
fn centre(info: []align(1) const u16) ?[2]f64 {
    if (info.len < 8 or info[0] != info.len * 2 or info[1] == 0) return null;
    const n: usize = info[2];
    const valid = info[3];
    const w = info[6];
    const h = info[7];
    if (valid == 0 or valid > n or w == 0 or h == 0 or info[4] != w or info[5] != h) return null;
    const words = (n + 15) / 16;
    if (info.len != 8 + 4 * n + 3 * words + 1) return null;
    var point: ?usize = null;
    for (info[8 + 4 * n ..][0..words], 0..) |bits, i| {
        if (bits == 0) continue;
        if (point != null or @popCount(bits) != 1) return null;
        point = i * 16 + @ctz(bits);
    }
    const id = point orelse return null;
    if (id >= valid) return null;
    const areas = info[8 + id ..];
    if (areas[0] == 0 or areas[0] > w or areas[n] == 0 or areas[n] > h) return null;
    const x = 0.5 + offset(areas[2 * n], w);
    const y = 0.5 - offset(areas[3 * n], h);
    return if (x > 0 and x < 1 and y > 0 and y < 1) .{ x, y } else null;
}

fn offset(value: u16, length: u16) f64 {
    return @as(f64, @floatFromInt(@as(i16, @bitCast(value)))) / @as(f64, @floatFromInt(length));
}

fn notes(header: []const u8) !struct { Ifd, Ifd } {
    if (header.len >= 12 and std.mem.eql(u8, header[8..12], "CR\x02\x00")) {
        const root = try Ifd.root(header);
        return .{ root, try @import("cr2_ifd.zig").canonNotes(try root.exif()) };
    }
    return @import("r6_container.zig").focusNotes(header);
}

export fn sg_focus_area(bytes: [*]const u8, len: usize, width: usize, height: usize, x: *f64, y: *f64) bool {
    const root, const maker = notes(bytes[0..len]) catch return false;
    if (root.order != .little or maker.order != .little or
        !std.mem.startsWith(u8, root.cameraName() catch return false, "Canon EOS ") or
        tiff.short(root.read(274, 3, 1) catch return false, .little) != 1) return false;
    const settings = maker.values(1, 3) catch return false;
    if (settings.len < 16 or tiff.short(settings[14..], .little) > 2) return false;
    const info = std.mem.bytesAsSlice(u16, maker.values(0x26, 3) catch return false);
    if (info.len < 8 or info[6] != width or info[7] != height) return false;
    const point = centre(info) orelse return false;
    x.* = point[0];
    y.* = point[1];
    return true;
}

test "Canon AFInfo2 uses the one point in focus, including bits beyond the first word" {
    var info: [8 + 4 * 17 + 3 * 2 + 1]u16 = @splat(0);
    info[0..8].* = .{ @sizeOf(@TypeOf(info)), 9, 17, 17, 6000, 4000, 6000, 4000 };
    info[8 + 16] = 100;
    info[8 + 17 + 16] = 100;
    info[8 + 34 + 16] = @bitCast(@as(i16, -1500));
    info[8 + 51 + 16] = 500;
    const mask = 8 + 4 * 17;
    info[mask + 2] = 1; // selected point is not necessarily in focus
    try std.testing.expect(centre(&info) == null);
    info[mask + 1] = 1;
    try std.testing.expectEqual(@as(?[2]f64, .{ 0.25, 0.375 }), centre(&info));
    info[mask] = 1;
    try std.testing.expect(centre(&info) == null);
    info[mask] = 0;
    info[3] = 16;
    try std.testing.expect(centre(&info) == null);
    info[3] = 17;
    info[8 + 51 + 16] = 2001;
    try std.testing.expect(centre(&info) == null);
    for (0..info.len) |n| try std.testing.expect(centre(info[0..n]) == null);
}
