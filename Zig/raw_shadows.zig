//! Colour of very noisy shadows. Keep the signed means of 16×16 sites
//! before black subtraction saturates. Only the colour filter uses these.
const std = @import("std");
const strips = @import("develop.zig").strips;
const pages = @import("pages.zig");
const Projection = @import("warp_probe.zig").Projection;
const Calibration = @import("raw_chroma.zig").Calibration;
const RGB = @Vector(3, f32);
pub const Cell = @Vector(4, f32);
const side = 16;
// The share of sites below black that a cell may have and stay as it is.
const loss = 0.05;

pub fn extent(n: usize) usize {
    return (n + side - 1) / side;
}

fn all(x: f32) RGB {
    return @splat(x);
}
fn float(x: usize) f32 {
    return @floatFromInt(x);
}
pub fn smooth(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

const rebuilt = @import("rebuilt_area.zig");
const Area = rebuilt.Area;

/// The sensor's samples as the file has them, which the caller owns. The first
/// frame can keep them for the second, whose file then stays packed.
pub fn unpack(found: ?*Grid, read: anytype, args: anytype) ![]u16 {
    const grid = found orelse return @call(.auto, read, args);
    if (grid.cleaning != null and grid.sensor.len > 0) {
        defer grid.sensor = &.{};
        return grid.sensor;
    }
    const samples = try @call(.auto, read, args);
    errdefer pages.discard(pages.heap, samples);
    if (grid.keep) grid.sensor = try pages.duplicate(u16, samples);
    return samples;
}

/// For `unpack`, with a reader that takes its buffer last.
pub fn filled(allocator: std.mem.Allocator, count: usize, read: anytype, args: anytype) ![]u16 {
    const samples = try pages.buffer(allocator, u16, count);
    errdefer pages.discard(allocator, samples);
    try @call(.auto, read, args ++ .{samples});
    return samples;
}

pub const Grid = struct {
    // The codes of the frame, for everyone who reads it after the decoder.
    scale: @import("sample.zig").Scale = .{},
    cells: []Cell = &.{},
    cols: usize = 0,
    rotated: bool = false,
    map: ?Projection = null,
    // The photo doesn't say which white it was shot under.
    guessed_white: bool = false,
    // Set for the second frame of a photo. It takes everything else that
    // a decoder finds out from the first.
    cleaning: ?*@import("clean.zig").Request = null,
    // The sensor as unpacked, for a second frame right after the first.
    keep: bool = false,
    sensor: []u16 = &.{},
    // Where this photo's blown samples pile up, if that is below white, and
    // the same as light in the frame.
    stop: ?u16 = null,
    most: u32 = 65535,
    // Where light was rebuilt, in the order of the frame. The grid owns it
    // until the frame takes it over.
    area: *const Area = &rebuilt.none,

    pub fn deinit(self: *Grid, allocator: std.mem.Allocator) void {
        allocator.free(self.cells);
        self.setArea(allocator, &rebuilt.none);
        pages.discard(pages.heap, self.sensor);
    }

    pub fn setArea(self: *Grid, allocator: std.mem.Allocator, area: *const Area) void {
        self.area.free(allocator);
        self.area = area;
    }

    pub fn capture(self: *Grid, allocator: std.mem.Allocator, raw: []const u16, stride: usize, w: usize, h: usize, black: u16, white: u16, rotate: bool) !void {
        // Even origins preserve RGGB. Repeat the last complete footprint
        // at a partial edge so its uncertainty stays the same.
        if (w < side or h < side or self.cleaning != null) return;
        const cols = extent(w);
        const rows = extent(h);
        self.cells = try allocator.alloc(Cell, cols * rows);
        self.cols = cols;
        self.rotated = rotate;
        const job = Read{ .grid = self.*, .raw = raw, .w = w, .h = h, .stride = stride, .black = black, .scale = 65535 / float(white - black) };
        strips(&job, rows, @min(48, rows), Read.rows);
        // Most photos lose nothing at black. Without a cell to correct,
        // spare them the lens map and the table.
        for (self.cells) |cell| if (cell[3] > loss) return;
        allocator.free(self.cells);
        self.cells = &.{};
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
const Samples = @Vector(side, u16);
const Row = @Vector(side, u32);

fn columns(row: Row, comptime phase: i32) u32 {
    comptime var lanes: [side / 2]i32 = undefined;
    inline for (&lanes, 0..) |*lane, i| lane.* = 2 * i + phase;
    return @reduce(.Add, @shuffle(u32, row, undefined, lanes));
}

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
            // One lane per column. Eight samples cannot overflow it.
            var even: Row = @splat(0);
            var odd: Row = @splat(0);
            var below: Samples = @splat(0);
            const black: Samples = @splat(s.black);
            for (0..side / 2) |j| {
                const pos = (y0 + 2 * j) * s.stride + x0;
                const a: Samples = s.raw[pos..][0..side].*;
                const b: Samples = s.raw[pos + s.stride ..][0..side].*;
                even +%= a;
                odd +%= b;
                below +%= @as(Samples, @intFromBool(a < black)) +% @intFromBool(b < black);
            }
            const sum = @Vector(4, u32){ columns(even, 0), columns(even, 1), columns(odd, 0), columns(odd, 1) };
            const mean = (@as(Cell, @floatFromInt(sum)) / @as(Cell, @splat(64)) - @as(Cell, @splat(float(s.black)))) * @as(Cell, @splat(s.scale));
            s.grid.cells[y * s.grid.cols + x] = .{ mean[0], (mean[1] + mean[2]) * 0.5, mean[3], float(@reduce(.Add, below)) / 256 };
        };
    }
};
const Project = struct {
    grid: Grid,
    dest: []Cell,
    cols: usize,
    fn rows(s: *const Project, first: usize, end: usize) void {
        for (first..end) |y| for (s.dest[y * s.cols ..][0..s.cols], 0..) |*cell, x| {
            cell.* = s.grid.sample(x, y);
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
            const amount = s.strength * smooth((centre[3] - loss) / 0.2) * smooth((2 - snr) / 1.25);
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
    if (cal.read_strength == 0) return;
    const cols = extent(w);
    const rows = extent(h);
    var projected = grid;
    if (grid.rotated or grid.map != null) {
        projected = .{ .cells = try allocator.alloc(Cell, cols * rows), .cols = cols };
        const job = Project{ .grid = grid, .dest = projected.cells, .cols = cols };
        strips(&job, rows, @min(48, rows), Project.rows);
    }
    defer if (projected.cells.ptr != grid.cells.ptr) allocator.free(projected.cells);
    const result = try allocator.alloc(Cell, header + cols * rows);
    var table: Calibration.Table = undefined;
    if (cal.high) {
        @memcpy(std.mem.sliceAsBytes(result[0..header]), cal.table(&table));
    } else {
        @memset(result[0..header], @splat(0));
    }
    const pool = Pool{ .grid = projected, .dest = result[header..], .cols = cols, .cal = cal, .strength = cal.read_strength };
    strips(&pool, rows, @min(48, rows), Pool.rows);
    cal.shadows = result;
}

test "a shadow cell averages every site of its colour, at white and at a partial edge" {
    const w = 39;
    const h = 21;
    const stride = 41;
    const black = 512;
    var raw: [stride * h]u16 = undefined;
    for (&raw, 0..) |*v, i| v.* = if (i % 3 == 0) 65535 else @intCast(i * 7919 % 1500);
    var grid = Grid{};
    try grid.capture(std.testing.allocator, &raw, stride, w, h, black, 65535, false);
    defer grid.deinit(std.testing.allocator);
    try std.testing.expectEqual(3 * 2, grid.cells.len);
    for (grid.cells, 0..) |cell, i| {
        // The last cells start at the last even site with 16 left.
        const x = ([_]usize{ 0, 16, 22 })[i % 3];
        const y = ([_]usize{ 0, 4 })[i / 3];
        var sums: [3]f64 = @splat(0);
        var below: f64 = 0;
        for (y..y + side) |row| for (x..x + side) |col| {
            const v = raw[row * stride + col];
            sums[row % 2 + col % 2] += @floatFromInt(v);
            if (v < black) below += 1;
        };
        const got: [4]f32 = cell;
        for (sums, [_]f64{ 64, 128, 64 }, got[0..3]) |sum, sites, v|
            try std.testing.expectApproxEqAbs((sum / sites - black) * 65535 / (65535 - black), v, 0.02);
        try std.testing.expectEqual(below / 256, got[3]);
    }
}

test "cells are kept only if one of them lost enough at black to be corrected" {
    var raw: [32 * 16]u16 = @splat(600);
    for (0..12) |i| raw[i * 33] = 0;
    for ([_]usize{ 0, 2 }) |cells| {
        var grid = Grid{};
        try grid.capture(std.testing.allocator, &raw, 32, 32, 16, 512, 16383, false);
        defer grid.deinit(std.testing.allocator);
        try std.testing.expectEqual(cells, grid.cells.len);
        raw[1] = 511;
    }
}
