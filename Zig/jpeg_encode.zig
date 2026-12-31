//! Baseline sequential JPEG. Each restart interval is independent in both
//! passes. Only the four Huffman histograms have to meet between passes.
const std = @import("std");
const develop = @import("develop.zig");
const alloc = std.heap.c_allocator;
const pages = @import("pages.zig");
const Vec = @Vector(8, f32);
const Block = [8]Vec;
const Table = [64]u8;
const order = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

fn splat(x: f32) Vec {
    return @splat(x);
}

// Scaled Arai, Agui and Nakajima transform. Fold the final scale
// factors of both axes into quantisation.
fn dct(a: Block) Block {
    @setFloatMode(.optimized);
    const s0 = a[0] + a[7];
    const s1 = a[1] + a[6];
    const s2 = a[2] + a[5];
    const s3 = a[3] + a[4];
    const d0 = a[0] - a[7];
    const d1 = a[1] - a[6];
    const d2 = a[2] - a[5];
    const d3 = a[3] - a[4];
    const e = (s1 - s2 + s0 - s3) * splat(0.707106781);
    const p = d3 + d2;
    const q = (d2 + d1) * splat(0.707106781);
    const r = d1 + d0;
    const z = (p - r) * splat(0.382683432);
    const u = p * splat(0.541196100) + z;
    const v = r * splat(1.306562965) + z;
    return .{ s0 + s3 + s1 + s2, d0 + q + v, s0 - s3 + e, d0 - q - u, s0 + s3 - s1 - s2, d0 - q + u, s0 - s3 - e, d0 + q - v };
}

fn transpose(a: Block) Block {
    var b: Block = undefined;
    inline for (0..8) |i| {
        inline for (0..8) |j| b[i][j] = a[j][i];
    }
    return b;
}

fn weights(table: Table) Block {
    const scale = [8]f32{ 1, 1.387039845, 1.306562965, 1.175875602, 1, 0.785694958, 0.541196100, 0.275899379 };
    var out: Block = undefined;
    for (0..8) |i| {
        inline for (0..8) |j| out[i][j] = 1 / (8 * scale[i] * scale[j] * @as(f32, @floatFromInt(table[8 * i + j])));
    }
    return out;
}

// Map the nonzero lanes of each row to a bit set in scan order.
const masks = blk: {
    @setEvalBranchQuota(50000);
    var m: [8][256]u64 = @splat(@splat(0));
    for (order, 0..) |k, i| {
        for (0..256) |b| {
            if (i != 0 and b & (1 << (k % 8)) != 0) m[k / 8][b] |= 1 << i;
        }
    }
    break :blk m;
};
const Token = struct { index: u16, bits: u16 };
const Histogram = [1024]u32;
const Segment = struct {
    counts: Histogram = @splat(0),
    tokens: []Token,
    used: usize = 0,
    bytes: []u8 = undefined,

    inline fn add(s: *Segment, base: u16, run: u16, value: i16) void {
        const n = 16 - @clz(@abs(value));
        const index = base + run * 16 + n;
        const extra: u16 = @bitCast(value - @as(i16, @intFromBool(value < 0)));
        s.tokens[s.used] = .{ .index = index, .bits = extra & ((@as(u16, 1) << @intCast(n)) - 1) };
        s.used += 1;
        s.counts[index] += 1;
    }

    fn block(s: *Segment, a: Block, w: *const Block, prev: *i16, base: u16) void {
        @setFloatMode(.optimized);
        const t = transpose(dct(transpose(dct(a))));
        var values: [8]@Vector(8, i16) = undefined;
        var nonzero: u64 = 0;
        inline for (0..8) |i| {
            const q: @Vector(8, i16) = quantise: {
                // The scaled DCT has unit-norm rows after weighting. An 8×8
                // block of centred bytes has norm at most 1024. A divisor
                // of at least one leaves ample room in i16 even with rounding.
                @setRuntimeSafety(@import("builtin").is_test);
                break :quantise @intFromFloat(@round(t[i] * w[i]));
            };
            values[i] = q;
            nonzero |= masks[i][@as(u8, @bitCast(q != @as(@Vector(8, i16), @splat(0))))];
        }
        const v: *const [64]i16 = @ptrCast(&values);
        s.add(base, 0, v[0] - prev.*);
        prev.* = v[0];
        var next: u16 = 1;
        while (nonzero != 0) : (nonzero &= nonzero - 1) {
            const i = @ctz(nonzero);
            var run = i - next;
            while (run >= 16) : (run -= 16) s.add(base + 256, 15, 0);
            s.add(base + 256, run, v[order[i]]);
            next = @as(u16, i) + 1;
        }
        if (next != 64) s.add(base + 256, 0, 0);
    }
};

const Picture = struct {
    rgba: [*]const u8,
    width: usize,
    height: usize,
    stride: usize,
    cols: usize,
    rows: usize,
    interval: usize,
    segments: []Segment,
    factors: [3]Block,

    fn read(self: *const Picture, x: usize, y: usize) [3]Block {
        @setFloatMode(.optimized);
        var result: [3]Block = undefined;
        for (0..8) |row| {
            const src = self.rgba + @min(self.height - 1, y + row) * self.stride + 4 * x;
            var pixels: @Vector(8, u32) = undefined;
            if (x + 8 <= self.width) {
                pixels = @as(*align(1) const @Vector(8, u32), @ptrCast(src)).*;
            } else {
                inline for (0..8) |i| pixels[i] = std.mem.readInt(u32, src[@as(usize, 4) * @min(i, self.width - x - 1) ..][0..4], .little);
            }
            const mask: @Vector(8, u32) = @splat(255);
            const r: Vec = @floatFromInt(pixels & mask);
            const g: Vec = @floatFromInt((pixels >> @splat(8)) & mask);
            const b: Vec = @floatFromInt((pixels >> @splat(16)) & mask);
            const l = r * splat(0.299) + g * splat(0.587) + b * splat(0.114);
            result[0][row] = l - splat(128);
            result[1][row] = (b - l) * splat(0.564334086);
            result[2][row] = (r - l) * splat(0.713266762);
        }
        return result;
    }

    fn analyse(self: *const Picture, first: usize, end: usize) void {
        for (first..end) |i| {
            const s = &self.segments[i];
            var prev: [3]i16 = @splat(0);
            for (i * self.interval..@min(self.rows, (i + 1) * self.interval)) |y| {
                for (0..self.cols) |x| {
                    const blocks = self.read(8 * x, 8 * y);
                    inline for (0..3) |c| s.block(blocks[c], &self.factors[c], &prev[c], if (c == 0) 0 else 512);
                }
            }
        }
    }
};

const Code = struct { bits: u32, length: u6 };
const Header = struct {
    data: [2048]u8 = undefined,
    used: usize = 0,
    fn byte(h: *Header, b: u8) void {
        h.data[h.used] = b;
        h.used += 1;
    }
    fn word(h: *Header, w: usize) void {
        h.byte(@intCast(w >> 8));
        h.byte(@truncate(w));
    }
    fn marker(h: *Header, m: u8, len: usize) void {
        h.byte(255);
        h.byte(m);
        if (len != 0) h.word(len);
    }
};

const Symbol = struct {
    weight: u64,
    value: u8,
    fn less(_: void, a: Symbol, b: Symbol) bool {
        return a.weight < b.weight or (a.weight == b.weight and a.value < b.value);
    }
};

// Reserve the last (all ones) code with a dummy symbol. If the tree
// exceeds 16 bits, raise the minimum weight and rebuild it.
fn huffman(h: *Header, id: u8, hist: []const u64, codes: []Code) void {
    var symbols: [256]Symbol = undefined;
    var n: usize = 0;
    for (hist, 0..) |w, i| if (w != 0) {
        symbols[n] = .{ .weight = w, .value = @intCast(i) };
        n += 1;
    };
    std.mem.sortUnstable(Symbol, symbols[0..n], {}, Symbol.less);
    var depth: [513]u16 = undefined;
    var floor: u64 = 1;
    while (true) : (floor *= 2) {
        var weights_list: [513]u64 = undefined;
        var parent: [512]u16 = undefined;
        weights_list[0] = 1;
        for (symbols[0..n], 1..) |s, i| weights_list[i] = @max(floor, s.weight);
        var leaf: usize = 0;
        var node = n + 1;
        for (n + 1..2 * n + 1) |i| {
            weights_list[i] = 0;
            for (0..2) |_| {
                const take_leaf = leaf <= n and (node == i or weights_list[leaf] <= weights_list[node]);
                const child = if (take_leaf) leaf else node;
                if (take_leaf) leaf += 1 else node += 1;
                parent[child] = @intCast(i);
                weights_list[i] += weights_list[child];
            }
        }
        depth[2 * n] = 0;
        var i = 2 * n;
        while (i != 0) {
            i -= 1;
            depth[i] = depth[parent[i]] + 1;
        }
        if (depth[0] <= 16) break;
    }
    h.marker(0xc4, 19 + n);
    h.byte(id);
    var counts: [16]u8 = @splat(0);
    for (depth[1 .. n + 1]) |d| counts[d - 1] += 1;
    for (counts) |count| h.byte(count);
    var code: u32 = 0;
    var prev: u5 = 0;
    var i = n;
    while (i != 0) : (i -= 1) {
        const d: u5 = @intCast(depth[i]);
        const symbol = symbols[i - 1].value;
        code <<= d - prev;
        h.byte(symbol);
        const extra: u5 = @intCast(symbol & 15);
        codes[symbol] = .{ .bits = code << extra, .length = d + extra };
        code += 1;
        prev = d;
    }
}

const Writer = struct {
    codes: [1024]Code = undefined,
    segments: []Segment,
    inline fn stuff(bytes: []u8, pos: usize, b: u8) usize {
        bytes[pos] = b;
        if (b != 255) return pos + 1;
        bytes[pos + 1] = 0;
        return pos + 2;
    }

    fn emit(self: *const Writer, first: usize, end: usize) void {
        for (self.segments[first..end]) |*s| {
            var acc: u64 = 0;
            var n: u6 = 0;
            var pos: usize = 0;
            for (s.tokens[0..s.used]) |tok| {
                const code = self.codes[tok.index];
                acc = (acc << code.length) | code.bits | tok.bits;
                n += code.length;
                if (n >= 32) {
                    n -= 32;
                    const bytes: u32 = @truncate(acc >> n);
                    // Most groups contain no FF. Write those four bytes together.
                    const v = ~bytes;
                    if ((v -% 0x01010101) & ~v & 0x80808080 == 0) {
                        std.mem.writeInt(u32, s.bytes[pos..][0..4], bytes, .big);
                        pos += 4;
                    } else {
                        inline for (.{ 24, 16, 8, 0 }) |shift| pos = stuff(s.bytes, pos, @truncate(bytes >> shift));
                    }
                }
            }
            const pad = (0 -% n) & 7;
            acc = (acc << pad) | ((@as(u64, 1) << pad) - 1);
            n += pad;
            while (n > 0) {
                n -= 8;
                pos = stuff(s.bytes, pos, @truncate(acc >> n));
            }
            s.bytes = s.bytes[0..pos];
        }
    }
};

fn encode(rgba: [*]const u8, width: usize, height: usize, stride: usize, tables: [3]Table, app: []const u8, limit: usize) ![]u8 {
    const cols = (width + 7) / 8;
    const rows = (height + 7) / 8;
    // Two MCU rows per restart. Keep the histogram overhead bounded
    // for very narrow crops. Even at maximum width DRI fits in 16 bits.
    const interval = @max(2, 256 / cols);
    const count = (rows + interval - 1) / interval;
    const segments = try alloc.alloc(Segment, count);
    defer alloc.free(segments);
    // Each token consumes at least one coefficient, including EOB and ZRL.
    const tokens = try pages.buffer(std.heap.page_allocator, Token, cols * rows * 192);
    defer pages.discard(std.heap.page_allocator, tokens);
    for (segments, 0..) |*s, i| {
        const start = i * interval * cols * 192;
        s.* = .{ .tokens = tokens[start..@min(tokens.len, start + interval * cols * 192)] };
    }
    const picture = Picture{
        .rgba = rgba,
        .width = width,
        .height = height,
        .stride = stride,
        .cols = cols,
        .rows = rows,
        .interval = interval,
        .segments = segments,
        .factors = .{ weights(tables[0]), weights(tables[1]), weights(tables[2]) },
    };
    const tasks = @min(count, 96);
    develop.strips(&picture, count, tasks, Picture.analyse);
    var hist: [1024]u64 = @splat(0);
    var total: usize = 0;
    for (segments) |s| {
        for (&hist, s.counts) |*w, c| w.* += c;
        total += s.used;
    }
    var h = Header{};

    h.marker(0xdb, 197);
    for (tables, 0..) |table, i| {
        h.byte(@intCast(i));
        for (order) |k| h.byte(table[k]);
    }
    h.marker(0xc0, 17);
    h.byte(8);
    h.word(height);
    h.word(width);
    h.byte(3);
    for (0..3) |i| {
        h.byte(@intCast(i + 1));
        h.byte(0x11);
        h.byte(@intCast(i));
    }
    var writer = Writer{ .segments = segments };
    for ([_]u8{ 0, 0x10, 1, 0x11 }, 0..) |id, i| huffman(&h, id, hist[i * 256 ..][0..256], writer.codes[i * 256 ..][0..256]);
    if (count > 1) {
        h.marker(0xdd, 4);
        h.word(cols * interval);
    }
    h.marker(0xda, 12);
    for ([_]u8{ 3, 1, 0, 2, 0x11, 3, 0x11, 0, 63, 0 }) |b| h.byte(b);
    // Code lengths include the magnitude bits. Each segment ends with
    // a restart or EOI. Padding each segment and stuffing FF can only
    // increase the length, so this can never reject a fitting JPEG.
    const fixed = 2 + app.len + h.used + 2 * count;
    var bits: u64 = 0;
    for (hist, &writer.codes) |n, *code| {
        if (n != 0) bits += n * code.length;
    }
    if (fixed + (bits + 7) / 8 > limit) return error.ExceedsLimit;

    // At most 16 code bits plus 11 magnitude bits, even if every
    // byte needs stuffing. Allow a final partial byte per segment.
    const buffer = try pages.buffer(std.heap.page_allocator, u8, total * 7 + count * 2);
    defer pages.discard(std.heap.page_allocator, buffer);
    var offset: usize = 0;
    for (segments) |*s| {
        s.bytes = buffer[offset..][0 .. s.used * 7 + 2];
        offset += s.bytes.len;
    }
    develop.strips(&writer, count, tasks, Writer.emit);
    var length = fixed;
    for (segments) |s| length += s.bytes.len;
    if (length > limit) return error.ExceedsLimit;
    const out = try alloc.alloc(u8, length);
    @memcpy(out[0..2], "\xff\xd8");
    @memcpy(out[2..][0..app.len], app);
    @memcpy(out[2 + app.len ..][0..h.used], h.data[0..h.used]);
    offset = 2 + app.len + h.used;
    for (segments, 0..) |s, i| {
        @memcpy(out[offset..][0..s.bytes.len], s.bytes);
        offset += s.bytes.len;
        out[offset] = 255;
        out[offset + 1] = if (i + 1 == count) 0xd9 else 0xd0 + @as(u8, @intCast(i % 8));
        offset += 2;
    }
    return out;
}

// Y, Cb and Cr from jpegli (BSD-3-Clause, see docs/jpegli-LICENSE.txt).
// 4:4:4 at distances 0.5 and 1, adaptive quantisation disabled.
const fine = [3]Table{
    .{
        1, 1, 3, 2, 3, 3, 3, 3,
        1, 2, 2, 2, 3, 3, 4, 4,
        3, 2, 3, 3, 3, 3, 3, 4,
        2, 2, 3, 3, 4, 4, 4, 4,
        3, 3, 3, 4, 4, 4, 5, 5,
        3, 3, 3, 4, 4, 5, 4, 5,
        3, 4, 3, 4, 5, 4, 5, 5,
        3, 4, 4, 4, 5, 5, 5, 4,
    },
    .{
        2,  6,  8,  9,  10, 15, 16, 25,
        6,  8,  8,  12, 14, 14, 23, 19,
        8,  8,  10, 16, 17, 21, 89, 21,
        9,  12, 16, 16, 14, 22, 22, 31,
        10, 14, 17, 14, 17, 13, 17, 44,
        15, 14, 21, 22, 13, 27, 40, 59,
        16, 23, 89, 22, 17, 40, 53, 77,
        25, 19, 21, 31, 44, 59, 77, 98,
    },
    .{
        3, 4, 6, 6, 7, 8,  8,  8,
        4, 5, 6, 6, 7, 6,  6,  7,
        6, 6, 6, 6, 8, 6,  7,  8,
        6, 6, 6, 6, 7, 7,  7,  7,
        7, 7, 8, 7, 6, 8,  8,  7,
        8, 6, 6, 7, 8, 7,  9,  56,
        8, 6, 7, 7, 8, 9,  55, 73,
        8, 7, 8, 7, 7, 56, 73, 100,
    },
};
const small = [3]Table{
    .{
        2, 3, 5, 5, 6,  6,  7,  7,
        3, 4, 5, 5, 6,  6,  7,  7,
        5, 5, 5, 6, 6,  7,  7,  7,
        5, 5, 6, 6, 7,  8,  8,  8,
        6, 6, 6, 7, 8,  9,  10, 10,
        6, 6, 7, 8, 9,  9,  9,  11,
        7, 7, 7, 8, 10, 9,  9,  9,
        7, 7, 7, 8, 10, 11, 9,  8,
    },
    .{
        5,  11, 16,  19, 19, 30,  32,  51,
        11, 15, 16,  24, 29, 29,  47,  37,
        16, 16, 19,  32, 34, 42,  179, 43,
        19, 24, 32,  32, 28, 44,  44,  62,
        19, 29, 34,  28, 34, 26,  35,  89,
        30, 29, 42,  44, 26, 54,  81,  117,
        32, 47, 179, 44, 35, 81,  107, 154,
        51, 37, 43,  62, 89, 117, 154, 195,
    },
    .{
        5,  8,  13, 11, 15, 15,  16,  16,
        8,  11, 12, 12, 14, 12,  12,  15,
        13, 12, 12, 12, 15, 12,  14,  15,
        11, 12, 12, 12, 13, 14,  13,  15,
        15, 14, 15, 13, 12, 17,  16,  14,
        15, 12, 12, 14, 17, 15,  17,  112,
        16, 12, 14, 13, 16, 17,  110, 145,
        16, 15, 15, 15, 14, 112, 145, 200,
    },
};

// Interpolate fixed steps between the slider anchors. Only an explicit
// file size limit needs to try more than one quality.
fn quantisation(quality: f64) [3]Table {
    const q = quality * 100;
    // Below 70%, spend fewer bits on detail before sacrificing the average
    // colour of an 8 × 8 block. Anchors run from 10% to 70% in steps of ten.
    const detail = [_]f64{ 6.6, 5.6, 4, 2.55, 1.7, 1.15, 1 };
    const colour = [_]f64{ 24, 20, 15, 12, 9, 7, 6 };
    const position = @min(6, q / 10 - 1);
    const interval: usize = @min(5, @as(usize, @intFromFloat(position)));
    const fraction = position - @as(f64, @floatFromInt(interval));
    const scale = std.math.lerp(detail[interval], detail[interval + 1], fraction);
    const average = std.math.lerp(colour[interval], colour[interval + 1], fraction);
    var result: [3]Table = undefined;
    for (&result, fine, small, 0..) |*dst, high, low, channel| {
        for (dst, high, low, 0..) |*v, h, l, i| {
            const a: f64 = @floatFromInt(h);
            const b: f64 = @floatFromInt(l);
            const delivery = @round(if (channel == 0) b * 1.09 else b * 1.04);
            const compact = @round(if (channel == 0) b * 1.6 else @min(40, b * 1.1));
            const step = if (q >= 92)
                a * (1 - 0.05 * (q - 92))
            else if (q >= 80)
                a + (delivery - a) * ((92 - q) / 12)
            else if (q >= 70)
                delivery + (compact - delivery) * ((80 - q) / 10)
            else if (channel != 0 and i == 0)
                average
            else
                compact * scale;
            v.* = @intFromFloat(std.math.clamp(@round(step), 1, 255));
        }
    }
    return result;
}

const Markers = @import("lossless_jpeg.zig").Markers;

// ImageIO can wrap the 16-bit APP13 length while writing the full IPTC
// payload. Drop only that block. The same credit and keywords are in XMP.
pub export fn sg_jpeg_trim_iptc(bytes: [*]u8, length: usize) usize {
    const data = bytes[0..length];
    var markers = Markers.init(data) catch return length;
    while (markers.rest.len != 0) {
        const pos = length - markers.rest.len;
        const marker, const body = markers.next() catch break;
        if (marker == 0xda or marker == 0xd9) break;
        if (marker != 0xed) continue;
        const next = length - markers.rest.len;
        if (!std.mem.startsWith(u8, data[next - body.len ..], "Photoshop 3.0\x008BIM\x04\x04")) continue;
        var end = next;
        while (end + 1 < length and data[end] != 0xff) end += 65536;
        if (end > next and end + 1 < length) {
            std.mem.copyForwards(u8, data[pos..], data[end..]);
            return length - (end - pos);
        }
    }
    return length;
}

// Use the profile and credit from the ImageIO sample, but write the
// dimensions of the delivered photo into EXIF.
fn metadata(sample: []const u8, width: usize, height: usize) ![]u8 {
    const tiff = @import("dng_warp.zig");
    var markers = Markers.init(sample) catch return error.InvalidHeader;
    var app: std.ArrayList(u8) = .empty;
    errdefer app.deinit(alloc);
    while (markers.rest.len != 0) {
        const marker, const body = markers.next() catch return error.InvalidHeader;
        if (marker == 0xda) return app.toOwnedSlice(alloc);
        if (marker == 0xd9) break;
        if (marker >= 0xe0 and marker <= 0xef) {
            const end = sample.len - markers.rest.len;
            try app.appendSlice(alloc, sample[end - body.len - 4 .. end]);
            const payload = app.items[app.items.len - body.len ..];
            if (marker == 0xe1 and std.mem.startsWith(u8, payload, "Exif\x00\x00")) {
                const data = payload[6..];
                const root = try tiff.Ifd.root(data);
                if (root.find(0x8769) != null) {
                    const exif = try root.exif();
                    for ([_]u16{ 0xa002, 0xa003 }, [_]usize{ width, height }) |tag, n| {
                        const entry = exif.find(tag) orelse continue;
                        const field = data[@intFromPtr(entry) - @intFromPtr(data.ptr) + 8 ..];
                        switch (tiff.short(entry[2..], root.order)) {
                            3 => std.mem.writeInt(u16, field[0..2], @intCast(n), root.order),
                            4 => std.mem.writeInt(u32, field[0..4], @intCast(n), root.order),
                            else => return error.InvalidHeader,
                        }
                    }
                }
            }
        }
    }
    return error.InvalidHeader;
}

pub export fn sg_jpeg_encode(pixels: [*]const u8, width: usize, height: usize, stride: usize, quality: f64, sample: [*]const u8, size: usize, limit: usize, length: *usize) ?[*]u8 {
    length.* = 0;
    if (!(quality >= 0.1 and quality < 1)) return null;
    if (width == 0 or height == 0 or width > 65500 or height > 65500) return null;
    if (stride < 4 * width or stride > std.math.maxInt(usize) / height) return null;
    const app = metadata(sample[0..size], width, height) catch return null;
    defer alloc.free(app);
    const result = encode(pixels, width, height, stride, quantisation(quality), app, limit) catch |err| {
        if (err == error.ExceedsLimit) length.* = limit + 1;
        return null;
    };
    length.* = result.len;
    return result.ptr;
}

test "a horizontal change lands in the first AC coefficient" {
    var tokens: [64]Token = undefined;
    var segment = Segment{ .tokens = &tokens };
    var prev: i16 = 0;
    const ramp: Vec = .{ -7, -5, -3, -1, 1, 3, 5, 7 };
    segment.block(@splat(ramp), &weights(@splat(1)), &prev, 0);
    try std.testing.expectEqual(0, prev);
    // No zero before the first horizontal frequency. A transposed block
    // would start with a run of one.
    try std.testing.expectEqual(256 + 6, tokens[1].index);
}

test "a skewed histogram leaves the all-ones code free within 16 bits" {
    var hist: [256]u64 = @splat(0);
    hist[0] = 1;
    hist[1] = 1;
    for (2..40) |i| hist[i] = hist[i - 1] + hist[i - 2];
    var h = Header{};
    var codes: [256]Code = undefined;
    huffman(&h, 0x10, &hist, &codes);
    var free: usize = 1;
    var used: usize = 0;
    for (h.data[5..21]) |n| {
        free *= 2;
        try std.testing.expect(free > n);
        free -= n;
        used += n;
    }
    try std.testing.expectEqual(40, used);
}

test "odd sizes give whole files with honest segments and restarts in order" {
    // As from ImageIO: one segment to keep, then the scan.
    const sample = "\xff\xd8\xff\xff\xff\xe0\x00\x04ab\xff\xda\x00\x02";
    // The first three fit in one restart interval. The last has ten and passes RST7.
    for ([_][2]usize{ .{ 1, 1 }, .{ 7, 9 }, .{ 2049, 3 }, .{ 2049, 150 } }, [_]usize{ 1, 1, 1, 10 }) |size, count| {
        const width, const height = size;
        const pixels = try std.testing.allocator.alloc(u8, width * height * 4);
        defer std.testing.allocator.free(pixels);
        // Noise, so that the scan has FF bytes to stuff.
        for (pixels, 0..) |*v, i| v.* = @truncate((i *% 0x9e3779b97f4a7c15) >> 40);
        var length: usize = 0;
        const file = (sg_jpeg_encode(pixels.ptr, width, height, width * 4, 0.92, sample, sample.len, std.math.maxInt(usize), &length) orelse return error.NoFile)[0..length];
        defer alloc.free(file);

        // A file at the exact limit must survive the estimate, including
        // the application marker, restart markers, padding and stuffed bytes.
        var actual: usize = 0;
        const exact = sg_jpeg_encode(pixels.ptr, width, height, width * 4, 0.92, sample, sample.len, length, &actual) orelse return error.FalseRejection;
        defer alloc.free(exact[0..actual]);
        try std.testing.expectEqualSlices(u8, file, exact[0..actual]);
        const tiny = sg_jpeg_encode(pixels.ptr, width, height, width * 4, 0.92, sample, sample.len, length - 1, &actual);
        defer if (tiny) |bytes| alloc.free(bytes[0..actual]);
        try std.testing.expect(tiny == null and actual >= length);

        try std.testing.expectEqualStrings("\xff\xd8", file[0..2]);
        var pos: usize = 2;
        var interval: usize = 0;
        for ("\xe0\xdb\xc0\xc4\xc4\xc4\xc4\xdd\xda") |marker| {
            if (marker == 0xdd and count == 1) continue;
            try std.testing.expectEqualSlices(u8, &.{ 0xff, marker }, file[pos..][0..2]);
            const data = file[pos + 4 .. pos + 2 + std.mem.readInt(u16, file[pos + 2 ..][0..2], .big)];
            switch (marker) {
                0xdb => try std.testing.expectEqual(3 * 65, data.len),
                0xc0 => {
                    try std.testing.expectEqual(6 + 3 * 3, data.len);
                    try std.testing.expectEqual(height, std.mem.readInt(u16, data[1..3], .big));
                    try std.testing.expectEqual(width, std.mem.readInt(u16, data[3..5], .big));
                },
                0xc4 => {
                    var symbols: usize = 0;
                    for (data[1..17]) |n| symbols += n;
                    try std.testing.expectEqual(17 + symbols, data.len);
                },
                0xdd => interval = std.mem.readInt(u16, data[0..2], .big),
                else => {},
            }
            pos += 4 + data.len;
        }
        const blocks = ((width + 7) / 8) * ((height + 7) / 8);
        if (count > 1) try std.testing.expectEqual(count, std.math.divCeil(usize, blocks, interval));
        // In the scan FF comes only before a stuffed zero, the next restart or the end.
        var restarts: usize = 0;
        while (true) : (pos += 1) {
            if (file[pos] != 0xff) continue;
            pos += 1;
            if (file[pos] == 0) continue;
            if (file[pos] == 0xd9) break;
            try std.testing.expectEqual(0xd0 + restarts % 8, file[pos]);
            restarts += 1;
        }
        try std.testing.expectEqual(count - 1, restarts);
        try std.testing.expectEqual(file.len, pos + 1);
    }
}
