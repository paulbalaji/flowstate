//! Find long architectural edges in a small greyscale rendition. Only
//! accept a family when separated lines agree about its vanishing point.
const std = @import("std");
const perspective = @import("perspective.zig");
const Line = perspective.Line;
const side = 512;
const bins = 97;
const stride = side * 2;
const max_slope = 0.48;
const Edge = struct { slope: f32 = 2, strength: u16 = 0 };
const Peak = struct {
    intercept: f64,
    slope: f64,
    support: usize,
};
const Estimate = struct {
    roll: f64,
    convergence: f64,
    support: usize,
    span: f64,
    fn line(self: Estimate, vertical: bool, a: f64, aspect: f64) Line {
        const slope = (self.roll + a * self.convergence) / aspect;
        const dy = @min(0.42, 0.18 / @max(0.001, @abs(slope)));
        const start = a + 0.5 - dy * slope;
        const end = a + 0.5 + dy * slope;
        return if (vertical)
            .{ .x = start, .y = 0.5 - dy, .end_x = end, .end_y = 0.5 + dy }
        else
            .{ .x = 0.5 - dy, .y = start, .end_x = 0.5 + dy, .end_y = end };
    }
};

fn number(n: usize) f64 {
    return @floatFromInt(n);
}

// Trace in both directions from a vote peak. Require actual edge coverage
// along the line, then refit sub-bin slope from the supporting pixels.
fn trace(edges: []const Edge, w: usize, h: usize, start: f64, slope: f64) ?Peak {
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxy: f64 = 0;
    var syy: f64 = 0;
    var count: usize = 0;
    var run: usize = 0;
    var longest: usize = 0;
    var last: usize = 0;
    for (1..h - 1) |j| {
        const y = number(j) + 0.5 - number(h) * 0.5;
        const x = start + y * slope;
        if (x < 2 or x >= number(w) - 2) continue;
        const centre: usize = @intFromFloat(@round(x));
        var best: usize = 0;
        var weight: u16 = 0;
        for (centre - 1..centre + 2) |i| {
            const edge = edges[j * w + i];
            if (@abs(edge.slope - slope) < 0.22 and edge.strength > weight) {
                best = i;
                weight = edge.strength;
            }
        }
        if (weight == 0) continue;
        if (j - last > 4) run = 0;
        last = j;
        run += 1;
        longest = @max(longest, run);
        sx += number(best);
        sy += y;
        syy += y * y;
        sxy += number(best) * y;
        count += 1;
    }
    if (count * 4 < h or longest * 7 < h) return null;
    const n = number(count);
    const b = (sxy * n - sx * sy) / (syy * n - sy * sy);
    return .{ .intercept = ((sx - b * sy) / n + 0.5) / number(w) - 0.5, .slope = b, .support = count };
}

fn consensus(peaks: []const Peak, h: usize, aspect: f64) ?Estimate {
    var best: ?Estimate = null;
    for (peaks, 0..) |a, i| {
        for (peaks[0..i]) |b| {
            const span = @abs(a.intercept - b.intercept);
            if (span < 0.16) continue;
            const converge = (a.slope - b.slope) / (a.intercept - b.intercept);
            const roll = a.slope - a.intercept * converge;
            if (@abs(roll) > 0.20 or @abs(converge) / aspect > 1.15) continue;
            var support: usize = 0;
            var n: usize = 0;
            var sx: f64 = 0;
            var sy: f64 = 0;
            var sxx: f64 = 0;
            var sxy: f64 = 0;
            for (peaks) |p| {
                if (@abs(p.slope - roll - p.intercept * converge) > 0.016) continue;
                support += p.support;
                n += 1;
                const weight = number(p.support);
                sx += p.intercept * weight;
                sy += p.slope * weight;
                sxx += p.intercept * p.intercept * weight;
                sxy += p.slope * p.intercept * weight;
            }
            if (n < 3 or support < h or (best != null and support <= best.?.support)) continue;
            const weight = number(support);
            const k = (sxy * weight - sx * sy) / (sxx * weight - sx * sx);
            best = .{ .roll = (sy - sx * k) / weight, .convergence = k, .support = support, .span = span };
        }
    }
    return best;
}

// The long straight edges that run roughly along the short way of `w`.
fn trail(pixels: []const u8, w: usize, h: usize, vertical: bool, edges: []Edge, votes: []u16, peaks: *[24]Peak) []Peak {
    @memset(votes, 0);
    @memset(edges, .{});
    const dx: usize = if (vertical) 1 else h;
    const dy: usize = if (vertical) w else 1;
    for (1..h - 1) |j| {
        const y = number(j) + 0.5 - number(h) * 0.5;
        for (1..w - 1) |i| {
            const k = i * dx + j * dy;
            const left: i32 = pixels[k - dx];
            const right: i32 = pixels[k + dx];
            const top: i32 = pixels[k - dy];
            const bottom: i32 = pixels[k + dy];
            const gx = right - left;
            const gy = bottom - top;
            if (@abs(gx) < 25 or @abs(gy) * 4 > @abs(gx) * 3) continue;
            const slope = -@as(f64, @floatFromInt(gy)) / @as(f64, @floatFromInt(gx));
            edges[j * w + i] = .{ .slope = @floatCast(slope), .strength = @intCast(@abs(gx)) };
            const low: usize = @intFromFloat(@max(0, (slope + max_slope - 0.22) * 100));
            const high: usize = @intFromFloat(std.math.clamp((slope + max_slope + 0.23) * 100, 0, bins));
            if (low >= high) continue;
            for (low..high) |bin| {
                const intercept = number(i) - y * (number(bin) * 0.01 - max_slope);
                const offset: usize = @intFromFloat(@round(intercept) + side / 2);
                votes[bin * stride + offset] += 1;
            }
        }
    }
    var n: usize = 0;
    for (0..48) |_| {
        var top: u16 = 0;
        var index: usize = 0;
        for (votes, 0..) |v, i| {
            if (v > top) {
                top = v;
                index = i;
            }
        }
        if (@as(usize, top) * 6 < h) break;
        const bin = index / stride;
        const pos = index % stride;
        for (bin -| 3..@min(bin + 4, bins)) |row| @memset(votes[row * stride + pos - 4 .. row * stride + pos + 5], 0);
        const peak = trace(edges, w, h, number(pos) - side / 2, number(bin) * 0.01 - max_slope) orelse continue;
        if (@abs(peak.intercept) > 0.52) continue;
        for (peaks[0..n]) |p| {
            if (@abs(peak.intercept - p.intercept) < 0.035) break;
        } else {
            peaks[n] = peak;
            n += 1;
            if (n == peaks.len) break;
        }
    }
    return peaks[0..n];
}

fn family(pixels: []const u8, w: usize, h: usize, vertical: bool, edges: []Edge, votes: []u16) ?Estimate {
    var peaks: [24]Peak = undefined;
    return consensus(trail(pixels, w, h, vertical, edges, votes, &peaks), h, number(w) / number(h));
}

/// Two points in pixels on each long upright edge, for a picture up to 512 px.
pub fn uprights(allocator: std.mem.Allocator, grey: []const u8, w: usize, h: usize) ![][2][2]f64 {
    if (@min(w, h) < 64 or @max(w, h) > side) return &.{};
    const edges = try allocator.alloc(Edge, w * h);
    defer allocator.free(edges);
    const votes = try allocator.alloc(u16, bins * stride);
    defer allocator.free(votes);
    var peaks: [24]Peak = undefined;
    const found = trail(grey, w, h, true, edges, votes, &peaks);
    const lines = try allocator.alloc([2][2]f64, found.len);
    for (lines, found) |*line, p| {
        const middle = (p.intercept + 0.5) * number(w) - 0.5;
        const half = number(h) / 2 - 0.5;
        line.* = .{ .{ middle - half * p.slope, 0 }, .{ middle + half * p.slope, number(h) - 1 } };
    }
    return lines;
}

pub export fn sg_perspective_auto(grey: [*]const u8, w: usize, h: usize, result: *perspective.Matrix) bool {
    if (@min(w, h) < 64 or @max(w, h) > side) return false;
    const allocator = std.heap.page_allocator;
    const edges = allocator.alloc(Edge, w * h) catch return false;
    defer allocator.free(edges);
    const votes = allocator.alloc(u16, bins * stride) catch return false;
    defer allocator.free(votes);
    const vertical = family(grey[0 .. w * h], w, h, true, edges, votes) orelse return false;
    const aspect = number(w) / number(h);
    // A roof can recede into the distance. Never use it alone to infer roll.
    // Require at least a frame and a half of supporting uprights.
    if (vertical.support * 2 < h * 3) return false;
    const horizontal = family(grey[0 .. w * h], h, w, false, edges, votes);
    var across = Estimate{ .roll = 0, .convergence = 0, .support = 0, .span = 0 };
    if (horizontal) |u| {
        if (u.support >= 2 * w) {
            // Two strong but conflicting directions suggest multiple facades
            // or a curved wall. Don't choose one on the photographer's behalf.
            if (@abs(u.roll + vertical.roll) > 0.01) return false;
            across = u;
            if (@abs(across.convergence) * across.span < 0.025) across.convergence = 0;
        }
    }
    // One family alone needs a degree of spread and a plausible roll.
    // Two agreeing families can also identify a small tilt.
    if (across.support == 0 and @abs(vertical.roll) > 0.05) return false;
    if (@abs(vertical.convergence) * vertical.span < 0.018 and
        (across.support == 0 or @abs(vertical.roll - across.roll) < 0.015)) return false;
    // Keep level lines level when the picture gives no horizontal evidence.
    const matrix = perspective.solve(&.{
        vertical.line(true, -0.25, aspect),    vertical.line(true, 0.25, aspect),
        across.line(false, -0.25, 1 / aspect), across.line(false, 0.25, 1 / aspect),
    }, aspect) orelse return false;
    // A twofold change in perspective scale across the frame can crop
    // away the subject. Leave that decision to a photographer with guides.
    const p = matrix[6];
    const q = matrix[7];
    const near = 1 + @min(0, p) + @min(0, q);
    const far = 1 + @max(0, p) + @max(0, q);
    if (near * 2 < far) return false;
    result.* = matrix;
    return true;
}

test "Auto leaves an ambiguous sky alone and straightens converging edges" {
    const w = 400;
    const h = 300;
    var pixels: [w * h]u8 = @splat(0);
    for (&pixels, 0..) |*v, i| v.* = @intCast((i / w) / 2);
    var result = perspective.identity;
    try std.testing.expect(!sg_perspective_auto(&pixels, w, h, &result));
    try std.testing.expectEqual(perspective.identity, result);

    for (0..h) |y| {
        for ([_]i32{ -3, -2, -1, 1, 2, 3 }) |k| {
            const x: usize = @intFromFloat(@round(200 + @as(f64, @floatFromInt(k)) * (35 + 20 * number(y) / (h - 1))));
            @memset(pixels[y * w + x - 2 .. y * w + x + 3], 255);
        }
    }
    try std.testing.expect(sg_perspective_auto(&pixels, w, h, &result));
    for ([_]f64{ -3, 3 }) |k| {
        const top = perspective.map(&result, .{ (200 + k * 35) / w, 0 });
        const bottom = perspective.map(&result, .{ (200 + k * 55) / w, 1 });
        try std.testing.expect(@abs(top[0] - bottom[0]) * w < 3);
    }
}
