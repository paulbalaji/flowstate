//! Sony Bayer ARW. The strip and ordinary TIFF directories borrow the file.
const std = @import("std");
const Rotation = @import("raw_rotation.zig").Rotation;
const tiff = @import("dng_warp.zig");
const Ifd = tiff.Ifd;
const sr2 = @import("sony_metadata.zig");

pub const sensor_width = 7040;
pub const sensor_height = 4688;
pub const active_width = sensor_width - 12;
pub const crop = [4]u32{ 12, 8, 7008, 4672 };
pub const black = [4]u16{ 512, 512, 512, 512 };
pub const white = 16383;
// The 12-bit compressed strip expands into the same left-aligned
// 14-bit domain. Black stays at 512 and white is 4095 << 2.
pub const white12 = 16380;
pub const strip_size = sensor_width * sensor_height;
const lossless = @import("sony_lossless.zig");

pub const aps_strip_size = 4736 * 3132;
const aps_crop = [4]u32{ 44, 30, 4608, 3072 };
const Layout = union(enum) {
    reduced: lossless.Tiles,
    wavelet,
    columns,
    pairs,
    uncompressed,
    compressed: [4]u16,
    lossless: lossless.Tiles,
};

pub const Optics = struct { cx: f64, cy: f64, radius: f64 };

pub const Input = struct {
    root: Ifd,
    raw: Ifd,
    payload: []const u8,
    layout: Layout,
    neutral: [3]f64,
    iso: u32,
    white_level: u16 = white,
    model: []const u8 = "",
    size: [2]usize = .{ sensor_width, sensor_height },
    visible: [2]usize = .{ active_width, sensor_height },
    area: [4]u32 = crop,
    profile: ?@import("camera_profiles.zig").Sony = null,
    estimated: bool = false,
    estimated_white: bool = false,
    estimated_profile: bool = false,
    pedestal: u16 = black[0],
    rotation: Rotation = .none,

    pub fn defaultCrop(self: *const Input) [4]u32 {
        return self.area;
    }

    pub fn visibleSize(self: *const Input) [2]usize {
        return self.visible;
    }

    // Only the offline comparison has a fixed, measured lens geometry.
    pub fn reference(self: *const Input) bool {
        return !self.estimated and self.profile == null and std.mem.eql(u32, &self.area, &crop) and
            self.visible[0] == active_width and self.visible[1] == sensor_height and self.pedestal == black[0];
    }

    pub fn controlled(self: *const Input) bool {
        const maximum: u16 = if (self.layout == .compressed) 250 else 6400;
        if (!self.reference() or self.iso < 100 or self.iso > maximum) return false;
        const ca = self.lateralCA() catch return false;
        return ca[0].count == 16;
    }

    pub fn supportsDetail(self: *const Input) bool {
        const measured = switch (self.layout) {
            .reduced, .wavelet, .columns, .pairs => false,
            .uncompressed => self.iso == 100 or self.iso == 250,
            .compressed => self.iso == (if (self.white_level == white12) @as(u16, 100) else 250),
            .lossless => self.iso == 100,
        };
        return measured and self.controlled();
    }

    pub fn rawSize(self: *const Input) [2]usize {
        return self.size;
    }

    // The optical centre includes columns outside the visible area.
    // The lossless conversion omits two columns and the last two rows.
    pub fn optics(self: *const Input) Optics {
        const cx: f64 = if (self.layout == .lossless) @as(f64, @floatFromInt(self.visible[0])) / 2 + 5 else @as(f64, @floatFromInt(self.size[0])) / 2;
        const cy: f64 = @as(f64, @floatFromInt(self.visible[1])) / 2 - @as(f64, if (self.layout == .lossless) 1 else 0);
        return .{ .cx = cx, .cy = cy, .radius = @sqrt(cx * cx + cy * cy) };
    }

    // Only the corrected export requires lens metadata. The standalone
    // probe can still decode frames without a lens correction table.
    pub fn lateralCA(self: *const Input) ![2]Curve {
        if (!try self.raw.matches(0x7034, &.{1})) return error.UnsupportedArw;
        const words = try self.raw.read(0x7035, 8, 33);
        // The count covers both colours. Padding follows blue, not each grid.
        const count: u16 = switch (tiff.short(words, .little)) {
            22 => 11,
            32 => 16,
            else => return error.UnsupportedArw,
        };
        return .{ Curve.read(words[2..], count), Curve.read(words[2 + 2 * count ..], count) };
    }

    pub fn lensSettings(self: *const Input) ![2]f64 {
        const exif = try self.root.exif();
        const focal = try rational(exif, 37386);
        const equivalent = tiff.short(try exif.read(41989, 3, 1), .little);
        if (focal != @as(f64, @floatFromInt(equivalent))) return error.UnsupportedArw;
        return .{ focal, try rational(exif, 33437) };
    }

    // The two verified combinations use different crop scaling. Keep
    // this lens requirement local to optional import corrections.
    pub fn distortion(self: *const Input) ![16]i16 {
        const exif = try self.root.exif();
        const matched = switch (self.layout) {
            .reduced, .wavelet, .uncompressed, .columns, .pairs => false,
            .compressed => try lensMatches(exif, "FE 50mm F2.5 G\x00"),
            .lossless => try lensMatches(exif, "FE 24-105mm F4 G OSS\x00"),
        };
        if (!matched or !try self.raw.matches(0x7036, &.{17})) return error.UnsupportedArw;
        const table = try self.distortionTable();
        if (table.count != 16) return error.UnsupportedArw;
        return table.knots;
    }

    pub const Curve = struct {
        count: u16,
        knots: [16]i16,

        fn read(bytes: []const u8, count: u16) Curve {
            var knots: [16]i16 = @splat(0);
            for (knots[0..count], 0..) |*knot, i| knot.* = std.mem.readInt(i16, bytes[2 * i ..][0..2], .little);
            return .{ .count = count, .knots = knots };
        }

        pub fn polynomial(self: Curve, comptime divisor: f64) @import("radial.zig").Polynomial {
            const radial = @import("radial.zig");
            return if (self.count == 11) radial.fromKnots(self.knots[0..11].*, divisor) else radial.fromKnots(self.knots, divisor);
        }
    };

    pub fn distortionTable(self: *const Input) !Curve {
        const setting = tiff.short(try self.raw.read(0x7036, 3, 1), .little);
        if (setting != 1 and setting != 17) return error.UnsupportedArw;
        return self.curve(0x7037);
    }

    pub fn curve(self: *const Input, tag: u16) !Curve {
        const words = try self.raw.read(tag, 8, 17);
        // Both grids occupy the same packet. Trailing words can repeat
        // the last value instead of being zero.
        const count = tiff.short(words, .little);
        if (count != 11 and count != 16) return error.UnsupportedArw;
        return Curve.read(words[2..], count);
    }
};

fn rational(exif: Ifd, tag: u16) !f64 {
    const pair = try exif.read(tag, 5, 1);
    const n = tiff.word(pair[0..4], .little);
    const d = tiff.word(pair[4..8], .little);
    if (n == 0 or d == 0) return error.UnsupportedArw;
    return @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(d));
}

fn lensMatches(exif: Ifd, comptime model: []const u8) !bool {
    return std.mem.eql(u8, try exif.read(42036, 2, model.len), model);
}

fn asShot(raw: Ifd) ![3]f64 {
    const values = try raw.read(0x7313, 8, 4);
    var gains: [4]f64 = undefined;
    for (&gains, 0..) |*gain, i| {
        const n = std.mem.readInt(i16, values[2 * i ..][0..2], .little);
        if (n <= 0) return error.InvalidNeutral;
        gain.* = @floatFromInt(n);
    }
    if (gains[1] != gains[2]) return error.InvalidNeutral;
    const neutral = [3]f64{ gains[1] / gains[0], 1, gains[1] / gains[3] };
    for (neutral) |v| if (v < 0.001 or v > 1) return error.InvalidNeutral;
    return neutral;
}

fn tileStarts(raw: Ifd, start: usize, size: usize, w: u32, h: u32) !lossless.Tiles {
    if (!try raw.matches(322, &.{512}) or !try raw.matches(323, &.{512}) or
        !try raw.matches(0x7000, &.{4})) return error.UnsupportedArw;
    // TIFF indexes rows first. The payload stores one column at a time.
    const cols = w / 512;
    const rows = h / 512;
    if (w % 512 != 0 or h % 512 != 0 or cols == 0 or rows == 0 or cols * rows > lossless.max_tiles) return error.UnsupportedArw;
    const offsets = try raw.read(324, 4, cols * rows);
    const counts = try raw.read(325, 4, cols * rows);
    var starts: lossless.Tiles = @splat(0);
    var cursor: usize = 0;
    for (starts[0 .. cols * rows], 0..) |*offset, i| {
        const index = (i % rows * cols + i / rows) * 4;
        const length = tiff.word(counts[index..], .little);
        if (length == 0 or length > size - cursor or tiff.word(offsets[index..], .little) != start + cursor)
            return error.DamagedFile;
        offset.* = @intCast(cursor);
        cursor += length;
    }
    if (cursor != size) return error.DamagedFile;
    return starts;
}

// Only the Adobe profile comparisons require these measured sensitivities.
pub export fn sg_a7iv_profile_supported(bytes: [*]const u8, len: usize, imported: bool) bool {
    const input = parse(bytes[0..len]) catch return false;
    return if (imported) input.supportsDetail() else input.controlled();
}

fn sensorCrop(root: Ifd, raw: Ifd, w: u32, h: u32) ![4]u32 {
    const area = if (raw.find(50719) != null or raw.find(50720) != null) blk: {
        const origin = try raw.read(50719, 4, 2);
        const size = try raw.read(50720, 4, 2);
        break :blk [4]u32{ tiff.word(origin, .little), tiff.word(origin[4..], .little), tiff.word(size, .little), tiff.word(size[4..], .little) };
    } else blk: {
        // Earlier strips have equal margins and pad the right to a full packet.
        const exif = try root.exif();
        const width = try exif.long(40962);
        if (width == 0) return error.DamagedFile;
        const height = try exif.long(40963);
        if (height == 0) return error.DamagedFile;
        if (height > h or width > w or (h - height) % 2 != 0) return error.UnsupportedArw;
        // A widescreen JPEG reports the trimmed height. Centre it inside
        // the 3:2 capture only when the packet padding also agrees.
        const full = if (width % 3 == 0 and height == (width * 9 + 31) / 32 * 2)
            width / 3 * 2
        else
            height;
        if (full > h or w - width < h - full or w - width - (h - full) > 32) return error.UnsupportedArw;
        const margin = (h - height) / 2;
        break :blk [4]u32{ (h - full) / 2, margin, width, height };
    };
    const x, const y, const width, const height = area;
    if (width < 16 or height < 16 or width > w or height > h or x > w - width or y > h - height or
        (x | y | width | height) & 1 != 0) return error.UnsupportedArw;
    return area;
}

fn captureWhite(metadata: Ifd, inline_levels: bool, bits: u16) !u16 {
    if (inline_levels) {
        const value = tiff.short(try metadata.read(50717, 3, 1), .little);
        if (value != (if (bits == 12) @as(u16, white12) else white)) return error.InvalidLevel;
        return value;
    }
    const count = metadata.find(0x787f) orelse return error.MissingTag;
    const n = tiff.word(count[4..], .little);
    if (n != 1 and n != 3) return error.InvalidLevel;
    const levels = try metadata.read(0x787f, 3, n);
    const value = tiff.short(levels, .little);
    if (value <= 4095 or value > white or (n == 3 and (tiff.short(levels[2..], .little) != value or tiff.short(levels[4..], .little) != value))) return error.InvalidLevel;
    return value;
}

fn captureBlack(metadata: Ifd) !u16 {
    const blacks = try metadata.read(0x7310, 3, 4);
    const pedestal = tiff.short(blacks, .little);
    if (pedestal > 4095) return error.InvalidLevel;
    for (1..4) |i| if (tiff.short(blacks[2 * i ..], .little) != pedestal) return error.InvalidLevel;
    return pedestal;
}

fn sensorBounds(raw: Ifd, w: u32, h: u32, reduced: bool) ![2]usize {
    const bounds = try raw.read(0x7038, 4, 2);
    const right = tiff.word(bounds, .little);
    const bottom = tiff.word(bounds[4..], .little);
    if (right < 20 or right > w or bottom < 16 or bottom > h or right % 2 != 0 or bottom % 2 != 0 or w - right >= 512 or h - bottom >= 512) return error.InvalidBounds;
    return .{ if (reduced) right else right - 4, bottom };
}

// A complete extra sample, pair or packet could belong to the row
// stride. Only a fragment smaller than one coding unit is safe to skip.
fn fixedStrip(strip: []const u8, size: usize, unit: usize, estimated: *bool) ![]const u8 {
    if (strip.len < size) return error.DamagedFile;
    if (strip.len - size >= unit) return error.UnsupportedArw;
    if (strip.len != size) estimated.* = true;
    return strip[0..size];
}

pub fn parse(bytes: []const u8) !Input {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], "II*\x00")) return error.InvalidHeader;
    var root = try Ifd.root(bytes);
    var raw = try Ifd.init(bytes, .little, tiff.word(try root.subIfds(), .little));
    if (raw.find(330) != null) return error.UnsupportedArw;
    const start: usize = try raw.scalar(273);
    const length = try raw.scalar(279);
    if (raw.overlaps(start, length) or root.overlaps(start, length)) return error.UnsupportedArw;
    var payload = tiff.region(bytes, start, length) catch return error.DamagedFile;
    root.pixels = payload;
    raw.pixels = payload;

    var estimated = false;
    const rotation = Rotation.fromImage(root, raw) catch blk: {
        estimated = true;
        break :blk .none;
    };
    if (root.find(50706) != null or raw.find(0xc7d5) != null) return error.UnsupportedArw;
    if (root.find(271) != null and !std.mem.eql(u8, std.mem.trimEnd(u8, try root.cameraText(271), " "), "SONY")) return error.UnsupportedArw;
    const camera = root.cameraName() catch blk: {
        estimated = true;
        break :blk "";
    };
    const tiled = try raw.matches(259, &.{7});
    const reduced = tiled and try raw.matches(262, &.{6});
    var bits = if (reduced) blk: {
        if (!try raw.matches(258, &.{ 15, 15, 15 }) or !try raw.matches(277, &.{3}) or
            !std.mem.eql(u8, try raw.read(33422, 1, 4), "\xff\xff\xff\xff")) return error.UnsupportedArw;
        break :blk @as(u16, 15);
    } else blk: {
        if (!try raw.matches(262, &.{32803}) or !try raw.matches(277, &.{1}) or
            !std.mem.eql(u8, try raw.read(33422, 1, 4), "\x00\x01\x01\x02")) return error.UnsupportedArw;
        break :blk tiff.short(try raw.read(258, 3, 1), .little);
    };
    const w: u32 = tiff.short(try raw.read(256, 3, 1), .little);
    const h: u32 = tiff.short(try raw.read(257, 3, 1), .little);
    if (w < 32 or w % 2 != 0 or h < 16 or h % 2 != 0 or @as(usize, w) * h > 80_000_000 or
        try raw.scalar(254) != 0 or try raw.scalar(278) < h or
        !try raw.matches(284, &.{1}) or !try raw.matches(33421, &.{ 2, 2 })) return error.UnsupportedArw;

    if (bits == 0xffff) {
        // ARW2 packets store one byte per site at either capture depth.
        // Require the full 14-bit white as well as the exact packet layout.
        if (length != w * h or !try raw.matches(259, &.{32767}) or
            !try raw.matches(0x7000, &.{2}) or !try raw.matches(50717, &.{white})) return error.UnsupportedArw;
        bits = 14;
        estimated = true;
    } else if (!reduced and bits != 14 and bits != 12 and !(bits == 8 and try raw.matches(259, &.{32767}))) return error.UnsupportedArw;

    var scratch: [16384]u8 = undefined;
    const inline_levels = raw.find(0x7310) != null or raw.find(0x7313) != null or raw.find(50717) != null;
    const measured = @import("camera_profiles.zig");
    const calibrated = std.mem.eql(u8, camera, measured.cameras.get(.a7iv).model);
    const tuned = if (calibrated) null else if (measured.find(camera, "ARW")) |record| record.sony else null;
    const private = if (!inline_levels or tuned != null) sr2.directory(root, &scratch) catch |err| switch (err) {
        error.InvalidOffset => return error.DamagedFile,
        else => null,
    } else null;
    const metadata = if (inline_levels) raw else private orelse raw;
    const level: u16 = if (reduced) white else captureWhite(metadata, inline_levels, bits) catch blk: {
        estimated = true;
        break :blk if (bits == 12) white12 else white;
    };
    const pedestal = captureBlack(metadata) catch blk: {
        estimated = true;
        break :blk black[0];
    };
    var area = sensorCrop(root, raw, w, h) catch |err| blk: {
        if (err == error.DamagedFile) return error.DamagedFile;
        estimated = true;
        break :blk [4]u32{ 0, 0, w, h };
    };
    var visible = [2]usize{ @min(w, area[2] + 2 * area[0] + @as(u32, if (inline_levels) 4 else 0)), h };
    if (tiled) {
        if (!reduced and bits != 14) return error.UnsupportedArw;
        visible = sensorBounds(raw, w, h, reduced) catch blk: {
            estimated = true;
            break :blk .{ w, h };
        };
        if (area[0] + area[2] > visible[0] or area[1] + area[3] > visible[1]) {
            estimated = true;
            area = .{ 0, 0, @intCast(visible[0]), @intCast(visible[1]) };
        }
    }

    const layout: Layout = if (tiled) blk: {
        const tiles = try tileStarts(raw, start, length, w, h);
        break :blk if (reduced) .{ .reduced = tiles } else .{ .lossless = tiles };
    } else blk: {
        const samples = @as(usize, w) * h;
        for (raw.rows) |*row| switch (tiff.short(row, .little)) {
            322...325 => return error.UnsupportedArw,
            else => {},
        };
        if (try raw.matches(259, &.{32766})) {
            if (bits != 14 or !try raw.matches(0x7000, &.{6})) return error.UnsupportedArw;
            break :blk .wavelet;
        }
        if (try raw.matches(259, &.{1})) {
            if (!try raw.matches(0x7000, &.{0})) return error.UnsupportedArw;
            payload = try fixedStrip(payload, 2 * samples, 2, &estimated);
            break :blk .uncompressed;
        }
        if (!try raw.matches(259, &.{32767})) return error.UnsupportedArw;
        if (bits == 12 and try raw.matches(0x7000, &.{3})) break :blk .columns;
        if (bits == 12 and try raw.matches(0x7000, &.{1})) {
            payload = try fixedStrip(payload, samples / 2 * 3, 3, &estimated);
            break :blk .pairs;
        }
        if (w % 32 != 0 or !try raw.matches(0x7000, &.{2})) return error.UnsupportedArw;
        payload = try fixedStrip(payload, samples, 16, &estimated);
        const words = try raw.read(0x7010, 3, 4);
        var curve: [4]u16 = undefined;
        for (&curve, 0..) |*v, i| v.* = tiff.short(words[i * 2 ..], .little);
        break :blk .{ .compressed = curve };
    };
    const wb = @import("dcp_neutral.zig");
    var estimated_profile = false;
    var profile: ?measured.Sony = if (calibrated) null else if (tuned) |record| sr2.profile(private orelse raw, record) catch blk: {
        estimated_profile = true;
        break :blk .{ .matrices = measured.all_sensors };
    } else blk: {
        estimated_profile = true;
        break :blk .{ .matrices = measured.arw, .red = measured.arw_red };
    };
    const gains = asShot(metadata) catch null;
    const neutral = gains orelse blk: {
        estimated = true;
        break :blk try wb.custom(if (profile) |p| p.matrices else measured.a7iv, .{ 6504, 0 }, @splat(1), @splat(1));
    };
    if (tuned != null) {
        _ = wb.adaptedForward(profile.?.matrices, neutral) catch {
            estimated_profile = true;
            profile = .{ .matrices = measured.all_sensors };
        };
    }
    return .{
        .root = root,
        .raw = raw,
        .payload = payload,
        .profile = profile,
        .layout = layout,
        .white_level = level,
        .area = area,
        .size = .{ w, h },
        .visible = visible,
        .model = camera,
        .pedestal = pedestal,
        .rotation = rotation,
        .neutral = neutral,
        .estimated = estimated,
        .estimated_white = gains == null,
        .estimated_profile = estimated_profile,
        .iso = tiff.sensitivity(root) catch 0,
    };
}

// ImageIO selects the small preview in the first directory. The third
// directory carries the full JPEG, before the mosaic. Leave rotation to
// ImageIO when the file needs its enclosing orientation tag.
pub fn fullPreview(bytes: []const u8) ![]const u8 {
    const input = try parse(bytes);
    const data = bytes[0 .. @intFromPtr(input.payload.ptr) - @intFromPtr(bytes.ptr)];
    var directory = input.root;
    for (0..2) |_| {
        const offset = directory.next();
        if (offset == 0) return error.MissingTag;
        directory = try Ifd.init(data, .little, offset);
    }
    if (input.rotation != .none or try Rotation.fromRoot(directory) != .none or
        try directory.scalar(254) != 1 or !try directory.matches(259, &.{7})) return error.UnsupportedArw;
    return tiff.region(data, try directory.long(513), try directory.long(514));
}

pub fn fixture() [416]u8 {
    var data: [416]u8 = @splat(0);
    @memcpy(data[0..8], "II*\x00\x08\x00\x00\x00");
    data[8] = 6;
    tiff.field(&data, 10, .little, 254, 4, 1, 1);
    tiff.field(&data, 22, .little, 271, 2, 5, 88);
    tiff.field(&data, 34, .little, 272, 2, 9, 94);
    tiff.field(&data, 46, .little, 274, 3, 1, 1);
    tiff.field(&data, 58, .little, 330, 4, 1, 128);
    tiff.field(&data, 70, .little, 34665, 4, 1, 104);
    @memcpy(data[88..93], "SONY\x00");
    @memcpy(data[94..103], "ILCE-7M4\x00");
    data[104] = 1;
    tiff.field(&data, 106, .little, 34855, 3, 1, 250);

    data[128] = 20;
    tiff.field(&data, 130, .little, 254, 4, 1, 0);
    tiff.field(&data, 142, .little, 256, 3, 1, 7040);
    tiff.field(&data, 154, .little, 257, 3, 1, 4688);
    tiff.field(&data, 166, .little, 259, 3, 1, 32767);
    tiff.field(&data, 178, .little, 262, 3, 1, 32803);
    tiff.field(&data, 190, .little, 277, 3, 1, 1);
    tiff.field(&data, 202, .little, 284, 3, 1, 1);
    tiff.field(&data, 214, .little, 33421, 3, 2, 0x00020002);
    tiff.field(&data, 226, .little, 33422, 1, 4, 0x02010100);
    tiff.field(&data, 238, .little, 0x7000, 3, 1, 2);
    tiff.field(&data, 250, .little, 0x7010, 3, 4, 376);
    tiff.field(&data, 262, .little, 273, 4, 1, data.len);
    tiff.field(&data, 274, .little, 278, 3, 1, 4688);
    tiff.field(&data, 286, .little, 279, 4, 1, strip_size);
    tiff.field(&data, 298, .little, 0x7310, 3, 4, 384);
    tiff.field(&data, 310, .little, 0x7313, 8, 4, 392);
    tiff.field(&data, 322, .little, 50719, 4, 2, 400);
    tiff.field(&data, 334, .little, 50720, 4, 2, 408);
    tiff.field(&data, 346, .little, 50717, 3, 1, 16383);
    tiff.field(&data, 358, .little, 258, 3, 1, 14);
    for ([_]u16{ 4000, 8200, 12000, 15000, 512, 512, 512, 512, 2048, 1024, 1024, 4096 }, 0..) |v, i|
        std.mem.writeInt(u16, data[376 + 2 * i ..][0..2], v, .little);
    for ([_]u32{ 12, 8, 7008, 4672 }, 0..) |v, i|
        std.mem.writeInt(u32, data[400 + 4 * i ..][0..4], v, .little);
    return data;
}

test "Sony focus preview stays inside the metadata prefix" {
    const data = try std.testing.allocator.alloc(u8, 512 + strip_size);
    defer std.testing.allocator.free(data);
    @memset(data[0..512], 0);
    @memcpy(data[0..416], &fixture());
    tiff.field(data, 262, .little, 273, 4, 1, 512);
    std.mem.writeInt(u32, data[82..86], 416, .little);
    std.mem.writeInt(u32, data[418..422], 422, .little);
    data[422] = 5;
    tiff.field(data, 424, .little, 254, 4, 1, 1);
    tiff.field(data, 436, .little, 259, 3, 1, 7);
    tiff.field(data, 448, .little, 274, 3, 1, 1);
    tiff.field(data, 460, .little, 513, 4, 1, 508);
    tiff.field(data, 472, .little, 514, 4, 1, 4);
    @memcpy(data[508..512], "\xff\xd8\xff\xd9");
    try std.testing.expectEqualSlices(u8, data[508..512], try fullPreview(data));
    data[480] = 5;
    try std.testing.expectError(error.InvalidOffset, fullPreview(data));
}

test "ARW2 borrows one full strip and reads unsorted curve, white balance and ISO tags" {
    const header = fixture();
    const data = try std.testing.allocator.alloc(u8, header.len + strip_size);
    defer std.testing.allocator.free(data);
    @memcpy(data[0..header.len], &header);
    const input = try parse(data);
    for ([_]u8{ 2, 3, 4, 5, 6, 7, 8 }) |tag| {
        data[54] = tag;
        try std.testing.expectEqual(tag, (try parse(data)).rotation.tag());
    }
    data[54] = 1;
    try std.testing.expect(input.payload.ptr == data[header.len..].ptr);
    try std.testing.expectEqual(strip_size, input.payload.len);
    data[366] = 12;
    try std.testing.expect((try parse(data)).estimated);
    tiff.field(data, 346, .little, 50717, 3, 1, white12);
    try std.testing.expectEqual(white12, (try parse(data)).white_level);
    data[366] = 14;
    try std.testing.expect((try parse(data)).estimated);
    @memcpy(data[0..header.len], &header);
    try std.testing.expectEqual([4]u16{ 4000, 8200, 12000, 15000 }, input.layout.compressed);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 0.25 }, input.neutral);
    try std.testing.expectEqual(250, input.iso);
    const measured_arw = @import("camera_profiles.zig").arw;
    data[101] = '9';
    const general = try parse(data);
    try std.testing.expect(general.estimated_profile);
    try std.testing.expectEqual(input.neutral, general.neutral);
    try std.testing.expectEqual(measured_arw.forward1, general.profile.?.matrices.forward1);
    try std.testing.expectEqual(measured_arw.forward2, general.profile.?.matrices.forward2);
    data[101] = '4';
    try std.testing.expectError(error.MissingTag, input.lateralCA());
    try std.testing.expectError(error.DamagedFile, parse(data[0 .. data.len - 1]));
    for (0..header.len) |n| {
        if (parse(data[0..n])) |_| return error.ExpectedRejection else |_| {}
    }

    for ([_]u16{ 0, 65535 }) |bad| {
        tiff.field(data, 106, .little, 34855, 3, 1, bad);
        try std.testing.expectEqual(0, (try parse(data)).iso);
    }
    @memcpy(data[0..header.len], &header);

    // An unusable optional value is different from an unreadable layout.
    for ([_]usize{ 54, 102, 354, 384, 400, 412 }) |i| {
        data[i] ^= 1;
        try std.testing.expect((try parse(data)).estimated);
        data[i] ^= 1;
    }
    for ([_]usize{ 0, 62, 88, 138, 150, 162, 174, 186, 198, 210, 222, 234, 246, 294, 366 }) |i| {
        data[i] ^= 1;
        if (parse(data)) |_| return error.ExpectedRejection else |_| {}
        data[i] ^= 1;
    }
    // TIFF permits a final strip shorter than RowsPerStrip.
    tiff.field(data, 274, .little, 278, 3, 1, 4689);
    try std.testing.expectEqual(input.payload.ptr, (try parse(data)).payload.ptr);
    tiff.field(data, 274, .little, 278, 3, 1, 4687);
    if (parse(data)) |_| return error.ExpectedRejection else |_| {}
    @memcpy(data[0..header.len], &header);
    tiff.field(data, 58, .little, 330, 4, 1, 8);
    try std.testing.expectError(error.InvalidOffset, parse(data));
    @memcpy(data[0..header.len], &header);
    // Duplicate tag, too many rows, wrong channel type, and an out-of-prefix curve.
    tiff.field(data, 358, .little, 256, 3, 1, 14);
    try std.testing.expectError(error.InvalidDirectory, parse(data));
    @memcpy(data[0..header.len], &header);
    data[128] = 129;
    try std.testing.expectError(error.InvalidDirectory, parse(data));
    @memcpy(data[0..header.len], &header);
    data[312] = 3;
    try std.testing.expect((try parse(data)).estimated);
    @memcpy(data[0..header.len], &header);
    tiff.field(data, 250, .little, 0x7010, 3, 4, header.len);
    try std.testing.expectError(error.InvalidOffset, parse(data));
    for ([_][2]u16{ .{ 392, 0 }, .{ 394, 1023 }, .{ 398, 0xffff }, .{ 398, 512 } }) |pair| {
        @memcpy(data[0..header.len], &header);
        std.mem.writeInt(u16, data[pair[0]..][0..2], pair[1], .little);
        try std.testing.expect((try parse(data)).estimated);
    }
}

fn checkStripWidth(mode: u16, stride: u32) !void {
    var data: [416 + 2 * 128 * 96 + 256]u8 = @splat(0);
    data[0..416].* = fixture();
    tiff.field(&data, 142, .little, 256, 3, 1, 128);
    tiff.field(&data, 154, .little, 257, 3, 1, 96);
    tiff.field(&data, 166, .little, 259, 3, 1, if (mode == 0) 1 else 32767);
    tiff.field(&data, 238, .little, 0x7000, 3, 1, mode);
    tiff.field(&data, 274, .little, 278, 3, 1, 96);
    tiff.field(&data, 286, .little, 279, 4, 1, stride * 96);
    tiff.field(&data, 358, .little, 258, 3, 1, if (mode == 1) 12 else 14);
    std.mem.writeInt(u32, data[408..412], 80, .little);
    std.mem.writeInt(u32, data[412..416], 80, .little);
    try std.testing.expectEqual(stride * 96, (try parse(&data)).payload.len);
    const unit: u32 = switch (mode) {
        0 => 2,
        1 => 3,
        else => 16,
    };
    for ([_]u32{ unit, stride }) |extra| {
        tiff.field(&data, 286, .little, 279, 4, 1, stride * 96 + extra);
        try std.testing.expectError(error.UnsupportedArw, parse(&data));
    }
    tiff.field(&data, 286, .little, 279, 4, 1, stride * 96);
    tiff.field(&data, 142, .little, 256, 3, 1, if (mode == 2) 96 else 126);
    try std.testing.expectError(error.UnsupportedArw, parse(&data));
}

test "Sony plain strip must agree with its row width" {
    try checkStripWidth(0, 256);
}

test "Sony pair strip must agree with its row width" {
    try checkStripWidth(1, 192);
}

test "Sony packet strip must agree with its row width" {
    try checkStripWidth(2, 128);
}

test "Sony packet strip with unknown depth needs exact length and 14-bit white" {
    var data: [416 + 128 * 96 + 1]u8 = @splat(0);
    data[0..416].* = fixture();
    tiff.field(&data, 142, .little, 256, 3, 1, 128);
    tiff.field(&data, 154, .little, 257, 3, 1, 96);
    tiff.field(&data, 274, .little, 278, 3, 1, 96);
    tiff.field(&data, 286, .little, 279, 4, 1, 128 * 96);
    std.mem.writeInt(u32, data[408..412], 80, .little);
    std.mem.writeInt(u32, data[412..416], 80, .little);
    try std.testing.expect(!(try parse(&data)).estimated);
    tiff.field(&data, 358, .little, 258, 3, 1, 0xffff);
    const input = try parse(&data);
    try std.testing.expect(input.estimated and input.layout == .compressed);
    try std.testing.expectEqual(white, input.white_level);
    for ([_]usize{ 174, 246, 294, 354 }) |i| {
        data[i] ^= 1;
        try std.testing.expectError(error.UnsupportedArw, parse(&data));
        data[i] ^= 1;
    }
}

test "Sony readable strips survive missing optional metadata and complete trailing padding" {
    const header = fixture();
    const data = try std.testing.allocator.alloc(u8, header.len + strip_size + 12);
    defer std.testing.allocator.free(data);
    for ([_]usize{ 46, 298, 310, 322, 346, 34 }) |offset| {
        @memcpy(data[0..header.len], &header);
        tiff.field(data, offset, .little, 60000, 3, 1, 0);
        const input = try parse(data);
        try std.testing.expectEqual(offset != 46, input.estimated);
        try std.testing.expectEqual(strip_size, input.payload.len);
        try std.testing.expect(input.layout == .compressed);
    }
    @memcpy(data[0..header.len], &header);
    tiff.field(data, 286, .little, 279, 4, 1, strip_size + 12);
    const padded = try parse(data);
    try std.testing.expect(padded.estimated);
    try std.testing.expectEqual(strip_size, padded.payload.len);
    try std.testing.expectError(error.DamagedFile, parse(data[0 .. data.len - 1]));
}

test "a broken Sony private pointer or zero EXIF width cannot become an estimated start" {
    var header = fixture();
    const data = try std.testing.allocator.alloc(u8, header.len + strip_size);
    defer std.testing.allocator.free(data);
    // Force the older private directory and EXIF crop paths.
    tiff.field(&header, 34, .little, 272, 2, 7, 94);
    @memcpy(header[94..101], "ILCE-7\x00");
    tiff.field(&header, 46, .little, 50740, 1, 4, 0);
    @memcpy(data[0..header.len], &header);
    try std.testing.expectError(error.DamagedFile, parse(data));

    tiff.field(&header, 46, .little, 274, 3, 1, 1);
    tiff.field(&header, 322, .little, 60000, 3, 1, 0);
    tiff.field(&header, 334, .little, 60001, 3, 1, 0);
    tiff.field(&header, 106, .little, 40962, 4, 1, 0);
    @memcpy(data[0..header.len], &header);
    try std.testing.expectError(error.DamagedFile, parse(data));
}

test "Sony readable 12-bit strips distinguish packed pairs from column differences" {
    var data: [416 + 48 * 16]u8 = @splat(0);
    data[0..416].* = fixture();
    for ([_]u16{ 1, 3 }) |mode| {
        const width: u16 = if (mode == 1) 32 else 40;
        const length: u32 = if (mode == 1) 48 * 16 else 360;
        tiff.field(&data, 142, .little, 256, 3, 1, width);
        tiff.field(&data, 154, .little, 257, 3, 1, 16);
        tiff.field(&data, 238, .little, 0x7000, 3, 1, mode);
        tiff.field(&data, 274, .little, 278, 3, 1, 16);
        tiff.field(&data, 286, .little, 279, 4, 1, length);
        tiff.field(&data, 346, .little, 50717, 3, 1, white12);
        tiff.field(&data, 358, .little, 258, 3, 1, 12);
        @memset(data[400..408], 0);
        std.mem.writeInt(u32, data[408..412], width, .little);
        std.mem.writeInt(u32, data[412..416], 16, .little);
        const input = try parse(&data);
        try std.testing.expectEqual(length, input.payload.len);
    }
}

test "Sony lossless tile byte ranges partition the strip in column order" {
    const count = 17 * 12;
    const offsets = 80;
    const counts = offsets + count * 4;
    var bytes: [counts + count * 4]u8 = @splat(0);
    const data = bytes[8..];
    data[0] = 5;
    tiff.field(data, 2, .little, 322, 3, 1, 512);
    tiff.field(data, 14, .little, 323, 3, 1, 512);
    tiff.field(data, 26, .little, 324, 4, count, offsets);
    tiff.field(data, 38, .little, 325, 4, count, counts);
    tiff.field(data, 50, .little, 0x7000, 3, 1, 4);
    for (0..count) |i| {
        const k = 4 * ((i % 12) * 17 + i / 12);
        std.mem.writeInt(u32, bytes[offsets + k ..][0..4], @intCast(4096 + i * 128), .little);
        std.mem.writeInt(u32, bytes[counts + k ..][0..4], 128, .little);
    }
    const dir = try Ifd.init(&bytes, .little, 8);
    const size = count * 128;
    const starts = try tileStarts(dir, 4096, size, 8704, 6144);
    for (starts[0..count], 0..) |v, i| try std.testing.expectEqual(i * 128, v);
    try std.testing.expectError(error.DamagedFile, tileStarts(dir, 4096, size - 1, 8704, 6144));
    try std.testing.expectError(error.DamagedFile, tileStarts(dir, 4096, size + 1, 8704, 6144));
    const second = offsets + 17 * 4;
    for ([_]u32{ 4096, 4096 + 127, 4096 + 129 }) |offset| {
        std.mem.writeInt(u32, bytes[second..][0..4], offset, .little);
        try std.testing.expectError(error.DamagedFile, tileStarts(dir, 4096, size, 8704, 6144));
    }
    std.mem.writeInt(u32, bytes[second..][0..4], 4096 + 128, .little);
    bytes[counts] = 0;
    try std.testing.expectError(error.DamagedFile, tileStarts(dir, 4096, size, 8704, 6144));
    try std.testing.expectError(error.UnsupportedArw, tileStarts(dir, 4096, size, 8704, 6145));
}

test "Sony lateral CA reads signed red then blue knots inside the metadata prefix" {
    var bytes: [104]u8 = @splat(0);
    bytes[8] = 2;
    tiff.field(&bytes, 10, .little, 0x7034, 3, 1, 1);
    tiff.field(&bytes, 22, .little, 0x7035, 8, 33, 38);
    bytes[38] = 32;
    for (0..32) |i|
        std.mem.writeInt(i16, bytes[40 + 2 * i ..][0..2], @as(i16, @intCast(i)) - 16, .little);
    const input = Input{
        .root = .{ .data = &.{}, .order = .little, .rows = &.{} },
        .raw = try Ifd.init(&bytes, .little, 8),
        .payload = &.{},
        .layout = .{ .compressed = @splat(0) },
        .neutral = .{ 1, 1, 1 },
        .iso = 250,
    };
    try std.testing.expect(!sg_a7iv_profile_supported("", 0, false));
    try std.testing.expect(input.supportsDetail());
    var other = input;
    for ([_]u16{ 99, 100, 160, 250, 251, 320, 800, 6400, 6401 }) |iso| {
        other.iso = iso;
        try std.testing.expectEqual(iso >= 100 and iso <= 250, other.controlled());
        other.layout = .{ .lossless = @splat(0) };
        try std.testing.expectEqual(iso >= 100 and iso <= 6400, other.controlled());
        other = input;
    }
    other.iso = 100;
    try std.testing.expect(!other.supportsDetail());
    other.layout = .{ .lossless = @splat(0) };
    try std.testing.expect(other.supportsDetail());
    for ([_]u16{ 250, 12800 }) |iso| {
        other.iso = iso;
        try std.testing.expect(!other.supportsDetail());
    }
    const ca = try input.lateralCA();
    try std.testing.expectEqual(-16, ca[0].knots[0]);
    try std.testing.expectEqual(-1, ca[0].knots[15]);
    try std.testing.expectEqual(0, ca[1].knots[0]);
    try std.testing.expectEqual(15, ca[1].knots[15]);
    for ([_]usize{ 18, 38 }) |i| {
        bytes[i] ^= 1;
        try std.testing.expectError(error.UnsupportedArw, input.lateralCA());
        try std.testing.expect(!input.supportsDetail());
        try std.testing.expect(!input.controlled());
        bytes[i] ^= 1;
    }
    for ([_]usize{ 24, 26 }) |i| {
        bytes[i] ^= 1;
        try std.testing.expectError(error.InvalidDirectory, input.lateralCA());
        bytes[i] ^= 1;
    }
    bytes[30] += 1;
    try std.testing.expectError(error.InvalidOffset, input.lateralCA());
    bytes[30] -= 1;
    // The shorter grid packs blue immediately after red, then pads the packet.
    bytes[38] = 22;
    @memset(bytes[84..], 0);
    const short = try input.lateralCA();
    try std.testing.expect(!input.controlled());
    try std.testing.expectEqual(11, short[1].count);
    try std.testing.expectEqual(-6, short[0].knots[10]);
    try std.testing.expectEqual(-5, short[1].knots[0]);
    try std.testing.expectEqual(5, short[1].knots[10]);
}

test "Sony distortion is optional and requires the matching lens, layout and signed packet" {
    var bytes: [132]u8 = @splat(0);
    bytes[8] = 1;
    tiff.field(&bytes, 10, .little, 34665, 4, 1, 26);
    bytes[26] = 1;
    tiff.field(&bytes, 28, .little, 42036, 2, 15, 76);
    @memcpy(bytes[76..91], "FE 50mm F2.5 G\x00");
    bytes[44] = 2;
    tiff.field(&bytes, 46, .little, 0x7036, 3, 1, 17);
    tiff.field(&bytes, 58, .little, 0x7037, 8, 17, 98);
    bytes[98] = 16;
    for (0..16) |i|
        std.mem.writeInt(i16, bytes[100 + i * 2 ..][0..2], @as(i16, @intCast(i)) - 7, .little);
    var input = Input{
        .root = try Ifd.init(&bytes, .little, 8),
        .raw = try Ifd.init(&bytes, .little, 44),
        .payload = &.{},
        .layout = .{ .compressed = @splat(0) },
        .neutral = .{ 1, 1, 1 },
        .iso = 100,
    };
    try std.testing.expectEqual(-7, (try input.distortion())[0]);
    try std.testing.expectEqual(3520, input.optics().cx);
    input.layout = .{ .lossless = @splat(0) };
    try std.testing.expectError(error.InvalidDirectory, input.distortion());
    tiff.field(&bytes, 28, .little, 42036, 2, 21, 76);
    @memcpy(bytes[76..97], "FE 24-105mm F4 G OSS\x00");
    try std.testing.expectEqual(8, (try input.distortion())[15]);
    try std.testing.expectEqual(2343, input.optics().cy);
    for ([_]usize{ 54, 76, 98 }) |i| {
        bytes[i] ^= 1;
        try std.testing.expectError(error.UnsupportedArw, input.distortion());
        bytes[i] ^= 1;
    }
    for ([_]usize{ 30, 48, 50, 60, 62 }) |i| {
        bytes[i] ^= 1;
        try std.testing.expectError(error.InvalidDirectory, input.distortion());
        bytes[i] ^= 1;
    }
    bytes[66] += 1;
    try std.testing.expectError(error.InvalidOffset, input.distortion());
}

test "Sony APS-C Bayer crop, sensor bounds and uncompressed strip must agree" {
    var header = fixture();
    tiff.field(&header, 142, .little, 256, 3, 1, 4736);
    tiff.field(&header, 154, .little, 257, 3, 1, 3132);
    tiff.field(&header, 166, .little, 259, 3, 1, 1);
    tiff.field(&header, 238, .little, 0x7000, 3, 1, 0);
    tiff.field(&header, 274, .little, 278, 3, 1, 3132);
    tiff.field(&header, 286, .little, 279, 4, 1, 2 * aps_strip_size);
    @memset(header[376..384], 0);
    for (aps_crop, 0..) |v, i| std.mem.writeInt(u32, header[400 + i * 4 ..][0..4], v, .little);
    const data = try std.testing.allocator.alloc(u8, header.len + 2 * aps_strip_size);
    defer std.testing.allocator.free(data);
    @memcpy(data[0..header.len], &header);
    const input = try parse(data);
    try std.testing.expect(input.layout == .uncompressed and !input.controlled());
    // Uncompressed cameras can retain a valid curve for packet mode.
    @memcpy(data[376..384], fixture()[376..384]);
    try std.testing.expect((try parse(data)).layout == .uncompressed);
    @memset(data[376..384], 0);
    try std.testing.expectEqual([2]usize{ 4736, 3132 }, input.rawSize());
    try std.testing.expectEqual(aps_crop, input.defaultCrop());
    try std.testing.expectError(error.DamagedFile, parse(data[0 .. data.len - 1]));
    data[376] = 1;
    try std.testing.expect(!(try parse(data)).estimated);
    for ([_]usize{ 400, 404, 408, 412 }) |i| {
        data[i] ^= 1;
        try std.testing.expect((try parse(data)).estimated);
        data[i] ^= 1;
    }
    // A single strip may declare more rows than the image contains.
    data[282] += 1;
    _ = try parse(data);
    data[282] -= 2;
    if (parse(data)) |_| return error.ExpectedRejection else |err| try std.testing.expectEqual(error.UnsupportedArw, err);
    data[282] += 1;
    for ([_]usize{ 150, 162, 174, 246 }) |i| {
        data[i] ^= 1;
        try std.testing.expectError(error.UnsupportedArw, parse(data));
        data[i] ^= 1;
    }
}

test "Sony strips with EXIF framing reject a crop that would read packet padding" {
    var data: [88]u8 = @splat(0);
    data[8] = 1;
    tiff.field(&data, 10, .little, 34665, 4, 1, 32);
    data[32] = 2;
    tiff.field(&data, 34, .little, 40962, 4, 1, 3936);
    tiff.field(&data, 46, .little, 40963, 4, 1, 2624);
    const root = try Ifd.init(&data, .little, 8);
    const raw = try Ifd.init(&data, .little, 64);
    try std.testing.expectEqual([4]u32{ 12, 12, 3936, 2624 }, try sensorCrop(root, raw, 3968, 2648));
    try std.testing.expectError(error.UnsupportedArw, sensorCrop(root, raw, 3936, 2648));
    try std.testing.expectError(error.UnsupportedArw, sensorCrop(root, raw, 4000, 2648));
    try std.testing.expectError(error.UnsupportedArw, sensorCrop(root, raw, 3968, 2622));
    tiff.field(&data, 34, .little, 40962, 4, 1, 6000);
    tiff.field(&data, 46, .little, 40963, 4, 1, 3376);
    try std.testing.expectEqual([4]u32{ 12, 324, 6000, 3376 }, try sensorCrop(root, raw, 6048, 4024));
}

test "short Sony distortion packets fill the crop for both signs and ignore padding" {
    var bytes: [80]u8 = @splat(0);
    bytes[8] = 2;
    tiff.field(&bytes, 10, .little, 0x7036, 3, 1, 17);
    tiff.field(&bytes, 22, .little, 0x7037, 8, 17, 40);
    bytes[40] = 11;
    @memset(bytes[64..74], 0x7f);
    const dir = try Ifd.init(&bytes, .little, 8);
    const input = Input{
        .root = dir,
        .raw = dir,
        .payload = &.{},
        .layout = .{ .compressed = @splat(0) },
        .neutral = .{ 1, 1, 1 },
        .iso = 100,
        .profile = .{ .matrices = @import("camera_profiles.zig").arw },
    };
    const g = input.optics();
    for ([_]bool{ true, false }) |barrel| {
        for (0..11) |i| {
            const r = @as(f64, @floatFromInt(i)) / 10;
            const t = r * r;
            const shift = if (barrel) 0.07 + t * (-0.27 + t * (0.08 - 0.04 * t)) else 0.04 * t;
            std.mem.writeInt(i16, bytes[42 + 2 * i ..][0..2], @intFromFloat(@round(16384 * shift)), .little);
        }
        const p = try @import("sony_distortion.zig").embedded(&input) orelse return error.MissingDistortion;
        const edge = (g.cy - 1) / g.radius;
        const scale = p[0] + edge * edge * (p[1] + edge * edge * (p[2] + edge * edge * p[3]));
        const corner = p[0] + p[1] + p[2] + p[3];
        try std.testing.expect(scale <= 1 and corner <= 1);
        try std.testing.expect(if (barrel) scale > 0.999 and corner < 0.90 else corner > 0.999 and scale < 0.98);
    }
}
