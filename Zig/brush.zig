//! One packet can describe part or all of a drag.
//! The caller keeps the stroke ID and settings until lift.
const std = @import("std");
const V = @Vector(2, f32);
const RGB = @Vector(3, f32);
pub const Point = extern struct { x: f32, y: f32, pressure: f32 };
const Packet = extern struct {
    id: u32,
    count: u32,
    radius: f32, // fraction of the upright long edge
    feather: f32,
    flow: f32, // negative for Erase
    follow: u32,
    points: [17]Point,
};

const Pass = extern struct {
    width: u32,
    height: u32,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    noise: f32,
    references: [17][3]f32,
    stroke: Packet,
};

pub fn unit(x: f32) bool {
    return x >= 0 and x <= 1;
}

// Sample once from the immutable guide. A small patch averages sensor noise.
fn colour(rgb: [*]const [4]u8, width: u32, height: u32, pos: V) [3]f32 {
    const x: u32 = @intFromFloat(pos[0]);
    const y: u32 = @intFromFloat(pos[1]);
    var sum: RGB = @splat(0);
    var count: f32 = 0;
    for (y -| 2..@min(height, y + 3)) |j| {
        for (x -| 2..@min(width, x + 3)) |i| {
            const p = rgb[j * width + i];
            sum += @floatFromInt(@as(@Vector(3, u8), p[0..3].*));
            count += 1;
        }
    }
    return sum / @as(RGB, @splat(count));
}

// As in noise.zig, use the median diagonal residual. Use an
// encoded guide, so measure in the same byte units used for matching.
pub fn guideNoise(rgb: [*]const [4]u8, width: u32, height: u32) f32 {
    if (width < 2 or height < 2) return 0;
    var histogram: [256]u32 = @splat(0);
    for (0..64) |j| {
        const y = (2 * j + 1) * (height - 1) / 128;
        for (0..64) |i| {
            const x = (2 * i + 1) * (width - 1) / 128;
            const k = y * width + x;
            const d = @as(i32, rgb[k][1]) - rgb[k + 1][1] - rgb[k + width][1] + rgb[k + width + 1][1];
            histogram[@min(255, @abs(d))] += 1;
        }
    }
    var count: usize = 0;
    for (histogram, 0..) |n, i| {
        count += n;
        if (count >= 2048) return @min(24, 0.74 * @as(f32, @floatFromInt(i)));
    }
    unreachable;
}

// Average across the segment, downweighting colours far from the median.
// Crossing one thin wire must not turn it into the new target.
pub fn sample(rgb: [*]const [4]u8, width: u32, height: u32, a: V, b: V) RGB {
    var samples: [9]RGB = undefined;
    for (&samples, 0..) |*c, i| {
        const t: V = @splat((@as(f32, @floatFromInt(i)) + 0.5) / samples.len);
        c.* = colour(rgb, width, height, a + (b - a) * t);
        var j = i;
        while (j > 0 and @reduce(.Add, samples[j]) < @reduce(.Add, samples[j - 1])) : (j -= 1) {
            std.mem.swap(RGB, &samples[j], &samples[j - 1]);
        }
    }
    var sum: RGB = @splat(0);
    var total: f32 = 0;
    for (samples) |c| {
        const d = c - samples[samples.len / 2];
        const w = 1 / (1 + @reduce(.Add, d * d) / 900);
        sum += c * @as(RGB, @splat(w));
        total += w;
    }
    return sum / @as(RGB, @splat(total));
}

comptime {
    if (@import("builtin").os.tag != .macos) _ = @import("metal_absent.zig");
}
extern fn sg_brush_buffer(w: u32, h: u32, guide: ?[*]const [4]u8, pixels: *[*]u16, address: *u64, source: *?[*]const [4]u8) ?*anyopaque;
extern fn sg_brush_free(handle: *anyopaque) void;
extern fn sg_brush_encode(handle: *anyopaque, pass: *const Pass, size: usize, id: u32, dab: bool) bool;
extern fn sg_brush_submit(handle: *anyopaque) bool;

pub const Settings = extern struct {
    radius: f32,
    feather: f32,
    flow: f32,
    follow: u32 = 0,
    pub fn valid(s: Settings) bool {
        return s.radius > 0 and unit(s.radius) and unit(s.feather) and unit(@abs(s.flow)) and s.flow != 0 and s.follow <= 1;
    }
};
pub const Head = [32]u8;
pub const Planes = std.AutoHashMapUnmanaged(Head, *const Canvas);
// Half-open bounds, in upright source pixels, accumulated between frames.
pub const Region = extern struct {
    x: u32 = 0,
    y: u32 = 0,
    right: u32 = 0,
    bottom: u32 = 0,

    pub fn grow(r: Region, n: u32) Region {
        return .{ .x = r.x -| n, .y = r.y -| n, .right = r.right + n, .bottom = r.bottom + n };
    }
};

pub const Canvas = struct {
    dirty: ?*Region = null,
    handle: *anyopaque,
    pixels: []const u16,
    address: u64,
    width: u32,
    height: u32,
    guide: ?[*]const [4]u8,
    noise: f32,

    pub fn init(w: u32, h: u32, guide: ?[*]const [4]u8) !Canvas {
        if (w == 0 or h == 0 or @max(w, h) > 65535) return error.InvalidMask;
        var pixels: [*]u16 = undefined;
        var address: u64 = undefined;
        var source: ?[*]const [4]u8 = null;
        const handle = sg_brush_buffer(w, h, guide, &pixels, &address, &source) orelse return error.Metal;
        return .{ .width = w, .height = h, .guide = source, .handle = handle, .pixels = pixels[0 .. w * h], .address = address, .noise = if (guide) |rgb| guideNoise(rgb, w, h) else 0 };
    }
    pub fn deinit(self: Canvas) void {
        sg_brush_free(self.handle);
    }
    pub fn submit(self: Canvas) !void {
        if (!sg_brush_submit(self.handle)) return error.Metal;
    }

    // Consecutive packets share an endpoint. Only the beginning of a
    // continuous path stamps an independent dab.
    pub fn paint(self: Canvas, id: u32, settings: Settings, points: []const Point, first: bool) !void {
        if (id == 0 or !settings.valid() or (settings.follow != 0 and self.guide == null) or points.len == 0) return error.InvalidMask;
        var start: usize = 0;
        while (true) {
            const n = @min(17, points.len - start);
            var packet = Packet{ .id = id, .count = @intCast(n), .radius = settings.radius, .feather = settings.feather, .flow = settings.flow, .follow = settings.follow, .points = undefined };
            @memcpy(packet.points[0..n], points[start..][0..n]);
            if (!self.plan(&packet, first and start == 0)) return error.InvalidMask;
            if (start + n == points.len) break;
            start += n - 1;
        }
    }

    fn plan(self: Canvas, packet: *const Packet, dab: bool) bool {
        const width = self.width;
        const height = self.height;
        const extent = V{ @floatFromInt(width), @floatFromInt(height) };
        var pass: Pass = undefined;
        pass.width = width;
        pass.height = height;
        pass.stroke = packet.*;
        pass.stroke.radius *= @reduce(.Max, extent);
        pass.noise = self.noise;
        var prev: V = undefined;

        var lo = extent;
        var hi: V = @splat(0);
        for (pass.stroke.points[0..packet.count], 0..) |*point, i| {
            if (!unit(point.x) or !unit(point.y) or !unit(point.pressure)) return false;
            const p = V{ point.x, point.y } * extent;
            if (packet.follow != 0) {
                const rgb = self.guide.?;
                pass.references[i] = if (i == 0)
                    colour(rgb, width, height, p)
                else
                    sample(rgb, width, height, prev, p);
            }
            prev = p;
            point.x = p[0];
            point.y = p[1];
            lo = @min(lo, p);
            hi = @max(hi, p);
        }
        const pad: V = @splat(pass.stroke.radius + 0.5);
        const start = @floor(@max(@as(V, @splat(0)), lo - pad));
        const size = @ceil(@min(extent, hi + pad)) - start;
        pass.x = @intFromFloat(start[0]);
        pass.y = @intFromFloat(start[1]);
        pass.w = @intFromFloat(size[0]);
        pass.h = @intFromFloat(size[1]);
        if (self.dirty) |r| {
            r.x = if (r.right == 0) pass.x else @min(r.x, pass.x);
            r.y = if (r.bottom == 0) pass.y else @min(r.y, pass.y);
            r.right = @max(r.right, pass.x + pass.w);
            r.bottom = @max(r.bottom, pass.y + pass.h);
        }
        return sg_brush_encode(self.handle, &pass, @sizeOf(Pass), packet.id, dab);
    }
};
pub fn head(text: []const u8) error{InvalidMask}!Head {
    if (text.len != 64) return error.InvalidMask;
    var result: Head = undefined;
    _ = std.fmt.hexToBytes(&result, text) catch return error.InvalidMask;
    return result;
}
