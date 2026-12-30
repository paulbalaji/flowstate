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
    payload: []const u8,
    neutral: [3]f64,
    iso: u32,
    orientation: u16,
    dual: bool,
    multiple: bool = false,
    reduced: ?reduced_raw.Reduced = null,

    pub fn checkHeader(self: Input) !void {
        if (self.reduced) |r| {
            _ = try reduced_raw.scanWidth(if (r.size == .medium) 2 else 1, r.size.width(), r.size.height(), self.payload);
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

fn long(ifd: Ifd, tag: u16) !u32 {
    return tiff.word(try ifd.read(tag, 4, 1), .little);
}

fn longs(ifd: Ifd, tag: u16, comptime expected: []const u32) !bool {
    const bytes = try ifd.read(tag, 4, expected.len);
    for (expected, 0..) |v, i| if (tiff.word(bytes[4 * i ..], .little) != v) return false;
    return true;
}

// Ifd.init checks the four-byte link following the entries.
fn next(ifd: Ifd, offset: usize) usize {
    return tiff.word(ifd.data[offset + 2 + 12 * ifd.rows.len ..], .little);
}

fn canonNotes(exif: Ifd) !Ifd {
    for (exif.rows) |*row| {
        if (tiff.short(row, .little) != 37500) continue;
        if (tiff.short(row[2..], .little) != 7) return error.InvalidDirectory;
        // Canon offsets are file-relative. Bound the referenced records
        // to the MakerNote, after its directory and before its end.
        const start: usize = tiff.word(row[8..], .little);
        const note = try tiff.region(exif.data, start, tiff.word(row[4..], .little));
        const maker = try Ifd.canonMakerNote(exif.data[0 .. start + note.len], .little, start);
        const first = start + 6 + 12 * maker.rows.len;
        for (maker.rows) |*entry| switch (tiff.short(entry, .little)) {
            0x9a, 0xe0, 0x4001, 0x4015, 0x4018, 0x4021 => if (tiff.word(entry[8..], .little) < first) return error.InvalidOffset,
            else => {},
        };
        return maker;
    }
    return error.MissingTag;
}

fn asShot(maker: Ifd, exif: Ifd, input: *Input, comptime size: ?reduced_raw.Size) !void {
    const w = comptime if (size) |r| r.width() else width;
    const h = comptime if (size) |r| r.height() else height;
    const x = if (size == null) left + crop_x else 0;
    const y = if (size == null) top + crop_y else 0;
    if (!try exif.matches(40962, &.{w}) or !try exif.matches(40963, &.{h})) return error.UnsupportedCr2;
    // AspectInfo must retain the full 3:2 frame without a crop offset.
    if (!try longs(maker, 0x9a, &.{ 0, w, h, 0, 0 })) return error.UnsupportedCr2;
    // SensorInfo includes the final crop's inclusive corners.
    if (try long(maker, 0x10) != 0x80000349 or !try maker.matches(0xe0, &.{
        34,        if (size == null) sensor_width else w, if (size == null) sensor_height else h, 1, 1, x, y,
        x + w - 1, y + h - 1,                             0,                                      0, 0, 0, 0,
        0,         0,                                     0,
    })) return error.UnsupportedCr2;
    // A multiple exposure can have the same dimensions and slices but
    // already has its white balance applied.
    input.multiple = try longs(maker, 0x4021, &.{ 20, 1, 0, 2, 2 });
    if (input.multiple) {
        if (input.dual or size != null) return error.UnsupportedCr2;
    } else if (!try longs(maker, 0x4021, &.{ 20, 0, 0, 0, 1 })) return error.UnsupportedCr2;
    const color = try maker.read(0x4001, 3, 1592);
    if (tiff.short(color, .little) != 13) return error.UnsupportedCr2;
    // ColorData v13 as-shot RGGB gains. The probe derives black from
    // the masked sensor margin independently of the recorded levels.
    const neutral = try balance(color, 63);
    for (neutral) |v| if (v > 1) return error.InvalidNeutral;
    input.neutral = if (input.multiple) @splat(1) else neutral;
    if (size) |r| input.reduced = try reduced_raw.Reduced.init(r, color[0..3184]);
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

const Strip = struct {
    start: usize,
    bytes: []const u8,
    following: usize,
    size: ?reduced_raw.Size,
};

fn strip(data: []const u8, preview_start: usize, offset: usize, auxiliary: bool) !Strip {
    var raw = try Ifd.init(data[0..preview_start], .little, offset);
    if (raw.rows.len != @as(usize, 9) + @intFromBool(auxiliary) or
        !try raw.matches(259, &.{6}) or try long(raw, 0xc5d8) != 1 or try long(raw, 0xc5e0) != 1)
        return error.UnsupportedCr2;
    const start: usize = try long(raw, 273);
    if (start < offset + 6 + raw.rows.len * 12) return error.InvalidOffset;
    raw.data = data[0..@min(start, preview_start)];
    if (try raw.matches(256, &.{0}) or try raw.matches(257, &.{0})) return error.DamagedFile;
    const size: ?reduced_raw.Size = switch (try long(raw, 0xc6c5)) {
        1 => if (try raw.matches(256, &.{sensor_width}) and try raw.matches(257, &.{sensor_height}) and
            try raw.matches(0xc640, &.{ 1, slice_width, slice_width })) null else return error.UnsupportedCr2,
        4 => blk: {
            if (auxiliary or next(raw, offset) != 0) return error.UnsupportedCr2;
            inline for (.{ reduced_raw.Size.medium, reduced_raw.Size.small }) |r| {
                if (try raw.matches(256, &.{r.width()}) and try raw.matches(257, &.{r.height()}) and
                    try raw.matches(0xc640, &.{ r.slices() - 1, r.sliceSamples(), r.sliceSamples() })) break :blk r;
            }
            return error.UnsupportedCr2;
        },
        else => return error.UnsupportedCr2,
    };
    if (auxiliary) _ = try raw.read(0xc6dd, 3, 256);
    const bytes = tiff.region(data, start, try long(raw, 279)) catch return error.DamagedFile;
    if (!std.mem.startsWith(u8, bytes, "\xff\xd8") or !std.mem.endsWith(u8, bytes, "\xff\xd9"))
        return error.DamagedFile;
    return .{ .start = start, .bytes = bytes, .following = next(raw, offset), .size = size };
}

const header = "II*\x00\x10\x00\x00\x00CR\x02\x00";

// ExifTool word-aligns JPEGs, including odd-length mRAW strips.
fn adjacent(data: []const u8, end: usize, start: usize) bool {
    return end == start or (end % 2 == 1 and end + 1 == start and data[end] == 0);
}

const Directories = struct { root: Ifd, thumb: usize, preview: Ifd, offset: usize, sensor: usize };

fn directories(data: []const u8) !Directories {
    if (data.len < 12 or !std.mem.eql(u8, data[0..4], header[0..4]) or
        !std.mem.eql(u8, data[8..12], header[8..12])) return error.InvalidHeader;
    if (data.len < 16) return error.DamagedFile;
    const first: usize = tiff.word(data[4..], .little);
    const sensor: usize = tiff.word(data[12..], .little);
    if (first < 16 or sensor > data.len) return error.InvalidOffset;
    const records = data[0..sensor];
    var root = try Ifd.init(data, .little, first);
    // IFD3 is always the primary. ExifTool can store the payloads in
    // reverse order and then the CR2 header points to IFD4 (Dual Pixel).
    const thumb = next(root, first);
    if (thumb == first) return error.InvalidOffset;
    const thumbnail = try Ifd.init(records, .little, thumb);
    const link = next(thumbnail, thumb);
    if (link < thumb + 6 + 12 * thumbnail.rows.len) return error.InvalidOffset;
    const preview = try Ifd.init(records, .little, link);
    const offset = next(preview, link);
    if (offset > sensor or offset < link + 6 + 12 * preview.rows.len) return error.UnsupportedCr2;
    // Moving the directory must not let indirect fields read sensor bytes.
    root.data = data[0..offset];
    try root.checkCameraNames();
    return .{ .root = root, .thumb = thumb, .preview = preview, .offset = offset, .sensor = sensor };
}

pub fn parse(data: []const u8) !Input {
    const dirs = try directories(data);
    const root = dirs.root;
    const first = root.offset;
    const thumb = dirs.thumb;
    const preview = dirs.preview;
    const offset = dirs.offset;
    const sensor = dirs.sensor;
    const orientation = tiff.short(try root.read(274, 3, 1), .little);
    if (!try root.matches(256, &.{width}) or !try root.matches(257, &.{height}) or
        !std.mem.eql(u8, try root.read(271, 2, 6), "Canon\x00") or
        !std.mem.eql(u8, try root.read(272, 2, 21), "Canon EOS 5D Mark IV\x00") or
        (orientation < 1 or orientation > 8)) return error.UnsupportedCr2;

    const preview_start: usize = try long(preview, 273);
    const pixels = tiff.region(data, preview_start, try long(preview, 279)) catch return error.DamagedFile;
    if (pixels.len == 0) return error.InvalidOffset;
    const primary = try strip(data, preview_start, offset, false);
    const end = primary.start + primary.bytes.len;
    const dual = primary.following != 0;
    const reversed = primary.start < preview_start;
    if (sensor != (if (reversed and dual) primary.following else offset)) return error.UnsupportedCr2;
    if (reversed) {
        if (!adjacent(data, end, preview_start)) return error.InvalidOffset;
    } else if (primary.start != preview_start + pixels.len) return error.InvalidOffset;
    var earliest = primary.start;
    var last = if (reversed) preview_start + pixels.len else end;
    if (dual) {
        if (primary.following < offset + 6 + 9 * 12 or primary.following >= primary.start) return error.InvalidOffset;
        const aux = try strip(data, @min(primary.start, preview_start), primary.following, true);
        const aux_end = aux.start + aux.bytes.len;
        if (aux.following != 0) return error.UnsupportedCr2;
        if (reversed) {
            earliest = aux.start;
            if (!adjacent(data, aux_end, primary.start)) return error.InvalidOffset;
        } else {
            if (aux.start != end) return error.UnsupportedCr2;
            last = aux_end;
        }
    }
    // Replacing the full-size preview can move it ahead of the RAWs.
    if (reversed and root.find(273) != null) {
        const start: usize = try long(root, 273);
        const jpeg = tiff.region(data, start, try long(root, 279)) catch return error.DamagedFile;
        if (start < earliest) {
            if (!adjacent(data, start + jpeg.len, earliest)) return error.InvalidOffset;
        } else {
            if (!adjacent(data, last, start)) return error.InvalidOffset;
            last = start + jpeg.len;
        }
    }
    // Never accept an unlinked second RAW JPEG as padding.
    if (first >= sensor) {
        if (first < last) return error.InvalidOffset;
    } else if (first + 6 + 12 * root.rows.len > thumb) return error.InvalidOffset;
    const tail = if (first >= sensor) first else data.len;
    if (!std.mem.allEqual(u8, data[last..tail], 0)) return error.UnsupportedCr2;

    const exif = try Ifd.init(root.data, .little, try long(root, 34665));
    var input = Input{
        .payload = primary.bytes,
        .neutral = undefined,
        .iso = try tiff.cameraIso(exif),
        .orientation = orientation,
        .dual = dual,
    };
    const maker = try canonNotes(exif);
    if (primary.size) |size| switch (size) {
        inline else => |r| try asShot(maker, exif, &input, r),
    } else try asShot(maker, exif, &input, null);
    return input;
}

const Mosaic = @import("cr2_jpeg.zig").Mosaic;
const Rotation = @import("raw_rotation.zig").Rotation;

pub const General = struct {
    payload: []const u8,
    mosaic: ?Mosaic,
    baseline: f64 = 0,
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
    if (n < 3 or n > 16) return error.DamagedFile;
    const lighting = try maker.read(0x4018, 4, n);
    if (tiff.word(lighting, .little) != lighting.len) return error.DamagedFile;
    return @import("canon_illumination.zig").exposure(lighting, iso);
}

fn illumination(maker: Ifd) ![]const u8 {
    const row = maker.find(0x4015) orelse return &.{};
    const n = tiff.word(row[4..], .little);
    if (n < 4 or n > 1500) return error.DamagedFile;
    const lens = try maker.read(0x4015, 7, n);
    const size = tiff.short(lens[2..], .little);
    if (size != 0 and size != n) return error.DamagedFile;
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
    const start = maker.offset + 6 + 12 * maker.rows.len;
    if (tiff.short(shot, .little) != shot.len) return error.InvalidNeutral;
    for ([_]u16{ 4, 0x29 }) |tag| {
        if (tiff.word(maker.find(tag).?[8..], .little) < start) return error.InvalidOffset;
    }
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

pub fn general(data: []const u8) !General {
    const dirs = directories(data) catch |err| switch (err) {
        error.InvalidHeader => return err,
        else => return error.DamagedFile,
    };
    return readGeneral(data, dirs) catch |err| switch (err) {
        error.UnsupportedCr2, error.UnsupportedJpeg, error.UnsupportedTable, error.ReducedColour, error.MultipleExposure => return err,
        else => return error.DamagedFile,
    };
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

fn readGeneral(data: []const u8, dirs: Directories) !General {
    const root = dirs.root;
    var raw = try Ifd.init(data, .little, dirs.offset);
    if (!try raw.matches(259, &.{6})) return error.UnsupportedCr2;
    const start = try long(raw, 273);
    if (start < dirs.offset + 6 + 12 * raw.rows.len) return error.DamagedFile;
    const payload = try tiff.region(data, start, try long(raw, 279));
    if (!std.mem.startsWith(u8, payload, "\xff\xd8") or !std.mem.endsWith(u8, payload, "\xff\xd9")) return error.DamagedFile;
    raw.data = data[0..start];
    const aux = next(raw, dirs.offset);
    if (dirs.sensor != dirs.offset and dirs.sensor != aux) return error.DamagedFile;
    if (aux != 0) {
        if (aux < dirs.offset + 6 + 12 * raw.rows.len or aux >= start) return error.DamagedFile;
        const second = try Ifd.init(data[0..start], .little, aux);
        const at = try long(second, 273);
        const bytes = try tiff.region(data, at, try long(second, 279));
        if (at < aux + 6 + 12 * second.rows.len or (at < start + payload.len and at + bytes.len > start) or
            !std.mem.startsWith(u8, bytes, "\xff\xd8") or !std.mem.endsWith(u8, bytes, "\xff\xd9")) return error.DamagedFile;
    }
    const exif = try Ifd.init(root.data, .little, try long(root, 34665));
    const maker = try canonNotes(exif);
    if (maker.find(0x4021) != null and tiff.word((try maker.read(0x4021, 4, 5))[4..], .little) != 0) return error.MultipleExposure;
    const info = try maker.read(0xe0, 3, 17);
    const stride: usize = tiff.short(info[2..], .little);
    const rows: usize = tiff.short(info[4..], .little);
    const x: usize = tiff.short(info[10..], .little);
    const y: usize = tiff.short(info[12..], .little);
    const right: usize = tiff.short(info[14..], .little);
    const bottom: usize = tiff.short(info[16..], .little);
    if (stride == 0 or rows == 0 or x >= right or y >= bottom or right >= stride or bottom >= rows) return error.DamagedFile;
    for ([_]u16{ 40962, 40963 }, [_]usize{ right - x + 1, bottom - y + 1 }) |tag, size| {
        if (exif.find(tag)) |row| {
            const actual = if (tiff.short(row[2..], .little) == 3) tiff.short(try exif.read(tag, 3, 1), .little) else try long(exif, tag);
            if (actual != size) return error.DamagedFile;
        }
    }
    if (stride > 12288 or rows > 12288 or stride * rows > 64_000_000 or right - x < 31 or bottom - y < 31) return error.UnsupportedCr2;
    for ([_]u16{ 256, 257 }, [_]usize{ stride, rows }) |tag, size| {
        if (raw.find(tag) != null and tiff.short(try raw.read(tag, 3, 1), .little) != size) return error.DamagedFile;
    }
    const colour = try tiff.cameraSetting(colorData(maker)) orelse &.{};
    const neutral = if (colour.len == 0) try tiff.cameraSetting(compactBalance(maker)) else try asShotGains(colour);
    const mode = if (raw.find(0xc6c5) != null) try long(raw, 0xc6c5) else 1;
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
            row_margin = try rowMargin(try long(raw, 0xc5e0), y, bottom, rows);
            mosaic = m;
        },
        4 => {
            if (payload.len < 107) return error.DamagedFile;
            const vertical: usize = switch (payload[83]) {
                0x21 => 1,
                0x22 => 2,
                else => return error.ReducedColour,
            };
            unit = 1 + vertical;
            _ = reduced_raw.scanWidth(vertical, stride, rows, payload) catch |err| switch (err) {
                error.UnsupportedJpeg => return error.ReducedColour,
                else => return err,
            };
            if (stride % 2 != 0 or rows % 2 != 0 or colour.len < 2) return error.ReducedColour;
            const version = tiff.short(colour, .little);
            const index: usize = switch (version) {
                3, 6, 7, 9 => 78,
                10, 11 => 123,
                13 => 128,
                else => return error.ReducedColour,
            };
            reduced = .{
                .gains = reduced_raw.inverseGains(colour, index) catch return error.ReducedColour,
                .quarter_chroma = version == 6 or version == 7,
                // Early sRAW retains a common pedestal before channel gains.
                .black = if (version == 3) 512 else 0,
            };
        },
        else => return error.UnsupportedCr2,
    }
    var count: usize = 0;
    var regular: usize = 0;
    if (raw.find(0xc640) != null) {
        const slices = try raw.read(0xc640, 3, 3);
        count = tiff.short(slices, .little);
        const span: usize = tiff.short(slices[2..], .little);
        const last: usize = tiff.short(slices[4..], .little);
        if (last == 0 or (count > 0 and span == 0) or count * span + last != unit * stride or span % unit != 0) return error.DamagedFile;
        regular = span / unit;
        if (mode == 4 and regular % 2 != 0) return error.ReducedColour;
    }
    if (mosaic) |m| try checkMosaic(m, stride, rows, regular);
    const iso = try tiff.cameraIso(exif);
    return .{
        .payload = payload,
        .mosaic = mosaic,
        .illumination = try illumination(maker),
        .row_margin = row_margin,
        .reduced = reduced,
        .neutral = neutral,
        .black = compactBlack(colour),
        .iso = iso,
        .baseline = try exposure(maker, iso),
        .rotation = try tiff.cameraSetting(Rotation.fromRoot(root)) orelse .none,
        .stride = stride,
        .rows = rows,
        .x = x,
        .y = y,
        .w = right - x + 1,
        .h = bottom - y + 1,
        .count = count,
        .regular = regular,
    };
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
    for ([_]u16{ 2048, 1024, 2048, 4096 }, 0..) |v, i|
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

test "5D IV checks continuous controlled ISO range, RAW layout and orientation on the original" {
    var data = fixture();
    try std.testing.expect(!sg_5d4_profile_supported(&data, data.len - 1, false));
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

test "5D IV reads the primary strip and averages both green responses" {
    var data = fixture();
    const dual = try parse(&data);
    try std.testing.expect(dual.dual);
    try std.testing.expectEqual([2]usize{ 6720, 4480 }, dual.dimensions());
    try std.testing.expectEqual(1, dual.orientation);
    try std.testing.expectEqual(100, dual.iso);
    try std.testing.expectEqual([3]f64{ 2.0 / 3.0, 1, 1.0 / 3.0 }, dual.neutral);
    try std.testing.expectEqualSlices(u8, data[4306..4311], dual.payload);
    for (0..data.len) |end| {
        if (parse(data[0..end])) |_| return error.ExpectedRejection else |_| {}
    }
    @memset(data[3650..3654], 0);
    try std.testing.expectError(error.UnsupportedCr2, parse(&data));
    const regular = try parse(data[0..4311]);
    try std.testing.expect(!regular.dual);
    try std.testing.expectEqualSlices(u8, dual.payload, regular.payload);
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
    try std.testing.expectError(error.UnsupportedCr2, parse(&data));
    @memset(data[3650..3654], 0);
    const input = try parse(data[0..4311]);
    try std.testing.expect(input.multiple and !input.uprightIso100());
    try std.testing.expectEqual([3]f64{ 1, 1, 1 }, input.neutral);
    data[3496] = 3;
    try std.testing.expectError(error.UnsupportedCr2, parse(data[0..4311]));
}

test "5D IV rejects unsupported orientation, crop, multiple exposure, reduced RAW and slices" {
    for ([_]usize{
        74,   102,  158,  170,  190,  276,  300,  3488, 3496, 3500,
        3536, 3550, 3562, 3574, 3646, 3654, 3656, 3658, 3782,
    }) |offset| {
        var data = fixture();
        data[offset] ^= 1;
        try std.testing.expectError(error.UnsupportedCr2, parse(&data));
    }
    for (0..4) |i| {
        var data = fixture();
        @memset(data[426 + 2 * i ..][0..2], 0);
        try std.testing.expectError(error.InvalidNeutral, parse(&data));
    }
}

test "5D IV requires full-size AspectInfo within the MakerNote" {
    for (0..5) |i| {
        var data = fixture();
        data[246 + 4 * i] ^= 1;
        try std.testing.expectError(error.UnsupportedCr2, parse(&data));
    }
    var data = fixture();
    data[198] = 4;
    try std.testing.expectError(error.InvalidDirectory, parse(&data));
    for ([_]u32{ 180, 3485 }) |offset| {
        data = fixture();
        std.mem.writeInt(u32, data[202..206], offset, .little);
        try std.testing.expectError(error.InvalidOffset, parse(&data));
    }
}

test "5D IV rejects gaps, overlaps and an auxiliary strip presented as the primary" {
    var data = fixture();
    @memset(data[3650..3654], 0);
    std.mem.writeInt(u32, data[3586..3590], 4311, .little);
    try std.testing.expectError(error.InvalidOffset, parse(&data));
    for ([_]u32{ 0, 7, 9, 0xffffffff }) |count| {
        data = fixture();
        std.mem.writeInt(u32, data[3532..3536], count, .little);
        try std.testing.expectError(if (count == 0xffffffff) error.DamagedFile else error.InvalidOffset, parse(&data));
    }
}

test "5D IV confines absolute offsets to their directories and checks both strips" {
    var data = fixture();
    std.mem.writeInt(u32, data[12..16], 3660, .little);
    try std.testing.expectError(error.UnsupportedCr2, parse(&data));
    data = fixture();
    data[142] -= 1; // MakerNote declared one byte too short.
    try std.testing.expectError(error.InvalidOffset, parse(&data));
    data = fixture();
    std.mem.writeInt(u32, data[226..230], 180, .little);
    try std.testing.expectError(error.InvalidOffset, parse(&data));
    data = fixture();
    @memset(data[3586..3590], 0xff);
    try std.testing.expectError(error.DamagedFile, parse(&data));
    for ([_]usize{ 4306, 4310, 4311, 4315 }) |offset| {
        data = fixture();
        data[offset] ^= 1;
        try std.testing.expectError(error.DamagedFile, parse(&data));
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
        for ([_]usize{ 158, 250, 268, 276, 3550, 3646, 3654, 3656, 3658 }) |offset| {
            data[offset] ^= 1;
            try std.testing.expectError(error.UnsupportedCr2, parse(bytes));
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
    data[3706] += 1;
    try std.testing.expectError(error.DamagedFile, parse(&data));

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
    try std.testing.expectError(error.InvalidDirectory, Ifd.init(&data, .little, 8));
    data[26] = 19;
    try std.testing.expectError(error.InvalidDirectory, Ifd.canonMakerNote(&data, .little, 8));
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
