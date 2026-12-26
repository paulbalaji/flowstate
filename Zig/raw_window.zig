//! Cut a small area out of a prepared RAW, to draw it exactly and quickly.
const std = @import("std");
const raw = @import("raw_develop.zig");
const allocator = std.heap.page_allocator; // sg_raw_release frees it

pub export fn sg_raw_window(source: ?*const raw.Prepared, x: usize, y: usize, w: usize, h: usize, out: ?*?*raw.Prepared) c_int {
    const src = source orelse return 1;
    if (out == null) return 1;
    if (w == 0 or h == 0 or w > src.width or h > src.height or x > src.width - w or y > src.height - h) return 2;
    // The picture of a reversed frame is turned after it is drawn.
    const left = if (src.reverse) src.width - x - w else x;
    const top = if (src.reverse) src.height - y - h else y;
    const dst = allocator.create(raw.Prepared) catch return 5;
    dst.* = src.*;
    dst.width = w;
    dst.height = h;
    // Draw each pixel without the table that speeds up whole previews.
    dst.reduced = false;
    dst.cube = null;
    dst.raw = &.{};
    dst.colour.storage = allocator.alloc([3]u16, w * h) catch {
        allocator.destroy(dst);
        return 5;
    };
    if (src.model == .iphone) dst.model.iphone = src.model.iphone.reduced() catch {
        allocator.free(dst.colour.storage);
        allocator.destroy(dst);
        return 5;
    };
    for (0..h) |row| @memcpy(dst.colour.storage[row * w ..][0..w], src.colour.storage[(top + row) * src.width + left ..][0..w]);
    out.?.* = dst;
    return 0;
}

test "a window keeps its own pixels, also in a reversed frame, and refuses to leave the photo" {
    var pixels: [12][3]u16 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @splat(@intCast(i));
    var src = raw.Prepared{ .model = .gr3, .width = 4, .height = 3, .neutral = @splat(1), .baseline = 0, .colour = .{ .storage = &pixels } };
    for ([_]bool{ false, true }, [_][2]u16{ .{ 6, 10 }, .{ 0, 4 } }) |reverse, expected| {
        src.reverse = reverse;
        var out: ?*raw.Prepared = null;
        defer raw.sg_raw_release(out);
        try std.testing.expectEqual(0, sg_raw_window(&src, 2, 1, 2, 2, &out));
        const got = out.?.colour.storage;
        try std.testing.expectEqual(expected, [2]u16{ got[0][0], got[2][0] });
        for ([_][4]usize{ .{ 3, 1, 2, 2 }, .{ 2, 2, 2, 2 }, .{ 0, 0, 0, 1 }, .{ 0, 0, 5, 1 }, .{ std.math.maxInt(usize), 0, 1, 1 } }) |r|
            try std.testing.expectEqual(2, sg_raw_window(&src, r[0], r[1], r[2], r[3], &out));
    }
}
