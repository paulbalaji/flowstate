//! Three-level 5/3 C-RAW. Version 1 carries per-band quantisers,
//! version 2 a step map shared by all four components.
const std = @import("std");
const crx = @import("r6_crx.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Bands = [10]Bytes;

fn word(data: Bytes) u32 {
    return std.mem.readInt(u32, data[0..4], .big);
}

fn payload(rest: *Bytes, size: usize, pad: usize) !Bytes {
    if (size > rest.len or size % 8 != 0 or pad > 7 or pad >= size) return error.InvalidBand;
    for (rest.*[size - pad .. size]) |byte| if (byte != 0) return error.BadPadding;
    const bytes = rest.*[0 .. size - pad];
    rest.* = rest.*[size..];
    return bytes;
}

pub fn parse(data: Bytes) !Tile {
    const header = 872;
    if (data.len < header or word(data) != 0xff110010 or word(data[4..]) != data.len - header or
        word(data[8..]) != 0x4000 or word(data[16..]) & 0xffff != 0 or word(data[868..]) != 0) return error.InvalidTile;
    var rest = data[header..];
    const pad = word(data[16..]) >> 16;
    var tile = Tile{ .grid = undefined, .components = undefined };
    tile.grid = try payload(&rest, @as(usize, word(data[12..])) + pad, pad);
    for (&tile.components, 0..) |*bands, phase| {
        const c = data[20 + 212 * phase ..];
        if (word(c) != 0xff120008 or word(c[8..]) != (phase << 28 | 0x08000000)) return error.InvalidComponent;
        const start = rest.len;
        for (bands, 0..) |*band, i| {
            const b = c[12 + 20 * i ..];
            // The four coarsest bands use unit steps. Finer bands use
            // 1/2, 1 or 2 times the local step according to direction.
            const scale = [_]u32{ 0, 0, 0, 0, 4, 4, 8, 8, 8, 16 };
            if (word(b) != 0xff130010 or word(b[8..]) >> 28 != i or word(b[16..]) & 0xffff != 0) return error.InvalidBand;
            if (word(b[8..]) & 0x0fffffff != scale[i] or word(b[12..]) != @intFromBool(i < 4)) return error.InvalidQuantiser;
            band.* = try payload(&rest, word(b[4..]), word(b[16..]) >> 16);
        }
        if (start - rest.len != word(c[4..])) return error.InvalidComponent;
    }
    if (rest.len != 0) return error.InvalidTile;
    return tile;
}

const Steps = [4][10]u8;
const Strip = struct {
    components: [4]Bands,
    steps: Steps,

    fn read(head: Bytes, rest: *Bytes, index: u32) !Strip {
        const initial = rest.len;
        if (word(head) != 0xff010008 or word(head[8..]) != index << 16) return error.InvalidTile;
        var strip: Strip = undefined;
        for (&strip.components, 0..) |*bands, phase| {
            const c = head[12 + 132 * phase ..];
            if (word(c) != 0xff020008 or word(c[8..]) != (phase << 28 | 0x08000000)) return error.InvalidComponent;
            const start = rest.len;
            for (bands, 0..) |*band, i| {
                const b = c[12 + 12 * i ..];
                const flags = word(b[8..]);
                if (word(b) != 0xff030008 or flags >> 28 != i) return error.InvalidBand;
                const q: u8 = @intCast((flags >> 19) & 63);
                if (flags & 0x0e07fff8 != 0 or (i < 4 and q != 4)) return error.InvalidQuantiser;
                strip.steps[phase][i] = q;
                band.* = try payload(rest, word(b[4..]), flags & 7);
            }
            if (start - rest.len != word(c[4..])) return error.InvalidComponent;
        }
        if (initial - rest.len != word(head[4..])) return error.InvalidTile;
        return strip;
    }
};

pub fn fixed(data: Bytes, tiles: usize) !Tile {
    const header: usize = if (tiles == 1) 544 else 1080;
    if (data.len < header or (tiles == 1 and word(data[540..]) != 0)) return error.InvalidTile;
    var rest = data[header..];
    const first = try Strip.read(data[0..540], &rest, 0);
    const second = if (tiles == 2) try Strip.read(data[540..1080], &rest, 1) else null;
    if (rest.len != 0) return error.InvalidTile;
    return .{ .grid = &.{}, .components = first.components, .steps = first.steps, .second = second };
}

fn readBand(i: usize, bytes: Bytes, out: []i32, w: usize, q: u8) !void {
    if (i == 0) return crx.plane(2 * w, 2 * (out.len / w), bytes, out, 0, 0);
    try detail(bytes, out, w);
    if (q == 4) return;
    const multiplier = @max(1, factor(q));
    for (out) |*sample| {
        sample.* *= multiplier;
        if (@abs(sample.*) > 65535) return error.BadSample;
    }
}

pub const Tile = struct {
    grid: Bytes,
    components: [4]Bands,
    steps: Steps = @splat(@splat(4)),
    second: ?Strip = null,

    pub fn decodeGrid(self: *const Tile, allocator: Allocator, out: []u16, width: usize, height: usize) !void {
        if (width < 8 or height < 8 or width > 6144 or height > 6144) return error.InvalidDimensions;
        if (self.second != null and width % 4 != 0) return error.InvalidDimensions;
        const cols = (width + 7) / 8;
        const rows = (height + 1) / 2;
        if (out.len != width * height * 4) return error.InvalidDimensions;
        const grid = try allocator.alloc(i32, if (self.grid.len == 0) 0 else cols * rows);
        defer allocator.free(grid);
        if (grid.len != 0) try quantisation(self.grid, grid, cols);
        const side: Side = if (self.second == null) .whole else .left;
        const span = if (side == .whole) width else width / 2;
        const first = Plan.init(span, height, side);
        const work = try allocator.alloc(i32, first.length);
        defer allocator.free(work);
        const scratch = try allocator.alloc(i32, first.length);
        defer allocator.free(scratch);
        try first.rebuild(allocator, work, scratch, self.components, self.steps, grid, out, width, 0);
        if (self.second) |second| {
            const last = Plan.init(span, height, .right);
            try last.rebuild(allocator, work, scratch, second.components, second.steps, &.{}, out, width, span);
        }
    }
};

const Side = enum { whole, left, right };
const Band = struct { start: usize, width: usize, height: usize };
const Plan = struct {
    side: Side,
    width: usize,
    height: usize,
    bands: [10]Band = undefined,
    length: usize = 0,

    // At a horizontal seam the left tile carries extra low and high
    // coefficients. The right tile starts with the preceding high. Keep
    // the two lifting origins separate even when the half width is odd.
    fn init(width: usize, height: usize, side: Side) Plan {
        var plan = Plan{ .width = width, .height = height, .side = side };
        for (&plan.bands, 0..) |*band, i| {
            const scale = ([_]usize{ 8, 4, 2 })[(i -| 1) / 3];
            const low = (i == 0 or i % 3 == 2);
            const n = (width + scale - 1) / scale;
            const high = (width + scale / 2 - 1) / scale;
            const w = switch (side) {
                .whole => if (low) n else high,
                .left => n + 1 + @as(usize, @intFromBool(low and scale != 8 and n % 2 != 0)),
                .right => if (low) n else high + 1,
            };
            const h = if (i == 0 or i % 3 == 1) (height + scale - 1) / scale else (height + scale / 2 - 1) / scale;
            band.* = .{ .start = plan.length, .width = w, .height = h };
            plan.length += w * h;
        }
        return plan;
    }

    const Jobs = struct {
        plan: *const Plan,
        work: []i32,
        bands: Bands,
        steps: [10]u8,
        grid: []const i32,

        fn unpack(job: *const Jobs, _: []void, first: usize, end: usize) !void {
            for (first..end) |i| {
                const b = job.plan.bands[i];
                const samples = job.work[b.start..][0 .. b.width * b.height];
                try readBand(i, job.bands[i], samples, b.width, job.steps[i]);
                if (i >= 4 and job.grid.len != 0) try dequantise(samples, b.width, job.grid, if (i < 7) 2 else 1, i % 3 == 0, (job.plan.width + 7) / 8);
            }
        }
    };

    fn rebuild(self: *const Plan, allocator: Allocator, work: []i32, scratch: []i32, components: [4]Bands, steps: Steps, grid: []const i32, out: []u16, stride: usize, x0: usize) !void {
        if (work.len < self.length or scratch.len < self.length) return error.InvalidDimensions;
        for (components, 0..) |bands, phase| {
            const jobs = Jobs{ .plan = self, .work = work, .bands = bands, .steps = steps[phase], .grid = grid };
            try @import("raw_blocks.zig").run(void, allocator, 0, 10, &jobs, Jobs.unpack);
            for ([_]usize{ 1, 4, 7 }) |i| {
                const hl = self.bands[i];
                const lh = self.bands[i + 1];
                const hh = self.bands[i + 2];
                const w = if (i == 7) self.width else self.bands[i + 4].width;
                const h = hl.height + lh.height;
                if (w * h > self.length or (i != 7 and w * h > self.bands[i + 3].start)) return error.InvalidDimensions;
                for (0..h) |y| {
                    const lo = if (y < hl.height) y * lh.width else lh.start + (y - hl.height) * lh.width;
                    const hi = if (y < hl.height) hl.start + y * hl.width else hh.start + (y - hl.height) * hh.width;
                    const row = scratch[y * w ..][0..w];
                    if (self.side == .whole) lift(work[lo..], work[hi..], row, w, 1) else liftTile(work[lo..][0..lh.width], work[hi..][0..hl.width], row, self.side == .right);
                }
                lift(scratch, scratch[hl.height * w ..], work, h, w);
            }
            for (0..self.height) |y| {
                const start = (2 * y + phase / 2) * (stride * 2) + phase % 2 + 2 * x0;
                for (work[y * self.width ..][0..self.width], 0..) |v, x| out[start + 2 * x] = @intCast(std.math.clamp(v + 8192, 0, 16383));
            }
        }
    }
};

fn liftTile(low: []const i32, high: []const i32, out: []i32, right: bool) void {
    const offset: usize = @intFromBool(right);
    var prev: i32 = 0;
    for (0..@min(low.len, out.len / 2 + 1)) |i| {
        const a = high[(i + offset) -| 1];
        const b = high[@min(i + offset, high.len - 1)];
        const even = low[i] - ((a + b + 2) >> 2);
        if (2 * i < out.len) out[2 * i] = even;
        if (i != 0) out[2 * i - 1] = a + ((prev + even) >> 1);
        prev = even;
    }
    if (right and out.len % 2 == 0) out[out.len - 1] = prev + high[high.len - 1];
}

// One quantiser per 8 columns and 2 rows of a component. Median
// prediction as in the base band, with a shorter escape and no runs.
fn quantisation(data: Bytes, grid: []i32, cols: usize) !void {
    const rows = grid.len / cols;
    var state = crx.Coding{ .stream = .{ .bytes = data } };
    for (0..rows) |y| {
        const row = grid[y * cols ..][0..cols];
        const prev = grid[(y -| 1) * cols ..][0..cols];
        for (row, 0..) |*q, x| {
            const left = if (x != 0) row[x - 1] else if (y != 0) prev[0] else 4;
            const prediction = if (y == 0 or x == 0) left else std.math.clamp(left + prev[x] - prev[x - 1], @min(left, prev[x]), @max(left, prev[x]));
            const code = try state.stream.rice(state.k, 23, 8);
            q.* = prediction + crx.signed(code);
            if (q.* < 0 or q.* > 63) return error.InvalidQuantiser;
            state.adapt(if (y != 0 and x + 1 < cols) code / 2 + @abs(prev[x + 1] - prev[x]) else code);
            state.k = @min(state.k, 7);
        }
    }
    try state.stream.finish();
}

// Detail bands store signed coefficients directly. In an all-zero
// neighbourhood a run is followed by a guaranteed non-zero symbol.
fn detail(data: Bytes, band: []i32, w: usize) !void {
    var state = crx.Coding{ .stream = .{ .bytes = data } };
    var next: [3074]u4 = @splat(0);
    for (0..band.len / w) |y| {
        const row = band[y * w ..][0..w];
        const prev = band[(y -| 1) * w ..][0..w];
        var x: usize = 0;
        while (x < w) {
            const run = x + 1 < w and (x == 0 or row[x - 1] == 0) and (y == 0 or (prev[x] == 0 and prev[x + 1] == 0));
            if (run) {
                const n = try state.run(w - x);
                @memset(row[x..][0..n], 0);
                @memset(next[x..][0..n], 0);
                x += n;
                if (x == w) break;
            }
            const code = try state.stream.rice(state.k, 41, 21);
            row[x] = crx.signed(code + @as(u32, @intFromBool(run)));
            if (@abs(row[x]) > 32767) return error.BadSample;
            state.adapt(code);
            if (y != 0 and x + 1 < w and next[x + 1] > state.k +| 1) state.k += 1;
            next[x] = state.k;
            x += 1;
        }
    }
    try state.stream.finish();
}

fn factor(index: usize) i32 {
    // CRX uses the six inverse-quantiser factors from HEVC (ITU-T H.265).
    // The CRX QP mapping was identified in LibRaw crx.cpp
    // (crxMakeQStep). A six-index rise doubles the step, with 6 fractional
    // bits. Each cell covers 8 x 2 component samples before subsampling.
    const units = [_]i32{ 40, 45, 51, 57, 64, 72 };
    return (units[index % 6] << @intCast(index / 6)) >> 6;
}

fn dequantise(band: []i32, w: usize, grid: []const i32, step: usize, diagonal: bool, pitch: usize) !void {
    const span = 4 / step;
    for (0..band.len / w) |y| {
        const row = band[y * w ..][0..w];
        const start = y * step * pitch;
        for (grid[start..][0 .. (w + span - 1) / span], 0..) |top, x| {
            const index: usize = @intCast(if (step == 1) top else @divFloor(top + grid[@min(start + pitch, grid.len - pitch) + x], 2));
            const horizontal = factor(index);
            const divisor: i32 = @intCast(step);
            const multiplier = @max(1, @divFloor(if (diagonal) horizontal * 2 else horizontal, divisor));
            for (row[x * span .. @min(w, (x + 1) * span)]) |*v| {
                v.* *= multiplier;
                if (@abs(v.*) > 65535) return error.BadSample;
            }
        }
    }
}

// Horizontal lifting advances one site at a time. For vertical lifting
// process a whole row together, keeping both neighbours contiguous.
pub inline fn lift(low: []const i32, high: []const i32, out: []i32, n: usize, span: usize) void {
    for (0..(n + 1) / 2) |i| {
        const a = high[(i -| 1) * span ..][0..span];
        const b = high[@min(i, n / 2 - 1) * span ..][0..span];
        const dst = out[2 * i * span ..][0..span];
        for (dst, low[i * span ..][0..span], a, b) |*v, base, x, y| v.* = base - ((x + y + 2) >> 2);
    }
    for (0..n / 2) |i| {
        const a = out[2 * i * span ..][0..span];
        const b = if (2 * i + 2 < n) out[(2 * i + 2) * span ..][0..span] else a;
        const dst = out[(2 * i + 1) * span ..][0..span];
        for (dst, high[i * span ..][0..span], a, b) |*v, base, x, y| v.* = base + ((x + y) >> 1);
    }
}

test "C-RAW detail run, signed steps and symmetric wavelet boundaries" {
    // One zero, -1 after the run, +1 and an ordinary zero.
    var band: [4]i32 = undefined;
    try detail("\xa6", &band, 4);
    try std.testing.expectEqual([4]i32{ 0, -1, 1, 0 }, band);
    try std.testing.expectError(error.BadPadding, detail("\xa7", &band, 4));
    try std.testing.expectError(error.Truncated, detail("", &band, 4));
    try dequantise(&band, 4, &.{36}, 1, false, 1);
    try std.testing.expectEqual([4]i32{ 0, -40, 40, 0 }, band);

    const low = [_]i32{ 12, 6, -5 };
    const high = [_]i32{ 3, -2 };
    var out: [5]i32 = undefined;
    lift(&low, &high, &out, 5, 1);
    try std.testing.expectEqual([5]i32{ 10, 11, 6, -1, -4 }, out);
    lift(&low, &high, &out, 4, 1);
    try std.testing.expectEqualSlices(i32, &.{ 10, 11, 6, 4 }, out[0..4]);
}

test "C-RAW rejects a truncated tile or a band consuming its padding" {
    try std.testing.expectError(error.InvalidTile, parse(&@as([871]u8, @splat(0))));
    var rest: Bytes = &@as([8]u8, @splat(0));
    try std.testing.expectError(error.InvalidBand, payload(&rest, 16, 0));
    try std.testing.expectError(error.InvalidBand, payload(&rest, 8, 8));
    rest = "\x00\x00\x00\x00\x00\x00\x00\x01";
    try std.testing.expectError(error.BadPadding, payload(&rest, 8, 1));
}

test "C-RAW tile reconstructs the four independent Bayer phases across three levels" {
    // One quantiser column and four rows with no change from the seed.
    // One LL code per phase (+1, -1, 0, +2), then zero detail at each size.
    var tile = Tile{ .grid = "\xf0", .components = undefined };
    for (&tile.components, [_]Bytes{ "\x20", "\x40", "\x80", "\x08" }) |*component, ll| {
        component.* = .{ ll, "\x80", "\x80", "\x80", "\xf0", "\xf0", "\xf0", "\xff\xf8", "\xff\xf8", "\xff\xf8" };
    }
    var raw: [16 * 16]u16 = undefined;
    try tile.decodeGrid(std.testing.allocator, &raw, 8, 8);
    for (raw, 0..) |code, i| {
        const expected = [_][2]u16{ .{ 8193, 8191 }, .{ 8192, 8194 } };
        try std.testing.expectEqual(expected[i / 16 % 2][i % 2], code);
    }
    for (tile.components, 0..) |bands, phase| {
        for (bands, 0..) |stream, i| {
            var damaged = tile;
            var extended: [3]u8 = @splat(0);
            @memcpy(extended[0..stream.len], stream);
            damaged.components[phase][i] = extended[0 .. stream.len + 1];
            try std.testing.expectError(error.BadPadding, damaged.decodeGrid(std.testing.allocator, &raw, 8, 8));
        }
    }
}

test "C-RAW vertical lifting keeps adjacent columns independent through odd and even edges" {
    const low = [_]i32{ 12, -12, 6, -6, -5, 5 };
    const high = [_]i32{ 3, -3, -2, 2 };
    for ([_]usize{ 4, 5 }) |n| {
        var out: [10]i32 = undefined;
        lift(&low, &high, &out, n, 2);
        for (0..2) |x| {
            var column: [5]i32 = undefined;
            lift(&.{ low[x], low[2 + x], low[4 + x] }, &.{ high[x], high[2 + x] }, &column, n, 1);
            for (0..n) |y| try std.testing.expectEqual(column[y], out[2 * y + x]);
        }
    }
}

test "C-RAW right tile includes the preceding high sample after rounding the parent width" {
    for (8..25) |width| {
        const plan = Plan.init(width, 16, .right);
        var parent = width;
        for ([_]usize{ 7, 4, 1 }) |i| {
            try std.testing.expectEqual(parent / 2 + 1, plan.bands[i].width);
            try std.testing.expectEqual(parent / 2 + 1, plan.bands[i + 2].width);
            parent = (parent + 1) / 2;
            try std.testing.expectEqual(parent, plan.bands[i + 1].width);
        }
    }
}

test "C-RAW seam uses overlapping coefficients at odd and even reconstruction widths" {
    const low = [_]i32{ 12, 6, -5, 2, 9 };
    const high = [_]i32{ 3, -2, 1, 3 };
    for ([_]usize{ 8, 9 }) |n| {
        var whole: [9]i32 = undefined;
        var split: [9]i32 = undefined;
        lift(&low, &high, &whole, n, 1);
        liftTile(low[0..3], high[0..3], split[0..4], false);
        liftTile(low[2 .. (n + 1) / 2], high[1..], split[4..n], true);
        try std.testing.expectEqualSlices(i32, whole[0..n], split[0..n]);
    }
}
