// Detect mandatory DNG or NEF geometry without decoding pixels. Only visit IFD0
// and its direct SubIFDs, never follow arbitrary directory chains.
const std = @import("std");
const Rotation = @import("raw_rotation.zig").Rotation;
const zr_lens = @import("zr_lens.zig");
const dcp = @import("dcp.zig");
const Endian = std.lang.Endian;

pub fn word(bytes: []const u8, order: Endian) u32 {
    return std.mem.readInt(u32, bytes[0..4], order);
}

pub fn short(bytes: []const u8, order: Endian) u16 {
    return std.mem.readInt(u16, bytes[0..2], order);
}

pub fn region(data: []const u8, offset: usize, size: usize) ![]const u8 {
    if (offset < 8 or offset > data.len or size > data.len - offset) return error.InvalidOffset;
    return data[offset..][0..size];
}

fn warp(params: []const u8, planes: usize) !bool {
    if (params.len < 4) return error.InvalidWarp;
    const n: usize = word(params, .big);
    if ((n != 1 and n != planes) or params.len != 20 + 48 * n) return error.InvalidWarp;
    var changed = false;
    for (0..6 * n + 2) |i| {
        const x: f64 = @bitCast(std.mem.readInt(u64, params[4 + i * 8 ..][0..8], .big));
        if (!std.math.isFinite(x)) return error.InvalidWarp;
        if (i >= 6 * n) {
            if (x < 0 or x > 1) return error.InvalidCenter;
        } else if (i % 6 == 0) {
            if (x <= 0) return error.InvalidWarp;
            if (x != 1) changed = true;
        } else if (x != 0) changed = true;
    }
    return changed;
}

// DNG 1.7.1 chapter 7: opcode headers and parameters are always big-endian.
fn required(list: []const u8, planes: usize) !bool {
    if (list.len < 4) return error.InvalidList;
    const count = word(list, .big);
    if (count > 256) return error.InvalidList;
    var rest = list[4..];
    var found = false;
    for (0..count) |_| {
        if (rest.len < 16) return error.InvalidList;
        const id = word(rest, .big);
        const version = word(rest[4..], .big);
        const flags = word(rest[8..], .big);
        const size: usize = word(rest[12..], .big);
        rest = rest[16..];
        if (size > rest.len) return error.InvalidList;
        if (id == 1) {
            if (version != 0x01030000 or flags > 3) return error.InvalidWarp;
            if (try warp(rest[0..size], planes) and flags & 1 == 0) found = true;
        }
        rest = rest[size..];
    }
    return found and rest.len == 0;
}

pub fn byteOrder(bytes: []const u8) !Endian {
    if (bytes.len >= 8) {
        if (std.mem.eql(u8, bytes[0..4], "II*\x00")) return .little;
        if (std.mem.eql(u8, bytes[0..4], "MM\x00*")) return .big;
    }
    return error.InvalidHeader;
}

// ExifTool Nikon::NEFInfo tag 5, DistortionInfo version 0100.
// The inner TIFF has its own byte order and offsets relative to its header.
// 1 is optional, 2 is off. Only 3 requires the built-in correction.
pub fn nefVersion(info: []const u8) ?u8 {
    if (info.len < 10 or !std.mem.startsWith(u8, info, "Nikon\x00\x01") or
        info[7] < 1 or info[7] > 3 or info[8] != 0 or info[9] != 0) return null;
    return info[7];
}

fn requiresWarp(dir: Ifd, comptime nef: bool) !bool {
    if (try dir.scalar(254) != 0 or dir.find(262) == null) return false;
    const cfa = try dir.matches(262, &.{32803});
    if (nef) {
        if (!cfa or dir.find(0xc7d5) == null) return false;
        const info = try dir.values(0xc7d5, 7);
        if (nefVersion(info) == null) return false;
        const records = try Ifd.root(info[10..]);
        return std.mem.startsWith(u8, try records.read(5, 7, 84), "0100\x03");
    }
    if (dir.find(51022) == null or (!cfa and !try dir.matches(262, &.{34892}))) return false;
    const planes = if (cfa)
        (if (dir.find(50710) != null) (try dir.values(50710, 1)).len else 3)
    else
        try dir.scalar(277);
    if (planes == 0 or planes > 4) return error.InvalidDirectory;
    return required(try dir.values(51022, 7), planes);
}

fn warpInFile(data: []const u8, comptime nef: bool) !bool {
    const root = try Ifd.root(data);
    if ((root.find(50706) != null) == nef) return false;
    if (!nef and (try root.read(50706, 1, 4))[0] != 1) return false;
    if (try requiresWarp(root, nef)) return true;
    if (root.find(330) == null) return false;
    const children = try root.subIfds();
    if (children.len > 32 * 4) return false;
    for (0..children.len / 4) |i| {
        const child = try Ifd.init(data, root.order, word(children[i * 4 ..], root.order));
        if (try requiresWarp(child, nef)) return true;
    }
    return false;
}

pub fn dngRequiresWarp(data: []const u8) bool {
    return warpInFile(data, false) catch false;
}

pub fn nefRequiresWarp(data: []const u8) bool {
    return warpInFile(data, true) catch false;
}

// TIFF and DNG metadata that never selects a sensor layout or colour transform.
// XMP (including Develop settings), IPTC and Photoshop resources are opaque.
pub fn descriptive(tag: u16) bool {
    return switch (tag) {
        269, 270, 282, 283, 285, 296, 297, 305, 306, 315, 316, 700 => true,
        18246, 18249, 32781, 33432, 33723, 34377, 34665, 34853, 36867, 36868, 37393, 37510, 40091...40095 => true,
        50709, 50735, 50736, 50741, 50781, 50827, 50828, 51105 => true, // Camera, lens and original file
        50941, 50942, 50966...50973, 51089...51091, 51111, 51112, 59932 => true, // Preview settings, digests and padding
        else => false,
    };
}

// Only for IFD0 when the sensor lives in a separate SubIFD.
pub fn previewTag(tag: u16) bool {
    return switch (tag) {
        254, 256...259, 262, 271...274, 277...279, 284, 322...325, 330, 513, 514, 529...532 => true,
        else => descriptive(tag),
    };
}

/// Missing corrections are normal. Keep usable corrections when another fails.
pub inline fn skipLens(err: anyerror, warning: *bool) @TypeOf(null) {
    if (err != error.MissingTag) warning.* = true;
    return null;
}

/// An absent camera setting can be estimated. A present setting with a
/// broken pointer, shape or value must not silently select that estimate.
pub fn cameraSetting(result: anytype) error{DamagedFile}!?@typeInfo(@TypeOf(result)).error_union.payload {
    return result catch |err| switch (err) {
        error.MissingTag => null,
        else => error.DamagedFile,
    };
}

pub fn jpegExif(jpeg: []const u8) !?Ifd {
    var markers = try @import("lossless_jpeg.zig").Markers.init(jpeg);
    while (markers.rest.len != 0) {
        const id, const payload = try markers.next();
        if (id == 0xda or id == 0xd9) break;
        if (id == 0xe1 and std.mem.startsWith(u8, payload, "Exif\x00\x00")) return try Ifd.root(payload[6..]);
    }
    return null;
}

pub const Ifd = struct {
    data: []const u8,
    order: Endian,
    rows: []const [12]u8,
    offset: usize = 0,
    linked: bool = true,
    pixels: ?[]const u8 = null,
    minimum: usize = 8,

    pub const empty = Ifd{ .data = &.{}, .order = .little, .rows = &.{}, .linked = false };

    pub fn root(data: []const u8) !Ifd {
        const order = try byteOrder(data);
        return init(data, order, word(data[4..], order));
    }

    pub fn init(data: []const u8, order: Endian, offset: usize) !Ifd {
        return checkedDirectory(data, order, offset, .standard);
    }

    pub fn versioned(data: []const u8, order: Endian, offset: usize) !Ifd {
        return checkedDirectory(data, order, offset, .versioned);
    }

    // CTMD and SR2 omit the four-byte next-directory link.
    pub fn packedDirectory(data: []const u8, offset: usize) !Ifd {
        return checkedDirectory(data, .little, offset, .packed_maker);
    }

    pub fn canonMakerNote(data: []const u8, order: Endian, offset: usize) !Ifd {
        return checkedDirectory(data, order, offset, .canon);
    }

    fn checkedDirectory(data: []const u8, order: Endian, offset: usize, comptime kind: enum { standard, versioned, canon, packed_maker }) !Ifd {
        const count: usize = short(try region(data, offset, 2), order);
        if (count > 1024) return error.InvalidDirectory;
        const linked = kind != .packed_maker;
        const dir = try region(data, offset, 2 + count * 12 + @as(usize, if (linked) 4 else 0));
        const rows = std.mem.bytesAsSlice([12]u8, dir[2..][0 .. count * 12]);
        // Camera and rewritten directories can be unsorted. A repeated
        // tag is ambiguous even if its first occurrence was out of order.
        var highest: u16 = 0;
        for (rows, 0..) |*row, i| {
            const tag = short(row, order);
            if (tag == 0 and kind == .standard) return error.InvalidDirectory;
            // Canon uses zero for both a private tag and an unused slot.
            if (tag == 0 and (kind == .canon or kind == .packed_maker) and std.mem.allEqual(u8, row, 0)) continue;
            if (tag <= highest) {
                for (rows[0..i]) |*prior| if (short(prior, order) == tag) return error.InvalidDirectory;
            } else highest = tag;
        }
        return .{ .data = data, .order = order, .rows = rows, .offset = offset, .linked = linked, .minimum = if (kind == .canon) offset else 8 };
    }

    pub fn overlaps(self: Ifd, start: usize, length: usize) bool {
        return start < self.offset + 2 + 12 * self.rows.len + @as(usize, if (self.linked) 4 else 0) and start + length > self.offset;
    }

    pub fn next(self: Ifd) usize {
        return if (self.linked) word(self.data[self.offset + 2 + 12 * self.rows.len ..], self.order) else 0;
    }

    pub fn exif(self: Ifd) !Ifd {
        const offset = try self.long(34665);
        const dir = try init(self.data, self.order, offset);
        if (self.overlaps(offset, 6 + dir.rows.len * 12)) return error.InvalidOffset;
        return dir;
    }

    pub fn cameraName(self: Ifd) ![]const u8 {
        return self.cameraText(if (self.find(272) != null) 272 else 50708);
    }

    pub fn isCamera(self: Ifd, model: []const u8) bool {
        for ([_]u16{ 272, 50708 }) |tag| {
            const name = self.cameraText(tag) catch continue;
            if (std.mem.eql(u8, std.mem.trim(u8, name, " "), model)) return true;
        }
        return false;
    }

    pub fn canonModel(self: Ifd, maker: Ifd, model: []const u8, id: u32) !bool {
        const code = try cameraSetting(maker.long(0x10));
        if (code) |v| if (v != 0 and v != 0xffffffff) return v == id;
        return self.isCamera(model);
    }

    pub fn cameraText(self: Ifd, tag: u16) ![]const u8 {
        const model = try self.values(tag, 2);
        if (model.len < 2 or model[model.len - 1] != 0) return error.InvalidDirectory;
        return model[0 .. model.len - 1];
    }

    // A name selects a measured profile. A broken pointer into another
    // directory must not turn a calibrated photo into an estimated one.
    pub fn checkCameraNames(self: Ifd) !void {
        for ([_]u16{ 271, 272 }) |tag| {
            const text = try cameraSetting(self.cameraText(tag)) orelse continue;
            if (text[0] == 0) return error.DamagedFile;
            for (text) |c| if (c != 0 and !std.ascii.isPrint(c)) return error.DamagedFile;
        }
    }

    pub fn find(self: Ifd, tag: u16) ?*const [12]u8 {
        for (self.rows) |*row| {
            if (short(row, self.order) == tag) return row;
        }
        return null;
    }

    pub fn get(self: Ifd, tag: u16) ?[]const u8 {
        return self.payload(self.find(tag) orelse return null) catch null;
    }

    pub fn values(self: Ifd, tag: u16, comptime kind: u16) ![]const u8 {
        const row = self.find(tag) orelse return error.MissingTag;
        return self.read(tag, kind, word(row[4..], self.order));
    }

    pub fn long(self: Ifd, tag: u16) !u32 {
        return word(try self.read(tag, 4, 1), self.order);
    }

    // TIFF 6.0, pp. 30-39. Apply defaults only to image fields, never to
    // an explicit invalid value or an unrelated maker tag with the same ID.
    pub fn scalar(self: Ifd, tag: u16) !u32 {
        const row = self.find(tag) orelse return switch (tag) {
            254 => 0,
            258, 259, 266, 274, 277, 284, 317, 339 => 1,
            278 => 0xffffffff,
            else => error.MissingTag,
        };
        return if (short(row[2..], self.order) == 4) self.long(tag) else short(try self.read(tag, 3, 1), self.order);
    }

    pub fn read(self: Ifd, tag: u16, comptime kind: u16, count: u32) ![]const u8 {
        const row = self.find(tag) orelse return error.MissingTag;
        if (short(row[2..], self.order) != kind or word(row[4..], self.order) != count)
            return error.InvalidDirectory;
        return self.payload(row);
    }

    pub fn payload(self: Ifd, row: *const [12]u8) ![]const u8 {
        const width: usize = switch (short(row[2..], self.order)) {
            1, 2, 6, 7 => 1,
            3, 8 => 2,
            4, 9, 11, 13 => 4,
            5, 10, 12, 16, 17 => 8,
            else => return error.UnsupportedType,
        };
        const size = width * word(row[4..], self.order);
        if (size <= 4) return row[8..][0..size];
        const start = word(row[8..], self.order);
        if (start < self.minimum or self.overlaps(start, size)) return error.InvalidOffset;
        if (self.pixels) |strip| {
            const pos = @intFromPtr(strip.ptr) - @intFromPtr(self.data.ptr);
            if (start < pos + strip.len and start + size > pos) return error.InvalidOffset;
        }
        return region(self.data, start, size);
    }

    // Preview and mask counts can vary independently of the sensor layout.
    pub fn subIfdOffsets(self: Ifd) ![]const u8 {
        const entry = self.find(330) orelse return error.MissingTag;
        const count = word(entry[4..], self.order);
        if (count == 0) return error.InvalidDirectory;
        // TIFF Technical Notes (1995), SubIFDs: IFD and LONG are both 32-bit offsets.
        return if (short(entry[2..], self.order) == 13) self.read(330, 13, count) else self.read(330, 4, count);
    }

    pub fn subIfds(self: Ifd) ![]const u8 {
        const offsets = try self.subIfdOffsets();
        for (0..offsets.len / 4) |i| {
            if (self.overlaps(word(offsets[4 * i ..], self.order), 6)) return error.InvalidOffset;
        }
        return offsets;
    }

    // Only skip well-formed, optional corrections on paths with no
    // implementation for this list. Opcode streams are always big-endian.
    pub fn optionalOpcodes(self: Ifd, tag: u16) !void {
        const entry = self.find(tag) orelse return;
        const list = try self.read(tag, 7, word(entry[4..], self.order));
        if (list.len < 4) return error.UnsupportedDng;
        var rest = list[4..];
        const count = word(list, .big);
        if (count > 256) return error.UnsupportedDng;
        for (0..count) |_| {
            if (rest.len < 16 or word(rest[8..], .big) & 1 == 0) return error.UnsupportedDng;
            const size = word(rest[12..], .big);
            if (size > rest.len - 16) return error.UnsupportedDng;
            rest = rest[16 + @as(usize, size) ..];
        }
        if (rest.len != 0) return error.UnsupportedDng;
    }

    pub fn matches(self: Ifd, tag: u16, comptime expected: []const u16) !bool {
        if (expected.len == 1) return try self.scalar(tag) == expected[0];
        const bytes = try self.read(tag, 3, expected.len);
        for (expected, 0..) |value, i| if (short(bytes[i * 2 ..], self.order) != value) return false;
        return true;
    }

    pub fn unit(self: Ifd, tag: u16, comptime expected: []const u32) !bool {
        if (self.find(tag) == null) return true;
        const bytes = try self.read(tag, 5, expected.len);
        for (expected, 0..) |value, i| {
            const den = word(bytes[i * 8 + 4 ..], self.order);
            if (den == 0 or word(bytes[i * 8 ..], self.order) != value * den) return false;
        }
        return true;
    }
};

const Q3 = struct { root: Ifd, raw: Ifd, orientation: u16, crop: [4]usize };

// DefaultUserCrop is a rectangle of fractions inside DefaultCrop, before
// orientation. Accept centred crops on pixel boundaries. Never round a
// malformed rectangle into a plausible export or silently drop the crop.
fn q3Crop(raw: Ifd) ![4]usize {
    if (raw.find(51125) == null) return .{ 0, 0, 9520, 6336 };
    const bounds = try raw.read(51125, 5, 4);
    var edges: [4]usize = undefined;
    for (&edges, [_]usize{ 6336, 9520, 6336, 9520 }, 0..) |*edge, span, i| {
        const num = word(bounds[8 * i ..], raw.order);
        const den = word(bounds[8 * i + 4 ..], raw.order);
        if (den == 0 or num > den or span * num % den != 0) return error.UnsupportedDng;
        edge.* = span * num / den;
    }
    const top, const left, const bottom, const right = edges;
    // Odd-sized centred rectangles leave one extra pixel on one side.
    if (top + bottom < 6335 or top + bottom > 6337 or left + right < 9519 or left + right > 9521 or bottom <= top or right <= left or
        bottom - top < 16 or right - left <= bottom - top) return error.UnsupportedDng;
    return .{ left, top, right - left, bottom - top };
}

fn q3Layout(data: []const u8) !Q3 {
    const main = try Ifd.root(data);
    const order = main.order;
    const version = try main.read(50706, 1, 4);
    if (version[0] != 1 or version[1] < 3 or
        !main.isCamera("LEICA Q3") or
        try main.scalar(254) != 1) return error.UnsupportedDng;

    // Accept only the verified 60 MP Bayer layout. Do not apply this to
    // linear DNGs or other Q3 resolution modes.
    const raw = try Ifd.init(data, order, word(try main.subIfds(), order));
    if (try raw.scalar(254) != 0 or
        try raw.scalar(256) != 9536 or try raw.scalar(257) != 6344 or
        !try raw.matches(262, &.{32803}) or !try raw.matches(277, &.{1}) or
        !try raw.matches(33421, &.{ 2, 2 }) or !std.mem.eql(u8, try raw.read(33422, 1, 4), "\x00\x01\x01\x02") or
        !try raw.matches(50829, &.{ 0, 0, 6344, 9536 }) or !try raw.matches(50719, &.{ 4, 4 }) or
        !try raw.matches(50720, &.{ 9520, 6336 }) or !try raw.unit(50718, &.{ 1, 1 }) or
        !try raw.unit(50780, &.{1}) or
        raw.find(50710) != null or raw.find(51009) != null) return error.UnsupportedDng;
    if (raw.find(51008) != null) {
        const first = try raw.read(51008, 7, 28);
        // The only companion opcode observed is FixBadPixelsConstant.
        if (word(first, .big) != 1 or word(first[4..], .big) != 4 or word(first[8..], .big) != 0x01030000 or
            word(first[12..], .big) != 0 or word(first[16..], .big) != 8)
            return error.UnsupportedDng;
    }
    return .{ .root = main, .raw = raw, .orientation = (Rotation.fromImage(main, raw) catch return error.UnsupportedDng).tag(), .crop = try q3Crop(raw) };
}

// A full Q3 JPEG can go straight to ImageIO without a thumbnail buffer.
// Leave orientation to its container. A digital crop needs the RAW picture.
pub fn q3Preview(data: []const u8) ![]const u8 {
    const layout = try q3Layout(data);
    if (layout.crop[2] != 9520 or layout.crop[3] != 6336) return error.CroppedPreview;
    if (layout.orientation != 1) return error.UnsupportedDng;
    const order = layout.root.order;
    const dirs = try layout.root.read(330, 4, 3);
    const jpeg = try Ifd.init(data, order, word(dirs[8..], order));
    if (try jpeg.scalar(254) != 1 or !try jpeg.matches(259, &.{7}) or
        try jpeg.scalar(256) != 9520 or try jpeg.scalar(257) != 6336)
        return error.UnsupportedDng;
    return region(data, try jpeg.scalar(273), try jpeg.scalar(279));
}

// Original sensor order, before defect correction, black subtraction or crop.
pub fn q3Strip(data: []const u8) ![]const u8 {
    const raw = (try q3Layout(data)).raw;
    if (!try raw.matches(258, &.{14}) or !try raw.matches(259, &.{7}) or
        try raw.scalar(278) < 6344 or
        raw.find(324) != null or raw.find(325) != null or
        raw.find(50974) != null or raw.find(50975) != null or raw.find(52547) != null or
        (raw.find(50711) != null and !try raw.matches(50711, &.{1}))) return error.UnsupportedDng;
    const offset = try raw.scalar(273);
    const count = try raw.scalar(279);
    return region(data, offset, count);
}

// Q3 interpolation uses ISO when available. Only reference comparisons
// require a particular sensitivity.
pub fn q3ImportIso(data: []const u8) !u32 {
    return sensitivity((try q3Layout(data)).root);
}

pub export fn sg_q3_profile_supported(bytes: [*]const u8, len: usize, imported: bool) bool {
    const data = bytes[0..len];
    const iso = q3ImportIso(data) catch return false;
    _ = q3Geometry(data) catch return false;
    _ = q3Calibration(data) catch return false;
    // A strip outside the file is damage, not another layout.
    _ = q3Strip(data) catch |err| if (err != error.InvalidOffset) return false;
    return iso >= 100 and iso <= @as(u16, if (imported) 500 else 50000);
}

pub fn cameraIso(exif: Ifd) !u32 {
    if (exif.find(34855) == null and exif.find(34865) == null and
        exif.find(34866) == null and exif.find(34867) == null) return 0;
    if (try cameraSetting(exif.read(34855, 3, 1))) |v| {
        if (short(v, exif.order) == 0) return error.DamagedFile;
    }
    return exifSensitivity(exif) catch error.DamagedFile;
}

pub fn sensitivity(root: Ifd) !u32 {
    return exifSensitivity(try root.exif());
}

// Some files retain only the wider sensitivity field. Keep zero for
// unknown sensitivity at the call site, never as a measured gain.
pub fn exifSensitivity(exif: Ifd) !u32 {
    const iso = if (exif.find(34855) != null) short(try exif.read(34855, 3, 1), exif.order) else 0;
    // A single declared sensitivity has an unambiguous LONG counterpart.
    // Check both representations even when the SHORT did not overflow.
    if (exif.find(34864) != null) {
        const kind = short(try exif.read(34864, 3, 1), exif.order);
        if (kind >= 1 and kind <= 3) {
            const tag = 34864 + kind;
            if (exif.find(tag) != null) {
                const value = word(try exif.read(tag, 4, 1), exif.order);
                if (value == 0 or value == 65535 or value == 0xffffffff or (iso != 0 and @min(value, 65535) != iso)) return error.UnsupportedDng;
                return value;
            }
            if (iso == 65535) return error.UnsupportedDng;
        }
    }
    if (iso != 0 and iso != 65535) return iso;
    // PhotographicSensitivity overflow. Prefer ISOSpeed, then RecommendedExposureIndex.
    for ([_]u16{ 34867, 34866, 34865 }) |tag| {
        if (exif.find(tag) == null) continue;
        const value = word(try exif.read(tag, 4, 1), exif.order);
        if (value != 0 and value != 65535 and value != 0xffffffff and (iso == 0 or value > 65535)) return value;
    }
    return error.UnsupportedDng;
}

pub const Q3Calibration = struct {
    noise: ?@import("raw_noise.zig").Model = null,
    profile: dcp.Profile,
    neutral: [3]f64,
};

pub fn colourMatrix(root: Ifd, tag: u16) ![9]f64 {
    const bytes = try root.read(tag, 10, 9);
    var matrix: [9]f64 = undefined;
    for (&matrix, 0..) |*value, i| {
        const num: i32 = @bitCast(word(bytes[8 * i ..], root.order));
        const den: i32 = @bitCast(word(bytes[8 * i + 4 ..], root.order));
        if (den <= 0) return error.UnsupportedDng;
        value.* = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
        if (@abs(value.*) > 4 or (i % 4 == 0 and value.* <= 0)) return error.UnsupportedDng;
    }
    return matrix;
}

// Offline probe only. Accept the observed rectangular RGGB levels and
// unadjusted two-illuminant calibration independently of warp eligibility.
pub fn q3Calibration(data: []const u8) !Q3Calibration {
    const layout = try q3Layout(data);
    const raw = layout.raw;
    const root = layout.root;
    const order = raw.order;
    if (!try raw.matches(50711, &.{1}) or !try raw.matches(50713, &.{ 2, 2 }) or
        !try raw.matches(50714, &.{ 512, 512, 512, 512 }) or
        word(try raw.read(50717, 4, 1), order) != 16383 or
        (raw.find(50733) != null and word(try raw.read(50733, 4, 1), order) != 0)) return error.UnsupportedDng;
    const op = try raw.read(51008, 7, 28);
    if (word(op[20..], .big) != 0 or word(op[24..], .big) != 0) return error.UnsupportedDng;

    for (root.rows) |*row| switch (short(row, order)) {
        50706...50708, 50721, 50722, 50728, 50730...50732, 50734, 50778, 50779 => {},
        else => |tag| if (!previewTag(tag)) return error.UnsupportedDng,
    };
    for (raw.rows) |*row| switch (short(row, order)) {
        254, 256...259, 262, 273, 277...279, 284, 33421, 33422, 50711, 50713, 50714, 50717...50720, 50733, 50738, 50780, 50829, 51008, 51022, 51041, 51125 => {},
        else => |tag| if (!descriptive(tag)) return error.UnsupportedDng,
    };
    const light1 = short(try root.read(50778, 3, 1), order);
    const light2 = short(try root.read(50779, 3, 1), order);
    const baseline = try root.read(50730, 10, 1);
    if (word(baseline, order) != 0 or @as(i32, @bitCast(word(baseline[4..], order))) <= 0 or
        !try root.unit(50731, &.{1}) or !try root.unit(50732, &.{1}) or !try root.unit(50734, &.{1}) or
        light1 != 17 or light2 != 21) return error.UnsupportedDng;

    const bytes = try root.read(50728, 5, 3);
    var neutral: [3]f64 = undefined;
    for (&neutral, 0..) |*value, i| {
        const num = word(bytes[8 * i ..], order);
        const den = word(bytes[8 * i + 4 ..], order);
        if (num == 0 or num > den) return error.UnsupportedDng;
        value.* = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
        if (value.* < 0.001) return error.UnsupportedDng;
    }
    if (neutral[1] != 1) return error.UnsupportedDng;
    return .{
        .noise = @import("raw_noise.zig").fromDng(raw) catch null,
        .profile = .{
            .matrix1 = try colourMatrix(root, 50721),
            .matrix2 = try colourMatrix(root, 50722),
            .illuminant1 = light1,
            .illuminant2 = light2,
        },
        .neutral = neutral,
    };
}

pub const Q3Geometry = struct {
    grid: [17]f64,
    corrected: bool,
    lens_warning: bool,
    orientation: u16,
    crop: [4]usize,

    pub fn remaining(self: *const Q3Geometry) Rotation {
        return (Rotation.fromTag(self.orientation) catch unreachable).afterPortrait();
    }
};

// External geometry and the standalone Q3 probe use the upright grid.
pub fn q3Geometry(data: []const u8) !Q3Geometry {
    var result = try q3SensorGeometry(data);
    if (result.orientation >= 5) {
        const w, const h, const cx, const cy = result.grid[0..4].*;
        result.grid[0..4].* = .{ h, w, cy, w - 1 - cx };
    }
    return result;
}

// Interpolation rounds at the warp grid. Keep that grid fixed when an
// editor changes orientation and turn the picture after lens correction.
pub fn q3SensorGeometry(data: []const u8) !Q3Geometry {
    const layout = try q3Layout(data);
    const raw = layout.raw;
    const orientation = layout.orientation;
    var result: [17]f64 = undefined;
    const corrected = if (q3Optics(raw, &result)) true else |_| blk: {
        for (0..3) |i| result[5 + i * 4 ..][0..4].* = .{ 1, 0, 0, 0 };
        break :blk false;
    };
    const left, const top, const width, const height = layout.crop;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const cx: f64 = @floatFromInt(4764 - left);
    const cy: f64 = @floatFromInt(3168 - top);
    result[0..4].* = .{ w, h, cx, cy };
    result[4] = std.math.hypot(@as(f64, 9536 / 2), @as(f64, 6344 / 2));
    return .{ .grid = result, .corrected = corrected, .lens_warning = !corrected and raw.find(51022) != null, .orientation = orientation, .crop = layout.crop };
}

fn q3Optics(raw: Ifd, result: *[17]f64) !void {
    const list = try raw.read(51022, 7, 184);
    if (word(list, .big) != 1 or word(list[4..], .big) != 1 or
        word(list[8..], .big) != 0x01030000 or word(list[12..], .big) > 1 or
        word(list[16..], .big) != 164 or !try warp(list[20..], 3)) return error.InvalidWarp;

    const params = list[24..];
    for (0..3) |i| {
        const k = result[5 + i * 4 ..][0..4];
        for (0..6) |j| {
            const value: f64 = @bitCast(std.mem.readInt(u64, params[(i * 6 + j) * 8 ..][0..8], .big));
            if (!std.math.isFinite(value)) return error.InvalidWarp;
            if (j < 4) k[j] = value else if (value != 0) return error.InvalidWarp;
        }
        // Conservative bounds for an inward, non-folding map on [0,1].
        // The kernel ROI assumes a decreasing scale between 0.88 and 1.
        if (k[0] > 1 or k[1] > 0 or 2 * k[2] + 3 * @max(0, k[3]) > 0 or
            k[0] + k[1] + k[2] + k[3] < 0.88 or
            k[0] + 3 * k[1] + 5 * k[2] + 7 * @min(0, k[3]) <= 0) return error.InvalidWarp;
    }
    for (0..2) |axis| {
        const center: f64 = @bitCast(std.mem.readInt(u64, params[144 + axis * 8 ..][0..8], .big));
        if (center != 0.5) return error.InvalidCenter;
    }
}

// The external geometry describes the upright crop in pixel indices.
pub export fn sg_q3_geometry(bytes: [*]const u8, len: usize, values: *[17]f64) bool {
    const geometry = q3Geometry(bytes[0..len]) catch return false;
    // Core Image supplies a full-frame warp, with no user-crop origin.
    if (!geometry.corrected or geometry.crop[2] != 9520 or geometry.crop[3] != 6336) return false;
    values.* = geometry.grid;
    const axes = @import("render.zig").Axes.fromTag(geometry.remaining().tag()).?;
    if (axes.reverse_x) values[2] = values[0] - 1 - values[2];
    if (axes.reverse_y) values[3] = values[1] - 1 - values[3];
    return true;
}

// Nikon ZR lossless, upright full frame. A required correction alone does
// not imply that the metadata or the decoder crop match this lens model.
pub fn zrRatio(bytes: []const u8, offset: usize) !f64 {
    const num = std.mem.readInt(i32, bytes[offset..][0..4], .little);
    const den = std.mem.readInt(i32, bytes[offset + 4 ..][0..4], .little);
    if (den <= 0) return error.InvalidWarp;
    return @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
}

const ZrArea = @import("zr_frame.zig").Area;
pub const ZrLayout = struct { estimated: bool = false, area: ZrArea = ZrArea.fx, rotation: Rotation = .none, root: Ifd, raw: Ifd, records: Ifd, lens: zr_lens.Lens, skipped_lens: bool = false, lens_warning: bool = false };

// Ignore reduced JPEGs and masks. Never infer the sensor from the
// position of the SubIFD, the model string or the preview dimensions.
pub fn nefRaw(main: Ifd) !Ifd {
    if (main.find(50706) != null or try main.scalar(254) != 1)
        return error.UnsupportedNef;
    if (main.find(330) == null) return error.UnsupportedNef;
    const children = try main.subIfds();
    var sensor: ?Ifd = null;
    for (0..children.len / 4) |i| {
        const child = try Ifd.init(main.data, main.order, word(children[4 * i ..], main.order));
        if (try child.scalar(254) != 0) continue;
        if (sensor != null) return error.UnsupportedNef;
        sensor = child;
    }
    const raw = sensor orelse return error.UnsupportedNef;
    const older = raw.find(0xc7d5) == null;
    if ((!try raw.matches(259, &.{34713}) and !(older and try raw.matches(259, &.{1}))) or
        !try raw.matches(262, &.{32803}) or
        !try raw.matches(277, &.{1}) or
        !try raw.matches(33421, &.{ 2, 2 })) return error.UnsupportedNef;
    const colours = try raw.read(33422, 1, 4);
    if (!std.mem.eql(u8, colours, "\x00\x01\x01\x02") and
        !(older and (std.mem.eql(u8, colours, "\x02\x01\x01\x00") or
            std.mem.eql(u8, colours, "\x01\x02\x00\x01") or
            std.mem.eql(u8, colours, "\x01\x00\x02\x01"))))
        return error.UnsupportedNef;
    return raw;
}

pub fn nefInfo(raw: Ifd) !Ifd {
    const entry = raw.find(0xc7d5) orelse return error.OlderNef;
    const info = raw.read(0xc7d5, 7, word(entry[4..], raw.order)) catch return error.DamagedFile;
    if (!std.mem.startsWith(u8, info, "Nikon\x00")) return error.DamagedFile;
    const version = nefVersion(info) orelse return error.UnsupportedNef;
    const records = try Ifd.root(info[10..]);
    if (records.order != .little or
        (version != 1 and records.find(13) == null)) return error.UnsupportedNef;
    return records;
}

pub fn zrLayout(data: []const u8, purpose: enum { mandatory, profile }) !ZrLayout {
    const main = try Ifd.root(data);
    const raw = try nefRaw(main);
    const records = try nefInfo(raw);
    try main.checkCameraNames();
    const rotation = Rotation.fromImage(main, raw) catch return error.DamagedFile;
    const w = word(raw.read(256, 4, 1) catch return error.DamagedFile, main.order);
    const h = word(raw.read(257, 4, 1) catch return error.DamagedFile, main.order);
    if (records.find(13) == null and records.find(10) == null) return error.OlderNef;
    const compression = records.read(13, 7, 8) catch return error.DamagedFile;
    if (!std.mem.startsWith(u8, compression, "0100")) return error.DamagedFile;
    switch (short(compression[4..], .little)) {
        13, 14 => return error.HighEfficiency,
        3 => if (!try raw.matches(258, &.{14})) return error.UnsupportedNef,
        else => return error.UnsupportedNef,
    }
    const crop = try cameraSetting(activeArea(records, w, h));
    const estimated = crop == null;
    if (purpose == .mandatory and estimated) return error.UnsupportedNef;
    const area = crop orelse try ZrArea.checked(w, h, .{ 0, 0, w, h });
    const policy: LensPolicy = if (purpose == .mandatory) .mandatory else if (isZr(main)) .zr_profile else .capture;
    const lens = zrOptics(records, policy) catch |err| {
        if (policy == .mandatory) return err;
        return .{ .lens_warning = err != error.MissingTag, .estimated = estimated, .area = area, .rotation = rotation, .root = main, .raw = raw, .records = records, .skipped_lens = true, .lens = .{ .shift = @splat(0), .radial = .{ 1, 0, 0, 0 }, .red = @splat(0), .blue = @splat(0) } };
    };
    return .{ .estimated = estimated, .area = area, .rotation = rotation, .root = main, .raw = raw, .records = records, .lens = lens };
}

fn activeArea(records: Ifd, w: usize, h: usize) !ZrArea {
    const crop = try records.read(11, 7, 14);
    if (!std.mem.startsWith(u8, crop, "0100")) return error.UnsupportedNef;
    var bounds: [4]usize = undefined;
    for (&bounds, 0..) |*value, i| value.* = short(crop[4 + 2 * i ..], .little);
    return ZrArea.checked(w, h, bounds);
}

const LensPolicy = enum { mandatory, zr_profile, capture };

pub fn zrOptics(records: Ifd, policy: LensPolicy) !zr_lens.Lens {
    const d = try records.read(5, 7, 84);
    const ca = try records.read(7, 7, 104);
    const shift = try records.read(8, 7, 24);
    // In the optional mode Lightroom keeps the lateral CA map and
    // leaves the green plane unwarped with profile corrections off.
    const enabled = policy == .capture and std.mem.startsWith(u8, d, "0100\x01\x01");
    const optional = policy != .mandatory and std.mem.startsWith(u8, d, "0100\x02\x01");
    if ((!enabled and !optional and !std.mem.startsWith(u8, d, "0100\x03\x01")) or !std.mem.startsWith(u8, ca, "0100\x01\x02") or
        !std.mem.startsWith(u8, shift, "0100") or
        d[16] != 4 or ca[16] != 3 or ca[52] != 3 or
        try zrRatio(d, 8) != 88474.0 / 4096.0 or try zrRatio(ca, 8) != 88474.0 / 4096.0 or
        try zrRatio(d, 44) != 0 or try zrRatio(d, 52) != 0 or try zrRatio(ca, 36) != 0 or try zrRatio(ca, 72) != 0)
        return error.UnsupportedNef;

    const scale = try zrRatio(d, 64);
    if (scale <= -1) return error.InvalidWarp;
    return .{
        .shift = .{ try zrRatio(shift, 4), try zrRatio(shift, 12) },
        .radial = if (optional) .{ 1, 0, 0, 0 } else .{ 1 / (1 + scale), try zrRatio(d, 36), try zrRatio(d, 28), try zrRatio(d, 20) },
        .red = .{ try zrRatio(ca, 44), try zrRatio(ca, 28), try zrRatio(ca, 20) },
        .blue = .{ try zrRatio(ca, 80), try zrRatio(ca, 64), try zrRatio(ca, 56) },
    };
}

fn zrRectilinear(lens: zr_lens.Lens) ![17]f64 {
    if (@abs(lens.shift[0]) > 64 or @abs(lens.shift[1]) > 64 or
        lens.radial[0] < 1 or lens.radial[0] > 1.1 or lens.radial[1] >= 0 or lens.radial[2] < 0)
        return error.InvalidWarp;
    for ([_][3]f64{ lens.red, lens.blue }) |terms| {
        // For 0 <= r <= 1, r^3 <= r^2. The correction is a convex
        // combination of these three sums even when terms cancel.
        const partial = terms[0] + terms[1];
        if (@max(@abs(terms[0]), @abs(partial), @abs(partial + terms[2])) > 0.0012)
            return error.InvalidWarp;
    }

    const map = zr_lens.project(lens, 6064, 4040, 6048, 4032);
    const cx = map.cx - 8;
    const cy = map.cy - 4;
    // The short edge is always nearer than either long-axis boundary.
    // Allow for pixel centres and the last complete preview row.
    const edge = (@min(cy, 4032 - cy) - 2) / map.radius;
    var values: [17]f64 = undefined;
    values[0..5].* = .{ 6048, 4032, cx, cy, map.radius };
    for (map.planes, 0..) |p, i| {
        // Bound the actual projected scale and radial derivative over
        // squared radius [0,1]. Limit edge extension to about one pixel.
        if (p[1] + 2 * @max(0, p[2]) + 3 * @max(0, p[3]) > 0 or
            p[0] > 1.1 or zr_lens.scale(p, 1) < 0.89 or
            p[0] + 3 * p[1] + 5 * @min(0, p[2]) + 7 * @min(0, p[3]) <= 0 or
            zr_lens.scale(p, edge * edge) > 1.0005) return error.InvalidWarp;
        values[5 + 4 * i ..][0..4].* = p;
    }
    return values;
}

// The offline reference profile and its fixed projection are ZR-only.
pub fn isZr(main: Ifd) bool {
    return main.isCamera("NIKON ZR");
}

pub export fn sg_zr_rectilinear(bytes: [*]const u8, len: usize, values: *[17]f64) bool {
    const layout = zrLayout(bytes[0..len], .mandatory) catch return false;
    if (!isZr(layout.root) or layout.rotation != .none or !std.meta.eql(layout.area, ZrArea.fx)) return false;
    values.* = zrRectilinear(layout.lens) catch return false;
    return true;
}

pub fn zrPair(data: []u8, offset: usize, num: i32, den: u32) void {
    put(data, offset, @bitCast(num), .little);
    put(data, offset + 4, den, .little);
}

pub fn zrFixture() [248 + 976]u8 {
    var data: [248 + 976]u8 = @splat(0);
    @memcpy(data[0..4], "II*\x00");
    put(&data, 4, 8, .little);
    data[8] = 4;
    field(&data, 10, .little, 254, 4, 1, 1);
    field(&data, 22, .little, 272, 2, 9, 64);
    field(&data, 34, .little, 274, 3, 1, 1);
    field(&data, 46, .little, 330, 4, 6, 76);
    @memcpy(data[64..73], "NIKON ZR\x00");
    for (0..6) |i| put(&data, 76 + 4 * i, if (i == 1) 120 else 100, .little);
    data[100] = 1;
    field(&data, 102, .little, 254, 4, 1, 1);
    data[120] = 10;
    field(&data, 122, .little, 254, 4, 1, 0);
    field(&data, 134, .little, 256, 4, 1, 6064);
    field(&data, 146, .little, 257, 4, 1, 4040);
    field(&data, 158, .little, 258, 3, 1, 14);
    field(&data, 170, .little, 259, 3, 1, 34713);
    field(&data, 182, .little, 262, 3, 1, 32803);
    field(&data, 194, .little, 277, 3, 1, 1);
    field(&data, 206, .little, 33421, 3, 2, 0x00020002);
    field(&data, 218, .little, 33422, 1, 4, 0x02010100);
    field(&data, 230, .little, 0xc7d5, 7, 976, 248);
    @memcpy(data[248..262], "Nikon\x00\x01\x03\x00\x00II*\x00");
    const info = data[258..];
    put(info, 4, 8, .little);
    info[8] = 5;
    field(info, 10, .little, 5, 7, 84, 80);
    field(info, 22, .little, 7, 7, 104, 164);
    field(info, 34, .little, 8, 7, 24, 268);
    field(info, 46, .little, 11, 7, 14, 292);
    field(info, 58, .little, 13, 7, 8, 306);
    @memcpy(info[80..86], "0100\x03\x01");
    @memcpy(info[164..170], "0100\x01\x02");
    @memcpy(info[268..272], "0100");
    @memcpy(info[292..296], "0100");
    @memcpy(info[306..312], "0100\x03\x00");
    put(info, 296, 0x00040008, .little);
    put(info, 300, 4032 * 65536 + 6048, .little);
    info[96] = 4;
    info[180] = 3;
    info[216] = 3;
    zrPair(info, 88, 88474, 4096);
    zrPair(info, 172, 88474, 4096);
    zrPair(info, 272, -1, 2);
    zrPair(info, 280, 1, 4);
    for ([_]i32{ -1, 6, -12, 0, 0 }, 0..) |n, i| zrPair(info, 100 + 8 * i, n, 64);
    zrPair(info, 144, -1, 32);
    for ([_]i32{ 1, 2, 0, 3, 4, 5, 0, 6 }, 0..) |n, i| zrPair(info, 184 + 8 * i + (i / 4) * 4, n, 65536);
    return data;
}

test "NEF selects the mosaic by tags and validates its own active area" {
    var data = zrFixture();
    data[71] = '8';
    data[255] = 2;
    put(&data, 76, 120, .little);
    put(&data, 80, 100, .little);
    put(&data, 142, 8272, .little);
    put(&data, 154, 5520, .little);
    const info = data[258..];
    put(info, 296, 0x00080008, .little);
    put(info, 300, 5504 * 65536 + 8256, .little);
    info[84] = 1;
    const optional = try zrLayout(&data, .profile);
    try std.testing.expect(!optional.skipped_lens);
    try std.testing.expect(optional.lens.radial[0] != 1);
    info[84] = 3;
    try std.testing.expectEqual([4]usize{ 8, 8, 8256, 5504 }, (try zrLayout(&data, .profile)).area.active());
    for (0..data.len) |n| {
        if (zrLayout(data[0..n], .profile)) |_| return error.AcceptedTruncation else |_| {}
    }
    put(&data, 80, 120, .little);
    try std.testing.expectError(error.UnsupportedNef, zrLayout(&data, .profile));
    put(&data, 80, 100, .little);
    put(info, 300, 5504 * 65536 + 8258, .little);
    try std.testing.expectError(error.DamagedFile, zrLayout(&data, .profile));
    try std.testing.expectError(error.DamagedFile, zrLayout(&data, .mandatory));
    for ([_]u8{ 13, 14 }) |mode| {
        info[310] = mode;
        try std.testing.expectError(error.HighEfficiency, zrLayout(&data, .profile));
    }
}

test "ZR geometry requires upright lossless capture and bounded per-channel map" {
    var data = zrFixture();
    const info = data[258..];
    var result: [17]f64 = undefined;
    try std.testing.expect(sg_zr_rectilinear(&data, data.len, &result));
    // Omitted corrections are normal. A broken record needs a warning.
    info[22] = 12;
    const omitted = try zrLayout(&data, .profile);
    try std.testing.expect(omitted.skipped_lens and !omitted.lens_warning);
    info[22] = 7;
    info[24] = 1;
    try std.testing.expect((try zrLayout(&data, .profile)).lens_warning);
    info[24] = 7;
    for ([_]u8{ 2, 3, 4, 5, 6, 7, 8 }) |tag| {
        data[42] = tag;
        try std.testing.expectEqual(tag, (try zrLayout(&data, .profile)).rotation.tag());
        try std.testing.expect(!sg_zr_rectilinear(&data, data.len, &result));
    }
    data[42] = 1;
    // A full-size active crop on a DX strip would overrun its last row.
    put(&data, 142, 4000, .little);
    put(&data, 154, 2672, .little);
    try std.testing.expectError(error.DamagedFile, zrLayout(&data, .profile));
    try std.testing.expectError(error.DamagedFile, zrLayout(&data, .mandatory));
    put(info, 296, 0x00080008, .little);
    put(info, 300, 2656 * 65536 + 3984, .little);
    info[84] = 1;
    const uncorrected = try zrLayout(&data, .profile);
    try std.testing.expect(uncorrected.skipped_lens);
    try std.testing.expectEqual([4]f64{ 1, 0, 0, 0 }, uncorrected.lens.radial);
    try std.testing.expectError(error.UnsupportedNef, zrLayout(&data, .mandatory));
    info[310] = 14;
    try std.testing.expectError(error.HighEfficiency, zrLayout(&data, .profile));
    info[310] = 3;
    info[84] = 2;
    const dx = try zrLayout(&data, .profile);
    try std.testing.expectEqual([4]usize{ 8, 8, 3984, 2656 }, dx.area.active());
    try std.testing.expectEqual([4]f64{ 1, 0, 0, 0 }, dx.lens.radial);
    try std.testing.expect(!sg_zr_rectilinear(&data, data.len, &result));
    info[84] = 3;
    put(&data, 142, 6064, .little);
    put(&data, 154, 4040, .little);
    put(info, 296, 0x00040008, .little);
    put(info, 300, 4032 * 65536 + 6048, .little);
    try std.testing.expectEqual([2]f64{ 6048, 4032 }, result[0..2].*);
    try std.testing.expectApproxEqAbs(3023.499917532575, result[2], 1e-10);
    try std.testing.expectApproxEqAbs(2016.250061896509, result[3], 1e-10);
    try std.testing.expectApproxEqAbs(1.03125857275280, result[5], 1e-12);
    try std.testing.expectApproxEqAbs(1.03121153983034, result[9], 1e-12);
    try std.testing.expectApproxEqAbs(1.03130516443355, result[13], 1e-12);
    info[84] = 2;
    try std.testing.expect(!sg_zr_rectilinear(&data, data.len, &result));
    const optional = try zrLayout(&data, .profile);
    try std.testing.expectEqual([4]f64{ 1, 0, 0, 0 }, optional.lens.radial);
    try std.testing.expect(optional.lens.red[0] != 0);
    info[84] = 3;
    // Larger shifts occur in lossless frames. Reject both infeasible
    // shifts and a single channel that would sample beyond the crop.
    zrPair(info, 272, 45, 1);
    try std.testing.expect(sg_zr_rectilinear(&data, data.len, &result));
    try std.testing.expectApproxEqAbs(3024 + 45.0 * 6064.0 / 6063.0, result[2], 1e-10);
    zrPair(info, 272, 65, 1);
    try std.testing.expect(!sg_zr_rectilinear(&data, data.len, &result));
    zrPair(info, 272, -1, 2);
    zrPair(info, 208, 1, 32);
    try std.testing.expect(!sg_zr_rectilinear(&data, data.len, &result));
    zrPair(info, 208, 3, 65536);
    const sentinel: [17]f64 = @splat(-99);
    result = sentinel;
    for (0..data.len) |len| try std.testing.expect(!sg_zr_rectilinear(&data, len, &result));
    data[110] ^= 2; // An unknown preview leaves the sensor and its warp intact.
    try std.testing.expect(sg_zr_rectilinear(&data, data.len, &result));
    result = sentinel;
    // Orientation, model, subfile, mosaic, directory length, correction
    // flags, unbounded scale, zero denominator, CA order, shift and crop.
    for ([_]usize{
        42,        64,        142,       166,       226,       234,       258 + 84, 258 + 100, 258 + 276, 258 + 144,
        258 + 168, 258 + 200, 258 + 216, 258 + 273, 258 + 296, 258 + 310,
    }) |offset| {
        data[offset] ^= 2;
        try std.testing.expect(!sg_zr_rectilinear(&data, data.len, &result));
        try std.testing.expectEqual(sentinel, result);
        data[offset] ^= 2;
    }
}

test "ZR bounds the composed mapping, allowing opposing colour coefficients" {
    var lens = zr_lens.Lens{
        .shift = .{ 11, 26 },
        .radial = .{ 1.053, -0.236, 0.123, -0.011 },
        .red = .{ 0.00045, -0.00055, 0.00023 },
        .blue = @splat(0),
    };
    _ = try zrRectilinear(lens);
    lens.shift[1] = 60;
    try std.testing.expectError(error.InvalidWarp, zrRectilinear(lens));
    lens.shift[1] = 0;
    lens.radial[1] = -0.13;
    try std.testing.expectError(error.InvalidWarp, zrRectilinear(lens));
    lens.radial[1] = -0.5;
    try std.testing.expectError(error.InvalidWarp, zrRectilinear(lens));
}

fn put(data: []u8, offset: usize, value: u32, order: Endian) void {
    std.mem.writeInt(u32, data[offset..][0..4], value, order);
}

pub fn field(data: []u8, offset: usize, order: Endian, tag: u16, kind: u16, count: u32, value: u32) void {
    std.mem.writeInt(u16, data[offset..][0..2], tag, order);
    std.mem.writeInt(u16, data[offset + 2 ..][0..2], kind, order);
    put(data, offset + 4, count, order);
    put(data, offset + 8, value, order);
}

fn fixture(order: Endian, child: bool) [176]u8 {
    var data: [176]u8 = @splat(0);
    @memcpy(data[0..4], if (order == .little) "II*\x00" else "MM\x00*");
    put(&data, 4, 8, order);
    std.mem.writeInt(u16, data[8..10], if (child) 2 else 4, order);
    if (child) {
        field(&data, 10, order, 330, 4, 1, 40);
        std.mem.writeInt(u16, data[40..42], 3, order);
    }
    const image: usize = if (child) 42 else 10;
    field(&data, image, order, 254, 4, 1, 0);
    field(&data, image + 12, order, 262, 3, 1, 0);
    std.mem.writeInt(u16, data[image + 20 ..][0..2], 32803, order);
    const version: usize = if (child) 22 else 34;
    field(&data, version, order, 50706, 1, 4, 0);
    put(&data, version + 8, 0x01040000, .big);
    field(&data, if (child) 66 else 46, order, 51022, 7, 88, 88);
    put(&data, 88, 1, .big);
    put(&data, 92, 1, .big);
    put(&data, 96, 0x01030000, .big);
    put(&data, 104, 68, .big);
    put(&data, 108, 1, .big);
    std.mem.writeInt(u64, data[112..120], @bitCast(@as(f64, 1)), .big);
    std.mem.writeInt(u64, data[120..128], @bitCast(@as(f64, -0.02)), .big);
    std.mem.writeInt(u64, data[160..168], @bitCast(@as(f64, 0.5)), .big);
    std.mem.writeInt(u64, data[168..176], @bitCast(@as(f64, 0.5)), .big);
    return data;
}

test "DNG mandatory warp in either byte order, root or direct SubIFD" {
    for ([_]Endian{ .little, .big }) |order| {
        for ([_]bool{ false, true }) |child| {
            var bytes = fixture(order, child);
            try std.testing.expect(dngRequiresWarp(&bytes));
            for (0..bytes.len) |n| try std.testing.expect(!dngRequiresWarp(bytes[0..n]));
            put(&bytes, 100, 2, .big); // Skippable only at preview quality.
            try std.testing.expect(dngRequiresWarp(&bytes));
            put(&bytes, 100, 1, .big);
            try std.testing.expect(!dngRequiresWarp(&bytes));
            put(&bytes, 100, 0, .big);
            put(&bytes, if (child) 50 else 18, 1, order);
            try std.testing.expect(!dngRequiresWarp(&bytes));
        }
    }
}

test "DNG rejects invalid directories, bogus sizes, truncated lists, identity and invalid coefficients" {
    const cases = [_][2]u32{
        .{ 0, 0 },            .{ 4, 0xffffffff },  .{ 8, 0xffff0000 },  .{ 30, 0x00060000 },
        .{ 42, 0 },           .{ 50, 0xffffffff }, .{ 54, 0xffffffff }, .{ 88, 2 },
        .{ 88, 0xffffffff },  .{ 92, 2 },          .{ 96, 0 },          .{ 104, 0xffffffff },
        .{ 108, 0 },          .{ 108, 3 },         .{ 112, 0 },         .{ 120, 0x7ff00000 },
        .{ 160, 0x40000000 },
    };
    for (cases) |pair| {
        var bytes = fixture(.big, false);
        put(&bytes, pair[0], pair[1], .big);
        try std.testing.expect(!dngRequiresWarp(&bytes));
    }
    var identity = fixture(.big, false);
    @memset(identity[120..128], 0);
    try std.testing.expect(!dngRequiresWarp(&identity));
    var cycle = fixture(.little, true);
    put(&cycle, 18, 8, .little);
    try std.testing.expect(!dngRequiresWarp(&cycle));
    put(&cycle, 14, 0xffffffff, .little);
    try std.testing.expect(!dngRequiresWarp(&cycle));
}

test "DNG follows a SubIFD array and skips preceding opcodes for linear raw" {
    var bytes: [224]u8 = @splat(0);
    const original = fixture(.big, true);
    @memcpy(bytes[0..92], original[0..92]);
    field(&bytes, 10, .big, 330, 13, 2, 208);
    put(&bytes, 208, 192, .big);
    put(&bytes, 212, 40, .big);
    std.mem.writeInt(u16, bytes[62..64], 34892, .big);
    field(&bytes, 66, .big, 51022, 7, 104, 88);
    put(&bytes, 88, 2, .big);
    put(&bytes, 92, 99, .big);
    put(&bytes, 96, 0x01030000, .big);
    put(&bytes, 100, 1, .big);
    @memcpy(bytes[108..192], original[92..]);
    try std.testing.expect(dngRequiresWarp(&bytes));
}

fn nefFixture(order: Endian, nested: Endian) [244]u8 {
    var data: [244]u8 = @splat(0);
    @memcpy(data[0..4], if (order == .little) "II*\x00" else "MM\x00*");
    put(&data, 4, 8, order);
    std.mem.writeInt(u16, data[8..10], 2, order);
    field(&data, 10, order, 272, 2, 9, 38);
    field(&data, 22, order, 330, 4, 2, 56);
    @memcpy(data[38..47], "NIKON ZR\x00");
    put(&data, 56, 64, order);
    put(&data, 60, 82, order);
    std.mem.writeInt(u16, data[64..66], 1, order);
    field(&data, 66, order, 254, 4, 1, 1);
    std.mem.writeInt(u16, data[82..84], 3, order);
    field(&data, 84, order, 254, 4, 1, 0);
    field(&data, 96, order, 262, 3, 1, 0);
    std.mem.writeInt(u16, data[104..106], 32803, order);
    field(&data, 108, order, 0xc7d5, 7, 120, 124);
    @memcpy(data[124..134], "Nikon\x00\x01\x03\x00\x00");
    const inner = data[134..];
    @memcpy(inner[0..4], if (nested == .little) "II*\x00" else "MM\x00*");
    put(inner, 4, 8, nested);
    std.mem.writeInt(u16, inner[8..10], 1, nested);
    field(inner, 10, nested, 5, 7, 84, 26);
    @memcpy(inner[26..31], "0100\x03");
    return data;
}

test "Nikon ZR only requires a warp for mandatory NEF distortion correction" {
    for ([_]Endian{ .little, .big }) |order| {
        for ([_]Endian{ .little, .big }) |nested| {
            var bytes = nefFixture(order, nested);
            try std.testing.expect(nefRequiresWarp(&bytes));
            try std.testing.expect(!dngRequiresWarp(&bytes));
            for (0..bytes.len) |n| try std.testing.expect(!nefRequiresWarp(bytes[0..n]));
            for ([_]u8{ 0, 1, 2, 4, 255 }) |flag| {
                bytes[164] = flag;
                try std.testing.expect(!nefRequiresWarp(&bytes));
            }
        }
    }
}

test "NEF rejects previews, unsupported versions and invalid nested offsets" {
    const original = nefFixture(.little, .little);
    var renamed = original;
    renamed[45] = '8';
    try std.testing.expect(nefRequiresWarp(&renamed));
    for ([_]usize{ 60, 92, 104, 110, 112, 116, 124, 131, 134, 138, 142, 144, 146, 148, 152, 160 }) |i| {
        var bytes = original;
        bytes[i] ^= 0xff;
        try std.testing.expect(!nefRequiresWarp(&bytes));
    }
    var truncated = original;
    put(&truncated, 112, 119, .little); // Last byte lies outside NEFInfo but inside the file.
    try std.testing.expect(!nefRequiresWarp(&truncated));
}

fn q3Fixture() [520]u8 {
    var b: [520]u8 = @splat(0);
    @memcpy(b[0..4], "II*\x00");
    put(&b, 4, 8, .little);
    b[8] = 6;
    field(&b, 10, .little, 254, 4, 1, 1);
    field(&b, 22, .little, 272, 2, 9, 92);
    field(&b, 34, .little, 274, 3, 1, 1);
    field(&b, 46, .little, 330, 4, 3, 298);
    field(&b, 58, .little, 50706, 1, 4, 0x401);
    field(&b, 70, .little, 50708, 2, 9, 92);
    put(&b, 298, 144, .little);
    put(&b, 302, 104, .little);
    put(&b, 306, 124, .little);
    @memcpy(b[92..101], "LEICA Q3\x00");
    for ([_]usize{ 104, 124 }) |i| {
        b[i] = 1;
        field(&b, i + 2, .little, 254, 4, 1, 1);
    }
    b[144] = 11;
    field(&b, 146, .little, 254, 4, 1, 0);
    field(&b, 158, .little, 256, 4, 1, 9536);
    field(&b, 170, .little, 257, 4, 1, 6344);
    field(&b, 182, .little, 262, 3, 1, 32803);
    field(&b, 194, .little, 277, 3, 1, 1);
    field(&b, 206, .little, 33421, 3, 2, (2 << 16) | 2);
    field(&b, 218, .little, 33422, 1, 4, 0x02010100);
    field(&b, 230, .little, 50719, 3, 2, (4 << 16) | 4);
    field(&b, 242, .little, 50720, 3, 2, (6336 << 16) | 9520);
    field(&b, 254, .little, 50829, 3, 4, 284);
    put(&b, 288, (9536 << 16) | 6344, .little);
    field(&b, 266, .little, 51022, 7, 184, 336);
    put(&b, 336, 1, .big);
    put(&b, 340, 1, .big);
    put(&b, 344, 0x01030000, .big);
    put(&b, 352, 164, .big);
    put(&b, 356, 3, .big);
    for ([_]f64{ -0.04, -0.05, -0.06 }, 0..) |v, i| {
        put(&b, 360 + i * 48, 0x3ff00000, .big);
        std.mem.writeInt(u64, b[368 + i * 48 ..][0..8], @bitCast(v), .big);
    }
    put(&b, 504, 0x3fe00000, .big);
    put(&b, 512, 0x3fe00000, .big);
    return b;
}

test "Q3 upright optical centre and per-channel radial mapping" {
    var b = q3Fixture();
    var geometry: [17]f64 = undefined;
    try std.testing.expect(sg_q3_geometry(&b, b.len, &geometry));
    try std.testing.expectEqualSlices(f64, &.{ 9520, 6336, 4764, 3168 }, geometry[0..4]);
    try std.testing.expectApproxEqAbs(5726.72751229, geometry[4], 1e-7);
    const landscape = try q3Geometry(&b);
    b[351] = 1; // The same warp marked optional.
    try std.testing.expectEqual(landscape, try q3Geometry(&b));
    b[42] = 3;
    try std.testing.expectEqual(landscape.grid, (try q3Geometry(&b)).grid);
    try std.testing.expect(sg_q3_geometry(&b, b.len, &geometry));
    try std.testing.expectEqualSlices(f64, &.{ 9520, 6336, 4755, 3167 }, geometry[0..4]);
    b[42] = 6;
    const portrait = try q3Geometry(&b);
    try std.testing.expect(sg_q3_geometry(&b, b.len, &geometry));
    try std.testing.expectEqualSlices(f64, &.{ 6336, 9520, 3167, 4764 }, geometry[0..4]);
    b[42] = 8;
    try std.testing.expectEqual(portrait.grid, (try q3Geometry(&b)).grid);
    try std.testing.expect(sg_q3_geometry(&b, b.len, &geometry));
    try std.testing.expectEqualSlices(f64, &.{ 6336, 9520, 3168, 4755 }, geometry[0..4]);
    try std.testing.expectEqualSlices(f64, &.{ 1, -0.04, 0, 0, 1, -0.05, 0, 0, 1, -0.06, 0, 0 }, geometry[5..]);
}

test "Q3 centres the optical axis inside an integral user crop before rotation" {
    var file: [768]u8 = @splat(0);
    file[0..520].* = q3Fixture();
    put(&file, 298, 520, .little);
    @memcpy(file[520..654], file[144..278]);
    file[520] = 12;
    field(&file, 654, .little, 51125, 5, 4, 680);
    for ([_]u32{ 1, 4, 1, 4, 3, 4, 3, 4 }, 0..) |v, i| put(&file, 680 + i * 4, v, .little);
    const landscape = try q3Geometry(&file);
    try std.testing.expectEqualSlices(f64, &.{ 4760, 3168, 2384, 1584 }, landscape.grid[0..4]);
    file[42] = 8;
    const portrait = try q3Geometry(&file);
    try std.testing.expectEqual(landscape.grid, (try q3SensorGeometry(&file)).grid);
    try std.testing.expectEqualSlices(f64, &.{ 3168, 4760, 1584, 2375 }, portrait.grid[0..4]);
    for ([_]u32{ 1392, 6336, 2092, 9520, 4943, 6336, 7428, 9520 }, 0..) |v, i| put(&file, 680 + i * 4, v, .little);
    const zoom = try q3Geometry(&file);
    try std.testing.expectEqualSlices(f64, &.{ 3551, 5336, 1776, 2663 }, zoom.grid[0..4]);
    put(&file, 696, 4942, .little);
    try std.testing.expectError(error.UnsupportedDng, q3Geometry(&file));
    put(&file, 696, 4943, .little);
    for ([_]u32{ 0, 3, 5 }) |den| {
        put(&file, 684, den, .little);
        try std.testing.expectError(error.UnsupportedDng, q3Geometry(&file));
    }
}

test "Q3 rejects an odd horizontal crop before assigning detail phase" {
    var b = q3Fixture();
    put(&b, 238, (4 << 16) | 5, .little);
    put(&b, 250, (6336 << 16) | 9518, .little);
    try std.testing.expectError(error.UnsupportedDng, q3Geometry(&b));
}

test "Q3 declines unsupported crops, orientations, opcodes and unbounded maps without output" {
    const original = q3Fixture();
    var out: [17]f64 = @splat(42);
    const before = out;
    for (0..original.len) |n| try std.testing.expect(!sg_q3_geometry(&original, n, &out));
    for ([_]u8{ 0, 9 }) |tag| {
        var b = original;
        b[42] = tag;
        try std.testing.expect(!sg_q3_geometry(&b, b.len, &out));
    }
    for ([_]usize{ 50, 298, 92, 166, 190, 226, 238, 250, 288, 270, 339, 343, 351, 359, 392, 504 }) |offset| {
        var b = original;
        b[offset] ^= 2;
        try std.testing.expect(!sg_q3_geometry(&b, b.len, &out));
    }
    for ([_]f64{ 0.01, -0.121, std.math.inf(f64), std.math.nan(f64) }) |v| {
        var b = original;
        std.mem.writeInt(u64, b[368..376], @bitCast(v), .big);
        const fallback = try q3Geometry(&b);
        try std.testing.expect(!fallback.corrected and fallback.lens_warning);
        try std.testing.expect(!sg_q3_geometry(&b, b.len, &out));
    }
    try std.testing.expectEqualSlices(f64, &before, &out);
}

test "Q3 probe reads one bounded 14-bit strip without changing warp eligibility" {
    var b: [724]u8 = @splat(0);
    b[0..520].* = q3Fixture();
    try std.testing.expectError(error.UnsupportedDng, q3Strip(&b));
    // Move the raw IFD after the warp to make room for strip fields.
    put(&b, 298, 520, .little);
    b[520] = 16;
    @memcpy(b[522..558], b[146..182]);
    field(&b, 558, .little, 258, 3, 1, 14);
    field(&b, 570, .little, 259, 3, 1, 7);
    @memcpy(b[582..594], b[182..194]);
    field(&b, 594, .little, 273, 4, 1, 720);
    @memcpy(b[606..618], b[194..206]);
    field(&b, 618, .little, 278, 4, 1, 6344);
    field(&b, 630, .little, 279, 4, 1, 4);
    @memcpy(b[642..714], b[206..278]);
    @memcpy(b[720..], "\xff\xd8\xff\xd9");
    try std.testing.expectEqualSlices(u8, b[720..], try q3Strip(&b));
    try std.testing.expectError(error.InvalidOffset, q3Strip(b[0..723]));
    try std.testing.expectEqual(try q3Geometry(&q3Fixture()), try q3Geometry(&b));
    for ([_]usize{ 558, 570, 618 }) |row| {
        var other = b;
        other[row + 8] ^= 8;
        try std.testing.expectError(error.UnsupportedDng, q3Strip(&other));
    }
    // Substitute optional tags for the unused warp. Sensor order must be
    // rectangular and free from row, column or subtile reordering.
    for ([_]u16{ 50974, 50975, 52547 }) |tag| {
        var other = b;
        field(&other, 702, .little, tag, 4, 1, 2);
        try std.testing.expectError(error.UnsupportedDng, q3Strip(&other));
    }
    @memmove(b[678..714], b[666..702]);
    field(&b, 666, .little, 50711, 3, 1, 2);
    try std.testing.expectError(error.UnsupportedDng, q3Strip(&b));
    field(&b, 666, .little, 50711, 3, 1, 1);
    try std.testing.expectEqualSlices(u8, b[720..], try q3Strip(&b));
    field(&b, 630, .little, 279, 4, 2, 4);
    try std.testing.expectError(error.InvalidDirectory, q3Strip(&b));
}

pub fn q3CalibrationFixture() [1092]u8 {
    var b: [1092]u8 = @splat(0);
    b[0..520].* = q3Fixture();
    // Extend IFD0 and its first SubIFD after the existing fixture.
    put(&b, 4, 520, .little);
    b[520] = 12;
    @memcpy(b[522..594], b[10..82]);
    field(&b, 594, .little, 50721, 10, 9, 916);
    field(&b, 606, .little, 50722, 10, 9, 988);
    field(&b, 618, .little, 50728, 5, 3, 1060);
    field(&b, 630, .little, 50730, 10, 1, 1084);
    field(&b, 642, .little, 50778, 3, 1, 17);
    field(&b, 654, .little, 50779, 3, 1, 21);
    put(&b, 298, 680, .little);
    b[680] = 16;
    @memcpy(b[682..766], b[146..230]);
    field(&b, 766, .little, 50711, 3, 1, 1);
    field(&b, 778, .little, 50713, 3, 2, (2 << 16) | 2);
    field(&b, 790, .little, 50714, 3, 4, 880);
    field(&b, 802, .little, 50717, 4, 1, 16383);
    @memcpy(b[814..850], b[230..266]);
    field(&b, 850, .little, 51008, 7, 28, 888);
    @memcpy(b[862..874], b[266..278]);
    for ([_]usize{ 880, 884 }) |i| put(&b, i, (512 << 16) | 512, .little);
    put(&b, 888, 1, .big);
    put(&b, 892, 4, .big);
    put(&b, 896, 0x01030000, .big);
    put(&b, 904, 8, .big);
    for ([_]usize{ 916, 988 }) |base| {
        for (0..9) |i| {
            put(&b, base + 8 * i, if (i % 4 == 0) 4 else 0, .little);
            put(&b, base + 8 * i + 4, 4, .little);
        }
    }
    put(&b, 924, 0xffffffff, .little); // -1/4
    for ([_]u32{ 2, 4, 3 }, 0..) |n, i| {
        put(&b, 1060 + 8 * i, n, .little);
        put(&b, 1064 + 8 * i, 4, .little);
    }
    put(&b, 1088, 100, .little);
    return b;
}

test "Q3 desktop profiles cover continuous ISO ranges without extending import detail" {
    var data: [1110]u8 = @splat(0);
    data[0..1092].* = q3CalibrationFixture();
    try std.testing.expectError(error.MissingTag, q3ImportIso(&data));
    try std.testing.expect(!sg_q3_profile_supported(&data, data.len, false));
    // Move the raw directory two bytes to leave room for IFD0's next pointer.
    @memmove(data[682..880], data[680..878]);
    put(&data, 298, 682, .little);
    data[680] = 0;
    data[520] = 13;
    @memmove(data[582..678], data[570..666]);
    field(&data, 570, .little, 34665, 4, 1, 1092);
    data[1092] = 1;
    // Append the raw directory with its strip fields. Export needs all of them.
    var file: [1376]u8 = @splat(0);
    file[0..1110].* = data;
    put(&file, 298, 1112, .little);
    file[1112] = 21;
    @memcpy(file[1114..1306], data[684..876]);
    for ([_][3]u32{ .{ 258, 3, 14 }, .{ 259, 3, 7 }, .{ 273, 4, 1366 }, .{ 278, 4, 6344 }, .{ 279, 4, 8 } }, 0..) |tag, i|
        field(&file, 1306 + 12 * i, .little, @intCast(tag[0]), @intCast(tag[1]), 1, tag[2]);
    const rows: *[21][12]u8 = @ptrCast(file[1114..1366]);
    std.mem.sort([12]u8, rows, {}, struct {
        fn before(_: void, x: [12]u8, y: [12]u8) bool {
            return short(&x, .little) < short(&y, .little);
        }
    }.before);
    for ([_]u16{ 99, 100, 250, 500, 501, 8000, 12500, 50000, 50001 }) |iso| {
        field(&file, 1094, .little, 34855, 3, 1, iso);
        try std.testing.expectEqual(iso, try q3ImportIso(&file));
        try std.testing.expectEqual(iso >= 100 and iso <= 50000, sg_q3_profile_supported(&file, file.len, false));
        try std.testing.expectEqual(iso >= 100 and iso <= 500, sg_q3_profile_supported(&file, file.len, true));
    }
    for ([_]u16{ 0, 65535 }) |bad| {
        field(&file, 1094, .little, 34855, 3, 1, bad);
        try std.testing.expectError(error.UnsupportedDng, q3ImportIso(&file));
        _ = try q3Calibration(&file);
    }
    field(&file, 1094, .little, 34855, 3, 1, 100);
    try std.testing.expect(sg_q3_profile_supported(&file, 1373, false)); // Truncated strip.
    for (rows) |*row| switch (short(row, .little)) {
        // Another bit depth, compression, strip layout or white level.
        258, 259, 278, 50717 => {
            row[8] ^= 8;
            defer row[8] ^= 8;
            try std.testing.expect(!sg_q3_profile_supported(&file, file.len, false));
        },
        else => {},
    };
    field(&file, 1094, .little, 34855, 3, 2, 100);
    try std.testing.expectError(error.InvalidDirectory, q3ImportIso(&file));
    field(&file, 1094, .little, 34855, 3, 1, 100);
    file[99] = '2'; // Wrong camera despite a supported ISO.
    try std.testing.expect(!sg_q3_profile_supported(&file, file.len, false));
}

test "Q3 calibration reads signed matrices and unsigned as-shot neutral" {
    const b = q3CalibrationFixture();
    const result = try q3Calibration(&b);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 0.75 }, result.neutral);
    try std.testing.expectEqual([9]f64{ 1, -0.25, 0, 0, 1, 0, 0, 0, 1 }, result.profile.matrix1.?);
    try std.testing.expectEqual([9]f64{ 1, 0, 0, 0, 1, 0, 0, 0, 1 }, result.profile.matrix2.?);
    try std.testing.expectEqual(17, result.profile.illuminant1.?);
    try std.testing.expectEqual(21, result.profile.illuminant2.?);
    try std.testing.expectError(error.InvalidOffset, q3Calibration(b[0 .. b.len - 1]));
}

test "Q3 calibration refuses unsupported levels, phase, lighting and adjustments" {
    const original = q3CalibrationFixture();
    // CFA layout, repeat dimensions, a black site, white, bad value and Bayer phase.
    for ([_]usize{ 774, 786, 886, 810, 911, 915, 650, 662, 1084 }) |i| {
        var b = original;
        b[i] ^= 1;
        try std.testing.expectError(error.UnsupportedDng, q3Calibration(&b));
        try std.testing.expectEqual(try q3Geometry(&original), try q3Geometry(&b));
    }
    for ([_]usize{ 920, 992, 1060, 1064, 1088 }) |i| {
        var b = original;
        put(&b, i, 0, .little);
        try std.testing.expectError(error.UnsupportedDng, q3Calibration(&b));
    }
    // Implausible matrix coefficient, negative denominator, unnormalised
    // green and near-zero blue must not reach the white-point solver.
    for ([_][2]u32{ .{ 916, 17 }, .{ 992, 0xffffffff }, .{ 1068, 2 }, .{ 1080, 10000 } }) |change| {
        var b = original;
        put(&b, change[0], change[1], .little);
        try std.testing.expectError(error.UnsupportedDng, q3Calibration(&b));
    }
    for ([_]u16{ 50723, 50727, 50729, 50831, 50964, 51109, 52530 }) |tag| {
        var b = original;
        // Leave space for IFD0's link before the sensor directory.
        @memmove(b[682..880], b[680..878]);
        put(&b, 298, 682, .little);
        b[680] = 0;
        b[520] += 1;
        const i: usize = if (tag < 50728) 618 else if (tag < 50730) 630 else 666;
        @memmove(b[i + 12 .. 678], b[i..666]);
        field(&b, i, .little, tag, 3, 1, 1);
        try std.testing.expectError(error.UnsupportedDng, q3Calibration(&b));
    }
}

test "extended EXIF uses the declared LONG and rejects mismatched or truncated values" {
    var bytes: [72]u8 = @splat(0);
    bytes[8] = 1;
    field(&bytes, 10, .little, 34665, 4, 1, 26);
    const root = try Ifd.init(&bytes, .little, 8);
    bytes[26] = 3;
    for ([_]u16{ 1, 2, 3 }) |kind| {
        field(&bytes, 28, .little, 34855, 3, 1, 65535);
        field(&bytes, 40, .little, 34864, 3, 1, kind);
        for ([_]u32{ 65536, 100000, 102400, 204800 }) |value| {
            field(&bytes, 52, .little, 34864 + kind, 4, 1, value);
            try std.testing.expectEqual(value, try sensitivity(root));
        }
        for ([_]u32{ 0, 100, 65535, 0xffffffff }) |value| {
            field(&bytes, 52, .little, 34864 + kind, 4, 1, value);
            try std.testing.expectError(error.UnsupportedDng, sensitivity(root));
        }
        field(&bytes, 52, .little, 34864 + kind, 4, 1, 102400);
        for ([_]u16{ 34854, 34855 }) |tag| {
            field(&bytes, 28, .little, tag, 3, 1, 0);
            try std.testing.expectEqual(102400, try sensitivity(root));
        }
        field(&bytes, 28, .little, 34855, 3, 1, 800);
        field(&bytes, 52, .little, 34864 + kind, 4, 1, 100000);
        try std.testing.expectError(error.UnsupportedDng, sensitivity(root));
    }
}

test "TIFF roots reject truncated and self-referencing camera directories" {
    var nef = zrFixture();
    try std.testing.expectError(error.InvalidOffset, zrLayout(nef[0..59], .profile));
    put(&nef, 80, 8, .little);
    try std.testing.expectError(error.InvalidOffset, zrLayout(&nef, .profile));
    var q3 = q3Fixture();
    try std.testing.expectError(error.InvalidOffset, q3Geometry(q3[0..85]));
    put(&q3, 274, 8, .little);
    try std.testing.expect((try q3Geometry(&q3)).lens_warning);
    put(&q3, 298, 8, .little);
    try std.testing.expectError(error.InvalidOffset, q3Geometry(&q3));
}

test "NEF can omit the model but a broken name cannot silently switch profiles" {
    var data = zrFixture();
    field(&data, 22, .little, 273, 4, 1, 0);
    _ = try zrLayout(&data, .profile);
    for ([_]u32{ 0, 32, 128, 0xffffffff }) |offset| {
        field(&data, 22, .little, 272, 2, 9, offset);
        try std.testing.expectError(error.DamagedFile, zrLayout(&data, .profile));
    }
}

test "NEF rejects a broken crop or orientation before reading the strip" {
    var data = zrFixture();
    data[42] = 0;
    try std.testing.expectError(error.DamagedFile, zrLayout(&data, .profile));
    data = zrFixture();
    put(data[258..], 300, 0xffffffff, .little);
    try std.testing.expectError(error.DamagedFile, zrLayout(&data, .profile));
}

test "NEF permits green-first Bayer only on older sensor records" {
    var data = zrFixture();
    field(&data, 218, .little, 33422, 1, 4, 0x01000201);
    const root = try Ifd.root(&data);
    try std.testing.expectError(error.UnsupportedNef, nefRaw(root));
    data[120] = 9;
    _ = try nefRaw(root);
    field(&data, 170, .little, 259, 3, 1, 1);
    field(&data, 218, .little, 33422, 1, 4, 0x01020001);
    _ = try nefRaw(root);
    data[226] = 5;
    try std.testing.expectError(error.UnsupportedNef, nefRaw(root));
}

test "TIFF either DNG camera name and single-plane defaults keep a Bayer photo readable" {
    var data = q3Fixture();
    field(&data, 194, .little, 65534, 3, 1, 1);
    for ([_]usize{ 22, 70 }) |offset| {
        data[offset] ^= 128;
        _ = try q3Layout(&data);
        data[offset] ^= 128;
    }
}
