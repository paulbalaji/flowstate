//! Double exposures: the light of two photos on one frame. The first photo gives
//! the frame and the second lies over it. The sheet mixes small copies, the file
//! gets both at full size through the same steps.
const std = @import("std");
const sdr = @import("sdr_profile.zig");
const develop = @import("raw_develop.zig");
const panorama = @import("panorama.zig");
const seams = @import("panorama_seams.zig");
const file = @import("merged_file.zig");
const curves = @import("dcp_curve.zig");
const strips = @import("develop.zig").strips;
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
    fn headroom(self: Mix, first: *const Small, second: *const Small) f64 {
        const most = Blend.init(self).at(all(first.peak), all(second.peak), 1);
        return @log2(@max(1, @reduce(.Max, most)));
    }
};

/// What the light of two photos gives together.
const Blend = struct {
    share: f32,
    sandwich: bool,
    /// How much each photo's densities count. The larger share counts in full.
    powers: [2]f32,
    /// Where each photo's bright parts are held back, the sooner the more the other counts.
    whites: [2]f32,
    light: f32,

    fn init(mix: Mix) Blend {
        const a: f32 = @floatCast(@min(1, 2 * mix.amount));
        const b: f32 = @floatCast(@min(1, 2 - 2 * mix.amount));
        var self = Blend{ .share = @floatCast(mix.amount), .sandwich = mix.sandwich, .powers = .{ a, b }, .whites = .{ 0.25 / b, 0.25 / a }, .light = 0 };
        if (mix.sandwich) self.light = @log(@as(f32, grey)) + @as(f32, @floatCast(mix.lift)) * std.math.ln2 - @reduce(.Max, self.density(all(grey), all(grey)));
        return self;
    }

    fn density(self: *const Blend, first: RGB, second: RGB) RGB {
        var sum = all(0);
        // A photo that doesn't count leaves the other without a limit.
        for ([2]RGB{ first, second }, self.powers, self.whites) |light, power, white| if (power > 0) {
            sum += all(power) * @log(held(@max(light, all(darkest)), white));
        };
        return sum;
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
    fn at(self: *const Blend, first: RGB, second: RGB, part: f32) RGB {
        if (!self.sandwich) return first * all(self.share) + second * all((1 - self.share) * part);
        const other = all(grey) + (second - all(grey)) * all(part);
        return @exp(self.density(first, other) + all(self.light));
    }
};

/// Our own Colour, as a double exposure goes through it, and the way back.
const Colour = struct {
    tables: *develop.ProfileTables,
    job: sdr.Render,

    fn init(arena: std.mem.Allocator, frame: *const Prepared) !Colour {
        const tables = try arena.create(develop.ProfileTables);
        return .{ .tables = tables, .job = try develop.profileJob(frame, .{}, tables, &.{}, null) };
    }

    fn at(self: *const Colour, light: [3]f64) [3]f64 {
        return self.job.colour(light, 1);
    }

    fn response(self: *const Colour, x: f64) f64 {
        return @import("profile_render.zig").lookup(&self.tables.tone, x);
    }

    fn unresponse(self: *const Colour, y: f64) f64 {
        const samples = &self.tables.tone;
        const i = std.sort.upperBound(f64, samples[1..4096], y, compare);
        return (number(i) + (y - samples[i]) / (samples[i + 1] - samples[i])) / 4096;
    }

    fn compare(y: f64, sample: f64) std.math.Order {
        return std.math.order(y, sample);
    }

    /// Light close to `start` that shows as `aim`. The tone curve gets most of the
    /// way, a few rounds the rest, and none may lead further off. Light above white
    /// stays, as white doesn't tell how bright it was.
    fn back(self: *const Colour, start: [3]f64, aim: [3]f64) [3]f64 {
        var best = start;
        var shown = self.at(best);
        var error_ = distance(shown, aim);
        var step: f64 = 1;
        for (0..10) |_| {
            if (error_ < 0.001) break;
            var clipped: [3]f64 = undefined;
            for (&clipped, best) |*v, x| v.* = std.math.clamp(x, 0, 1);
            var toned = curves.applyTone(clipped, self, response);
            for (&toned, shown, aim) |*v, is, should| v.* = std.math.clamp(v.* + step * (should - is), 0, 0.9995);
            var next = curves.applyTone(toned, self, unresponse);
            for (&next, start) |*v, x| if (x >= 1) {
                v.* = x;
            };
            const seen = self.at(next);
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
};

/// Turns a photo's camera values into light on one scale for all photos: linear
/// ProPhoto, white balanced as shot and exposed as Colour exposes that camera,
/// before its curve. 1 is white.
const Light = struct {
    camera: Colour,
    plain: Colour,
    neutral: RGB,
    /// Colour has no step of its own for this camera after the matrix.
    exact: bool,

    fn init(arena: std.mem.Allocator, frame: *const Prepared) !Light {
        const camera = try Colour.init(arena, frame);
        const job = &camera.job;
        return .{
            .camera = camera,
            .plain = try .init(arena, &file.neutral),
            .neutral = @floatCast(@as(Vec, job.transform.neutral)),
            .exact = job.exposure.gain == 1 and !job.exposure.lift and !job.soften_green and job.sensor.matrix_only == .colour,
        };
    }

    fn at(self: *const Light, code: RGB) RGB {
        const light: Vec = self.camera.job.matrixLight(@as(Vec, panorama.recovered(code, self.neutral)), 1) catch return all(0);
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
        if (!self.exact) out = self.plain.back(out, self.camera.at(light));
        const cut = @reduce(.Min, seams.cutBy(code));
        if (cut > 0) out += (@as(Vec, @splat(@max(burnt, high))) - out) * @as(Vec, @splat(cut));
        return @floatCast(out);
    }

    /// No camera value is brighter.
    fn peak(self: *const Light) f32 {
        var high: f32 = burnt;
        for (0..8) |i| high = @max(high, @reduce(.Max, self.at(.{ @floatFromInt(i & 1), @floatFromInt(i >> 1 & 1), @floatFromInt(i >> 2) })));
        return high;
    }
};

/// A photo's camera values as the photographer sees it, with the quarter turns.
const Photo = struct {
    frame: *const Prepared,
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
            .frame = frame,
            .width = size[0],
            .height = size[1],
            .origin = @intCast(frame.sensorIndex(corner[0], corner[1])),
            .right = right[0] * step[0] + right[1] * step[1],
            .down = down[0] * step[0] + down[1] * step[1],
        };
    }

    fn index(self: *const Photo, x: usize, y: usize) usize {
        return @intCast(self.origin + @as(isize, @intCast(x)) * self.right + @as(isize, @intCast(y)) * self.down);
    }

    fn code(self: *const Photo, x: usize, y: usize) RGB {
        const i = self.index(x, y);
        const plane = &self.frame.colour;
        const value: RGB = if (plane.averages.len != 0) plane.averages[i] else @floatFromInt(@as(@Vector(3, u16), plane.storage[i]));
        return value / all(65535);
    }
};

const Lit = struct {
    photo: Photo,
    light: *const Light,

    fn row(self: Lit, y: usize, x: usize, out: []RGB) void {
        for (out, x..) |*v, i| v.* = self.light.at(self.photo.code(i, y));
    }
};

/// One photo's light, small enough for the sheet to keep several.
pub const Small = struct {
    arena: std.heap.ArenaAllocator,
    pixels: [][3]f16,
    width: usize,
    height: usize,
    /// Of the original, turned.
    full: [2]usize,
    peak: f32,

    fn init(frame: *const Prepared, full: [2]usize, edge: usize, turns: u2) !*Small {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const keep = arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const light = try Light.init(scratch.allocator(), frame);
        const photo = Photo.init(frame, turns);
        const scale = @min(1, number(edge) / number(@max(photo.width, photo.height)));
        const self = try keep.create(Small);
        const w: usize = @round(number(photo.width) * scale);
        const h: usize = @round(number(photo.height) * scale);
        self.* = .{
            .arena = undefined,
            .pixels = try keep.alloc([3]f16, w * h),
            .width = w,
            .height = h,
            .full = if (turns % 2 == 0) full else .{ full[1], full[0] },
            .peak = light.peak(),
        };
        const across = Axis{ .step = number(photo.width) / number(w), .start = 0, .length = photo.width, .low = 0, .high = number(w) };
        const down = Axis{ .step = number(photo.height) / number(h), .start = 0, .length = photo.height, .low = 0, .high = number(h) };
        var job = Copy{ .source = .{ .photo = photo, .light = &light }, .across = across, .down = down, .out = self };
        const count = @min(64, h);
        strips(&job, h, count, Copy.rows);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
        self.arena = arena;
        return self;
    }

    const Copy = struct {
        source: Lit,
        across: Axis,
        down: Axis,
        out: *Small,
        failed: std.atomic.Value(bool) = .init(false),

        fn rows(self: *Copy, first: usize, end: usize) void {
            self.draw(first, end) catch self.failed.store(true, .monotonic);
        }

        fn draw(self: *Copy, first: usize, end: usize) !void {
            const w = self.out.width;
            const Out = struct {
                pixels: [][3]f16,
                stride: usize,

                fn put(out: @This(), y: usize, x: usize, v: RGB) void {
                    out.pixels[y * out.stride + x] = @as(@Vector(3, f16), @floatCast(v));
                }
            };
            try resample(self.source, self.across, self.down, .{ .left = 0, .top = first, .width = w, .height = end - first }, Out{ .pixels = self.out.pixels[first * w ..], .stride = w });
        }
    };

    fn row(self: *const Small, y: usize, x: usize, out: []RGB) void {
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
    const pixels = try scratch.alloc(RGB, last - first + 1);
    // One finished line for each row of the photo that the next lines need.
    const lines = try scratch.alloc(RGB, ny * box.width);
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
                var sum = all(0);
                for (at, shares[nx * x ..][0..nx]) |p, share| sum += pixels[p - first] * all(share);
                v.* = if (across.step > 1) sum else between(sum, pixels[at[1] - first], pixels[at[2] - first]);
            }
        };
        for (0..box.width) |x| {
            var sum = all(0);
            for (rows, weights) |row, weight| if (weight != 0) {
                sum += lines[row % ny * box.width + x] * all(weight);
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

fn between(v: RGB, a: RGB, b: RGB) RGB {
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

/// A small picture of the light, without a file.
const Preview = struct {
    lay: Lay,
    blend: Blend,
    /// What light 1 is in the frame.
    held: f32,
    first: *const Small,
    second: *const Small,
    size: [2]usize,
    out: []sdr.Linear,
    failed: std.atomic.Value(bool) = .init(false),

    fn rows(self: *Preview, top: usize, end: usize) void {
        self.draw(.{ .left = 0, .top = top, .width = self.size[0], .height = end - top }) catch self.failed.store(true, .monotonic);
    }

    fn draw(self: *const Preview, box: Box) !void {
        const both = try std.heap.c_allocator.alloc(RGB, 2 * box.width * box.height);
        defer std.heap.c_allocator.free(both);
        const one = both[0 .. box.width * box.height];
        const two = both[box.width * box.height ..];
        const whole = Axis.place;
        try resample(self.first, whole(self.size[0], self.first.width, 1, 0), whole(self.size[1], self.first.height, 1, 0), box, Plain{ .out = one, .stride = box.width });
        if (self.lay.reaches(box)) try resample(self.second, self.lay.across, self.lay.down, box, Plain{ .out = two, .stride = box.width });
        for (0..box.height) |y| for (0..box.width) |x| {
            const i = y * box.width + x;
            const part = self.lay.part(box, x, y);
            self.out[(box.top + y) * self.size[0] + x] = self.blend.at(one[i], if (part > 0) two[i] else all(0), part) * all(self.held);
        };
    }

    fn run(first: *const Small, second: *const Small, mix: Mix, size: [2]usize, held: f64, out: []sdr.Linear) !void {
        var job = Preview{
            .lay = .init(mix, first.full, size, second.full, .{ second.width, second.height }),
            .blend = .init(mix),
            .held = @floatCast(held),
            .first = first,
            .second = second,
            .size = size,
            .out = out,
        };
        strips(&job, size[1], @min(64, size[1]), Preview.rows);
        if (job.failed.load(.monotonic)) return error.OutOfMemory;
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
fn liftOf(first: *const Small, second: *const Small, mix: Mix) !f64 {
    // Smaller, and the lamps of a photo would already be mixed with the night around them.
    const scale = 640 / number(@max(first.full[0], first.full[1]));
    const size = [2]usize{ @max(1, @as(usize, @round(number(first.full[0]) * scale))), @max(1, @as(usize, @round(number(first.full[1]) * scale))) };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const colour = try Colour.init(arena.allocator(), &file.neutral);
    const picture = try arena.allocator().alloc(sdr.Linear, size[0] * size[1]);
    var plain = mix;
    plain.lift = 0;
    plain.sandwich = false;
    try Preview.run(first, second, plain, size, 1, picture);
    const aim = Level.mean(&colour, fourth(picture), 1);
    plain.sandwich = true;
    try Preview.run(first, second, plain, size, 1, picture);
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

fn preview(first: *const Small, second: *const Small, mix: Mix, size: [2]usize) !*Prepared {
    // Held down like the file, as Colour treats the brightest values as burnt.
    const headroom = mix.headroom(first, second);
    const frame = try develop.joined(&file.neutral, size[0], size[1], @max(first.full[0], first.full[1]), headroom);
    errdefer develop.sg_raw_release(frame);
    try Preview.run(first, second, mix, size, 65535 * @exp2(-headroom), frame.colour.averages);
    return frame;
}

/// The file. The first photo's camera values wait in it, pixel for pixel, until
/// the second photo is open. So only one original is ever in memory, and both
/// come together at full precision.
pub const Double = struct {
    arena: std.heap.ArenaAllocator,
    mix: Mix,
    size: [2]usize,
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
                    const first = self.double.light.at(@as(RGB, @floatFromInt(@as(@Vector(3, u16), code.*))) / all(65535));
                    const part = if (covered) self.lay.part(box, x, y) else 0;
                    const light_ = blend.at(first, if (part > 0) second else all(0), part);
                    code.* = @as(@Vector(3, u16), @round(@min(light_ * all(held), all(65535))));
                };
            } else {
                @memset(bytes, 0);
                for (0..box.height) |y| for (tile.codes[y * file.edge ..][0..box.width], left..) |*code, x| {
                    code.* = self.photo.frame.colour.storage[self.photo.index(x, top + y)];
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

    fn begin(mix: Mix, recipe: file.Recipe, first: *const Small, second: *const Small, original: []const u8, frame: *const Prepared, fd: c_int, room: usize) !*Double {
        const photo = Photo.init(frame, recipe.photos[0].turns);
        const size = [2]usize{ photo.width, photo.height };
        if (!std.meta.eql(size, first.full) or frame.colour.storage.len < frame.width * frame.height) return error.Changed;
        const self = try allocator.create(Double);
        errdefer allocator.destroy(self);
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        const keep = self.arena.allocator();
        const headroom = mix.headroom(first, second);
        const light = try Light.init(keep, frame);
        const header = try file.Header.init(keep, original, &file.neutral, size, headroom, 1, recipe);
        self.* = .{
            .arena = self.arena,
            .mix = mix,
            .size = size,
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

/// `full` is the size of the upright original without the turns.
pub export fn sg_light_create(frame: *const Prepared, width: usize, height: usize, edge: usize, turns: c_int, out: *?*Small) c_int {
    if (frame.model == .iphone and !frame.model.iphone.bayer) return @backingInt(Status.processed);
    out.* = Small.init(frame, .{ width, height }, edge, @intCast(@mod(turns, 4))) catch |err| return failed(err);
    return 0;
}

pub export fn sg_light_release(light: ?*Small) void {
    if (light) |l| {
        var arena = l.arena;
        arena.deinit();
    }
}

pub export fn sg_light_size(light: *const Small, size: *[2]usize) void {
    size.* = light.full;
}

pub export fn sg_double_preview(first: *const Small, second: *const Small, mix: *const Mix, w: usize, h: usize) ?*Prepared {
    if (!mix.valid() or w == 0 or h == 0) return null;
    return preview(first, second, mix.*, .{ w, h }) catch null;
}

/// The `lift` that a sandwich starts with.
pub export fn sg_double_lift(first: *const Small, second: *const Small, mix: *const Mix) f64 {
    return if (mix.valid()) liftOf(first, second, mix.*) catch 0 else 0;
}

const Named = extern struct { sha256: [*:0]const u8, name: [*:0]const u8, turns: c_int };

pub export fn sg_double_begin(mix: *const Mix, photos: *const [2]Named, first: *const Small, second: *const Small, original: [*]const u8, len: usize, frame: *const Prepared, fd: c_int, room: usize, cancelled: Cancelled, out: *?*Double) c_int {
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

pub export fn sg_double_release(double: ?*Double) void {
    const self = double orelse return;
    self.arena.deinit();
    allocator.destroy(self);
}

const t = std.testing;
const side = file.edge;

fn testLight(frame: *const Prepared, turns: u2) !*Small {
    return Small.init(frame, .{ frame.width, frame.height }, @max(frame.width, frame.height), turns);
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
        const mixed = try preview(small, small, .{ .amount = 0.7, .x = 0, .y = 0, .size = 1 }, .{ side, side });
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
        .colour = .{ .storage = pixels },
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

fn testFile(frames: *const [2]Prepared, small: [2]*const Small, turns: [2]c_int, mix: Mix) ![]u8 {
    const out = temporary.stdio.tmpfile() orelse return error.Disk;
    defer _ = std.c.fclose(out);
    var double: ?*Double = null;
    defer sg_double_release(double);
    const photos = [2]Named{ .{ .sha256 = "aa", .name = "One.CR3", .turns = turns[0] }, .{ .sha256 = "bb", .name = "Two.NEF", .turns = turns[1] } };
    try t.expectEqual(0, sg_double_begin(&mix, &photos, small[0], small[1], "", 0, &frames[0], temporary.stdio.fileno(out), std.math.maxInt(usize), null, &double));
    try t.expectEqual(0, sg_double_finish(double.?, "", 0, &frames[1], null));
    const writer = &double.?.writer;
    const data = try t.allocator.alloc(u8, writer.header.size + writer.header.starts.len * file.tile_bytes);
    errdefer t.allocator.free(data);
    try file.transfer(std.c.pread, writer.fd, data, 0);
    return data;
}

test "the file shows what the sheet showed, with a turned photo that ends inside the frame" {
    const pixels = try t.allocator.alloc([3]u16, 600 * 400 + 500 * 300);
    defer t.allocator.free(pixels);
    const frames = [2]Prepared{ testScene(pixels[0 .. 600 * 400], 600, 400, 1), testScene(pixels[600 * 400 ..], 500, 300, 3) };
    var small: [2]*const Small = undefined;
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
        const shown = try preview(small[0], small[1], mix, size);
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
        const there = try preview(one, two, mix, .{ 300, 200 });
        defer develop.sg_raw_release(there);
        const back = try preview(two, one, mix, .{ 300, 200 });
        defer develop.sg_raw_release(back);
        for (there.colour.averages, back.colour.averages) |a, b| try t.expectEqual(a, b);
        try t.expectApproxEqAbs(try liftOf(one, two, mix), try liftOf(two, one, mix), 1e-3);
    }
}

/// One light everywhere.
fn testEven(light: f16) !*Small {
    var pixels: [64][3]u16 = undefined;
    const frame = testScene(&pixels, 8, 8, 0);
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
            const shown = try preview(one, two, mix, .{ 300, 200 });
            defer develop.sg_raw_release(shown);
            try testPicture(shown, pictures);
            for (pictures) |pixel| mean.* += 116 * std.math.cbrt(0.288 * pixel[0] + 0.7119 * pixel[1]) - 16;
            mean.* /= 300 * 200;
        }
        try t.expectApproxEqAbs(means[0], means[1], 0.3);
    }
    const card = try testEven(grey);
    defer sg_light_release(card);
    const night = try testEven(0);
    defer sg_light_release(night);
    const mix = Mix{ .amount = 0.7, .x = 0, .y = 0, .size = 1, .sandwich = true };
    try t.expectApproxEqAbs(0, try liftOf(card, card, mix), 1e-3);
    for (@as([3]f32, Blend.init(mix).at(all(grey), all(grey), 1))) |v| try t.expectApproxEqAbs(grey, v, 1e-6);
    // Nothing there gets brighter.
    try t.expectEqual(0, try liftOf(night, night, mix));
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
    const mixed = try preview(sky, black, .{ .amount = 0.5, .x = 0, .y = 0, .size = 1 }, .{ 8, 8 });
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
    for ([_]Mix{ .{ .amount = 0, .x = 0.013, .y = 0.02, .size = 3.7 }, .{ .amount = 0, .x = 0.3, .y = 0, .size = 0.41 } }) |mix| {
        const mixed = try preview(small, small, mix, .{ 400, 200 });
        defer develop.sg_raw_release(mixed);
        const white: f32 = @floatCast(65535 * @exp2(-mixed.headroom.?));
        for (mixed.colour.averages, 0..) |pixel, i| for (@as([3]f32, pixel / all(white)), low, high) |v, l, h| {
            const inside = mix.size > 1 or (i % 400 > 239 and i % 400 < 400 and i / 400 > 60 and i / 400 < 140);
            try t.expect(v <= h * 1.0001 and (!inside or v >= l * 0.9999));
            if (mix.size < 1 and (i % 400 < 236 or i / 400 < 57)) try t.expectEqual(0, v);
        };
        // Times another photo a dark ring would be a black one, and black specks beside a lamp.
        var sandwich = mix;
        sandwich.sandwich = true;
        sandwich.amount = 0.5;
        const blend = Blend.init(sandwich);
        // Beside the photo middle grey counts, which can be darker still.
        const least = @min(blend.at(low, low, 1), blend.at(low, all(0), 0));
        const over = try preview(small, small, sandwich, .{ 90, 45 });
        defer develop.sg_raw_release(over);
        const one: f32 = @floatCast(65535 * @exp2(-over.headroom.?));
        for (over.colour.averages) |pixel| for (@as([3]f32, pixel / all(one)), @as([3]f32, least)) |v, l| try t.expect(v >= l * 0.999);
    }
}
