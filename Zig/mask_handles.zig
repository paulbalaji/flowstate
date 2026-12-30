//! Display handles and overlay share the exact inverse projection with
//! Develop. View points are output pixels measured from the top left.
const std = @import("std");
const d = @import("develop.zig");
const m = @import("masks.zig");
const Plan = @import("geometry.zig").Plan;
const V = @Vector(2, f64);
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
pub const Gradient = extern struct { kind: u32, a: P, b: P, angle: f64, feather: f64 };
const Handle = enum(u32) { create, move, first, second, rotate, feather };
pub const Handles = extern struct { move: P, first: P, second: P, rotate: P, feather: P };
fn dot(a: V, b: V) f64 {
    return @reduce(.Add, a * b);
}
fn scale(x: f64) V {
    return @splat(x);
}
fn normal(v: V) V {
    return .{ -v[1], v[0] };
}
fn valid(p: P) bool {
    return @abs(p.x) <= 1e12 and @abs(p.y) <= 1e12;
}

pub const Map = struct {
    grid: m.Grid,
    plan: Plan,
    aspect: V,
    pub fn init(view: View) !Map {
        if (view.orientation < 1 or view.orientation > 8) return error.InvalidPicture;
        const plan = try Plan.init(view.width, view.height, if (view.settings) |s| s.* else .{});
        const grid = m.Grid.init(view.width, view.height, @intCast(view.orientation));
        return .{ .plan = plan, .grid = grid, .aspect = @floatCast(grid.aspect) };
    }
    pub fn photo(self: *const Map, p: V, comptime clip: bool) ?V {
        const plan = &self.plan;
        const x = p[0] * plan.step[0];
        const y = plan.size[1] - (@as(f64, @floatFromInt(plan.height)) - p[1]) * plan.step[1];
        const src = plan.sourcePoint(x, y, clip) orelse return null;
        return @import("edit_coordinates.zig").unturn(src * scale(self.grid.step), self.aspect, self.grid.orientation);
    }

    pub fn right(self: *const Map) V {
        const original = @import("edit_coordinates.zig").original;
        return @as(V, original(.{ 1, 0 }, self.grid.orientation)) - @as(V, original(.{ 0, 0 }, self.grid.orientation));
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

    pub fn handles(self: *const Map, g: Gradient) ?Handles {
        if (!valid(g.a) or !valid(g.b) or !(@abs(g.angle) <= 360 and g.feather >= 0 and g.feather <= 1)) return null;
        const a = g.a.vec() * self.aspect;
        const b = g.b.vec() * self.aspect;
        const angle = std.math.degreesToRadians(g.angle);
        const axis = V{ @cos(angle), @sin(angle) };
        const radial = g.kind == 1;
        if (g.kind > 1 or (radial and (g.b.x <= 0 or g.b.y <= 0))) return null;
        const c = if (radial) a else (a + b) * scale(0.5);
        const x = if (radial) axis * scale(g.b.x) else a - c;
        const y = if (radial) normal(axis) * scale(g.b.y) else b - c;
        const rot = if (radial) c - y * scale(1.25) else c + normal(x);
        return .{ .move = self.screen(c) orelse return null, .first = self.screen(c + x) orelse return null, .second = self.screen(c + y) orelse return null, .rotate = self.screen(rot) orelse return null, .feather = self.screen(c + x * scale(1 - g.feather)) orelse return null };
    }
};

pub export fn sg_mask_handles(view: ?*const View, gradient: ?*const Gradient, out: ?*Handles) c_int {
    const map = Map.init((view orelse return 1).*) catch return 2;
    const g = gradient orelse return 1;
    const result = out orelse return 1;
    result.* = map.handles(g.*) orelse return 2;
    return 0;
}

pub export fn sg_mask_hit(view: ?*const View, gradient: ?*const Gradient, p: P, tolerance: f64) c_int {
    var points: Handles = undefined;
    if (sg_mask_handles(view, gradient, &points) != 0 or !(tolerance >= 0) or !valid(p)) return -1;
    var best = tolerance * tolerance;
    var handle: c_int = -1;
    inline for (@typeInfo(Handles).@"struct".field_names, 1..) |name, index| {
        const delta = p.vec() - @field(points, name).vec();
        const distance = dot(delta, delta);
        if ((index != 5 or gradient.?.kind == 1) and (distance < best or (handle < 0 and distance == best))) {
            handle = index;
            best = distance;
        }
    }
    return handle;
}

pub export fn sg_mask_drag(view: ?*const View, gradient: ?*Gradient, code: u32, from: P, to: P, shift: bool) c_int {
    const map = Map.init((view orelse return 1).*) catch return 2;
    const out = gradient orelse return 1;
    const action = std.enums.fromInt(Handle, code) orelse return 2;
    var g = out.*;
    if (!valid(from) or !valid(to) or g.kind > 1) return 2;
    const radial = g.kind == 1;
    if (action != .create and map.handles(g) == null) return 2;
    const start = map.photo(from.vec(), false) orelse return 2;
    var finish = to.vec();
    var a = g.a.vec() * map.aspect;
    var b = g.b.vec() * map.aspect;
    const centre = if (radial) a else (a + b) * scale(0.5);
    if (shift and !radial and action != .move and action != .rotate) {
        const anchor = if (action == .create) from else map.screen(if (action == .first) b else a) orelse return 2;
        const delta = finish - anchor.vec();
        if (@abs(delta[0]) > @abs(delta[1])) finish[1] = anchor.y else finish[0] = anchor.x;
    }
    const end = map.photo(finish, false) orelse return 2;
    const angle = std.math.degreesToRadians(g.angle);
    const axis = V{ @cos(angle), @sin(angle) };
    const v = end - centre;
    switch (action) {
        .create => {
            a = start;
            b = end;
            g.angle = 0;
            if (radial) {
                const size = @abs(end - start);
                g.b = P.point(if (shift) scale(@reduce(.Max, size)) else size);
                g.feather = 0.5;
            } else g.feather = 0;
        },
        .move => {
            a += end - start;
            b += end - start;
        },
        .first, .second => {
            if (radial) {
                const size = @abs(dot(v, if (action == .first) axis else normal(axis)));
                if (shift or action == .first) g.b.x = size;
                if (shift or action == .second) g.b.y = size;
            } else if (action == .first) a = end else b = end;
        },
        .rotate => {
            const prev = start - centre;
            if (dot(v, v) < 1e-16 or dot(prev, prev) < 1e-16) return 2;
            const turn = std.math.atan2(dot(normal(prev), v), dot(prev, v));
            if (radial) g.angle = @mod(g.angle + std.math.radiansToDegrees(turn) + 180, 360) - 180 else {
                const delta = (a - centre) * scale(@cos(turn)) + normal(a - centre) * scale(@sin(turn));
                a = centre + delta;
                b = centre - delta;
                if (shift) {
                    const mid = map.screen(centre) orelse return 2;
                    const edge = map.screen(a) orelse return 2;
                    const diff = edge.vec() - mid.vec();
                    const snapped = if (@abs(diff[0]) > @abs(diff[1])) V{ diff[0], 0 } else V{ 0, diff[1] };
                    a = map.photo(mid.vec() + snapped, false) orelse return 2;
                    b = map.photo(mid.vec() - snapped, false) orelse return 2;
                }
            }
        },
        .feather => {
            if (!radial) return 2;
            g.feather = std.math.clamp(1 - dot(v, axis) / g.b.x, 0, 1);
        },
    }
    if (!radial and dot(a - b, a - b) < 1e-12) return 2;
    g.a = P.point(a / map.aspect);
    if (!radial) g.b = P.point(b / map.aspect);
    if (radial and @min(g.b.x, g.b.y) < 1e-6) return 2;
    if (!(@abs(g.a.x) <= 16 and @abs(g.a.y) <= 16 and @abs(g.b.x) <= 16 and @abs(g.b.y) <= 16)) return 2;
    out.* = g;
    return 0;
}

const Overlay = struct {
    map: Map,
    layer: *const m.Layer,
    pixels: []f32,
    fn rows(self: *const Overlay, first: usize, end: usize) void {
        @import("geometry.zig").resample(&self.map.plan, self.layer, self.pixels, first, end, self.map.plan.width, .{ 0, 0 });
    }
};

pub export fn sg_masks_overlay(ptr: ?*m.Set, index: usize, view: ?*const View, pixels: ?[*]f32, count: usize) c_int {
    const set = ptr orelse return 1;
    const v = view orelse return 1;
    const data = pixels orelse return 1;
    const map = Map.init(v.*) catch return 2;
    if (set.locked) return 3;
    if (index >= set.masks.len or set.masks[index].unsupported != null or v.orientation != set.orientation or count != map.plan.width * map.plan.height or count > (std.math.maxInt(usize) - @intFromPtr(data)) / 4) return 2;
    // Overlay ignores Amount and Enabled. Prepare only the requested shape,
    // including when its layer has no plane in the render.
    var mask = set.masks[index];
    mask.enabled = true;
    mask.amount = 100;
    var single = m.Set.init(&.{mask}) catch return 2;
    defer single.deinit();
    single.orientation = set.orientation;
    single.brushes = set.brushes;
    if (mask.limit != null) {
        if (index >= set.limits.len) return 2;
        single.limits = set.limits[index..][0..1];
    }
    defer single.limits = &.{}; // borrowed through resampling
    const layer = if (set.frame.width == v.width and set.frame.height == v.height and set.masks[index].active())
        &set.frame.layers[index]
    else blk: {
        single.prepare(v.width, v.height, null) catch return 4;
        break :blk &single.frame.layers[0];
    };
    const job = Overlay{ .map = map, .layer = layer, .pixels = data[0..count] };
    d.strips(&job, map.plan.height, @min(4, map.plan.height), Overlay.rows);
    return 0;
}

test "mask drag and overlay agree on the same pixel after framing and orientation" {
    for ([_]u32{ 1, 3, 6, 8 }) |orientation| for ([_]u32{ 0, 1 }) |kind| {
        const settings = d.Settings{ .crop = .{ 0.13, 0.18, 0.83, 0.89 }, .straighten = 7, .rotation = -2, .turns = 1, .edge = 320, .distortion = -18, .vertical = 8, .upright = .{ 1, 0.03, 0, -0.02, 1, 0, 0.09, 0.14, 1 } };
        const view = View{ .width = 720, .height = 480, .settings = &settings, .orientation = orientation };
        var g = std.mem.zeroes(Gradient);
        g.kind = kind;
        const a = P{ .x = 68.5, .y = 120.5 };
        const b = P{ .x = 140.5, .y = 165.5 };
        try std.testing.expectEqual(0, sg_mask_drag(&view, &g, 0, a, b, true));
        var handles: Handles = undefined;
        try std.testing.expectEqual(0, sg_mask_handles(&view, &g, &handles));
        const pin = if (kind == 1) handles.move else handles.first;
        try std.testing.expectApproxEqAbs(a.x, pin.x, 1e-4);
        try std.testing.expectApproxEqAbs(a.y, pin.y, 1e-4);
        if (kind == 1) try std.testing.expectEqual(g.b.x, g.b.y) else try std.testing.expectApproxEqAbs(a.y, handles.second.y, 1e-4);
        try std.testing.expectEqual(@as(c_int, if (kind == 1) 1 else 2), sg_mask_hit(&view, &g, a, 4));
        const target = P{ .x = 110.5, .y = 110.5 };
        try std.testing.expectEqual(0, sg_mask_drag(&view, &g, 1, handles.move, target, false));
        var settings_with_mask = settings;
        const part = if (kind == 1) m.Component{ .shape = .{ .radial = .{ .centre = @as(@Vector(2, f32), @floatCast(g.a.vec())), .radii = @as(@Vector(2, f32), @floatCast(g.b.vec())) } } } else m.Component{ .shape = .{ .linear = .{ .start = @as(@Vector(2, f32), @floatCast(g.a.vec())), .end = @as(@Vector(2, f32), @floatCast(g.b.vec())) } } };
        var set = try m.Set.init(&.{.{ .components = &.{part}, .edits = .{ .exposure = -1 } }});
        defer set.deinit();
        set.orientation = @intCast(orientation);
        settings_with_mask.masks = &set;
        const dims = try @import("geometry.zig").dimensions(view.width, view.height, settings);
        const plane = try std.testing.allocator.alloc(f32, dims[0] * dims[1]);
        defer std.testing.allocator.free(plane);
        try std.testing.expectEqual(0, sg_masks_overlay(&set, 0, &view, plane.ptr, plane.len));
        const data = try std.testing.allocator.alloc(f32, view.width * view.height * 3);
        defer std.testing.allocator.free(data);
        @memset(data, 0.5);
        var pic = d.Picture{ .pixels = data, .width = view.width, .height = view.height, .full_long_edge = view.width };
        var unedited = pic;
        unedited.pixels = try std.testing.allocator.dupe(f32, data);
        const original = unedited.pixels;
        defer std.testing.allocator.free(original);
        try d.apply(&unedited, settings, std.testing.allocator);
        try d.apply(&pic, settings_with_mask, std.testing.allocator);
        try std.testing.expectApproxEqAbs(@as(f32, if (kind == 1) 1 else 0.4375), plane[110 * dims[0] + 110], 0.0001);
        for (plane, 0..) |weight, i| {
            var expected: [3]f32 = @splat(unedited.pixels[3 * i]);
            @import("rgb_develop.zig").expose(&expected, -weight);
            try std.testing.expectApproxEqAbs(expected[0], data[3 * i], 0.003);
        }
    };
}

test "disabled hard gradient overlay follows a reduced rotated crop to its last partial row" {
    const w = 113;
    const h = 73;
    const part = m.Component{ .shape = .{ .linear = .{ .start = .{ 0.53, 0.1 }, .end = .{ 0.530001, 0.1 } } } };
    var set = try m.Set.init(&.{.{ .enabled = false, .components = &.{part} }});
    defer set.deinit();
    const settings = d.Settings{ .crop = .{ 0.11, 0.15, 0.92, 0.87 }, .straighten = 6, .turns = 1, .edge = 17 };
    const view = View{ .width = w, .height = h, .settings = &settings, .orientation = 1 };
    var data: [w * h][3]f32 = undefined;
    for (&data, 0..) |*rgb, i| rgb.* = @splat(if (i % w < 60) 1 else 0);
    var pic = d.Picture{ .pixels = @ptrCast(&data), .width = w, .height = h, .full_long_edge = w };
    try d.apply(&pic, settings, std.testing.allocator);
    var plane: [17 * 17]f32 = undefined;
    const area = pic.width * pic.height;
    try std.testing.expectEqual(0, sg_masks_overlay(&set, 0, &view, &plane, area));
    for (plane[0..area], data[0..area]) |weight, pixel| try std.testing.expectApproxEqAbs(pixel[0], weight, 0.0001);
}

// The guide is already upright, even for a gradient stored in file coordinates.
pub export fn sg_mask_pick(view: *const View, rgba: [*]const [4]u8, start: P, end: P, result: *[3]f32) bool {
    var upright = view.*;
    upright.orientation = 1;
    if (@max(view.width, view.height) > 65535) return false;
    const map = Map.init(upright) catch return false;
    const a = map.photo(start.vec(), true) orelse return false;
    const b = map.photo(end.vec(), true) orelse return false;
    const guide = @import("mask_range.zig").Guide.init(rgba[0 .. view.width * view.height], @intCast(view.width), @intCast(view.height)) catch return false;
    result.* = guide.pick(@floatCast(a / map.aspect), @floatCast(b / map.aspect)) catch return false;
    return true;
}
