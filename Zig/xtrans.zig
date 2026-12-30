//! Scalar X-Trans reconstruction reference. Work in units of neutral
//! green until the last step, then return unbalanced 16-bit camera RGB.
const std = @import("std");
pub const Method = enum { distance, directional, relative };
pub const Pixel = [3]u16;

// Canonical red or blue site with the other colour immediately below.
// Scripts/xtrans_filters.py fits one filter per 15 degrees on generated
// edges. At scale 8192, only the green taps have a non-zero sum.
const filters: [7][25]i16 = .{
    .{
        -16,  225,  -54,  225,  -16,
        29,   -142, 5189, -142, 29,
        -118, -123, 244,  -123, -118,
        64,   50,   186,  50,   64,
        49,   -124, 2839, -124, 49,
    },
    .{
        1,    291,   -684, 2017,  347,
        38,   -253,  4655, -440,  -135,
        126,  -1467, 336,  -829,  278,
        -279, 1474,  499,  -1027, -94,
        137,  406,   2699, 39,    57,
    },
    .{
        -155, 202,   -466, 3140,  817,
        141,  74,    739,  -583,  -583,
        229,  -2118, 166,  1228,  269,
        -195, 4692,  703,  -1955, 207,
        -102, 502,   1092, 240,   -92,
    },
    .{
        -45,  99,   -326, 120,  2336,
        181,  -5,   150,  266,  -280,
        -324, 157,  441,  739,  -120,
        184,  5102, 45,   -382, 136,
        -273, -77,  40,   61,   -33,
    },
    .{
        -255, 590,  -277, -1110, 1794,
        222,  -154, -622, 373,   628,
        -620, 2811, -339, 3259,  -948,
        1670, 1904, 388,  -875,  195,
        -607, -291, 399,  57,    0,
    },
    .{
        31,   136,  70,   -317, 166,
        -203, -236, -80,  296,  283,
        -180, 3988, -110, 4034, 194,
        1128, -385, -196, -890, 217,
        165,  -36,  150,  -4,   -29,
    },
    .{
        130,  -130, 12,  -130, 130,
        -30,  1,    -52, 1,    -30,
        1537, 2612, 76,  2612, 1537,
        114,  -141, -18, -141, 114,
        8,    -14,  0,   -14,  8,
    },
};

const Sensor = extern struct {
    width: u32,
    height: u32,
    black: u32,
    white: u32,
    neutral: [3]f32,
    cfa: [36]u8,
    transmission: [9]f32 = @splat(0),
    neighbours: [2][36][9][2]u8 = @splat(@splat(@splat(.{ 0, 0 }))),
    sites: [2][36][8][2]u8 = undefined,

    stroke_filters: [7][25]i16 = filters,

    // Keep the scalar accumulation order. Every X-Trans phase has eight
    // sites of each colour in a tile and seven to nine in the disc. A
    // zero-filled unused slot decodes to (-3,-3), outside the disc.
    fn offsets(s: *Sensor) void {
        for (0..36) |i| {
            const row = i / 6;
            for ([_]u8{ 0, 2 }, 0..) |c, plane| {
                var n: usize = 0;
                for (0..6) |y| for (0..6) |x| {
                    if (s.cfa[(row + y) % 6 * 6 + (i + x) % 6] != c) continue;
                    s.sites[plane][i][n] = .{ @intCast(x), @intCast(y) };
                    n += 1;
                };
                n = 0;
                for (0..7) |y| for (0..7) |x| {
                    if (s.cfa[(row + y + 3) % 6 * 6 + (i + x + 3) % 6] != c) continue;
                    const dx = @as(i32, @intCast(x)) - 3;
                    const dy = @as(i32, @intCast(y)) - 3;
                    const d = dx * dx + dy * dy;
                    if (d == 0 or d > 10) continue;
                    s.neighbours[plane][i][n] = .{ @intCast(x), @intCast(y) };
                    n += 1;
                };
            }
        }
    }
};

pub const Lateral = [2][9]f32;

extern fn sg_metal_xtrans(raw: [*]u16, rgb: [*]Pixel, sensor: *const Sensor, lateral: ?*const Lateral) bool;

pub const Frame = struct {
    raw: []u16,
    lateral: ?Lateral = null,
    width: usize,
    height: usize,
    // Filter at (0,0) already accounts for the crop.
    cfa: [36]u8,
    transmission: [9]f32 = @splat(0),
    black: u16,
    white: u16,
    neutral: [3]f32,

    // Both planes are whole page allocations lent until the last band completes.
    pub fn reconstruct(f: Frame, alloc: std.mem.Allocator, out: []Pixel) !void {
        if (comptime @import("builtin").os.tag == .macos and !@import("builtin").is_test)
            return f.metal(out);
        return f.render(alloc, .relative, 1, out);
    }

    fn metal(f: Frame, out: []Pixel) !void {
        if (!validPattern(f.cfa)) return error.InvalidFrame;
        var sensor = Sensor{
            .width = @intCast(f.width),
            .height = @intCast(f.height),
            .black = f.black,
            .white = f.white,
            .neutral = f.neutral,
            .cfa = f.cfa,
            .transmission = f.transmission,
        };
        sensor.offsets();
        if (!sg_metal_xtrans(f.raw.ptr, out.ptr, &sensor, if (f.lateral) |*lens| lens else null)) return error.Metal;
    }

    fn colour(f: Frame, x: usize, y: usize) u8 {
        return f.cfa[6 * (y % 6) + x % 6];
    }

    fn radiusIndex(f: Frame, x: usize, y: usize) f32 {
        const dx = @as(f32, @floatFromInt(2 * x + 1)) - @as(f32, @floatFromInt(f.width));
        const dy = @as(f32, @floatFromInt(2 * y + 1)) - @as(f32, @floatFromInt(f.height));
        return 8 * (dx * dx + dy * dy) / @as(f32, @floatFromInt(f.width * f.width + f.height * f.height));
    }

    // A colour sample at q lands at q - shift in the green plane.
    // Transport its ratio to green, keeping the sharp line at the target
    // site. Estimate that ratio over the eight sites of the same filter.
    fn aligned(f: Frame, x: usize, y: usize, lens: *const Lateral, green: Rows) f32 {
        const c = f.colour(x, y);
        const original = f.sample(y * f.width + x, c);
        if (c == 1) return original;
        const w: f32 = @floatFromInt(f.width);
        const h: f32 = @floatFromInt(f.height);
        const dx = @as(f32, @floatFromInt(x)) - (w - 1) * 0.5;
        const dy = @as(f32, @floatFromInt(y)) - (h - 1) * 0.5;
        const t = @max(1, f.radiusIndex(x, y)) - 1;
        const i: usize = @intFromFloat(t);
        const row = &lens[c / 2];
        const delta = row[i] + (t - @as(f32, @floatFromInt(i))) * (row[i + 1] - row[i]);
        if (delta == 0) return original;
        const sx = dx * delta;
        const sy = dy * delta;
        const left = @as(isize, @intCast(x)) + @as(isize, @intFromFloat(@floor(sx))) - 2;
        const top = @as(isize, @intCast(y)) + @as(isize, @intFromFloat(@floor(sy))) - 2;
        // The same subpixel offset applies to every tap. The 6x6 patch
        // straddles the shifted centre, so green needs just three extra rows.
        const fx = 1 - (sx - @floor(sx));
        const fy = 1 - (sy - @floor(sy));
        const Three = @Vector(3, f32);
        var sum: Three = @splat(0);
        var close: Three = @splat(0);
        for (0..6) |b| {
            const v = @as(usize, @bitCast(top)) +% b;
            if (v >= f.height) continue;
            const y0 = @min(f.height - 1, (y + b) -| 3);
            const y1 = @min(f.height - 1, (y + b) -| 2);
            for (0..6) |a| {
                const u = @as(usize, @bitCast(left)) +% a;
                if (u >= f.width or f.colour(u, v) != c) continue;
                const x0 = @min(f.width - 1, (x + a) -| 3);
                const x1 = @min(f.width - 1, (x + a) -| 2);
                const g0 = std.math.lerp(green.at(f.width, x0, y0).*, green.at(f.width, x1, y0).*, fx);
                const g1 = std.math.lerp(green.at(f.width, x0, y1).*, green.at(f.width, x1, y1).*, fx);
                const sample_green = @max(0, std.math.lerp(g0, g1, fy));
                const rx = @as(f32, @floatFromInt(a)) - 3 + fx;
                const ry = @as(f32, @floatFromInt(b)) - 3 + fy;
                const d = rx * rx + ry * ry;
                const values = Three{ f.sample(v * f.width + u, c), sample_green, 1 };
                sum += values * @as(Three, @splat(1 / (1 + 0.4 * d)));
                close += values * @as(Three, @splat(@exp(-0.45 * d) / (d + 0.0001)));
            }
        }
        if (sum[2] == 0) return original;
        sum /= @splat(sum[2]);
        close /= @splat(close[2]);
        // Saturated writing or thread can have structure in only one
        // channel. Prefer nearby samples when its colour is well supported.
        const range: f32 = @floatFromInt(f.white - f.black);
        const keep = std.math.clamp((@abs(sum[0] - sum[1]) - 0.08 * range) / (0.1 * range), 0, 1);
        const colour_mean = std.math.lerp(sum[0], close[0], keep);
        const green_mean = std.math.lerp(sum[1], close[1], keep);
        const lift = 0.02 * range;
        const g = @max(0, green.at(f.width, x, y).*);
        const corrected = (colour_mean + lift) * (g + lift) / (green_mean + lift) - lift;
        return std.math.clamp(corrected, 0, range / f.neutral[c]);
    }

    fn sample(f: Frame, i: usize, c: usize) f32 {
        const code: f32 = @floatFromInt(@as(i32, f.raw[i]) - f.black);
        return code / f.neutral[c];
    }

    const Four = @Vector(4, f32);
    const Axes = struct { green: Four, change: Four, local: f32 };

    // An axis on X-Trans may have a green site one step away on
    // one side and two steps away on the other. Interpolate by distance.
    fn candidates(f: Frame, x: usize, y: usize) Axes {
        var green: [4]f32 = undefined;
        var change: [4]f32 = undefined;
        var complete = true;
        var sum: f32 = 0;
        var weight: f32 = 0;
        const floor = @as(f32, @floatFromInt(f.white - f.black)) / 512;
        const directions = [_][2]isize{ .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, -1 } };
        axes: for (directions, 0..) |axis, i| {
            var g: [2]f32 = undefined;
            var dist: [2]f32 = @splat(0);
            for ([_]isize{ -1, 1 }, 0..) |sign, side| {
                for (1..3) |r| {
                    const d = sign * @as(isize, @intCast(r));
                    const a = x +% @as(usize, @bitCast(axis[0] * d));
                    const b = y +% @as(usize, @bitCast(axis[1] * d));
                    if (a >= f.width or b >= f.height) break;
                    if (f.colour(a, b) == 1) {
                        g[side] = f.sample(b * f.width + a, 1);
                        dist[side] = @floatFromInt(r);
                        break;
                    }
                }
                if (dist[side] == 0) {
                    complete = false;
                    continue :axes;
                }
            }
            const span = dist[0] + dist[1];
            green[i] = (g[0] * dist[1] + g[1] * dist[0]) / span;
            change[i] = @abs(g[0] - g[1]);
            const cost = floor * span + change[i];
            const w = 1 / (cost * cost);
            sum += w * green[i];
            weight += w;
        }
        const local = if (weight > 0) sum / weight else f.interpolate(x, y, 1, null, .distance, 0, false);
        if (!complete) return .{ .green = @splat(local), .change = @splat(0), .local = local };
        return .{ .green = green, .change = change, .local = local };
    }

    // Two bright sites on opposite sides of a wire can agree perfectly.
    // Favour directions where green and the colour difference both stay
    // smooth at nearby sites of the same colour. Keep the local estimate
    // at borders where the full neighbourhood is unavailable.
    fn guide(f: Frame, x: usize, y: usize) f32 {
        const centre = f.candidates(x, y);
        if (x < 5 or y < 5 or x + 5 >= f.width or y + 5 >= f.height) return centre.local;
        const c = f.colour(x, y);
        const diff = centre.green - @as(Four, @splat(f.sample(y * f.width + x, c)));
        var loss: Four = @splat(0);
        for (y - 3..y + 4) |b| {
            for (x - 3..x + 4) |a| {
                if (f.colour(a, b) != c) continue;
                const neighbour = f.candidates(a, b);
                const other = neighbour.green - @as(Four, @splat(f.sample(b * f.width + a, c)));
                loss += @abs(other - diff) + neighbour.change;
            }
        }
        const floor = @as(f32, @floatFromInt(f.white - f.black)) / 64;
        const cost = loss + @as(Four, @splat(2)) * centre.change + @as(Four, @splat(floor));
        const weights = @as(Four, @splat(1)) / (cost * cost * cost * cost);
        return @reduce(.Add, weights * centre.green) / @reduce(.Add, weights);
    }

    // The first pass estimates green. Interpolate either residuals or
    // regularised ratios at neighbouring sites of the requested colour.
    // To refine green, leave the centre out and invert the same estimate.
    fn interpolate(f: Frame, x: usize, y: usize, channel: usize, plane: ?Rows, method: Method, centre: f32, repeat: bool) f32 {
        var measured: f32 = 0;
        var green: f32 = 0;
        var weight: f32 = 0;
        var energy: f32 = 0;
        const inverse = f.colour(x, y) == channel;
        for (y -| 3..@min(f.height, y + 4)) |b| {
            for (x -| 3..@min(f.width, x + 4)) |a| {
                if (f.colour(a, b) != channel) continue;
                const dx = @max(x, a) - @min(x, a);
                const dy = @max(y, b) - @min(y, b);
                const d = dx * dx + dy * dy;
                if (d == 0 or d > 10) continue;
                const w = 1 / @as(f32, @floatFromInt(if (method == .relative) d else d * d));
                const index = b * f.width + a;
                const v = if (plane) |p| p.sample(f, index, channel) else f.sample(index, channel);
                measured += w * v;
                if (plane) |p| {
                    const g = p.at(f.width, a, b).*;
                    green += w * g;
                    if (inverse) energy += w * (v - g) * (v - g);
                }
                weight += w;
            }
        }
        if (weight == 0) return centre;
        if (method == .distance) return measured / weight;
        const base = (if (inverse) measured else green) / weight;
        const target = (if (inverse) green else measured) / weight;
        const detail = centre - base;
        if (method == .directional) return target + detail;
        // As in bayer.relativePair, avoid division near black or crossing
        // an edge with an unsupported gain. The additive case has gain 1.
        const lift = @as(f32, @floatFromInt(f.white - f.black)) / 64;
        const gain = 1 + (target - base) / (lift + @abs(base) + (if (inverse) 0.25 * @abs(detail) else 0));
        const estimate = target + detail * std.math.clamp(gain, 0, 2);
        if (!inverse) return estimate;
        // Fine texture can alternate the sign of the colour difference.
        // Trust it less when its mean is small compared with its RMS.
        const trust = @min(1, (@abs(target - base) + lift) / (@sqrt(energy / weight) + lift));
        const seed = plane.?.at(f.width, x, y).*;
        const result = centre + trust * (0.75 * (estimate - centre) + 0.25 * (seed - centre));
        if (!repeat) return result;
        // A wrong green seed can tint the next site's estimate too. Revisit
        // fine detail, backing off where a consistent colour dominates it.
        const amount = @min(1, @abs(detail) / (@abs(target - base) + lift));
        return seed + amount * (result - seed);
    }

    // Rotate the patch so the other non-green neighbour is below us.
    // All sixteen red and blue phases then share the same filters.
    fn stroke(f: Frame, x: usize, y: usize, plane: Rows, initial: f32) f32 {
        if (x < 3 or y < 3 or x + 3 >= f.width or y + 3 >= f.height) return initial;
        const width: isize = @intCast(f.width);
        const down: isize = if (f.colour(x, y + 1) != 1) width else if (f.colour(x, y - 1) != 1) -width else if (f.colour(x + 1, y) != 1) 1 else -1;
        const across: isize = if (down == width) 1 else if (down == -width) -1 else if (down == 1) -width else width;
        const centre: isize = @intCast(y * f.width + x);
        const channel = f.colour(x, y);
        const range: f32 = @floatFromInt(f.white - f.black);
        var patch: [49]f32 = undefined;
        var diff: [3]f32 = @splat(0);
        var low = initial;
        var green_low = range;
        var peak: [3]f32 = @splat(0);
        const tile = comptime pattern();
        for (0..7) |j| {
            const row = centre + (@as(isize, @intCast(j)) - 3) * down;
            for (0..7) |i| {
                const index: usize = @intCast(row + (@as(isize, @intCast(i)) - 3) * across);
                const site = tile[(j + 3) % 6 * 6 + (i + 5) % 6];
                const c = if (site == 1) 1 else if (site == 0) channel else 2 - channel;
                const v = f.sample(index, c);
                patch[7 * j + i] = v;
                if (c == 1) {
                    green_low = @min(green_low, v);
                } else {
                    diff[site] += plane.data[index - plane.top * f.width] - v;
                }
                low = @min(low, v);
                peak[site] = @max(peak[site], v);
            }
        }
        // A coloured thread can have strong contrast in red alone. Allow
        // some overshoot on narrow lines, but do not copy the entire
        // red or blue step into an otherwise flat green neighbourhood.
        const margin = 0.015 * range + 0.25 * (peak[1] - green_low);
        const estimate = std.math.clamp(initial, green_low - margin, peak[1] + margin);
        // Near neutral, the measured site already carries the fine detail.
        // Sharp neutral stripes can bias the mean by filter phase.
        // Require colour in the measured highlights as well.
        const high = @max(peak[0], peak[1], peak[2]);
        const spread = high - @min(peak[0], peak[1], peak[2]);
        const chroma = @min(spread, @max(@abs(diff[0]) / 12, @abs(diff[2]) / 11));
        const colour_weight = std.math.clamp((chroma / (high - low + 0.02 * range) - 0.01) * 20, 0, 1);
        if (colour_weight == 0) return estimate;

        // Slopes of the four 2x2 green blocks and two wider green crosses.
        var xx: f32 = 0;
        var xy: f32 = 0;
        var yy: f32 = 0;
        inline for (.{ 1, 4, 22, 25, 9, 30 }, 0..) |k, j| {
            const d = if (j < 4) 1 else 2;
            const p = (patch[k + 8 * d] - patch[k]) / d;
            const q = (patch[k + d] - patch[k + 7 * d]) / d;
            const dx = p + q;
            const dy = p - q;
            xx += dx * dx;
            xy += dx * dy;
            yy += dy * dy;
        }
        const a = xx - yy;
        const b = 2 * xy;
        const coherence = @sqrt(a * a + b * b) / (0.001 * range * range + xx + yy);
        const weight = colour_weight * std.math.clamp((coherence - 0.38) * 2.25, 0, 1);
        if (weight == 0) return estimate;

        // Reflect negative angles. Blend neighbouring 15 degree estimates.
        const angle = @min(6, std.math.atan2(@abs(b), a) * (6.0 / std.math.pi));
        const bin: usize = @min(5, @as(usize, @intFromFloat(angle)));
        var u: f32 = 0;
        var v: f32 = 0;
        for (0..5) |j| {
            for (0..5) |i| {
                const sample_value = patch[7 * (j + 1) + (if (b < 0) 5 - i else 1 + i)];
                u += sample_value * @as(f32, @floatFromInt(filters[bin][j * 5 + i]));
                v += sample_value * @as(f32, @floatFromInt(filters[bin + 1][j * 5 + i]));
            }
        }
        const prediction = (u + (v - u) * (angle - @as(f32, @floatFromInt(bin)))) / 8192;
        return std.math.clamp(estimate + weight * (prediction - estimate), green_low - margin, peak[1] + margin);
    }

    fn pixel(f: Frame, x: usize, y: usize, plane: Rows, method: Method) Pixel {
        const i = y * f.width + x;
        const measured = f.colour(x, y);
        const g = plane.at(f.width, x, y).*;
        var scale = 65535 / @as(f32, @floatFromInt(f.white - f.black));
        if (f.transmission[0] != 0) {
            const t = f.radiusIndex(x, y);
            const j: usize = @intFromFloat(t);
            scale /= f.transmission[j] + (t - @as(f32, @floatFromInt(j))) * (f.transmission[j + 1] - f.transmission[j]);
        }
        var rgb: Pixel = undefined;
        for (&rgb, 0..) |*v, c| {
            const val = if (c == 1) g else if (c == measured) plane.sample(f, i, c) else f.interpolate(x, y, c, plane, method, g, false);
            v.* = @intFromFloat(@round(std.math.clamp(val * f.neutral[c] * scale, 0, 65535)));
        }
        return rgb;
    }

    // Fit and Grid integrate the same reconstructed samples, not a
    // separate RGB per 6x6 cell. Keep only a band and its dependency halo.
    pub fn render(f: Frame, alloc: std.mem.Allocator, method: Method, step: usize, out: []Pixel) !void {
        if (f.width < 6 or f.height < 6 or f.width > 20000 or f.height > 20000 or f.width * f.height != f.raw.len or f.white <= f.black or step == 0 or step > 128) return error.InvalidFrame;
        for (f.neutral) |n| if (!(n >= 0.01 and n <= 100)) return error.InvalidFrame;
        for (f.cfa) |v| if (v > 2) return error.InvalidFrame;
        const w = (f.width + step - 1) / step;
        if (out.len != w * ((f.height + step - 1) / step)) return error.InvalidFrame;
        const band = (128 / step) * step;
        // Three refinements, optional alignment and colour fill each
        // need three rows either side. Reuse the older plane after each pass.
        const extra: usize = if (method == .relative and f.lateral != null) 3 else 0;
        const halo_rows = 12 + extra;
        const capacity = (band + 2 * halo_rows) * f.width;
        const scratch = try alloc.alloc(f32, capacity * @as(usize, if (method == .relative) 2 else 1));
        defer alloc.free(scratch);
        var start: usize = 0;
        while (start < f.height) : (start += band) {
            const end = @min(start + band, f.height);
            const seed = Rows{ .data = scratch[0..capacity], .top = start -| halo_rows };
            for (seed.top..@min(f.height, end + halo_rows)) |y| {
                for (0..f.width) |x| {
                    seed.at(f.width, x, y).* = if (f.colour(x, y) == 1) f.sample(y * f.width + x, 1) else if (method == .distance)
                        f.interpolate(x, y, 1, null, method, 0, false)
                    else
                        f.guide(x, y);
                }
            }
            var plane = seed;
            if (method == .relative) {
                for ([_]usize{ 9, 6, 3 }, 0..) |halo, pass| {
                    const input = plane;
                    plane = .{ .data = if (pass == 1) seed.data else scratch[capacity..], .top = start -| (halo + extra) };
                    for (plane.top..@min(f.height, end + halo + extra)) |y| {
                        for (0..f.width) |x| {
                            const c = f.colour(x, y);
                            const estimate = if (c == 1)
                                input.at(f.width, x, y).*
                            else
                                f.interpolate(x, y, c, input, method, f.sample(y * f.width + x, c), pass != 0);
                            plane.at(f.width, x, y).* = if (pass == 2 and c != 1) f.stroke(x, y, input, estimate) else estimate;
                        }
                    }
                }
            }
            if (extra != 0) {
                const aligned_samples = seed.data;
                for (start -| 3..@min(f.height, end + 3)) |y| {
                    for (0..f.width) |x| {
                        aligned_samples[(y - plane.top) * f.width + x] = f.aligned(x, y, &f.lateral.?, plane);
                    }
                }
                plane.aligned_samples = aligned_samples;
            }
            var y = start;
            while (y < end) : (y += step) {
                var x: usize = 0;
                while (x < f.width) : (x += step) {
                    const right = @min(x + step, f.width);
                    const bottom = @min(y + step, end);
                    var total: [3]u32 = @splat(0);
                    for (y..bottom) |b| {
                        for (x..right) |a| {
                            const rgb = f.pixel(a, b, plane, method);
                            for (&total, rgb) |*sum, v| sum.* += v;
                        }
                    }
                    const area: u32 = @intCast((right - x) * (bottom - y));
                    for (&out[y / step * w + x / step], total) |*v, sum| v.* = @intCast((sum + area / 2) / area);
                }
            }
        }
    }
};

const Rows = struct {
    data: []f32,
    top: usize,
    aligned_samples: ?[]const f32 = null,

    fn sample(rows: Rows, frame: Frame, i: usize, c: usize) f32 {
        if (rows.aligned_samples) |values| return values[i - rows.top * frame.width];
        return frame.sample(i, c);
    }

    fn at(rows: Rows, stride: usize, x: usize, y: usize) *f32 {
        return &rows.data[(y - rows.top) * stride + x];
    }
};

// The stored tile may start on any of the six rows and columns. Counts
// alone also accept arrangements with no nearby green on a given axis.
pub fn validPattern(cfa: [36]u8) bool {
    const tile = comptime pattern();
    for (0..6) |y| {
        next: for (0..6) |x| {
            for (cfa, 0..) |c, i| {
                if (c != tile[(y + i / 6) % 6 * 6 + (x + i) % 6]) continue :next;
            }
            return true;
        }
    }
    return false;
}

fn pattern() [36]u8 {
    var cfa: [36]u8 = undefined;
    for (&cfa, 0..) |*v, i| {
        const x = i % 6;
        const y = i / 6;
        const cross = (y % 3 == 2) != (x % 3 == 2);
        v.* = if (cross) @intCast(((x + y + @as(usize, @intFromBool(y % 3 == 2))) % 2) * 2) else 1;
    }
    return cfa;
}

test "X-Trans limits false colour on narrow grey diagonals" {
    try checkDiagonal(3, 5);
    try checkDiagonal(8, 10);
}

fn checkDiagonal(slope: usize, thickness: usize) !void {
    const w = 96;
    const h = 84;
    var raw: [w * h]u16 = undefined;
    for (&raw, 0..) |*v, i| {
        const x = i % w;
        const y = i / w;
        v.* = if ((slope * x + y) % 29 < thickness) 8192 else 49152;
    }
    const frame = Frame{ .width = w, .height = h, .raw = &raw, .black = 0, .white = 65535, .neutral = .{ 1, 1, 1 }, .cfa = pattern() };
    var pixels: [w * h]Pixel = undefined;
    try frame.render(std.testing.allocator, .relative, 1, &pixels);
    // RMS channel spread within 5% of the step, away from partial neighbourhoods.
    var total: u64 = 0;
    for (12..h - 12) |y| {
        for (12..w - 12) |x| {
            const p = pixels[y * w + x];
            const spread = @max(p[0], p[1], p[2]) - @min(p[0], p[1], p[2]);
            total += @as(u64, spread) * spread;
        }
    }
    try std.testing.expect(total < 2048 * 2048 * (w - 24) * (h - 24));
}

test "X-Trans keeps a thin dark line continuous against coloured light" {
    const w = 80;
    const h = 96;
    const cfa = pattern();
    var raw: [w * h]u16 = undefined;
    var expected: [h]f32 = undefined;
    // A sloping stroke with wider, slightly displaced red and blue images.
    // Even when the sky is smooth the centre has different filter phases.
    for (0..h) |y| {
        const centre = 28 + @as(f32, @floatFromInt(y)) / 5;
        for (0..w) |x| {
            const d = @as(f32, @floatFromInt(x)) - centre;
            const g = 0.43 - 0.30 * @exp(-d * d);
            if (@abs(d) < 0.5) expected[y] = g;
            const v = switch (cfa[y % 6 * 6 + x % 6]) {
                0 => 0.29 - 0.14 * @exp(-0.45 * (d - 0.3) * (d - 0.3)),
                1 => g,
                else => 0.61 - 0.32 * @exp(-0.45 * (d + 0.3) * (d + 0.3)),
            };
            raw[y * w + x] = @intFromFloat(@round(v * 65535));
        }
    }
    const frame = Frame{ .width = w, .height = h, .raw = &raw, .black = 0, .white = 65535, .neutral = .{ 1, 1, 1 }, .cfa = cfa };
    var pixels: [w * h]Pixel = undefined;
    try frame.render(std.testing.allocator, .relative, 1, &pixels);
    var total: f32 = 0;
    for (16..h - 16) |y| {
        const x = 28 + (y + 2) / 5;
        const green = @as(f32, @floatFromInt(pixels[y * w + x][1])) / 65535;
        total += (green - expected[y]) * (green - expected[y]);
    }
    try std.testing.expect(@sqrt(total / (h - 32)) < 0.03);
}

test "X-Trans keeps a thin red thread on blue cloth dark in green" {
    const w = 84;
    const h = 96;
    const cfa = pattern();
    var src: [w * h]u16 = undefined;
    for (&src, 0..) |*v, i| {
        const x = i % w;
        const y = i / w;
        const c = cfa[y % 6 * 6 + x % 6];
        const d: f32 = @floatFromInt(@as(i32, @intCast(3 * x)) - @as(i32, @intCast(y)) - 72);
        const thread = @exp(-d * d / 18);
        const blue = [3]f32{ 0.04, 0.09, 0.47 };
        const red = [3]f32{ 0.61, 0.06, 0.055 };
        v.* = @intFromFloat(@round((blue[c] + thread * (red[c] - blue[c])) * 65535));
    }
    const frame = Frame{ .width = w, .height = h, .raw = &src, .black = 0, .white = 65535, .neutral = .{ 1, 1, 1 }, .cfa = cfa };
    var pixels: [w * h]Pixel = undefined;
    try frame.render(std.testing.allocator, .relative, 1, &pixels);
    // Neither material has more than 9% green. Allow some overshoot,
    // but never the white pinpoints from copying the red contrast.
    for (12..h - 12) |y| {
        const x = 24 + (y + 1) / 3;
        const rgb = pixels[y * w + x];
        try std.testing.expect(rgb[1] < 8192);
    }
}

test "X-Trans aligns colour without speckles along a thin blue line" {
    const w = 192;
    const h = 180;
    const cfa = pattern();
    var raw: [w * h]u16 = undefined;
    for (&raw, 0..) |*v, i| {
        const x = i % w;
        const y = i / w;
        const c = cfa[y % 6 * 6 + x % 6];
        const shift: f32 = switch (c) {
            0 => 0.004,
            1 => 0,
            else => -0.004,
        };
        const u = @as(f32, @floatFromInt(x)) - (w - 1) * 0.5;
        const t = @as(f32, @floatFromInt(y)) - (h - 1) * 0.5;
        const d = (u - 0.25 * t) * (1 - shift) - 53;
        const sky = [3]f32{ 0.29, 0.42, 0.57 };
        v.* = @intFromFloat(@round(65535 * sky[c] * (1 - 0.85 * @exp(-d * d))));
    }
    const frame = Frame{
        .width = w,
        .height = h,
        .raw = &raw,
        .black = 0,
        .white = 65535,
        .neutral = .{ 1, 1, 1 },
        .cfa = cfa,
        .lateral = .{ @splat(0.004), @splat(-0.004) },
    };
    var pixels: [w * h]Pixel = undefined;
    try frame.reconstruct(std.testing.allocator, &pixels);
    var total: f32 = 0;
    for (20..h - 20) |y| {
        const x = 126 + (y + 2) / 4;
        const p = pixels[y * w + x];
        const r = @as(f32, @floatFromInt(p[0])) / 0.29;
        const b = @as(f32, @floatFromInt(p[2])) / 0.57;
        total += (r - b) * (r - b);
    }
    try std.testing.expect(@sqrt(total / (h - 40)) < 0.04 * 65535);
}

test "Metal X-Trans agrees with the scalar reference across bands and partial edges" {
    if (comptime @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const alloc = std.heap.page_allocator;
    const w = 73;
    const h = 515;
    const raw = try alloc.alloc(u16, w * h);
    defer alloc.free(raw);
    const out = try alloc.alloc(Pixel, raw.len);
    defer alloc.free(out);
    const expected = try alloc.alloc(Pixel, raw.len);
    defer alloc.free(expected);
    for ([_]u16{ 4095, 16383 }) |white| {
        for (raw, 0..) |*v, i| v.* = @intCast((i * 137 + i / 13) % (white + 1));
        const frame = Frame{
            .width = w,
            .height = h,
            .raw = raw,
            .black = (white + 1) / 16,
            .white = white,
            .neutral = .{ 0.56, 1, 0.73 },
            .cfa = pattern(),
            .lateral = if (white == 4095) null else .{ @splat(0.004), @splat(-0.003) },
        };
        try frame.render(alloc, .relative, 1, expected);
        try frame.metal(out);
        for (expected, out) |a, b| {
            for (a, b) |x, y| try std.testing.expect(@max(x, y) - @min(x, y) <= 1);
        }
    }
}

test "X-Trans preserves captured sites and area means across band boundaries and partial cells" {
    const w = 37;
    const h = 139;
    const cfa = pattern();
    var src: [w * h]u16 = undefined;
    for (&src, 0..) |*v, i| v.* = @intCast(i * 137 % 65536);
    const frame = Frame{ .width = w, .height = h, .raw = &src, .black = 0, .white = 65535, .neutral = .{ 0.5, 1, 0.7 }, .cfa = cfa };
    var rgb: [w * h]Pixel = undefined;
    try frame.render(std.testing.allocator, .relative, 1, &rgb);
    for (rgb, src, 0..) |v, raw, i| try std.testing.expectEqual(raw, v[frame.colour(i % w, i / w)]);
    for ([_]usize{ 5, 18 }) |step| {
        var small: [w * h]Pixel = undefined;
        const width = (w + step - 1) / step;
        const n = width * ((h + step - 1) / step);
        try frame.render(std.testing.allocator, .relative, step, small[0..n]);
        for (small[0..n], 0..) |v, i| {
            const left = i % width * step;
            const top = i / width * step;
            var sum: [3]u32 = @splat(0);
            var count: u32 = 0;
            for (top..@min(h, top + step)) |y| {
                for (left..@min(w, left + step)) |x| {
                    for (&sum, rgb[y * w + x]) |*s, c| s.* += c;
                    count += 1;
                }
            }
            for (sum, v) |s, c| try std.testing.expectEqual((s + count / 2) / count, c);
        }
    }
}
