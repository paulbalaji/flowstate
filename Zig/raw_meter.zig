//! Draw only the area under the eyedropper from the reduced preview.
const std = @import("std");
const raw = @import("raw_develop.zig");
const geometry = @import("geometry.zig");
const Settings = @import("develop.zig").Settings;
const Linear = @import("sdr_profile.zig").Linear;
const allocator = @import("pages.zig").heap; // sg_raw_release frees it

pub export fn sg_raw_meter_area(source: ?*const raw.Prepared, settings: ?*const Settings, sides: ?*const [4]f64, out: ?*?*raw.Prepared, size: ?*[2]usize) c_int {
    const src = source orelse return 1;
    if (settings == null or sides == null or out == null or size == null) return 1;
    // Previews own averaged samples. Originals store them in sensor order.
    if (!src.reduced or src.colour.averages.len != src.width * src.height) return 2;
    var shown = settings.?.*;
    shown.edge = 0;
    const plan = geometry.Plan.init(src.width, src.height, shown) catch return 2;
    const left, const top, const right, const bottom = sides.?.*;
    if (!(0 <= left and left < right and right <= 1 and 0 <= top and top < bottom and bottom <= 1)) return 2;

    var low: geometry.Point = @splat(std.math.inf(f64));
    var high: geometry.Point = @splat(-std.math.inf(f64));
    for ([_]f64{ left, right }) |x| {
        for ([_]f64{ top, bottom }) |y| {
            const place = plan.sourcePoint(x * plan.size[0], y * plan.size[1], true) orelse return 3;
            low = @min(low, place);
            high = @max(high, place);
        }
    }
    const whole = geometry.Point{ @floatFromInt(src.width), @floatFromInt(src.height) };
    low = @max(@as(geometry.Point, @splat(0)), @round(low));
    high = @min(whole, @max(@round(high), low + @as(geometry.Point, @splat(1))));
    if (@reduce(.Or, low >= high)) return 3;
    const x: usize = @intFromFloat(low[0]);
    const y: usize = @intFromFloat(low[1]);
    const w = @as(usize, @intFromFloat(high[0])) - x;
    const h = @as(usize, @intFromFloat(high[1])) - y;
    // Where it starts in the stored pixels. The picture of a reversed frame
    // is turned after it is drawn.
    const from = if (src.rotation == .half) [2]usize{ src.width - x - w, src.height - y - h } else [2]usize{ x, y };

    const pixels = allocator.alloc(Linear, w * h) catch return 5;
    const dst = allocator.create(raw.Prepared) catch {
        allocator.free(pixels);
        return 5;
    };
    dst.* = src.*;
    // It owns all it holds. A repaired photo borrows from the one before its
    // repairs, which can be gone first.
    dst.source = null;
    dst.stages = null;
    dst.colour.buffer = null;
    dst.width = w;
    dst.height = h;
    // The area must use the response of the entire picture.
    dst.spread = null;
    dst.noise_curve = src.copyNoiseCurve() catch {
        allocator.free(pixels);
        allocator.destroy(dst);
        return 5;
    };
    dst.cache = null;
    dst.cube = null;
    dst.colour.averages = pixels;
    if (src.model == .iphone) dst.model.iphone = src.model.iphone.reduced() catch {
        if (dst.noise_curve) |curve| allocator.destroy(curve);
        allocator.free(pixels);
        allocator.destroy(dst);
        return 5;
    };
    dst.colour.area = src.colour.area.part(allocator, .{ src.width, src.height }, from, .{ w, h }) catch {
        dst.colour.area = &@import("rebuilt_area.zig").none;
        raw.sg_raw_release(dst);
        return 5;
    };
    if (dst.model == .iphone) {
        const p = &dst.model.iphone.placement;
        p.width = src.width;
        p.height = src.height;
        p.left, p.top = from;
    }
    for (0..h) |row| @memcpy(pixels[row * w ..][0..w], src.colour.averages[(from[1] + row) * src.width + from[0] ..][0..w]);
    // One table serves every step of a search. A new one is blank, so skip
    // the first render's clearing of 34 MB.
    dst.cube = @import("raw_preview.zig").Cube.create() catch null;
    if (dst.cube) |cube| {
        @memset(&cube.words, 0);
        cube.generation = 1;
    }
    size.?.* = .{ w, h };
    out.?.* = dst;
    return 0;
}

test "the picked area follows crop, turns and reversed frames, and must lie in the photo" {
    var pixels: [8 * 4]Linear = undefined;
    for (&pixels, 0..) |*p, i| p.* = @splat(@floatFromInt(i));
    var src = raw.Prepared{ .model = .gr3, .width = 8, .height = 4, .neutral = @splat(1), .baseline = 0, .reduced = true, .colour = .{ .averages = &pixels } };
    var curve = @import("raw_preview.zig").Curve{};
    src.noise_curve = &curve;
    var auto: ?*raw.Prepared = null;
    try std.testing.expectEqual(0, raw.sg_raw_reduce(&src, 4, 2, &auto));
    defer raw.sg_raw_release(auto);
    try std.testing.expect(auto.?.noise_curve != null and auto.?.noise_curve != src.noise_curve);
    const cases = [_]struct { s: Settings, sides: [4]f64, reverse: bool = false, w: usize = 2, h: usize = 2, first: f32 }{
        .{ .s = .{}, .sides = .{ 0.25, 0.5, 0.5, 1 }, .first = 18 },
        // The right half, turned clockwise: its top left is the bottom left.
        .{ .s = .{ .crop = .{ 0.5, 0, 1, 1 }, .turns = 1 }, .sides = .{ 0, 0, 0.5, 0.25 }, .w = 1, .first = 20 },
        // Rotation and zoom out trim the empty corner. The visible top left samples (1, 1).
        .{ .s = .{ .rotation = 10, .scale = 50 }, .sides = .{ 0, 0, 0.1, 0.1 }, .w = 1, .h = 1, .first = 9 },
        // Stored upside down, so the top left is the last pixel.
        .{ .s = .{}, .sides = .{ 0, 0, 0.25, 0.5 }, .reverse = true, .first = 22 },
    };
    var size: [2]usize = undefined;
    for (cases) |c| {
        src.rotation = if (c.reverse) .half else .none;
        var out: ?*raw.Prepared = null;
        try std.testing.expectEqual(0, sg_raw_meter_area(&src, &c.s, &c.sides, &out, &size));
        defer raw.sg_raw_release(out);
        try std.testing.expectEqual([2]usize{ c.w, c.h }, size);
        try std.testing.expect(out.?.noise_curve != null and out.?.noise_curve != src.noise_curve);
        try std.testing.expectEqual(c.first, out.?.colour.averages[0][0]);
    }
    var out: ?*raw.Prepared = null;
    for ([_][4]f64{ .{ 0.5, 0, 0.5, 1 }, .{ -0.1, 0, 0.5, 1 }, .{ 0, 0, std.math.nan(f64), 1 } }) |sides|
        try std.testing.expectEqual(2, sg_raw_meter_area(&src, &.{}, &sides, &out, &size));
    try std.testing.expect(out == null);
}
