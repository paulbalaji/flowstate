const std = @import("std");

/// The colour of a flag that lies on the photo itself.
pub const Ink = enum(u8) { none, light, dark, red };
const Look = extern struct { ink: Ink = .none, outlined: bool = false };
const Area = extern struct { x: f64, y: f64, width: f64, height: f64, corner: f64 = -1 };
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

const side = 8;

/// What is under the flag, and its mean.
fn under(pixels: ?[*]const u8, width: usize, height: usize, flag: Area, opacity: f64, surface: f64) struct { [side * side]f64, f64 } {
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
    return .{ light, sum / light.len };
}

/// All sizes use the same patch of the thumbnail, measured once before dimming.
export fn sg_flag_corner(pixels: [*]const u8, width: usize, height: usize) f64 {
    return under(pixels, width, height, .{ .x = 0.03, .y = 0.03, .width = 0.08, .height = 0.08 }, 1, 0)[1];
}

/// `pixels` is a small copy of the photo, RGBA. `flag` is where the flag lies on it, in fractions of its size. Outside the photo and
/// behind a dimmed one is the grey `surface`. A rejected photo is dimmed until it is current or under the pointer: `other` is the opacity
/// it has then or had before, so that one ink can serve both. `last` is how the same flag looked until now.
export fn sg_flag_look_on(pixels: ?[*]const u8, width: usize, height: usize, flag: Area, opacity: f64, other: f64, surface: f64, inks: Inks, rejected: bool, last: Look) Look {
    // The actual footprint still determines the outline. At 100% it also
    // determines the ink, since the corner may have scrolled out of sight.
    const samples, const local = under(pixels, width, height, flag, opacity, surface);
    const whole = flag.corner >= 0;
    const mean = if (whole) flag.corner else local;
    const previous: Ink = if (whole) .none else last.ink;
    var bright = contrast(inks.light, mean);
    var dark = contrast(inks.dark, mean);
    if (!whole and other != opacity) {
        const then = under(pixels, width, height, flag, other, surface)[1];
        const both = [2]f64{ @min(bright, contrast(inks.light, then)), @min(dark, contrast(inks.dark, then)) };
        if (@max(both[0], both[1]) >= 3) bright, dark = both;
    }
    const ink: Ink = if (rejected and contrast(inks.red, mean) >= @as(f64, if (previous == .red) 3 else red_enough))
        .red
    else switch (previous) {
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
    for (samples) |sample| missing += @intFromBool(contrast(own, sample) < lost - 1e-6);
    // A sixteenth is enough. Among leaves the rest is hard to make out too. It goes again below half of that.
    return .{ .ink = ink, .outlined = missing * @as(usize, if (last.outlined and last.ink == ink) 32 else 16) >= samples.len };
}

const test_inks = Inks{ .light = 0.913, .dark = 0.0052, .red = 0.271 };
const test_flag = Area{ .x = 0, .y = 0, .width = 1, .height = 1 };

fn onGrey(level: u8, opacity: f64, rejected: bool, last: Look) Look {
    return sg_flag_look_on(&[4]u8{ level, level, level, 255 }, 1, 1, test_flag, opacity, if (!rejected) opacity else if (opacity == 1) 0.4 else 1, 10.0 / 255.0, test_inks, rejected, last);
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

test "a rejected photo that was current or under the pointer looks like one that never was" {
    for (0..256) |i| {
        const level: u8 = @intCast(i);
        const rest = onGrey(level, 0.4, true, .{});
        const back = onGrey(level, 0.4, true, onGrey(level, 1, true, rest));
        std.testing.expectEqual(rest, back) catch |e| {
            std.debug.print("on {d} it was {s} and is {s}\n", .{ level, @tagName(rest.ink), @tagName(back.ink) });
            return e;
        };
    }
}

test "an outline comes only where part of the flag would be lost" {
    var pixels: [64 * 4]u8 = undefined;
    for (0..64) |i| @memset(pixels[i * 4 ..][0..4], if (i / 8 < 4) 255 else 20); // a horizon through the flag
    const look = sg_flag_look_on(&pixels, 8, 8, test_flag, 1, 1, 0, test_inks, false, .{});
    try std.testing.expect(look.outlined);
    for (0..64) |i| @memset(pixels[i * 4 ..][0..4], if (i % 2 == 0) 30 else 70);
    try std.testing.expect(!sg_flag_look_on(&pixels, 8, 8, test_flag, 1, 1, 0, test_inks, false, .{}).outlined);
    // Beside a narrow photo lies the surface, also under a flag that is half on it.
    @memset(&pixels, 255);
    const beside = sg_flag_look_on(&pixels, 8, 8, .{ .x = -2, .y = 0, .width = 1, .height = 1 }, 1, 1, 0, test_inks, false, .{});
    try std.testing.expectEqual(Look{ .ink = .light }, beside);
    try std.testing.expect(sg_flag_look_on(&pixels, 8, 8, .{ .x = -0.5, .y = 0, .width = 1, .height = 1 }, 1, 1, 0, test_inks, false, .{}).outlined);
    try std.testing.expectEqual(Look{ .ink = .light }, sg_flag_look_on(null, 0, 0, test_flag, 1, 1, 0, test_inks, false, .{}));
}

test "a pick over mid-grey agrees at different sizes until the photo is zoomed" {
    var pixels: [100 * 100 * 4]u8 = @splat(132);
    for (0..16) |y| @memset(pixels[y * 400 ..][0 .. 12 * 4], 115);
    const corner = sg_flag_corner(&pixels, 100, 100);
    const grid = sg_flag_look_on(&pixels, 100, 100, .{ .corner = corner, .x = 0.03, .y = 0.04, .width = 0.08, .height = 0.10 }, 1, 1, 0, test_inks, false, .{});
    const strip = sg_flag_look_on(&pixels, 100, 100, .{ .corner = corner, .x = 0.03, .y = 0.06, .width = 0.15, .height = 0.19 }, 1, 1, 0, test_inks, false, .{});
    const zoom = sg_flag_look_on(&pixels, 100, 100, .{ .x = 0.5, .y = 0.5, .width = 0.01, .height = 0.01 }, 1, 1, 0, test_inks, false, .{});
    try std.testing.expectEqual(Ink.light, grid.ink);
    try std.testing.expectEqual(grid.ink, strip.ink);
    try std.testing.expectEqual(Ink.dark, zoom.ink);
}
