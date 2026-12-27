//! Pull from the upright linear image in one pass. Coordinates are distances
//! from the top left edge. Pixel (0,0) has centre (0.5,0.5).
const std = @import("std");
const render = @import("render.zig");
const develop = @import("develop.zig");
const Picture = develop.Picture;
const Settings = develop.Settings;
pub const Point = @Vector(2, f64);

fn pair(x: f64, y: f64) Point {
    return .{ x, y };
}

fn rotate(p: Point, c: f64, s: f64) Point {
    return pair(c * p[0] - s * p[1], s * p[0] + c * p[1]);
}

const Projection = struct {
    identity: bool,
    centre: Point,
    offset: Point,
    scale: Point,
    cosine: f64,
    sine: f64,
    inverse: [3][3]f64,

    fn init(size: Point, s: Settings) Projection {
        const angle = -s.rotation * std.math.pi / 180;
        // In centred unit coordinates the four corners (u,v) = (+/-1,+/-1)
        // move to (u*(a-k*v), v*(b-l*u)). Choose the homogeneous denominator
        // 1+p*u+q*v to cancel both uv terms, then take the adjugate.
        const k = s.vertical / 300;
        const l = s.horizontal / 300;
        const a = 1 + @abs(k);
        const b = 1 + @abs(l);
        const p = l / b;
        const q = k / a;
        const xx = a - k * q;
        const xy = -k * p;
        const xz = a * p;
        const yx = -l * q;
        const yy = b - l * p;
        const yz = b * q;
        return .{
            .identity = k == 0 and l == 0 and angle == 0 and s.scale == 100 and s.aspect == 0 and s.offset_x == 0 and s.offset_y == 0,
            .centre = size * pair(0.5, 0.5),
            .offset = size * pair(s.offset_x / 100, s.offset_y / 100),
            .scale = pair(100 / s.scale / (1 + @max(0, s.aspect) / 100), 100 / s.scale / (1 + @max(0, -s.aspect) / 100)),
            .cosine = @cos(angle),
            .sine = @sin(angle),
            .inverse = .{
                .{ yy - yz * q, xz * q - xy, xy * yz - xz * yy },
                .{ yz * p - yx, xx - xz * p, xz * yx - xx * yz },
                .{ yx * q - yy * p, xy * p - xx * q, xx * yy - xy * yx },
            },
        };
    }

    fn undo(self: *const Projection, pos: Point, comptime clip: bool) ?Point {
        if (self.identity) return pos - self.centre;
        const r = rotate(pos - self.centre - self.offset, self.cosine, self.sine) * self.scale / self.centre;
        var uvw: [3]f64 = undefined;
        for (self.inverse, &uvw) |row, *v| v.* = row[0] * r[0] + row[1] * r[1] + row[2];
        const u, const v, const w = uvw;
        if ((clip and (@abs(u) > w or @abs(v) > w)) or w <= 0) return null;
        return pair(u / w, v / w) * self.centre;
    }
};

// Store the fractional part separately. Metal cannot retain subpixel
// precision in a float position near the edge of a large sensor.
pub const Tap = extern struct {
    x: u32 = std.math.maxInt(u32),
    y: u32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
};

pub fn tap(pic: Picture, pos: Point) Tap {
    const x = std.math.clamp(pos[0] - 0.5, 0, @as(f64, @floatFromInt(pic.width - 1)));
    const y = std.math.clamp(pos[1] - 0.5, 0, @as(f64, @floatFromInt(pic.height - 1)));
    return .{ .x = @intFromFloat(x), .y = @intFromFloat(y), .dx = @floatCast(x - @floor(x)), .dy = @floatCast(y - @floor(y)) };
}

fn texel(comptime n: usize, source: anytype, i: usize) @Vector(n, f32) {
    if (n == 1) return .{source.coverage(i)};
    return source.pixels[i * 3 ..][0..3].*;
}

fn sample(comptime n: usize, pic: anytype, pos: Point) @Vector(n, f32) {
    const Pixel = @Vector(n, f32);
    const width = if (n == 1) pic.plane.grid.width else pic.width;
    const height = if (n == 1) pic.plane.grid.height else pic.height;
    const x = std.math.clamp(pos[0] - 0.5, 0, @as(f64, @floatFromInt(width - 1)));
    const y = std.math.clamp(pos[1] - 0.5, 0, @as(f64, @floatFromInt(height - 1)));
    const i: usize = @intFromFloat(x);
    const j: usize = @intFromFloat(y);
    const a = j * width + i;
    const b = if (i + 1 < width) a + 1 else a;
    const step = if (j + 1 < height) width else 0;
    const tl: Pixel = texel(n, pic, a);
    const tr: Pixel = texel(n, pic, b);
    const bl: Pixel = texel(n, pic, a + step);
    const br: Pixel = texel(n, pic, b + step);
    const dx: Pixel = @splat(@floatCast(x - @floor(x)));
    const dy: Pixel = @splat(@floatCast(y - @floor(y)));
    const top = tl + (tr - tl) * dx;
    return top + (bl + (br - bl) * dx - top) * dy;
}

const Frame = struct {
    size: Point,
    centre: Point,
    stretch: Point = .{ 1, 1 },
    cosine: f64 = 1,
    sine: f64 = 0,

    fn init(source: Point, s: Settings) Frame {
        if (!framed(s)) return .{ .size = source, .centre = source * pair(0.5, 0.5) };
        const box = render.Bounds{ .left = s.crop[0], .top = s.crop[1], .right = s.crop[2], .bottom = s.crop[3] };
        const w = source[0];
        const h = source[1];
        const rect = render.sg_render_framed_size((box.right - box.left) * w, (box.bottom - box.top) * h);
        const size = pair(rect.width, rect.height);
        if (s.sensor_orientation != 0) {
            const snapped = render.sg_render_framed_region(box, w, h, s.sensor_orientation);
            return .{
                .size = size,
                .centre = pair(snapped.x + snapped.width / 2, snapped.y + snapped.height / 2),
                .stretch = pair(snapped.width, snapped.height) / size,
            };
        }
        const angle = s.straighten * std.math.pi / 180;
        return .{
            .size = size,
            .centre = pair((box.left + box.right) * w / 2, (box.top + box.bottom) * h / 2),
            .cosine = @cos(angle),
            .sine = @sin(angle),
        };
    }

    /// A direction in the crop, seen in the turned photo it was taken from.
    fn direction(self: Frame, v: Point, turns: u32) Point {
        return turned(rotate(turned(v, 4 - turns % 4) * self.stretch, self.cosine, self.sine), turns);
    }
};

/// Clockwise quarter turns around the origin.
fn turned(p: Point, turns: u32) Point {
    return switch (turns % 4) {
        0 => p,
        1 => pair(-p[1], p[0]),
        2 => -p,
        else => pair(p[1], -p[0]),
    };
}

pub const Plan = struct {
    projection: Projection,
    // The top left of the crop and its axes in the photo after
    // Transform and quarter turns. Every crop comes after Transform, as in Lightroom.
    origin: Point,
    across: Point,
    down: Point,
    size: Point,
    width: usize,
    height: usize,
    step: Point,
    turns: u32,
    distortion: f64,
    centre: Point,
    inv_radius: f64,
    grain_edge: usize,

    pub fn init(w: usize, h: usize, s: Settings) !Plan {
        if (w == 0 or h == 0 or w > std.math.maxInt(u32) or h > std.math.maxInt(u32)) return error.InvalidPicture;
        const l, const t, const r, const b = s.crop;
        if (!(0 <= l and l < r and r <= 1 and 0 <= t and t < b and b <= 1 and
            @abs(s.straighten) <= 45 and s.crop_ratio >= 0 and std.math.isFinite(s.crop_ratio) and
            s.centre_x >= 0 and s.centre_x <= 1 and s.centre_y >= 0 and s.centre_y <= 1 and
            @abs(s.vertical) <= 100 and @abs(s.horizontal) <= 100 and @abs(s.rotation) <= 10 and
            s.scale >= 50 and s.scale <= 150 and @abs(s.aspect) <= 100 and @abs(s.offset_x) <= 100 and
            @abs(s.offset_y) <= 100 and @abs(s.distortion) <= 100)) return error.InvalidPicture;
        switch (s.sensor_orientation) {
            0 => {},
            1, 3, 6, 8 => if (s.straighten != 0) return error.InvalidPicture,
            else => return error.InvalidPicture,
        }
        const source = pair(@floatFromInt(w), @floatFromInt(h));
        const frame = Frame.init(source, s);
        const size = if (s.turns % 2 == 0) frame.size else pair(frame.size[1], frame.size[0]);
        var crop = render.Rect{ .x = 0, .y = 0, .width = size[0], .height = size[1] };
        if (!framed(s) and s.crop_ratio > 0) {
            const extent = crop;
            if (render.sg_render_crop(&extent, s.crop_ratio, s.centre_x, s.centre_y, &crop) != 0 or
                crop.width < 1 or crop.height < 1) return error.InvalidPicture;
        }
        const edge = @max(crop.width, crop.height);
        // Use unsnapped fractions for the aspect of an enlarged crop.
        const fraction = @max(r - l, b - t);
        const bounds = source * pair((r - l) / fraction, (b - t) / fraction);
        const extent = if (framed(s)) @max(bounds[0], bounds[1]) else edge;
        const requested: f64 = @floatFromInt(s.edge);
        // Draw fine grain at the requested size, within the original
        // canvas. A zero edge always means the native crop, also at 1:1.
        const enlarge = s.grain > 0 and requested > edge and fraction < 1;
        const limit = if (enlarge) @min(requested, extent) else requested;
        const resize = enlarge or (limit > 0 and limit < edge);
        const aspect = if (!enlarge) pair(crop.width, crop.height) else if (s.turns % 2 == 0) bounds else pair(bounds[1], bounds[0]);
        const longest = @max(aspect[0], aspect[1]);
        const width = @max(1, if (resize) @round(aspect[0] * limit / longest) else @ceil(crop.width - 1e-9));
        const height = @max(1, if (resize) @round(aspect[1] * limit / longest) else @ceil(crop.height - 1e-9));
        const centre = source * pair(0.5, 0.5);
        const whole = if (s.turns % 2 == 0) source else pair(source[1], source[0]);
        const corner = pair(crop.x, size[1] - crop.y - crop.height) - size * pair(0.5, 0.5);
        return .{
            // Cell spacing follows the delivery. The uncropped native edge
            // still calibrates strength independently of this geometry.
            .grain_edge = @intFromFloat(@max(width, height)),
            .projection = Projection.init(whole, s),
            .origin = whole * pair(0.5, 0.5) + turned(frame.centre - centre, s.turns) + frame.direction(corner, s.turns),
            .across = frame.direction(pair(1, 0), s.turns),
            .down = frame.direction(pair(0, 1), s.turns),
            .size = pair(crop.width, crop.height),
            .width = @intFromFloat(width),
            .height = @intFromFloat(height),
            .step = if (resize) pair(crop.width / width, crop.height / height) else pair(1, 1),
            .turns = s.turns,
            .distortion = s.distortion / 180,
            .centre = centre,
            .inv_radius = 1 / @sqrt(@reduce(.Add, centre * centre)),
        };
    }

    // Handles can lie outside the crop. Keep the same inverse projection
    // for samples and handle drags, clipping only actual output pixels.
    pub fn sourcePoint(self: *const Plan, x: f64, y: f64, comptime clip: bool) ?Point {
        const shown = self.origin + self.across * pair(x, x) + self.down * pair(y, y);
        const projected = self.projection.undo(shown, clip) orelse return null;
        var src = self.centre + turned(projected, 4 - self.turns % 4);
        if (self.distortion != 0) {
            const delta = src - self.centre;
            const r = @min(1, @sqrt(@reduce(.Add, delta * delta)) * self.inv_radius);
            const k = self.distortion * (1 - r) * (1 - r) * (1 + 2 * r);
            src += delta * pair(k, k);
            if (clip and @reduce(.Or, @abs(src - self.centre) > self.centre)) return null;
        }
        return src;
    }
};

fn framed(s: Settings) bool {
    return s.sensor_orientation != 0 or s.straighten != 0 or
        !std.mem.eql(f64, &s.crop, &(Settings{}).crop);
}

pub fn dimensions(w: usize, h: usize, s: Settings) ![2]usize {
    const plan = try Plan.init(w, h, s);
    return .{ plan.width, plan.height };
}

const Job = struct {
    source: Picture,
    plan: Plan,

    fn rows(self: *const Job, dst: *Picture, first: usize, end: usize) void {
        const p = &self.plan;
        resample(p, self.source, dst.pixels, first, end, dst.width, dst.origin);
    }
};

pub fn resample(p: *const Plan, source: anytype, pixels: []f32, first: usize, end: usize, width: usize, origin: [2]usize) void {
    const n = if (@TypeOf(source) == Picture) 3 else 1;
    const Pixel = @Vector(n, f32);
    // Average a grid of bilinear samples over the footprint when
    // reducing. At 2:1 a single centre sample covers all four sites.
    const nx: usize = @intFromFloat(@ceil(@min(p.step[0], p.size[0]) * 0.5));
    const ny: usize = @intFromFloat(@ceil(@min(p.step[1], p.size[1]) * 0.5));
    const dx = p.step[0] / @as(f64, @floatFromInt(nx));
    const dy = p.step[1] / @as(f64, @floatFromInt(ny));
    const weight: Pixel = @splat(1 / @as(f32, @floatFromInt(nx * ny)));
    for (first..end) |y| {
        const top = p.size[1] - @as(f64, @floatFromInt(p.height - y - origin[1])) * p.step[1];
        for (0..width) |x| {
            const left = @as(f64, @floatFromInt(x + origin[0])) * p.step[0];
            var sum: Pixel = @splat(0);
            for (0..ny) |j| {
                const v = @max(0.5, top + (@as(f64, @floatFromInt(j)) + 0.5) * dy);
                for (0..nx) |i| {
                    const u = @min(p.size[0] - 0.5, left + (@as(f64, @floatFromInt(i)) + 0.5) * dx);
                    const pos = p.sourcePoint(u, v, true) orelse continue;
                    const start: Point = if (n == 3) pair(@floatFromInt(source.origin[0]), @floatFromInt(source.origin[1])) else @splat(0);
                    sum += sample(n, source, pos - start);
                }
            }
            pixels[(y * width + x) * n ..][0..n].* = sum * weight;
        }
    }
}

pub fn project(src: Picture, dst: *Picture, plan: Plan) !void {
    const job = Job{ .source = src, .plan = plan };
    try develop.parallel(dst, &job, Job.rows);
}

pub fn unchanged(w: usize, h: usize, s: Settings) bool {
    return !framed(s) and s.crop_ratio == 0 and s.turns % 4 == 0 and s.distortion == 0 and
        s.rotation == 0 and s.scale == 100 and s.aspect == 0 and s.offset_x == 0 and s.offset_y == 0 and
        s.vertical == 0 and s.horizontal == 0 and (s.edge == 0 or s.edge >= @max(w, h));
}

pub fn apply(pic: *Picture, s: Settings, scratch: std.mem.Allocator) !void {
    if (unchanged(pic.width, pic.height, s)) return;
    if (pic.full_long_edge > std.math.maxInt(u32)) return error.InvalidPicture;
    const plan = try Plan.init(pic.width, pic.height, s);
    const data = try scratch.alloc(f32, plan.width * plan.height * 3);
    defer scratch.free(data);
    var dst = Picture{
        .pixels = data,
        .width = plan.width,
        .grain_edge = plan.grain_edge,
        .height = plan.height,
        .full_long_edge = pic.full_long_edge,
    };
    try project(pic.*, &dst, plan);
    dst.pixels = pic.pixels[0..data.len];
    @memcpy(dst.pixels, data);
    pic.* = dst;
}

test "straightened crop, half turn, Transform, distortion and resize stay registered" {
    const allocator = std.testing.allocator;
    const data = try allocator.alloc(f32, 1201 * 801 * 3);
    defer allocator.free(data);
    for (0..1201 * 801) |i| {
        data[3 * i ..][0..3].* = .{ @floatFromInt(i % 1201), @floatFromInt(i / 1201), 1 };
    }
    var picture = Picture{ .pixels = data, .width = 1201, .height = 801, .full_long_edge = 1201 };
    try apply(&picture, .{
        .crop = .{ 0.073, 0.195, 0.831, 0.904 },
        .straighten = -4.25,
        .turns = 2,
        .vertical = 70,
        .horizontal = -30,
        .rotation = 6,
        .aspect = -15,
        .scale = 115,
        .offset_x = 3,
        .offset_y = -4,
        .distortion = 55,
        .edge = 512,
    }, allocator);
    try std.testing.expectEqual(512, picture.width);
    try std.testing.expectEqual(320, picture.height);
    // Worked out separately: crop, half turn, inverse of Transform, then distortion.
    for ([_]usize{ 10260, 82176, 148942 }, [_][2]f32{ .{ 884.135, 627.248 }, .{ 504.977, 507.369 }, .{ 192.391, 375.922 } }) |i, expected| {
        for (expected, data[3 * i ..][0..2]) |v, got| try std.testing.expectApproxEqAbs(v, got, 0.5);
    }
}

test "ratio crop follows clockwise turns and samples extended linear pixels" {
    for ([_]u32{ 0, 1, 2, 3 }, [_][4]f32{ .{ 1, 2, 5, 6 }, .{ 5, 1, 6, 2 }, .{ 4, 3, 0, -1 }, .{ 0, 4, -1, 3 } }) |turns, expected| {
        var pixels: [24]f32 = undefined;
        for (0..8) |i| @memset(pixels[3 * i ..][0..3], @as(f32, @floatFromInt(i)) - 1);
        var pic = Picture{ .pixels = &pixels, .width = 4, .height = 2, .full_long_edge = 8 };
        try apply(&pic, .{ .turns = turns, .crop_ratio = 1, .centre_x = 1, .centre_y = 1 }, std.testing.allocator);
        try std.testing.expectEqual(8, pic.full_long_edge);
        for (expected, 0..) |v, i| try std.testing.expectEqual(v, pic.pixels[3 * i]);
    }
}

test "resizing a landscape or portrait covers both edges without an extra row or column" {
    for ([_]u32{ 0, 1 }) |turns| {
        var pixels: [12 * 8 * 3]f32 = undefined;
        for (0..12 * 8) |i| @memset(pixels[3 * i ..][0..3], @as(f32, @floatFromInt(i / 12)));
        var pic = Picture{ .pixels = &pixels, .width = 12, .height = 8, .full_long_edge = 12 };
        try apply(&pic, .{ .turns = turns, .edge = 8 }, std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 40), pic.width * pic.height);
        const first = pic.pixels[0];
        const last = pic.pixels[3 * 39];
        try std.testing.expectApproxEqAbs(@as(f32, 0.3), @min(first, last), 0.0001);
        try std.testing.expectApproxEqAbs(@as(f32, 6.7), @max(first, last), 0.0001);
    }
}
