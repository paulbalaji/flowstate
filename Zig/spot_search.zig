//! Exhaust every integer translation in the local search window on one
//! fixed guide. Match the collar, then inspect the whole interior of any
//! prospective winner. A good seam alone can hide a second blemish.
const std = @import("std");
const p = @import("spot_patch.zig");
const r = @import("spot_record.zig");
const map = @import("edit_coordinates.zig");
const RGB = p.RGB;
const Allocator = std.mem.Allocator;

fn norm(v: RGB) f32 {
    return @reduce(.Add, v * v) / 3;
}
fn scalar(v: f32) RGB {
    return @splat(v);
}

// Mean absolute differences along both axes and both diagonals distinguish fine
// texture from a broad change in light, without requiring matching phase.
const Direction = @Vector(4, f32);
fn light(rgb: [3]f32) f32 {
    return 0.288 * rgb[0] + 0.712 * rgb[1];
}

fn gradients(image: p.Image, pos: usize) Direction {
    const a = light(image.pixels[pos]);
    const b = light(image.pixels[pos + 1]);
    const c = light(image.pixels[pos + image.width]);
    const d = light(image.pixels[pos + image.width + 1]);
    const diff = Direction{ a - b, a - c, a - d, b - c };
    return @abs(diff);
}

const Sample = struct { pos: usize, value: RGB };
const Edge = struct { pos: usize, other: usize, change: RGB };
const Template = struct {
    edges: []const Edge,
    ring: []const Sample,
    inside: []const usize,
    cells: []const usize,
    detail: Direction,
    mean: RGB,
    spread: f32,

    fn init(a: Allocator, mask: p.Patch, image: p.Image, mode: r.Mode) !Template {
        var ring: std.ArrayList(Sample) = .empty;
        var inside: std.ArrayList(usize) = .empty;
        var cells: std.ArrayList(usize) = .empty;
        var amount: Direction = @splat(0);
        var count: f32 = 0;
        const w = mask.box.width;
        for (mask.alpha, 0..) |v, i| {
            const pos = mask.index(i, image.width);
            // Never learn texture from the blemish or cross a cropped edge.
            if (i % w + 1 < w and i + w < mask.alpha.len) {
                const corners = [_]usize{ i, i + 1, i + w, i + w + 1 };
                if (v >= 0.99) {
                    try cells.append(a, pos);
                } else if (v == 0) {
                    var near = false;
                    for (corners) |j| {
                        if (mask.alpha[j] > 0) break;
                        near = near or mask.collar(j);
                    } else if (near) {
                        amount += gradients(image, pos);
                        count += 1;
                    }
                }
            }
            if (v > 0) {
                try inside.append(a, pos);
                continue;
            }
            if (mask.collar(i))
                try ring.append(a, .{ .pos = pos, .value = image.pixels[pos] });
        }
        // A dab can fall between the pixels of this small guide.
        if (inside.items.len == 0) {
            const middle = mask.alpha.len / 2;
            for (0..mask.alpha.len) |i| {
                const pos = mask.index(i, image.width);
                if (i == middle) try inside.append(a, pos) else try ring.append(a, .{ .pos = pos, .value = image.pixels[pos] });
            }
        }
        if (ring.items.len == 0) return error.NoRoom;
        if (mode != .clone) {
            const colours = try a.alloc(RGB, ring.items.len);
            for (ring.items, colours) |sample, *colour| colour.* = sample.value;
            const rim = try p.Rim.init(a, colours);
            var outside: usize = 0;
            for (colours) |colour| if (rim.weight(colour) == 0) {
                outside += 1;
            };
            // A second surface covering a substantial arc of the rim must
            // survive even when the first surface is almost uniform.
            if (outside * 5 <= ring.items.len) {
                var kept: usize = 0;
                for (ring.items) |sample| {
                    if (rim.weight(sample.value) == 0) continue;
                    ring.items[kept] = sample;
                    kept += 1;
                }
                ring.items.len = kept;
            }
        }
        const n = ring.items.len;
        var mean: RGB = @splat(0);
        for (0..n) |i| {
            mean += ring.items[i].value;
        }
        mean /= scalar(@floatFromInt(n));
        var variance: f32 = 0;
        for (ring.items) |sample| variance += norm(sample.value - mean);
        const spread = @sqrt(variance / @as(f32, @floatFromInt(n)));
        var edges: std.ArrayList(Edge) = .empty;
        if (mode != .clone and spread > 0.1) {
            for (ring.items, 0..) |sample, i| {
                for (ring.items[i + 1 ..]) |next| {
                    const step = next.pos - sample.pos;
                    if (step > image.width + 1) break;
                    if (step != 1 and step + 1 < image.width) continue;
                    const x = sample.pos % image.width;
                    const u = next.pos % image.width;
                    if (@max(x, u) - @min(x, u) > 1) continue;
                    const change = next.value - sample.value;
                    if (norm(change) > 0.0025)
                        try edges.append(a, .{ .pos = sample.pos, .other = next.pos, .change = change });
                }
            }
        }
        return .{
            .edges = edges.items,
            .ring = ring.items,
            .inside = inside.items,
            .cells = if (count > 0) cells.items else &.{},
            .detail = amount / @as(Direction, @splat(@max(1, count))),
            .mean = mean,
            .spread = spread,
        };
    }

    fn score(t: Template, image: p.Image, delta: isize, mode: r.Mode, clean: bool, best: f32) ?f32 {
        const count: f32 = @floatFromInt(t.ring.len);
        // At a crossing, a donor can agree on the roof and sky but miss
        // a wall beside them. Bound that loss in both colour and gradient.
        const crossing = t.edges.len != 0;
        const cap: f32 = if (crossing) 0.01 else std.math.inf(f32);
        var sum: RGB = @splat(0);
        var square: f32 = 0;
        for (t.ring, 0..) |sample, i| {
            const diff = @as(RGB, image.pixels[p.shifted(sample.pos, delta)]) - sample.value;
            sum += diff;
            square += @min(cap, norm(diff));
            if (i == 7 and square * 0.08 > best * count) return null;
        }
        const offset = sum / scalar(count);
        const penalty: f32 = if (mode == .clone or crossing or !clean) 1 else 0.08;
        const seam = @max(0, square / count - (1 - penalty) * norm(offset));
        if (!(seam < best)) return null;
        var edges: f32 = 0;
        for (t.edges) |edge| {
            const from = @as(RGB, image.pixels[p.shifted(edge.other, delta)]) - @as(RGB, image.pixels[p.shifted(edge.pos, delta)]);
            edges += @min(cap, norm(edge.change - from));
        }
        const centre = t.mean + offset;
        const limit = 0.025 + 0.10 * @sqrt(norm(t.mean)) + t.spread * 5;
        var energy: f32 = 0;
        var mark: f32 = 0;
        for (t.inside) |pos| {
            const power = norm(@as(RGB, image.pixels[p.shifted(pos, delta)]) - centre);
            // Without a clean place, the one whose worst mark stands out least wins.
            if (!(power <= limit * limit)) mark = @max(mark, power - limit * limit);
            if (clean and mark > 0 or !(seam + mark < best)) return null;
            energy += power;
        }
        const texture = @sqrt(energy / @as(f32, @floatFromInt(t.inside.len))) - t.spread;
        // A strong step dominates directional averages. Use its actual
        // position above in preference to the texture statistic.
        if (crossing) {
            const cost = seam + mark + edges / count + 0.03 * texture * texture;
            return if (cost < best) cost else null;
        }
        var value = seam + mark + 0.4 * texture * texture;
        if (value < best and t.cells.len > 0) {
            var amount: Direction = @splat(0);
            for (t.cells) |pos| amount += gradients(image, p.shifted(pos, delta));
            // A smooth centre can sit inside a highly textured rim. Compare
            // the opaque core, scaling a relative loss by local contrast.
            const diff = amount / @as(Direction, @splat(@floatFromInt(t.cells.len))) - t.detail;
            const scale = @max(1e-10, @reduce(.Add, t.detail * t.detail));
            value += @reduce(.Add, diff * diff) * @min(4, t.spread * t.spread / scale);
        }
        return if (value < best) value else null;
    }
};

pub fn choose(a: Allocator, image: p.Image, set: *const r.Set, index: usize) !r.Point {
    const s = set.record.spots[index];
    const orientation = set.record.orientation;
    const mask = try p.Patch.init(a, image, set, index, false);
    const b = mask.box;
    const span = @max(24, @min(128, 2 * @max(b.width, b.height)));
    const t = try Template.init(a, mask, image, s.mode);
    const x0: isize = @intCast(b.x);
    const y0: isize = @intCast(b.y);
    const stride: isize = @intCast(image.width);
    const width: isize = @intCast(b.width);
    const height: isize = @intCast(b.height);
    const target = map.upright(s.target, orientation);
    const tolerance = 0.012 + 0.07 * @sqrt(norm(t.mean)) + 1.65 * t.spread;
    var result: ?r.Point = null;
    // Without a clean place nearby take the closest match, first there and then
    // anywhere. Dragging a poor source costs less than painting again.
    const steps = [_]struct { clean: bool, span: usize }{ .{ .clean = true, .span = span }, .{ .clean = false, .span = span }, .{ .clean = false, .span = @max(image.width, image.height) } };
    for (steps) |step| {
        var best = if (step.clean) tolerance * tolerance else std.math.inf(f32);
        for (b.y -| step.span..@min(image.height - b.height, b.y + step.span) + 1) |y| {
            const dy = @as(isize, @intCast(y)) - y0;
            for (b.x -| step.span..@min(image.width - b.width, b.x + step.span) + 1) |x| {
                const dx = @as(isize, @intCast(x)) - x0;
                if (@abs(dx) < width and @abs(dy) < height) continue;
                const distance: f32 = @floatFromInt(dx * dx + dy * dy);
                const priority = distance * 1e-10;
                if (priority >= best) continue;
                const score = t.score(image, dy * stride + dx, s.mode, step.clean, best - priority) orelse continue;
                const candidate = map.original(target + map.V{ @floatFromInt(dx), @floatFromInt(dy) } / image.size(), orientation);
                if (!r.validPoint(candidate)) continue;
                best = score + priority;
                result = candidate;
            }
        }
        if (result != null) break;
    }
    return result orelse error.NoRoom;
}
