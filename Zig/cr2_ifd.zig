// Canon CR2. Both standard and Dual Pixel files store
// the primary full-resolution mosaic in IFD3, after two preview IFDs.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const reduced_raw = @import("cr2_reduced.zig");
const Ifd = tiff.Ifd;

pub const sensor_width = 6880;
pub const sensor_height = 4544;
pub const slice_width = sensor_width / 2;
pub const left = 136;
pub const top = 42;
pub const active_width = sensor_width - left;
pub const active_height = sensor_height - top;
pub const crop_x = 12;
pub const crop_y = 12;
pub const width = 6720;
pub const height = 4480;
pub const white = 16383;

pub const Input = struct {
    lens_warning: bool = false,
    payload: []const u8,
    neutral: [3]f64,
    iso: u32,
    orientation: u16,
    dual: bool,
    multiple: bool = false,
    reduced: ?reduced_raw.Reduced = null,

    pub fn checkHeader(self: Input) !void {
        if (self.reduced) |r| {
            const scan = try reduced_raw.header(r.size.width(), r.size.height(), self.payload);
            if (try scan.vertical() != @as(usize, if (r.size == .medium) 2 else 1)) return error.InvalidDimensions;
        } else try @import("cr2_jpeg.zig").decode(self.payload, null);
    }

    // The detail filters use the sensor grid or its counterclockwise turn.
    // Apply the remaining turn or reflection after filtering.
    pub fn grid(self: Input) u16 {
        return if (self.orientation >= 5) 8 else 1;
    }

    pub fn dimensions(self: Input) [2]usize {
        const w = if (self.reduced) |r| r.size.width() else width;
        const h = if (self.reduced) |r| r.size.height() else height;
        return if (self.grid() == 8) .{ h, w } else .{ w, h };
    }

    pub fn uprightIso100(self: Input) bool {
        return self.reduced == null and !self.multiple and self.orientation == 1 and self.iso == 100;
    }
};

pub fn canonNotes(exif: Ifd) !Ifd {
    const note = try exif.values(37500, 7);
    const start = @intFromPtr(note.ptr) - @intFromPtr(exif.data.ptr);
    if (note.len < 6) return error.InvalidDirectory;
    return Ifd.canonMakerNote(exif.data[0 .. start + note.len], .little, start);
}

fn balance(color: []const u8, start: usize) ![3]f64 {
    if (color.len < 2 * (start + 4)) return error.InvalidNeutral;
    var response: [4]f64 = undefined;
    for (&response, start..) |*v, i| {
        const gain = tiff.short(color[2 * i ..], .little);
        if (gain == 0) return error.InvalidNeutral;
        v.* = 1 / @as(f64, @floatFromInt(gain));
    }
    const green = (response[1] + response[2]) / 2;
    const neutral = [3]f64{ response[0] / green, 1, response[3] / green };
    for (neutral) |v| if (v < 0.001 or v > 2) return error.InvalidNeutral;
    return neutral;
}

const header = "II*\x00\x10\x00\x00\x00CR\x02\x00";

pub const Photo = union(enum) { five: Input, general: General };

// Reference tools request the measured layout explicitly.
pub fn parse(data: []const u8) !Input {
    return switch (try read(data)) {
        .five => |input| input,
        .general => error.UnsupportedCr2,
    };
}

pub fn inspect(data: []const u8) !Photo {
    return read(data) catch |err| switch (err) {
        error.InvalidHeader, error.UnsupportedCr2, error.UnsupportedJpeg, error.UnsupportedTable, error.ReducedColour, error.MultipleExposure => return err,
        else => return error.DamagedFile,
    };
}

const Mosaic = @import("cr2_jpeg.zig").Mosaic;
const Rotation = @import("raw_rotation.zig").Rotation;

pub const General = struct {
    payload: []const u8,
    mosaic: ?Mosaic,
    baseline: f64 = 0,
    lens_warning: bool = false,
    illumination: []const u8 = &.{},
    row_margin: usize,
    black: ?u16 = null,
    reduced: reduced_raw.Levels,
    neutral: ?[3]f64,
    rotation: Rotation,
    iso: u32,
    stride: usize,
    rows: usize,
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    regular: usize,
    count: usize,
};

fn exposure(maker: Ifd, iso: u32) !f64 {
    const row = maker.find(0x4018) orelse return 0;
    const n = tiff.word(row[4..], .little);
    if (n < 3) return error.DamagedFile;
    const lighting = try maker.read(0x4018, 4, n);
    if (tiff.word(lighting, .little) != lighting.len) return error.DamagedFile;
    return @import("canon_illumination.zig").exposure(lighting, iso);
}

fn illumination(maker: Ifd) ![]const u8 {
    const row = maker.find(0x4015) orelse return &.{};
    const n = tiff.word(row[4..], .little);
    if (n < 4) return error.DamagedFile;
    const lens = try maker.read(0x4015, 7, n);
    const size = tiff.short(lens[2..], .little);
    if (tiff.short(lens, .little) == 0 or (size != 0 and size != n)) return error.DamagedFile;
    return lens;
}

fn colorData(maker: Ifd) ![]const u8 {
    const row = maker.find(0x4001) orelse return error.MissingTag;
    const n = tiff.word(row[4..], .little);
    if (n < 2) return error.InvalidDirectory;
    if (tiff.short(row[2..], .little) == 7) return maker.read(0x4001, 7, n);
    return maker.read(0x4001, 3, n);
}

// Compact ColorData -3 repeats the sensor pedestal twice. A narrow
// masked border can put live pixels inside the usual 20-column sample.
fn compactBlack(colour: []const u8) ?u16 {
    if (colour.len != 5120 or tiff.short(colour, .little) != 0xfffd) return null;
    const words = std.mem.bytesAsSlice(u16, colour);
    const black = words[264];
    if (black == 0 or black > 2048) return null;
    for ([_]usize{ 264, 703 }) |start| {
        for (words[start..][0..4]) |v| if (v != black) return null;
    }
    return black;
}

// Older compacts store GRBG as 32-bit words in WBInfo, with one
// eight-word record per white balance setting.
fn compactBalance(maker: Ifd) ![3]f64 {
    const info = try maker.read(0x29, 1, 2048);
    const shot = try maker.read(4, 3, 34);
    if (tiff.short(shot, .little) != shot.len) return error.InvalidNeutral;
    const index: usize = switch (tiff.short(shot[14..], .little)) {
        0...5 => |n| n,
        15 => 8,
        16 => 9,
        else => return error.InvalidNeutral,
    };
    const g = std.mem.bytesAsSlice(u32, info)[2 + index * 8 ..][0..4];
    for (g) |v| if (v == 0 or v > 65535) return error.InvalidNeutral;
    const rggb = [_]u16{ @intCast(g[1]), @intCast(g[0]), @intCast(g[3]), @intCast(g[2]) };
    return balance(std.mem.asBytes(&rggb), 0);
}

fn asShotGains(colour: []const u8) ![3]f64 {
    if (colour.len < 2) return error.MissingTag;
    const offset: usize = switch (tiff.short(colour, .little)) {
        // Early records lead with their byte length, later ones with a version.
        1164 => 25,
        0xfffc, 0xfffd => 71,
        1...15 => 63,
        else => return error.InvalidNeutral,
    };
    if (colour.len < 2 * (offset + 4)) return error.InvalidNeutral;
    const gains = std.mem.bytesAsSlice(u16, colour)[offset..][0..4];
    // A manual white balance can move the green unit either side of 1024.
    if (gains[1] < 512 or gains[1] > 2048) return error.InvalidNeutral;
    if ((offset != 25 and gains[1] != gains[2]) or @max(gains[0], gains[1], gains[2], gains[3]) > 16383) return error.InvalidNeutral;
    return balance(colour, offset);
}

// In the verified full RAW layouts tag 0xc5e0 is 1 for RGGB and 3
// for GBRG. Start interpolation on a red row even when the crop doesn't.
fn rowMargin(pattern: u32, y: usize, bottom: usize, rows: usize) !usize {
    const margin = switch (pattern) {
        1 => y & 1,
        3 => (y & 1) ^ 1,
        else => return error.UnsupportedCr2,
    };
    if (y < margin or bottom + margin >= rows) return error.UnsupportedCr2;
    return margin;
}

test "CR2 crop keeps red on the correct row in both Bayer patterns" {
    try std.testing.expectEqual(0, try rowMargin(1, 56, 3511, 3516));
    try std.testing.expectEqual(1, try rowMargin(3, 56, 3511, 3516));
    try std.testing.expectEqual(1, try rowMargin(1, 19, 2322, 2328));
    try std.testing.expectEqual(0, try rowMargin(3, 19, 2322, 2328));
    try std.testing.expectError(error.UnsupportedCr2, rowMargin(3, 0, 3515, 3516));
}

fn checkMosaic(scan: Mosaic, stride: usize, rows: usize, regular: usize) !void {
    // A slice must start on the same Bayer phase. Four-component scans
    // can pack two sensor rows in each JPEG row (including Dual Pixel).
    if (regular % 2 != 0) return error.DamagedFile;
    if (scan.stride == stride and scan.rows == rows) return;
    if (scan.components != 4 or scan.stride != 2 * stride or 2 * scan.rows != rows) return error.DamagedFile;
}

test "CR2 slice boundaries and JPEG rows must preserve Bayer pairs" {
    const scan = Mosaic{ .stride = 3516, .rows = 2328, .bits = 12, .components = 2, .dc = "", .entropy = "" };
    try checkMosaic(scan, 3516, 2328, 1758);
    try std.testing.expectError(error.DamagedFile, checkMosaic(scan, 3516, 2328, 1759));
    try std.testing.expectError(error.DamagedFile, checkMosaic(scan, 2328, 3516, 0));
}

fn read(data: []const u8) !Photo {
    if (data.len < 12 or !std.mem.eql(u8, data[0..4], header[0..4]) or
        !std.mem.eql(u8, data[8..12], header[8..12])) return error.InvalidHeader;
    if (data.len < 16) return error.DamagedFile;
    const root = try Ifd.root(data);
    try root.checkCameraNames();
    // The chain identifies the primary even when the header points to
    // the Dual Pixel auxiliary. No payload has to be adjacent to another.
    var raw = root;
    for (0..3) |_| {
        const at = raw.next();
        if (at < 16 or at == root.offset) return error.InvalidOffset;
        raw = try Ifd.init(data, .little, at);
    }
    if (!try raw.matches(259, &.{6})) return error.UnsupportedCr2;
    const aux = raw.next();
    const sensor = tiff.word(data[12..], .little);
    if (sensor == 0 or (sensor != raw.offset and sensor != aux)) return error.DamagedFile;
    const start = try raw.scalar(273);
    const payload = try tiff.region(data, start, try raw.scalar(279));
    if (raw.overlaps(start, payload.len) or root.overlaps(start, payload.len) or
        !std.mem.startsWith(u8, payload, "\xff\xd8") or !std.mem.endsWith(u8, payload, "\xff\xd9")) return error.DamagedFile;
    const exif = try root.exif();
    const maker = try canonNotes(exif);
    const multiple = maker.find(0x4021) != null and tiff.word((try maker.read(0x4021, 4, 5))[4..], .little) != 0;
    const info = try maker.read(0xe0, 3, 17);
    const stride: usize = tiff.short(info[2..], .little);
    const rows: usize = tiff.short(info[4..], .little);
    const x: usize = tiff.short(info[10..], .little);
    const y: usize = tiff.short(info[12..], .little);
    const right: usize = tiff.short(info[14..], .little);
    const bottom: usize = tiff.short(info[16..], .little);
    if (stride == 0 or rows == 0 or x >= right or y >= bottom or right >= stride or bottom >= rows) return error.DamagedFile;
    if (stride > 12288 or rows > 12288 or stride * rows > 64_000_000 or right - x < 31 or bottom - y < 31) return error.UnsupportedCr2;
    for ([_]u16{ 256, 257 }, [_]usize{ stride, rows }) |tag, size| {
        if (raw.find(tag) != null and tiff.short(try raw.read(tag, 3, 1), .little) != size) return error.DamagedFile;
    }
    const colour = try tiff.cameraSetting(colorData(maker)) orelse &.{};
    const neutral = if (colour.len == 0) try tiff.cameraSetting(compactBalance(maker)) else try asShotGains(colour);
    const mode = if (raw.find(0xc6c5) != null) try raw.long(0xc6c5) else 1;
    const iso = try tiff.cameraIso(exif);
    const rotation = try Rotation.canon(root, raw, maker);
    // Only the early, unsliced layout omits the slice record. Later
    // writers declare even a single slice explicitly with a count of zero.
    const slices = try tiff.cameraSetting(raw.read(0xc640, 3, 3));
    if (slices == null and (raw.find(0xc6c5) != null or colour.len < 2 or tiff.short(colour, .little) != 1164 or
        (try tiff.cameraSetting(maker.long(0x10)) orelse 0x80000175) != 0x80000175)) return error.DamagedFile;
    const count: usize = if (slices) |v| tiff.short(v, .little) else 0;
    const span: usize = if (slices) |v| tiff.short(v[2..], .little) else 0;
    const last: usize = if (slices) |v| tiff.short(v[4..], .little) else stride;
    const pattern = if (mode == 1) try raw.long(0xc5e0) else 0;
    const w = right - x + 1;
    const h = bottom - y + 1;

    const lens = illumination(maker) catch null;
    // Calibration changes the processing, never how we read the file.
    if (neutral != null and colour.len == 3184 and tiff.short(colour, .little) == 13 and
        try root.canonModel(maker, "Canon EOS 5D Mark IV", 0x80000349))
    {
        var input = Input{ .lens_warning = lens == null, .payload = payload, .neutral = if (multiple) @splat(1) else neutral.?, .iso = iso, .orientation = rotation.tag(), .dual = aux != 0, .multiple = multiple };
        if (mode == 1 and pattern == 1 and stride == sensor_width and rows == sensor_height and
            x == left + crop_x and y == top + crop_y and w == width and h == height and
            count == 1 and span == slice_width and last == slice_width)
            return .{ .five = input };
        if (mode == 4 and stride == w and rows == h) {
            inline for (.{ reduced_raw.Size.medium, reduced_raw.Size.small }) |size| {
                if (w == size.width() and h == size.height() and count == size.slices() - 1 and
                    span == size.sliceSamples() and last == span)
                {
                    input.reduced = try reduced_raw.Reduced.init(size, colour[0..3184]);
                    return .{ .five = input };
                }
            }
        }
    }
    if (multiple) return error.MultipleExposure;
    var mosaic: ?Mosaic = null;
    var reduced: reduced_raw.Levels = .{};
    var row_margin: usize = 0;
    var unit: usize = 1;
    switch (mode) {
        1 => {
            const m = try Mosaic.read(payload);
            // Masked rows need not form pairs. Only the active crop and
            // its interpolation margins enter the Bayer reconstruction.
            if ((stride | (right - x + 1) | (bottom - y + 1)) & 1 != 0) return error.UnsupportedCr2;
            row_margin = try rowMargin(pattern, y, bottom, rows);
            mosaic = m;
        },
        4 => {
            const scan = reduced_raw.header(stride, rows, payload) catch |err| switch (err) {
                error.UnsupportedJpeg => return error.ReducedColour,
                else => return err,
            };
            unit = 1 + try scan.vertical();
            if (stride % 2 != 0 or rows % 2 != 0 or colour.len < 2) return error.ReducedColour;
            const version = tiff.short(colour, .little);
            const index: usize = switch (version) {
                3, 6, 7, 9 => 78,
                10, 11 => 123,
                13 => 128,
                else => return error.ReducedColour,
            };
            reduced = .{
                .gains = try reduced_raw.inverseGains(colour, index),
                .quarter_chroma = version == 6 or version == 7,
                // Early sRAW retains a common pedestal before channel gains.
                .black = if (version == 3) 512 else 0,
            };
        },
        else => return error.UnsupportedCr2,
    }
    if (last == 0 or (count > 0 and span == 0) or count * span + last != unit * stride or span % unit != 0) return error.DamagedFile;
    const regular = span / unit;
    if (mode == 4 and regular % 2 != 0) return error.ReducedColour;
    if (mosaic) |m| try checkMosaic(m, stride, rows, regular);
    return .{ .general = .{
        .payload = payload,
        .mosaic = mosaic,
        .illumination = lens orelse &.{},
        .lens_warning = lens == null,
        .row_margin = row_margin,
        .reduced = reduced,
        .neutral = neutral,
        .black = compactBlack(colour),
        .iso = iso,
        .baseline = try exposure(maker, iso),
        .rotation = rotation,
        .stride = stride,
        .rows = rows,
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .count = count,
        .regular = regular,
    } };
}

pub export fn sg_5d4_profile_supported(bytes: [*]const u8, len: usize, imported: bool) bool {
    const input = parse(bytes[0..len]) catch return false;
    if (input.multiple or input.reduced != null) return false;
    if (imported) return input.uprightIso100();
    return input.iso >= 100 and input.iso <= 6400;
}

pub fn fixture() [4316]u8 {
    var data: [4316]u8 = @splat(0);
    @memcpy(data[0..12], header);
    std.mem.writeInt(u32, data[12..16], 3540, .little);
    data[16] = 6;
    tiff.field(&data, 18, .little, 256, 3, 1, 6720);
    tiff.field(&data, 30, .little, 257, 3, 1, 4480);
    tiff.field(&data, 42, .little, 271, 2, 6, 96);
    tiff.field(&data, 54, .little, 272, 2, 21, 102);
    tiff.field(&data, 66, .little, 274, 3, 1, 1);
    tiff.field(&data, 78, .little, 34665, 4, 1, 124);
    std.mem.writeInt(u32, data[90..94], 3504, .little);
    @memcpy(data[96..123], "Canon\x00Canon EOS 5D Mark IV\x00");
    data[124] = 4;
    tiff.field(&data, 126, .little, 34855, 3, 1, 100);
    tiff.field(&data, 138, .little, 37500, 7, 3504 - 180, 180);
    tiff.field(&data, 150, .little, 40962, 3, 1, 6720);
    tiff.field(&data, 162, .little, 40963, 3, 1, 4480);
    data[180] = 5;
    tiff.field(&data, 182, .little, 0x10, 4, 1, 0x80000349);
    tiff.field(&data, 194, .little, 0x9a, 4, 5, 246);
    tiff.field(&data, 206, .little, 0xe0, 3, 17, 266);
    tiff.field(&data, 218, .little, 0x4001, 3, 1592, 300);
    tiff.field(&data, 230, .little, 0x4021, 4, 5, 3484);
    std.mem.writeInt(u32, data[250..254], 6720, .little);
    std.mem.writeInt(u32, data[254..258], 4480, .little);
    for ([_]u16{ 34, 6880, 4544, 1, 1, 148, 54, 6867, 4533 }, 0..) |v, i|
        std.mem.writeInt(u16, data[266 + i * 2 ..][0..2], v, .little);
    data[300] = 13;
    for ([_]u16{ 2048, 1024, 1024, 4096 }, 0..) |v, i|
        std.mem.writeInt(u16, data[426 + i * 2 ..][0..2], v, .little);
    data[3484] = 20;
    data[3500] = 1;

    // An empty thumbnail IFD, then adjacent preview, primary and auxiliary strips.
    std.mem.writeInt(u32, data[3506..3510], 3510, .little);
    data[3510] = 2;
    tiff.field(&data, 3512, .little, 273, 4, 1, 4298);
    tiff.field(&data, 3524, .little, 279, 4, 1, 8);
    std.mem.writeInt(u32, data[3536..3540], 3540, .little);
    data[3540] = 9;
    tiff.field(&data, 3542, .little, 256, 3, 1, 6880);
    tiff.field(&data, 3554, .little, 257, 3, 1, 4544);
    tiff.field(&data, 3566, .little, 259, 3, 1, 6);
    tiff.field(&data, 3578, .little, 273, 4, 1, 4306);
    tiff.field(&data, 3590, .little, 279, 4, 1, 5);
    tiff.field(&data, 3602, .little, 0xc5d8, 4, 1, 1);
    tiff.field(&data, 3614, .little, 0xc5e0, 4, 1, 1);
    tiff.field(&data, 3626, .little, 0xc640, 3, 3, 3654);
    tiff.field(&data, 3638, .little, 0xc6c5, 4, 1, 1);
    std.mem.writeInt(u32, data[3650..3654], 3660, .little);
    for ([_]u16{ 1, 3440, 3440 }, 0..) |v, i|
        std.mem.writeInt(u16, data[3654 + i * 2 ..][0..2], v, .little);
    data[3660] = 10;
    @memcpy(data[3662..3770], data[3542..3650]);
    tiff.field(&data, 3698, .little, 273, 4, 1, 4311);
    tiff.field(&data, 3770, .little, 0xc6dd, 3, 256, 3786);
    @memcpy(data[4306..], "\xff\xd8A\xff\xd9\xff\xd8B\xff\xd9");
    return data;
}

test "Canon CR2 uses ShotInfo or preview Exif only without an orientation" {
    var data = fixture();
    tiff.field(&data, 230, .little, 4, 3, 28, 3100);
    data[3154] = 1;
    try std.testing.expectEqual(1, (try parse(&data)).orientation);
    tiff.field(&data, 66, .little, 513, 4, 1, 3200);
    try std.testing.expectEqual(6, (try parse(&data)).orientation);
    data[3154] = 255;
    try std.testing.expectEqual(1, (try parse(&data)).orientation);
    const jpeg = "\xff\xd8\xff\xe1\x00\x22Exif\x00\x00II*\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\xff\xd9";
    @memcpy(data[3200..][0..jpeg.len], jpeg);
    tiff.field(&data, 18, .little, 514, 4, 1, jpeg.len);
    try std.testing.expectEqual(8, (try parse(&data)).orientation);
}

test "5D IV checks continuous controlled ISO range, RAW layout and orientation on the original" {
    var data = fixture();
    try std.testing.expect(!sg_5d4_profile_supported(&data, 4310, false));
    for ([_]bool{ true, false }) |dual| {
        if (!dual) @memset(data[3650..3654], 0);
        const raw = if (dual) data[0..] else data[0..4311];
        for ([_]u16{ 99, 100, 101, 125, 160, 200, 250, 400, 320, 640, 800, 6399, 6400, 6401, 8000 }) |iso| {
            std.mem.writeInt(u16, data[134..136], iso, .little);
            try std.testing.expectEqual(iso, (try parse(raw)).iso);
            const controlled = iso >= 100 and iso <= 6400;
            try std.testing.expectEqual(controlled, sg_5d4_profile_supported(raw.ptr, raw.len, false));
            try std.testing.expectEqual(iso == 100, sg_5d4_profile_supported(raw.ptr, raw.len, true));
            data[74] = 8;
            try std.testing.expectEqual(controlled, sg_5d4_profile_supported(raw.ptr, raw.len, false));
            try std.testing.expect(!sg_5d4_profile_supported(raw.ptr, raw.len, true));
            data[74] = 1;
        }
    }
}

test "5D IV reads the primary strip with its recorded gains" {
    var data = fixture();
    const dual = try parse(&data);
    try std.testing.expect(dual.dual);
    try std.testing.expectEqual([2]usize{ 6720, 4480 }, dual.dimensions());
    try std.testing.expectEqual(1, dual.orientation);
    try std.testing.expectEqual(100, dual.iso);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 0.25 }, dual.neutral);
    try std.testing.expectEqualSlices(u8, data[4306..4311], dual.payload);
    for (0..4311) |end| {
        if (parse(data[0..end])) |_| return error.ExpectedRejection else |_| {}
    }
    @memset(data[3650..3654], 0);
    const regular = try parse(data[0..4311]);
    try std.testing.expect(!regular.dual);
    try std.testing.expectEqualSlices(u8, dual.payload, regular.payload);
}

test "5D IV never uses out-of-range ColorData gains" {
    for ([_]usize{ 63, 66 }) |index| {
        var data = fixture();
        @memset(data[300 + 2 * index ..][0..2], 0xff);
        try std.testing.expectError(error.InvalidNeutral, parse(&data));
    }
}

test "5D IV keeps a rotated primary in sensor coordinates" {
    var data = fixture();
    data[74] = 8;
    const dual = try parse(&data);
    try std.testing.expectEqual(8, dual.orientation);
    try std.testing.expectEqual([2]usize{ 4480, 6720 }, dual.dimensions());
    try std.testing.expectEqualSlices(u8, data[4306..4311], dual.payload);
    @memset(data[3650..3654], 0);
    const regular = try parse(data[0..4311]);
    try std.testing.expectEqual(8, regular.orientation);
    try std.testing.expectEqual(dual.neutral, regular.neutral);
    data[74] = 6;
    try std.testing.expectEqual([2]usize{ 4480, 6720 }, (try parse(data[0..4311])).dimensions());
    data[74] = 3;
    try std.testing.expectEqual([2]usize{ 6720, 4480 }, (try parse(data[0..4311])).dimensions());
}

test "5D IV two-shot composite keeps the recorded white balance" {
    var data = fixture();
    data[3488] = 1;
    data[3496] = 2;
    data[3500] = 2;
    @memset(data[3650..3654], 0);
    const input = try parse(data[0..4311]);
    try std.testing.expect(input.multiple and !input.uprightIso100());
    try std.testing.expectEqual([3]f64{ 1, 1, 1 }, input.neutral);
}

test "5D IV rejects impossible gains and missing slices" {
    var missing = fixture();
    missing[3626] = 0x42;
    try std.testing.expectError(error.DamagedFile, inspect(&missing));
    for (0..4) |i| {
        var data = fixture();
        @memset(data[426 + 2 * i ..][0..2], 0);
        try std.testing.expectError(error.InvalidNeutral, parse(&data));
    }
}

test "5D IV uses the primary regardless of preview and auxiliary placement" {
    var data = fixture();
    @memset(data[3532..3536], 0);
    @memset(data[4311..], 0xff);
    try std.testing.expectEqualSlices(u8, data[4306..4311], (try parse(&data)).payload);
    for ([_]usize{ 226, 276, 3550, 3586, 3654, 3656, 3658, 4306, 4310 }) |offset| {
        data = fixture();
        data[offset] ^= 1;
        if (parse(&data)) |_| return error.ExpectedRejection else |_| {}
    }
}

test "5D IV reduced RAW requires matching slices, reduced dimensions and inverse gains" {
    inline for (.{ reduced_raw.Size.medium, reduced_raw.Size.small }) |size| {
        var data = fixture();
        const w = size.width();
        const h = size.height();
        @memset(data[3650..3654], 0);
        const bytes = data[0..4311];
        std.mem.writeInt(u32, data[250..254], w, .little);
        std.mem.writeInt(u32, data[254..258], h, .little);
        for ([_]usize{ 158, 3550 }) |offset| std.mem.writeInt(u16, data[offset..][0..2], w, .little);
        for ([_]usize{ 170, 3562 }) |offset| std.mem.writeInt(u16, data[offset..][0..2], h, .little);
        for ([_]u16{ 34, w, h, 1, 1, 0, 0, w - 1, h - 1 }, 0..) |v, i|
            std.mem.writeInt(u16, data[266 + i * 2 ..][0..2], v, .little);
        data[3646] = 4;
        for ([_]u16{ size.slices() - 1, size.sliceSamples(), size.sliceSamples() }, 0..) |v, i|
            std.mem.writeInt(u16, data[3654 + 2 * i ..][0..2], v, .little);
        try std.testing.expectError(error.InvalidNeutral, parse(bytes));
        for ([_]u16{ 590, 1170, 1170, 792 }, 128..) |v, i|
            std.mem.writeInt(u16, data[300 + 2 * i ..][0..2], v, .little);
        const parsed = try parse(bytes);
        try std.testing.expectEqual([2]usize{ w, h }, parsed.dimensions());
        try std.testing.expectEqual([3]u16{ 674, 1336, 904 }, parsed.reduced.?.gains);
        try std.testing.expect(!parsed.uprightIso100());
        for ([_]usize{ 268, 276, 3550, 3646, 3654, 3656, 3658 }) |offset| {
            data[offset] ^= 1;
            if (parse(bytes)) |_| return error.ExpectedRejection else |_| {}
            data[offset] ^= 1;
        }
    }
}

test "5D IV follows the primary when a writer reverses the strips or moves IFD0" {
    const source = fixture();
    var data = source;
    @memcpy(data[4298..4303], source[4311..4316]);
    @memcpy(data[4303..4308], source[4306..4311]);
    @memset(data[4308..], 0);
    std.mem.writeInt(u32, data[12..16], 3660, .little);
    std.mem.writeInt(u32, data[3520..3524], 4308, .little);
    std.mem.writeInt(u32, data[3586..3590], 4303, .little);
    std.mem.writeInt(u32, data[3706..3710], 4298, .little);
    try std.testing.expectEqualSlices(u8, source[4306..4311], (try parse(&data)).payload);

    var moved = source ++ source[16..94].*;
    @memset(moved[16..94], 0);
    std.mem.writeInt(u32, moved[4..8], source.len, .little);
    try std.testing.expectEqualSlices(u8, source[4306..4311], (try parse(&moved)).payload);
    try std.testing.expectError(error.InvalidOffset, parse(moved[0 .. moved.len - 1]));
    std.mem.writeInt(u32, moved[moved.len - 4 ..], source.len, .little);
    try std.testing.expectError(error.InvalidOffset, parse(&moved));
}

test "Canon CR2 reads early EOS and compact as-shot gains" {
    var words: [2560]u16 = @splat(0);
    for ([_]u16{ 1, 2, 0xfffd }, [_]usize{ 63, 63, 71 }) |version, offset| {
        words[0] = version;
        @memcpy(words[offset..][0..4], &[_]u16{ 1800, 900, 900, 1200 });
        try std.testing.expectEqual([3]f64{ 0.5, 1, 0.75 }, try asShotGains(std.mem.asBytes(&words)));
        // A pointer into another array can have valid ratios in the wrong units.
        words[offset..][0..4].* = .{ 8, 1, 1, 9 };
        try std.testing.expectError(error.InvalidNeutral, asShotGains(std.mem.asBytes(&words)));
    }
}

test "Canon CR2 reads a MakerNote with a populated tag zero record" {
    var data: [128]u8 = @splat(0);
    data[8] = 2;
    tiff.field(&data, 22, .little, 0, 3, 20, 44);
    tiff.field(&data, 10, .little, 0xe0, 3, 17, 84);
    const m = try Ifd.canonMakerNote(&data, .little, 8);
    try std.testing.expectEqual(34, (try m.read(0xe0, 3, 17)).len);
    _ = try Ifd.init(&data, .little, 8); // An unused tag zero is opaque outside the MakerNote.
    data[26] = 19;
    _ = try Ifd.canonMakerNote(&data, .little, 8);
}

test "Canon CR2 reads eleven-bit Huffman prefixes in two-component full RAW" {
    var dc: [17]u8 = @splat(0);
    dc[10] = 1; // category zero after eleven zero bits
    const m = Mosaic{ .stride = 2, .rows = 1, .bits = 14, .components = 2, .dc = &dc, .entropy = &.{ 0, 0, 3 } };
    var pixels: [2]u16 = undefined;
    try m.decodeScan(&pixels);
    try std.testing.expectEqual([2]u16{ 8192, 8192 }, pixels);
}

test "Canon compact black rejects mismatched pedestal copies" {
    var words: [2560]u16 = @splat(0);
    words[0] = 0xfffd;
    @memset(words[264..268], 128);
    @memset(words[703..707], 128);
    const colour = std.mem.asBytes(&words);
    try std.testing.expectEqual(128, compactBlack(colour).?);
    words[706] = 130;
    try std.testing.expectEqual(null, compactBlack(colour));
}

test "Canon CR2 LightingOpt accepts the short ALO record and restores priority headroom" {
    var data: [72]u8 = @splat(0);
    data[8] = 1;
    tiff.field(&data, 10, .little, 0x4018, 4, 3, 32);
    const maker = try Ifd.canonMakerNote(&data, .little, 8);
    data[32] = 12;
    try std.testing.expectEqual(1.0 / 3.0, try exposure(maker, 400));
    try std.testing.expectEqual(0.0, try exposure(maker, 2000));
    data[14] = 7;
    data[44] = 1;
    try std.testing.expectError(error.DamagedFile, exposure(maker, 400));
    data[32] = 28;
    try std.testing.expectEqual(1.0, try exposure(maker, 400));
}

test "5D IV retains calibration with either camera identifier" {
    for ([_]usize{ 182, 54 }) |pos| {
        var data = fixture();
        data[pos] += 1;
        _ = try parse(&data);
    }
}
