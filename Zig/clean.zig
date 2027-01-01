//! Takes the noise out of a Bayer mosaic before colour is interpolated.
//! There every site still has noise of its own and of known strength.
//!
//! 1. Every block of two by two sites becomes the average of blocks around
//!    it whose surroundings look alike. After Buades, Coll and Morel, "A
//!    non-local algorithm for image denoising" (CVPR 2005), with the noise
//!    of both places in the distance.
//! 2. What the average took away is searched for detail, in cosine blocks
//!    at every position. What stands clear of the noise comes back.
//! 3. So does the wide average of what was taken away, which keeps tones.
//! 4. Both greens of a block are brought level. An average keeps their
//!    difference while the noise that hid it is gone, and that shows as a
//!    fine grid.
//!
//! This is the reference. The app runs the same steps on the GPU.
const std = @import("std");
const strips = @import("develop.zig").strips;
const Marks = @import("raw_rebuild.zig").Marks;
const Mosaic = @import("mosaic.zig").Mosaic;
pub const Model = @import("raw_noise.zig").Model;

/// Red, green beside red, green beside blue, blue. Black is zero, white one.
const Block = @Vector(4, f32);

const margin = 16; // Blocks mirrored around the picture. More than the search and its patches reach.
const reach = 7;
const start = 3; // Patches as far apart as noise makes them have distance one.
const fall = 4;
const clear = 2.5; // In sigmas, for detail.
const colour_clear = clear * 1.3;
const wide = 1.416; // Sigma of the wide average, in steps of four blocks.
const green_sigmas = 0.5;
const green_share = 0.02;

/// Smaller pictures stay as they are.
pub const least = 2 * (margin + 4);

const Plane = struct {
    blocks: []Block,
    wide: usize,
    high: usize,

    fn at(self: Plane, x: usize, y: usize) *Block {
        return &self.blocks[y * self.wide + x];
    }
};

const Size = struct {
    // Without and with the margin. The second is a multiple of four.
    w: usize,
    h: usize,
    wide: usize,
    high: usize,

    fn inside(self: Size, x: usize, y: usize) bool {
        return x >= margin and y >= margin and x < margin + self.w and y < margin + self.h;
    }

    fn plane(self: Size, gpa: std.mem.Allocator) !Plane {
        return .{ .blocks = try gpa.alloc(Block, self.wide * self.high), .wide = self.wide, .high = self.high };
    }

    /// The block inside the picture that a place in the margin repeats.
    fn mirror(at: usize, count: usize) usize {
        const p: isize = @as(isize, @intCast(at)) - margin;
        const n: isize = @intCast(count);
        const q: isize = @intCast(@abs(p));
        return @intCast(if (q >= n) 2 * n - 2 - q else q);
    }

    fn border(self: Size, plane_: Plane) void {
        for (0..self.high) |y| for (0..self.wide) |x| {
            if (!self.inside(x, y)) plane_.at(x, y).* = plane_.at(margin + mirror(x, self.w), margin + mirror(y, self.h)).*;
        };
    }
};

const Noise = struct {
    a: Block,
    b: Block,

    fn of(model: Model, black: u16, white: u16) Noise {
        const span: f64 = @floatFromInt(white - black);
        var a: [4]f32 = undefined;
        var b: [4]f32 = undefined;
        for (&a, &b, [4]usize{ 0, 1, 1, 2 }) |*shot, *read, c| {
            shot.* = @floatCast(@max(model.a[c], 1e-7));
            read.* = @floatCast(model.b[c] + 1 / (12 * span * span)); // Whole codes add their own.
        }
        return .{ .a = a, .b = b };
    }

    fn sigma(self: Noise, light: Block) Block {
        return @sqrt(self.a * @max(light, @as(Block, @splat(0))) + self.b);
    }
};

/// Cleans the samples in place. A clipped site and the eight around it stay
/// as they are, and so does a zero where black is higher: that is a defect.
/// No other site rises above one of the `marks`, so light is rebuilt in the
/// same places with and without cleaning.
pub fn mosaic(gpa: std.mem.Allocator, samples: []u16, width: usize, height: usize, black: u16, white: u16, marks: Marks, model: Model) !void {
    std.debug.assert(samples.len == width * height and black < white);
    if (@min(width, height) < least) return;
    if (comptime @import("builtin").os.tag == .macos and !@import("builtin").is_test)
        return onMetal(samples, width, height, black, white, marks, model, 768);
    return reference(gpa, samples, width, height, black, white, marks, model);
}

/// Asks a decoder for the cleaned frame of a photo it has decoded before.
pub const Request = struct {
    body: @import("camera_profiles.zig").Body,
    iso: u32,
    /// What the file or the untouched frame says about its noise.
    noise: ?Model,
    cancelled: ?*const fn () callconv(.c) bool = null,
    /// Stays false for a file without a Bayer mosaic.
    done: bool = false,
    stopped: bool = false,

    pub fn run(self: *Request, gpa: std.mem.Allocator, m: Mosaic, samples: []u16) !void {
        if (self.cancelled) |ask| if (ask()) {
            self.stopped = true;
            return error.Cancelled;
        };
        const model = try @import("raw_noise.zig").forCleaning(m, self.body, self.iso, self.noise);
        try mosaic(gpa, samples, m.width, m.height, m.black, m.white, .of(m.black, m.stop), model);
        self.done = true;
    }
};

const Strip = extern struct {
    width: u32,
    height: u32,
    black: i32,
    white: i32,
    a: [4]f32,
    b: [4]f32,
    /// Filled in for each strip.
    rest: [8]u32 = @splat(0),
    cut: i32,
    near: i32,
    unused: [2]i32 = @splat(0),
};

extern fn sg_metal_clean(raw: [*]u16, mosaic: *const Strip, rows: u32) bool;

/// The samples have to be pages of their own.
fn onMetal(samples: []u16, width: usize, height: usize, black: u16, white: u16, marks: Marks, model: Model, rows: u32) !void {
    const noise = Noise.of(model, black, white);
    const strip = Strip{ .width = @intCast(width), .height = @intCast(height), .black = black, .white = white, .a = noise.a, .b = noise.b, .cut = marks.cut, .near = marks.near };
    if (!sg_metal_clean(samples.ptr, &strip, rows)) return error.Metal;
}

fn reference(gpa: std.mem.Allocator, samples: []u16, width: usize, height: usize, black: u16, white: u16, marks: Marks, model: Model) !void {
    const span: f32 = @floatFromInt(white - black);
    const size = Size{
        .w = width / 2,
        .h = height / 2,
        .wide = std.mem.alignForward(usize, width / 2 + 2 * margin, 4),
        .high = std.mem.alignForward(usize, height / 2 + 2 * margin, 4),
    };
    const noise = Noise.of(model, black, white);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const memory = arena.allocator();
    const light = try size.plane(memory);
    const strength = try size.plane(memory);
    const out = try size.plane(memory);
    const back = try size.plane(memory);

    for (0..size.h) |y| for (0..size.w) |x| {
        var block: [4]f32 = undefined;
        for (0..4) |c| block[c] = (@as(f32, @floatFromInt(samples[(2 * y + c / 2) * width + 2 * x + c % 2])) - @as(f32, @floatFromInt(black))) / span;
        light.at(margin + x, margin + y).* = block;
    };
    size.border(light);
    for (0..size.high) |y| for (0..size.wide) |x| {
        const u = margin + Size.mirror(x, size.w);
        const v = margin + Size.mirror(y, size.h);
        var mean: Block = @splat(0);
        for (0..3) |j| for (0..3) |i| {
            const weight = ([3]f32{ 0.25, 0.5, 0.25 })[i] * ([3]f32{ 0.25, 0.5, 0.25 })[j];
            mean += light.at(u + i - 1, v + j - 1).* * @as(Block, @splat(weight));
        };
        strength.at(x, y).* = noise.sigma(mean);
    };

    const search = Search{ .light = light, .strength = strength, .out = out, .size = size };
    strips(&search, (size.h + 1) / 2, @min(48, (size.h + 1) / 2), Search.rows);
    size.border(out);

    // Blocks four rows apart share nothing, so each round can run in strips.
    @memset(back.blocks, @splat(0));
    for (0..4) |round| {
        const detail = Detail{ .light = light, .clean = out, .back = back, .size = size, .noise = noise, .round = round };
        const rows = (size.h + 3) / 4 + 1;
        strips(&detail, rows, @min(48, rows), Detail.rows);
    }
    for (back.blocks, out.blocks) |*b, o| b.* += o;
    size.border(back);

    const low = try wideAverage(memory, size, light, back);
    try level(memory, size, back, low, noise);
    write(samples, width, height, black, white, marks, size, back);
}

const Search = struct {
    light: Plane,
    strength: Plane,
    out: Plane,
    size: Size,

    // Two by two blocks at once, with one estimate of the noise for all.
    fn rows(self: *const Search, first: usize, end: usize) void {
        for (first..end) |j| {
            var x: usize = margin;
            while (x < margin + self.size.w) : (x += 2) self.group(x, margin + 2 * j);
        }
    }

    fn mean(self: *const Search, x: usize, y: usize) Block {
        const s = self.strength;
        return (s.at(x, y).* + s.at(x + 1, y).* + s.at(x, y + 1).* + s.at(x + 1, y + 1).*) * @as(Block, @splat(0.25));
    }

    fn group(self: *const Search, x0: usize, y0: usize) void {
        const here = self.mean(x0, y0);
        var sum: [4]Block = @splat(@splat(0));
        var weights: [4]f32 = @splat(0);
        var most: [4]f32 = @splat(0);
        for (0..2 * reach + 1) |j| for (0..2 * reach + 1) |i| {
            if (i == reach and j == reach) continue;
            const x = x0 + i - reach;
            const y = y0 + j - reach;
            const there = self.mean(x, y);
            const scale = @as(Block, @splat(1)) / ((here * here + there * there) * @as(Block, @splat(36)));
            var apart: [4][4]f32 = undefined;
            for (0..4) |v| for (0..4) |u| {
                const d = self.light.at(x0 + u - 1, y0 + v - 1).* - self.light.at(x + u - 1, y + v - 1).*;
                apart[v][u] = @reduce(.Add, d * d * scale);
            };
            for (0..4) |t| {
                const u = t % 2;
                const v = t / 2;
                var d: f32 = 0;
                for (apart[v..][0..3]) |row| d += row[u] + row[u + 1] + row[u + 2];
                const weight = @exp(-fall * @max(d - start, 0));
                sum[t] += self.light.at(x + u, y + v).* * @as(Block, @splat(weight));
                weights[t] += weight;
                most[t] = @max(most[t], weight);
            }
        };
        // The block itself has distance zero and would outweigh the rest.
        for (0..4) |t| {
            const own = @max(most[t], 1e-3);
            const at = self.out.at(x0 + t % 2, y0 + t / 2);
            at.* = (sum[t] + self.light.at(x0 + t % 2, y0 + t / 2).* * @as(Block, @splat(own))) / @as(Block, @splat(weights[t] + own));
        }
    }
};

const Detail = struct {
    light: Plane,
    clean: Plane,
    back: Plane,
    size: Size,
    noise: Noise,
    round: usize,

    const cosines = [4][4]f32{
        .{ 0.5, 0.5, 0.5, 0.5 },
        .{ 0.653281482, 0.270598050, -0.270598050, -0.653281482 },
        .{ 0.5, -0.5, -0.5, 0.5 },
        .{ 0.270598050, -0.653281482, 0.653281482, -0.270598050 },
    };

    // Brightness, red against blue, one green against the other, and green
    // against the rest. The lengths stay, so noise does too.
    fn apart(v: Block) Block {
        const r = std.math.sqrt1_2;
        return .{ (v[0] + v[1] + v[2] + v[3]) * 0.5, (v[0] - v[3]) * r, (v[1] - v[2]) * r, (v[1] + v[2] - v[0] - v[3]) * 0.5 };
    }

    fn together(t: Block) Block {
        const r = std.math.sqrt1_2;
        return .{ 0.5 * t[0] + r * t[1] - 0.5 * t[3], 0.5 * t[0] + r * t[2] + 0.5 * t[3], 0.5 * t[0] - r * t[2] + 0.5 * t[3], 0.5 * t[0] - r * t[1] - 0.5 * t[3] };
    }

    fn turn(v: *[16]Block, comptime inverse: bool) void {
        var t: [16]Block = @splat(@splat(0));
        for (0..4) |y| for (0..4) |k| for (0..4) |x| {
            t[y * 4 + k] += v[y * 4 + x] * @as(Block, @splat(if (inverse) cosines[x][k] else cosines[k][x]));
        };
        v.* = @splat(@splat(0));
        for (0..4) |k| for (0..4) |x| for (0..4) |y| {
            v[k * 4 + x] += t[y * 4 + x] * @as(Block, @splat(if (inverse) cosines[y][k] else cosines[k][y]));
        };
    }

    fn rows(self: *const Detail, first: usize, end: usize) void {
        for (first..end) |j| {
            const y = margin - 3 + self.round + 4 * j;
            if (y >= margin + self.size.h) return;
            for (margin - 3..margin + self.size.w) |x| self.one(x, y);
        }
    }

    fn one(self: *const Detail, x: usize, y: usize) void {
        var gone: [16]Block = undefined;
        var mean: Block = @splat(0);
        for (&gone, 0..) |*g, i| {
            const c = self.clean.at(x + i % 4, y + i / 4).*;
            g.* = self.light.at(x + i % 4, y + i / 4).* - c;
            mean += c;
        }
        const sigma = self.noise.sigma(mean * @as(Block, @splat(1.0 / 16.0)));
        for (&gone) |*g| g.* = apart(g.* / sigma);
        turn(&gone, false);
        const limit = Block{ clear * clear, colour_clear * colour_clear, colour_clear * colour_clear, colour_clear * colour_clear };
        var any = false;
        for (&gone) |*g| {
            const power = g.* * g.*;
            any = any or @reduce(.Or, power > limit);
            g.* *= @max(@as(Block, @splat(0)), @as(Block, @splat(1)) - limit / @max(power, @as(Block, @splat(1e-4))));
        }
        if (!any) return;
        turn(&gone, true);
        // Sixteen positions cover every block.
        for (gone, 0..) |g, i| self.back.at(x + i % 4, y + i / 4).* += together(g) * sigma * @as(Block, @splat(1.0 / 16.0));
    }
};

/// The smooth part of what was taken away, a quarter of the size.
fn wideAverage(gpa: std.mem.Allocator, size: Size, light: Plane, clean: Plane) !Plane {
    const w = size.wide / 4;
    const h = size.high / 4;
    var one = Plane{ .blocks = try gpa.alloc(Block, w * h), .wide = w, .high = h };
    var two = Plane{ .blocks = try gpa.alloc(Block, w * h), .wide = w, .high = h };
    for (0..h) |y| for (0..w) |x| {
        var sum: Block = @splat(0);
        for (0..4) |j| for (0..4) |i| {
            sum += light.at(4 * x + i, 4 * y + j).* - clean.at(4 * x + i, 4 * y + j).*;
        };
        one.at(x, y).* = sum * @as(Block, @splat(1.0 / 16.0));
    };
    for ([_]bool{ false, true }) |down| {
        for (0..h) |y| for (0..w) |x| {
            var sum: Block = @splat(0);
            var total: f32 = 0;
            for (0..11) |k| {
                const d = @as(f32, @floatFromInt(k)) - 5;
                const weight = @exp(-0.5 * d * d / (wide * wide));
                const from = if (down) one.at(x, @min((y + k) -| 5, h - 1)) else one.at(@min((x + k) -| 5, w - 1), y);
                sum += from.* * @as(Block, @splat(weight));
                total += weight;
            }
            two.at(x, y).* = sum / @as(Block, @splat(total));
        };
        std.mem.swap(Plane, &one, &two);
    }
    return one;
}

/// Between the four nearest blocks of the wide average.
fn between(low: Plane, x: f32, y: f32) Block {
    const u = std.math.clamp((x + 0.5) / 4 - 0.5, 0, @as(f32, @floatFromInt(low.wide - 1)));
    const v = std.math.clamp((y + 0.5) / 4 - 0.5, 0, @as(f32, @floatFromInt(low.high - 1)));
    const i: usize = @intFromFloat(u);
    const j: usize = @intFromFloat(v);
    const k = @min(i + 1, low.wide - 1);
    const l = @min(j + 1, low.high - 1);
    const dx: Block = @splat(u - @floor(u));
    const dy: Block = @splat(v - @floor(v));
    const top = low.at(i, j).* + dx * (low.at(k, j).* - low.at(i, j).*);
    const bottom = low.at(i, l).* + dx * (low.at(k, l).* - low.at(i, l).*);
    return top + dy * (bottom - top);
}

/// How far each green has to move to meet the other, a quarter of their
/// distance. Each is compared with the mean of the other's four around it,
/// so a slope in the picture doesn't count.
fn uneven(p: Plane, x: usize, y: usize) f32 {
    const v = p.at(x, y).*;
    const blue_side = (v[2] + p.at(x + 1, y)[2] + p.at(x, y - 1)[2] + p.at(x + 1, y - 1)[2]) / 4;
    const red_side = (v[1] + p.at(x - 1, y)[1] + p.at(x, y + 1)[1] + p.at(x - 1, y + 1)[1]) / 4;
    return ((v[1] - blue_side) + (red_side - v[2])) / 4;
}

/// Adds the wide average back and brings the greens level.
fn level(gpa: std.mem.Allocator, size: Size, clean: Plane, low: Plane, noise: Noise) !void {
    const smooth = [7]f32{ 0.004433, 0.054006, 0.242036, 0.399050, 0.242036, 0.054006, 0.004433 };
    const across = try gpa.alloc(f32, clean.blocks.len);
    @memset(across, 0);
    for (4..size.high - 4) |y| for (4..size.wide - 4) |x| {
        for (smooth, 0..) |weight, i| across[y * size.wide + x] += weight * uneven(clean, x + i - 3, y);
    };
    for (margin..margin + size.h) |y| for (margin..margin + size.w) |x| {
        const u: f32 = @floatFromInt(x);
        const v: f32 = @floatFromInt(y);
        const tone = between(low, u, v);
        var c = 0.25 * (tone[1] - between(low, u + 0.5, v - 0.5)[2] + between(low, u - 0.5, v + 0.5)[1] - tone[2]);
        for (smooth, 0..) |weight, j| c += weight * across[(y + j - 3) * size.wide + x];
        const at = clean.at(x, y);
        at.* += tone;
        // A real pattern can look like uneven greens. Follow small
        // differences in full, larger ones less and less.
        const green = @max((at[1] + at[2]) / 2, 0);
        const limit = green_sigmas * @sqrt((noise.a[1] + noise.a[2]) / 2 * green + (noise.b[1] + noise.b[2]) / 2) + green_share * green + 1e-9;
        c *= std.math.clamp(2 - @abs(c) / limit, 0, 1);
        at[1] -= c;
        at[2] += c;
    };
}

/// Clipped, or beside a clipped site. Rebuilding highlights needs these as
/// the sensor counted them. Neighbours change meanwhile, but none becomes
/// such a site or stops being one.
fn clipped(samples: []const u16, width: usize, height: usize, marks: Marks, x: usize, y: usize) bool {
    for (y -| 1..@min(y + 2, height)) |v| {
        for (x -| 1..@min(x + 2, width)) |u| if (marks.full(samples, width, height, u, v)) return true;
    }
    return false;
}

fn write(samples: []u16, width: usize, height: usize, black: u16, white: u16, marks: Marks, size: Size, clean: Plane) void {
    const span: f32 = @floatFromInt(white - black);
    const least_code: f32 = if (black > 0) 1 else 0;
    for (0..2 * size.h) |y| for (0..2 * size.w) |x| {
        const at = &samples[y * width + x];
        if (at.* == 0 and black > 0) continue;
        if (clipped(samples, width, height, marks, x, y)) continue;
        const block: [4]f32 = clean.at(margin + x / 2, margin + y / 2).*;
        const code = @round(@as(f32, @floatFromInt(black)) + span * block[2 * (y % 2) + x % 2]);
        const most = (if (at.* < marks.near) marks.near else marks.cut) - 1;
        at.* = @intFromFloat(std.math.clamp(code, least_code, @as(f32, @floatFromInt(most))));
    };
}

const testing = std.testing;

/// A wall, a slope, stripes, a hard edge and a pattern that never repeats,
/// in three colours and with noise.
const Scene = struct {
    const w = 192;
    const h = 240;
    const part = h / 5;
    const black = 512;
    const white = 16383;
    const model = Model{ .a = .{ 0.0024, 0.0022, 0.0026 }, .b = .{ 9e-6, 8e-6, 1e-5 } };

    truth: [w * h]f64 = undefined,
    samples: [w * h]u16 = undefined,

    fn light(x: usize, y: usize) f64 {
        const u: f64 = @floatFromInt(x);
        const v: f64 = @floatFromInt(y % part);
        return switch (y / part) {
            0 => 0.18,
            1 => 0.02 + 0.5 * u / w,
            2 => 0.2 + 0.12 * @sin(u * std.math.pi / 6),
            3 => if (u + v / 3 < w / 2) 0.05 else 0.6,
            else => 0.25 + 0.15 * @sin(u * u / 180) * @cos(v * v / 40),
        };
    }

    fn make(seed: u64, greens: f64) Scene {
        var out: Scene = .{};
        var random = std.Random.DefaultPrng.init(seed);
        for (0..h) |y| for (0..w) |x| {
            const c = x % 2 + y % 2;
            const step: f64 = if (c != 1) 1 else if (y % 2 == 0) 1 - greens else 1 + greens;
            const value = light(x, y) * step * ([3]f64{ 0.55, 1, 0.7 })[c];
            const sigma = @sqrt(model.a[c] * value + model.b[c]);
            const seen = value + sigma * random.random().floatNorm(f64);
            out.truth[y * w + x] = value;
            out.samples[y * w + x] = @intFromFloat(std.math.clamp(@round(black + seen * (white - black)), 1, white - 1));
        };
        return out;
    }

    fn at(code: u16) f64 {
        return (@as(f64, @floatFromInt(code)) - black) / (white - black);
    }

    /// Root mean square distance from the truth, in sigmas.
    fn off(self: *const Scene, from: usize, to: usize) f64 {
        var sum: f64 = 0;
        for (self.samples[from * w .. to * w], self.truth[from * w .. to * w], 0..) |code, truth, i| {
            const c = i % w % 2 + (from + i / w) % 2;
            const d = at(code) - truth;
            sum += d * d / (model.a[c] * truth + model.b[c]);
        }
        return @sqrt(sum / @as(f64, @floatFromInt((to - from) * w)));
    }

    fn clean(self: *Scene) !void {
        try mosaic(testing.allocator, &self.samples, w, h, black, white, .of(black, white), model);
    }
};

test "cleaning brings plain areas, repeated and single detail closer to the truth" {
    var scene = Scene.make(1, 0);
    const q = Scene.part;
    try testing.expectApproxEqAbs(1, scene.off(0, Scene.h), 0.02);
    try scene.clean();
    // What is left of the noise, as a share. Without the search for detail
    // the slope is at 0.28 and the pattern that never repeats at 0.76.
    const most = [5]f64{ 0.145, 0.25, 0.335, 0.27, 0.735 };
    for (most, 0..) |limit, i| {
        const left = scene.off(i * q, (i + 1) * q);
        errdefer std.debug.print("part {}: {d:.3}\n", .{ i, left });
        try testing.expect(left < limit);
    }
}

test "greens that sit apart don't leave a grid behind" {
    var scene = Scene.make(2, 0.004);
    try scene.clean();
    var apart: f64 = 0;
    var n: f64 = 0;
    for (4..Scene.part / 2 - 4) |y| for (4..Scene.w / 2 - 4) |x| {
        const i = 2 * y * Scene.w + 2 * x;
        apart += Scene.at(scene.samples[i + Scene.w]) - Scene.at(scene.samples[i + 1]);
        n += 1;
    };
    // They were 0.8% of 0.18 apart.
    errdefer std.debug.print("apart {d:.6}\n", .{apart / n});
    try testing.expect(@abs(apart / n) < 0.15 * 0.008 * 0.18);
}

test "the mean below black stays, so dark areas keep their tone" {
    const w = 96;
    var samples: [w * w]u16 = undefined;
    var random = std.Random.DefaultPrng.init(3);
    var before: f64 = 0;
    for (&samples) |*s| {
        s.* = @intFromFloat(@round(512 - 6 + 40 * random.random().floatNorm(f64)));
        before += @as(f64, @floatFromInt(s.*)) / samples.len;
    }
    const sigma = 40.0 / (16383.0 - 512.0);
    try mosaic(testing.allocator, &samples, w, w, 512, 16383, .of(512, 16383), .{ .a = @splat(1e-4), .b = @splat(sigma * sigma) });
    var after: f64 = 0;
    var below: usize = 0;
    for (samples) |s| {
        after += @as(f64, @floatFromInt(s)) / samples.len;
        below += @intFromBool(s < 512);
    }
    try testing.expectApproxEqAbs(before, after, 0.5);
    try testing.expect(below > samples.len / 2);
}

test "clipped sites with their neighbours, defects and the last odd line stay as they are" {
    const w = 97;
    const h = 95;
    const gpa = testing.allocator;
    for ([_]u16{ 512, 0 }) |black| {
        const samples = try gpa.alloc(u16, w * h);
        defer gpa.free(samples);
        var random = std.Random.DefaultPrng.init(4);
        for (samples) |*s| s.* = @intFromFloat(@round(3000 + 90 * random.random().floatNorm(f64)));
        const lamp = [2]usize{ 40, 30 };
        const dead = [2]usize{ 20, 60 };
        // Rebuilding starts just below white, and a little lower beside a clipped site of the same colour.
        const span: f64 = @floatFromInt(16383 - black);
        samples[lamp[1] * w + lamp[0]] = black + @as(u16, @intFromFloat(0.99 * span));
        samples[lamp[1] * w + lamp[0] + 2] = black + @as(u16, @intFromFloat(0.97 * span));
        samples[dead[1] * w + dead[0]] = 0;
        const untouched = try gpa.dupe(u16, samples);
        defer gpa.free(untouched);
        const sigma = 90.0 / @as(f64, @floatFromInt(16383 - black));
        try mosaic(gpa, samples, w, h, black, 16383, .of(black, 16383), .{ .a = @splat(1e-7), .b = @splat(sigma * sigma) });
        var same: usize = 0;
        for (samples, untouched, 0..) |after, before, i| {
            const x = i % w;
            const y = i / w;
            const near = x + 1 >= lamp[0] and x <= lamp[0] + 3 and y + 1 >= lamp[1] and y <= lamp[1] + 1;
            const defect = black > 0 and x == dead[0] and y == dead[1];
            if (near or defect or x == w - 1 or y == h - 1) try testing.expectEqual(before, after) else same += @intFromBool(before == after);
        }
        // Everything else is cleaned. A few land on their old code by chance.
        try testing.expect(same < w * h / 50);
    }
}

test "a picture too small for the search stays as it is" {
    var samples: [least * (least - 1)]u16 = undefined;
    for (&samples, 0..) |*s, i| s.* = @intCast(600 + i * 37 % 400);
    const untouched = samples;
    try mosaic(testing.allocator, &samples, least, least - 1, 512, 16383, .of(512, 16383), Scene.model);
    try testing.expectEqualSlices(u16, &untouched, &samples);
}

test "Metal cleans like the reference, in one strip and in several" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    try testing.expect(@import("preview.zig").sg_metal_available());
    // The scene twice as high and moved on, with a lamp on the seam between two strips. Its rim is a little below white.
    const w = Scene.w - 1;
    const h = 2 * Scene.h - 21;
    const pages = std.heap.page_allocator;
    const gpa = testing.allocator;
    const scene = try gpa.create(Scene);
    defer gpa.destroy(scene);
    scene.* = Scene.make(5, 0.004);
    const raw = try gpa.alloc(u16, w * h);
    defer gpa.free(raw);
    for (0..h) |y| @memcpy(raw[y * w ..][0..w], scene.samples[(y + y / Scene.h * 26) % Scene.h * Scene.w ..][0..w]);
    const rim = 15900;
    for (150..190) |y| for (60..77) |x| {
        raw[y * w + x] = if (x < 75) Scene.white else rim;
    };
    raw[31 * w + 8] = 0;
    const expected = try gpa.dupe(u16, raw);
    defer gpa.free(expected);
    try reference(gpa, expected, w, h, Scene.black, Scene.white, .of(Scene.black, Scene.white), Scene.model);
    const whole = try pages.dupe(u16, raw);
    defer pages.free(whole);
    try onMetal(whole, w, h, Scene.black, Scene.white, .of(Scene.black, Scene.white), Scene.model, 768);
    const parts = try pages.dupe(u16, raw);
    defer pages.free(parts);
    try onMetal(parts, w, h, Scene.black, Scene.white, .of(Scene.black, Scene.white), Scene.model, 70);

    try testing.expectEqualSlices(u16, whole, parts);

    var worst: f64 = 0;
    for (expected, whole, raw, 0..) |a, b, before, i| {
        const channel = i % w % 2 + i / w % 2;
        const sigma = @sqrt(Scene.model.a[channel] * @max(0, Scene.at(a)) + Scene.model.b[channel]);
        worst = @max(worst, @abs(Scene.at(a) - Scene.at(b)) / sigma);
        if (before == 0 or before == Scene.white or before == rim) try testing.expectEqual(before, b);
    }
    errdefer std.debug.print("{d:.4} sigma from the reference\n", .{worst});
    try testing.expect(worst < 0.08);
}
