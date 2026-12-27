//! Store positions on the unturned original. The Develop input is upright.
const std = @import("std");
const d = @import("develop.zig");
const record = @import("spot_record.zig");
const shared = @import("edit_view.zig");
const Map = shared.Map;
const View = shared.View;
const P = shared.P;
const V = @import("edit_coordinates.zig").V;
pub const Pin = extern struct { target: P, source: P, size: f64 };
const Handles = extern struct { target: P, source: P, resize: P };
const Action = enum(u32) { create, target, source, resize };

fn squared(v: V) f64 {
    return @reduce(.Add, v * v);
}
fn valid(pin: Pin) bool {
    return record.validPoint(pin.target.vec()) and record.validPoint(pin.source.vec()) and pin.size > 0 and pin.size <= 1;
}

pub export fn sg_spot_handles(view: ?*const View, pin: ?*const Pin, out: ?*Handles) c_int {
    const m = Map.init((view orelse return 1).*) catch return 2;
    const p = pin orelse return 1;
    if (!valid(p.*)) return 2;
    const target = p.target.vec() * m.aspect;
    (out orelse return 1).* = .{
        .target = m.screen(target) orelse return 2,
        .source = m.screen(p.source.vec() * m.aspect) orelse return 2,
        .resize = m.screen(target + m.right() * @as(V, @splat(p.size * 0.5))) orelse return 2,
    };
    return 0;
}

// Project the edge of a dab or a whole stroke segment. Perspective can
// change both the width and the direction of the brush along the stroke.
pub export fn sg_spot_outline(view: *const View, from: P, to: P, diameter: f64, out: [*]P, count: usize) bool {
    if (count < 6 or count % 2 != 0 or !(diameter > 0 and diameter <= 1)) return false;
    const m = Map.init(view.*) catch return false;
    const start = m.photo(from.vec(), false) orelse return false;
    const end = m.photo(to.vec(), false) orelse return false;
    const delta = end - start;
    const angle = std.math.atan2(delta[1], delta[0]) - std.math.pi / 2.0;
    const step = std.math.pi / @as(f64, @floatFromInt(count / 2 - 1));
    for ([_]V{ end, start }, 0..) |centre, side| {
        const half = count / 2;
        for (out[side * half ..][0..half], 0..) |*p, i| {
            const a = angle + step * @as(f64, @floatFromInt(i + side * (half - 1)));
            p.* = m.screen(centre + V{ @cos(a), @sin(a) } * @as(V, @splat(diameter / 2))) orelse return false;
        }
    }
    return true;
}

test "Heal outline follows the painted radius through crop, perspective and zoom" {
    var settings = d.Settings{ .crop = .{ 0.25, 0.25, 0.75, 0.75 }, .edge = 2048, .scale = 150 };
    const view = View{ .width = 6000, .height = 4000, .settings = &settings, .orientation = 1 };
    const centre = P{ .x = 1024, .y = 680 };
    var edge: [34]P = undefined;
    try std.testing.expect(sg_spot_outline(&view, centre, centre, 0.025, &edge, edge.len));
    try std.testing.expectApproxEqAbs(76.8, edge[8].x - centre.x, 1e-4);
    settings.aspect = 30;
    settings.vertical = -35;
    settings.horizontal = 21;
    settings.distortion = 12;
    const end = P{ .x = 1140, .y = 710 };
    try std.testing.expect(sg_spot_outline(&view, centre, end, 0.025, &edge, edge.len));
    const map = try Map.init(view);
    for (edge, 0..) |p, i| {
        const c = if (i < edge.len / 2) end else centre;
        const distance = map.photo(p.vec(), false).? - map.photo(c.vec(), false).?;
        try std.testing.expectApproxEqAbs(0.0125, @sqrt(squared(distance)), 1e-8);
    }
}

pub export fn sg_spot_hit(view: ?*const View, pin: ?*const Pin, at: P, tolerance: f64) c_int {
    var best = tolerance * tolerance;
    if (!(tolerance >= 0)) return -1;
    return hit(view orelse return -1, pin orelse return -1, at, &best, true);
}

// Only the chosen repair shows source and resize handles. Invisible
// handles must never take a click intended for a new spot.
pub fn hit(view: *const View, pin: *const Pin, at: P, best: *f64, selected: bool) c_int {
    var handles: Handles = undefined;
    if (sg_spot_handles(view, pin, &handles) != 0) return -1;
    var result: c_int = -1;
    inline for (.{ handles.target, handles.source, handles.resize }, 1..) |p, i| {
        const distance = squared(at.vec() - p.vec());
        if ((selected or i == 1) and distance <= best.*) {
            best.* = distance;
            result = i;
        }
    }
    return result;
}

pub export fn sg_spot_drag(view: ?*const View, pin: ?*Pin, code: u32, from: P, to: P) c_int {
    const m = Map.init((view orelse return 1).*) catch return 2;
    const out = pin orelse return 1;
    var p = out.*;
    const action = std.enums.fromInt(Action, code) orelse return 2;
    const start = m.photo(from.vec(), false) orelse return 2;
    const end = m.photo(to.vec(), false) orelse return 2;
    switch (action) {
        .create => {
            p.target = P.point(start / m.aspect);
            p.source = p.target;
            p.size = 2 * @sqrt(squared(end - start));
        },
        .target, .source => {
            const item = if (action == .target) &p.target else &p.source;
            item.* = P.point(item.vec() + (end - start) / m.aspect);
        },
        .resize => {
            const target = p.target.vec() * m.aspect;
            p.size += 2 * (@sqrt(squared(end - target)) - @sqrt(squared(start - target)));
        },
    }
    if (!valid(p)) return 2;
    out.* = p;
    return 0;
}

test "dragged source and diameter follow the displayed crop through all orientations" {
    var s = d.Settings{ .straighten = 13, .crop = .{ 0.1, 0.15, 0.85, 0.9 }, .edge = 301 };
    for (1..9) |orientation| for (0..4) |turns| {
        s.turns = @intCast(turns);
        const view = View{ .width = 803, .height = 609, .settings = &s, .orientation = @intCast(orientation) };
        var pin = Pin{ .target = .{ .x = 0.5, .y = 0.5 }, .source = .{ .x = 0.35, .y = 0.45 }, .size = 0.08 };
        var handles: Handles = undefined;
        try std.testing.expectEqual(0, sg_spot_handles(&view, &pin, &handles));
        const target = handles.target;
        const dest = P{ .x = target.x + 26, .y = target.y - 15 };
        try std.testing.expectEqual(0, sg_spot_drag(&view, &pin, 2, handles.source, dest));
        try std.testing.expectEqual(0, sg_spot_handles(&view, &pin, &handles));
        try std.testing.expectEqual(2, sg_spot_hit(&view, &pin, dest, 0.001));
        try std.testing.expectEqual(0, sg_spot_drag(&view, &pin, 3, handles.resize, P.point(handles.resize.vec() * V{ 2, 2 } - target.vec())));
        try std.testing.expectApproxEqAbs(0.16, pin.size, 1e-7);
        const original_target = pin.target;
        try std.testing.expectEqual(0, sg_spot_drag(&view, &pin, 1, target, dest));
        try std.testing.expect(!std.meta.eql(original_target, pin.target));
        try std.testing.expectApproxEqAbs(pin.source.x, pin.target.x, 1e-7);
        try std.testing.expectApproxEqAbs(pin.source.y, pin.target.y, 1e-7);
    };
}
