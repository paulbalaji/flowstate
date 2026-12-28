const std = @import("std");

/// The colour of a flag that lies on the photo itself.
pub const Ink = enum(u8) { none, light, dark, red };
const Look = extern struct { ink: Ink = .none, outlined: bool = false };
const Area = extern struct { x: f64, y: f64, width: f64, height: f64 };
/// Relative luminances.
const Inks = extern struct { light: f64, dark: f64, red: f64 };

/// How much better the other of light and dark has to be before a flag changes. An edit back and forth then changes it
/// once at most, and both are still above three to one at that point.
const lead = 1.5;
/// Red comes at this contrast and goes below three to one.
const red_enough = 3.3;
/// Where the flag has less contrast than this, that part of its shape gets lost.
const lost = 3;

fn linear(encoded: f64) f64 {
    return if (encoded <= 0.04045) encoded / 12.92 else std.math.pow(f64, (encoded + 0.055) / 1.055, 2.4);
}

fn contrast(a: f64, b: f64) f64 {
    return (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
}

/// `pixels` is a small copy of the photo, RGBA. `flag` is where the flag lies on it, in fractions of its size. Outside the photo and
/// behind a dimmed one is the grey `surface`. `last` is how the same flag looked until now.
export fn sg_flag_look_on(pixels: ?[*]const u8, width: usize, height: usize, flag: Area, opacity: f64, surface: f64, inks: Inks, rejected: bool, last: Look) Look {
    const side = 8;
    var light: [side * side]f64 = undefined;
    var sum: f64 = 0;
    for (&light, 0..) |*sample, i| {
        const x = flag.x + flag.width * (@as(f64, @floatFromInt(i % side)) + 0.5) / side;
        const y = flag.y + flag.height * (@as(f64, @floatFromInt(i / side)) + 0.5) / side;
        var colour = [3]f64{ surface, surface, surface };
        if (pixels != null and width > 0 and height > 0 and x >= 0 and x < 1 and y >= 0 and y < 1) {
            const column: usize = @intFromFloat(x * @as(f64, @floatFromInt(width)));
            const row: usize = @intFromFloat(y * @as(f64, @floatFromInt(height)));
            const at = (@min(row, height - 1) * width + @min(column, width - 1)) * 4;
            for (&colour, pixels.?[at..][0..3]) |*part, byte| part.* += (@as(f64, @floatFromInt(byte)) / 255 - surface) * opacity;
        }
        sample.* = 0.2126 * linear(colour[0]) + 0.7152 * linear(colour[1]) + 0.0722 * linear(colour[2]);
        sum += sample.*;
    }
    const mean = sum / light.len;
    const bright = contrast(inks.light, mean);
    const dark = contrast(inks.dark, mean);
    const ink: Ink = if (rejected and contrast(inks.red, mean) >= @as(f64, if (last.ink == .red) 3 else red_enough))
        .red
    else switch (last.ink) {
        .light => if (dark > bright * lead) .dark else .light,
        .dark => if (bright > dark * lead) .light else .dark,
        else => if (bright >= dark) .light else .dark,
    };
    const own = switch (ink) {
        .dark => inks.dark,
        .red => inks.red,
        else => inks.light,
    };
    var missing: usize = 0;
    for (light) |sample| missing += @intFromBool(contrast(own, sample) < lost - 1e-6);
    // A sixteenth is enough. Among leaves the rest is hard to make out too. It goes again below half of that.
    return .{ .ink = ink, .outlined = missing * @as(usize, if (last.outlined and last.ink == ink) 32 else 16) >= light.len };
}

const test_inks = Inks{ .light = 0.913, .dark = 0.0052, .red = 0.271 };
const test_flag = Area{ .x = 0, .y = 0, .width = 1, .height = 1 };

fn onGrey(level: u8, opacity: f64, rejected: bool, last: Look) Look {
    return sg_flag_look_on(&[4]u8{ level, level, level, 255 }, 1, 1, test_flag, opacity, 10.0 / 255.0, test_inks, rejected, last);
}

test "a flag has three to one on every grey, whatever it was before" {
    for (0..256) |i| {
        const level: u8 = @intCast(i);
        for ([_]f64{ 1, 0.4 }) |opacity| for ([_]bool{ false, true }) |rejected| for ([_]Ink{ .none, .light, .dark, .red }) |before| {
            const look = onGrey(level, opacity, rejected, .{ .ink = before });
            const ground = 10.0 / 255.0;
            const shown = linear(ground + (@as(f64, @floatFromInt(level)) / 255 - ground) * opacity);
            const own = switch (look.ink) {
                .light => test_inks.light,
                .dark => test_inks.dark,
                .red => test_inks.red,
                .none => return error.NoInk,
            };
            if (contrast(own, shown) < 3) {
                std.debug.print("{s} on {d} at {d} has {d:.2}\n", .{ @tagName(look.ink), level, opacity, contrast(own, shown) });
                return error.Unreadable;
            }
            try std.testing.expect(!look.outlined and (rejected or look.ink != .red));
        };
    }
    try std.testing.expect(onGrey(0, 1, false, .{}).ink == .light and onGrey(255, 1, false, .{}).ink == .dark);
    try std.testing.expect(onGrey(0, 1, true, .{}).ink == .red and onGrey(255, 0.4, true, .{}).ink != .red);
}

test "an exposure that goes back and forth changes a flag once at most" {
    var middle: u8 = 0;
    while (onGrey(middle, 1, false, .{}).ink == .light) middle += 1;
    var look = onGrey(middle, 1, false, .{});
    for (0..40) |i| {
        const next = onGrey(if (i % 2 == 0) middle - 12 else middle + 12, 1, false, look);
        try std.testing.expectEqual(look, next);
        look = next;
    }
    // Far enough it does change, and what it became stays.
    look = onGrey(20, 1, false, look);
    try std.testing.expect(look.ink == .light and onGrey(middle + 12, 1, false, look).ink == .light);
}

test "an outline comes only where part of the flag would be lost" {
    var pixels: [64 * 4]u8 = undefined;
    for (0..64) |i| @memset(pixels[i * 4 ..][0..4], if (i / 8 < 4) 255 else 20); // a horizon through the flag
    const look = sg_flag_look_on(&pixels, 8, 8, test_flag, 1, 0, test_inks, false, .{});
    try std.testing.expect(look.outlined);
    for (0..64) |i| @memset(pixels[i * 4 ..][0..4], if (i % 2 == 0) 30 else 70);
    try std.testing.expect(!sg_flag_look_on(&pixels, 8, 8, test_flag, 1, 0, test_inks, false, .{}).outlined);
    // Beside a narrow photo lies the surface, also under a flag that is half on it.
    @memset(&pixels, 255);
    const beside = sg_flag_look_on(&pixels, 8, 8, .{ .x = -2, .y = 0, .width = 1, .height = 1 }, 1, 0, test_inks, false, .{});
    try std.testing.expectEqual(Look{ .ink = .light }, beside);
    try std.testing.expect(sg_flag_look_on(&pixels, 8, 8, .{ .x = -0.5, .y = 0, .width = 1, .height = 1 }, 1, 0, test_inks, false, .{}).outlined);
    try std.testing.expectEqual(Look{ .ink = .light }, sg_flag_look_on(null, 0, 0, test_flag, 1, 0, test_inks, false, .{}));
}
