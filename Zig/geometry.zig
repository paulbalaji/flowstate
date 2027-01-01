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

const perspective = @import("perspective.zig");
const Matrix = perspective.Matrix;
const product = perspective.product;

fn neutral(s: Settings) bool {
    return s.vertical == 0 and s.horizontal == 0 and s.rotation == 0 and s.aspect == 0 and s.scale == 100 and s.offset_x == 0 and s.offset_y == 0;
}

// Manual adjustments are relative to the turned frame.
fn manual(size: Point, s: Settings) Matrix {
    if (neutral(s)) return perspective.translate(-size * pair(0.5, 0.5));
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
    const centre = size * pair(0.5, 0.5);
    const offset = size * pair(s.offset_x / 100, s.offset_y / 100);
    const scale = pair(100 / s.scale / (1 + @max(0, s.aspect) / 100), 100 / s.scale / (1 + @max(0, -s.aspect) / 100)) / centre;
    const rotation = perspective.affine(rotate(.{ 1, 0 }, @cos(angle), @sin(angle)) * scale, rotate(.{ 0, 1 }, @cos(angle), @sin(angle)) * scale, .{ 0, 0 });
    const inverse = perspective.inverse(.{ xx, xy, xz, yx, yy, yz, p, q, 1 }) orelse unreachable;
    return product(perspective.scale(centre[0], centre[1]), product(inverse, product(rotation, perspective.translate(-centre - offset))));
}

// Bound the radial map along each axis. Outward displacement is greatest on
// the centre line at a given x or y. Inside that box all four edges are safe.
fn safeRadius(radius: f64, diagonal: f64, distortion: f64) f64 {
    if (distortion <= 0) return radius;
    var lo: f64 = 0;
    var hi = radius;
    for (0..40) |_| {
        const d = (lo + hi) / 2;
        const r = d / diagonal;
        if (d * (1 + distortion * (1 - r) * (1 - r) * (1 + 2 * r)) <= radius) lo = d else hi = d;
    }
    return lo;
}

fn fits(m: Matrix, extent: Point, centre: Point, safe: Point) bool {
    for ([_]f64{ 0, extent[0] }) |x| {
        for ([_]f64{ 0, extent[1] }) |y| {
            if (m[6] * x + m[7] * y + m[8] <= 0) return false;
            const pt = perspective.map(&m, .{ x, y });
            if (@reduce(.Or, @abs(pt - centre) > safe + pair(1e-7, 1e-7))) return false;
        }
    }
    return true;
}

/// Transfers pass the turned dimensions. Check the same frame as Develop,
/// refusing any extra zoom needed to cover its corners.
pub export fn sg_manual_fits(width: f64, height: f64, settings: *const Settings) bool {
    if (!(width > 0 and height > 0)) return false;
    // At 100 and above Scale acts on the whole turned photo, before cropping.
    if (settings.scale >= 100) {
        const size = pair(width, height);
        return fits(manual(size, settings.*), size, .{ 0, 0 }, size * pair(0.5, 0.5));
    }
    const source = if (settings.turns % 2 == 0) pair(width, height) else pair(height, width);
    _ = Plan.make(source, settings.*, .check) catch return false;
    return true;
}

const Coverage = enum { check, trim };

// The preimage of the safe box is convex. Fit the requested aspect inside
// it once per plan, keeping the requested centre whenever possible.
fn constrain(m: Matrix, extent: Point, centre: Point, safe: Point, coverage: Coverage) !Matrix {
    if (fits(m, extent, centre, safe)) return m;
    if (coverage == .check) return error.InvalidPicture;
    const mid = extent * pair(0.5, 0.5);
    var anchor = mid;
    if (!fits(product(m, perspective.translate(mid)), .{ 0, 0 }, centre, safe * pair(0.9, 0.9))) {
        const forward = perspective.inverse(m) orelse return error.InvalidPicture;
        anchor = perspective.map(&forward, centre);
    }
    var lo: f64 = 0;
    var hi: f64 = 1;
    var best: Matrix = undefined;
    for (0..32) |_| {
        const k = (lo + hi) / 2;
        const candidate = product(m, perspective.affine(.{ k, 0 }, .{ 0, k }, anchor - mid * pair(k, k)));
        if (fits(candidate, extent, centre, safe)) {
            best = candidate;
            lo = k;
        } else hi = k;
    }
    if (lo == 0) return error.InvalidPicture;
    return best;
}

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
    inverse: Matrix,
    size: Point,
    width: usize,
    height: usize,
    step: Point,
    distortion: f64,
    centre: Point,
    inv_radius: f64,
    grain_edge: usize,

    pub fn init(w: usize, h: usize, s: Settings) !Plan {
        return make(pair(@floatFromInt(w), @floatFromInt(h)), s, .trim);
    }

    fn make(source: Point, s: Settings, coverage: Coverage) !Plan {
        inline for (0..2) |i| if (!(source[i] >= 1 and source[i] <= std.math.maxInt(u32))) return error.InvalidPicture;
        const l, const t, const r, const b = s.crop;
        if (!(0 <= l and l < r and r <= 1 and 0 <= t and t < b and b <= 1 and
            @abs(s.straighten) <= 45 and s.crop_ratio >= 0 and std.math.isFinite(s.crop_ratio) and
            s.centre_x >= 0 and s.centre_x <= 1 and s.centre_y >= 0 and s.centre_y <= 1 and
            @abs(s.vertical) <= 100 and @abs(s.horizontal) <= 100 and @abs(s.rotation) <= 10 and
            s.scale >= 50 and s.scale <= 150 and @abs(s.aspect) <= 100 and @abs(s.offset_x) <= 100 and
            @abs(s.offset_y) <= 100 and @abs(s.distortion) <= 100)) return error.InvalidPicture;
        switch (s.sensor_orientation) {
            0 => {},
            1...8 => if (s.straighten != 0) return error.InvalidPicture,
            else => return error.InvalidPicture,
        }
        const guided = !std.mem.eql(f64, &s.upright, &perspective.identity);
        if (guided and !perspective.valid(s.upright)) return error.InvalidPicture;
        const frame = Frame.init(source, s);
        const size = if (s.turns % 2 == 0) frame.size else pair(frame.size[1], frame.size[0]);
        const crop = try cropped(size, s);
        const edge = @max(crop.width, crop.height);
        // Use unsnapped fractions for the aspect of an enlarged crop.
        const fraction = @max(r - l, b - t);
        const bounds = source * pair((r - l) / fraction, (b - t) / fraction);
        const extent = if (framed(s)) @max(bounds[0], bounds[1]) else edge;
        const requested: f64 = @floatFromInt(s.edge);
        // Draw fine grain at the requested size, within the original
        // canvas. A zero edge always means the native crop, also at 1:1.
        const enlarge = @import("grain.zig").on(s) and requested > edge and fraction < 1;
        const limit = if (enlarge) @min(requested, extent) else requested;
        const resize = enlarge or (limit > 0 and limit < edge);
        const aspect = if (!enlarge) pair(crop.width, crop.height) else if (s.turns % 2 == 0) bounds else pair(bounds[1], bounds[0]);
        const longest = @max(aspect[0], aspect[1]);
        const width = @max(1, if (resize) @round(aspect[0] * limit / longest) else @ceil(crop.width - 1e-9));
        const height = @max(1, if (resize) @round(aspect[1] * limit / longest) else @ceil(crop.height - 1e-9));
        const centre = source * pair(0.5, 0.5);
        const diagonal = @sqrt(@reduce(.Add, centre * centre));
        const distortion = s.distortion / 180;
        const safe = pair(safeRadius(centre[0], diagonal, distortion), safeRadius(centre[1], diagonal, distortion));
        // Correct the whole turned photo once. A crop then selects the
        // same pixels as the unframed view, even with manual offsets.
        const whole = if (s.turns % 2 == 0) source else pair(source[1], source[0]);
        const back = 4 - s.turns % 4;
        const unturn = perspective.affine(turned(.{ 1, 0 }, back), turned(.{ 0, 1 }, back), centre);
        // A saved Scale below 100 can only zoom out inside an inset crop.
        // Fit Transform first, then use the available border around the crop.
        var base = s;
        base.scale = @max(100, s.scale);
        const adjusted = product(unturn, manual(whole, base));
        const corner = pair(crop.x, size[1] - crop.y - crop.height) - size * pair(0.5, 0.5);
        const zoom: f64 = 100 / @as(f64, @min(100, s.scale));
        const offset = turned(frame.centre - centre, s.turns) + frame.direction(corner, s.turns);
        const origin = whole * pair(0.5, 0.5) + offset * pair(zoom, zoom);
        const framing = perspective.affine(frame.direction(.{ zoom, 0 }, s.turns), frame.direction(.{ 0, zoom }, s.turns), origin);
        const lens = try constrain(perspective.identity, source, centre, safe, .trim);
        const upright = if (guided) try constrain(product(perspective.scale(source[0], source[1]), product(perspective.inverse(s.upright).?, perspective.scale(1 / source[0], 1 / source[1]))), source, centre, centre, .trim) else perspective.identity;
        const corrected = try constrain(product(upright, adjusted), whole, centre, centre, coverage);
        const framed_map = try constrain(product(corrected, framing), pair(crop.width, crop.height), centre, centre, coverage);
        return .{
            .inverse = product(lens, framed_map),
            // Cell spacing follows the delivery. The uncropped native edge
            // still calibrates strength independently of this geometry.
            .grain_edge = @intFromFloat(@max(width, height)),
            .size = pair(crop.width, crop.height),
            .width = @intFromFloat(width),
            .height = @intFromFloat(height),
            .step = if (resize) pair(crop.width / width, crop.height / height) else pair(1, 1),
            .distortion = distortion,
            .centre = centre,
            .inv_radius = 1 / diagonal,
        };
    }

    // Where a point of the finished picture lies in the source. Null means an
    // empty corner.
    pub fn place(self: *const Plan, x: f64, y: f64) ?Point {
        return self.sourcePoint(x, y, true);
    }

    // Handles can lie outside the crop. Only actual output pixels are clipped.
    pub fn sourcePoint(self: *const Plan, x: f64, y: f64, comptime clip: bool) ?Point {
        var src = perspective.map(&self.inverse, pair(x, y));
        if (self.distortion != 0) {
            const delta = src - self.centre;
            const r = @min(1, @sqrt(@reduce(.Add, delta * delta)) * self.inv_radius);
            const k = self.distortion * (1 - r) * (1 - r) * (1 + 2 * r);
            src += delta * pair(k, k);
            if (clip and @reduce(.Or, @abs(src - self.centre) > self.centre + pair(1e-6, 1e-6))) return null;
        }
        return src;
    }
};

fn cropped(size: Point, s: Settings) !render.Rect {
    var crop = render.Rect{ .x = 0, .y = 0, .width = size[0], .height = size[1] };
    if (framed(s) or s.crop_ratio <= 0) return crop;
    const extent = crop;
    if (render.sg_render_crop(&extent, s.crop_ratio, s.centre_x, s.centre_y, &crop) != 0 or
        crop.width < 1 or crop.height < 1) return error.InvalidPicture;
    return crop;
}

/// Whether the picture that rendering version `version` drew shows another part of
/// the original now, by more than a pixel. Transform moved the photo inside its crop
/// up to version 3, and left empty edges up to version 4.
pub fn moved(w: usize, h: usize, s: Settings, version: u32) !bool {
    if (version > 4 or (neutral(s) and s.distortion <= 0)) return false;
    const plan = try Plan.init(w, h, s);
    const source = pair(@floatFromInt(w), @floatFromInt(h));
    const centre = source * pair(0.5, 0.5);
    const frame = Frame.init(source, s);
    const back = 4 - s.turns % 4;
    const size = if (s.turns % 2 == 0) frame.size else pair(frame.size[1], frame.size[0]);
    const crop = try cropped(size, s);
    const corner = pair(crop.x, size[1] - crop.y - crop.height);
    const across = frame.direction(.{ 1, 0 }, s.turns);
    const down = frame.direction(.{ 0, 1 }, s.turns);
    // Up to version 3 nothing outside the crop could fill its edges.
    const inside = product(manual(size, s), perspective.translate(corner));
    if (version <= 3 and !fits(inside, .{ crop.width, crop.height }, .{ 0, 0 }, size * pair(0.5, 0.5) + pair(1, 1))) return true;
    const before = if (version <= 3)
        product(perspective.affine(turned(across, back), turned(down, back), frame.centre), inside)
    else before: {
        const whole = if (s.turns % 2 == 0) source else pair(source[1], source[0]);
        const origin = whole * pair(0.5, 0.5) + turned(frame.centre - centre, s.turns) + frame.direction(corner - size * pair(0.5, 0.5), s.turns);
        const unturn = perspective.affine(turned(.{ 1, 0 }, back), turned(.{ 0, 1 }, back), centre);
        break :before product(unturn, product(manual(whole, s), perspective.affine(across, down, origin)));
    };
    for ([_]f64{ 0, crop.width }) |x| {
        for ([_]f64{ 0, crop.height }) |y| {
            const apart = perspective.map(&before, .{ x, y }) - perspective.map(&plan.inverse, .{ x, y });
            if (!@reduce(.And, @abs(apart) <= pair(1, 1))) return true;
        }
    }
    return false;
}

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
    return std.mem.eql(f64, &s.upright, &perspective.identity) and !framed(s) and s.crop_ratio == 0 and s.turns % 4 == 0 and s.distortion == 0 and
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

test "inset zoom checks the four corners of the turned crop" {
    for (0..4) |turn| {
        const w: f64, const h: f64 = if (turn % 2 == 0) .{ 1800, 1200 } else .{ 1200, 1800 };
        var s = Settings{ .turns = @intCast(turn), .scale = 90, .crop = .{ 0.25, 0.25, 0.75, 0.75 } };
        try std.testing.expect(sg_manual_fits(w, h, &s));
        const plan = try Plan.init(1800, 1200, s);
        const corner = perspective.map(&plan.inverse, .{ 0, 0 });
        try std.testing.expectApproxEqAbs(500, @abs(corner[0] - 900), 1e-5);
        try std.testing.expectApproxEqAbs(1000.0 / 3.0, @abs(corner[1] - 600), 1e-5);
        s.crop = .{ 0.04, 0.25, 0.54, 0.75 };
        try std.testing.expect(!sg_manual_fits(w, h, &s));
        s.crop = .{ 0.1, 0.1, 0.9, 0.9 };
        s.straighten = 8;
        try std.testing.expect(!sg_manual_fits(w, h, &s));
        s.crop = .{ 0, 0, 1, 1 };
        s.straighten = 0;
        try std.testing.expect(!sg_manual_fits(w, h, &s));
    }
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
    // Reference grid for a crop after Transform. Invert the measured radial displacement,
    // scale the radius by 0.85960038 (short edge bound), then apply the displacement.
    for ([_]usize{ 10260, 82176, 148942 }, [_][2]f32{ .{ 849.609, 599.635 }, .{ 518.008, 492.645 }, .{ 240.203, 378.746 } }) |i, expected| {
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

test "the entire delivered frame has source pixels even with extreme combined corrections" {
    const allocator = std.testing.allocator;
    const data = try allocator.alloc(f32, 121 * 83 * 3);
    defer allocator.free(data);
    for (0..4) |turns| {
        for ([_]f32{ -100, 0, 100 }) |vertical| {
            for ([_]f32{ -100, 100 }) |horizontal| {
                @memset(data, 1);
                var pic = Picture{ .pixels = data, .width = 121, .height = 83, .full_long_edge = 121 };
                try apply(&pic, .{
                    .vertical = vertical,
                    .horizontal = horizontal,
                    .turns = @intCast(turns),
                    .distortion = 100,
                    .straighten = 38,
                    .rotation = -9,
                    .scale = 50,
                    .upright = .{ 1, 0.09, 0.05, 0.05, 1, -0.15, -0.23, 0.47, 1 },
                    .crop = .{ 0.04, 0.13, 0.97, 0.985 },
                }, allocator);
                for (pic.pixels) |sampled| try std.testing.expectEqual(1, sampled);
            }
        }
    }
}
