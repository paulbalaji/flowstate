//! Optional RAF lens data. Radii are sampled uniformly in squared distance.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const radial = @import("radial.zig");
const xtrans = @import("xtrans.zig");
const invalid = error.InvalidRaf;

// RAFData SRATIONAL arrays have a header, nine normalised radii,
// then one group of nine samples per channel. The two-channel
// record repeats the header at the end.
fn table(raw: tiff.Ifd, comptime tag: u16, comptime channels: usize) ![channels][9]f64 {
    const bytes = try raw.read(tag, 10, if (channels == 2) 29 else 19);
    if (tiff.word(bytes[4..], .little) != 9 or try tiff.zrRatio(bytes, 0) <= 0) return invalid;
    if (channels == 2 and !std.mem.eql(u8, bytes[0..8], bytes[224..])) return invalid;
    var result: [channels][9]f64 = undefined;
    for (1..10) |i| {
        const r = try tiff.zrRatio(bytes, 8 * i);
        if (r <= 0 or @abs(r * r - @as(f64, @floatFromInt(i)) / 8) > 0.002) return invalid;
        for (&result, 0..) |*plane, c| {
            const v = try tiff.zrRatio(bytes, 8 * (i + 9 + 9 * c));
            if (@abs(v) > switch (tag) {
                0xf00f => 0.005,
                0xf00b => 20,
                else => 100,
            }) return invalid;
            plane[i - 1] = v;
        }
    }
    return result;
}

pub fn checkHeader(raw: tiff.Ifd) !void {
    inline for (.{ 0xf00b, 0xf00f, 0xf010 }, .{ 1, 2, 1 }) |tag, channels| {
        if (raw.find(tag)) |row| {
            // Earlier cameras store ten or eleven knots. Check their
            // storage without interpreting them as a nine-knot grid.
            const count = tiff.word(row[4..], .little);
            if (count == (if (channels == 2) 31 else 23)) {
                _ = try raw.read(tag, 10, count);
            } else {
                _ = try table(raw, tag, channels);
            }
        }
    }
}

// Percentage transmission at the same squared radii. Use a zero
// first entry to skip shading entirely for absent or flat records.
pub fn transmission(raw: tiff.Ifd) [9]f32 {
    const none: [9]f32 = @splat(0);
    const curve = (table(raw, 0xf010, 1) catch return none)[0];
    var result: [9]f32 = undefined;
    result[0] = 1;
    for (curve[0..8], 1..) |value, i| {
        if (value < 25 or value > 100) return none;
        result[i] = @floatCast(value / 100);
    }
    return if (std.mem.allEqual(f32, &result, 1)) none else result;
}

pub fn lateral(raw: tiff.Ifd) ?xtrans.Lateral {
    const values = table(raw, 0xf00f, 2) catch return null;
    var lens: xtrans.Lateral = undefined;
    var active = false;
    for (values, &lens) |row, *dst| {
        for (row, dst) |v, *d| {
            d.* = @floatCast(v);
            active = active or v != 0;
        }
    }
    return if (active) lens else null;
}

// The recorded percentage is indexed by source radius. Iterate on
// the 16 knots only. The whole image still takes one rectilinear pass.
pub fn distortion(raw: tiff.Ifd, w: usize, h: usize) ?radial.Polynomial {
    const curve = (table(raw, 0xf00b, 1) catch return null)[0];
    if (std.mem.allEqual(f64, &curve, 0)) return null;
    const weights = comptime radial.weights(16);
    const edge: f64 = @floatFromInt(@min(w, h));
    const near = edge * edge / @as(f64, @floatFromInt(w * w + h * h));
    var p: radial.Polynomial = .{ 1, 0, 0, 0 };
    for (0..10) |_| {
        var next: radial.Polynomial = .{ 1, 0, 0, 0 };
        for (weights, 1..) |row, j| {
            const r2 = @as(f64, @floatFromInt(j * j)) / 256;
            const scale = p[0] + r2 * (p[1] + r2 * (p[2] + r2 * p[3]));
            const t = @min(8, 8 * r2 * scale * scale);
            const i: usize = @intFromFloat(t);
            const low = if (i == 0) 0 else curve[i - 1];
            const delta = low + (curve[i] - low) * (t - @as(f64, @floatFromInt(i)));
            for (row, &next) |weight, *d| d.* += weight * delta / 100;
        }
        // Bound the derivative of the source radius, including between knots.
        if (next[0] + 3 * @min(next[1], 0) + 5 * @min(next[2], 0) + 7 * @min(next[3], 0) <= 0) return null;
        const limit = radial.maximum(next, near, 1);
        if (!(limit >= 0.8 and limit <= 1.2)) return null;
        for (&next) |*v| v.* /= limit;
        p = next;
    }
    return p;
}

// A tile can tell us how far a measured channel has moved relative to
// green. Compare cell averages with the same optical centre, then
// regress colour difference on the predicted directional derivative.
// Discount local brightness and colour contrast before accepting a vote.
const RGB = @Vector(3, f32);
const side = 12;
const Cells = [side + 6][side + 6]RGB;

fn centred(cfa: [36]u8) ?[2]usize {
    for (0..6) |y| for (0..6) |x| {
        var sum: [3][2]usize = @splat(@splat(0));
        for (0..6) |j| for (0..6) |i| {
            const c = cfa[(y + j) % 6 * 6 + (x + i) % 6];
            sum[c][0] += i;
            sum[c][1] += j;
        };
        if (std.meta.eql(sum, [3][2]usize{ .{ 20, 20 }, .{ 50, 50 }, .{ 20, 20 } })) return .{ x, y };
    };
    return null;
}

const Direction = struct { agree: usize = 0, oppose: usize = 0 };

fn vote(a: *const Cells, comptime c: usize, dx: f32, dy: f32, distance: f32, direction: *Direction) ?f32 {
    var sum: RGB = @splat(0);
    var sq: RGB = @splat(0);
    var cross: RGB = @splat(0);
    for (3..3 + side) |y| for (3..3 + side) |x| {
        const gx = @as(RGB, @splat(8)) * (a[y][x + 1] - a[y][x - 1]) - (a[y][x + 2] - a[y][x - 2]);
        const gy = @as(RGB, @splat(8)) * (a[y + 1][x] - a[y - 1][x]) - (a[y + 2][x] - a[y - 2][x]);
        const v = a[y][x];
        const projected = ((gx[c] + gx[1]) * dx + (gy[c] + gy[1]) * dy) / 144;
        const z = RGB{ (v[c] + v[1]) * 0.5, projected, v[1] - v[c] };
        sum += z;
        sq += z * z;
        cross += z * RGB{ z[1], z[2], z[0] };
    };
    const n = side * side;
    sq -= sum * sum / @as(RGB, @splat(n));
    cross -= sum * RGB{ sum[1], sum[2], sum[0] } / @as(RGB, @splat(n));
    if (sq[0] <= 0) return null;
    const d = sq[1] - cross[0] * cross[0] / sq[0];
    const q = sq[2] - cross[2] * cross[2] / sq[0];
    const shared = cross[1] - cross[0] * cross[2] / sq[0];
    if (d <= 0 or q <= 0) return null;
    // A consistent displacement of at least half a pixel can reveal a
    // reversed correction even where the lens predicts a small shift.
    const slope = distance * 0.0025;
    if (d > n * slope * slope and shared * shared > 0.25 * d * q and @abs(shared) * distance > 0.5 * d) {
        if (shared > 0) direction.agree += 1 else direction.oppose += 1;
    }
    if (distance < 1.5 or d <= n * 0.005 * 0.005 or shared <= 0 or shared * shared < 0.64 * d * q) return null;
    return shared / d;
}

pub fn refine(frame: xtrans.Frame, lens: *xtrans.Lateral) void {
    const offset = centred(frame.cfa) orelse return;
    const w = frame.width;
    const h = frame.height;
    const span: f32 = @floatFromInt(frame.white - frame.black);
    const gains = RGB{ 8 * frame.neutral[0] * span, 20 * span, 8 * frame.neutral[2] * span };
    // At most 100 million pixels, one independent vote per 144px square.
    var votes: [2][100_000_000 / (144 * 144)]f32 = undefined;
    var directions: [2][9]Direction = @splat(@splat(.{}));
    var count = [2]usize{ 0, 0 };
    var y = offset[1];
    while (y + 144 <= h) : (y += 144) {
        var x = offset[0];
        while (x + 144 <= w) : (x += 144) {
            const dx = @as(f32, @floatFromInt(x + 72)) - @as(f32, @floatFromInt(w)) * 0.5;
            const dy = @as(f32, @floatFromInt(y + 72)) - @as(f32, @floatFromInt(h)) * 0.5;
            const rr = dx * dx + dy * dy;
            const t = @max(1, 32 * rr / @as(f32, @floatFromInt(w * w + h * h))) - 1;
            const i: usize = @intFromFloat(t);
            var shift: [2]f32 = undefined;
            for (lens, &shift) |row, *d| d.* = row[i] + (t - @as(f32, @floatFromInt(i))) * (row[i + 1] - row[i]);
            if (@max(@abs(shift[0]), @abs(shift[1])) * @sqrt(rr) < 0.125) continue;
            var cells: Cells = undefined;
            for (&cells, 0..) |*row, j| for (row, 0..) |*value, k| {
                var sum: [3]i32 = @splat(0);
                for (0..6) |b| {
                    const start = (y + 18 + j * 6 + b) * w + x + 18 + k * 6;
                    for (frame.raw[start..][0..6], 0..) |v, a| {
                        const channel = frame.cfa[(offset[1] + b) % 6 * 6 + (offset[0] + a) % 6];
                        sum[channel] += @as(i32, v) - frame.black;
                    }
                }
                value.* = @as(RGB, @floatFromInt(@as(@Vector(3, i32), sum))) / gains;
            };
            for (&cells) |*row| {
                var prev = row[0];
                for (1..row.len - 1) |k| {
                    const orig = row[k];
                    row[k] = (prev + @as(RGB, @splat(2)) * orig + row[k + 1]) * @as(RGB, @splat(0.25));
                    prev = orig;
                }
            }
            for (1..cells.len - 1) |k| {
                var prev = cells[0][k];
                for (1..cells.len - 1) |j| {
                    const orig = cells[j][k];
                    cells[j][k] = (prev + @as(RGB, @splat(2)) * orig + cells[j + 1][k]) * @as(RGB, @splat(0.25));
                    prev = orig;
                }
            }
            for (shift, 0..) |delta, c| {
                const distance = @abs(delta) * @sqrt(rr);
                if (distance < 0.125) continue;
                const direction = &directions[c][@intFromFloat(@round(t))];
                votes[c][count[c]] = (if (c == 0)
                    vote(&cells, 0, dx * delta, dy * delta, distance, direction)
                else
                    vote(&cells, 2, dx * delta, dy * delta, distance, direction)) orelse continue;
                count[c] += 1;
            }
        }
    }
    for (lens, count, &votes, directions) |*row, n, *estimates, signs| {
        // Only change direction at a radius with unanimous evidence.
        for (row, signs) |*v, sign| {
            if (sign.oppose >= 8 and sign.agree == 0) v.* = -v.*;
        }
        if (n < 32) continue;
        std.mem.sort(f32, estimates[0..n], {}, std.sort.asc(f32));
        const median = estimates[n / 2];
        const lower = estimates[n / 4];
        const upper = estimates[3 * n / 4];
        if (lower < 0.7 or upper > 1.3 or upper - lower > 0.15 or (lower <= 1 and upper >= 1)) continue;
        for (row) |*v| v.* *= median;
    }
}

test "RAF radial displacement follows the observed blue edges even with a reversed lens record" {
    const width = 1440;
    const raw = try std.testing.allocator.alloc(u16, width * width);
    defer std.testing.allocator.free(raw);
    const frame = xtrans.Frame{
        .width = width,
        .height = width,
        .raw = raw,
        .black = 0,
        .white = 16383,
        .neutral = @splat(1),
        .cfa = .{
            1, 1, 0, 1, 1, 2, 1, 1, 2, 1, 1, 0, 2, 0, 1, 0, 2, 1,
            1, 1, 2, 1, 1, 0, 1, 1, 0, 1, 1, 2, 0, 2, 1, 2, 0, 1,
        },
    };
    var lens: xtrans.Lateral = @splat(@splat(0.001));
    @memset(raw, 8192);
    refine(frame, &lens);
    try std.testing.expectEqual(0.001, lens[1][0]);
    for (raw, 0..) |*value, i| {
        const x: f32 = @as(f32, @floatFromInt(i % width)) - width / 2;
        const y: f32 = @as(f32, @floatFromInt(i / width)) - width / 2;
        const scale: f32 = switch (frame.cfa[i / width % 6 * 6 + i % 6]) {
            0 => 0.996,
            1 => 1,
            else => 1.004,
        };
        value.* = @intFromFloat(8192 + 3000 * (@sin(0.09 * x * scale) + @cos(0.1 * y * scale)));
    }
    refine(frame, &lens);
    try std.testing.expect(lens[0][0] > 0 and lens[1][0] < 0);
}
