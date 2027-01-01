// Lossless JPEG prediction for 14- and 16-bit camera mosaics (T.81 Annex H).
const std = @import("std");
const pages = @import("pages.zig");

// T.81 B.1.1.2. Skip fill only before a marker. Return the bounded
// payload, leaving entropy (with its different stuffing rules) to Scan.
pub const Markers = struct {
    rest: []const u8,

    pub fn init(data: []const u8) !Markers {
        if (!std.mem.startsWith(u8, data, "\xff\xd8")) return error.UnsupportedJpeg;
        return .{ .rest = data[2..] };
    }

    pub fn next(self: *Markers) !struct { u8, []const u8 } {
        const p = self.rest;
        if (p.len < 2 or p[0] != 0xff) return error.UnsupportedJpeg;
        var i: usize = 1;
        while (i < p.len and p[i] == 0xff) i += 1;
        if (i == p.len or p[i] == 0) return error.UnsupportedJpeg;
        const id = p[i];
        const value = p[i + 1 ..];
        if (id == 1 or (id >= 0xd0 and id <= 0xd9)) {
            self.rest = value;
            return .{ id, &.{} };
        }
        if (value.len < 2) return error.UnsupportedJpeg;
        const n = std.mem.readInt(u16, value[0..2], .big);
        if (n < 2 or n > value.len) return error.UnsupportedJpeg;
        self.rest = value[n..];
        return .{ id, value[2..n] };
    }
};

// One interleaved lossless scan. The frame and Huffman segments can
// arrive in either order. A DHT can contain several consecutive tables.
pub const Header = struct {
    bits: u8,
    columns: usize,
    rows: usize,
    sampling: u8,
    predictor: u8,
    components: u8,
    selectors: [4]u8 = @splat(0),
    dc: [4][]const u8 = @splat(&.{}),
    interval: usize = 0,
    entropy: []const u8,

    pub fn read(data: []const u8) !Header {
        const header = try readWithRestarts(data);
        if (header.interval != 0) return error.UnsupportedJpeg;
        return header;
    }

    pub fn readWithRestarts(data: []const u8) !Header {
        var markers = try Markers.init(data);
        var frame: []const u8 = &.{};
        var result = Header{ .bits = 0, .rows = 0, .columns = 0, .sampling = 0, .components = 0, .predictor = 0, .entropy = &.{} };
        while (true) {
            const id, const p = try markers.next();
            switch (id) {
                0xc3 => {
                    if (frame.len != 0 or p.len < 9 or p[5] == 0 or p[5] > 4 or p.len != 6 + 3 * p[5]) return error.UnsupportedJpeg;
                    frame = p;
                    result.bits = p[0];
                    result.rows = std.mem.readInt(u16, p[1..3], .big);
                    result.columns = std.mem.readInt(u16, p[3..5], .big);
                    if (result.rows == 0 or result.columns == 0) return error.InvalidDimensions;
                    result.components = p[5];
                    result.sampling = p[7];
                },
                0xc4 => {
                    var rest = p;
                    while (rest.len != 0) {
                        if (rest.len < 18 or rest[0] >= 4 or result.dc[rest[0]].len != 0) return error.InvalidTable;
                        var end: usize = 17;
                        for (rest[1..17]) |count| end += count;
                        if (end > rest.len or end > 34 or end == 17) return error.InvalidTable;
                        result.dc[rest[0]] = rest[1..end];
                        rest = rest[end..];
                    }
                },
                0xdd => {
                    if (p.len != 2) return error.UnsupportedJpeg;
                    result.interval = std.mem.readInt(u16, p[0..2], .big);
                },
                0xe0...0xef, 0xfe => {},
                0xda => {
                    const n = result.components;
                    if (n == 0 or p.len != 4 + 2 * n or p[0] != n or p[p.len - 2] != 0 or p[p.len - 1] != 0) return error.UnsupportedJpeg;
                    for (0..n) |i| {
                        const c = frame[6 + 3 * i ..];
                        const pair = p[1 + 2 * i ..];
                        const dc = pair[1] >> 4;
                        // Some DNG writers repeat the component ID as the unused quantisation selector.
                        if (c[0] != @as(usize, frame[6]) + i or (i != 0 and c[1] != 0x11) or
                            (c[2] != 0 and !(result.bits == 16 and c[2] == c[0])) or pair[0] != c[0] or
                            pair[1] & 15 != 0 or dc >= 4 or result.dc[dc].len == 0) return error.UnsupportedJpeg;
                        result.selectors[i] = dc;
                    }
                    result.predictor = p[p.len - 3];
                    const rest = markers.rest;
                    const end = if (std.mem.endsWith(u8, rest, "\xff\xd9")) rest.len - 2 else std.mem.indexOf(u8, rest, "\xff\xd9") orelse return error.UnsupportedJpeg;
                    result.entropy = std.mem.trimEnd(u8, rest[0..end], "\xff");
                    return result;
                },
                else => return error.UnsupportedJpeg,
            }
        }
    }

    pub fn vertical(self: *const Header) !usize {
        return switch (self.sampling) {
            0x21 => 1,
            0x22 => 2,
            else => error.UnsupportedJpeg,
        };
    }

    pub fn check(self: *const Header, bits: usize, sampling: usize, selectors: []const u8, predictor: u8) !void {
        if (self.bits != bits or self.sampling != sampling or self.predictor != predictor or
            !std.mem.eql(u8, self.selectors[0..self.components], selectors)) return error.UnsupportedJpeg;
    }

    pub fn dimensions(self: *const Header, columns: usize, rows: usize) !void {
        if (self.columns != columns or self.rows != rows) return error.InvalidDimensions;
    }
};

pub const Code = struct {
    total: u5 = 0,
    category: u5 = 0,

    pub fn init(bits: usize, category: u8) Code {
        return .{ .total = @intCast(if (category == 16) bits else bits + category), .category = @intCast(category) };
    }
};

// The 14-bit cameras use every category. Converted 16-bit DNGs have
// sparse tables, sometimes with a category 16 escape. Bound code lengths per layout.
pub fn table(comptime max_bits: u4, comptime precision: u5, data: []const u8, lut: *[1 << max_bits]Code) !void {
    try buildTable(max_bits, precision, data, lut, false);
}

fn buildTable(comptime max_bits: u4, comptime precision: u5, data: []const u8, lut: *[1 << max_bits]Code, comptime predictor6: bool) !void {
    if (data.len < 17) return error.InvalidTable;
    @memset(lut, .{});
    var cursor: usize = 0;
    var symbol: usize = 16;
    var seen: [precision + 1]bool = @splat(false);
    for (data[0..16], 1..) |count, bits| {
        if (count == 0) continue;
        if (bits > max_bits) return error.UnsupportedTable;
        const size = @as(usize, lut.len) >> @intCast(bits);
        for (0..count) |_| {
            if (symbol == data.len or cursor + size > lut.len) return error.InvalidTable;
            const k = data[symbol];
            // Some single-component scans assign the final all-ones
            // code to zero as well as the ordinary zero category.
            const terminal_zero = predictor6 and k == 0 and cursor + size == lut.len;
            if (k >= seen.len or (seen[k] and !terminal_zero)) return error.InvalidTable;
            seen[k] = true;
            @memset(lut[cursor..][0..size], Code.init(bits, k));
            cursor += size;
            symbol += 1;
        }
    }
    if (symbol != data.len) return error.InvalidTable;
    if (precision >= 15 and cursor == lut.len) return error.InvalidTable;
}

// Keep the next prefix in the high bits, zero-padded only for the
// final lookup. A complete symbol (prefix plus amplitude) fits in 31 bits.
pub const Scan = struct {
    rest: []const u8,
    buffer: u64 = 0,
    available: u6 = 0,

    pub inline fn fill(self: *Scan, comptime stuffed: bool, comptime need: u6) !void {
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

    pub inline fn prefix(self: *Scan, comptime bits: u6) !usize {
        try self.fill(false, bits);
        if (self.available < bits) return error.Truncated;
        return self.buffer >> (0 -% bits);
    }

    pub inline fn difference(self: *Scan, comptime stuffed: bool, comptime max_bits: u4, comptime amplitude: u5, lut: *const [1 << max_bits]Code) !i32 {
        try self.fill(stuffed, @as(u6, max_bits) + amplitude);
        var code = lut[self.buffer >> (0 -% @as(u6, max_bits))];
        if (code.total == 0) return error.InvalidCode;
        // DNG 1.0 stores sixteen amplitude bits even for category 16.
        if (amplitude == 16 and code.category == 16) code.total += 16;
        if (code.total > self.available) return error.Truncated;
        const tail: u32 = @truncate(self.buffer >> (0 -% @as(u6, code.total)));
        self.buffer <<= code.total;
        self.available -= code.total;
        // T.81 H.1.2.2 gives -32768 a prefix but no amplitude bits.
        if (amplitude == 15 and code.category == 16) return -32768;
        // The 14-bit tables exclude category 16. Preserve the four-bit
        // shift bound so a decoded difference always fits in i16.
        const category = if (amplitude == 14) @as(u4, @truncate(code.category)) else code.category;
        const mask = (@as(u32, 1) << category) - 1;
        const bits: i32 = @intCast(tail & mask);
        return if (bits <= mask / 2) bits - @as(i32, @intCast(mask)) else bits;
    }

    pub fn finish(self: Scan) !void {
        if (self.rest.len != 0 or self.available > 7 or @clz(~self.buffer) < self.available) return error.InvalidPadding;
    }
};

// Single-component, 14-bit predictor 6 (T.81 H.1). JPEG row boundaries
// govern prediction even when the DNG strip has a different aspect ratio.
pub fn predict6(dc: []const u8, entropy: []const u8, width: usize, pixels: []u16) !void {
    if (width == 0 or pixels.len == 0 or pixels.len % width != 0) return error.InvalidDimensions;
    const lut = try std.heap.c_allocator.create([1 << 15]Code);
    defer std.heap.c_allocator.destroy(lut);
    try buildTable(15, 14, dc, lut, true);
    var reader = Scan{ .rest = entropy };
    for (pixels, 0..) |*v, i| {
        const prediction: i32 = if (i == 0) 8192 else if (i < width) pixels[i - 1] else if (i % width == 0) pixels[i - width] else @as(i32, pixels[i - width]) + @divFloor(@as(i32, pixels[i - 1]) - pixels[i - width - 1], 2);
        const value = prediction + try reader.difference(true, 15, 14, lut);
        if (value < 0 or value >= 16384) return error.InvalidSample;
        v.* = @intCast(value);
    }
    // With an all-ones zero code the encoder pads the last byte with zeros.
    if (lut[lut.len - 1].total != 0 and reader.rest.len == 0 and reader.available <= 7 and reader.buffer == 0) return;
    try reader.finish();
}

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
    return decodeScan(max_bits, 14, components, 1, .ones, .{dc}, entropy, width, height, pixels);
}

pub const Padding = enum { ones, uniform, legacy };

// Two independent, sparse DC tables in component order. The largest
// observed code has 15 bits, and the first prediction is 32768.
pub fn decodeScan16(
    padding: Padding,
    dc: [2][]const u8,
    entropy: []const u8,
    width: usize,
    height: usize,
    pixels: []u16,
) !void {
    return decodeScan(15, 16, 2, 2, padding, dc, entropy, width, height, pixels);
}

pub fn decodeScan(
    comptime max_bits: u4,
    comptime precision: u5,
    comptime components: usize,
    comptime tables: usize,
    padding: Padding,
    dc: [tables][]const u8,
    entropy: []const u8,
    width: usize,
    height: usize,
    pixels: []u16,
) !void {
    if (height == 0 or width == 0 or width % components != 0 or
        pixels.len % width != 0 or pixels.len / width != height) return error.InvalidDimensions;
    // Up to 128 KB, too much for the stack of a worker.
    const lut = try std.heap.c_allocator.create([tables][1 << max_bits]Code);
    defer std.heap.c_allocator.destroy(lut);
    for (dc, lut) |data, *codes| try table(max_bits, precision, data, codes);
    return horizontal(.jpeg, max_bits, precision, components, tables, lut, entropy, width, pixels, padding);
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
    return horizontal(.nef, 8, 14, 2, 1, &.{lut.*}, bytes, width, pixels, .ones);
}

fn horizontal(comptime layout: Layout, comptime max_bits: u4, comptime precision: u5, comptime components: usize, comptime tables: usize, lut: *const [tables][1 << max_bits]Code, entropy: []const u8, width: usize, pixels: []u16, padding: Padding) !void {
    if (precision == 14 and scanDeltas(layout == .jpeg, max_bits, 0, lut, entropy, @ptrCast(pixels), null)) {
        return predictRows(layout, components, width, pixels);
    }
    const height = pixels.len / width;
    const step = layout.rowStep();
    var reader = Scan{ .rest = entropy };
    for (0..height) |y| {
        const base = y * width;
        var prior: [components]u16 = if (y < step) @splat(layout.seed(precision)) else pixels[base - step * width ..][0..components].*;
        var x: usize = 0;
        while (x < width) : (x += components) {
            inline for (0..components) |c| {
                const delta = if (precision == 16 and padding == .legacy)
                    try reader.difference(true, max_bits, 16, &lut[c % tables])
                else
                    try reader.difference(layout == .jpeg, max_bits, @min(precision, 15), &lut[c % tables]);
                const value = prior[c] + delta;
                if (precision == 16) {
                    prior[c] = @truncate(@as(u32, @bitCast(value)));
                } else {
                    if (value < @intFromBool(layout == .nef) or value >= 1 << precision) return error.InvalidSample;
                    prior[c] = @intCast(value);
                }
            }
            pixels[base + x ..][0..components].* = prior;
        }
    }
    // Some DNG 1.0 scans end on a byte boundary and still emit a
    // stuffed all-ones fill byte. Never accept a second byte.
    if (padding == .legacy and
        ((reader.rest.len == 0 and reader.available == 8 and reader.buffer == 0xff00000000000000) or
            (reader.available == 0 and std.mem.eql(u8, reader.rest, "\xff\x00")))) return;
    // Some DNG writers zero-fill the last byte. Only after every
    // difference has decoded, accept fewer than eight uniform fill bits.
    if (padding == .uniform and reader.rest.len == 0 and reader.available <= 7 and reader.buffer == 0) return;
    try reader.finish();
}

// No restart markers. Replay each speculative prefix from its verified
// predecessor and accept the join only at an identical bit state AND
// table position. Reduced CR2 repeats two or four Y codes then Cb and Cr.
// With a single table there is no phase to track. On failure the caller
// decodes the original stream serially, ignoring all speculative work.
pub fn scanDeltas(
    comptime stuffed: bool,
    comptime bits: u4,
    comptime luma: usize,
    lut: *const [if (luma == 0) 1 else 2][1 << bits]Code,
    bytes: []const u8,
    differences: []i16,
    scratch: ?[]i16,
) bool {
    const amplitude = if (luma == 0) 14 else 15;
    const period = if (luma == 0) 1 else luma + 2;
    const Tables = @TypeOf(lut);
    // Reduced CR2 lends its empty output buffer. A dense range that
    // outgrows its share falls back to the normal serial scan.
    const parts = 32;
    const overlap = 512;
    if (differences.len < 1024 * 1024 or bytes.len < 4 * parts * overlap) return false;
    const allocator = std.heap.page_allocator;
    const storage = scratch orelse pages.buffer(allocator, i16, 2 * differences.len) catch return false;
    defer if (scratch == null) pages.discard(allocator, storage);
    const capacity = storage.len / parts;
    const Chunk = struct {
        start: usize,
        prefix: []const u8,
        body: []const u8,
        codes: Tables,
        phase: usize = 0,
        deltas: []i16,
        entry: Scan = undefined,
        exit: Scan = undefined,
        dst: []i16 = undefined,
        ready: bool = false,

        inline fn next(scan: *Scan, tables: Tables, index: usize) !i32 {
            const chroma = luma != 0 and index % period >= luma;
            return scan.difference(stuffed, bits, amplitude, &tables[@intFromBool(chroma)]);
        }

        fn alignScan(scan: *Scan, input: []const u8, tables: Tables, offset: usize, dest: ?[]i16) !usize {
            scan.rest = input;
            var n: usize = 0;
            while (true) {
                try scan.fill(stuffed, @as(u6, bits) + amplitude);
                if (scan.available < @as(u6, bits) + amplitude) break;
                const diff = next(scan, tables, offset + n) catch |err| {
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
                const prefix_count = alignScan(&scan, part.prefix, part.codes, 0, null) catch continue;
                part.phase = prefix_count % period;
                part.entry = scan;
                scan.rest = part.body;
                var n: usize = 0;
                while (scan.rest.len >= 4 and n < part.deltas.len) : (n += 1) {
                    part.deltas[n] = @intCast(next(&scan, part.codes, part.phase + n) catch continue :ranges);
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
    var left = differences;
    var state = Scan{ .rest = &.{} };
    for (&chunks) |*part| {
        if (!part.ready) return false;
        const prefix = bytes[part.start - state.rest.len .. part.start + part.prefix.len];
        const n = Chunk.alignScan(&state, prefix, lut, differences.len - left.len, left) catch return false;
        left = left[n..];
        if ((differences.len - left.len) % period != part.phase) return false;
        if (state.buffer != part.entry.buffer or state.available != part.entry.available or left.len < part.deltas.len) return false;
        part.dst = left[0..part.deltas.len];
        left = left[part.deltas.len..];
        state = part.exit;
    }
    for (left, differences.len - left.len..) |*d, i| d.* = @intCast(Chunk.next(&state, lut, i) catch return false);
    state.finish() catch return false;
    strips(&chunks, parts, parts, Chunk.copy);
    return true;
}

fn predictRows(comptime layout: Layout, comptime channels: usize, width: usize, pixels: []u16) !void {
    const stuffed = layout == .jpeg;
    const strips = @import("develop.zig").strips;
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

test "reduced CR2 ranges must agree on the next component even at identical bit positions" {
    // 00100000 occupies a byte in either table, but gives -95 for
    // luma (0 + 7 bits) and +32 for chroma (00 + 6 bits).
    const y = Code.init(1, 7);
    const c = Code.init(2, 6);
    const tables = [2][4]Code{ .{ y, y, .{}, .{} }, .{ c, .{}, .{}, .{} } };
    const size = 32 * 6 * 5500;
    const bytes = try std.testing.allocator.alloc(u8, size + 36);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 0x20);
    const deltas = try std.testing.allocator.alloc(i16, bytes.len);
    defer std.testing.allocator.free(deltas);

    try std.testing.expect(scanDeltas(true, 2, 4, &tables, bytes[0..size], deltas[0..size], null));
    for (deltas[0..size], 0..) |d, i| {
        if (d != (if (i % 6 < 4) @as(i16, -95) else 32)) return error.WrongDifference;
    }
    // Moving each boundary one byte later gives a false bit match.
    // The caller must keep decoding serially in this case.
    try std.testing.expect(!scanDeltas(true, 2, 4, &tables, bytes, deltas, null));
}
