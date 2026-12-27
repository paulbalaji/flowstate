//! Handles on the photo share the exact inverse projection with Develop.
//! View points are output pixels measured from the top left.
const std = @import("std");
const d = @import("develop.zig");
const map = @import("edit_coordinates.zig");
const Plan = @import("geometry.zig").Plan;
const V = map.V;

pub const P = extern struct {
    x: f64,
    y: f64,
    pub fn vec(p: P) V {
        return .{ p.x, p.y };
    }
    pub fn point(v: V) P {
        return .{ .x = v[0], .y = v[1] };
    }
};
pub const View = extern struct { width: usize, height: usize, settings: ?*const d.Settings, orientation: u32 };

fn dot(a: V, b: V) f64 {
    return @reduce(.Add, a * b);
}
fn scale(x: f64) V {
    return @splat(x);
}
fn normal(v: V) V {
    return .{ -v[1], v[0] };
}

/// Photo points are measured in long edges of the unturned original.
pub const Map = struct {
    plan: Plan,
    aspect: V,
    step: f64,
    orientation: u8,

    pub fn init(view: View) !Map {
        if (view.orientation < 1 or view.orientation > 8) return error.InvalidPicture;
        const plan = try Plan.init(view.width, view.height, if (view.settings) |s| s.* else .{});
        const step = 1 / @as(f64, @floatFromInt(@max(view.width, view.height)));
        const size = V{ @floatFromInt(view.width), @floatFromInt(view.height) } * scale(step);
        return .{ .plan = plan, .step = step, .orientation = @intCast(view.orientation), .aspect = if (view.orientation >= 5) .{ size[1], size[0] } else size };
    }

    pub fn photo(self: *const Map, p: V, comptime clip: bool) ?V {
        const plan = &self.plan;
        const y = plan.size[1] - (@as(f64, @floatFromInt(plan.height)) - p[1]) * plan.step[1];
        const src = plan.sourcePoint(p[0] * plan.step[0], y, clip) orelse return null;
        return map.unturn(src * scale(self.step), self.aspect, self.orientation);
    }

    pub fn right(self: *const Map) V {
        return @as(V, map.original(.{ 1, 0 }, self.orientation)) - @as(V, map.original(.{ 0, 0 }, self.orientation));
    }

    // Solve the inverse at the handful of handle points. This keeps
    // distortion, perspective and the fractional final row in one place.
    pub fn screen(self: *const Map, target: V) ?P {
        var p = V{ @floatFromInt(self.plan.width), @floatFromInt(self.plan.height) } * scale(0.5);
        for (0..14) |_| {
            const base = self.photo(p, false) orelse return null;
            const diff = target - base;
            if (dot(diff, diff) < 1e-20) return P.point(p);
            const a = (self.photo(p + V{ 0.01, 0 }, false) orelse return null) - base;
            const b = (self.photo(p + V{ 0, 0.01 }, false) orelse return null) - base;
            const det = dot(normal(a), b);
            if (@abs(det) < 1e-28) return null;
            p += V{ dot(normal(diff), b), dot(normal(a), diff) } * scale(0.01 / det);
        }
        return null;
    }
};
