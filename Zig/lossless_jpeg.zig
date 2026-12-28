// Horizontal lossless JPEG predictor for 14- and 16-bit camera mosaics (T.81 Annex H).
const std = @import("std");
const pages = @import("pages.zig");

pub const Code = struct {
    total: u5 = 0,
    category: u4 = 0,

    pub fn init(bits: usize, category: u8) Code {
        return .{ .total = @intCast(bits + category), .category = @intCast(category) };
    }
};

// The 14-bit cameras use every category. Converted 16-bit DNGs have
// sparse tables and no category 16 escape. Bound code lengths per layout.
pub fn table(comptime max_bits: u4, comptime precision: u5, data: []const u8, lut: *[1 << max_bits]Code) !void {
    if (data.len < 17) return error.InvalidTable;
    @memset(lut, .{});
    var cursor: usize = 0;
    var symbol: usize = 16;
    var seen: [@min(precision + 1, 16)]bool = @splat(false);
    for (data[0..16], 1..) |count, bits| {
        if (count == 0) continue;
        if (bits > max_bits) return error.UnsupportedTable;
        const size = @as(usize, lut.len) >> @intCast(bits);
        for (0..count) |_| {
            if (symbol == data.len or cursor + size > lut.len) return error.InvalidTable;
            const k = data[symbol];
            if (k >= seen.len or seen[k]) return error.InvalidTable;
            seen[k] = true;
            @memset(lut[cursor..][0..size], Code.init(bits, k));
            cursor += size;
            symbol += 1;
        }
    }
    if (symbol != data.len) return error.InvalidTable;
    if (precision >= 15 and (!seen[15] or cursor == lut.len)) return error.InvalidTable;
}

// Keep the next prefix in the high bits, zero-padded only for the
// final lookup. A complete symbol (prefix plus amplitude) fits in 30 bits.
pub const Scan = struct {
    rest: []const u8,
    buffer: u64 = 0,
    available: u6 = 0,

    inline fn fill(self: *Scan, comptime stuffed: bool, comptime need: u6) !void {
        if (self.available >= need) return;
        if (self.rest.len >= 4) {
            const word = std.mem.readInt(u32, self.rest[0..4], .big);
            // A zero byte in the complement flags a possible 0xff.
            if (!stuffed or ((~word -% 0x01010101) & word & 0x80808080) == 0) {
                self.buffer |= @as(u64, word) << (32 - self.available);
                self.available += 32;
                self.rest = self.rest[4..];
                return;
            }
        }
        while (self.available < need and self.rest.len != 0) {
            const byte = self.rest[0];
            self.rest = self.rest[1..];
            if (stuffed and byte == 0xff) {
                if (self.rest.len == 0 or self.rest[0] != 0) return error.InvalidStuffing;
                self.rest = self.rest[1..];
            }
            self.buffer |= @as(u64, byte) << (56 - self.available);
            self.available += 8;
        }
    }

    pub inline fn difference(self: *Scan, comptime stuffed: bool, comptime max_bits: u4, comptime amplitude: u5, lut: *const [1 << max_bits]Code) !i32 {
        try self.fill(stuffed, @as(u6, max_bits) + amplitude);
        const code = lut[self.buffer >> (0 -% @as(u6, max_bits))];
        if (code.total == 0) return error.InvalidCode;
        if (code.total > self.available) return error.Truncated;
        const tail: u32 = @truncate(self.buffer >> (0 -% @as(u6, code.total)));
        self.buffer <<= code.total;
        self.available -= code.total;
        const mask = (@as(u32, 1) << code.category) - 1;
        const bits: i32 = @intCast(tail & mask);
        return if (bits <= mask / 2) bits - @as(i32, @intCast(mask)) else bits;
    }

    pub fn finish(self: Scan) !void {
        if (self.rest.len != 0 or self.available > 7 or @clz(~self.buffer) < self.available) return error.InvalidPadding;
    }
};

// One shared DC table and predictor 1. The caller checks the frame and scan
// headers. Width counts interleaved samples in one JPEG row, before reordering.
pub fn decodeScan14(
    comptime max_bits: u4,
    comptime components: usize,
    dc: *const [31]u8,
    entropy: []const u8,
    width: usize,
    height: usize,
    pixels: []u16,
) !void {
    return decodeScan(max_bits, 14, components, 1, .{dc}, entropy, width, height, pixels);
}

// Two independent, sparse DC tables in component order. The largest
// observed code has 15 bits, and the first prediction is 32768.
pub fn decodeScan16(
    dc: [2][]const u8,
    entropy: []const u8,
    width: usize,
    height: usize,
    pixels: []u16,
) !void {
    return decodeScan(15, 16, 2, 2, dc, entropy, width, height, pixels);
}

pub fn decodeScan(
    comptime max_bits: u4,
    comptime precision: u5,
    comptime components: usize,
    comptime tables: usize,
    dc: [tables][]const u8,
    entropy: []const u8,
    width: usize,
    height: usize,
    pixels: []u16,
) !void {
    if (height == 0 or width == 0 or width % components != 0 or
        pixels.len % width != 0 or pixels.len / width != height) return error.InvalidDimensions;
    var lut: [tables][1 << max_bits]Code = undefined;
    for (dc, &lut) |data, *codes| try table(max_bits, precision, data, codes);
    return horizontal(.jpeg, max_bits, precision, components, tables, &lut, entropy, width, pixels);
}

const Layout = enum {
    jpeg,
    nef,

    fn seed(comptime self: Layout, comptime precision: u5) u16 {
        return if (self == .nef) 2048 else 1 << (precision - 1);
    }

    fn rowStep(comptime self: Layout) usize {
        return if (self == .nef) 2 else 1;
    }
};

// Both layouts predict from the left and then from the previous row
// of the same phase. F0 stores literal 0xff bytes and rejects zero.
pub fn decodeF0(lut: *const [256]Code, bytes: []const u8, width: usize, pixels: []u16) !void {
    if (width == 0 or width % 2 != 0 or pixels.len % width != 0) return error.InvalidDimensions;
    return horizontal(.nef, 8, 14, 2, 1, &.{lut.*}, bytes, width, pixels);
}

fn horizontal(comptime layout: Layout, comptime max_bits: u4, comptime precision: u5, comptime components: usize, comptime tables: usize, lut: *const [tables][1 << max_bits]Code, entropy: []const u8, width: usize, pixels: []u16) !void {
    if (precision == 14 and try longScan(layout, max_bits, components, &lut[0], entropy, width, pixels)) return;
    const height = pixels.len / width;
    const step = layout.rowStep();
    var reader = Scan{ .rest = entropy };
    for (0..height) |y| {
        const base = y * width;
        var prior: [components]u16 = if (y < step) @splat(layout.seed(precision)) else pixels[base - step * width ..][0..components].*;
        var x: usize = 0;
        while (x < width) : (x += components) {
            inline for (0..components) |c| {
                const value = prior[c] + try reader.difference(layout == .jpeg, max_bits, @min(precision, 15), &lut[c % tables]);
                if (value < @intFromBool(layout == .nef) or value >= 1 << precision) return error.InvalidSample;
                prior[c] = @intCast(value);
            }
            pixels[base + x ..][0..components].* = prior;
        }
    }
    try reader.finish();
}

// A long single-table scan has no restart markers. Start each range
// provisionally in the preceding bytes. Replay that overlap from the
// verified predecessor and accept a range only at an identical bit state.
// The serial scan remains authoritative if a boundary fails to converge.
fn longScan(comptime layout: Layout, comptime bits: u4, comptime channels: usize, lut: *const [1 << bits]Code, bytes: []const u8, width: usize, pixels: []u16) !bool {
    const stuffed = layout == .jpeg;
    // Reserve at most two differences per expected site. Unusually
    // dense ranges or insufficient scratch use the normal serial scan.
    const parts = 32;
    const overlap = 512;
    if (pixels.len < 1024 * 1024 or bytes.len < 4 * parts * overlap) return false;
    const capacity = 2 * (pixels.len / parts);
    const allocator = std.heap.page_allocator;
    const storage = pages.buffer(allocator, i16, parts * capacity) catch return false;
    defer pages.discard(allocator, storage);
    const Chunk = struct {
        start: usize,
        prefix: []const u8,
        body: []const u8,
        codes: *const [1 << bits]Code,
        deltas: []i16,
        entry: Scan = undefined,
        exit: Scan = undefined,
        dst: []i16 = undefined,
        ready: bool = false,

        fn alignScan(scan: *Scan, input: []const u8, table_: *const [1 << bits]Code, dest: ?[]i16) !usize {
            scan.rest = input;
            var n: usize = 0;
            while (true) {
                try scan.fill(stuffed, @as(u6, bits) + 14);
                if (scan.available < @as(u6, bits) + 14) break;
                const diff = scan.difference(stuffed, bits, 14, table_) catch |err| {
                    // Only the speculative prefix may start inside a symbol.
                    if (dest != null or err != error.InvalidCode) return err;
                    scan.buffer <<= 1;
                    scan.available -= 1;
                    continue;
                };
                if (dest) |out| {
                    if (n == out.len) return error.InvalidDimensions;
                    out[n] = @intCast(diff);
                }
                n += 1;
            }
            return n;
        }

        fn prepare(chunks: *[parts]@This(), first: usize, end: usize) void {
            ranges: for (chunks[first..end]) |*part| {
                var scan = Scan{ .rest = &.{} };
                _ = alignScan(&scan, part.prefix, part.codes, null) catch continue;
                part.entry = scan;
                scan.rest = part.body;
                var n: usize = 0;
                while (scan.rest.len >= 4 and n < part.deltas.len) : (n += 1) {
                    part.deltas[n] = @intCast(scan.difference(stuffed, bits, 14, part.codes) catch continue :ranges);
                }
                if (scan.rest.len >= 4) continue;
                part.deltas = part.deltas[0..n];
                part.exit = scan;
                part.ready = true;
            }
        }

        fn copy(chunks: *[parts]@This(), first: usize, end: usize) void {
            for (chunks[first..end]) |part| @memcpy(part.dst, part.deltas);
        }
    };
    var chunks: [parts]Chunk = undefined;
    var start: usize = 0;
    for (&chunks, 0..) |*chunk, i| {
        var mid = if (i == 0) start else start + overlap;
        if (stuffed and mid > 0 and bytes[mid - 1] == 0xff) mid += 1;
        const end = if (i + 1 == parts) bytes.len else (i + 1) * (bytes.len / parts);
        chunk.* = .{ .start = start, .prefix = bytes[start..mid], .body = bytes[mid..end], .codes = lut, .deltas = storage[i * capacity ..][0..capacity] };
        start = end;
    }
    const strips = @import("develop.zig").strips;
    strips(&chunks, parts, parts, Chunk.prepare);
    const differences: []i16 = @ptrCast(pixels);
    var left = differences;
    var state = Scan{ .rest = &.{} };
    for (&chunks) |*part| {
        if (!part.ready) return false;
        const prefix = bytes[part.start - state.rest.len .. part.start + part.prefix.len];
        const n = Chunk.alignScan(&state, prefix, lut, left) catch return false;
        left = left[n..];
        if (state.buffer != part.entry.buffer or state.available != part.entry.available or left.len < part.deltas.len) return false;
        part.dst = left[0..part.deltas.len];
        left = left[part.deltas.len..];
        state = part.exit;
    }
    for (left) |*d| d.* = @intCast(state.difference(stuffed, bits, 14, lut) catch return false);
    state.finish() catch return false;
    strips(&chunks, parts, parts, Chunk.copy);
    // A row depends only on its first group of samples. Resolve those
    // vertically in order, then prefix-sum each row independently.
    const Rows = struct {
        data: []u16,
        pitch: usize,
        invalid: bool = false,
        fn add(row: []u16, first: usize, initial: [channels]u16) !void {
            var prior = initial;
            var x = first;
            while (x < row.len) : (x += channels) {
                inline for (0..channels) |c| {
                    const value = @as(i32, prior[c]) + @as(i16, @bitCast(row[x + c]));
                    if (value < @intFromBool(!stuffed) or value > 16383) return error.InvalidSample;
                    prior[c] = @intCast(value);
                }
                row[x..][0..channels].* = prior;
            }
        }
        fn predict(self: *@This(), first: usize, end: usize) void {
            for (first..end) |y| {
                const row = self.data[y * self.pitch ..][0..self.pitch];
                add(row, channels, row[0..channels].*) catch {
                    @atomicStore(bool, &self.invalid, true, .monotonic);
                    return;
                };
            }
        }
    };
    const height = pixels.len / width;
    const step = layout.rowStep();
    for (0..height) |y| {
        const init: [channels]u16 = if (y < step) @splat(layout.seed(14)) else pixels[(y - step) * width ..][0..channels].*;
        try Rows.add(pixels[y * width ..][0..channels], 0, init);
    }
    var rows = Rows{ .data = pixels, .pitch = width };
    strips(&rows, height, @min(height, 64), Rows.predict);
    if (rows.invalid) return error.InvalidSample;
    return true;
}

test "continuous scan preserves row predictions and rejects damaged stuffing at a range boundary" {
    // Four prefix bits followed by four amplitude bits. The two phases
    // alternate +8 and -8, with a sign change on the first pair each row.
    const dc = [_]u8{ 0, 0, 0, 15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 };
    const allocator = std.testing.allocator;
    const w = 1024;
    const h = 1024;
    const data = try allocator.alloc(u8, w * h);
    defer allocator.free(data);
    const pixels = try allocator.alloc(u16, w * h);
    defer allocator.free(pixels);
    for (data, 0..) |*b, i| b.* = if ((i / 2 + i / w) % 2 == 0) 0x48 else 0x47;
    try decodeScan14(8, 2, &dc, data, w, h, pixels);
    for (pixels, 0..) |v, i| {
        const expected: u16 = if ((i / w) % 2 == 0) (if (i % 4 < 2) @as(u16, 8200) else 8192) else (if (i % 4 < 2) @as(u16, 8192) else 8200);
        if (v != expected) return error.WrongSample;
    }
    data[data.len / 2 - 1] = 0xff;
    try std.testing.expectError(error.InvalidStuffing, decodeScan14(8, 2, &dc, data, w, h, pixels));
}
