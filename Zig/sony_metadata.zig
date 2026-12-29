//! Sony SR2Private, addressed by DNGPrivateData in older ARW files.
//! ExifTool Sony tag tables, SR2Private and SR2SubIFD. All offsets
//! in the unpacked directory are relative to the original TIFF header.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const Ifd = tiff.Ifd;

// The file supplies its own initial word. The sequence runs in big
// endian words even though the enclosed directory is little endian.
fn unpack(bytes: []u8, initial: u32) void {
    var words: [127]u32 = undefined;
    var state = initial;
    for (words[0..4]) |*word| {
        state = state *% 48828125 +% 1;
        word.* = state;
    }
    words[3] = (words[3] << 1) | ((words[0] ^ words[2]) >> 31);
    for (4..words.len) |i| {
        const hi = words[i - 4] ^ words[i - 2];
        const lo = words[i - 3] ^ words[i - 1];
        words[i] = (hi << 1) | (lo >> 31);
    }
    for (0..bytes.len / 4) |i| {
        const word = &words[i % words.len];
        word.* ^= words[(i + 64) % words.len];
        const dst = bytes[4 * i ..][0..4];
        std.mem.writeInt(u32, dst, std.mem.readInt(u32, dst, .big) ^ word.*, .big);
    }
}

pub fn directory(root: Ifd, scratch: *[16384]u8) !Ifd {
    const offset = tiff.word(try root.read(50740, 1, 4), .little);
    const outer = try Ifd.init(root.data, .little, offset);
    const start = tiff.word(try outer.read(0x7200, 4, 1), .little);
    const size = tiff.word(try outer.read(0x7201, 4, 1), .little);
    const seed = tiff.word(try outer.read(0x7221, 7, 4), .little);
    const block = try tiff.region(root.data, start, size);
    // Only the leading directory and its calibration data are needed.
    const data = scratch[12..][0..@min(block.len & ~@as(usize, 3), scratch.len - 12)];
    @memcpy(data, block[0..data.len]);
    unpack(data, seed);
    // SR2 stores the first value immediately after the last entry. Make
    // room for the four-byte next-directory field expected by TIFF.
    if (data.len < 2) return error.InvalidDirectory;
    const end = 2 + 12 * @as(usize, tiff.short(data, .little));
    if (end > data.len) return error.InvalidDirectory;
    std.mem.copyForwards(u8, scratch[8..], data[0..end]);
    @memset(scratch[8 + end ..][0..4], 0);
    const inner = try Ifd.init(scratch[0 .. 12 + data.len], .little, 8);
    for (inner.rows, 0..) |*row, i| {
        switch (tiff.short(row, .little)) {
            0x7310, 0x7313, 0x7800, 0x7820, 0x7822, 0x787f => {},
            else => continue,
        }
        // A single SHORT white level lives in the entry itself.
        if (tiff.short(row, .little) == 0x787f and tiff.word(row[4..], .little) == 1) continue;
        const absolute = tiff.word(row[8..], .little);
        if (absolute < start or absolute - start >= data.len) return error.InvalidOffset;
        std.mem.writeInt(u32, scratch[18 + 12 * i ..][0..4], absolute - start + 12, .little);
    }
    return inner;
}

test "Sony calibration cannot borrow data outside the private block" {
    var bytes: [128]u8 = @splat(0);
    bytes[8] = 1;
    tiff.field(&bytes, 10, .little, 50740, 1, 4, 22);
    bytes[22] = 3;
    tiff.field(&bytes, 24, .little, 0x7200, 4, 1, 64);
    tiff.field(&bytes, 36, .little, 0x7201, 4, 1, 40);
    tiff.field(&bytes, 48, .little, 0x7221, 7, 4, 1234);
    bytes[64] = 1;
    tiff.field(&bytes, 66, .little, 0x7313, 8, 4, 100);
    unpack(bytes[64..104], 1234);
    var scratch: [16384]u8 = undefined;
    const root = try Ifd.init(&bytes, .little, 8);
    const private = try directory(root, &scratch);
    try std.testing.expectError(error.InvalidOffset, private.read(0x7313, 8, 4));
    unpack(bytes[64..104], 1234);
    tiff.field(&bytes, 66, .little, 0x7313, 8, 4, 78);
    bytes[78] = 11;
    unpack(bytes[64..104], 1234);
    const packed_dir = try directory(root, &scratch);
    try std.testing.expectEqual(11, (try packed_dir.read(0x7313, 8, 4))[0]);
    bytes[44] = 65;
    try std.testing.expectError(error.InvalidOffset, directory(root, &scratch));
}

const wb = @import("dcp_neutral.zig");
const matrix = @import("perspective.zig");
const Matrix = [9]f64;

fn gains(dir: Ifd, tag: u16) ![3]f64 {
    const bytes = try dir.read(tag, 8, 3);
    var values: [3]f64 = undefined;
    for (&values, 0..) |*v, i| {
        const value = std.mem.readInt(i16, bytes[i * 2 ..][0..2], .little);
        if (value <= 0) return error.InvalidNeutral;
        v.* = @floatFromInt(value);
    }
    return .{ values[1] / values[0], 1, values[1] / values[2] };
}

// Convert the balanced camera transform to a pair of XYZ-to-sensor
// matrices for the same Bradford path used by DNG and its white sliders.
fn calibration(balanced: Matrix, neutral: [3]f64, white: [3]f64) !Matrix {
    const cones = wb.bradford_matrix;
    const target = wb.multiply(cones, .{ 0.9642956764295676, 1, 0.8251046025104602 });
    const source = wb.multiply(cones, white);
    var result: Matrix = undefined;
    for (0..3) |col| {
        var unit: [3]f64 = @splat(0);
        unit[col] = 1;
        var cone = wb.multiply(cones, unit);
        for (&cone, source, target) |*c, a, b| c.* *= b / a;
        const response = wb.multiply(balanced, try wb.solveLinear(cones, cone));
        for (response, neutral, 0..) |value, gain, row| result[row * 3 + col] = value * gain;
    }
    return result;
}

pub fn profile(dir: Ifd, model: []const u8) !@import("dcp.zig").Profile {
    const bytes = try dir.read(0x7800, 8, 9);
    var colour: Matrix = undefined;
    for (&colour, 0..) |*v, i| v.* = @floatFromInt(std.mem.readInt(i16, bytes[2 * i ..][0..2], .little));
    for (0..3) |row| {
        const values = colour[3 * row ..][0..3];
        const sum = values[0] + values[1] + values[2];
        if (sum <= 0) return error.InvalidMatrix;
        for (values) |*v| v.* /= sum;
    }
    const adjustment = @import("camera_profiles.zig").sony.get(model);
    if (adjustment) |tune| {
        // Scale differences from luminance, keeping white and the grey axis.
        for (0..3) |i| {
            const y = 0.2225 * colour[i] + 0.7169 * colour[3 + i] + 0.0606 * colour[6 + i];
            for (0..3) |row| {
                const c = &colour[3 * row + i];
                c.* = y + tune.chroma * (c.* - y);
            }
        }
    }
    // Provisional target space for 0x7800. No illuminant is specified.
    const rgb: Matrix = @bitCast(@import("gamut.zig").srgb);
    const balanced = matrix.product(matrix.inverse(colour) orelse return error.InvalidMatrix, matrix.product(rgb, @import("dcp_matrix.zig").prophoto));
    return .{
        .matrix1 = try calibration(balanced, try gains(dir, 0x7822), .{ 1.09850, 1, 0.35585 }),
        .matrix2 = try calibration(balanced, try gains(dir, 0x7820), .{ 0.95047, 1, 1.08883 }),
        .exposure_offset = if (adjustment) |tune| tune.exposure_ev else 0,
        .illuminant1 = 17,
        .illuminant2 = 21,
    };
}
