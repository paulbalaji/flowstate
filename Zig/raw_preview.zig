const std = @import("std");
const sdr = @import("sdr_profile.zig");
const Camera = [3]u16;
const Linear = sdr.Linear;
const allocator = std.heap.page_allocator;

// The preview samples the same point transform on a tetrahedral grid.
// Space knots more closely in shadows and evaluate only occupied vertices.
// A vertex is a uniform patch: no sensor-scale green or colour detail halo.
const steps = 128;
const side = steps + 1;
const Axis = struct { lo: usize, fraction: f32 };
const Vec = @Vector(3, f32);

pub fn knot(i: usize) u16 {
    return @intCast(i + (65535 - steps) * i * i * i / (steps * steps * steps));
}

// Publish each linear RGB triplet with its generation. Workers can
// calculate a shared vertex concurrently without observing a torn colour.
const Entry = [4]f32;
pub const Cube = struct {
    busy: bool,
    generation: u32,
    words: [side * side * side]u128,

    pub fn create() !*Cube {
        const cube = try allocator.create(Cube);
        cube.busy = false;
        cube.generation = 0;
        return cube;
    }
};

const Preview = struct {
    job: *const sdr.Render,
    cube: *Cube,
    failed: bool = false,

    fn vertex(self: *const Preview, point: *const sdr.Render, index: usize) !Vec {
        // Workers may compute the same vertex. Publish RGB and generation together.
        const slot = &self.cube.words[index];
        var word = @atomicLoad(u128, slot, .monotonic);
        if (@as([4]u32, @bitCast(word))[3] != self.cube.generation) {
            point.camera[0] = .{ knot(index % side), knot(index / side % side), knot(index / (side * side)) };
            const rgb = if (point.treatment == .monochrome) blk: {
                const code = if (point.gr3_hue) |projection|
                    try point.gr3HueCode(0, projection)
                else if (point.r6_hue_weight) |weight| val: {
                    var plain = point.*;
                    plain.sensor.r6.extended = false;
                    break :val try point.r6HueCode(&plain, 0, weight);
                }
                else if (point.hue_projection) val: {
                    const mono = @import("mono_projection.zig");
                    var pair = mono.pack(point.look.?, point.response, try point.linearPixel(0));
                    if (point.sensor == .iphone) break :val mono.uniform(pair, .iphone);
                    pair[0] = sdr.monoLights(pair[0], pair[1]);
                    break :val mono.uniform(pair, .a7iv);
                } else @import("canon_mono.zig").previewCode(point.monoCode(try point.develop(0)), point.canon_plus);
                break :blk @as([3]f64, @splat(sdr.tables().decode[code]));
            } else try point.develop(0);
            word = @bitCast((try point.extended(0, rgb)) ++ [1]f32{@bitCast(self.cube.generation)});
            @atomicStore(u128, slot, word, .monotonic);
        }
        return @as(Entry, @bitCast(word))[0..3].*;
    }

    fn sample(self: *const Preview, point: *const sdr.Render, rgb: Camera) !Linear {
        const r = axis[rgb[0]];
        const g = axis[rgb[1]];
        const b = axis[rgb[2]];
        const base = r.lo + g.lo * side + b.lo * side * side;
        // Descending fractions select the four corners of one tetrahedron.
        const Step = struct { stride: usize, t: f32 };
        var order = [3]Step{
            .{ .stride = 1, .t = r.fraction },
            .{ .stride = side, .t = g.fraction },
            .{ .stride = side * side, .t = b.fraction },
        };
        inline for (.{ 0, 1, 0 }) |k| {
            if (order[k].t < order[k + 1].t) std.mem.swap(Step, &order[k], &order[k + 1]);
        }
        // Nonnegative barycentric weights preserve channel order even
        // at rounding boundaries when only one vertex changes.
        var value: Vec = @splat(0);
        var previous: f32 = 1;
        var index = base;
        for (order) |step| {
            value += try self.vertex(point, index) * @as(Vec, @splat(previous - step.t));
            index += step.stride;
            previous = step.t;
        }
        value += try self.vertex(point, index) * @as(Vec, @splat(previous));
        return value;
    }

    fn run(self: *Preview, start: usize, end: usize) void {
        var pixel: [1]Camera = undefined;
        const job = self.job;
        var point = job.*;
        point.camera = &pixel;
        point.width = 1;
        for (job.camera[start..end], job.pixels[start..end]) |rgb, *dst| {
            dst.* = self.sample(&point, rgb) catch {
                @atomicStore(bool, &self.failed, true, .monotonic);
                return;
            };
        }
    }
};

const axis = blk: {
    @setEvalBranchQuota(100000);
    var entries: [65536]Axis = undefined;
    for (0..steps) |i| {
        const lo = knot(i);
        const hi = knot(i + 1);
        const span: f32 = @floatFromInt(hi - lo);
        for (lo..hi) |code| entries[code] = .{ .lo = i, .fraction = @as(f32, @floatFromInt(code - lo)) / span };
    }
    entries[65535] = .{ .lo = steps - 1, .fraction = 1 };
    break :blk entries;
};

pub fn render(job: *const sdr.Render, cache: ?*Cube) !void {
    // Concurrent readers never wait on or invalidate another render.
    const borrowed = cache != null and @cmpxchgStrong(bool, &cache.?.busy, false, true, .acquire, .monotonic) == null;
    const cube = if (borrowed) cache.? else try Cube.create();
    defer if (borrowed) @atomicStore(bool, &cube.busy, false, .release) else allocator.destroy(cube);
    cube.generation +%= 1;
    if (cube.generation <= 1) {
        @memset(&cube.words, 0);
        cube.generation = 1;
    }
    var preview = Preview{ .job = job, .cube = cube };
    const n = job.camera.len;
    @import("develop.zig").strips(&preview, n, @min(96, 1 + n / 16384), Preview.run);
    if (preview.failed) return error.InvalidSample;
}
