//! Decoder for the 14-bit X-Trans IS stream. Format facts:
//! LightCraft 5923be31d659, docs/raf-compression.md and rafc.rs (MIT).
//! Derive the transmission order from the file's CFA, including the slots
//! that advance the predictor but consume no bits.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const invalid = error.InvalidStripe;
const width = 768;
const columns = width * 2 / 3;
const white = 16383;

const Bits = @import("r6_crx.zig").Stream;

const Stats = struct {
    count: u32 = 1,
    total: u32,

    fn seed(q: i32) Stats {
        return .{ .total = @max(2, (range(q) + 32) / 64) };
    }

    inline fn next(s: *Stats, b: *Bits, q: i32) !i32 {
        const levels = range(q);
        const n: u5 = @intCast(32 - @clz(levels - 1));
        const escape = 55 - @as(u32, n);
        // A normal suffix is no wider than n. Even the escape fits
        // in 56 bits, so a single unaligned window covers the code.
        const window = b.peek();
        const prefix = @clz(window);
        if (prefix > escape) return invalid;
        // Find the least k such that count * 2^k covers the total.
        const shift: u5 = @intCast(@clz(s.count) -| @clz(s.total));
        const k = shift + @as(u5, @intFromBool(s.count << shift < s.total));
        const width_bits = if (prefix == escape) n else k;
        const used: u6 = @intCast(prefix + 1 + width_bits);
        b.bit += used;
        if (b.bit > b.bytes.len * 8) return invalid;
        const suffix = @as(u32, @truncate(window >> -%used)) & ((@as(u32, 1) << width_bits) - 1);
        const code = if (prefix == escape) suffix + 1 else (@as(u32, prefix) << k) + suffix;
        if (code > levels) return invalid;
        const magnitude: i32 = @intCast((code + 1) / 2);
        s.total += @intCast(magnitude);
        if (s.count == 64) {
            s.total /= 2;
            s.count /= 2;
        }
        s.count += 1;
        return if (code & 1 == 0) magnitude else -magnitude;
    }
};

fn range(q: i32) u32 {
    return 2 + (white - 1) / @as(u32, @intCast(2 * q + 1));
}

fn band(d: i32, q: i32, fine: bool) i32 {
    const a: i32 = @intCast(@abs(d));
    if (a <= q) return 0;
    const sign: i32 = if (d < 0) -1 else 1;
    if (fine or a < 18 + 3 * q) return sign;
    if (a < 67 + 5 * q) return sign * 2;
    if (a < 276 + 7 * q) return sign * 3;
    return sign * 4;
}

const Context = struct {
    q: i32 = -1,
    main: [6][41]Stats = undefined,
    fine: [3][6][5]Stats = undefined,

    fn reset(c: *Context, q: i32) void {
        if (c.q == -1) for (&c.fine, 0..) |*bank, i| {
            bank.* = @splat(@splat(Stats.seed(@intCast(i))));
        };
        if (q != c.q) c.main = @splat(@splat(Stats.seed(q)));
        c.q = q;
    }

    inline fn decode(c: *Context, comptime lossy: bool, b: *Bits, phase: usize, p: i32, a: i32, d: i32) !i32 {
        const q = if (!lossy) 0 else @min(c.q, @as(i32, switch (@abs(a) + @abs(d)) {
            0...5 => 0,
            6 => 1,
            7 => 2,
            else => c.q,
        }));
        const fine = lossy and q < c.q;
        const scale: i32 = if (fine) 3 else 9;
        const index = scale * band(a, q, fine) + band(d, q, fine);
        const bank = if (fine) &c.fine[@intCast(q)][phase][@abs(index)] else &c.main[phase][@abs(index)];
        const delta = try bank.next(b, q);
        const unit = 2 * q + 1;
        var v = p + (if (index < 0) -delta else delta) * unit;
        const period = @as(i32, @intCast(range(q))) * unit;
        if (v < -q) v += period;
        if (v > white + q) v -= period;
        return std.math.clamp(v, 0, white);
    }
};

// Each column represents one or two input sites. Red and blue share a
// vector across two rows. Green has a vector for each row.
const Map = [6][2][4]?usize;
fn placement(cfa: [36]u8, stride: usize) !Map {
    var map: Map = @splat(@splat(@splat(null)));
    for (cfa, 0..) |colour, i| {
        if (colour > 2) return invalid;
        const y = i / 6;
        const x = i % 6;
        const row = if (colour == 1) y else (y & ~@as(usize, 1)) + colour / 2;
        const slot = &map[row][colour - row % 2][2 * (x / 3) + @min(x % 3, 1)];
        if (slot.* != null) return invalid;
        slot.* = y * stride + x;
    }
    return map;
}

const Line = [columns + 2]i32;
const History = struct {
    lines: [3]Line = @splat(@splat(0)),
    current: usize = 0,

    fn advance(h: *History) void {
        const old = &h.lines[h.current];
        h.current = (h.current + 1) % 3;
        h.lines[h.current][0] = old[1];
        h.lines[h.current][columns + 1] = old[columns];
    }

    fn predict(h: *History, x: usize) [3]i32 {
        const prev = &h.lines[(h.current + 2) % 3];
        const n = prev[x];
        const l = prev[x - 1];
        const r = prev[x + 1];
        if (x % 2 == 0) {
            const row = &h.lines[h.current];
            const sum = row[x - 1] + row[x + 1];
            const extremum = n < @min(l, r) or n > @max(l, r);
            return .{ if (extremum) (sum + n * 2) >> 2 else sum >> 1, n - l, l - row[x - 1] };
        }
        const up = h.lines[(h.current + 1) % 3][x];
        const a = @abs(l - n);
        const b = @abs(r - n);
        const d = @abs(up - n);
        const discard = if (a > @max(b, d)) l else if (b > @max(a, d)) r else up;
        return .{ (l + r + up + 2 * n - discard) >> 2, n - up, l - n };
    }
};

fn stripe(comptime lossy: bool, bytes: []const u8, quant: []const u8, map: *const Map, stride: usize, left: usize, out: []u16) !void {
    var bits = Bits{ .bytes = bytes };
    var history: [3]History = @splat(.{});
    var ctx = Context{};
    for (0..out.len / stride / 6) |group| {
        ctx.reset(if (lossy) quant[group] else 0);
        for (map, 0..) |pair, row| {
            const start = row % 2;
            for (history[start..][0..2]) |*h| h.advance();
            // Odd columns need the even value to their right. The stream
            // interleaves them with a seven-column delay.
            for (0..columns / 2 + 4) |tick| {
                for (0..2) |parity| {
                    if (parity == 1 and tick < 4) continue;
                    const col = tick * 2 - 7 * parity;
                    if (col >= columns) continue;
                    for (pair, 0..) |sites, channel| {
                        const h = &history[start + channel];
                        const p, const a, const d = h.predict(col + 1);
                        const slot = &h.lines[h.current][col + 1];
                        slot.* = p;
                        if (sites[col % 4]) |site| {
                            slot.* = try ctx.decode(lossy, &bits, 2 * (row % 3) + parity, p, a, d);
                            const x = left + col / 4 * 6;
                            if (x + site % stride < stride) out[group * 6 * stride + x + site] = @intCast(slot.*);
                        }
                    }
                }
            }
        }
    }
}

// Each stripe starts fresh predictors and owns a disjoint set of columns.
// Validate the byte ranges first and collect errors after all workers join.
const Stripe = struct {
    bytes: []const u8,
    quant: []const u8,

    fn run(batch: anytype, _: []void, first: usize, end: usize) !void {
        for (first..end) |i| {
            const part = &batch.parts[i];
            if (part.quant.len == 0)
                try stripe(false, part.bytes, part.quant, batch.map, batch.stride, i * width, batch.out)
            else
                try stripe(true, part.bytes, part.quant, batch.map, batch.stride, i * width, batch.out);
        }
    }
};

// Import needs the same stripe directory and filter placement as Develop,
// but can stop before decompression when it has a camera thumbnail.
pub const Layout = struct {
    map: Map,
    parts: [(65535 + width - 1) / width]Stripe,
    count: usize,
    stride: usize,
    height: usize,

    pub fn decode(self: *const Layout, out: []u16) !void {
        if (out.len != self.stride * self.height) return invalid;
        const batch = .{ .parts = self.parts[0..self.count], .map = &self.map, .stride = self.stride, .out = out };
        try @import("raw_blocks.zig").run(void, std.heap.page_allocator, 0, self.count, batch, Stripe.run);
    }
};

pub fn layout(data: []const u8, lossy: bool, w: usize, h: usize, cfa: [36]u8) !Layout {
    if (w < 6 or w > 65535 or h == 0 or h > 65535 or h % 6 != 0 or data.len < 16) return invalid;
    const count = (w + width - 1) / width;
    if (!std.mem.eql(u8, data[0..2], "IS") or data[2] != @intFromBool(!lossy) or data[3] != 16 or data[4] != 14 or
        tiff.short(data[5..], .big) != h or tiff.short(data[7..], .big) != count * width or tiff.short(data[9..], .big) != w or
        tiff.short(data[11..], .big) != width or data[13] != count or tiff.short(data[14..], .big) != h / 6) return invalid;
    const map = try placement(cfa, w);
    const table = std.mem.alignForward(usize, 16 + count * 4, 16);
    const size = if (lossy) std.mem.alignForward(usize, h / 6, 16) else 0;
    var pos = table + count * size;
    if (pos > data.len) return invalid;
    var parts: [(65535 + width - 1) / width]Stripe = undefined;
    for (parts[0..count], 0..) |*part, i| {
        const n = tiff.word(data[16 + i * 4 ..], .big);
        if (n == 0 or n > data.len - pos) return invalid;
        part.* = .{ .bytes = data[pos..][0..n], .quant = data[table + i * size ..][0..size] };
        pos += n;
    }
    // A padded strip may have bytes after its final declared stripe.
    return .{ .map = map, .parts = parts, .count = count, .stride = w, .height = h };
}

test "RAF stripes allow trailing padding but never read a short final stripe" {
    // Six rows of zero samples. Rice parameter starts at 8 and decays
    // independently for each of six phase/parity states.
    var cfa: [36]u8 = undefined;
    for (&cfa, 0..) |*v, i| {
        const x = i % 6;
        const y = i / 6;
        const cross = (y % 3 == 2) != (x % 3 == 2);
        v.* = if (cross) @intCast(((x + y + @as(usize, @intFromBool(y % 3 == 2))) % 2) * 2) else 1;
    }
    var data: [2048]u8 = @splat(0);
    data[0..5].* = .{ 'I', 'S', 1, 16, 14 };
    for ([_]u16{ 6, 768, 768, 768 }, 0..) |n, i| std.mem.writeInt(u16, data[5 + 2 * i ..][0..2], n, .big);
    data[13] = 1;
    data[15] = 1;
    var stats: [6]Stats = @splat(Stats.seed(0));
    var pos: usize = 32 * 8;
    const map = try placement(cfa, 768);
    for (map, 0..) |pair, row| {
        for (0..260) |tick| {
            for (0..2) |parity| {
                if ((parity == 0 and tick >= 256) or (parity == 1 and tick < 4)) continue;
                for (pair) |sites| {
                    if (sites[(2 * tick - 7 * parity) % 4] == null) continue;
                    data[pos / 8] |= @as(u8, 128) >> @as(u3, @intCast(pos % 8));
                    const s = &stats[2 * (row % 3) + parity];
                    var count = s.count;
                    while (count < s.total) : (count *= 2) pos += 1;
                    pos += 1;
                    if (s.count == 64) {
                        s.count = 32;
                        s.total /= 2;
                    }
                    s.count += 1;
                }
            }
        }
    }
    const len = std.mem.alignForward(usize, (pos + 7) / 8, 16);
    std.mem.writeInt(u32, data[16..20], @intCast(len - 32), .big);
    var out: [768 * 6]u16 = @splat(1);
    try (try layout(data[0..len], false, 768, 6, cfa)).decode(&out);
    try std.testing.expect(std.mem.allEqual(u16, &out, 0));
    try (try layout(data[0 .. len + 1], false, 768, 6, cfa)).decode(&out);
    try std.testing.expectError(invalid, layout(data[0 .. len - 1], false, 768, 6, cfa));
}
