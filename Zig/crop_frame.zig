//! The crop frame while it is being dragged. All limits are straight lines in
//! the frame's edges, so one routine finds how far any drag may go.
const std = @import("std");
const render = @import("render.zig");
const Bounds = render.Bounds;
const Rotation = @import("raw_rotation.zig").Rotation;
const V = @Vector(2, f64);
const Edges = @Vector(4, f64); // left, top, right, bottom from the frame's centre

pub const Frame = extern struct { x: f64, y: f64, width: f64, height: f64, degrees: f64 };

const left = 1;
const top = 2;
const right = 4;
const bottom = 8;
const inside = 16;

const Turn = struct {
    c: f64,
    s: f64,

    fn init(degrees: f64) Turn {
        const angle = std.math.degreesToRadians(degrees);
        return .{ .c = @cos(angle), .s = @sin(angle) };
    }

    // From the level frame to the photo under it.
    fn photo(t: Turn, p: V) V {
        return .{ t.c * p[0] - t.s * p[1], t.s * p[0] + t.c * p[1] };
    }

    // Half the space the turned frame takes on the photo. Saved crops also
    // need the level rectangle inside, which only matters for thin strips.
    fn reach(t: Turn, half: V) V {
        const s = @abs(t.s);
        return .{ @max(half[0], half[0] * t.c + half[1] * s), @max(half[1], half[1] * t.c + half[0] * s) };
    }
};

fn quarter(box: Bounds) Bounds {
    return .{ .left = 1 - box.bottom, .top = box.left, .right = 1 - box.top, .bottom = box.right };
}

pub export fn sg_crop_open(saved: Bounds, degrees: f64, w: f64, h: f64, turns: i32) Frame {
    var box = saved;
    for (0..@intCast(@mod(turns, 4))) |_| box = quarter(box);
    return .{
        .x = (box.left + box.right) * w / 2,
        .y = (box.top + box.bottom) * h / 2,
        .width = (box.right - box.left) * w,
        .height = (box.bottom - box.top) * h,
        .degrees = degrees,
    };
}

pub export fn sg_crop_store(f: Frame, w: f64, h: f64, turns: i32) Bounds {
    var box = Bounds{
        .left = std.math.clamp((f.x - f.width / 2) / w, 0, 1),
        .top = std.math.clamp((f.y - f.height / 2) / h, 0, 1),
        .right = std.math.clamp((f.x + f.width / 2) / w, 0, 1),
        .bottom = std.math.clamp((f.y + f.height / 2) / h, 0, 1),
    };
    for (0..@intCast(@mod(-turns, 4))) |_| box = quarter(box);
    return box;
}

// Classic transforms the whole image before cutting out an inset. When
// only that inset is covered, preserve its four corners as a single crop.
pub fn transformed(frame: Frame, w: f64, h: f64, degrees: f64, scale: f64, x: f64, y: f64) ?Frame {
    const angle = frame.degrees - degrees;
    if (@abs(angle) > 45) return null;
    const half = V{ w / 2, h / 2 };
    const factor: V = @splat(100 / scale);
    const relative = V{ frame.x, frame.y } - half - V{ w * x / 100, h * y / 100 };
    const centre = half + Turn.init(-degrees).photo(relative) * factor;
    const size = V{ frame.width, frame.height } * factor;
    const reach = Turn.init(angle).reach(size / @as(V, @splat(2)));
    if (@reduce(.Or, @abs(centre - half) + reach > half)) return null;
    return .{ .x = centre[0], .y = centre[1], .width = size[0], .height = size[1], .degrees = angle };
}

pub export fn sg_crop_fixed(ratio: f64, center_x: f64, center_y: f64, w: f64, h: f64) Frame {
    const photo = render.Rect{ .x = 0, .y = 0, .width = w, .height = h };
    var crop = photo;
    _ = render.sg_render_crop(&photo, ratio, center_x, center_y, &crop);
    return .{ .x = crop.x + crop.width / 2, .y = h - crop.y - crop.height / 2, .width = crop.width, .height = crop.height, .degrees = 0 };
}

/// The crop as Lightroom stores it, opposite corners of the frame along the
/// sides of the file. Undoes sg_render_framing.
pub fn toSensor(s: *@import("develop.zig").Settings, width: usize, height: usize, file: Rotation) !void {
    if (width == 0 or height == 0) return error.InvalidCrop;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const upright: V = if (file == .left or file == .right) .{ h, w } else .{ w, h };
    var box = Bounds{ .left = s.crop[0], .top = s.crop[1], .right = s.crop[2], .bottom = s.crop[3] };
    if (s.crop_ratio > 0) {
        // A fixed shape is placed on the photo after the user's turns.
        const shown: V = if (s.turns % 2 == 0) upright else .{ upright[1], upright[0] };
        const turns: i32 = @intCast(s.turns % 4);
        box = sg_crop_store(sg_crop_fixed(s.crop_ratio, s.centre_x, s.centre_y, shown[0], shown[1]), shown[0], shown[1], turns);
    } else if (s.sensor_orientation != 0) {
        const r = render.sg_render_framed_region(box, upright[0], upright[1], s.sensor_orientation);
        box = .{ .left = r.x / upright[0], .top = r.y / upright[1], .right = (r.x + r.width) / upright[0], .bottom = (r.y + r.height) / upright[1] };
    }
    for (0..(4 - @as(usize, @backingInt(file))) % 4) |_| box = quarter(box);

    const middle = V{ box.left + box.right, box.top + box.bottom } / @as(V, @splat(2));
    const half = V{ (box.right - box.left) * w, (box.bottom - box.top) * h } / @as(V, @splat(2));
    const turn = Turn.init(-s.straighten);
    const corner = V{ half[0] * turn.c + half[1] * turn.s, half[1] * turn.c - half[0] * turn.s } / V{ w, h };
    const low = @max(middle - corner, V{ 0, 0 });
    const high = @min(middle + corner, V{ 1, 1 });
    const stored = Bounds{ .left = low[0], .top = low[1], .right = high[0], .bottom = high[1] };
    var again: Bounds = undefined;
    // Refuse a frame that would come back more than half a pixel away.
    if (render.sg_render_framing(&stored, s.straighten, @intCast(width), @intCast(height), 1, &again) != 0 or
        @abs(again.left - box.left) * w > 0.5 or @abs(again.right - box.right) * w > 0.5 or
        @abs(again.top - box.top) * h > 0.5 or @abs(again.bottom - box.bottom) * h > 0.5) return error.InvalidCrop;
    s.crop = .{ stored.left, stored.top, stored.right, stored.bottom };
}

pub export fn sg_crop_grip(width: f64, height: f64, dx: f64, dy: f64) u32 {
    const half = V{ width, height } / @as(V, @splat(2));
    const away = @abs(V{ dx, dy }) - half;
    // Leave the middle of a small frame free for moving the photo.
    const inner = -@min(@as(V, @splat(10)), half / @as(V, @splat(2)));
    const x: u32 = if (dx < 0) left else right;
    const y: u32 = if (dy < 0) top else bottom;
    const near_x = away[0] >= inner[0] and away[0] <= 10;
    const near_y = away[1] >= inner[1] and away[1] <= 10;
    if (near_x and near_y) return x | y;
    if (away[0] > 6 or away[1] > 6) return 0;
    if (away[0] >= -6 and near_x) return x;
    if (away[1] >= -6 and near_y) return y;
    return inside;
}

const Limits = struct {
    turn: Turn,
    centre: V,
    photo: V,

    // How far each limit is overstepped. Straight lines in the edges.
    fn over(l: Limits, e: Edges) [20]f64 {
        var out: [20]f64 = undefined;
        for ([4]V{ .{ e[0], e[1] }, .{ e[2], e[1] }, .{ e[2], e[3] }, .{ e[0], e[3] } }, 0..) |corner, i| {
            const p = l.centre + l.turn.photo(corner);
            const q = p - l.photo;
            out[4 * i ..][0..4].* = .{ -p[0], -p[1], q[0], q[1] };
        }
        const half = V{ e[2] - e[0], e[3] - e[1] } / @as(V, @splat(2));
        const middle = l.centre + l.turn.photo(V{ e[0] + e[2], e[1] + e[3] } / @as(V, @splat(2)));
        const low = half - middle;
        const high = middle + half - l.photo;
        out[16..20].* = .{ low[0], low[1], high[0], high[1] };
        return out;
    }

    // The share of a movement that fits. An imported crop may start up to half
    // a pixel outside. It can stay there, but not go further.
    fn share(l: Limits, from: Edges, to: Edges) f64 {
        var t: f64 = 1;
        for (l.over(from), l.over(to)) |a, b| {
            const limit = @max(a, 0);
            if (b > limit) t = @min(t, (limit - a) / (b - a));
        }
        return t;
    }

    fn move(l: Limits, from: Edges, to: Edges) Edges {
        return from + (to - from) * @as(Edges, @splat(l.share(from, to)));
    }
};

pub export fn sg_crop_resize(start: Frame, edges: u32, dx: f64, dy: f64, locked: bool, minimum: f64, w: f64, h: f64) Frame {
    const limits = Limits{ .turn = .init(start.degrees), .centre = .{ start.x, start.y }, .photo = .{ w, h } };
    const size = V{ start.width, start.height };
    const half = size / @as(V, @splat(2));
    const from = Edges{ -half[0], -half[1], half[0], half[1] };
    // Which way each axis grows, 0 when its edges stay.
    const sign = V{
        if (edges & left != 0) -1 else if (edges & right != 0) 1 else 0,
        if (edges & top != 0) -1 else if (edges & bottom != 0) 1 else 0,
    };
    if (!(std.math.isFinite(dx) and std.math.isFinite(dy)) or (sign[0] == 0 and sign[1] == 0)) return start;
    const grow = sign * V{ dx, dy };
    const least = @min(V{ minimum, minimum }, size);
    var e = from;
    if (locked) {
        const along = @abs(sign) * size;
        const scale = @max(1 + @reduce(.Add, grow * along) / @reduce(.Add, along * along), @reduce(.Max, least / size));
        const more = size * @as(V, @splat(scale - 1));
        // A dragged edge keeps its opposite edge. The other axis grows both ways.
        const low = more * (@as(V, @splat(1)) - sign) / @as(V, @splat(2));
        const high = more * (@as(V, @splat(1)) + sign) / @as(V, @splat(2));
        e = limits.move(from, from + Edges{ -low[0], -low[1], high[0], high[1] });
    } else {
        const more = @max(grow, least - size);
        var to = from;
        if (sign[0] < 0) to[0] -= more[0] else if (sign[0] > 0) to[2] += more[0];
        if (sign[1] < 0) to[1] -= more[1] else if (sign[1] > 0) to[3] += more[1];
        // One axis at a time, so the frame slides along an edge of the photo
        // instead of stopping there. A turned photo needs a few rounds.
        for (0..8) |_| {
            e = limits.move(e, .{ to[0], e[1], to[2], e[3] });
            e = limits.move(e, .{ e[0], to[1], e[2], to[3] });
        }
    }
    const centre = limits.centre + limits.turn.photo(V{ e[0] + e[2], e[1] + e[3] } / @as(V, @splat(2)));
    return .{ .x = centre[0], .y = centre[1], .width = e[2] - e[0], .height = e[3] - e[1], .degrees = start.degrees };
}

pub export fn sg_crop_pan(start: Frame, dx: f64, dy: f64, w: f64, h: f64) Frame {
    if (!(std.math.isFinite(dx) and std.math.isFinite(dy))) return start;
    const turn = Turn.init(start.degrees);
    const from = V{ start.x, start.y };
    const reach = turn.reach(V{ start.width, start.height } / @as(V, @splat(2)));
    const low = @min(reach, from);
    const centre = @min(@max(from - turn.photo(.{ dx, dy }), low), @max(V{ w, h } - reach, from));
    var frame = start;
    frame.x = centre[0];
    frame.y = centre[1];
    return frame;
}

// The largest frame of this shape that fits at this angle.
fn largest(shape: V, degrees: f64, w: f64, h: f64) V {
    return shape * @as(V, @splat(@reduce(.Min, V{ w, h } / (Turn.init(degrees).reach(shape) * @as(V, @splat(2)))) * 2));
}

fn full(f: Frame, w: f64, h: f64) bool {
    return f.width >= 0.995 * largest(.{ f.width, f.height }, f.degrees, w, h)[0];
}

// Move the centre only as far as the frame needs to stay inside.
fn place(f: Frame, size: V, degrees: f64, w: f64, h: f64) Frame {
    const reach = Turn.init(degrees).reach(size / @as(V, @splat(2)));
    const middle = V{ w, h } / @as(V, @splat(2));
    const low = @min(reach, middle);
    const centre = @min(@max(V{ f.x, f.y }, low), V{ w, h } - low);
    return .{ .x = centre[0], .y = centre[1], .width = size[0], .height = size[1], .degrees = degrees };
}

pub export fn sg_crop_turn(start: Frame, to: f64, w: f64, h: f64) Frame {
    if (!std.math.isFinite(to)) return start;
    const degrees = std.math.clamp(to, -45, 45);
    if (degrees == start.degrees) return start;
    const size = V{ start.width, start.height };
    const most = largest(size, degrees, w, h);
    // A frame as large as the photo allows stays that way, so turning back loses nothing.
    return place(start, if (full(start, w, h)) most else @min(size, most), degrees, w, h);
}

pub export fn sg_crop_shape(start: Frame, ratio: f64, w: f64, h: f64) Frame {
    if (!(ratio > 0) or !std.math.isFinite(ratio)) return start;
    const width = @sqrt(start.width * start.height * ratio);
    const size = V{ width, width / ratio };
    const most = largest(size, start.degrees, w, h);
    return place(start, if (full(start, w, h)) most else @min(size, most), start.degrees, w, h);
}

pub export fn sg_crop_level(dx: f64, dy: f64) f64 {
    if (!(std.math.isFinite(dx) and std.math.isFinite(dy))) return 0;
    const angle = std.math.radiansToDegrees(std.math.atan2(dy, dx));
    return angle - 90 * @round(angle / 90);
}

const testing = std.testing;

// Independent of the limits above: turn each corner onto the photo and look.
fn outside(f: Frame, w: f64, h: f64) f64 {
    const a = f.degrees * std.math.pi / 180;
    var worst: f64 = -1e9;
    for ([_]f64{ -0.5, 0.5 }) |i| for ([_]f64{ -0.5, 0.5 }) |j| {
        const x = f.x + @cos(a) * i * f.width - @sin(a) * j * f.height;
        const y = f.y + @sin(a) * i * f.width + @cos(a) * j * f.height;
        worst = @max(worst, @max(@max(-x, x - w), @max(-y, y - h)));
    };
    return worst;
}

test "any run of drags keeps the frame inside the photo, its shape and its saved form" {
    var prng = std.Random.DefaultPrng.init(51);
    const random = prng.random();
    for (0..4000) |run| {
        const w: f64 = if (run % 2 == 0) 900 else 600;
        const h = 1500 - w;
        var f = Frame{ .x = w / 2, .y = h / 2, .width = w, .height = h, .degrees = 0 };
        for (0..12) |_| {
            const dx = (random.float(f64) - 0.5) * 2400;
            const dy = (random.float(f64) - 0.5) * 2400;
            const ratio = f.width / f.height;
            const before = f;
            switch (random.uintLessThan(u32, 6)) {
                0 => f = sg_crop_pan(f, dx, dy, w, h),
                1 => {
                    f = sg_crop_turn(f, (random.float(f64) - 0.5) * 100, w, h);
                    try testing.expectApproxEqRel(ratio, f.width / f.height, 1e-9);
                },
                2 => {
                    const next = 0.4 + random.float(f64) * 2;
                    f = sg_crop_shape(f, next, w, h);
                    try testing.expectApproxEqRel(next, f.width / f.height, 1e-9);
                },
                else => {
                    const edges = ([_]u32{ 1, 2, 4, 8, 3, 6, 9, 12 })[random.uintLessThan(usize, 8)];
                    const locked = random.boolean();
                    f = sg_crop_resize(f, edges, dx, dy, locked, 20, w, h);
                    if (locked) try testing.expectApproxEqRel(ratio, f.width / f.height, 1e-9);
                    try testing.expect(@min(f.width, f.height) >= @min(20, @min(before.width, before.height)) - 1e-6);
                    // The opposite edge does not move.
                    const t = Turn.init(f.degrees);
                    const moved = V{ f.x - before.x, f.y - before.y };
                    const level = V{ t.c * moved[0] + t.s * moved[1], t.c * moved[1] - t.s * moved[0] };
                    if (edges & left != 0) try testing.expectApproxEqAbs(before.width / 2, level[0] + f.width / 2, 1e-6);
                    if (edges & bottom != 0) try testing.expectApproxEqAbs(-before.height / 2, level[1] - f.height / 2, 1e-6);
                },
            }
            try testing.expect(outside(f, w, h) < 1e-6);
            for (0..4) |turns| {
                const t: i32 = @intCast(turns);
                const saved = sg_crop_store(f, w, h, t);
                try testing.expect(saved.left >= 0 and saved.left < saved.right and saved.right <= 1 and
                    saved.top >= 0 and saved.top < saved.bottom and saved.bottom <= 1);
                const again = sg_crop_open(saved, f.degrees, w, h, t);
                inline for (.{ "x", "y", "width", "height" }) |name| {
                    try testing.expectApproxEqAbs(@field(f, name), @field(again, name), 1e-6);
                }
            }
        }
    }
}

test "a full frame comes back after turning away and changing shape" {
    const whole = Frame{ .x = 450, .y = 300, .width = 900, .height = 600, .degrees = 0 };
    const turned = sg_crop_turn(sg_crop_turn(whole, 12, 900, 600), 0, 900, 600);
    const shaped = sg_crop_shape(sg_crop_shape(whole, 0.8, 900, 600), 1.5, 900, 600);
    for ([_]Frame{ turned, shaped }) |f| {
        try testing.expectApproxEqAbs(@as(f64, 900), f.width, 1e-9);
        try testing.expectApproxEqAbs(@as(f64, 600), f.height, 1e-9);
    }
}
