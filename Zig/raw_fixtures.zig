//! Patterned sensor strips for end-to-end export checks.
const std = @import("std");
const dng = @import("dng_warp.zig");
const gr3 = @import("gr3_dng.zig");

pub fn mosaicDng(q3: bool) ![]u8 {
    // The zero code retains the left predictor. In a band of rows a
    // single category-12 difference darkens one Bayer phase to its right.
    const mosaic = @import("q3_mosaic.zig");
    const count: usize = if (q3) mosaic.sensor_width * mosaic.sensor_height else gr3.sensor_width * gr3.sensor_height;
    const offset: usize = if (q3) 1376 else 680;
    const payload = count / 8 + (if (q3) @as(usize, 0) else 8 * gr3.sensor_height) + 2 * 1200 + @as(usize, if (q3) 66 else 72) + 2;
    const data = try std.testing.allocator.alloc(u8, offset + payload);
    errdefer std.testing.allocator.free(data);
    @memset(data, 0);
    if (q3) {
        // Extend the calibration fixture with EXIF ISO and move the raw
        // IFD past it to make room for the five strip tags.
        data[0..1092].* = dng.q3CalibrationFixture();
        std.mem.writeInt(u32, data[298..302], 1112, .little);
        data[1112] = 21;
        @memcpy(data[1114..1150], data[682..718]);
        dng.field(data, 1150, .little, 258, 3, 1, 14);
        dng.field(data, 1162, .little, 259, 3, 1, 7);
        @memcpy(data[1174..1186], data[718..730]);
        dng.field(data, 1186, .little, 273, 4, 1, @intCast(offset));
        @memcpy(data[1198..1210], data[730..742]);
        dng.field(data, 1210, .little, 278, 4, 1, mosaic.sensor_height);
        dng.field(data, 1222, .little, 279, 4, 1, @intCast(payload));
        @memcpy(data[1234..1366], data[742..874]);
        data[520] = 13;
        @memmove(data[582..678], data[570..666]);
        @memset(data[678..682], 0);
        dng.field(data, 570, .little, 34665, 4, 1, 1092);
        data[1092] = 1;
        dng.field(data, 1094, .little, 34855, 3, 1, 1600);
    } else {
        data[0..660].* = gr3.fixture();
        data[54] = 6;
        dng.field(data, 250, .little, 273, 4, 1, @intCast(offset));
        dng.field(data, 286, .little, 279, 4, 1, @intCast(payload));
        // Make room for the EXIF directory with the ISO.
        data[8] += 1;
        @memmove(data[82..166], data[70..154]);
        dng.field(data, 70, .little, 34665, 4, 1, 660);
        @memset(data[656..680], 0);
        data[660] = 1;
        dng.field(data, 662, .little, 34855, 3, 1, 200);
    }
    const jpeg = data[offset..];
    _ = try std.fmt.hexToBytes(jpeg, if (q3) "ffd8ffc3000e0e18c812a002001100011100ffc4002200" else "ffd8ffc3000e0e0fe00bf002001100011100ffc4002200");
    jpeg[23] = 1;
    jpeg[27] = 14;
    for (jpeg[39..54], 0..) |*code, i| code.* = @intCast(i);
    _ = try std.fmt.hexToBytes(jpeg[54..], if (q3) "ffda000a0200000100010000" else "ffe000040000ffda000a0200000100010000");
    const width: usize = if (q3) mosaic.sensor_width else gr3.sensor_width;
    const scan = jpeg[if (q3) @as(usize, 66) else 72..];
    for (0..1200) |i| {
        const pos = (600 + i) * (width / 8 + (if (q3) @as(usize, 0) else 8)) + 128 + i / 8 + 2 * i;
        // Prefix 11011 followed by 12 bits for -3500, then zero codes.
        @memcpy(scan[pos..][0..3], "\xd9\x29\x80");
    }
    if (!q3) {
        // Two category-12 drops per phase bring the masked right
        // strip to 64. The dark band already lowered one phase.
        for (0..gr3.sensor_height) |y| {
            const pos = y * (width / 8 + 8) + width / 8 - 4 + 2 * @as(usize, @min(1200, (y + 1) -| 600));
            @memcpy(scan[pos..][0..9], if (y >= 600 and y < 1800)
                "\xdb\x7a\xec\x07\xf6\xde\xbb\x01\xf0"
            else
                "\xd8\x0f\xec\x07\xf6\x03\xfb\x01\xf0");
        }
    }
    @memcpy(jpeg[payload - 2 ..], "\xff\xd9");
    return data;
}

pub fn arw() ![]u8 {
    const sony = @import("arw2_input.zig");
    const data = try std.testing.allocator.alloc(u8, 768 + sony.strip_size);
    @memset(data, 0);
    data[0..416].* = sony.fixture();
    // Extend the mosaic directory with the lateral CA knots.
    dng.field(data, 58, .little, 330, 4, 1, 416);
    @memcpy(data[416..658], data[128..370]);
    data[416] = 22;
    dng.field(data, 550, .little, 273, 4, 1, 768);
    dng.field(data, 658, .little, 0x7034, 3, 1, 1);
    dng.field(data, 670, .little, 0x7035, 8, 33, 688);
    data[688] = 32;
    std.mem.writeInt(u16, data[398..400], 1500, .little);
    // Alternating phase packets with a row ramp and a vertical step.
    for (0..sony.strip_size / 16) |i| {
        const y = i * 16 / sony.sensor_width;
        const x = i * 16 % sony.sensor_width;
        const code: u32 = @intCast(480 + y / 16 + (i % 2) * 70 + (x / 4608) * 130);
        std.mem.writeInt(u32, data[768 + i * 16 ..][0..4], code | (code << 11) | (1 << 26), .little);
    }
    return data;
}

pub fn nef() ![]u8 {
    const sensor = @import("zr_frame.zig");
    const size = sensor.width * sensor.height * 6 / 8 + 1200 * 5;
    const data = try std.testing.allocator.alloc(u8, 1600 + size);
    @memset(data[0..1600], 0);
    data[0..1224].* = dng.zrFixture();
    // Move both directories past NEFInfo to add EXIF and the strip.
    std.mem.writeInt(u32, data[4..8], 1440, .little);
    @memcpy(data[1440..1490], data[8..58]);
    data[1440] = 5;
    dng.field(data, 1490, .little, 34665, 4, 1, 1512);
    data[1512] = 1;
    dng.field(data, 1514, .little, 34855, 3, 1, 100);
    std.mem.writeInt(u32, data[80..84], 1232, .little);
    @memcpy(data[1232..1306], data[120..194]);
    @memcpy(data[1318..1330], data[194..206]);
    @memcpy(data[1366..1402], data[206..242]);
    data[1232] = 14;
    dng.field(data, 1306, .little, 273, 4, 1, 1600);
    dng.field(data, 1330, .little, 278, 4, 1, sensor.height);
    dng.field(data, 1342, .little, 279, 4, 1, size);
    dng.field(data, 1354, .little, 284, 3, 1, 1);
    const info = data[258..1224];
    @memmove(info[160..394], info[80..314]);
    info[8] = 9;
    for (0..5) |i| {
        const offset = info[18 + i * 12 ..][0..4];
        std.mem.writeInt(u32, offset, std.mem.readInt(u32, offset, .little) + 80, .little);
    }
    @memmove(info[82..106], info[46..70]);
    @memmove(info[34..58], info[22..46]);
    dng.field(info, 22, .little, 6, 7, 116, 400);
    dng.field(info, 58, .little, 9, 7, 36, 516);
    dng.field(info, 70, .little, 10, 7, 14, 552);
    dng.field(info, 106, .little, 14, 7, 52, 566);
    @memset(info[118..122], 0);
    const vignette = info[400..516];
    @memcpy(vignette[0..6], "0100\x01\x01");
    dng.zrPair(vignette, 8, 88474, 4096);
    vignette[16] = 8;
    for (0..9) |i| dng.zrPair(vignette, 20 + 8 * i, @intFromBool(i == 8), 1);
    dng.zrPair(vignette, 96, 1, 1);
    @memcpy(info[552..556], "0100");
    for ([_]i32{ 10, 8, 5, 5 }, 0..) |gain, i| {
        dng.zrPair(info, 516 + 8 * i, gain, 5);
        std.mem.writeInt(u16, info[556 + 2 * i ..][0..2], 1008, .little);
    }
    @memcpy(info[566..582], "0100F0\x00\x08\x00\x08\x00\x08\x00\x08\x22\x00");
    // Four 6-bit zero differences per group. Replace a group with
    // four 16-bit differences in the upper right part of the frame.
    var strip = data[1600..];
    for (0..sensor.height) |y| {
        for (0..sensor.width / 4) |x| {
            if (y >= 600 and y < 1800 and x == 900 + y / 8) {
                @memcpy(strip[0..8], "\xec\x00\xee\x00\xec\x00\xee\x00");
                strip = strip[8..];
            } else {
                @memcpy(strip[0..3], "\xfb\xef\xbe");
                strip = strip[3..];
            }
        }
    }
    return data;
}

pub fn linearDng() ![]u8 {
    const size = 1008 * 1008 * 3 / 8 + 39 + 3 * 23 + 14 + 3 + 2;
    const data = try std.testing.allocator.alloc(u8, 3548 + 48 * size);
    errdefer std.testing.allocator.free(data);
    data[0..3548].* = @import("iphone_dng.zig").fixture(@import("dcp_neutral.zig").iphone_models[0]);
    // Identical identity matrices and an As Shot white near 1670 K.
    for (0..18) |i| std.mem.writeInt(u32, data[512 + i * 8 ..][0..4], @intFromBool(i % 9 % 4 == 0), .big);
    for ([_]u32{ 3605, 5052, 1, 1, 3605, 291 }, 0..) |n, i|
        std.mem.writeInt(u32, data[656 + i * 4 ..][0..4], n, .big);
    for (0..48) |i| {
        const start = 3548 + i * size;
        std.mem.writeInt(u32, data[2780 + i * 4 ..][0..4], @intCast(start), .big);
        std.mem.writeInt(u32, data[2972 + i * 4 ..][0..4], size, .big);
        const tile = data[start..][0..size];
        @memset(tile, 0);
        _ = try std.fmt.hexToBytes(tile, "ffd8ffe000104a46494600010201004800480000ffc300110a03f003f003001100011100021100");
        for (0..3) |c| {
            const table = tile[39 + c * 23 ..][0..23];
            @memcpy(table[0..7], "\xff\xc4\x00\x15\x00\x01\x01");
            table[4] = @intCast(c);
            table[22] = 7;
        }
        @memcpy(tile[108..122], "\xff\xda\x00\x0c\x03\x00\x00\x01\x10\x02\x20\x07\x00\x00");
        // A different first RGB triplet in each tile, then predictor 7.
        const red: u32 = @intCast(0x100 + i);
        std.mem.writeInt(u32, tile[122..126], (red << 23) | (0x137 << 14) | (0x103 << 5), .big);
        @memcpy(tile[size - 2 ..], "\xff\xd9");
    }
    return data;
}

/// A small photo with the noise of a high ISO, and the light behind it. Its
/// lamp clips where asked. No camera wrote it, so it has no profile either.
pub const Noisy = struct {
    pub const w = 192;
    pub const h = 160;
    pub const black = 512;
    pub const white = 15512;
    pub const model = @import("raw_noise.zig").Model{ .a = .{ 0.0024, 0.0022, 0.0026 }, .b = .{ 9e-6, 8e-6, 1e-5 } };
    const start = 512;

    bytes: [start + 2 * w * h]u8 align(8) = @splat(0),
    truth: [w * h]f64 = undefined,

    pub fn init(lamp: bool) !*Noisy {
        const self = try std.testing.allocator.create(Noisy);
        self.* = .{};
        const data = &self.bytes;
        @memcpy(data[0..8], "II*\x00\x08\x00\x00\x00");
        const fields = [_][4]u32{
            .{ 256, 4, 1, w },         .{ 257, 4, 1, h },            .{ 258, 3, 1, 16 },           .{ 259, 3, 1, 1 },
            .{ 262, 3, 1, 32803 },     .{ 273, 4, 1, start },        .{ 277, 3, 1, 1 },            .{ 278, 4, 1, h },
            .{ 279, 4, 1, 2 * w * h }, .{ 33421, 3, 2, 0x00020002 }, .{ 33422, 1, 4, 0x02010100 }, .{ 50706, 1, 4, 0x00000401 },
            .{ 50714, 3, 1, black },   .{ 50717, 3, 1, white },      .{ 50721, 10, 9, 300 },       .{ 50728, 5, 3, 372 },
            .{ 50778, 3, 1, 21 },
        };
        data[8] = fields.len;
        for (fields, 0..) |f, i| dng.field(data, 10 + 12 * i, .little, @intCast(f[0]), @intCast(f[1]), f[2], f[3]);
        for (0..9) |i| {
            data[300 + 8 * i] = @intFromBool(i % 4 == 0);
            data[304 + 8 * i] = 1;
        }
        // Green is twice as strong as red and half again as strong as blue.
        for ([3][2]u8{ .{ 1, 2 }, .{ 1, 1 }, .{ 2, 3 } }, 0..) |ratio, i| {
            data[372 + 8 * i] = ratio[0];
            data[376 + 8 * i] = ratio[1];
        }
        const span: f64 = white - black;
        var gen = std.Random.DefaultPrng.init(161);
        for (&self.truth, 0..) |*truth, i| {
            const x = i % w;
            const y = i / w;
            const c = x % 2 + y % 2;
            // Steps from dark to bright beside a slope.
            const level: f64 = if (y < h / 2) 0.04 * @as(f64, @floatFromInt(1 + x / 24)) else 0.02 + 0.3 * @as(f64, @floatFromInt(x)) / w;
            const inside = lamp and x >= 120 and x < 160 and y >= 110 and y < 140;
            const strength = [_]f64{ 0.5, 1, 2.0 / 3.0 };
            truth.* = strength[c] * if (inside) 1.6 else level;
            const sigma = @sqrt(model.a[c] * truth.* + model.b[c]);
            const code = black + span * std.math.clamp(truth.* + sigma * gen.random().floatNorm(f64), -0.03, 1);
            std.mem.writeInt(u16, data[start + 2 * i ..][0..2], @intFromFloat(@round(code)), .little);
        }
        return self;
    }

    pub fn deinit(self: *Noisy) void {
        std.testing.allocator.destroy(self);
    }
};
