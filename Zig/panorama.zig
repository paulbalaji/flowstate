//! Joins overlapping photos into one wide camera frame. The photos are matched,
//! lit and cut on small pictures. The full-size merge repeats that plan and
//! only ever holds one photo.
const std = @import("std");
const align_ = @import("panorama_align.zig");
const seams = @import("panorama_seams.zig");
const sift = @import("sift.zig");
const perspective = @import("perspective.zig");
const develop = @import("raw_develop.zig");
const headroom = @import("profile_headroom.zig");
const strips = @import("develop.zig").strips;
const Prepared = develop.Prepared;
const Matrix = perspective.Matrix;
const Vec = align_.Vec;
pub const RGB = @Vector(3, f32);

/// Long edge of the pictures that everything is measured on.
const proof = 768;
pub const most = 32;
pub const Cancelled = ?*const fn () callconv(.c) bool;

pub const Status = enum(c_int) {
    ok = 0,
    invalid = 1,
    cancelled = 2,
    /// `photo` shows too little of what the others show.
    alone = 3,
    /// The photos go too far around, or up to the zenith.
    round = 4,
    memory = 5,
    /// More light than one file can hold.
    light = 6,
    size = 7,
    disk = 8,
};

fn number(n: anytype) f64 {
    return @floatFromInt(n);
}

fn float(n: anytype) f32 {
    return @floatFromInt(n);
}

pub const Source = struct {
    /// Upright linear camera values, 0 to 1.
    small: []RGB = &.{},
    width: usize = 0,
    height: usize = 0,
    full: [2]usize = .{ 0, 0 },
    /// Light the camera let in, from the exposure settings. 0 when unknown.
    exposure: f64 = 0,
    focal: ?f64 = null,
    features: sift.Features = .{ .points = &.{}, .descriptors = &.{} },
    uprights: [][2][2]f64 = &.{},
    camera: align_.Camera = .{ .focal = 1 },
    gain: f32 = 1,

    pub fn photo(self: *const Source) align_.Photo {
        return .{ .features = self.features, .width = self.width, .height = self.height, .focal = self.focal };
    }

    /// From a ray of the panorama to a pixel of this photo at the given size.
    pub fn view(self: *const Source, w: usize, h: usize) Matrix {
        const f = self.camera.focal * number(w) / number(self.width);
        const k = Matrix{ f, 0, (number(w) - 1) / 2, 0, f, (number(h) - 1) / 2, 0, 0, 1 };
        return perspective.product(k, align_.transpose(self.camera.turn));
    }
};

/// The panorama as a sphere rolled out. One pixel is `1 / scale` radians, twice
/// as much as in a proof.
pub const Canvas = struct {
    scale: f64,
    left: f64,
    top: f64,
    width: usize,
    height: usize,

    pub fn ray(self: Canvas, x: f64, y: f64) Vec {
        const across = (self.left + x) / self.scale;
        const down = (self.top + y) / self.scale;
        return .{ @sin(across) * @cos(down), @sin(down), @cos(across) * @cos(down) };
    }

    /// The part of the canvas that holds this photo: left, top, right, bottom.
    pub fn bounds(self: Canvas, s: *const Source) [4]usize {
        const reach = extent(s).?;
        const corner = @Vector(2, f64){ self.left, self.top };
        const size = @Vector(2, f64){ number(self.width), number(self.height) };
        const by: @Vector(2, f64) = @splat(self.scale);
        const low = std.math.clamp(@floor(reach[0] * by - corner), @as(@Vector(2, f64), @splat(0)), size);
        const high = std.math.clamp(@ceil(reach[1] * by - corner) + @as(@Vector(2, f64), @splat(1)), low, size);
        return .{ @intFromFloat(low[0]), @intFromFloat(low[1]), @intFromFloat(high[0]), @intFromFloat(high[1]) };
    }
};

pub const Panorama = struct {
    arena: std.heap.ArenaAllocator,
    lock: std.atomic.Mutex = .unlocked,
    sources: []Source,
    /// The first photo as a small frame. Its camera and white balance develop the result.
    donor: ?*Prepared = null,
    canvas: Canvas = undefined,
    /// Which photo every canvas pixel comes from.
    owners: []u8 = &.{},
    /// One per photo, for the canvas before it was cropped by `crop`.
    lights: []seams.Light = &.{},
    crop: [2]f64 = .{ 0, 0 },
    shade: f64 = 0,
    /// Stops the values are held down so that the brightest photo keeps its highlights.
    headroom: f64 = 0,
    size: [2]usize = .{ 0, 0 },

    fn deinit(self: *Panorama) void {
        if (self.donor) |d| develop.sg_raw_release(d);
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }

    fn add(self: *Panorama, index: usize, frame: *const Prepared, full: [2]usize, exposure: f64, focal35: f64) !void {
        const scale = @min(1, number(proof) / number(@max(frame.width, frame.height)));
        const w: usize = @round(number(frame.width) * scale);
        const h: usize = @round(number(frame.height) * scale);
        var reduced: ?*Prepared = null;
        if (develop.sg_raw_reduce(frame, w, h, &reduced) != 0) return error.OutOfMemory;
        defer if (self.donor != reduced) develop.sg_raw_release(reduced);
        const small = reduced.?;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        const pixels = try temporary.alloc(RGB, w * h);
        for (0..h) |y| for (0..w) |x| {
            const v: RGB = small.colour.averages[small.sensorIndex(x, y)];
            pixels[y * w + x] = @max(v / @as(RGB, @splat(65535)), @as(RGB, @splat(0)));
        };
        const grey = try temporary.alloc(f32, w * h);
        for (grey, pixels) |*g, p| g.* = @reduce(.Add, p) / 3;
        const sorted = try temporary.dupe(f32, grey);
        std.mem.sortUnstable(f32, sorted, {}, std.sort.asc(f32));
        const white = @max(1e-4, sorted[sorted.len * 98 / 100]);
        for (grey) |*g| g.* = @min(255, @round(@sqrt(g.* / white) * 220));
        const found = try sift.detect(temporary, grey, w, h, 1400, 0.012);
        const edges = try uprights(temporary, grey, w, h);
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        const keep = self.arena.allocator();
        self.sources[index] = .{
            .small = try keep.dupe(RGB, pixels),
            .width = w,
            .height = h,
            .full = full,
            .exposure = exposure,
            .focal = if (focal35 > 0) focal35 / @sqrt(24.0 * 24 + 36 * 36) * @sqrt(number(w * w + h * h)) else null,
            .features = .{ .points = try keep.dupe(sift.Feature, found.points), .descriptors = try keep.dupe(sift.Descriptor, found.descriptors) },
            .uprights = try keep.dupe([2][2]f64, edges),
        };
        if (index == 0) self.donor = small;
    }

    // Upright edges are found at half the size, back in proof pixels.
    fn uprights(allocator: std.mem.Allocator, grey: []const f32, w: usize, h: usize) ![][2][2]f64 {
        const cols = w / 2;
        const lines = h / 2;
        const half = try allocator.alloc(u8, cols * lines);
        for (0..lines) |y| for (0..cols) |x| {
            const k = 2 * y * w + 2 * x;
            half[y * cols + x] = @round((grey[k] + grey[k + 1] + grey[k + w] + grey[k + w + 1]) / 4);
        };
        const found = try @import("auto_perspective.zig").uprights(allocator, half, cols, lines);
        for (found) |*line| for (line) |*point| for (point) |*v| {
            v.* = v.* * 2 + 0.5;
        };
        return found;
    }

    fn solve(self: *Panorama, cancelled: Cancelled, photo: *usize) !Status {
        const keep = self.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        const photos = try temporary.alloc(align_.Photo, self.sources.len);
        const known = for (self.sources) |s| {
            if (s.focal == null) break false;
        } else true;
        for (photos, self.sources) |*p, *s| {
            if (s.small.len == 0) return .invalid;
            if (!known) s.focal = null;
            p.* = s.photo();
        }
        const cameras = switch (try align_.solve(temporary, photos, cancelled)) {
            .alone => |i| {
                photo.* = i;
                return .alone;
            },
            .cameras => |c| c,
        };
        var edges: std.ArrayList(align_.Edge) = .empty;
        for (self.sources, photos, cameras) |s, p, c| for (s.uprights) |line| {
            try edges.append(temporary, .{
                align_.times(c.turn, p.ray(line[0][0], line[0][1], c.focal)),
                align_.times(c.turn, p.ray(line[1][0], line[1][1], c.focal)),
            });
        };
        try align_.level(temporary, cameras, edges.items);
        for (self.sources, cameras) |*s, c| s.camera = c;
        if (cancelled) |f| if (f()) return .cancelled;
        self.canvas = layout(self.sources) orelse return .round;
        self.shade = try seams.light(temporary, self.sources);
        for (self.sources) |s| if (!(s.gain > 1.0 / 32.0 and s.gain < 32)) return .light;
        if (cancelled) |f| if (f()) return .cancelled;
        const layers = try seams.roll(temporary, self.sources, self.shade, self.neutral(), self.canvas);
        self.lights = try seams.even(keep, temporary, layers);
        if (cancelled) |f| if (f()) return .cancelled;
        const owners = try seams.owners(temporary, layers, self.canvas, cancelled);
        const box = seams.rectangle(temporary, owners, self.canvas.width) catch return .alone;
        // Room for the brightest place. Every channel stays below its white, so
        // that Develop doesn't estimate cut off highlights a second time.
        var top: f32 = 1;
        for (layers) |layer| {
            for (layer.pixels) |p| top = @max(top, @reduce(.Max, p / self.neutral()));
        }
        self.headroom = @log2(top * 1.05);
        const w = box[2] - box[0];
        const h = box[3] - box[1];
        self.owners = try keep.alloc(u8, w * h);
        for (0..h) |y| @memcpy(self.owners[y * w ..][0..w], owners[(box[1] + y) * self.canvas.width + box[0] ..][0..w]);
        self.crop = .{ number(box[0]), number(box[1]) };
        self.canvas.left += number(box[0]);
        self.canvas.top += number(box[1]);
        self.canvas.width = w;
        self.canvas.height = h;
        const ratios = try temporary.alloc(f64, self.sources.len);
        for (ratios, self.sources) |*r, s| r.* = 2 * number(s.full[0]) / number(s.width);
        std.mem.sort(f64, ratios, {}, std.sort.asc(f64));
        const factor = ratios[ratios.len / 2];
        self.size = .{ @round(number(w) * factor), @round(number(h) * factor) };
        return .ok;
    }

    fn neutral(self: *const Panorama) RGB {
        return @floatCast(@as(Vec, self.donor.?.neutral));
    }

    /// Adds one photo's share to a picture of the whole panorama or some rows of it.
    pub fn compose(self: *const Panorama, comptime Pixel: type, photo: Picture(Pixel), index: usize, out: []RGB, width: usize, height: usize, first: usize, end: usize) void {
        const job = Compose(Pixel){
            .panorama = self,
            .photo = photo,
            .index = index,
            .view = self.sources[index].view(photo.width, photo.height),
            .gain = self.sources[index].gain,
            .neutral = self.neutral(),
            .held = @exp2(-@as(f32, @floatCast(self.headroom))),
            .scale = if (Pixel == RGB) 1 else 1.0 / 65535.0,
            .out = out,
            .width = width,
            .height = height,
            .first = first,
        };
        strips(job, end - first, @min(48, end - first), Compose(Pixel).rows);
    }

    fn preview(self: *const Panorama, edge: usize) !*Prepared {
        // The proofs have twice the detail of the canvas.
        const scale = @min(2, number(edge) / number(@max(self.canvas.width, self.canvas.height)));
        const w: usize = @max(1, @as(usize, @round(number(self.canvas.width) * scale)));
        const h: usize = @max(1, @as(usize, @round(number(self.canvas.height) * scale)));
        const out = try std.heap.page_allocator.alloc(RGB, w * h);
        defer std.heap.page_allocator.free(out);
        @memset(out, @splat(0));
        for (self.sources, 0..) |s, i| self.compose(RGB, .{ .pixels = s.small, .width = s.width, .height = s.height, .right = 1, .down = @intCast(s.width) }, i, out, w, h, 0, h);
        const frame = try develop.joined(self.donor.?, w, h, @max(self.size[0], self.size[1]), self.headroom);
        for (frame.colour.averages, out) |*v, p| v.* = p * @as(RGB, @splat(65535));
        return frame;
    }
};

// How sure it is that each channel is cut off, 0 to 1.
fn blownBy(code: RGB) RGB {
    return std.math.clamp((code - @as(RGB, @splat(seams.full))) / @as(RGB, @splat(0.03)), @as(RGB, @splat(0)), @as(RGB, @splat(1)));
}

/// Develop estimates green that is cut off near sensor white, and calls a place
/// white where every channel is. Values that a panorama holds down never get
/// there, so the same happens here, on what the photo itself says.
pub fn recovered(code: RGB, neutral: RGB) RGB {
    if (code[1] <= 0.5) return code;
    const value: RGB = @floatCast(@as(Vec, headroom.recoverGreen(@as(Vec, code), @as(Vec, neutral))));
    const cut = @reduce(.Min, blownBy(code));
    if (cut == 0) return value;
    const white = neutral * @as(RGB, @splat(@reduce(.Max, value / neutral)));
    return value + (white - value) * @as(RGB, @splat(cut));
}

// A photo in the order its sensor wrote it. `right` and `down` step to the next
// upright pixel.
pub fn Picture(comptime Pixel: type) type {
    return struct {
        pixels: []const Pixel,
        width: usize,
        height: usize,
        origin: usize = 0,
        right: isize,
        down: isize,

        inline fn at(self: @This(), x: isize, y: isize) RGB {
            const v = self.pixels[@intCast(@as(isize, @intCast(self.origin)) + x * self.right + y * self.down)];
            if (Pixel == RGB) return v;
            return @as(RGB, @floatFromInt(@as(@Vector(3, u16), v)));
        }

        // Catmull-Rom. The outermost pixels repeat.
        inline fn sample(self: @This(), x: f32, y: f32) RGB {
            const fx = @floor(x);
            const fy = @floor(y);
            const wx = cubic(x - fx);
            const wy = cubic(y - fy);
            const cx: isize = @intFromFloat(fx);
            const cy: isize = @intFromFloat(fy);
            const right: isize = @intCast(self.width - 1);
            const bottom: isize = @intCast(self.height - 1);
            var sum: RGB = @splat(0);
            inline for (0..4) |j| {
                const v = std.math.clamp(cy + @as(isize, j) - 1, 0, bottom);
                var row: RGB = @splat(0);
                inline for (0..4) |i| {
                    row += self.at(std.math.clamp(cx + @as(isize, i) - 1, 0, right), v) * @as(RGB, @splat(wx[i]));
                }
                sum += row * @as(RGB, @splat(wy[j]));
            }
            return @max(sum, @as(RGB, @splat(0)));
        }
    };
}

fn cubic(t: f32) [4]f32 {
    return .{
        ((2 - t) * t - 1) * t / 2,
        ((3 * t - 5) * t * t + 2) / 2,
        ((4 - 3 * t) * t + 1) * t / 2,
        (t - 1) * t * t / 2,
    };
}

fn Compose(comptime Pixel: type) type {
    return struct {
        panorama: *const Panorama,
        photo: Picture(Pixel),
        index: usize,
        view: Matrix,
        gain: f32,
        scale: f32,
        neutral: RGB,
        /// Makes room for highlights.
        held: f32,
        out: []RGB,
        width: usize,
        height: usize,
        first: usize,

        fn rows(self: @This(), first: usize, end: usize) void {
            const canvas = self.panorama.canvas;
            const step = number(canvas.width) / number(self.width);
            const lift = number(canvas.height) / number(self.height);
            const cx = float(self.photo.width - 1) / 2;
            const cy = float(self.photo.height - 1) / 2;
            const corner = 1 / (cx * cx + cy * cy);
            const lights = &self.panorama.lights[self.index];
            for (first..end) |row| {
                const y = (number(self.first + row) + 0.5) * lift - 0.5;
                const out = self.out[row * self.width ..][0..self.width];
                for (out, 0..) |*o, column| {
                    const x = (number(column) + 0.5) * step - 0.5;
                    const share = seams.share(self.panorama.owners, canvas.width, canvas.height, x, y, @intCast(self.index));
                    if (share == 0) continue;
                    const q = align_.times(self.view, canvas.ray(x, y));
                    if (q[2] <= 0) continue;
                    const u: f32 = @floatCast(q[0] / q[2]);
                    const v: f32 = @floatCast(q[1] / q[2]);
                    const r = ((u - cx) * (u - cx) + (v - cy) * (v - cy)) * corner;
                    const code = self.photo.sample(u, v) * @as(RGB, @splat(self.scale));
                    const px = x + self.panorama.crop[0];
                    const py = y + self.panorama.crop[1];
                    const light = @as(RGB, @splat(self.gain * @exp(@as(f32, @floatCast(self.panorama.shade)) * r))) * @exp(lights.gain.at(px, py));
                    var value = recovered(code, self.neutral) * light;
                    const cut = blownBy(code);
                    if (@reduce(.Or, cut > @as(RGB, @splat(0)))) value = @max(code * light, value * @exp(lights.fill.at(px, py) * cut));
                    o.* += value * @as(RGB, @splat(share * self.held));
                }
            }
        }
    };
}

// Where a photo lies on the sphere, in radians. Null with the zenith or nadir
// inside, which spreads it over every direction, or across the back.
fn extent(s: *const Source) ?[2]@Vector(2, f64) {
    var low = @Vector(2, f64){ std.math.inf(f64), std.math.inf(f64) };
    var high = -low;
    const p = s.photo();
    for ([_]f64{ -1, 1 }) |pole| {
        const q = align_.times(s.view(s.width, s.height), .{ 0, pole, 0 });
        if (q[2] > 0 and @abs(q[0] / q[2] - number(s.width) / 2) < number(s.width) / 2 and @abs(q[1] / q[2] - number(s.height) / 2) < number(s.height) / 2) return null;
    }
    const around = 2 * (s.width + s.height);
    for (0..around) |i| {
        const x = if (i < s.width) i else if (i < s.width + s.height) s.width - 1 else if (i < 2 * s.width + s.height) i - s.width - s.height else 0;
        const y = if (i < s.width) 0 else if (i < s.width + s.height) i - s.width else if (i < 2 * s.width + s.height) s.height - 1 else i - 2 * s.width - s.height;
        const ray = align_.times(s.camera.turn, p.ray(number(x), number(y), s.camera.focal));
        const at = @Vector(2, f64){ std.math.atan2(ray[0], ray[2]), std.math.atan2(ray[1], @sqrt(ray[0] * ray[0] + ray[2] * ray[2])) };
        low = @min(low, at);
        high = @max(high, at);
    }
    return if (high[0] - low[0] > std.math.pi * 1.9) null else .{ low, high };
}

// The smallest canvas that holds every photo.
fn layout(sources: []const Source) ?Canvas {
    var focals: [most]f64 = undefined;
    for (sources, focals[0..sources.len]) |s, *f| f.* = s.camera.focal;
    std.mem.sort(f64, focals[0..sources.len], {}, std.sort.asc(f64));
    const scale = focals[sources.len / 2] / 2;
    var low = @Vector(2, f64){ std.math.inf(f64), std.math.inf(f64) };
    var high = -low;
    for (sources) |*s| {
        const reach = extent(s) orelse return null;
        low = @min(low, reach[0]);
        high = @max(high, reach[1]);
    }
    if (high[0] - low[0] > std.math.pi * 1.9) return null;
    const first = @floor(low * @as(@Vector(2, f64), @splat(scale)));
    const last = @ceil(high * @as(@Vector(2, f64), @splat(scale)));
    return .{ .scale = scale, .left = first[0], .top = first[1], .width = @intFromFloat(last[0] - first[0] + 1), .height = @intFromFloat(last[1] - first[1] + 1) };
}

pub export fn sg_panorama_create(count: usize) ?*Panorama {
    if (count < 2 or count > most) return null;
    const self = std.heap.c_allocator.create(Panorama) catch return null;
    self.* = .{ .arena = .init(std.heap.page_allocator), .sources = undefined };
    self.sources = self.arena.allocator().alloc(Source, count) catch {
        std.heap.c_allocator.destroy(self);
        return null;
    };
    @memset(self.sources, .{});
    return self;
}

pub export fn sg_panorama_release(self: ?*Panorama) void {
    if (self) |p| p.deinit();
}

pub export fn sg_panorama_add(self: *Panorama, index: usize, frame: *const Prepared, width: usize, height: usize, exposure: f64, focal: f64) c_int {
    if (index >= self.sources.len or @min(frame.width, frame.height) < 64) return @backingInt(Status.invalid);
    self.add(index, frame, .{ width, height }, exposure, focal) catch return @backingInt(Status.memory);
    return 0;
}

pub export fn sg_panorama_solve(self: *Panorama, cancelled: Cancelled, photo: *usize) c_int {
    const status = self.solve(cancelled, photo) catch |err| return @backingInt(if (err == error.Cancelled) Status.cancelled else Status.memory);
    return @backingInt(status);
}

pub export fn sg_panorama_size(self: *const Panorama, size: *[2]usize) void {
    size.* = self.size;
}

pub export fn sg_panorama_preview(self: *const Panorama, edge: usize, size: *[2]usize) ?*Prepared {
    if (self.owners.len == 0) return null;
    const frame = self.preview(edge) catch return null;
    size.* = .{ frame.width, frame.height };
    return frame;
}

test "photos of different light join without a step, a blown out one included" {
    const t = std.testing;
    const w = 480;
    const h = 320;
    const focal = 460.0;
    const Scene = struct {
        fn corner(x: i32, y: i32) f64 {
            var random = std.Random.DefaultPrng.init(@as(u64, @bitCast([2]i32{ x, y })));
            return random.random().float(f64);
        }
        fn noise(x: f64, y: f64) f64 {
            const u = @floor(x);
            const v = @floor(y);
            const i: i32 = @intFromFloat(u);
            const j: i32 = @intFromFloat(v);
            const a = corner(i, j) * (u + 1 - x) + corner(i + 1, j) * (x - u);
            const b = corner(i, j + 1) * (u + 1 - x) + corner(i + 1, j + 1) * (x - u);
            return a * (v + 1 - y) + b * (y - v);
        }
        // Brighter towards the right.
        fn light(across: f64, down: f64) f64 {
            const detail = noise(across * 30 + 90, down * 30 + 90) * 0.5 + noise(across * 80 + 200, down * 80 + 200) * 0.5;
            return 0.11 * (0.6 + 0.8 * detail) * @exp(0.9 * across);
        }
    };
    const self = sg_panorama_create(3).?;
    defer sg_panorama_release(self);
    // The middle one is a stop brighter and gets stray light from one side.
    for ([_]f64{ 1, 8, 1 }, 0..) |exposure, i| {
        const yaw = (number(i) - 1) * 0.5;
        const pixels = try t.allocator.alloc([3]f32, w * h);
        defer t.allocator.free(pixels);
        const frame = Prepared{ .model = .{ .dng = .linear }, .width = w, .height = h, .neutral = .{ 0.5, 1, 0.65 }, .baseline = 0, .colour = .{ .averages = pixels }, .reduced = true };
        for (0..h) |y| for (0..w) |x| {
            const across = std.math.atan2(number(x) - 239.5, focal) + yaw;
            const down = std.math.atan2(number(y) - 159.5, std.math.hypot(number(x) - 239.5, focal));
            const veil = if (i == 1) 0.04 * (1 - number(x) / w) else 0;
            const v = (Scene.light(across, down) + veil) * exposure;
            for (&pixels[y * w + x], frame.neutral) |*o, n| o.* = @floatCast(@min(1, v * n) * 65535);
        };
        try t.expectEqual(0, sg_panorama_add(self, i, &frame, w * 4, h * 4, exposure, 0));
    }
    var photo: usize = undefined;
    try t.expectEqual(0, sg_panorama_solve(self, null, &photo));
    var size: [2]usize = undefined;
    // Around the cuts both photos say the same, and white keeps its colour.
    const owners = try t.allocator.dupe(u8, self.owners);
    defer t.allocator.free(owners);
    var alone: [3]*Prepared = undefined;
    for (&alone, 0..) |*f, i| {
        @memset(self.owners, @intCast(i));
        f.* = sg_panorama_preview(self, 4096, &size).?;
    }
    defer for (alone) |f| develop.sg_raw_release(f);
    var sums: [2]f64 = @splat(0);
    var counts: [2]f64 = @splat(0);
    var cast: f64 = 0;
    for (0..self.canvas.height) |row| for (1..self.canvas.width) |column| {
        const i = owners[row * self.canvas.width + column - 1];
        const j = owners[row * self.canvas.width + column];
        if (i == j) continue;
        const k = 2 * row * size[0] + 2 * column;
        const a = alone[i].colour.averages[k];
        const b = alone[j].colour.averages[k];
        sums[@min(i, j)] += @log(@as(f64, a[1]) / b[1]);
        counts[@min(i, j)] += 1;
        cast += @abs(@log(b[0] / 0.5 / b[1]));
    };
    const steps = [2]f64{ sums[0] / counts[0], sums[1] / counts[1] };
    cast /= counts[0] + counts[1];
    try t.expect(@max(@abs(steps[0]), @abs(steps[1])) < 0.025);
    try t.expect(cast < 0.02);
}
