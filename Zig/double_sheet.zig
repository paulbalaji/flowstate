//! Sizes and gestures of the double exposure window.
const std = @import("std");

const margin = 14;
/// The top bar, which the window stays below.
const bar = 32;
const first_row = 40;

const Layout = extern struct {
    picture_width: f64,
    picture_height: f64,
    /// Inside the margin.
    width: f64,
    height: f64,
    last_row: f64,
};

/// As large as the frame allows. `beside` is the longer side next to the slider,
/// a small photo and what stands at the edge.
pub export fn sg_double_layout(w: f64, h: f64, ratio: f64, beside: f64, partners: bool) Layout {
    const last: f64 = if (partners) 32 else 24;
    const room = w - 2 * 16 - 2 * margin;
    const tall = @max(1, @round(@min(h - bar - 2 * 12 - 4 * margin - first_row - last, room / ratio)));
    const wide = @round(std.math.clamp(tall * ratio, 1, room));
    return .{
        .picture_width = wide,
        .picture_height = tall,
        // Half the slider, the gap to the photo, the photo and the gap to the edge.
        .width = @max(wide, 2 * @ceil(beside + 98)),
        .height = 2 * margin + first_row + tall + last,
        .last_row = last,
    };
}

const Place = extern struct { x: f64 = 0, y: f64 = 0, size: f64 = 1 };

/// So far from the middle that it can always be found again.
fn reach(offset: f64) f64 {
    return std.math.clamp(offset, -1.5, 1.5);
}

/// Moves the second photo by a part of the frame. Its edges and its middle catch
/// within five points. `extent` is its size in frames, `picture` the frame's in
/// points.
pub export fn sg_double_move(start: Place, dx: f64, dy: f64, extent: *const [2]f64, picture: *const [2]f64) Place {
    var place = start;
    for ([_]*f64{ &place.x, &place.y }, [_]f64{ dx, dy }, extent, picture) |at, by, length, points| {
        const free = reach(at.* + by);
        at.* = for ([_]f64{ length / 2 - 0.5, 0.5 - length / 2, 0 }) |edge| {
            if (@abs(free - edge) * points < 5) break edge;
        } else free;
    }
    return place;
}

/// Sizes it around the pointer, which is a part of the frame from its middle.
pub export fn sg_double_zoom(start: Place, by: f64, x: f64, y: f64) Place {
    const size = std.math.clamp(start.size * by, 0.1, 6);
    const place = Place{ .x = reach(x - (x - start.x) * size / start.size), .y = reach(y - (y - start.y) * size / start.size), .size = size };
    // Close to filling the frame it fills it.
    return if (@max(@abs(size - 1), @abs(place.x), @abs(place.y)) < 0.012) .{} else place;
}

/// Where the slider rests: half and half, and 70 to 30, where it starts.
pub export fn sg_double_rest(value: f64) f64 {
    return for ([_]f64{ 50, 30 }) |rest| {
        if (@abs(value - rest) < 1.5) break rest;
    } else value;
}

test "the window is as drawn, for a wide and an upright frame" {
    const t = std.testing;
    const wide = sg_double_layout(1500, 860, 1.5, 250, true);
    try t.expectEqual([4]f64{ 1014, 676, 1014, 776 }, .{ wide.picture_width, wide.picture_height, wide.width, wide.height });
    const small = sg_double_layout(1100, 700, 1.5, 250, true);
    try t.expectEqual([2]f64{ 774, 516 }, .{ small.picture_width, small.picture_height });
    const upright = sg_double_layout(1100, 700, 2.0 / 3.0, 147.2, true);
    try t.expectEqual([2]f64{ 344, 492 }, .{ upright.picture_width, upright.width });
}

test "a frame of a few pixels by ten thousand still has a picture inside the window" {
    const t = std.testing;
    for (1..41) |short| for ([_]bool{ false, true }) |upright| for ([_]bool{ false, true }) |partners| {
        const wide = 10_000 / @as(f64, @floatFromInt(short));
        const ratio = if (upright) 1 / wide else wide;
        const layout = sg_double_layout(1100, 700, ratio, 250, partners);
        try t.expect(layout.picture_width >= 1 and layout.picture_height >= 1);
        try t.expect(layout.width <= 1100 - 2 * 16 - 2 * margin and layout.height <= 700 - bar - 2 * 12);
    };
}

test "a moved photo catches at the frame, and a scroll keeps the place under the pointer" {
    const t = std.testing;
    const picture = [2]f64{ 1000, 500 };
    const small = [2]f64{ 0.5, 0.6 };
    try t.expectEqual(Place{ .x = 0.25, .y = 0, .size = 0.5 }, sg_double_move(.{ .size = 0.5 }, 0.2455, 0.009, &small, &picture));
    try t.expectEqual(0.244, sg_double_move(.{ .size = 0.5 }, 0.244, 0, &small, &picture).x);
    try t.expectEqual(-1.5, sg_double_move(.{ .x = -1 }, -3, 0, &small, &picture).x);
    const place = sg_double_zoom(.{ .x = 0.1, .y = -0.2, .size = 2 }, 1.5, 0.3, 0.1);
    // What was under the pointer still is: the same part of the photo from its middle.
    try t.expectApproxEqAbs((0.3 - 0.1) / 2.0, (0.3 - place.x) / place.size, 1e-12);
    try t.expectApproxEqAbs((0.1 + 0.2) / 2.0, (0.1 - place.y) / place.size, 1e-12);
    try t.expectEqual(Place{}, sg_double_zoom(.{ .size = 1.01 }, 0.995, 0.2, 0.2));
    try t.expectEqual(0.1, sg_double_zoom(.{}, 0.0001, 0, 0).size);
    try t.expectEqual(Place{ .x = -1.5, .y = 1.5, .size = 6 }, sg_double_zoom(.{ .size = 0.1 }, 100, 0.4, -0.4));
    try t.expectEqual([4]f64{ 50, 50, 30, 52 }, .{ sg_double_rest(49), sg_double_rest(51), sg_double_rest(31), sg_double_rest(52) });
}
