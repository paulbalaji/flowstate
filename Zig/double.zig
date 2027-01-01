//! Double exposures: the light of two photos on one frame. The first photo gives
//! the frame and the second lies over it. The sheet mixes small copies, the file
//! gets both at full size through the same steps.
const std = @import("std");
const sdr = @import("sdr_profile.zig");
const develop = @import("raw_develop.zig");
const panorama = @import("panorama.zig");
const seams = @import("panorama_seams.zig");
const file = @import("merged_file.zig");
const sample = @import("sample.zig");
const rebuilt = @import("rebuilt_area.zig");
const curves = @import("dcp_curve.zig");
const Colour = @import("picture_light.zig").Colour;
const PictureLight = @import("picture_light.zig").PictureLight;
const stages = @import("develop.zig");
const strips = stages.strips;
const pages = @import("pages.zig");
const Prepared = develop.Prepared;
const Status = panorama.Status;
const Cancelled = panorama.Cancelled;
const RGB = @Vector(3, f32);
const Vec = @Vector(3, f64);
const allocator = std.heap.page_allocator;

/// A burnt place counts as at least this much light, where 1 is white. As white
/// alone it turns grey under a second photo.
const burnt = 1.5;

fn number(n: anytype) f64 {
    return @floatFromInt(n);
}

fn all(v: f32) RGB {
    return @splat(v);
}

/// The light that Colour shows as middle grey.
const grey = 0.09176;
/// Less light than any photo shows. Black in one photo would swallow a lamp in the
/// other whole, and a single black pixel would stay as a speck in it.
const darkest = grey / 4096.0;

/// How two photos lie on one frame, from the sheet.
pub const Mix = extern struct {
    /// How much the first photo counts, 0 to 1. The second has the rest.
    amount: f64,
    /// The middle of the second photo from the middle of the frame, in frames.
    x: f64,
    y: f64,
    /// 1 just fills the frame.
    size: f64,
    /// Two negatives in one enlarger instead of two exposures on one frame.
    sandwich: bool = false,
    /// Stops of light that a sandwich gets on top.
    lift: f64 = 0,

    fn valid(self: Mix) bool {
        return self.amount >= 0 and self.amount <= 1 and @abs(self.x) <= 16 and @abs(self.y) <= 16 and self.size >= 0.01 and self.size <= 100 and @abs(self.lift) <= 16;
    }

    /// Stops to hold the values down by, so that the brightest place still fits.
    fn headroom(self: Mix, first: *const Copy, second: *const Copy) f64 {
        const most = Blend.init(self).at(all(first.peak), all(second.peak), 1);
        return @log2(@max(1, @reduce(.Max, most)));
    }
};

/// What the light of two photos gives together. Each photo has a layer of its own,
/// and the two are added or, as two negatives, multiplied.
const Blend = struct {
    share: f32,
    sandwich: bool,
    /// How much each photo's densities count. The larger share counts in full.
    powers: [2]f32,
    /// Where each photo's bright parts are held back, the sooner the more the other counts.
    whites: [2]f32,
    /// The second layer beside its photo.
    beside: RGB = all(0),
    light: f32 = 1,

    fn init(mix: Mix) Blend {
        const a: f32 = @floatCast(@min(1, 2 * mix.amount));
        const b: f32 = @floatCast(@min(1, 2 - 2 * mix.amount));
        var self = Blend{ .share = @floatCast(mix.amount), .sandwich = mix.sandwich, .powers = .{ a, b }, .whites = .{ 0.25 / b, 0.25 / a } };
        if (mix.sandwich) {
            self.beside = self.layer(1, all(grey));
            self.light = @floatCast(grey * @exp2(mix.lift) / @reduce(.Max, self.layer(0, all(grey)) * self.beside));
        }
        return self;
    }

    fn layer(self: *const Blend, photo: u1, light: RGB) RGB {
        if (!self.sandwich) return light * all(if (photo == 0) self.share else 1 - self.share);
        const power = self.powers[photo];
        // A photo that doesn't count leaves the other without a limit.
        if (power == 0) return all(1);
        const clear = held(@max(light, all(darkest)), self.whites[photo]);
        return if (power == 1) clear else @exp(all(power) * @log(clear));
    }

    /// Straight in the dark and never over white.
    fn held(light: RGB, white: f32) RGB {
        if (std.math.isInf(white)) return light;
        const x = light / all(white);
        const small = x * (all(1) - x * (all(0.5) - x / all(6)));
        return all(white) * @select(f32, x < all(0.02), small, all(1) - @exp(-x));
    }

    /// `part` is how much of this pixel the second photo covers. Beside it the first
    /// stays as it is: with its share of the light, as full light would draw an edge
    /// round a dark photo, or under middle grey.
    fn join(self: *const Blend, first: RGB, second: RGB, part: f32) RGB {
        const over = if (part > 0) self.beside + (second - self.beside) * all(part) else self.beside;
        return if (self.sandwich) first * over * all(self.light) else first + over;
    }

    fn at(self: *const Blend, first: RGB, second: RGB, part: f32) RGB {
        return self.join(self.layer(0, first), self.layer(1, second), part);
    }
};

/// Light close to `start` that Colour shows as `aim`. The tone curve gets most of the
/// way, a few rounds the rest, and none may lead further off. Light above white
/// stays, as white doesn't tell how bright it was.
fn lightFor(colour: *const Colour, start: [3]f64, aim: [3]f64) [3]f64 {
    var best = start;
    var shown = colour.at(best);
    var error_ = distance(shown, aim);
    var step: f64 = 1;
    for (0..10) |_| {
        if (error_ < 0.001) break;
        var clipped: [3]f64 = undefined;
        for (&clipped, best) |*v, x| v.* = std.math.clamp(x, 0, 1);
        var toned = curves.applyTone(clipped, colour, Colour.response);
        for (&toned, shown, aim) |*v, is, should| v.* = std.math.clamp(v.* + step * (should - is), 0, 0.9995);
        var next = curves.applyTone(toned, colour, Colour.unresponse);
        for (&next, start) |*v, x| if (x >= 1) {
            v.* = x;
        };
        const seen = colour.at(next);
        const left = distance(seen, aim);
        if (left >= error_) {
            step /= 4;
            continue;
        }
        best = next;
        shown = seen;
        error_ = left;
    }
    return best;
}

fn distance(a: [3]f64, b: [3]f64) f64 {
    var far: f64 = 0;
    for (a, b) |x, y| far = @max(far, @abs(std.math.cbrt(x) - std.math.cbrt(y)));
    return far;
}

/// What a photo says at one place, where 1 is sensor white.
const Code = struct {
    value: RGB,
    /// How much of its light near and above white was rebuilt, 0 to 1.
    real: f32 = 0,
};

/// Turns a photo's values into light on one scale for all photos: linear ProPhoto,
/// white balanced and exposed as Colour shows that photo, before its curve. 1 is
/// white.
const Light = union(enum) {
    camera: Sensor,
    picture: PictureLight,

    fn init(arena: std.mem.Allocator, frame: *const Prepared) !Light {
        return if (frame.finished) .{ .picture = try .init(arena, burnt) } else .{ .camera = try .init(arena, frame) };
    }

    fn at(self: *const Light, code: Code) RGB {
        return switch (self.*) {
            .camera => |*sensor| sensor.at(code),
            .picture => |*picture| picture.at(code.value),
        };
    }

    /// No value up to `most` is brighter.
    fn peak(self: *const Light, most: RGB) f32 {
        var high: f32 = burnt;
        for (0..8) |i| {
            const corner = RGB{ @floatFromInt(i & 1), @floatFromInt(i >> 1 & 1), @floatFromInt(i >> 2) };
            high = @max(high, @reduce(.Max, self.at(.{ .value = corner })));
            if (@reduce(.Max, most) > 1) high = @max(high, @reduce(.Max, self.at(.{ .value = corner * most, .real = 1 })));
        }
        return high;
    }
};

/// The light that a RAW's camera values stand for.
const Sensor = struct {
    camera: Colour,
    plain: Colour,
    neutral: RGB,
    /// Colour has no step of its own for this camera after the matrix.
    exact: bool,

    fn init(arena: std.mem.Allocator, frame: *const Prepared) !Sensor {
        const camera = try Colour.init(arena, frame);
        const job = &camera.job;
        return .{
            .camera = camera,
            .plain = try .init(arena, &file.neutral),
            .neutral = @floatCast(@as(Vec, job.transform.neutral)),
            .exact = job.exposure.gain == 1 and !job.exposure.lift and !job.soften_green and job.sensor.matrix_only == .colour,
        };
    }

    fn at(self: *const Sensor, code: Code) RGB {
        // Rebuilt light has the colour that clipping took. A second guess would tint it.
        var value = code.value;
        if (code.real < 1) value += (panorama.recovered(value, self.neutral) - value) * all(1 - code.real);
        const light: Vec = self.camera.job.matrixLight(@as(Vec, value), 1, code.real) catch return all(0);
        const high = @reduce(.Max, light);
        var out = light;
        switch (self.camera.job.sensor.matrix_only) {
            // The shoulder that Colour gives a photo exposed for its highlights
            .dng => |d| {
                const root = 1 + @sqrt(d.amount * @max(0, high));
                out /= @splat(root * root);
            },
            else => if (!self.exact) {
                // As Colour's curve: the lowest and the highest channel, and the
                // middle one stays where it lies between them.
                const own = self.camera.job.exposure;
                const low = @max(0, @reduce(.Min, light));
                const dark = own.at(low);
                const top = @min(high, 1);
                const bright = own.at(top);
                var exposed: [3]f64 = light;
                for (&exposed) |*v| v.* = if (v.* >= 1 or top <= low) own.at(@max(0, v.*)) else dark + (bright - dark) * (@max(0, v.*) - low) / (top - low);
                out = exposed;
            },
        }
        out = @max(out, @as(Vec, @splat(0)));
        // Colour treats some cameras a little differently after the curve too. The
        // result has no camera, so its light brings that along.
        if (!self.exact) out = lightFor(&self.plain, out, self.camera.at(light));
        // White where every channel stops. Rebuilt light is as bright, but has its own colour.
        const cut = @reduce(.Min, seams.cutBy(code.value));
        if (cut > 0) {
            const top: Vec = @splat(high);
            const white = @max(@as(Vec, @splat(burnt)), top + (out - top) * @as(Vec, @splat(code.real)));
            out += (white - out) * @as(Vec, @splat(cut));
        }
        return @floatCast(out);
    }
};

/// A photo's values as the photographer sees it, with the quarter turns.
const Photo = struct {
    codes: []const sample.Camera,
    averages: []const sdr.Linear,
    scale: sample.Scale,
    area: *const rebuilt.Area,
    /// How its pixels are stored.
    stored: [2]usize,
    width: usize,
    height: usize,
    origin: isize,
    right: isize,
    down: isize,

    fn init(frame: *const Prepared, turns: u2) Photo {
        const w = frame.width;
        const h = frame.height;
        const size: [2]usize = if (turns % 2 == 0) .{ w, h } else .{ h, w };
        // Where the turned photo begins, and what its next column and row are.
        const corners = [_][2]usize{ .{ 0, 0 }, .{ 0, h - 1 }, .{ w - 1, h - 1 }, .{ w - 1, 0 } };
        const ways = [_][2]isize{ .{ 1, 0 }, .{ 0, -1 }, .{ -1, 0 }, .{ 0, 1 } };
        const corner = corners[turns];
        const right = ways[turns];
        const down = ways[turns -% 1];
        const step = [2]isize{
            @as(isize, @intCast(frame.sensorIndex(1, 0))) - @as(isize, @intCast(frame.sensorIndex(0, 0))),
            @as(isize, @intCast(frame.sensorIndex(0, 1))) - @as(isize, @intCast(frame.sensorIndex(0, 0))),
        };
        return .{
            .codes = frame.colour.storage,
            .averages = frame.colour.averages,
            .scale = frame.colour.scale,
            .area = frame.colour.area,
            .stored = .{ frame.sensorWidth(), w * h / frame.sensorWidth() },
            .width = size[0],
            .height = size[1],
            .origin = @intCast(frame.sensorIndex(corner[0], corner[1])),
            .right = right[0] * step[0] + right[1] * step[1],
            .down = down[0] * step[0] + down[1] * step[1],
        };
    }

    /// The same photo once its pixels are gone. It can still open codes taken from it.
    fn kept(self: Photo, arena: std.mem.Allocator) !Photo {
        const area = try arena.create(rebuilt.Area);
        area.* = self.area.*;
        var photo = self;
        photo.area = area;
        photo.codes = &.{};
        photo.averages = &.{};
        return photo;
    }

    fn index(self: *const Photo, x: usize, y: usize) usize {
        return @intCast(self.origin + @as(isize, @intCast(x)) * self.right + @as(isize, @intCast(y)) * self.down);
    }

    fn code(self: *const Photo, x: usize, y: usize) Code {
        const i = self.index(x, y);
        if (self.averages.len != 0) return self.seen(i, self.averages[i]);
        return self.open(i, self.codes[i]);
    }

    fn open(self: *const Photo, i: usize, stored: sample.Camera) Code {
        return self.seen(i, @floatFromInt(self.scale.openRgb(stored)));
    }

    /// As Develop takes it: outside a rebuilt place light ends at sensor white.
    fn seen(self: *const Photo, i: usize, light: RGB) Code {
        const value = light / all(65535);
        // In the dark it makes no difference, and most of a photo is darker.
        if (self.scale.headroom() == 1 or @reduce(.Max, value) <= 0.5) return .{ .value = value };
        const real: f32 = @floatCast(self.area.at(i, self.stored[0], self.stored[1]));
        return .{ .value = @min(value, all(1 + 3 * real)), .real = real };
    }

    /// The brightest value of each channel, at least sensor white.
    fn brightest(self: *const Photo) RGB {
        var most = all(1);
        if (self.scale.headroom() == 1) return most;
        for (self.averages) |v| most = @max(most, @as(RGB, v) / all(65535));
        if (self.averages.len != 0) return most;
        var codes: @Vector(3, u16) = @splat(0);
        for (self.codes) |v| codes = @max(codes, @as(@Vector(3, u16), sample.bare(v)));
        return @max(most, @as(RGB, @floatFromInt(self.scale.openRgb(@bitCast(codes)))) / all(65535));
    }
};

const Lit = struct {
    photo: Photo,
    light: *const Light,

    pub const Pixel = RGB;

    fn at(self: Lit, y: usize, x: usize) RGB {
        return self.light.at(self.photo.code(x, y));
    }

    fn row(self: Lit, y: usize, x: usize, out: []RGB) void {
        for (out, x..) |*v, i| v.* = self.at(y, i);
    }
};

/// One photo's light. The sheet keeps small copies of several photos, and every pixel
/// of the two on show.
pub const Copy = struct {
    arena: std.heap.ArenaAllocator,
    pixels: [][3]f16,
    width: usize,
    height: usize,
    /// Of the original, turned.
    full: [2]usize,
    peak: f32,

    /// At most `edge` pixels long, or whole with 0.
    fn init(frame: *const Prepared, full: [2]usize, edge: usize, turns: u2) !*Copy {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const light = try Light.init(scratch.allocator(), frame);
        const photo = Photo.init(frame, turns);
        return make(Lit{ .photo = photo, .light = &light }, .{ photo.width, photo.height }, edge, if (turns % 2 == 0) full else .{ full[1], full[0] }, light.peak(photo.brightest()));
    }

    fn smaller(self: *const Copy, edge: usize) !*Copy {
        return make(self, .{ self.width, self.height }, edge, self.full, self.peak);
    }

    fn make(source: anytype, size: [2]usize, edge: usize, full: [2]usize, peak: f32) !*Copy {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const keep = arena.allocator();
        const scale = if (edge == 0) 1 else @min(1, number(edge) / number(@max(size[0], size[1])));
        // A photo of two rows still has one.
        const w: usize = @round(@max(1, number(size[0]) * scale));
        const h: usize = @round(@max(1, number(size[1]) * scale));
        const self = try keep.create(Copy);
        self.* = .{ .arena = undefined, .pixels = try keep.alloc([3]f16, w * h), .width = w, .height = h, .full = full, .peak = peak };
        var job = Filling(@TypeOf(source)){ .source = source, .across = .place(w, size[0], 1, 0), .down = .place(h, size[1], 1, 0), .out = self };
        strips(&job, h, @min(64, h), @TypeOf(job).rows);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
        self.arena = arena;
        return self;
    }

    fn Filling(comptime Source: type) type {
        return struct {
            source: Source,
            across: Axis,
            down: Axis,
            out: *Copy,
            failed: std.atomic.Value(bool) = .init(false),

            fn rows(self: *@This(), first: usize, end: usize) void {
                self.draw(first, end) catch self.failed.store(true, .monotonic);
            }

            fn draw(self: *const @This(), first: usize, end: usize) !void {
                const width = self.out.width;
                const out = Half{ .out = self.out.pixels[first * width ..], .stride = width };
                if (self.across.step != 1 or self.down.step != 1) return resample(self.source, self.across, self.down, .{ .left = 0, .top = first, .width = width, .height = end - first }, out);
                const line = try std.heap.c_allocator.alloc(RGB, width);
                defer std.heap.c_allocator.free(line);
                for (first..end) |y| {
                    self.source.row(y, 0, line);
                    for (line, 0..) |v, x| out.put(y - first, x, v);
                }
            }
        };
    }

    const Half = struct {
        out: [][3]f16,
        stride: usize,

        fn put(self: Half, y: usize, x: usize, v: RGB) void {
            self.out[y * self.stride + x] = @as(@Vector(3, f16), @floatCast(v));
        }
    };

    pub const Pixel = RGB;

    fn row(self: *const Copy, y: usize, x: usize, out: []RGB) void {
        for (out, self.pixels[y * self.width + x ..][0..out.len]) |*v, light| v.* = @as(@Vector(3, f16), light);
    }
};

const Box = struct { left: usize, top: usize, width: usize, height: usize };

/// Where the result's pixels lie on a photo, along one side.
const Axis = struct {
    /// Photo pixels per pixel of the result.
    step: f64,
    /// Where the result begins, in photo pixels.
    start: f64,
    length: usize,
    /// Where the photo begins and ends, in pixels of the result.
    low: f64,
    high: f64,

    /// `extent` and `offset` are in frames.
    fn place(frame: usize, photo: usize, extent: f64, offset: f64) Axis {
        const low = number(frame) * (0.5 + offset - extent / 2);
        const step = number(photo) / (number(frame) * extent);
        return .{ .step = step, .start = -low * step, .length = photo, .low = low, .high = low + number(frame) * extent };
    }

    /// How much of a pixel the photo covers.
    fn cover(self: Axis, i: usize) f32 {
        const at = number(i) + 0.5;
        return @floatCast(std.math.clamp(@min(at - self.low, self.high - at) + 0.5, 0, 1));
    }

    fn count(self: Axis) usize {
        return if (self.step > 1) @as(usize, @ceil(self.step)) + 1 else 4;
    }

    /// The photo's pixels that make one pixel of the result, and their shares.
    /// Every pixel in the middle when it gets smaller, four around it otherwise.
    fn taps(self: Axis, i: usize, places: []u32, shares: []f32) void {
        const last = number(self.length - 1);
        const from = self.start + number(i) * self.step;
        if (self.step > 1) {
            const begin = std.math.clamp(@floor(from), 0, last);
            var sum: f64 = 0;
            for (places, shares, 0..) |*place_, *share, k| {
                const p = begin + number(k);
                const part = if (p > last) 0 else @max(0, @min(from + self.step, p + 1) - @max(from, p));
                place_.* = @intFromFloat(@min(p, last));
                share.* = @floatCast(part);
                sum += part;
            }
            // Beside the photo its last pixel goes on.
            if (sum == 0) {
                places[0] = @intFromFloat(if (from < 0) 0 else last);
                shares[0] = 1;
                sum = 1;
            }
            for (shares) |*share| share.* /= @floatCast(sum);
            return;
        }
        const at = from + self.step / 2 - 0.5;
        const base = @floor(at);
        for (places, shares, panorama.cubic(@floatCast(at - base)), 0..) |*place_, *share, weight, k| {
            place_.* = @intFromFloat(std.math.clamp(base + number(k) - 1, 0, last));
            share.* = weight;
        }
    }
};

/// Draws a part of the result. An enlarged pixel stays between its neighbours,
/// or a lamp gets a dark ring.
fn resample(source: anytype, across: Axis, down: Axis, box: Box, out: anytype) !void {
    const Pixel = switch (@typeInfo(@TypeOf(source))) {
        .pointer => |p| p.child.Pixel,
        else => @TypeOf(source).Pixel,
    };
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const nx = across.count();
    const ny = down.count();
    const places = try scratch.alloc(u32, nx * box.width);
    const shares = try scratch.alloc(f32, nx * box.width);
    var first: u32 = std.math.maxInt(u32);
    var last: u32 = 0;
    for (0..box.width) |x| {
        across.taps(box.left + x, places[nx * x ..][0..nx], shares[nx * x ..][0..nx]);
        for (places[nx * x ..][0..nx]) |p| {
            first = @min(first, p);
            last = @max(last, p);
        }
    }
    const pixels = try scratch.alloc(Pixel, last - first + 1);
    // One finished line for each row of the photo that the next lines need.
    const lines = try scratch.alloc(Pixel, ny * box.width);
    const held = try scratch.alloc(u32, ny);
    @memset(held, std.math.maxInt(u32));
    const rows = try scratch.alloc(u32, ny);
    const weights = try scratch.alloc(f32, ny);
    for (0..box.height) |y| {
        down.taps(box.top + y, rows, weights);
        for (rows, weights) |row, weight| if (weight != 0 and held[row % ny] != row) {
            held[row % ny] = row;
            source.row(row, first, pixels);
            for (lines[row % ny * box.width ..][0..box.width], 0..) |*v, x| {
                const at = places[nx * x ..][0..nx];
                var sum: Pixel = @splat(0);
                for (at, shares[nx * x ..][0..nx]) |p, share| sum += pixels[p - first] * @as(Pixel, @splat(share));
                v.* = if (across.step > 1) sum else between(sum, pixels[at[1] - first], pixels[at[2] - first]);
            }
        };
        for (0..box.width) |x| {
            var sum: Pixel = @splat(0);
            for (rows, weights) |row, weight| if (weight != 0) {
                sum += lines[row % ny * box.width + x] * @as(Pixel, @splat(weight));
            };
            if (down.step <= 1) {
                const one = if (weights[1] != 0) rows[1] else rows[2];
                const two = if (weights[2] != 0) rows[2] else rows[1];
                sum = between(sum, lines[one % ny * box.width + x], lines[two % ny * box.width + x]);
            }
            out.put(y, x, sum);
        }
    }
}

fn between(v: anytype, a: @TypeOf(v), b: @TypeOf(v)) @TypeOf(v) {
    return @min(@max(v, @min(a, b)), @max(a, b));
}

/// The second photo on a frame of this size.
const Lay = struct {
    across: Axis,
    down: Axis,

    /// `frame` and `full` are the originals' sizes, `size` the result's and
    /// `photo` that of the second photo's pixels.
    fn init(mix: Mix, frame: [2]usize, size: [2]usize, full: [2]usize, photo: [2]usize) Lay {
        const wide = number(full[0] * frame[1]) / number(full[1] * frame[0]);
        return .{
            .across = .place(size[0], photo[0], @max(1, wide) * mix.size, mix.x),
            .down = .place(size[1], photo[1], @max(1, 1 / wide) * mix.size, mix.y),
        };
    }

    fn part(self: *const Lay, box: Box, x: usize, y: usize) f32 {
        return @min(self.across.cover(box.left + x), self.down.cover(box.top + y));
    }

    fn reaches(self: *const Lay, box: Box) bool {
        return self.across.high > number(box.left) and self.across.low < number(box.left + box.width) and
            self.down.high > number(box.top) and self.down.low < number(box.top + box.height);
    }
};

const Plain = struct {
    out: []RGB,
    stride: usize,

    fn put(self: Plain, y: usize, x: usize, v: RGB) void {
        self.out[y * self.stride + x] = v;
    }
};

/// Part of a picture, from row `top` on.
const Rows = struct {
    pub const Pixel = RGB;
    pixels: []const RGB,
    stride: usize,
    top: usize,

    fn row(self: Rows, y: usize, x: usize, out: []RGB) void {
        @memcpy(out, self.pixels[(y - self.top) * self.stride + x ..][0..out.len]);
    }
};

/// The picture without a file: put together on the first copy's own pixels, as the
/// file is, and then made smaller. From every pixel of both it shows the file.
const Preview = struct {
    lay: Lay,
    blend: Blend,
    /// What light 1 is in the frame.
    held: f32,
    first: *const Copy,
    second: *const Copy,
    across: Axis,
    down: Axis,
    size: [2]usize,
    out: []sdr.Linear,
    begin: usize = 0,
    failed: std.atomic.Value(bool) = .init(false),

    /// How many rows are drawn at once. An original has many for each of them.
    const slice = 8;

    fn parts(self: *Preview, first: usize, end: usize) void {
        for (self.begin + first..self.begin + end) |i| self.draw(i * slice, @min(self.size[1], (i + 1) * slice)) catch self.failed.store(true, .monotonic);
    }

    fn draw(self: *const Preview, top: usize, end: usize) !void {
        // A picture that isn't smaller also looks at the rows beside its own.
        const beside: f64 = if (self.down.step > 1) 0 else 2;
        const from: usize = @floor(@max(0, number(top) * self.down.step - beside));
        const to: usize = @min(self.first.height, @as(usize, @ceil(number(end) * self.down.step + beside)) + 1);
        const box = Box{ .left = 0, .top = from, .width = self.first.width, .height = to - from };
        const both = try std.heap.c_allocator.alloc(RGB, 2 * box.width * box.height);
        defer std.heap.c_allocator.free(both);
        const made = both[0 .. box.width * box.height];
        const over = both[made.len..];
        const covered = self.lay.reaches(box);
        if (covered) try resample(self.second, self.lay.across, self.lay.down, box, Plain{ .out = over, .stride = box.width });
        for (0..box.height) |y| {
            const line = made[y * box.width ..][0..box.width];
            self.first.row(from + y, 0, line);
            for (line, over[y * box.width ..][0..box.width], 0..) |*v, second, x| {
                const part = if (covered) self.lay.part(box, x, y) else 0;
                v.* = panorama.capped(self.blend.at(v.*, if (part > 0) second else all(0), part) * all(self.held));
            }
        }
        const rows = Rows{ .pixels = made, .stride = box.width, .top = from };
        try resample(rows, self.across, self.down, .{ .left = 0, .top = top, .width = self.size[0], .height = end - top }, Out{ .out = self.out[top * self.size[0] ..], .stride = self.size[0] });
    }

    const Out = struct {
        out: []sdr.Linear,
        stride: usize,

        fn put(self: Out, y: usize, x: usize, v: RGB) void {
            self.out[y * self.stride + x] = v;
        }
    };

    fn run(first: *const Copy, second: *const Copy, mix: Mix, size: [2]usize, held: f64, cancelled: Cancelled, out: []sdr.Linear) !void {
        var job = Preview{
            .lay = .init(mix, first.full, .{ first.width, first.height }, second.full, .{ second.width, second.height }),
            .blend = .init(mix),
            .held = @floatCast(held),
            .first = first,
            .second = second,
            .across = .place(size[0], first.width, 1, 0),
            .down = .place(size[1], first.height, 1, 0),
            .size = size,
            .out = out,
        };
        const count = (size[1] + slice - 1) / slice;
        // Only this thread knows whether the task was cancelled.
        const batch = 64;
        while (job.begin < count) : (job.begin += batch) {
            if (cancelled) |f| if (f()) return error.Cancelled;
            const some = @min(batch, count - job.begin);
            strips(&job, some, some, parts);
            if (job.failed.load(.monotonic)) return error.OutOfMemory;
        }
    }
};

/// The mean lightness that Colour shows for some light.
const Level = struct {
    colour: *const Colour,
    light: []const sdr.Linear,
    gain: f64,
    sums: [64]f64 = @splat(0),

    fn rows(self: *Level, first: usize, end: usize) void {
        for (first..end) |part| for (self.light[self.light.len * part / 64 .. self.light.len * (part + 1) / 64]) |light| {
            var rgb: [3]f64 = undefined;
            for (&rgb, @as([3]f32, light)) |*v, x| v.* = x * self.gain;
            const y = @max(0, @import("import_scene.zig").luminance(self.colour.at(rgb)));
            self.sums[part] += if (y > 216.0 / 24389.0) 116 * std.math.cbrt(y) - 16 else 24389.0 / 27.0 * y;
        };
    }

    fn mean(colour: *const Colour, light: []const sdr.Linear, gain: f64) f64 {
        var self = Level{ .colour = colour, .light = light, .gain = gain };
        strips(&self, 64, 64, rows);
        var sum: f64 = 0;
        for (self.sums) |part| sum += part;
        return sum / number(light.len);
    }
};

/// Every fourth pixel, which is enough for a mean.
fn fourth(picture: []sdr.Linear) []sdr.Linear {
    const count = (picture.len + 3) / 4;
    for (picture[0..count], 0..) |*pixel, i| pixel.* = picture[4 * i];
    return picture[0..count];
}

/// Stops of light that make a sandwich as bright as the double exposure of the same
/// two photos in the same place.
fn liftOf(first: *const Copy, second: *const Copy, mix: Mix) !f64 {
    // Smaller, and the lamps of a photo would already be mixed with the night around them.
    const frame = try first.smaller(640);
    defer sg_light_release(frame);
    const size = [2]usize{ frame.width, frame.height };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const colour = try Colour.init(arena.allocator(), &file.neutral);
    const picture = try arena.allocator().alloc(sdr.Linear, size[0] * size[1]);
    var plain = mix;
    plain.lift = 0;
    plain.sandwich = false;
    try Preview.run(frame, second, plain, size, 1, null, picture);
    const aim = Level.mean(&colour, fourth(picture), 1);
    plain.sandwich = true;
    try Preview.run(frame, second, plain, size, 1, null, picture);
    const light = fourth(picture);
    // More light never makes it darker, so the answer stays between two bounds.
    var low = [2]f64{ -3, 0 };
    var high = [2]f64{ 6, 0 };
    for ([_]*[2]f64{ &low, &high }) |bound| bound[1] = Level.mean(&colour, light, @exp2(bound[0])) - aim;
    if (low[1] >= 0 or high[1] <= 0) return if (high[1] - low[1] < 0.01) 0 else if (low[1] >= 0) low[0] else high[0];
    var last: enum { neither, low, high } = .neither;
    for (0..20) |_| {
        const stops = (low[0] * high[1] - high[0] * low[1]) / (high[1] - low[1]);
        const off = Level.mean(&colour, light, @exp2(stops)) - aim;
        if (@abs(off) < 0.002) return stops;
        // A bound that stays twice counts half, or the last steps take ages.
        if (off < 0) {
            low = .{ stops, off };
            if (last == .low) high[1] /= 2;
            last = .low;
        } else {
            high = .{ stops, off };
            if (last == .high) low[1] /= 2;
            last = .high;
        }
    }
    return (low[0] + high[0]) / 2;
}

fn preview(first: *const Copy, second: *const Copy, mix: Mix, size: [2]usize, cancelled: Cancelled) !*Prepared {
    // Held down like the file, as Colour treats the brightest values as burnt.
    const headroom = mix.headroom(first, second);
    const frame = try develop.joined(&file.neutral, size[0], size[1], @max(first.full[0], first.full[1]), headroom);
    errdefer develop.sg_raw_release(frame);
    try Preview.run(first, second, mix, size, 65535 * @exp2(-headroom), cancelled, frame.colour.averages);
    return frame;
}

/// The file. The first photo's camera values wait in it, pixel for pixel, until
/// the second photo is open. So only one original is ever in memory, and both
/// come together at full precision.
pub const Double = struct {
    arena: std.heap.ArenaAllocator,
    mix: Mix,
    size: [2]usize,
    /// The first photo, without its pixels.
    first: Photo,
    light: Light,
    turns: u2,
    second: [2]usize,
    headroom: f64,
    writer: file.Writer,

    const Tile = struct {
        codes: [file.edge * file.edge][3]u16,
        light: [file.edge * file.edge]RGB,
    };

    const Job = struct {
        double: *const Double,
        photo: Photo,
        /// The second photo's, once its turn has come.
        light: ?*const Light = null,
        lay: Lay = undefined,
        first: usize = 0,
        problem: std.atomic.Value(c_int) = .init(0),

        fn tiles(self: *Job, first: usize, end: usize) void {
            for (self.first + first..self.first + end) |i| self.write(i) catch |err| {
                self.problem.store(if (err == error.OutOfMemory) @backingInt(std.c.E.NOMEM) else std.c._errno().*, .monotonic);
            };
        }

        fn write(self: *const Job, i: usize) !void {
            const size = self.double.size;
            const across = file.tiles(size)[0];
            const left = i % across * file.edge;
            const top = i / across * file.edge;
            const box = Box{ .left = left, .top = top, .width = @min(file.edge, size[0] - left), .height = @min(file.edge, size[1] - top) };
            const tile = try std.heap.c_allocator.create(Tile);
            defer std.heap.c_allocator.destroy(tile);
            const bytes = std.mem.sliceAsBytes(&tile.codes);
            if (self.light) |light| {
                try self.double.writer.get(bytes, i);
                const covered = self.lay.reaches(box);
                if (covered) try resample(Lit{ .photo = self.photo, .light = light }, self.lay.across, self.lay.down, box, Plain{ .out = &tile.light, .stride = file.edge });
                const held = 65535 * @exp2(-@as(f32, @floatCast(self.double.headroom)));
                const blend = Blend.init(self.double.mix);
                for (0..box.height) |y| for (tile.codes[y * file.edge ..][0..box.width], tile.light[y * file.edge ..][0..box.width], 0..) |*code, second, x| {
                    const photo = &self.double.first;
                    const first = self.double.light.at(photo.open(photo.index(left + x, top + y), sample.wrap(code.*)));
                    const part = if (covered) self.lay.part(box, x, y) else 0;
                    const light_ = blend.at(first, if (part > 0) second else all(0), part);
                    code.* = @as(@Vector(3, u16), @round(panorama.capped(light_ * all(held))));
                };
            } else {
                @memset(bytes, 0);
                for (0..box.height) |y| for (tile.codes[y * file.edge ..][0..box.width], left..) |*code, x| {
                    code.* = sample.bare(self.photo.codes[self.photo.index(x, top + y)]);
                };
            }
            try self.double.writer.put(bytes, i);
        }

        fn run(self: *Job, cancelled: Cancelled) Status {
            const across, const down = file.tiles(self.double.size);
            // Only this thread knows whether the task was cancelled.
            const batch = 64;
            while (self.first < across * down) : (self.first += batch) {
                if (cancelled) |f| if (f()) return .cancelled;
                const count = @min(batch, across * down - self.first);
                strips(self, count, count, Job.tiles);
                const problem = self.problem.load(.monotonic);
                if (problem != 0) {
                    std.c._errno().* = problem;
                    return .disk;
                }
            }
            return .ok;
        }
    };

    fn begin(mix: Mix, recipe: file.Recipe, first: *const Copy, second: *const Copy, original: []const u8, frame: *const Prepared, fd: c_int, room: usize) !*Double {
        const photo = Photo.init(frame, recipe.photos[0].turns);
        const size = [2]usize{ photo.width, photo.height };
        if (!file.withinSizeLimit(size)) return error.Changed;
        if (!std.meta.eql(size, first.full) or frame.colour.storage.len < frame.width * frame.height) return error.Changed;
        const self = try allocator.create(Double);
        errdefer allocator.destroy(self);
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        const keep = self.arena.allocator();
        const headroom = mix.headroom(first, second);
        const light = try Light.init(keep, frame);
        const kept = try photo.kept(keep);
        const header = try file.Header.init(keep, original, &file.neutral, size, headroom, 1, recipe);
        self.* = .{
            .arena = self.arena,
            .mix = mix,
            .size = size,
            .first = kept,
            .light = light,
            .turns = recipe.photos[1].turns,
            .second = second.full,
            .headroom = headroom,
            .writer = try .init(header, fd, room),
        };
        return self;
    }

    fn finish(self: *Double, original: []const u8, frame: *const Prepared, cancelled: Cancelled) !Status {
        const photo = Photo.init(frame, self.turns);
        const size = [2]usize{ photo.width, photo.height };
        if (!std.meta.eql(size, self.second) or frame.colour.storage.len < frame.width * frame.height) return .invalid;
        const light = try Light.init(self.arena.allocator(), frame);
        var job = Job{ .double = self, .photo = photo, .light = &light, .lay = .init(self.mix, self.size, self.size, size, size) };
        const status = job.run(cancelled);
        if (status != .ok) return status;
        try self.writer.header.shots.agree(original);
        try self.writer.finish();
        return .ok;
    }
};

fn failed(err: anyerror) c_int {
    return @backingInt(@as(Status, switch (err) {
        error.OutOfMemory => .memory,
        error.Disk => .disk,
        else => .invalid,
    }));
}

pub export fn sg_picture_create(w: usize, h: usize) ?*Prepared {
    const frame = allocator.create(Prepared) catch return null;
    frame.* = file.neutral;
    frame.finished = true;
    frame.width = w;
    frame.height = h;
    frame.colour.storage = pages.buffer(allocator, sample.Camera, w * h) catch {
        allocator.destroy(frame);
        return null;
    };
    return frame;
}

pub export fn sg_picture_put(frame: *Prepared, pixels: [*]const [4]u16, first: usize, rows: usize) void {
    for (frame.colour.storage[first * frame.width ..][0 .. rows * frame.width], pixels) |*to, from| to.* = sample.wrap(from[0..3].*);
}

pub export fn sg_raw_processed(frame: *const Prepared) bool {
    return frame.model == .iphone and !frame.model.iphone.bayer;
}

/// `full` is the size of the upright original without the turns.
pub export fn sg_light_create(frame: *const Prepared, width: usize, height: usize, edge: usize, turns: c_int, out: *?*Copy) c_int {
    out.* = Copy.init(frame, .{ width, height }, edge, @intCast(@mod(turns, 4))) catch |err| return failed(err);
    return 0;
}

pub export fn sg_light_smaller(light: *const Copy, edge: usize, out: *?*Copy) c_int {
    out.* = light.smaller(edge) catch |err| return failed(err);
    return 0;
}

pub export fn sg_light_release(light: ?*Copy) void {
    if (light) |l| {
        var arena = l.arena;
        arena.deinit();
    }
}

pub export fn sg_light_size(light: *const Copy, size: *[2]usize) void {
    size.* = light.full;
}

pub export fn sg_double_preview(first: *const Copy, second: *const Copy, mix: *const Mix, w: usize, h: usize, cancelled: Cancelled) ?*Prepared {
    if (!mix.valid() or w == 0 or h == 0) return null;
    return preview(first, second, mix.*, .{ w, h }, cancelled) catch null;
}

/// The `lift` that a sandwich starts with.
pub export fn sg_double_lift(first: *const Copy, second: *const Copy, mix: *const Mix) f64 {
    return if (mix.valid()) liftOf(first, second, mix.*) catch 0 else 0;
}

const Named = extern struct { sha256: [*:0]const u8, name: [*:0]const u8, turns: c_int };

pub export fn sg_double_begin(mix: *const Mix, photos: *const [2]Named, first: *const Copy, second: *const Copy, original: [*]const u8, len: usize, frame: *const Prepared, fd: c_int, room: usize, cancelled: Cancelled, out: *?*Double) c_int {
    if (!mix.valid()) return @backingInt(Status.invalid);
    var recipe = file.Recipe{ .amount = mix.amount, .x = mix.x, .y = mix.y, .size = mix.size, .sandwich = mix.sandwich, .lift = mix.lift, .photos = undefined };
    for (&recipe.photos, photos) |*photo, named| photo.* = .{ .sha256 = std.mem.span(named.sha256), .name = std.mem.span(named.name), .turns = @intCast(@mod(named.turns, 4)) };
    const self = Double.begin(mix.*, recipe, first, second, original[0..len], frame, fd, room) catch |err| return failed(err);
    out.* = self;
    var job = Double.Job{ .double = self, .photo = .init(frame, recipe.photos[0].turns) };
    return @backingInt(job.run(cancelled));
}

pub export fn sg_double_finish(self: *Double, original: [*]const u8, len: usize, frame: *const Prepared, cancelled: Cancelled) c_int {
    return @backingInt(self.finish(original[0..len], frame, cancelled) catch |err| return failed(err));
}

pub export fn sg_double_intact(self: *const Double) bool {
    return self.writer.intact() catch false;
}

pub export fn sg_double_release(double: ?*Double) void {
    const self = double orelse return;
    self.arena.deinit();
    allocator.destroy(self);
}

const t = std.testing;
const side = file.edge;

fn testLight(frame: *const Prepared, turns: u2) !*Copy {
    return Copy.init(frame, .{ frame.width, frame.height }, 0, turns);
}

fn testPicture(frame: *const Prepared, out: [][3]f32) !void {
    try t.expectEqual(0, develop.sg_raw_profile_linear(frame, 1, out.ptr, 3 * out.len, &.{}));
}

test "a photo over itself stays that photo, whichever camera took it" {
    const pixels = try t.allocator.create([side * side][3]u16);
    defer t.allocator.destroy(pixels);
    const pictures = try t.allocator.alloc([3]f32, 2 * side * side);
    defer t.allocator.free(pictures);
    const alone = pictures[0 .. side * side];
    const both = pictures[side * side ..];
    for (std.enums.values(@import("camera_profiles.zig").Body)) |body| {
        const frame = file.testFrame(pixels, body);
        const small = try testLight(&frame, 0);
        defer sg_light_release(small);
        const mixed = try preview(small, small, .{ .amount = 0.7, .x = 0, .y = 0, .size = 1 }, .{ side, side }, null);
        defer develop.sg_raw_release(mixed);
        try testPicture(&frame, alone);
        try testPicture(mixed, both);
        var worst: f32 = 0;
        for (alone, both) |a, b| for (a, b) |x, y| {
            worst = @max(worst, @abs(std.math.cbrt(x) - std.math.cbrt(y)));
        };
        errdefer std.debug.print("{t}: {d}\n", .{ body, worst });
        try t.expect(worst < 0.006);
    }
}

// Smooth enough that the sheet's small copy shows the same, and burnt out in places.
fn testScene(pixels: [][3]u16, w: usize, h: usize, seed: f64) Prepared {
    const frame = Prepared{
        .model = .{ .dng = .linear },
        .camera_profile = @import("camera_profiles.zig").all_sensors,
        .input = .{ .built_in = true },
        .width = w,
        .height = h,
        .neutral = .{ 0.5, 1, 0.65 },
        .baseline = 0,
        .noise = .{ .a = @splat(1e-5), .b = @splat(1e-8) },
        .colour = .{ .storage = sample.wrap(pixels) },
    };
    for (pixels, 0..) |*pixel, i| {
        const x = number(i % w) / number(w);
        const y = number(i / w) / number(h);
        const level = 0.55 + 0.5 * @sin(seed + 9 * x + 2 * y) * @cos(seed + 7 * y - x);
        for (pixel, frame.neutral, 0..) |*v, n, c| v.* = @round(65535 * @min(1, level * n * (1.2 + 0.3 * @sin(seed + 5 * x + number(c)))));
    }
    return frame;
}

const temporary = struct {
    const stdio = struct {
        extern fn tmpfile() ?*std.c.FILE;
        extern fn fileno(file: *std.c.FILE) c_int;
    };
};

fn testFile(frames: *const [2]Prepared, small: [2]*const Copy, turns: [2]c_int, mix: Mix) ![]u8 {
    const out = temporary.stdio.tmpfile() orelse return error.Disk;
    defer _ = std.c.fclose(out);
    var double: ?*Double = null;
    defer sg_double_release(double);
    const photos = [2]Named{ .{ .sha256 = "aa", .name = "One.CR3", .turns = turns[0] }, .{ .sha256 = "bb", .name = "Two.NEF", .turns = turns[1] } };
    try t.expectEqual(0, sg_double_begin(&mix, &photos, small[0], small[1], "", 0, &frames[0], temporary.stdio.fileno(out), std.math.maxInt(usize), null, &double));
    try t.expectEqual(0, sg_double_finish(double.?, "", 0, &frames[1], null));
    const writer = &double.?.writer;
    // One bit anywhere gives it away, in the start as well as in a tile.
    try t.expect(sg_double_intact(double.?));
    for ([_]usize{ 4, writer.header.size + 7, writer.header.size + writer.header.starts.len * file.tile_bytes - 1 }) |at| {
        var byte: [1]u8 = undefined;
        try file.transfer(std.c.pread, writer.fd, &byte, at);
        byte[0] ^= 1;
        try file.transfer(std.c.pwrite, writer.fd, &byte, at);
        try t.expect(!sg_double_intact(double.?));
        byte[0] ^= 1;
        try file.transfer(std.c.pwrite, writer.fd, &byte, at);
    }
    const data = try t.allocator.alloc(u8, writer.header.size + writer.header.starts.len * file.tile_bytes);
    errdefer t.allocator.free(data);
    try file.transfer(std.c.pread, writer.fd, data, 0);
    return data;
}

test "the file shows what the sheet showed, with a turned photo that ends inside the frame" {
    const pixels = try t.allocator.alloc([3]u16, 600 * 400 + 500 * 300);
    defer t.allocator.free(pixels);
    const frames = [2]Prepared{ testScene(pixels[0 .. 600 * 400], 600, 400, 1), testScene(pixels[600 * 400 ..], 500, 300, 3) };
    var small: [2]*const Copy = undefined;
    for (&small, &frames, [_]u2{ 0, 1 }) |*s, *frame, turns| s.* = try testLight(frame, turns);
    defer for (small) |s| sg_light_release(@constCast(s));
    for ([_]Mix{
        .{ .amount = 0.7, .x = 0, .y = 0, .size = 1 },
        .{ .amount = 0.5, .x = 0.31, .y = -0.2, .size = 0.6 },
        .{ .amount = 0.3, .x = -0.1, .y = 0.4, .size = 2.2 },
        .{ .amount = 0.7, .x = 0.31, .y = -0.2, .size = 0.6, .sandwich = true, .lift = 0.7 },
        .{ .amount = 0.4, .x = -0.1, .y = 0.4, .size = 2.2, .sandwich = true, .lift = 1.4 },
    }) |mix| {
        const data = try testFile(&frames, small, .{ 0, 1 }, mix);
        defer t.allocator.free(data);
        var made: ?*Prepared = null;
        var size: [2]usize = undefined;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &made, &size[0], &size[1]));
        defer develop.sg_raw_release(made);
        try t.expectEqual([2]usize{ 600, 400 }, size);
        try t.expectEqual(2, sg_merged_kind(data.ptr, data.len));
        try t.expectEqual(0, develop.sg_raw_check(data.ptr, data.len));
        try t.expect(develop.sg_raw_check(data.ptr, data.len - 1) != 0);
        const shown = try preview(small[0], small[1], mix, size, null);
        defer develop.sg_raw_release(shown);
        const pictures = try t.allocator.alloc([3]f32, 2 * 600 * 400);
        defer t.allocator.free(pictures);
        made.?.colour.floor = 0;
        made.?.colour.pooled = 0;
        try testPicture(made.?, pictures[0 .. 600 * 400]);
        try testPicture(shown, pictures[600 * 400 ..]);
        var worst: f32 = 0;
        for (pictures[0 .. 600 * 400], pictures[600 * 400 ..]) |a, b| for (a, b) |x, y| {
            worst = @max(worst, @abs(std.math.cbrt(x) - std.math.cbrt(y)));
        };
        try t.expect(worst < 0.002);
    }
}

const sg_merged_kind = panorama.sg_merged_kind;

/// A sky with a green, a warm and a white part that clipped, from left to right. `part`
/// is how much light the photo got, and with 1 it was rebuilt.
fn testClipped(pixels: [][3]u16, w: usize, h: usize, part: f64, area: *const rebuilt.Area) Prepared {
    var frame = testScene(pixels, w, h, 1);
    if (part == 1) frame.colour.scale = .rebuilt;
    frame.colour.area = area;
    for (pixels, 0..) |*pixel, i| {
        const sky = [3][3]f64{ .{ 0.45, 3.8, 0.55 }, .{ 1.2, 1.9, 0.7 }, .{ 1.3, 2.2, 1.5 } };
        const down = 1 - 0.8 * number(i / w) / number(h);
        for (pixel, sky[3 * (i % w) / w]) |*v, light| v.* = frame.colour.scale.round(65535 * light * down * part).stored;
    }
    return frame;
}

test "a file that Develop can't open is refused by its start alone" {
    var pixels: [600 + 500 * 300][3]u16 = undefined;
    const frames = [2]Prepared{ testScene(pixels[0..600], 600, 1, 1), testScene(pixels[600..], 500, 300, 3) };
    var small: [2]*const Copy = undefined;
    for (&small, &frames) |*s, *frame| s.* = try testLight(frame, 0);
    defer for (small) |s| sg_light_release(@constCast(s));
    const data = try testFile(&frames, small, .{ 0, 0 }, .{ .amount = 0.7, .x = 0, .y = 0, .size = 1 });
    defer t.allocator.free(data);
    try t.expectEqual(2, sg_merged_kind(data.ptr, data.len));
    try t.expect(develop.sg_raw_check(data.ptr, data.len) != 0);
}

test "rebuilt light keeps its colour under and over another photo, however many channels had clipped" {
    const w = 300;
    const h = 200;
    const pixels = try t.allocator.alloc([3]u16, 4 * w * h);
    defer t.allocator.free(pixels);
    const whole = rebuilt.Area{ .cells = @splat(255) };
    const sky = testClipped(pixels[0 .. w * h], w, h, 1, &whole);
    // The same sky with two stops less light never clipped.
    const darker = testClipped(pixels[w * h ..][0 .. w * h], w, h, 0.25, &rebuilt.none);
    const other = testScene(pixels[2 * w * h ..][0 .. w * h], w, h, 4);
    const lit = try testLight(&sky, 0);
    defer sg_light_release(lit);
    const truth = try testLight(&darker, 0);
    defer sg_light_release(truth);
    for (truth.pixels) |*pixel| for (pixel) |*v| {
        v.* *= 4;
    };
    truth.peak = lit.peak;
    for (lit.pixels, truth.pixels) |a, b| for (a, b) |x, y| {
        try t.expectApproxEqRel(@as(f32, y), @as(f32, x), 0.004);
        try t.expect(x <= lit.peak * 1.001);
    };
    const over = try testLight(&other, 0);
    defer sg_light_release(over);
    const pictures = try t.allocator.alloc([3]f32, 2 * w * h);
    defer t.allocator.free(pictures);
    const recovery = stages.Settings{ .highlights = -100 };
    for ([_]bool{ false, true }) |sandwich| for ([_]bool{ false, true }) |above| {
        const mix = Mix{ .amount = 0.6, .x = 0, .y = 0, .size = 1, .sandwich = sandwich };
        const frames = if (above) [2]Prepared{ other, sky } else .{ sky, other };
        const small = if (above) [2]*const Copy{ over, lit } else .{ lit, over };
        const shown = try preview(small[0], small[1], mix, .{ w, h }, null);
        defer develop.sg_raw_release(shown);
        const should = try preview(if (above) over else truth, if (above) truth else over, mix, .{ w, h }, null);
        defer develop.sg_raw_release(should);
        const data = try testFile(&frames, small, .{ 0, 0 }, mix);
        defer t.allocator.free(data);
        var made: ?*Prepared = null;
        var size: [2]usize = undefined;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &made, &size[0], &size[1]));
        defer develop.sg_raw_release(made);
        made.?.colour.floor = 0;
        made.?.colour.pooled = 0;
        // Highlights asks how bright the photo is, and the window has no edits.
        should.meter = made.?.meter;
        shown.meter = made.?.meter;
        for ([_]develop.Settings{ .{}, .{ .exposure_ev = -2 }, .{ .develop = &recovery } }) |edits| {
            for ([_]*const Prepared{ should, shown, made.? }, 0..) |frame, i| {
                const picture = pictures[if (i == 0) 0 else w * h..][0 .. w * h];
                try t.expectEqual(0, develop.sg_raw_profile_linear(frame, 1, picture.ptr, 3 * picture.len, &edits));
                if (i == 0) continue;
                var worst: f64 = 0;
                for (pictures[0 .. w * h], picture) |a, b| worst = @max(worst, distance(.{ a[0], a[1], a[2] }, .{ b[0], b[1], b[2] }));
                errdefer std.debug.print("{s} sandwich {} above {} exposure {d} highlights {}: {d:.4}\n", .{ if (i == 1) "window" else "file", sandwich, above, edits.exposure_ev, edits.develop != null, worst });
                try t.expect(worst < 0.004);
            }
        }
    };
}

test "a sky that was white before it was rebuilt is white at half exposure, two stops down and with Highlights" {
    const w = 300;
    const h = 200;
    const pixels = try t.allocator.alloc([3]u16, 2 * w * h);
    defer t.allocator.free(pixels);
    const whole = rebuilt.Area{ .cells = @splat(255) };
    const black = testScene(pixels[w * h ..], w, h, 4);
    @memset(pixels[w * h ..], @splat(0));
    const night = try testLight(&black, 0);
    defer sg_light_release(night);
    const pictures = try t.allocator.alloc([3]f32, w * h);
    defer t.allocator.free(pictures);
    const recovery = stages.Settings{ .highlights = -100 };
    // The second leaves less light than a burnt place counts.
    for ([_][3]f64{ .{ 0.5, 1, 0.65 }, .{ 0.85, 1, 0.9 } }) |neutral| for ([_]bool{ false, true }) |above| {
        var sky = testScene(pixels[0 .. w * h], w, h, 1);
        sky.neutral = neutral;
        sky.colour.scale = .rebuilt;
        sky.colour.area = &whole;
        // Where all three clip they meet at one level, here at the weakest channel's white.
        for (pixels[0 .. w * h]) |*pixel| for (pixel, neutral) |*v, n| {
            v.* = sky.colour.scale.round(65535 * n / neutral[0]).stored;
        };
        const lit = try testLight(&sky, 0);
        defer sg_light_release(lit);
        const mix = Mix{ .amount = 0.5, .x = 0, .y = 0, .size = 1 };
        const small = if (above) [2]*const Copy{ night, lit } else .{ lit, night };
        const shown = try preview(small[0], small[1], mix, .{ w, h }, null);
        defer develop.sg_raw_release(shown);
        const data = try testFile(&if (above) [2]Prepared{ black, sky } else .{ sky, black }, small, .{ 0, 0 }, mix);
        defer t.allocator.free(data);
        var made: ?*Prepared = null;
        var size: [2]usize = undefined;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &made, &size[0], &size[1]));
        defer develop.sg_raw_release(made);
        for ([_]develop.Settings{ .{}, .{ .exposure_ev = -2 }, .{ .develop = &recovery } }) |edits| for ([_]*const Prepared{ shown, made.? }) |frame| {
            try t.expectEqual(0, develop.sg_raw_profile_linear(frame, 1, pictures.ptr, 3 * pictures.len, &edits));
            for (pictures) |pixel| {
                errdefer std.debug.print("above {} exposure {d}: {any}\n", .{ above, edits.exposure_ev, pixel });
                // No tint, and as bright as white can be there.
                try t.expect(@reduce(.Max, @as(RGB, pixel)) - @reduce(.Min, @as(RGB, pixel)) < 0.004 * @reduce(.Max, @as(RGB, pixel)));
                if (edits.exposure_ev == 0 and edits.develop == null) try t.expect(pixel[1] > 0.95);
            }
        };
    };
}

test "a turned photo that was rebuilt on one side only keeps its light in every tile of the file" {
    const w = file.edge + 90;
    const h = file.edge + 170;
    const pixels = try t.allocator.alloc([3]u16, 2 * w * h);
    defer t.allocator.free(pixels);
    var area = rebuilt.Area{ .cells = @splat(0) };
    for (&area.cells, 0..) |*cell, i| cell.* = if (i % 128 < 40 or i / 128 > 90) 255 else 0;
    const frames = [2]Prepared{ testClipped(pixels[0 .. w * h], w, h, 1, &area), testClipped(pixels[w * h ..], w, h, 1, &area) };
    for ([_][2]u2{ .{ 1, 3 }, .{ 2, 0 }, .{ 0, 2 } }) |turns| {
        var small: [2]*const Copy = undefined;
        for (&small, &frames, turns) |*s, *frame, turn| s.* = try testLight(frame, turn);
        defer for (small) |s| sg_light_release(@constCast(s));
        const mix = Mix{ .amount = 0.7, .x = 0, .y = 0, .size = 1 };
        const data = try testFile(&frames, small, .{ turns[0], turns[1] }, mix);
        defer t.allocator.free(data);
        var made: ?*Prepared = null;
        var size: [2]usize = undefined;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &made, &size[0], &size[1]));
        defer develop.sg_raw_release(made);
        const shown = try preview(small[0], small[1], mix, size, null);
        defer develop.sg_raw_release(shown);
        for (shown.colour.averages, sample.bare(made.?.colour.storage[0..shown.colour.averages.len])) |a, b| for (@as([3]f32, a), b) |x, y| {
            try t.expectApproxEqAbs(x, @as(f32, @floatFromInt(y)), 1 + x / 500);
        };
    }
}

test "where nothing was rebuilt a burnt place is as in any other photo" {
    const w = 60;
    const h = 40;
    var pixels: [2][w * h][3]u16 = undefined;
    const bent = testClipped(&pixels[0], w, h, 1, &rebuilt.none);
    var plain = testClipped(&pixels[1], w, h, 1, &rebuilt.none);
    for (&pixels[1]) |*pixel| pixel.* = @as(@Vector(3, u16), @intCast(@min(sample.Scale.rebuilt.openRgb(sample.wrap(pixel.*)), @as(@Vector(3, u32), @splat(65535)))));
    plain.colour.scale = .{};
    const one = try testLight(&bent, 0);
    defer sg_light_release(one);
    const two = try testLight(&plain, 0);
    defer sg_light_release(two);
    try t.expectEqualSlices([3]f16, two.pixels, one.pixels);
}

test "swapped at half and half is the same picture, and twice is as before" {
    const pixels = try t.allocator.alloc([3]u16, 2 * 300 * 200);
    defer t.allocator.free(pixels);
    const frames = [2]Prepared{ testScene(pixels[0 .. 300 * 200], 300, 200, 1), testScene(pixels[300 * 200 ..], 300, 200, 4) };
    const one = try testLight(&frames[0], 0);
    defer sg_light_release(one);
    const two = try testLight(&frames[1], 0);
    defer sg_light_release(two);
    for ([_]bool{ false, true }) |sandwich| {
        const mix = Mix{ .amount = 0.5, .x = 0, .y = 0, .size = 1, .sandwich = sandwich };
        const there = try preview(one, two, mix, .{ 300, 200 }, null);
        defer develop.sg_raw_release(there);
        const back = try preview(two, one, mix, .{ 300, 200 }, null);
        defer develop.sg_raw_release(back);
        for (there.colour.averages, back.colour.averages) |a, b| try t.expectEqual(a, b);
        try t.expectApproxEqAbs(try liftOf(one, two, mix), try liftOf(two, one, mix), 1e-3);
    }
}

/// One light everywhere.
fn testEven(light: f16, size: [2]usize) !*Copy {
    const pixels = try t.allocator.alloc([3]u16, size[0] * size[1]);
    defer t.allocator.free(pixels);
    const frame = testScene(pixels, size[0], size[1], 0);
    const small = try testLight(&frame, 0);
    @memset(small.pixels, @splat(light));
    return small;
}

test "a sandwich starts as bright as the double exposure, and grey stays grey" {
    var pixels: [2][300 * 200][3]u16 = undefined;
    const frames = [2]Prepared{ testScene(&pixels[0], 300, 200, 1), testScene(&pixels[1], 300, 200, 4) };
    const one = try testLight(&frames[0], 0);
    defer sg_light_release(one);
    const two = try testLight(&frames[1], 0);
    defer sg_light_release(two);
    const pictures = try t.allocator.alloc([3]f32, 300 * 200);
    defer t.allocator.free(pictures);
    for ([_]f64{ 0.1, 0.5, 0.7, 0.9 }) |amount| {
        var mix = Mix{ .amount = amount, .x = 0.2, .y = -0.1, .size = 0.9 };
        var means: [2]f64 = @splat(0);
        for (&means, [_]bool{ false, true }) |*mean, sandwich| {
            mix.sandwich = sandwich;
            if (sandwich) mix.lift = try liftOf(one, two, mix);
            const shown = try preview(one, two, mix, .{ 300, 200 }, null);
            defer develop.sg_raw_release(shown);
            try testPicture(shown, pictures);
            for (pictures) |pixel| mean.* += 116 * std.math.cbrt(0.288 * pixel[0] + 0.7119 * pixel[1]) - 16;
            mean.* /= 300 * 200;
        }
        try t.expectApproxEqAbs(means[0], means[1], 0.3);
    }
    const card = try testEven(grey, .{ 8, 8 });
    defer sg_light_release(card);
    const night = try testEven(0, .{ 8, 8 });
    defer sg_light_release(night);
    const mix = Mix{ .amount = 0.7, .x = 0, .y = 0, .size = 1, .sandwich = true };
    try t.expectApproxEqAbs(0, try liftOf(card, card, mix), 1e-3);
    for (@as([3]f32, Blend.init(mix).at(all(grey), all(grey), 1))) |v| try t.expectApproxEqAbs(grey, v, 1e-6);
    // Nothing there gets brighter.
    try t.expectEqual(0, try liftOf(night, night, mix));
}

/// Every colour of an 8-bit sRGB picture, coarsely, as ProPhoto codes.
fn testColours(pixels: *[32 * 32 * 32][3]u16) void {
    const primaries = [3]Vec{ .{ 0.529280, 0.098377, 0.016873 }, .{ 0.330095, 0.873468, 0.117679 }, .{ 0.140625, 0.028155, 0.865448 } };
    for (pixels, 0..) |*pixel, i| {
        var light: Vec = @splat(0);
        for (primaries, [_]usize{ i % 32, i / 32 % 32, i / 1024 }) |primary, step| {
            const v = number(step) / 31;
            light += primary * @as(Vec, @splat(if (v > 0.04045) std.math.pow(f64, (v + 0.055) / 1.055, 2.4) else v / 12.92));
        }
        pixel.* = @import("import_scene.zig").proPhotoCodes(light);
    }
}

test "a finished picture over itself looks the same, and its burnt parts stay white" {
    const pixels = try t.allocator.create([32 * 32 * 32][3]u16);
    defer t.allocator.destroy(pixels);
    testColours(pixels);
    var frame = file.neutral;
    frame.finished = true;
    frame.width = 256;
    frame.height = 128;
    frame.colour.storage = sample.wrap(pixels);
    const small = try testLight(&frame, 0);
    defer sg_light_release(small);
    const mixed = try preview(small, small, .{ .amount = 0.7, .x = 0, .y = 0, .size = 1 }, .{ 256, 128 }, null);
    defer develop.sg_raw_release(mixed);
    const shown = try t.allocator.alloc([3]f32, pixels.len);
    defer t.allocator.free(shown);
    try testPicture(mixed, shown);
    const far = try t.allocator.alloc(f64, pixels.len);
    defer t.allocator.free(far);
    for (far, shown, pixels) |*v, is, codes| {
        var was: [3]f64 = undefined;
        for (&was, codes) |*c, code| c.* = sdr.tables().decode[code];
        v.* = if (@reduce(.Min, @as(@Vector(3, u16), codes)) > 63000) 0 else distance(.{ is[0], is[1], is[2] }, was);
    }
    std.mem.sortUnstable(f64, far, {}, std.sort.asc(f64));
    errdefer std.debug.print("half {d:.4} 95% {d:.4} 99.9% {d:.4} most {d:.4}\n", .{ far[far.len / 2], far[far.len * 95 / 100], far[far.len * 999 / 1000], far[far.len - 1] });
    try t.expect(far[far.len / 2] < 0.002 and far[far.len * 95 / 100] < 0.01);
    // White alone, over black, half each.
    const white = sky: {
        for (pixels) |*pixel| pixel.* = @splat(65535);
        break :sky try testLight(&frame, 0);
    };
    defer sg_light_release(white);
    const night = try testEven(0, .{ 256, 128 });
    defer sg_light_release(night);
    const half = try preview(white, night, .{ .amount = 0.5, .x = 0, .y = 0, .size = 1 }, .{ 256, 128 }, null);
    defer develop.sg_raw_release(half);
    try testPicture(half, shown);
    for (shown) |pixel| for (pixel) |v| try t.expect(v > 0.95);
}

test "a burnt sky stays white under a black photo" {
    var pixels: [2][64][3]u16 = .{ @splat(@splat(65535)), @splat(@splat(0)) };
    var frames: [2]Prepared = undefined;
    for (&frames, &pixels) |*frame, *own| {
        frame.* = testScene(own, 8, 8, 0);
        own.* = @splat(@splat(if (frame == &frames[0]) 65535 else 0));
    }
    const sky = try testLight(&frames[0], 0);
    defer sg_light_release(sky);
    const black = try testLight(&frames[1], 0);
    defer sg_light_release(black);
    const mixed = try preview(sky, black, .{ .amount = 0.5, .x = 0, .y = 0, .size = 1 }, .{ 8, 8 }, null);
    defer develop.sg_raw_release(mixed);
    var picture: [64][3]f32 = undefined;
    try testPicture(mixed, &picture);
    for (picture) |pixel| for (pixel) |v| try t.expect(v > 0.97);
}

test "an enlarged lamp gets no dark ring, and nothing beside the photo counts" {
    const small = blk: {
        var pixels: [40 * 20][3]u16 = undefined;
        const frame = testScene(&pixels, 40, 20, 0);
        for (&pixels, 0..) |*pixel, i| pixel.* = @splat(if (i % 40 / 4 % 2 == 0) 3000 else 30000);
        break :blk try testLight(&frame, 0);
    };
    defer sg_light_release(small);
    var low: [3]f32 = @splat(9);
    var high: [3]f32 = @splat(0);
    for (small.pixels) |pixel| for (pixel, &low, &high) |v, *l, *h| {
        l.* = @min(l.*, v);
        h.* = @max(h.*, v);
    };
    const wall = blk: {
        const pixels = try t.allocator.alloc([3]u16, 400 * 200);
        defer t.allocator.free(pixels);
        const frame = testScene(pixels, 400, 200, 0);
        break :blk try testLight(&frame, 0);
    };
    defer sg_light_release(wall);
    for ([_]Mix{ .{ .amount = 0, .x = 0.013, .y = 0.02, .size = 3.7 }, .{ .amount = 0, .x = 0.3, .y = 0, .size = 0.41 } }) |mix| {
        const mixed = try preview(wall, small, mix, .{ 400, 200 }, null);
        defer develop.sg_raw_release(mixed);
        const white: f32 = @floatCast(65535 * @exp2(-mixed.headroom.?));
        for (mixed.colour.averages, 0..) |pixel, i| for (@as([3]f32, pixel / all(white)), low, high) |v, l, h| {
            const inside = mix.size > 1 or (i % 400 > 239 and i % 400 < 400 and i / 400 > 60 and i / 400 < 140);
            try t.expect(v <= h * 1.0001 and (!inside or v >= l * 0.9999));
            if (mix.size < 1 and (i % 400 < 236 or i / 400 < 57)) try t.expectEqual(0, v);
        };
    }
}

test "a photo of a few pixels by ten thousand still has a picture, in front or behind" {
    const plain = try testEven(0.3, .{ 60, 40 });
    defer sg_light_release(plain);
    for (1..41) |short| for ([_][2]usize{ .{ 10_000, short }, .{ short, 10_000 } }) |full| {
        const whole = try testEven(0.3, full);
        defer sg_light_release(whole);
        for ([_]usize{ 2048, 640, 48 }) |edge| {
            const thin = try whole.smaller(edge);
            defer sg_light_release(thin);
            try t.expectEqual([2]usize{ edge, edge }, .{ @max(thin.width, thin.height), @max(edge, thin.width * thin.height / edge) });
            for (thin.pixels) |pixel| try t.expectApproxEqRel(0.3, pixel[1], 0.01);
            for ([_]bool{ false, true }) |sandwich| for ([_][2]*const Copy{ .{ thin, plain }, .{ plain, thin }, .{ thin, thin } }) |pair| {
                var mix = Mix{ .amount = 0.5, .x = 0, .y = 0, .size = 1, .sandwich = sandwich };
                mix.lift = if (sandwich) try liftOf(pair[0], pair[1], mix) else 0;
                try t.expect(std.math.isFinite(mix.lift));
                const mixed = try preview(pair[0], pair[1], mix, .{ pair[0].width, pair[0].height }, null);
                defer develop.sg_raw_release(mixed);
                const white: f32 = @floatCast(65535 * @exp2(-mixed.headroom.?));
                const first = mixed.colour.averages[0][1] / white;
                try t.expect(first > 0.05 and first < 1);
                for (mixed.colour.averages) |pixel| try t.expectApproxEqRel(first, pixel[1] / white, 0.01);
            };
        }
    };
}

test "a photo of a few pixels by ten thousand gets a file that opens, in front or behind" {
    const pixels = try t.allocator.alloc([3]u16, 10_000 * 40 + 60 * 40);
    defer t.allocator.free(pixels);
    const plain = testScene(pixels[10_000 * 40 ..], 60, 40, 1);
    for (1..41) |short| for ([_][2]usize{ .{ 10_000, short }, .{ short, 10_000 } }) |full| for ([_]usize{ 0, 1 }) |front| {
        const thin = testScene(pixels[0 .. 10_000 * short], full[0], full[1], 3);
        const frames = if (front == 0) [2]Prepared{ thin, plain } else [2]Prepared{ plain, thin };
        var small: [2]*const Copy = undefined;
        for (&small, &frames) |*s, *frame| s.* = try Copy.init(frame, .{ frame.width, frame.height }, 2048, 0);
        defer for (small) |s| sg_light_release(@constCast(s));
        const data = try testFile(&frames, small, .{ 0, 0 }, .{ .amount = 0.5, .x = 0.1, .y = 0, .size = 1, .sandwich = short % 2 == 0 });
        defer t.allocator.free(data);
        // The window refuses a frame of one pixel.
        try t.expectEqual(front == 1 or short > 1, develop.sg_raw_check(data.ptr, data.len) == 0);
        if (short == 1) continue;
        var made: ?*Prepared = null;
        var size: [2]usize = undefined;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &made, &size[0], &size[1]));
        defer develop.sg_raw_release(made);
        try t.expectEqual(if (front == 0) full else [2]usize{ 60, 40 }, size);
    };
}

test "a lamp at night leaves no black specks in a sandwich" {
    const night = 0.002;
    var pixels: [40 * 20][3]u16 = undefined;
    const frame = testScene(&pixels, 40, 20, 0);
    const lamps = try testLight(&frame, 0);
    defer sg_light_release(lamps);
    for (lamps.pixels, 0..) |*pixel, i| pixel.* = @splat(if (i % 40 / 3 % 4 == 0 and i / 40 / 3 % 2 == 0) 4 else night);
    // A dark ring from a sharper resize would go below zero here, times the wall black.
    for ([_][2]usize{ .{ 400, 200 }, .{ 57, 29 }, .{ 17, 9 } }) |size| for ([_]f64{ 1, 1.9 }) |scale| {
        const wall = try testEven(0.3, size);
        defer sg_light_release(wall);
        const mix = Mix{ .amount = 0.5, .x = 0.013, .y = 0.02, .size = scale, .sandwich = true };
        const over = try preview(wall, lamps, mix, size, null);
        defer develop.sg_raw_release(over);
        const least: [3]f32 = Blend.init(mix).at(all(0.3), all(night), 1);
        const one: f32 = @floatCast(65535 * @exp2(-over.headroom.?));
        for (over.colour.averages) |pixel| for (@as([3]f32, pixel / all(one)), least) |v, l| try t.expect(v >= l * 0.999);
    };
    // Nor does a pixel without any light in a photo that hardly counts.
    const faint = Blend.init(.{ .amount = 0.9, .x = 0, .y = 0, .size = 1, .sandwich = true });
    try t.expect(faint.at(all(0.3), all(0), 1)[1] > 0.3 * faint.at(all(0.3), all(night), 1)[1]);
}

test "a second photo on black shows no frame, in the window and in the file" {
    const pixels = try t.allocator.alloc([3]u16, 600 * 400 + 90 * 60);
    defer t.allocator.free(pixels);
    const frames = [2]Prepared{ testScene(pixels[0 .. 600 * 400], 600, 400, 1), testScene(pixels[600 * 400 ..], 90, 60, 3) };
    // A moon in the middle of the night.
    for (pixels[600 * 400 ..], 0..) |*pixel, i| pixel.* = @splat(if (std.math.hypot(number(i % 90) - 45, number(i / 90) - 30) < 10) 40000 else 0);
    const one = try testLight(&frames[0], 0);
    defer sg_light_release(one);
    const moon = try testLight(&frames[1], 0);
    defer sg_light_release(moon);
    const none = try testEven(0, .{ 8, 8 });
    defer sg_light_release(none);
    for ([_]f64{ 0.1, 0.3, 0.7 }) |amount| {
        const mix = Mix{ .amount = amount, .x = 0.1, .y = 0.05, .size = 0.5 };
        const data = try testFile(&frames, .{ one, moon }, .{ 0, 0 }, mix);
        defer t.allocator.free(data);
        var made: ?*Prepared = null;
        var size: [2]usize = undefined;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &made, &size[0], &size[1]));
        defer develop.sg_raw_release(made);
        const window = try preview(one, moon, mix, size, null);
        defer develop.sg_raw_release(window);
        const alone = try t.allocator.alloc(sdr.Linear, size[0] * size[1]);
        defer t.allocator.free(alone);
        const held = 65535 * @exp2(-window.headroom.?);
        try Preview.run(one, one, .{ .amount = amount, .x = 5, .y = 0, .size = 1 }, size, held, null, alone);
        for (alone, window.colour.averages, sample.bare(made.?.colour.storage[0..alone.len]), 0..) |a, b, c, i| {
            // The frame is 300 by 200 around 360, 220. The moon has a third of its height.
            if (std.math.hypot(number(i % 600) - 360, number(i / 600) - 220) < 45) continue;
            for (@as([3]f32, a), @as([3]f32, b), c) |x, y, z| {
                try t.expectEqual(x, y);
                // The window keeps its light in half precision, eleven bits.
                try t.expectApproxEqAbs(x, @as(f32, @floatFromInt(z)), 1 + x / 1000);
            }
        }
    }
}

test "the window shows a night full of lamps as Develop shows the file" {
    const w = 1200;
    const h = 800;
    const pixels = try t.allocator.alloc([3]u16, 2 * w * h);
    defer t.allocator.free(pixels);
    const frames = [2]Prepared{ testScene(pixels[0 .. w * h], w, h, 1), testScene(pixels[w * h ..], w, h, 4) };
    var random = std.Random.DefaultPrng.init(7);
    // Lamps, their night and its noise, thicker from left to right.
    for (pixels, 0..) |*pixel, i| {
        const lamp = random.random().float(f64) < 0.2 * number(i % w) / w;
        for (pixel, [_]f64{ 32000, 60000, 38000 }) |*v, bright| {
            const light = if (lamp) bright else number(v.*) / 40;
            v.* = @round(std.math.clamp(light + random.random().floatNorm(f64) * (30 + @sqrt(light)), 0, 65535));
        }
    }
    var lights: [2]*const Copy = undefined;
    for (&lights, &frames) |*light, *frame| light.* = try testLight(frame, 0);
    defer for (lights) |light| sg_light_release(@constCast(light));
    const pictures = try t.allocator.alloc([3]f32, 2 * w * h);
    defer t.allocator.free(pictures);
    const apart = try t.allocator.alloc(f64, w * h);
    defer t.allocator.free(apart);
    for ([_][4]f64{ .{ 0.7, 0, 0, 1 }, .{ 0.3, 0.31, -0.2, 0.6 }, .{ 0.5, -0.1, 0.4, 2.2 }, .{ 0.15, 0, 0, 1 } }) |at| for ([_]bool{ false, true }) |sandwich| {
        const mix = Mix{ .amount = at[0], .x = at[1], .y = at[2], .size = at[3], .sandwich = sandwich };
        const data = try testFile(&frames, lights, .{ 0, 0 }, mix);
        defer t.allocator.free(data);
        var made: ?*Prepared = null;
        var full: [2]usize = undefined;
        try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &made, &full[0], &full[1]));
        defer develop.sg_raw_release(made);
        // So Colour Noise starts at 0.
        try t.expect(file.noiseReduced(data));
        for ([_][2]usize{ .{ 750, 500 }, .{ 300, 200 } }) |size| {
            var reduced: ?*Prepared = null;
            try t.expectEqual(0, develop.sg_raw_colour_reduce(made.?, size[0], size[1], 0, 50, 50, &reduced));
            defer develop.sg_raw_release(reduced);
            const shown = try preview(lights[0], lights[1], mix, size, null);
            defer develop.sg_raw_release(shown);
            const count = size[0] * size[1];
            try testPicture(reduced.?, pictures[0..count]);
            try testPicture(shown, pictures[count..][0..count]);
            const far = apart[0..count];
            for (far, pictures[0..count], pictures[count..][0..count]) |*v, a, b| v.* = distance(.{ a[0], a[1], a[2] }, .{ b[0], b[1], b[2] });
            std.mem.sortUnstable(f64, far, {}, std.sort.asc(f64));
            errdefer std.debug.print("{any} {d} sandwich {}: half {d:.4} 99.9% {d:.4}\n", .{ at, size[0], sandwich, far[count / 2], far[count * 999 / 1000] });
            try t.expect(far[count / 2] < 0.001 and far[count * 999 / 1000] < 0.005);
        }
    };
}
