//! Canon CR2 mRAW (4:2:0) and sRAW (4:2:2).
//! The JPEG row, the vertical slice and the image row have different lengths.
const std = @import("std");
const jpeg = @import("lossless_jpeg.zig");
const tiff = @import("dng_warp.zig");
const Pixel = [3]u16;

pub const Size = enum {
    medium,
    small,

    pub fn width(self: Size) u16 {
        return if (self == .medium) 5040 else 3360;
    }

    pub fn height(self: Size) u16 {
        return if (self == .medium) 3360 else 2240;
    }

    pub fn slices(self: Size) u16 {
        return if (self == .medium) 8 else 5;
    }

    pub fn sliceSamples(self: Size) u16 {
        return if (self == .medium) 1890 else 1344;
    }
};

pub const Levels = struct {
    gains: [3]u16 = @splat(1024),
    black: i32 = 0,
    quarter_chroma: bool = false,
};

pub const Reduced = struct {
    size: Size,
    gains: [3]u16,

    pub fn init(size: Size, colour: *const [3184]u8) !Reduced {
        // ColorData v13 stores a second RGGB group for reduced RAW.
        // Undo the chroma balance and the common green scale in Q10.
        const gains = try inverseGains(colour, 128);
        return .{ .size = size, .gains = gains };
    }

    // Preserve the native codes above nominal white for sample comparisons.
    pub fn decode(self: Reduced, allocator: std.mem.Allocator, payload: []const u8) ![]Pixel {
        const pixels = try allocator.alloc(Pixel, @as(usize, self.size.width()) * self.size.height());
        errdefer allocator.free(pixels);
        switch (self.size) {
            inline else => |size| try unpack(if (size == .medium) 2 else 1, size.width(), size.height(), size.width() / size.slices(), size.slices() - 1, payload, pixels),
        }
        convert(pixels, self.size.width(), self.size == .medium, .{ .gains = self.gains });
        return pixels;
    }

    pub fn cameraFrame(self: Reduced, allocator: std.mem.Allocator, payload: []const u8) ![]Pixel {
        const pixels = try self.decode(allocator, payload);
        scale(pixels);
        return pixels;
    }
};

pub fn inverseGains(colour: []const u8, offset: usize) ![3]u16 {
    if (colour.len < 2 * (offset + 4)) return error.InvalidNeutral;
    var inverse: [4]u32 = undefined;
    for (&inverse, offset..) |*value, i| {
        value.* = tiff.short(colour[i * 2 ..], .little);
        if (value.* == 0 or value.* > 4096) return error.InvalidNeutral;
    }
    if (inverse[1] != inverse[2]) return error.InvalidNeutral;
    var gains: [3]u16 = undefined;
    for (&gains, [_]usize{ 0, 1, 3 }) |*gain, i| {
        gain.* = @intCast(inverse[i] * inverse[1] >> 10);
        if (gain.* == 0) return error.InvalidNeutral;
    }
    return gains;
}

pub fn cameraPixels(input: @import("cr2_ifd.zig").General, pixels: []Pixel) !void {
    if (input.payload.len < 107) return error.DamagedFile;
    switch (input.payload[83]) {
        inline 0x21, 0x22 => |sampling| {
            const v = sampling - 0x20;
            try unpack(v, input.stride, input.rows, input.regular, input.count, input.payload, pixels);
            convert(pixels, input.stride, v == 2, input.reduced);
        },
        else => return error.UnsupportedJpeg,
    }
    scale(pixels);
}

fn scale(pixels: []Pixel) void {
    for (pixels) |*pixel| {
        for (pixel) |*v| v.* = @intCast(@min(65535, @as(u32, v.*) * 65535 / 16383));
    }
}

const start = "\xff\xd8\xff\xc4\x00\x44\x00";
const sof = "\xff\xc3\x00\x11\x0f";
const scan = "\x00\x02\x11\x00\x03\x11\x00\xff\xda\x00\x0c\x03\x01\x00\x02\x10\x03\x10\x01\x00\x00";

pub fn scanWidth(vertical: usize, w: usize, h: usize, payload: []const u8) !usize {
    if (payload.len < 107) return error.DamagedFile;
    const columns: usize = tiff.short(payload[79..], .big);
    const rows: usize = tiff.short(payload[77..], .big);
    if (columns == 0 or columns % 2 != 0 or columns * rows != w * h or h % vertical != 0) return error.InvalidDimensions;
    if (!std.mem.startsWith(u8, payload, start) or payload[39] != 1 or
        !std.mem.eql(u8, payload[72..77], sof) or
        payload[81] != 3 or payload[82] != 1 or
        payload[83] != 0x20 + vertical or !std.mem.eql(u8, payload[84..105], scan) or
        !std.mem.endsWith(u8, payload, "\xff\xd9")) return error.UnsupportedJpeg;

    return columns;
}

fn unpack(comptime vertical: usize, w: usize, h: usize, regular: usize, count_regular: usize, payload: []const u8, pixels: []Pixel) !void {
    const columns = try scanWidth(vertical, w, h, payload);
    if (regular % 2 != 0 or count_regular * regular >= w or pixels.len != w * h) return error.InvalidDimensions;
    var tables: [2][1 << 15]jpeg.Code = undefined;
    try jpeg.table(15, 15, payload[7..39], &tables[0]);
    try jpeg.table(15, 15, payload[40..72], &tables[1]);
    const entropy = payload[105 .. payload.len - 2];
    // Each group has two or four Y differences and one of each chroma.
    const count = pixels.len + pixels.len / vertical;
    const allocator = std.heap.page_allocator;
    const scratch = if (count >= 1024 * 1024) allocator.alloc(i16, count) catch null else null;
    if (scratch) |differences| {
        defer allocator.free(differences);
        // The output is untouched by prediction until all ranges join.
        const work: []i16 = @ptrCast(pixels);
        if (jpeg.scanDeltas(true, 15, 2 * vertical, &tables, entropy, differences, work)) {
            var rest: []const i16 = differences;
            return readSlices(vertical, &rest, &tables, pixels, w, h, regular, count_regular, columns / 2);
        }
    }
    var reader = jpeg.Scan{ .rest = entropy };
    try readSlices(vertical, &reader, &tables, pixels, w, h, regular, count_regular, columns / 2);
    try reader.finish();
}

inline fn sample(reader: anytype, lut: *const [1 << 15]jpeg.Code, prediction: u16) !u16 {
    const delta: i32 = if (@TypeOf(reader) == *jpeg.Scan) try reader.difference(true, 15, 15, lut) else blk: {
        const d = reader.*[0];
        reader.* = reader.*[1..];
        break :blk d;
    };
    const value = prediction + delta;
    if (value < 0 or value >= 1 << 15) return error.InvalidSample;
    return @intCast(value);
}

fn readSlices(comptime v: usize, reader: anytype, tables: *const [2][1 << 15]jpeg.Code, pixels: []Pixel, w: usize, h: usize, regular: usize, count_regular: usize, groups: usize) !void {
    // All luma values in a group form a single predictor chain. Only the
    // first Y, Cb and Cr of each JPEG row predict the next row's start.
    var first: Pixel = @splat(16384);
    var prior = first;
    var remaining: usize = 0;
    for (0..count_regular + 1) |s| {
        const slice = if (s == count_regular) w - s * regular else regular;
        for (0..h / v) |row| {
            for (0..slice / 2) |col| {
                const base = row * v * w + s * regular + 2 * col;
                if (remaining == 0) prior = first;
                inline for (0..2 * v) |i| {
                    prior[0] = try sample(reader, &tables[0], prior[0]);
                    pixels[base + i / 2 * w + i % 2] = .{ prior[0], 16384, 16384 };
                }
                for (1..3) |c| {
                    prior[c] = try sample(reader, &tables[1], prior[c]);
                    pixels[base][c] = prior[c];
                }
                if (remaining == 0) {
                    first = pixels[base];
                    remaining = groups;
                }
                remaining -= 1;
            }
        }
    }
}

fn average(out: *Pixel, a: Pixel, b: Pixel) void {
    for (1..3) |c| out[c] = (a[c] + b[c] + 1) >> 1;
}

// Interpolate across slice boundaries. Complete the vertical pass before
// replacing any source chroma with camera RGB. Replicate the last sites.
fn convert(pixels: []Pixel, width: usize, vertical: bool, levels: Levels) void {
    const height = pixels.len / width;
    const Rows = struct {
        pixels: []Pixel,
        width: usize,
        levels: Levels,

        fn fill(job: *const @This(), first: usize, end: usize) void {
            const w = job.width;
            for (first..end) |y| {
                for (0..w / 2) |x| {
                    const i = 2 * (y * w + x);
                    average(&job.pixels[i + w], job.pixels[i], job.pixels[if (i + 2 * w < job.pixels.len) i + 2 * w else i]);
                }
            }
        }

        fn colour(job: *const @This(), first: usize, end: usize) void {
            for (first..end) |y| convertRow(job.pixels[y * job.width ..][0..job.width], job.levels);
        }
    };
    const job = Rows{ .pixels = pixels, .width = width, .levels = levels };
    const develop = @import("develop.zig");
    if (vertical) develop.strips(&job, height / 2, develop.stripCount(width, height / 2), Rows.fill);
    develop.strips(&job, height, develop.stripCount(width, height), Rows.colour);
}

fn convertRow(row: []Pixel, levels: Levels) void {
    const width = row.len;
    for (0..width / 2) |x| {
        const i = 2 * x;
        average(&row[i + 1], row[i], row[if (i + 2 < width) i + 2 else i]);
    }
    for (row) |*pixel| {
        const luma: i32 = pixel[0];
        const cb = @as(i32, pixel[1]) - 16384;
        const cr = @as(i32, pixel[2]) - 16384;
        // Canon reduced YCbCr, as documented by Laurent Clévy in
        // Understanding What is Stored in a Canon RAW .CR2 File (sRAW).
        // Cb = B - Y and Cr = R - Y. Green removes 0.19 Cb and
        // 0.5 Cr in Q12. The stored channel gain has unity at 1024.
        // Cross-checked against LibRaw canon_sraw_load_raw and decoded RGB.
        // ColorData 6 and 7 instead carry quarter-scale JFIF chroma
        // differences (JFIF 1.02, p. 4). Combine the factor of four here.
        const rgb: [3]i32 = if (levels.quarter_chroma) .{
            luma + @divFloor(5608 * cr, 1000),
            luma - @divFloor(1377 * cb + 2857 * cr, 1000),
            luma + @divFloor(7088 * cb, 1000),
        } else .{
            luma + cr,
            @divFloor(4096 * luma - 778 * cb - 2048 * cr, 4096),
            luma + cb,
        };
        for (pixel, rgb, levels.gains) |*out, code, gain|
            out.* = @intCast(std.math.clamp(((@as(i64, code) - levels.black) * gain) >> 10, 0, 65535));
    }
}

test "CR2 reduced quarter chroma at maximum gain saturates without overflow" {
    var row: [2]Pixel = @splat(.{ 32767, 32767, 16384 });
    const gains = try inverseGains(&.{ 0, 16, 0, 16, 0, 16, 0, 16 }, 0);
    convertRow(&row, .{ .gains = gains, .quarter_chroma = true });
    try std.testing.expectEqual(@as(u16, 65535), row[0][2]);
}

test "CR2 reduced black is removed before the channel gains" {
    var row = [_]Pixel{ .{ 512, 16384, 16384 }, .{ 1024, 16384, 16384 } };
    convertRow(&row, .{ .gains = .{ 512, 1024, 1536 }, .black = 512 });
    try std.testing.expectEqual(Pixel{ 0, 0, 0 }, row[0]);
    try std.testing.expectEqual(Pixel{ 256, 512, 768 }, row[1]);
}

test "5D IV reduced RAW decodes two vertical slices and interpolates before conversion" {
    const header = "ffd8ffc400440000010501010101010101010101000000000102030405060708090a0b0c0d0e0f" ++
        "0100030101010101010101010101010100000102030405060708090a0b0c0d0e0fffc300110f";
    const tail = "00021100031100ffda000c03010002100310010000";
    inline for (.{ 1, 2 }) |v| {
        const hex = header ++ (if (v == 1) "00040004030121" else "00080002030122") ++ tail ++
            (if (v == 1) "ff00e000541ea2b0a4bd450ad53d4561497a8b" else "ff00e00055ea1615ea4c2af5aab0af527f") ++ "ffd9";
        var bytes: [hex.len / 2]u8 = undefined;
        _ = try std.fmt.hexToBytes(&bytes, hex);
        var pixels: [16]Pixel = undefined;
        try unpack(v, 4, 4, 2, 1, &bytes, &pixels);
        for (pixels, 0..) |p, i| {
            const stored = i % 2 == 0 and (i / 4) % v == 0;
            try std.testing.expectEqual(Pixel{ @intCast(i + 2), @intCast(16384 + if (stored) i % 4 else 0), @intCast(16384 - if (stored) i / 4 else 0) }, p);
        }
        convert(&pixels, 4, v == 2, .{});
        try std.testing.expectEqual(Pixel{ 3, 2, 4 }, pixels[1]);
        try std.testing.expectEqual(Pixel{ if (v == 2) 15 else 14, if (v == 2) 17 else 18, 19 }, pixels[15]);
        for (0..bytes.len - 2) |end| {
            var truncated = bytes;
            @memcpy(truncated[end..][0..2], "\xff\xd9");
            if (unpack(v, 4, 4, 2, 1, truncated[0 .. end + 2], &pixels)) |_| return error.ExpectedRejection else |_| {}
        }
        for ([_]usize{ 6, 23, 39, 56, 76, 78, 80, 83, 99, 106 }) |i| {
            var invalid = bytes;
            invalid[i] ^= 1;
            if (unpack(v, 4, 4, 2, 1, &invalid, &pixels)) |_| return error.ExpectedRejection else |_| {}
        }
    }
}

test "Canon quarter-scale reduced chroma restores both colour differences" {
    var row = [_]Pixel{ .{ 4096, 16384 + 250, 16384 - 250 }, .{ 4096, 0, 0 } };
    convertRow(&row, .{ .quarter_chroma = true });
    try std.testing.expectEqual(Pixel{ 2694, 4466, 5868 }, row[0]);
}
