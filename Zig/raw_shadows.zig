//! Colour of very noisy shadows. Keep the signed means of 16×16 sites
//! before black subtraction saturates. Only the colour filter uses these.
const std = @import("std");
const strips = @import("develop.zig").strips;
const Projection = @import("warp_probe.zig").Projection;
const Calibration = @import("raw_chroma.zig").Calibration;
const RGB = @Vector(3, f32);
pub const Cell = @Vector(4, f32);
const side = 16;

pub fn extent(n: usize) usize {
    return (n + side - 1) / side;
}

fn all(x: f32) RGB {
    return @splat(x);
}
fn float(x: usize) f32 {
    return @floatFromInt(x);
}
fn smooth(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

pub const Grid = struct {
    cells: []Cell = &.{},
    cols: usize = 0,
    rotated: bool = false,
    map: ?Projection = null,

    pub fn capture(self: *Grid, allocator: std.mem.Allocator, raw: []const u16, stride: usize, w: usize, h: usize, black: u16, white: u16, rotate: bool) !void {
        // Even origins preserve RGGB. Repeat the last complete footprint
        // at a partial edge so its uncertainty stays the same.
        if (w < side or h < side) return;
        const cols = extent(w);
        const rows = extent(h);
        self.* = .{ .cells = try allocator.alloc(Cell, cols * rows), .cols = cols, .rotated = rotate };
        const job = Read{ .grid = self.*, .raw = raw, .w = w, .h = h, .stride = stride, .black = black, .scale = 65535 / float(white - black) };
        strips(&job, rows, @min(48, rows), Read.rows);
    }

    // Resample the signed means through the same lens map as the pixels.
    // Green has twice the sites and locates the below-black count.
    fn sample(self: Grid, x: usize, y: usize) Cell {
        const u = float(x * side) + (side - 1) * 0.5;
        const v = float(y * side) + (side - 1) * 0.5;
        const m = self.map orelse return if (self.rotated) self.cells[x * self.cols + self.cols - 1 - y] else self.cells[y * self.cols + x];
        const xx = u + float(m.left);
        const yy = v + float(m.top);
        const dx = xx - @as(f32, @floatCast(m.cx));
        const dy = yy - @as(f32, @floatCast(m.cy));
        const r = (dx * dx + dy * dy) / @as(f32, @floatCast(m.radius * m.radius));
        var out: Cell = undefined;
        inline for (m.planes, 0..) |p, c| {
            const a: [4]f32 = @as(@Vector(4, f32), @floatCast(@as(@Vector(4, f64), p)));
            const shift = (a[0] - 1) + r * (a[1] + r * (a[2] + r * a[3]));
            const sx = xx + dx * shift + float(m.first % m.stride);
            const sy = yy + dy * shift + float(m.first / m.stride);
            const q = if (m.rotated) self.at(float(m.height - 1) - sy, sx) else self.at(sx, sy);
            out[c] = q[c];
            if (c == 1) out[3] = q[3];
        }
        return out;
    }

    pub fn at(self: Grid, x: f32, y: f32) Cell {
        const rows = self.cells.len / self.cols;
        const u = std.math.clamp((x + 0.5) / side - 0.5, 0, float(self.cols - 1));
        const v = std.math.clamp((y + 0.5) / side - 0.5, 0, float(rows - 1));
        const i: usize = @intFromFloat(u);
        const j: usize = @intFromFloat(v);
        const a = self.cells[j * self.cols ..];
        const b = self.cells[@min(rows - 1, j + 1) * self.cols ..];
        const k = @min(i + 1, self.cols - 1);
        const dx: Cell = @splat(u - float(i));
        const dy: Cell = @splat(v - float(j));
        const p = a[i] + dx * (a[k] - a[i]);
        return p + dy * ((b[i] + dx * (b[k] - b[i])) - p);
    }
};
const Read = struct {
    grid: Grid,
    raw: []const u16,
    w: usize,
    h: usize,
    stride: usize,
    black: u16,
    scale: f32,
    fn rows(s: *const Read, first: usize, end: usize) void {
        for (first..end) |y| for (0..s.grid.cols) |x| {
            const x0 = @min(x * side, (s.w - side) & ~@as(usize, 1));
            const y0 = @min(y * side, (s.h - side) & ~@as(usize, 1));
            var sum: @Vector(4, u32) = @splat(0);
            var below: @Vector(4, u32) = @splat(0);
            for (0..side / 2) |j| {
                const pos = (y0 + 2 * j) * s.stride + x0;
                const a = s.raw[pos..][0..side];
                const b = s.raw[pos + s.stride ..][0..side];
                inline for (0..side / 2) |i| {
                    const p = @Vector(4, u16){ a[2 * i], a[2 * i + 1], b[2 * i], b[2 * i + 1] };
                    sum += p;
                    below += @intFromBool(p < @as(@Vector(4, u16), @splat(s.black)));
                }
            }
            const mean = (@as(Cell, @floatFromInt(sum)) / @as(Cell, @splat(64)) - @as(Cell, @splat(float(s.black)))) * @as(Cell, @splat(s.scale));
            s.grid.cells[y * s.grid.cols + x] = .{ mean[0], (mean[1] + mean[2]) * 0.5, mean[3], float(@reduce(.Add, below)) / 256 };
        };
    }
};
const Pool = struct {
    grid: Grid,
    dest: []Cell,
    cols: usize,
    cal: *const Calibration,
    strength: f32,
    fn rows(s: *const Pool, first: usize, end: usize) void {
        const cal = s.cal;
        const height = s.grid.cells.len / s.grid.cols;
        for (first..end) |y| for (0..s.cols) |x| {
            const i = y * s.cols + x;
            const centre = s.grid.cells[i];
            const m = RGB{ centre[0], centre[1], centre[2] };
            const noise = cal.read + cal.shot * @max(all(0), m) + all(1);
            const snr = @sqrt(@reduce(.Max, m * m / noise));
            // Require actual losses as well as modelled uncertainty. Stop
            // once any channel clears two standard deviations.
            const amount = s.strength * smooth((centre[3] - 0.05) / 0.2) * smooth((2 - snr) / 1.25);
            s.dest[i] = @splat(0);
            if (amount == 0) continue;
            // Independent sites per colour. Weight similar neighbours
            // most strongly, allowing for noise in both cell means.
            const precision = RGB{ 64, 128, 64 } / noise;
            var total: f32 = 0;
            var colour: RGB = @splat(0);
            for (y -| 2..@min(y + 3, height)) |j| for (x -| 2..@min(x + 3, s.cols)) |k| {
                const p = s.grid.cells[j * s.cols + k];
                const v = RGB{ p[0], p[1], p[2] };
                const d = v - m;
                const distance = @reduce(.Add, d * d * precision) / 24;
                const weight = 1 / (1 + distance * distance);
                colour += v * all(weight);
                total += weight;
            };
            colour /= all(total);
            // Test whether a neutral surface could explain all three readings.
            const grey = @reduce(.Add, precision * colour * cal.neutral) / @reduce(.Add, precision * cal.neutral * cal.neutral);
            const residual = colour - cal.neutral * all(grey);
            const error2 = @reduce(.Add, precision * residual * residual);
            // The two colour residuals share a light estimate. Count
            // neighbours conservatively because row noise is correlated.
            // Shrink uncertain colour towards grey. A four-sigma excess
            // carries as much weight as the neutral estimate.
            const excess = @max(0, error2 * @sqrt(total) - 3);
            const real = excess / (excess + 16);
            colour = @max(all(0), colour);
            const light = @reduce(.Add, colour * cal.weights);
            const peak = @reduce(.Max, colour * cal.gain);
            const ratio = if (light > 0.2 * peak) cal.neutral + (colour / all(light) - cal.neutral) * all(real) else cal.neutral;
            s.dest[i] = .{ ratio[0] * amount, ratio[1] * amount, ratio[2] * amount, amount };
        };
    }
};

// The camera filter already has a read-only table in both Metal passes.
// Put the shadow cells immediately after its three inverse clipping curves.
pub const header = @sizeOf(Calibration.Table) / @sizeOf(Cell);

pub fn finish(allocator: std.mem.Allocator, grid: Grid, cal: *Calibration, w: usize, h: usize) !void {
    if (grid.cells.len == 0) return;
    // Only read noise lifts black. Fade in between half and one
    // 8-bit linear code of read noise, independent of the ISO tag.
    const strength = smooth(2 * @sqrt(@reduce(.Max, cal.read)) / 257 - 1);
    if (strength == 0) return;
    const cols = extent(w);
    const rows = extent(h);
    var projected = grid;
    if (grid.rotated or grid.map != null) {
        projected = .{ .cells = try allocator.alloc(Cell, cols * rows), .cols = cols };
        for (projected.cells, 0..) |*cell, i| cell.* = grid.sample(i % cols, i / cols);
    }
    defer if (projected.cells.ptr != grid.cells.ptr) allocator.free(projected.cells);
    const result = try allocator.alloc(Cell, header + cols * rows);
    var table: Calibration.Table = undefined;
    if (cal.high) {
        @memcpy(std.mem.sliceAsBytes(result[0..header]), cal.table(&table));
    } else {
        @memset(result[0..header], @splat(0));
    }
    const pool = Pool{ .grid = projected, .dest = result[header..], .cols = cols, .cal = cal, .strength = strength };
    strips(&pool, rows, @min(48, rows), Pool.rows);
    cal.shadows = result;
}
