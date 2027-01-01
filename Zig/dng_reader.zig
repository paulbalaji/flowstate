//! File-driven Bayer and linear RGB DNG preparation (DNG 1.7.1, chapters 3–6). No model routing.
//! Pass the result to the same Colour, reduction and delivery stages as
//! checked cameras. Required corrections precede orientation and crop.
const std = @import("std");
const pages = @import("pages.zig");
const dng = @import("dng_warp.zig");
const Ifd = dng.Ifd;
const develop = @import("raw_develop.zig");
const noise = @import("raw_noise.zig");
const optics = @import("iphone_mosaic.zig");
const radial = @import("radial.zig");
const warp = @import("warp_probe.zig");
const Map = @import("dng_gain_map.zig").Map;
const Camera = @import("sample.zig").Camera;
const Sample = @import("sample.zig").Sample;
const Scale = @import("sample.zig").Scale;
const bare = @import("sample.zig").bare;
const wrap = @import("sample.zig").wrap;
const sensor = @import("raw_shadows.zig");
const Grid = sensor.Grid;
const Rotation = @import("raw_rotation.zig").Rotation;
const Repairs = @import("mosaic.zig").Repairs;
const Mosaic = @import("mosaic.zig").Mosaic;
const Profile = @import("dcp.zig").Profile;
const wb = @import("dcp_neutral.zig");
/// Profile, white, and whether the file records that white.
const Calibration = struct { Profile, [3]f64, bool };
const allocator = std.heap.page_allocator;

// Only the file-driven DNG frame keeps the original rotation here.
// Some checked readers turn the sensor samples during preparation.
pub export fn sg_dng_orientation(frame: *const develop.Prepared) u16 {
    return if (frame.model == .dng or frame.model == .bayer) frame.rotation.tag() else 0;
}

fn integers(ifd: Ifd, tag: u16, comptime n: usize) ![n]usize {
    const row = ifd.find(tag) orelse return error.MissingTag;
    const kind = dng.short(row[2..], ifd.order);
    const bytes = switch (kind) {
        3 => try ifd.read(tag, 3, n),
        4 => try ifd.read(tag, 4, n),
        5 => try ifd.read(tag, 5, n),
        else => return error.InvalidDirectory,
    };
    var out: [n]usize = undefined;
    for (&out, 0..) |*v, i| v.* = switch (kind) {
        3 => dng.short(bytes[i * 2 ..], ifd.order),
        4 => dng.word(bytes[i * 4 ..], ifd.order),
        else => blk: {
            const num = dng.word(bytes[i * 8 ..], ifd.order);
            const den = dng.word(bytes[i * 8 + 4 ..], ifd.order);
            if (den == 0 or num % den != 0) return error.NonIntegralValue;
            break :blk num / den;
        },
    };
    return out;
}

pub fn value(ifd: Ifd, tag: u16, default: ?usize) !usize {
    if (ifd.find(tag) == null) return default orelse error.MissingTag;
    return (try integers(ifd, tag, 1))[0];
}

fn ratios(ifd: Ifd, tag: u16, comptime n: usize) ![n]f64 {
    const bytes = try ifd.read(tag, 5, n);
    var out: [n]f64 = undefined;
    for (&out, 0..) |*v, i| {
        const num: f64 = @floatFromInt(dng.word(bytes[i * 8 ..], ifd.order));
        const den = dng.word(bytes[i * 8 + 4 ..], ifd.order);
        if (den == 0) return error.InvalidRatio;
        v.* = num / @as(f64, @floatFromInt(den));
    }
    return out;
}

fn text(ifd: Ifd, tag: u16) ![]const u8 {
    return if (ifd.find(tag) != null) ifd.values(tag, 2) else "";
}

// Never use a less restrictive reader to retry a failed checked camera.
// Converters may retain either Model or UniqueCameraModel, with padding.
pub fn checkedCamera(ifd: Ifd) !bool {
    for ([_]u16{ 272, 50708 }) |tag| {
        const name = std.mem.trim(u8, std.mem.sliceTo(try text(ifd, tag), 0), " \t");
        for ([_][]const u8{
            "LEICA Q3",             "Q3",             "RICOH GR III",          "GR III",          "NIKON ZR",      "ZR",
            "ILCE-7M4",             "Sony ILCE-7M4",  "Sony a7 IV",
            "Sony α7 IV",
            "Canon EOS 5D Mark IV", "EOS 5D Mark IV", "Canon EOS R6 Mark III", "EOS R6 Mark III", "iPhone 18 Pro", "Apple iPhone 18 Pro",
        }) |body| if (std.ascii.eqlIgnoreCase(name, body)) return true;
        const phone = if (std.ascii.startsWithIgnoreCase(name, "Apple ")) name[6..] else name;
        if (std.ascii.startsWithIgnoreCase(phone, "iPhone19,2") or std.ascii.startsWithIgnoreCase(phone, "iPhone 18 Pro ")) return true;
    }
    return false;
}

pub fn subImage(root: Ifd, offset: usize) !Ifd {
    const child = try Ifd.init(root.data, root.order, offset);
    if (root.overlaps(offset, 6 + 12 * child.rows.len)) return error.InvalidOffset;
    return child;
}

fn rawSubIfd(root: Ifd, offset: usize) !?Ifd {
    const child = try subImage(root, offset);
    if (try value(child, 254, 0) != 0 or child.find(256) == null or child.find(257) == null) return null;
    return child;
}

pub fn rawDirectory(root: Ifd) !Ifd {
    if ((try root.read(50706, 1, 4))[0] != 1 or (root.find(50707) != null and
        dng.word(try root.read(50707, 1, 4), .big) > 0x01070100)) return error.UnsupportedDngVersion;
    var raw: ?Ifd = if (try value(root, 254, 0) == 0) root else null;
    var missing: anyerror = error.MissingRawImage;
    if (root.find(330)) |entry| {
        // A broken preview must not hide a full image in IFD0 or a sibling.
        if (dng.word(entry[4..], root.order) > 64) return raw orelse error.TooManyImages;
        const children = root.subIfdOffsets() catch |err| return raw orelse err;
        for (0..children.len / 4) |i| {
            const child = rawSubIfd(root, dng.word(children[4 * i ..], root.order)) catch |err| {
                missing = err;
                continue;
            };
            if (child) |image| {
                if (raw != null and raw.?.offset != image.offset) return error.MultipleRawImages;
                raw = image;
            }
        }
    }
    return raw orelse missing;
}

// A linked image can have its own preview and RAW SubIFD. A broken
// sibling must never prevent the first exposure from opening.
fn hasLinkedExposure(root: Ifd, first: Ifd) bool {
    var next = root.next();
    for (0..64) |_| {
        if (next == 0) break;
        const linked = subImage(root, next) catch break;
        next = linked.next();
        const image = if (linked.find(50706) != null) rawDirectory(linked) catch continue else linked;
        if (image.offset == first.offset or (value(image, 254, 0) catch continue) != 0) continue;
        const kind = value(image, 262, null) catch continue;
        if ((kind == 32803 or kind == 34892) and image.find(256) != null and image.find(257) != null) return true;
    }
    return false;
}

fn phase(pattern: []const u8) !usize {
    const patterns = [_][]const u8{ "\x00\x01\x01\x02", "\x01\x00\x02\x01", "\x01\x02\x00\x01", "\x02\x01\x01\x00" };
    for (patterns, 0..) |expected, i| if (std.mem.eql(u8, pattern, expected)) return i;
    return error.ExpectedBayer2x2;
}

fn bayerPhase(raw: Ifd) !usize {
    const kind = try value(raw, 262, 0);
    const planes = try value(raw, 277, 1);
    if (kind == 34892 and planes == 1) return error.MonochromeCamera;
    if (kind == 32803 and raw.find(33421) == null) return error.MissingCfaDimensions;
    if (kind != 32803 or planes != 1 or
        try value(raw, 50711, 1) != 1 or !try raw.matches(33421, &.{ 2, 2 }) or
        (raw.find(50710) != null and !std.mem.eql(u8, try raw.read(50710, 1, 3), "\x00\x01\x02")))
        return error.ExpectedBayer2x2;
    if (raw.find(33422) == null) return error.MissingCfaPattern;
    return phase(try raw.read(33422, 1, 4));
}

// DefaultScale describes pixel spacing. A crop alone cannot implement it.
fn checkScale(raw: Ifd) !void {
    if (!(raw.unit(50718, &.{ 1, 1 }) catch false)) return error.UnsupportedScale;
}

const Geometry = struct {
    width: usize,
    height: usize,
    left: usize,
    top: usize,
    w: usize,
    h: usize,
    x: usize,
    y: usize,
    cols: usize,
    rows: usize,

    estimated: *bool,
    lens_warning: ?*bool = null,
    repairs: ?*Repairs = null,
    has_list: ?*bool = null,

    fn missed(self: Geometry, id: u32) void {
        if (isLens(id)) {
            if (self.lens_warning) |warning| warning.* = true;
        } else self.estimated.* = true;
    }

    fn read(raw: Ifd, estimated: *bool) !Geometry {
        const width = try value(raw, 256, null);
        const height = try value(raw, 257, null);
        if (width < 2 or height < 2 or width > 65535 or height > 65535 or width * height > @import("raw_support.zig").maximum_sites) return error.InvalidDimensions;
        var area = [4]usize{ 0, 0, height, width };
        if (raw.find(50829) != null) {
            const rect = integers(raw, 50829, 4) catch [4]usize{ 0, 0, 0, 0 };
            const top, const left, const bottom, const right = rect;
            if (bottom <= height and right <= width and bottom > top + 1 and right > left + 1)
                area = rect
            else
                estimated.* = true;
        }
        const top, const left, const bottom, const right = area;
        const w = right - left;
        const h = bottom - top;
        var g = Geometry{ .width = width, .height = height, .top = top, .left = left, .w = w, .h = h, .x = 0, .y = 0, .cols = w, .rows = h, .estimated = estimated };
        try checkScale(raw);
        g.defaultCrop(raw) catch |err| switch (err) {
            error.NonIntegralValue, error.UnsupportedCrop => return error.UnsupportedCrop,
            else => estimated.* = true,
        };
        if (raw.find(51125) != null) g.userCrop(raw) catch return error.UnsupportedCrop;
        return g;
    }

    fn defaultCrop(g: *Geometry, raw: Ifd) !void {
        const x, const y = if (raw.find(50719) != null) try integers(raw, 50719, 2) else [2]usize{ 0, 0 };
        const cols, const rows = if (raw.find(50720) != null) try integers(raw, 50720, 2) else [2]usize{ g.w, g.h };
        if (cols == 0 or rows == 0 or x + cols > g.w or y + rows > g.h) return error.UnsupportedCrop;
        g.x = x;
        g.y = y;
        g.cols = cols;
        g.rows = rows;
    }

    // DefaultUserCrop is relative to the default image, in sensor order.
    fn userCrop(g: *Geometry, raw: Ifd) !void {
        const bounds = try ratios(raw, 51125, 4);
        var rect: [4]usize = undefined;
        for (bounds, &rect, 0..) |v, *edge, i| {
            if (v > 1) return error.UnsupportedCrop;
            edge.* = @intFromFloat(@round(v * @as(f64, @floatFromInt(if (i % 2 == 0) g.rows else g.cols))));
        }
        const top, const left, const bottom, const right = rect;
        if (bottom <= top or right <= left) return error.UnsupportedCrop;
        g.x += left;
        g.y += top;
        g.cols = right - left;
        g.rows = bottom - top;
    }
};

fn profile(root: Ifd) !Profile {
    if (root.find(52529) != null or root.find(52531) != null) return error.UnsupportedThirdIlluminant;
    const dual = root.find(50722) != null;
    if (!dual and (root.find(50779) != null or root.find(50724) != null)) return error.MissingSecondColourMatrix;
    const light1 = if (dual) dng.short(try root.read(50778, 3, 1), root.order) else null;
    const light2 = if (dual) dng.short(try root.read(50779, 3, 1), root.order) else null;
    var result = Profile{
        .model = "DNG",
        .illuminant1 = light1,
        .illuminant2 = light2,
        .matrix1 = try dng.colourMatrix(root, 50721),
        .matrix2 = if (dual) try dng.colourMatrix(root, 50722) else null,
    };
    if (root.find(50964) != null or root.find(50965) != null) {
        if (root.find(50964) == null or dual != (root.find(50965) != null)) return error.IncompleteForwardMatrix;
        result.forward1 = try dng.colourMatrix(root, 50964);
        if (dual) result.forward2 = try dng.colourMatrix(root, 50965);
    }
    const analog: [3]f64 = if (root.find(50727) != null) try ratios(root, 50727, 3) else @splat(1);
    for (analog) |v| if (!(v > 0)) return error.UnsupportedCalibration;
    const matching = std.mem.eql(u8, try text(root, 50931), try text(root, 50932));
    var pair: [2][9]f64 = @splat(@import("perspective.zig").identity);
    for (&pair, [_]u16{ 50723, 50724 }) |*m, tag| {
        if (matching and root.find(tag) != null) m.* = try dng.colourMatrix(root, tag);
        for (m, 0..) |*v, i| v.* *= analog[i / 3];
        _ = try wb.solveLinear(m.*, @splat(1));
    }
    if (!dual) pair[1] = pair[0];
    result.camera_calibration = pair;
    _ = try @import("dcp_neutral.zig").weight(result, 5000);
    return result;
}

fn checkWhite(p: Profile, white: [3]f64) ![3]f64 {
    const peak = @max(white[0], white[1], white[2]);
    if (!(peak > 0)) return error.InvalidNeutral;
    var neutral = white;
    for (&neutral) |*v| {
        v.* /= peak;
        if (!(v.* >= 0.001 and v.* <= 1)) return error.InvalidNeutral;
    }
    _ = try wb.asShot(p, neutral);
    _ = try develop.profileTransform(p, neutral, .{});
    return neutral;
}

fn asShot(root: Ifd, p: Profile) ![3]f64 {
    if (root.find(50729) != null) {
        if (root.find(50728) != null) return error.InvalidNeutral;
        return checkWhite(p, try wb.neutralFromXY(p, try ratios(root, 50729, 2)));
    }
    return checkWhite(p, try ratios(root, 50728, 3));
}

fn calibration(root: Ifd, linear: bool, estimated: *bool) !Calibration {
    // Prefer the complete file calibration, then a usable single light.
    // A broken pair must not discard a good matrix or the capture white.
    const daylight = [2]f64{ 0.3127, 0.3290 };
    var fallback: ?Calibration = null;
    for ([_]u16{ 0, 50721, 50722 }) |tag| {
        const p = if (tag == 0) profile(root) catch continue else Profile{
            .model = "DNG",
            .matrix1 = dng.colourMatrix(root, tag) catch continue,
        };
        if (tag != 0) estimated.* = true;
        if (asShot(root, p)) |white| return .{ p, white, true } else |_| {}
        if (fallback == null) {
            const white = wb.neutralFromXY(p, daylight) catch continue;
            fallback = .{ p, checkWhite(p, white) catch continue, false };
        }
    }
    estimated.* = true;
    if (fallback) |pair| return pair;
    // Already demosaiced channels may be display RGB. Use linear sRGB
    // primaries there and the measured sensor mean for a Bayer mosaic.
    const p = if (linear) Profile{
        .model = "Linear RGB",
        .matrix1 = .{ 3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252 },
    } else @import("camera_profiles.zig").all_sensors;
    if (asShot(root, p)) |white| return .{ p, white, true } else |_| {}
    return .{ p, try checkWhite(p, try wb.neutralFromXY(p, daylight)), false };
}

fn exposure(root: Ifd, tag: u16) !f64 {
    if (root.find(tag) == null) return 0;
    const bytes = try root.read(tag, 10, 1);
    const n: i32 = @bitCast(dng.word(bytes, root.order));
    const den: i32 = @bitCast(dng.word(bytes[4..], root.order));
    if (den <= 0) return error.InvalidExposure;
    const ev = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(den));
    if (@abs(ev) > 16) return error.InvalidExposure;
    return ev;
}

// TIFF specifies the start of each strip. An unusual byte count can
// also fit unpacked words, or a writer using the opposite bit order.
// Compare differences at equal CFA sites (or equal RGB channels) with
// the differences across half an image. Flat or noisy data cannot vote.
const Packing = enum {
    msb,
    lsb,
    little,
    big,

    fn sample(self: Packing, bytes: []const u8, pitch: usize, bits: usize, i: usize) u16 {
        if (self == .little or self == .big) return dng.short(bytes[2 * i ..], if (self == .little) .little else .big);
        const bit = (i % pitch) * bits;
        const start = (i / pitch) * ((pitch * bits + 7) / 8) + bit / 8;
        const end = ((bit % 8) + bits + 7) / 8;
        var v: u32 = 0;
        for (0..end) |j| v = (v << 8) | bytes[start + if (self == .msb) j else end - 1 - j];
        const shift = if (self == .msb) end * 8 - bit % 8 - bits else bit % 8;
        return @intCast((v >> @intCast(shift)) & ((@as(u32, 1) << @intCast(bits)) - 1));
    }

    fn score(self: Packing, bytes: []const u8, pitch: usize, bits: usize, step: usize, count: usize) u64 {
        if ((self == .little or self == .big) and bytes.len < count * 2) return std.math.maxInt(u64);
        const far = pitch / (2 * step) * step;
        if (far < step * 2) return std.math.maxInt(u64);
        var near_sum: u64 = 0;
        var far_sum: u64 = 0;
        var i: usize = 0;
        while (i < count) : (i += (count / 4096) | 1) {
            const x = i % pitch;
            const a = self.sample(bytes, pitch, bits, i);
            const b = self.sample(bytes, pitch, bits, if (x < far) i + step else i - step);
            const c = self.sample(bytes, pitch, bits, if (x < far) i + far else i - far);
            if (@max(a, b, c) >= @as(usize, 1) << @intCast(bits)) return std.math.maxInt(u64);
            near_sum += @max(a, b) - @min(a, b);
            far_sum += @max(a, c) - @min(a, c);
        }
        if (near_sum * 2 >= far_sum) return std.math.maxInt(u64);
        return near_sum;
    }

    fn resolve(bytes: []const u8, pitch: usize, bits: usize, step: usize, out: []u16) !void {
        var best: Packing = .msb;
        var first: u64 = std.math.maxInt(u64);
        var second = first;
        for ([_]Packing{ .msb, .lsb, .little, .big }) |kind| {
            if (bits == 16 and (kind == .msb or kind == .lsb)) continue;
            const difference = kind.score(bytes, pitch, bits, step, out.len);
            if (difference < first) {
                second = first;
                first = difference;
                best = kind;
            } else second = @min(second, difference);
        }
        if (first >= second / 2) return error.AmbiguousPacking;
        for (out, 0..) |*v, i| {
            v.* = best.sample(bytes, pitch, bits, i);
            if (v.* >= @as(usize, 1) << @intCast(bits)) return error.InvalidSample;
        }
    }
};

fn strip(bytes: []const u8, pitch: usize, bits: usize, compression: usize, order: std.lang.Endian, out: []u16) !void {
    if (compression == 7) return mosaicJpeg(bytes, pitch, bits, false, out);
    if (compression != 1) return error.UnsupportedCompression;
    // A final uncompressed strip may include sector padding.
    const size = (pitch * bits + 7) / 8 * (out.len / pitch);
    if (bytes.len < size) return error.InvalidStrip;
    if (bits == 16) {
        for (out, 0..) |*v, i| v.* = dng.short(bytes[i * 2 ..], order);
    } else {
        // Non-byte-aligned samples are packed most significant bit first.
        var buffer: u32 = 0;
        var used: u5 = 0;
        var pos: usize = 0;
        for (out, 0..) |*v, i| {
            if (i % pitch == 0) used = 0; // Each TIFF row starts on a byte boundary.
            while (used < bits) {
                buffer = (buffer << 8) | bytes[pos];
                used += 8;
                pos += 1;
            }
            used -= @intCast(bits);
            v.* = @intCast((buffer >> used) & ((@as(u32, 1) << @intCast(bits)) - 1));
        }
    }
}

fn mosaicJpeg(bytes: []const u8, pitch: usize, bits: usize, allow_escape: bool, out: []u16) !void {
    const jpeg = @import("lossless_jpeg.zig");
    const header = try jpeg.Header.read(bytes);
    const h = out.len / pitch;
    if (header.bits == 16 and bits == 16)
        return @import("r6_tile.zig").decodeMosaic(header, pitch, h, allow_escape, out);
    if (header.bits == 14 and bits >= 14) {
        if (header.components == 2) return @import("q3_mosaic.zig").unpackHorizontal14(12, header, pitch, h, out);
        try header.check(14, 0x11, &.{0}, 6);
        if (header.columns * header.rows != out.len) return error.InvalidDimensions;
        return jpeg.predict6(header.dc[0], header.entropy, header.columns, out);
    }
    if (bits != 12) return error.UnsupportedJpeg;
    try header.check(12, 0x11, &.{ 0, 0 }, 1);
    if (header.columns * 2 != pitch or header.rows != h) return error.InvalidDimensions;
    return jpeg.decodeScan(13, 12, 2, 1, .ones, .{header.dc[0]}, header.entropy, pitch, h, out);
}

fn block(bytes: []const u8, w: usize, h: usize, channels: usize, bits: usize, compression: usize, order: std.lang.Endian, allow_escape: bool, samples: []u16) !void {
    if (channels == 1 and compression == 7) return mosaicJpeg(bytes, w, bits, allow_escape, samples);
    if (compression == 1 or channels == 1) return strip(bytes, w * channels, bits, compression, order, samples);
    const rgb: [][3]u16 = @ptrCast(samples);
    switch (compression) {
        7 => try @import("iphone_jpeg.zig").unpackRgb(bytes, w, h, bits, rgb),
        34892, 52546 => try @import("iphone_jxl.zig").rgb(bytes, w, h, bits, compression == 52546, rgb),
        else => return error.UnsupportedCompression,
    }
}

// TIFF allows SHORT as well as LONG strip locations and byte counts.
pub const Locations = struct {
    data: []const u8,
    order: std.lang.Endian,
    short: bool,

    pub fn read(raw: Ifd, tag: u16, count: u32) !Locations {
        const row = raw.find(tag) orelse return error.MissingTag;
        if (dng.word(row[4..], raw.order) != count) return error.TruncatedBlock;
        const small = dng.short(row[2..], raw.order) == 3;
        return .{ .data = if (small) try raw.read(tag, 3, count) else try raw.read(tag, 4, count), .short = small, .order = raw.order };
    }

    pub fn at(self: Locations, i: usize) usize {
        return if (self.short) dng.short(self.data[i * 2 ..], self.order) else dng.word(self.data[i * 4 ..], self.order);
    }

    fn earlier(_: void, a: []const u8, b: []const u8) bool {
        return @intFromPtr(a.ptr) < @intFromPtr(b.ptr);
    }

    fn validate(raw: Ifd, root: Ifd, offsets: Locations, sizes: Locations, count: usize) !void {
        // Sort a separate list so decoding still follows the image order.
        // Include the two tables: a tile cannot contain its own offsets.
        const ranges = try allocator.alloc([]const u8, count + 2);
        defer allocator.free(ranges);
        ranges[0] = offsets.data;
        ranges[1] = sizes.data;
        for (ranges[2..], 0..) |*range, i| {
            const start = offsets.at(i);
            const len = sizes.at(i);
            if (len == 0) return error.TruncatedBlock;
            range.* = dng.region(raw.data, start, len) catch return error.TruncatedBlock;
            if (raw.overlaps(start, len) or root.overlaps(start, len)) return error.InvalidOffset;
        }
        std.mem.sortUnstable([]const u8, ranges, {}, earlier);
        for (ranges[1..], ranges[0 .. ranges.len - 1]) |next, prev| {
            if (@intFromPtr(next.ptr) < @intFromPtr(prev.ptr) + prev.len) return error.TruncatedBlock;
        }
    }
};

// DNG, NEF and ARW use the same TIFF dimensions and strip or tile
// locations. Only inspect the sensor image, never optional corrections.
pub fn damagedStorage(data: []const u8) !bool {
    const root = try Ifd.root(data);
    const raw = if (root.find(50706) != null) try rawDirectory(root) else blk: {
        const entry = root.find(330) orelse return false;
        if (dng.word(entry[4..], root.order) > 64) return false;
        const offsets = try root.subIfds();
        for (0..offsets.len / 4) |i| {
            const child = try Ifd.init(data, root.order, dng.word(offsets[4 * i ..], root.order));
            if (try value(child, 254, 0) == 0 and try value(child, 262, 0) == 32803) break :blk child;
        }
        return false;
    };
    for ([_]u16{ 256, 257, 278, 322, 323 }) |tag| if (try value(raw, tag, 1) == 0) return true;
    // A lossless Sony strip encloses its tiles. Check the outer range
    // here. The Sony reader checks that its tiles partition it exactly.
    const tag: u16 = if (raw.find(273) != null) 273 else 324;
    const entry = raw.find(tag) orelse return false;
    const count = dng.word(entry[4..], raw.order);
    if (count == 0) return true;
    if (count > 1_000_000) return false;
    const offsets = try Locations.read(raw, tag, count);
    const sizes = try Locations.read(raw, if (tag == 273) 279 else 325, count);
    try Locations.validate(raw, root, offsets, sizes, count);
    return false;
}

fn unpack(raw: Ifd, g: Geometry, bits: usize, channels: usize, samples: []u16) !void {
    const compression = try value(raw, 259, 1);
    const tiled = raw.find(324) != null;
    if (tiled and (raw.find(273) != null or raw.find(279) != null)) return error.ConflictingStorage;
    const w = if (tiled) try value(raw, 322, null) else g.width;
    const h = if (tiled) try value(raw, 323, null) else @min(g.height, try value(raw, 278, g.height));
    if (w == 0 or h == 0 or w > 65535 or h > 65535 or w * h > @import("raw_support.zig").maximum_sites) return error.InvalidBlockSize;
    const cols = (g.width + w - 1) / w;
    const count: u32 = @intCast(cols * ((g.height + h - 1) / h));
    if (count > 1_000_000) return error.TooManyBlocks;
    const offsets = try Locations.read(raw, if (tiled) 324 else 273, count);
    const sizes = try Locations.read(raw, if (tiled) 325 else 279, count);
    const root = try Ifd.root(raw.data);
    try Locations.validate(raw, root, offsets, sizes, count);
    if (channels == 1 and compression == 7 and tiled and raw.order == .big and bits == 16)
        return optics.unpack(try @import("iphone_dng.zig").Tiles.init(raw), allocator, samples);
    const allow_escape = channels == 1 and compression == 7 and bits == 16 and
        (try root.read(50706, 1, 4))[1] >= 1;
    const partial = tiled and (w != g.width or g.height % h != 0);
    const scratch = try allocator.alloc(u16, if (partial) w * h * channels else 0);
    defer allocator.free(scratch);
    for (0..count) |i| {
        const bytes = raw.data[offsets.at(i)..][0..sizes.at(i)];
        const x = i % cols * w;
        const y = i / cols * h;
        const rows = @min(h, g.height - y);
        const pitch = g.width * channels;
        const dst = if (partial) scratch else samples[y * pitch ..][0 .. rows * pitch];
        const lines = if (partial) h else rows;
        const size = (w * channels * bits + 7) / 8 * lines;
        if (compression == 1 and bytes.len > size) {
            g.estimated.* = true;
            if (bits > 8 and (bytes.len != std.mem.alignForward(usize, size, 512) or
                (bits < 16 and bytes.len == dst.len * 2)))
            {
                try Packing.resolve(bytes, w * channels, bits, if (channels == 1) 2 else 3, dst);
            } else try strip(bytes, w * channels, bits, compression, raw.order, dst);
        } else try block(bytes, w, lines, channels, bits, compression, raw.order, allow_escape, dst);
        if (partial) {
            const n = @min(w, g.width - x) * channels;
            for (0..rows) |r| @memcpy(samples[(y + r) * pitch + x * channels ..][0..n], scratch[r * w * channels ..][0..n]);
        }
    }
}

// DNG 1.7.1, MapPolynomial. Coordinates refer to the active image.
// The lossy JPEG samples are nonlinear until these maps have run.
fn polynomial(data: []const u8, pixels: [][3]u16, g: Geometry) !void {
    if (data.len < 44) return error.InvalidPolynomial;
    var area: [9]usize = undefined;
    for (&area, 0..) |*v, i| v.* = dng.word(data[i * 4 ..], .big);
    const top, const left, const bottom, const right, const first, const count, const dy, const dx, const degree = area;
    if (top >= bottom or left >= right or bottom > g.h or right > g.w or count == 0 or first + count > 3 or
        dx == 0 or dy == 0 or degree > 8 or data.len != 44 + degree * 8) return error.InvalidPolynomial;
    var coeff: [9]f64 = undefined;
    for (0..degree + 1) |i| {
        coeff[i] = try real(data[36 + 8 * i ..]);
        // Bound Horner's sum on [0, 1] before changing any samples.
        if (@abs(coeff[i]) > std.math.floatMax(f64) / 10) return error.InvalidPolynomial;
    }
    var y = top;
    while (y < bottom) : (y += dy) {
        var x = left;
        while (x < right) : (x += dx) {
            for (pixels[y * g.w + x][first .. first + count]) |*v| {
                const t = @as(f64, @floatFromInt(v.*)) / 65535;
                var result = coeff[degree];
                var k = degree;
                while (k > 0) {
                    k -= 1;
                    result = result * t + coeff[k];
                }
                if (!std.math.isFinite(result)) return error.InvalidPolynomial;
                v.* = warp.quantize(result * 65535);
            }
        }
    }
}

// A missing table is the identity. A present table needs at least one
// value, since codes beyond the recorded range use the final entry.
fn linearisation(raw: Ifd, limit: usize) !?[]const u8 {
    const entry = raw.find(50712) orelse return null;
    const count = dng.word(entry[4..], raw.order);
    if (count == 0 or count > limit) return error.InvalidLinearisationTable;
    return raw.read(50712, 3, count) catch return error.InvalidLinearisationTable;
}

fn linearCode(table: ?[]const u8, order: std.lang.Endian, code: u16) u16 {
    const lut = table orelse return code;
    const index = @min(@as(usize, code), lut.len / 2 - 1);
    return dng.short(lut[2 * index ..], order);
}

fn rgbFrame(raw: Ifd, g: Geometry) ![]Camera {
    const depths = try integers(raw, 258, 3);
    const bits = depths[0];
    if (bits < 8 or bits > 16 or bits != depths[1] or bits != depths[2]) return error.UnsupportedBitDepth;
    if (raw.find(339) != null and !try raw.matches(339, &.{ 1, 1, 1 })) return error.UnsupportedSampleFormat;
    const limit = @as(usize, 1) << @intCast(bits);
    const table = linearisation(raw, limit) catch blk: {
        g.estimated.* = true;
        break :blk null;
    };
    const black = try Black(3).levelsFor(raw, g, if (table == null) limit - 1 else 65535, limit - 1);
    defer black.deinit();
    const camera = try allocator.alloc(Camera, g.width * g.height);
    errdefer allocator.free(camera);
    try unpack(raw, g, bits, 3, @ptrCast(camera));
    // Identity calibration and no crop or lens warp: unpack already
    // produced the final plane. Avoid a second panorama-sized allocation.
    if (bits == 16 and table == null and g.cols == g.width and g.rows == g.height and
        raw.find(50714) == null and raw.find(50715) == null and raw.find(50716) == null and
        raw.find(51008) == null and raw.find(51009) == null and raw.find(51022) == null and
        std.mem.eql(f64, &black.span, &.{ 65535, 65535, 65535 })) return camera;
    try rgbCorrections(raw, 51008, g, bare(camera));
    const samples = bare(camera);
    const active = samples[0 .. g.w * g.h];
    for (0..g.h) |y| {
        const src = samples[(y + g.top) * g.width + g.left ..][0..g.w];
        for (src, 0..) |p, x| for (p, 0..) |code, c| {
            const v = linearCode(table, raw.order, code);
            active[y * g.w + x][c] = black.linear(x, y, c, v);
        };
    }
    try rgbCorrections(raw, 51009, g, active);
    const result = try crop(raw, g, wrap(active), .{});
    allocator.free(camera);
    return result;
}

// DNG 1.7.1 p. 99. Every CFA site shares one sample plane. Linear RGB
// has three planes. A pedestal varies locally but its plane's scale does not.
fn Black(comptime planes: usize) type {
    return struct {
        const Self = @This();
        const Levels = [planes]f64;
        levels: [4]Levels = @splat(@splat(0)),
        span: Levels = undefined,
        columns: []f64 = &.{},
        rows: []f64 = &.{},

        fn deltas(raw: Ifd, tag: u16, count: usize) ![]f64 {
            if (raw.find(tag) == null) return &.{};
            const data = try raw.read(tag, 10, @intCast(count));
            const values = try allocator.alloc(f64, count);
            errdefer allocator.free(values);
            for (values, 0..) |*v, i| {
                const n: i32 = @bitCast(dng.word(data[8 * i ..], raw.order));
                const d: i32 = @bitCast(dng.word(data[8 * i + 4 ..], raw.order));
                if (d <= 0) return error.InvalidRatio;
                v.* = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(d));
            }
            return values;
        }

        fn maxima(values: []const f64) [2]f64 {
            if (values.len == 0) return @splat(0);
            var result = values[0..2].*;
            for (values, 0..) |v, i| result[i & 1] = @max(result[i & 1], v);
            return result;
        }

        fn levelsFor(raw: Ifd, g: Geometry, ceiling: usize, fallback: usize) !Self {
            // DNG 1.7.1 p. 29 defines the missing tag, even with a lookup table.
            var white: [planes]usize = if (raw.find(50717) == null) @splat(fallback) else integers(raw, 50717, planes) catch @splat(0);
            for (&white) |*v| {
                if (v.* == 0 or v.* > ceiling) {
                    g.estimated.* = true;
                    v.* = fallback;
                }
            }
            return read(raw, g, white) catch |err| {
                try skipCorrection(g, err);
                var result = Self{};
                for (&result.span, white) |*span, w| span.* = @floatFromInt(w);
                return result;
            };
        }

        fn read(raw: Ifd, g: Geometry, white: [planes]usize) !Self {
            var self = Self{};
            errdefer self.deinit();
            const dims = if (raw.find(50713) != null) try integers(raw, 50713, 2) else [2]usize{ 1, 1 };
            for (dims) |v| if (v == 0 or v > 2) return error.UnsupportedBlackPattern;
            if (raw.find(50714)) |tag| {
                inline for (.{ 1, 2, 4 }) |sites| if (sites == dims[0] * dims[1]) {
                    const n = sites * planes;
                    const values = if (dng.short(tag[2..], raw.order) == 5) try ratios(raw, 50714, n) else blk: {
                        var result: [n]f64 = undefined;
                        for (&result, try integers(raw, 50714, n)) |*v, b| v.* = @floatFromInt(b);
                        break :blk result;
                    };
                    for (&self.levels, 0..) |*site, i| {
                        const index = (i / 2 % dims[0]) * dims[1] + i % dims[1];
                        site.* = values[index * planes ..][0..planes].*;
                    }
                };
            }
            self.columns = deltas(raw, 50715, g.w) catch |err| blk: {
                try skipCorrection(g, err);
                break :blk &.{};
            };
            self.rows = deltas(raw, 50716, g.h) catch |err| blk: {
                try skipCorrection(g, err);
                break :blk &.{};
            };
            // Combine only peaks that can occur together at the same site.
            const x = maxima(self.columns);
            const y = maxima(self.rows);
            for (&self.span, white, 0..) |*span, w, c| {
                var peak = -std.math.inf(f64);
                for (self.levels, 0..) |site, i| peak = @max(peak, site[c] + x[i & 1] + y[i / 2]);
                span.* = @as(f64, @floatFromInt(w)) - peak;
                if (span.* < 1) return error.InvalidBlackLevel;
            }
            return self;
        }

        fn deinit(self: Self) void {
            allocator.free(self.columns);
            allocator.free(self.rows);
        }

        fn linear(self: *const Self, x: usize, y: usize, c: usize, v: u16) u16 {
            var level = self.levels[2 * (y & 1) + (x & 1)][c];
            if (self.columns.len != 0) level += self.columns[x];
            if (self.rows.len != 0) level += self.rows[y];
            return warp.quantize((@as(f64, @floatFromInt(v)) - level) * 65535 / self.span[c]);
        }
    };
}

fn real(bytes: []const u8) !f64 {
    const n: f64 = @bitCast(std.mem.readInt(u64, bytes[0..8], .big));
    if (!std.math.isFinite(n)) return error.InvalidOpcode;
    return n;
}

const Rectilinear = struct {
    src: []const Camera,
    scale: Scale,
    g: Geometry,
    cx: f64,
    cy: f64,
    radius: f64,
    k: [3][4]f64,

    fn init(src: []const Camera, scale: Scale, g: Geometry, data: []const u8) !Rectilinear {
        if (data.len < 4) return error.InvalidOpcode;
        const n: usize = dng.word(data, .big);
        if ((n != 1 and n != 3) or data.len != 20 + 48 * n) return error.InvalidOpcode;
        var k: [3][4]f64 = undefined;
        for (&k, 0..) |*plane, i| {
            const p = data[4 + 48 * (i % n) ..];
            for (plane, 0..) |*v, j| v.* = try real(p[8 * j ..]);
            if (try real(p[32..]) != 0 or try real(p[40..]) != 0) return error.UnsupportedTangentialWarp;
        }
        const w: f64 = @floatFromInt(g.w);
        const h: f64 = @floatFromInt(g.h);
        const cx = w * try real(data[data.len - 16 ..]);
        const cy = h * try real(data[data.len - 8 ..]);
        if (!(cx >= 0 and cx <= w and cy >= 0 and cy <= h)) return error.InvalidOpcode;
        var result = Rectilinear{ .src = src, .scale = scale, .g = g, .cx = cx, .cy = cy, .radius = std.math.hypot(@max(cx, w - cx), @max(cy, h - cy)), .k = k };
        try result.fit();
        return result;
    }

    // Each side can reach its largest displacement between the middle
    // and a corner. Leave room for the four-tap sampling footprint.
    fn fits(self: *const Rectilinear, scale: f64) bool {
        const g = self.g;
        const left = self.cx - @as(f64, @floatFromInt(g.x));
        const top = self.cy - @as(f64, @floatFromInt(g.y));
        const right = @as(f64, @floatFromInt(g.cols - 1)) - left;
        const bottom = @as(f64, @floatFromInt(g.rows - 1)) - top;
        const dx = @max(left, right);
        const dy = @max(top, bottom);
        const unit = scale * scale / (self.radius * self.radius);
        const limits = [_]f64{ self.cx - 1, self.cy - 1, @as(f64, @floatFromInt(g.w)) - self.cx - 2, @as(f64, @floatFromInt(g.h)) - self.cy - 2 };
        for (self.k) |p| {
            if (scale == 1 and std.mem.eql(f64, &p, &.{ 1, 0, 0, 0 })) continue;
            for ([_]f64{ left, top, right, bottom }, [_]f64{ dy, dx, dy, dx }, limits) |d, span, limit| {
                if (d <= 0) continue;
                if (scale * d * radial.maximum(p, unit * d * d, unit * (d * d + span * span)) >= limit) return false;
            }
        }
        return true;
    }

    fn fit(self: *Rectilinear) !void {
        if (self.fits(1)) return;
        for (self.k) |p| if (!radial.increasing(p)) return error.InvalidWarp;
        // Shrink the field of view by the same amount for all planes.
        var lo: f64 = 0;
        var hi: f64 = 1;
        for (0..18) |_| {
            const mid = (lo + hi) / 2;
            if (self.fits(mid)) lo = mid else hi = mid;
        }
        if (lo == 0) return error.InvalidWarp;
        for (&self.k) |*p| p.* = radial.scaled(p.*, lo);
    }

    fn project(self: *const Rectilinear, out: [*][3]f32, y: usize, rows: usize) !void {
        const g = self.g;
        if (warp.warpCameraStrided(self.scale, self.src.ptr, g.w, g.h, g.w, out, g.x, g.y + y, g.cols, rows, self.cx, self.cy, self.radius, &self.k) != 0)
            return error.InvalidWarp;
    }
};

pub fn isLens(id: u32) bool {
    return switch (id) {
        1, 2, 3, 9, 14 => true,
        else => false,
    };
}

const Opcodes = struct {
    remaining: usize,
    bytes: []const u8,

    fn open(raw: Ifd, tag: u16, g: Geometry) Opcodes {
        return init(raw, tag) catch {
            g.missed(if (tag == 51022) 1 else 0);
            return .{ .remaining = 0, .bytes = &.{} };
        };
    }

    fn init(raw: Ifd, tag: u16) !Opcodes {
        const row = raw.find(tag) orelse return .{ .remaining = 0, .bytes = &.{} };
        const bytes = try raw.read(tag, 7, dng.word(row[4..], raw.order));

        if (bytes.len < 4 or dng.word(bytes, .big) > 256) return error.InvalidOpcode;
        return .{ .remaining = dng.word(bytes, .big), .bytes = bytes[4..] };
    }

    const Op = struct {
        id: u32,
        data: []const u8,
        optional: bool,

        fn gain(self: Op, scale: Scale, pixels: [*]Sample, w: usize, h: usize, comptime channels: usize) !void {
            const map = try Map.read(self.data, w, h, channels);
            map.apply(scale, pixels, w, h, channels);
        }
    };
    fn next(self: *Opcodes, g: Geometry, tag: u16) !?Op {
        while (self.read(g, tag) catch {
            // A damaged length means we cannot locate the following record.
            if (self.bytes.len < 12 or dng.word(self.bytes[8..], .big) & 1 == 0)
                g.missed(if (self.bytes.len >= 4) dng.word(self.bytes, .big) else 0);
            return null;
        }) |op| {
            if (op.id == 6) return error.UnsupportedGeometry; // TrimBounds changes the crop.
            if (op.id != 2 and (tag == 51022 or (op.id != 1 and op.id != 14))) return op;
            g.missed(op.id);
        }
        return null;
    }

    fn take(self: *Opcodes) !?[]const u8 {
        const b = self.bytes;
        if (self.remaining == 0) {
            if (b.len != 0) return error.InvalidOpcode;
            return null;
        }
        if (b.len < 16) return error.InvalidOpcode;
        const n = 16 + @as(usize, dng.word(b[12..], .big));
        if (n > b.len) return error.InvalidOpcode;
        self.bytes = b[n..];
        self.remaining -= 1;
        return b[0..n];
    }

    fn read(self: *Opcodes, g: Geometry, tag: u16) !?Op {
        while (try self.take()) |b| {
            const flags = dng.word(b[8..], .big);
            const id = dng.word(b, .big);
            const optional = flags & 1 != 0;
            const supported = flags & ~@as(u32, 3) == 0 and dng.word(b[4..], .big) <= 0x01070100;
            // Optional means a reader may skip an unknown instruction.
            // Known lens corrections and stored defect markers use either flag.
            if (optional and !isLens(id) and id != 6 and !(tag == 51008 and (id == 4 or id == 5))) continue;
            if (!supported) {
                if (!optional or isLens(id)) g.missed(id);
                continue;
            }
            return .{ .id = id, .data = b[16..], .optional = optional };
        }
        return null;
    }
};

// Keep the union of the camera's lists. Neither a constant repair nor a
// second list may borrow a hot site, even if it comes later in the file.
pub const Site = enum { original, listed, filled };

const Defects = struct {
    marker: ?u16 = null,
    sites: []Site = &.{},
    edges: std.ArrayList(Edge) = .empty,

    const Edge = struct {
        row: u16,
        left: u16,
        right: u16,
        delta: i16,

        fn before(_: void, a: Edge, b: Edge) bool {
            return a.row < b.row;
        }
    };

    fn deinit(self: *Defects) void {
        allocator.free(self.sites);
        self.edges.deinit(allocator);
    }

    // Sweep the union once, however many rectangles cover a pixel. Each
    // record takes 16 bytes in a tag of at most 2^32 bytes, so i32 suffices.
    fn markRectangles(self: Defects, g: Geometry) !void {
        var edges = self.edges.items;
        if (edges.len == 0) return;
        std.sort.heap(Edge, edges, {}, Edge.before);
        const changes = try allocator.alloc(i32, g.width + 1);
        defer allocator.free(changes);
        @memset(changes, 0);
        for (edges[0].row..edges[edges.len - 1].row) |row| {
            while (edges[0].row == row) : (edges = edges[1..]) {
                changes[edges[0].left] += edges[0].delta;
                changes[edges[0].right] -= edges[0].delta;
            }
            var depth: i32 = 0;
            for (self.sites[row * g.width ..][0..g.width], changes[0..g.width]) |*site, change| {
                depth += change;
                if (depth != 0) site.* = .listed;
            }
        }
    }

    fn add(self: *Defects, op: Opcodes.Op, g: Geometry, red: usize, check: bool) !void {
        if (op.id == 4) {
            if (op.data.len != 8 or dng.word(op.data[4..], .big) > 3) return error.InvalidOpcode;
            // A legal phase can still disagree with the CFA. Always take
            // colours from the active CFA (DNG 1.7.1 pp. 22, 58, 111-112).
            const marker = std.math.cast(u16, dng.word(op.data, .big)) orelse return error.InvalidOpcode;
            if (self.marker != null and self.marker.? != marker) return error.InvalidOpcode;
            self.marker = marker;
            return;
        }
        // Validate the entire record before allocating or touching the mask.
        if (!try markListed(op.data, g, red, null)) return;
        if (g.has_list) |present| present.* = true;
        if (check) return;
        if (self.sites.len == 0) {
            self.sites = try allocator.alloc(Site, g.width * g.height);
            @memset(self.sites, .original);
        }
        _ = try markListed(op.data, g, red, self);
    }

    fn apply(self: Defects, g: Geometry, red: usize, samples: []u16, black: u16) !void {
        try self.markRectangles(g);
        const start = g.top * g.width + g.left;
        const repair = Repair{
            .raw = samples[start..],
            .stride = g.width,
            .cols = g.w,
            .rows = g.h,
            .red = red,
            .marker = self.marker,
            .black = black,
            .sites = if (self.sites.len == 0) &.{} else self.sites[start..],
        };
        // Only the list rules out a noise sample, even where no neighbour
        // can fill it. A constant marker alone can be clipped sensor noise.
        if (g.repairs) |r| if (repair.sites.len != 0) {
            for (0..repair.rows) |y| for (0..repair.cols) |x| {
                if (repair.sites[y * repair.stride + x] != .listed) continue;
                if (r.marked.len == 0) r.* = try Repairs.init(repair.cols, repair.rows, repair.red);
                r.mark(x, y);
            };
        };
        if (!repair.hasOriginal()) return;
        if (self.sites.len != 0) fillListed(repair);
        try repair.fillMarkers(allocator);
    }

    const Repair = @import("q3_render.zig").Repair;

    fn fillListed(repair: Repair) void {
        const samples = repair.raw;
        const sites = repair.sites;
        // Interpolate between original samples of the same phase. A whole
        // missing row needs the other axis. Keep filled sites excluded.
        for ([_]bool{ false, true }) |vertical| {
            const outer = if (vertical) repair.cols else repair.rows;
            const inner = if (vertical) repair.rows else repair.cols;
            const stride = if (vertical) repair.stride else 1;
            for (0..outer) |line| {
                const base = line * (if (vertical) @as(usize, 1) else repair.stride);
                for (0..2) |parity| {
                    var start = parity;
                    while (start < inner) {
                        if (repair.original(base + start * stride) != null) {
                            start += 2;
                            continue;
                        }
                        var end = start + 2;
                        while (end < inner and repair.original(base + end * stride) == null) end += 2;
                        if (start < 2 and end >= inner) break;
                        const a = samples[base + (if (start >= 2) start - 2 else end) * stride];
                        const b = if (end < inner) samples[base + end * stride] else a;
                        const span = end - start + 2;
                        var pos = start;
                        while (pos < end) : (pos += 2) {
                            const j = base + pos * stride;
                            if (sites[j] != .listed) continue;
                            samples[j] = @intCast((a * (end - pos) + b * (pos - start + 2) + span / 2) / span);
                            sites[j] = .filled;
                        }
                        start = end + 2;
                    }
                }
            }
        }
        for (0..repair.rows) |y| for (0..repair.cols) |x| {
            const i = y * repair.stride + x;
            // A missing row and column can cross. Look locally, never
            // borrow an arbitrary distant sample or a previous repair.
            if (sites[i] == .listed) samples[i] = repair.replacement(x, y) orelse continue;
        };
    }
};

fn markListed(data: []const u8, g: Geometry, red: usize, defects: ?*Defects) !bool {
    const stored = red ^ ((g.top & 1) * 2 + (g.left & 1));
    if (data.len < 12) return error.InvalidOpcode;
    if (dng.word(data, .big) != stored) return error.UnsupportedDefectPattern;
    const points: usize = dng.word(data[4..], .big);
    const rectangles: usize = dng.word(data[8..], .big);
    if (data.len != 12 + 8 * points + 16 * rectangles) return error.InvalidOpcode;
    var rest = data[12..];
    for (0..points + rectangles) |i| {
        const y: usize = dng.word(rest, .big);
        const x: usize = dng.word(rest[4..], .big);
        const bottom: usize = if (i < points) y + 1 else dng.word(rest[8..], .big);
        const right: usize = if (i < points) x + 1 else dng.word(rest[12..], .big);
        rest = rest[if (i < points) @as(usize, 8) else 16..];
        if (y >= bottom or x >= right or bottom > g.height or right > g.width) return error.InvalidOpcode;
        const d = defects orelse continue;
        if (i < points) {
            d.sites[y * g.width + x] = .listed;
        } else {
            try d.edges.appendSlice(allocator, &.{
                .{ .row = @intCast(y), .left = @intCast(x), .right = @intCast(right), .delta = 1 },
                .{ .row = @intCast(bottom), .left = @intCast(x), .right = @intCast(right), .delta = -1 },
            });
        }
    }
    return points + rectangles != 0;
}

// Keep each valid correction, even if an earlier record was unusable.
fn skipCorrection(g: Geometry, err: anyerror) error{OutOfMemory}!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    g.estimated.* = true;
}

fn rgbCorrections(raw: Ifd, tag: u16, g: Geometry, pixels: [][3]u16) !void {
    const first = tag == 51008;
    var list = Opcodes.open(raw, tag, g);
    while (try list.next(g, tag)) |op| switch (op.id) {
        4, 5 => if (!op.optional) g.missed(op.id), // No CFA in a linear RGB image.
        8 => if (!first) {
            polynomial(op.data, pixels, g) catch |err| try skipCorrection(g, err);
        } else {
            g.estimated.* = true;
        },
        9 => op.gain(.{}, @ptrCast(pixels.ptr), if (first) g.width else g.w, if (first) g.height else g.h, 3) catch g.missed(op.id),
        else => g.missed(op.id),
    };
}

fn mosaicCorrection(op: Opcodes.Op, g: Geometry, samples: []u16, first: bool) !void {
    switch (op.id) {
        9 => try op.gain(.{}, wrap(samples.ptr), g.width, g.height, 1),
        3 => {
            if (!first or op.data.len != 56) return error.InvalidOpcode;
            var k: [5]f64 = undefined;
            for (&k, 0..) |*v, i| v.* = try real(op.data[8 * i ..]);
            const w: f64 = @floatFromInt(g.width);
            const h: f64 = @floatFromInt(g.height);
            const cx = w * try real(op.data[40..]);
            const cy = h * try real(op.data[48..]);
            if (!(cx >= 0 and cx <= w and cy >= 0 and cy <= h)) return error.InvalidOpcode;
            const dx = @max(cx, w - cx);
            const dy = @max(cy, h - cy);
            const corrected = try allocator.alloc(u16, samples.len);
            defer allocator.free(corrected);
            for (samples, 0..) |v, i| {
                const x = @as(f64, @floatFromInt(i % g.width)) - cx;
                const y = @as(f64, @floatFromInt(i / g.width)) - cy;
                const t = (x * x + y * y) / (dx * dx + dy * dy);
                const gain = 1 + t * (k[0] + t * (k[1] + t * (k[2] + t * (k[3] + t * k[4]))));
                if (!(gain > 0 and gain <= 32)) return error.InvalidOpcode;
                corrected[i] = warp.quantize(gain * @as(f64, @floatFromInt(v)));
            }
            @memcpy(samples, corrected);
        },
        else => return error.UnsupportedOpcode,
    }
}

fn mosaicCorrections(raw: Ifd, tag: u16, g: Geometry, red: usize, samples: []u16) !void {
    var area = g;
    if (tag == 51009) {
        area.top = 0;
        area.left = 0;
        area.width = g.w;
        area.height = g.h;
    }
    try correctMosaic(raw, tag, area, red, samples, false);
}

// Add and Develop parse exactly the same records. Add passes no sensor
// buffer and does no interpolation or image-sized allocation.
pub fn q3Defects(raw: Ifd, w: usize, h: usize, samples: ?[]u16, repairs: ?*Repairs) !struct { estimated: bool, has_list: bool } {
    var estimated = false;
    var has_list = false;
    const g = Geometry{ .width = w, .height = h, .top = 0, .left = 0, .w = w, .h = h, .x = 0, .y = 0, .cols = w, .rows = h, .estimated = &estimated, .repairs = repairs, .has_list = &has_list };
    try correctMosaic(raw, 51008, g, 0, samples, true);
    return .{ .estimated = estimated, .has_list = has_list };
}

fn correctMosaic(raw: Ifd, tag: u16, g: Geometry, red: usize, samples: ?[]u16, comptime q3: bool) !void {
    var list = Opcodes.open(raw, tag, g);
    var defects = Defects{};
    defer defects.deinit();
    var scan = list;
    while (try scan.next(g, tag)) |op| {
        if (op.id != 4 and op.id != 5) {
            if (q3 and !op.optional) return error.UnsupportedDng;
            continue;
        }
        defects.add(op, g, red, samples == null) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (!op.optional) g.missed(op.id);
        };
    }
    const pixels = samples orelse return;
    if (q3) return defects.apply(g, red, pixels, 512);

    // Use the combined mask at the first defect operation. Keep the other
    // corrections in file order.
    var repaired = false;
    while (try list.next(g, tag)) |op| {
        if (op.id == 4 or op.id == 5) {
            if (!repaired) try defects.apply(g, red, pixels, 0);
            repaired = true;
        } else {
            mosaicCorrection(op, g, pixels, tag == 51008) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                g.missed(op.id);
            };
        }
    }
}

// The lens panel reads metadata without decoding a second frame.
// Use the same opcode iterator, map validation and deferred warp as crop.
pub fn corrections(root: Ifd) !@import("lens_corrections.zig").Set {
    const raw = try rawDirectory(root);
    var estimated = false;
    const g = try Geometry.read(raw, &estimated);
    var applied = @import("lens_corrections.zig").Set{};
    for ([_]u16{ 51008, 51009, 51022 }) |tag| {
        const w = if (tag == 51008) g.width else g.w;
        const h = if (tag == 51008) g.height else g.h;
        const planes = if (tag == 51022) 3 else try value(raw, 277, 1);
        var list = Opcodes.open(raw, tag, g);
        while (try list.next(g, tag)) |op| switch (op.id) {
            1 => {
                _ = Rectilinear.init(&.{}, .{}, g, op.data) catch continue;
                applied.distortion = true;
                applied.chromatic = dng.word(op.data, .big) == 3;
                break;
            },
            3, 14 => {
                if (tag != 51022 and !(op.id == 3 and tag == 51008 and planes == 1)) continue;
                optics.radial(op.id, op.data, w, h, null) catch continue;
                if (op.id == 3) applied.vignetting = true else applied.distortion = true;
            },
            9 => if ((Map.read(op.data, w, h, planes) catch null) != null) {
                applied.vignetting = true;
            },
            else => {},
        };
    }
    return applied;
}

fn crop(raw: Ifd, g: Geometry, camera: []Camera, scale: Scale) ![]Camera {
    var list = Opcodes.open(raw, 51022, g);
    var projection: ?Rectilinear = null;
    while (try list.next(g, 51022)) |op| {
        if (projection != null) {
            if (isLens(op.id) or !op.optional) g.missed(op.id);
            continue;
        }
        switch (op.id) {
            1 => projection = Rectilinear.init(camera, scale, g, op.data) catch {
                g.missed(op.id);
                continue;
            },
            3, 14 => {
                optics.radial(op.id, op.data, g.w, g.h, .{ .pixels = camera, .scale = scale, .allocator = allocator }) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    g.missed(op.id);
                };
            },
            9 => op.gain(scale, @ptrCast(camera.ptr), g.w, g.h, 3) catch g.missed(op.id),
            else => g.estimated.* = true,
        }
    }
    const out = try allocator.alloc(Camera, g.cols * g.rows);
    errdefer allocator.free(out);
    if (projection) |*p| {
        if (warp.correct(allocator, out, g.cols, p, Rectilinear.project, scale, warp.storeMany)) return out else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            g.missed(1);
        }
    }
    for (0..g.rows) |y| @memcpy(out[y * g.cols ..][0..g.cols], camera[(y + g.y) * g.w + g.x ..][0..g.cols]);
    return out;
}

fn cameraFrame(raw: Ifd, geometry: Geometry, red: usize, neutral: [3]f64, found: ?*Grid) !struct { []Camera, ?noise.Model } {
    var g = geometry;
    var repaired = Repairs{};
    defer repaired.deinit();
    g.repairs = &repaired;
    const bits = try value(raw, 258, null);
    if (bits < 8 or bits > 16) return error.UnsupportedBitDepth;
    if (try value(raw, 339, 1) != 1) return error.UnsupportedSampleFormat;
    if ((red & 1 != 0 and g.w % 2 != 0) or (red & 2 != 0 and g.h % 2 != 0)) return error.UnsupportedOddPhase;
    const max = (@as(usize, 1) << @intCast(bits)) - 1;
    const table = linearisation(raw, max + 1) catch blk: {
        g.estimated.* = true;
        break :blk null;
    };
    const black = try Black(1).levelsFor(raw, g, if (table == null) max else 65535, max);
    defer black.deinit();
    const camera = try pages.buffer(allocator, Camera, g.w * g.h);
    errdefer pages.discard(allocator, camera);
    var measured: ?noise.Model = null;
    {
        const samples = try sensor.unpack(found, sensor.filled, .{ allocator, g.width * g.height, unpack, .{ raw, g, bits, 1 } });
        defer pages.discard(allocator, samples);
        try mosaicCorrections(raw, 51008, g, red, samples);
        const active = samples[0..camera.len];
        // A full-range mosaic already fills the active plane. Both opcode lists still apply.
        const identity = bits == 16 and table == null and g.width == g.w and g.height == g.h and
            raw.find(50714) == null and raw.find(50715) == null and raw.find(50716) == null and black.span[0] == 65535;
        if (!identity) for (0..g.h) |y| {
            const row = samples[(g.top + y) * g.width + g.left ..][0..g.w];
            for (row, 0..) |sample, x| {
                // A vignette correction in List 1 can raise a valid highlight
                // beyond the encoded range. The last table entry saturates.
                const v = linearCode(table, raw.order, sample);
                active[y * g.w + x] = black.linear(x, y, 0, v);
            }
        };
        try mosaicCorrections(raw, 51009, g, red, active);
        const bayer = @import("bayer.zig");
        bayer.reflect(u16, active, g.w, red);
        const repairs = if (repaired.marked.len != 0) &repaired else null;
        var mosaic = try Mosaic.prepare(allocator, active, g.w, g.h, 0, 65535, neutral, found, repairs);
        if (repairs != null) {
            // The repair marks line up with the full RGGB mosaic here,
            // before pulling greens, reflecting, warping or cropping.
            measured = noise.estimate(mosaic);
        } else if (bayer.pullsGreen(mosaic)) {
            // Both frames share a calibration. Match estimateCamera's sites
            // before interpolation, or preserve its inputs if we can't.
            if (red == 0 and (g.x | g.y) & 1 == 0 and raw.find(51022) == null)
                measured = noise.estimateCrop(mosaic, g.x, g.y, g.cols, g.rows);
            if (measured == null) {
                // noiseModel can reject a profile with a positive floor
                // in all three channels in favour of the camera estimate.
                const recorded = noise.fromDng(raw) catch null;
                if (recorded == null or @min(recorded.?.b[0], recorded.?.b[1], recorded.?.b[2]) > 0)
                    mosaic.original = null;
            }
        }
        try bayer.rggb(mosaic, camera);
    }
    @import("bayer.zig").reflect(Camera, camera, g.w, red);
    if (found) |grid| {
        const turned = try grid.area.turned(allocator, ([_]Rotation{ .none, .mirror, .flip, .half })[red]);
        defer turned.free(allocator);
        grid.setArea(allocator, try turned.part(allocator, .{ g.w, g.h }, .{ g.x, g.y }, .{ g.cols, g.rows }));
    }
    const scale: Scale = if (found) |grid| grid.scale else .{};
    // With no crop or third opcode list, the interpolated plane is the result.
    const pixels = if (g.w == g.cols and g.h == g.rows and raw.find(51022) == null) camera else blk: {
        const cropped = try crop(raw, g, camera, scale);
        pages.discard(allocator, camera);
        break :blk cropped;
    };
    if (repaired.marked.len == 0 and measured == null) measured = noise.estimateCamera(pixels, g.cols, scale);
    return .{ pixels, measured };
}

fn noiseModel(raw: Ifd, measured: ?noise.Model, g: Geometry) ?noise.Model {
    const recorded = (noise.fromDng(raw) catch {
        g.estimated.* = true;
        return measured;
    }) orelse return measured;
    // The read floor alone should not exceed the estimated total
    // variance at white on every channel. That would make real colour
    // look like noise even in the brightest part of the picture.
    if (measured) |estimate| {
        const peak = estimate.variance(@splat(1));
        for (recorded.b, peak) |floor, total| {
            if (floor <= total) return recorded;
        }
        g.estimated.* = true;
        return estimate;
    }
    return recorded;
}

// DNG 1.7.1 pp. 20–23, 47, 56, 97. Only the listed defaults are
// safe for row-major, unsigned, scene-referred samples. Interpret CFA,
// bit depth, compression, levels and corrections in their readers.
// DNGBackwardVersion guards future required extensions, not private tags.
fn pixelLayout(root: Ifd, raw: Ifd) !void {
    const rules = [_]struct { tag: u16, allowed: []const usize, reason: anyerror }{
        .{ .tag = 266, .allowed = &.{1}, .reason = error.UnsupportedFillOrder },
        .{ .tag = 284, .allowed = &.{1}, .reason = error.UnsupportedPlanarLayout },
        .{ .tag = 317, .allowed = &.{1}, .reason = error.UnsupportedPredictor },
        .{ .tag = 338, .allowed = &.{}, .reason = error.UnsupportedSampleFormat }, // ExtraSamples
        .{ .tag = 50879, .allowed = &.{0}, .reason = error.UnsupportedColourReference },
        .{ .tag = 50974, .allowed = &.{ 1, 1 }, .reason = error.UnsupportedInterleave },
        .{ .tag = 50975, .allowed = &.{1}, .reason = error.UnsupportedInterleave },
        .{ .tag = 52547, .allowed = &.{1}, .reason = error.UnsupportedColumns },
    };
    inline for (rules) |rule| {
        const ifd = if (rule.tag == 50879) root else raw;
        if (ifd.find(rule.tag) != null) {
            if (rule.allowed.len == 0) return rule.reason;
            const recorded = integers(ifd, rule.tag, rule.allowed.len) catch return rule.reason;
            if (!std.mem.eql(usize, &recorded, rule.allowed)) return rule.reason;
        }
    }
}

// The measured cameras share the general reader's sample ordering rules.
// Check only fields that change the pixels, in the directory where they apply.
pub fn cameraLayout(root: Ifd, raw: Ifd, comptime kind: enum { bayer, linear, canon }) !void {
    pixelLayout(root, raw) catch return error.UnsupportedDng;
    if (raw.find(339) != null and !try raw.matches(339, if (kind == .linear) &.{ 1, 1, 1 } else &.{1}))
        return error.UnsupportedDng;
    try raw.reject(&.{ 50715, 50716, 51009 }); // Black deltas and OpcodeList2
    if (kind != .linear) try raw.reject(&.{50712}); // Linearisation
    try root.reject(&.{ 50729, 50831, 51109, 52529, 52530, 52531 }); // Alternate white, ICC, baseline and third illuminant
    if (kind != .canon) try root.reject(&.{ 50723, 50724, 50964, 50965 }); // Camera calibration and forward matrices
}

pub fn checkedProblem(root: Ifd) anyerror {
    const raw = rawDirectory(root) catch return error.CheckedCamera;
    checkScale(raw) catch return error.UnsupportedScale;
    return error.CheckedCamera;
}

/// Parse the complete frame before handing ownership to the shared pipeline.
pub fn prepare(root: Ifd, found: ?*Grid) !develop.Prepared {
    return open(root, found, true);
}

/// What `prepare` would refuse, without decoding a pixel. Its frame has none.
pub fn inspect(root: Ifd) !develop.Prepared {
    const frame = try open(root, null, false);
    return if (try damagedStorage(root.data)) error.TruncatedBlock else frame;
}

fn open(root: Ifd, found: ?*Grid, comptime decoded: bool) !develop.Prepared {
    if (root.find(50706) == null) return error.MissingDngVersion;
    const raw = try rawDirectory(root);
    if (raw.offset != root.offset and try checkedCamera(raw)) return error.CheckedCamera;
    if (raw.find(256) == null) return error.MissingWidth;
    if (raw.find(257) == null) return error.MissingHeight;
    if (raw.find(258) == null) return error.MissingBitsPerSample;
    if (raw.find(262) == null) return error.MissingPhotometricInterpretation;
    if (raw.find(324) != null) {
        if (raw.find(322) == null) return error.MissingTileWidth;
        if (raw.find(323) == null) return error.MissingTileLength;
        if (raw.find(325) == null) return error.MissingTileByteCounts;
    } else {
        if (raw.find(273) == null) return error.MissingImageOffsets;
        if (raw.find(279) == null) return error.MissingStripByteCounts;
    }
    const linear = try value(raw, 262, null) == 34892 and try value(raw, 277, 1) == 3;
    const red = if (linear) 0 else try bayerPhase(raw);
    try pixelLayout(root, raw);

    var estimated = false;
    var warning = false;
    var g = try Geometry.read(raw, &estimated);
    g.lens_warning = &warning;
    const rotation = Rotation.fromImage(root, raw) catch blk: {
        estimated = true;
        break :blk Rotation.none;
    };
    if (raw.offset != root.offset and raw.find(274) != null and
        (value(raw, 274, null) catch 0) != rotation.tag()) estimated = true;
    const width, const height = rotation.size(g.cols, g.rows);
    const p, const neutral, const recorded = try calibration(root, linear, &estimated);
    // We use the camera profile in IFD 0. Its offset is relative to
    // the file baseline, including when the latter defaults to zero.
    var baseline: f64 = 0;
    for ([_]u16{ 50730, 51109 }) |tag| {
        const offset = exposure(root, tag) catch {
            estimated = true;
            continue;
        };
        if (@abs(baseline + offset) <= 16) baseline += offset else estimated = true;
    }
    if (found) |grid| grid.guessed_white = !recorded;
    const pixels: []Camera, const measured = if (!decoded) .{ &.{}, null } else if (linear) blk: {
        const rgb = try rgbFrame(raw, g);
        break :blk .{ rgb, noise.estimateCamera(rgb, g.cols, .{}) };
    } else try cameraFrame(raw, g, red, neutral, found);
    const model = noiseModel(raw, measured, g);
    return .{
        .model = .{ .dng = if (linear) .linear else .bayer },
        .estimated_start = estimated,
        .primary_only = hasLinkedExposure(root, raw),
        .lens_warning = warning,
        .camera_profile = p,
        .neutral = neutral,
        .baseline = baseline,
        .rotation = rotation,
        .width = width,
        .height = height,
        .colour = .{ .storage = pixels },
        .iso = dng.sensitivity(root) catch 0,
        .noise = model,
        .noise_sampled = true,
    };
}

test "Bayer phase preserves each measured colour through reflection" {
    const expect = std.testing.expectEqual;
    const rgb = [3]u16{ 12345, 24567, 30001 };
    for ([_][4]u8{ .{ 0, 1, 1, 2 }, .{ 1, 0, 2, 1 }, .{ 1, 2, 0, 1 }, .{ 2, 1, 1, 0 } }) |pattern| {
        const red = try phase(&pattern);
        var samples: [8 * 6]u16 = undefined;
        for (&samples, 0..) |*v, i| v.* = rgb[pattern[(i / 8 % 2) * 2 + i % 2]];
        var pixels: [48][3]u16 = undefined;
        @import("bayer.zig").reflect(u16, &samples, 8, red);
        try @import("bayer.zig").rggb(.of(&samples, 8, 6, 0, 65535, .{ 0.5, 1, 0.7 }), wrap(&pixels));
        @import("bayer.zig").reflect([3]u16, &pixels, 8, red);
        for (pixels, 0..) |pixel, i| {
            const c = pattern[(i / 8 % 2) * 2 + i % 2];
            try expect(rgb[c], pixel[c]);
        }
    }
    try std.testing.expectError(error.ExpectedBayer2x2, phase(&.{ 0, 1, 2, 1 }));
    try std.testing.expectError(error.ExpectedBayer2x2, phase(&@as([36]u8, @splat(1))));
}

fn bayerFixture() [768]u8 {
    // A 6x6 active rectangle begins one row and column inside a dark
    // border. All four site types should land on the same half-white.
    var bytes: [768]u8 = @splat(0);
    @memcpy(bytes[0..8], "II*\x00\x08\x00\x00\x00");
    const fields = [_][4]u32{
        .{ 256, 4, 1, 8 },            .{ 257, 4, 1, 8 },            .{ 258, 3, 1, 16 },           .{ 262, 3, 1, 32803 },
        .{ 273, 4, 1, 640 },          .{ 274, 3, 1, 6 },            .{ 279, 4, 1, 128 },          .{ 33421, 3, 2, 0x00020002 },
        .{ 33422, 1, 4, 0x02010100 }, .{ 50706, 1, 4, 0x00000401 }, .{ 50713, 3, 2, 0x00020002 }, .{ 50714, 3, 4, 320 },
        .{ 50717, 3, 1, 4000 },       .{ 50719, 3, 2, 0x00010001 }, .{ 50720, 3, 2, 0x00030004 }, .{ 50721, 10, 9, 352 },
        .{ 50722, 10, 9, 352 },       .{ 50728, 5, 3, 432 },        .{ 50730, 10, 1, 456 },       .{ 50778, 3, 1, 17 },
        .{ 50779, 3, 1, 21 },         .{ 50829, 3, 4, 328 },        .{ 51109, 10, 1, 464 },
    };
    bytes[8] = fields.len;
    for (fields, 0..) |f, i| dng.field(&bytes, 10 + 12 * i, .little, @intCast(f[0]), @intCast(f[1]), f[2], f[3]);
    const black = [_]u16{ 0, 64, 128, 256 };
    for (black, 0..) |v, i| std.mem.writeInt(u16, bytes[320 + 2 * i ..][0..2], v, .little);
    @memcpy(bytes[328..336], "\x01\x00\x01\x00\x07\x00\x07\x00");
    for (0..9) |i| {
        bytes[352 + 8 * i] = @intFromBool(i % 4 == 0);
        bytes[356 + 8 * i] = 1;
    }
    for (0..3) |i| {
        bytes[432 + 8 * i] = 1;
        bytes[436 + 8 * i] = 1;
    }
    bytes[456] = 1;
    bytes[460] = 2;
    std.mem.writeInt(i32, bytes[464..468], -3, .little);
    bytes[468] = 2;
    for (0..6) |y| for (0..6) |x| {
        const code = 1872 + black[2 * (y % 2) + (x % 2)];
        std.mem.writeInt(u16, bytes[640 + 2 * ((y + 1) * 8 + x + 1) ..][0..2], code, .little);
    };
    return bytes;
}

test "Bayer DNG normalises per-site pedestals at the active origin before an odd crop" {
    var bytes = bayerFixture();
    var slot: ?*develop.Prepared = null;
    var w: usize = 0;
    var h: usize = 0;
    try std.testing.expectEqual(0, develop.sg_raw_prepare(&bytes, bytes.len, null, &slot, &w, &h));
    const frame = slot.?;
    defer develop.sg_raw_release(frame);
    try std.testing.expectEqual([2]usize{ 3, 4 }, [2]usize{ frame.width, frame.height });
    for (bare(frame.colour.storage)) |pixel| try std.testing.expectEqual([3]u16{ 32768, 32768, 32768 }, pixel);
    // +0.5 EV file and -1.5 EV profile should match a one-stop edit.
    var actual: [12][4]u16 = undefined;
    var expected: [12][4]u16 = undefined;
    try std.testing.expectEqual(0, develop.sg_raw_profile(frame, 1, &actual, 3, 4, &.{}));
    frame.baseline = 0;
    try std.testing.expectEqual(0, develop.sg_raw_profile(frame, 1, &expected, 3, 4, &.{ .exposure_ev = -1 }));
    try std.testing.expectEqualSlices([4]u16, &expected, &actual);
    bytes[468] = 0;
    const partial = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(partial.colour.storage);
    try std.testing.expect(partial.estimated_start and partial.baseline == 0.5);
    bytes[468] = 2;
    std.mem.writeInt(u16, bytes[54..56], 34892, .little);
    try std.testing.expectError(error.MonochromeCamera, prepare(try Ifd.root(&bytes), null));
    std.mem.writeInt(u16, bytes[54..56], 32803, .little);
    bytes[10 + 7 * 12 + 8] = 6;
    try std.testing.expectError(error.ExpectedBayer2x2, prepare(try Ifd.root(&bytes), null));
}

test "a DNG rebuilds highlights only with the white balance it records" {
    const w = 64;
    var bytes: [640 + 2 * w * w]u8 = undefined;
    @memcpy(bytes[0..640], bayerFixture()[0..640]);
    for ([_][2]u32{ .{ 0, w }, .{ 1, w }, .{ 6, 2 * w * w }, .{ 13, 0 }, .{ 14, w << 16 | w } }) |f| std.mem.writeInt(u32, bytes[10 + 12 * f[0] + 8 ..][0..4], f[1], .little);
    @memcpy(bytes[328..336], "\x00\x00\x00\x00\x40\x00\x40\x00");
    // Full green beside bright red and blue, in light where green is strongest.
    for ([_]usize{ 0, 2 }) |i| {
        bytes[356 + 32 * i] = 2;
        bytes[436 + 8 * i] = 2;
    }
    for (0..w * w) |i| std.mem.writeInt(u16, bytes[640 + 2 * i ..][0..2], if ((i % w + i / w) % 2 == 1) 4095 else 3700, .little);
    for ([_]u16{ 50728, 65000 }) |tag| {
        std.mem.writeInt(u16, bytes[10 + 17 * 12 ..][0..2], tag, .little);
        var grid = Grid{};
        defer grid.deinit(allocator);
        const frame = try prepare(try Ifd.root(&bytes), &grid);
        defer allocator.free(frame.colour.storage);
        try std.testing.expectApproxEqAbs(0.5, frame.neutral[0], 0.05);
        try std.testing.expectEqual(@as(u32, if (tag == 50728) 4 else 1), grid.scale.headroom());
    }
}

test "a DNG knows where it holds rebuilt light, whatever its pattern and crop" {
    const w = 64;
    var bytes: [640 + 2 * w * w]u8 = undefined;
    @memcpy(bytes[0..640], bayerFixture()[0..640]);
    for ([_][2]u32{ .{ 0, w }, .{ 1, w }, .{ 6, 2 * w * w }, .{ 13, 8 << 16 | 4 }, .{ 14, 40 << 16 | 48 } }) |f| std.mem.writeInt(u32, bytes[10 + 12 * f[0] + 8 ..][0..4], f[1], .little);
    @memcpy(bytes[328..336], "\x00\x00\x00\x00\x40\x00\x40\x00");
    for ([_]usize{ 0, 2 }) |i| {
        bytes[356 + 32 * i] = 2;
        bytes[436 + 8 * i] = 2;
    }
    for ([_][4]u8{ .{ 0, 1, 1, 2 }, .{ 1, 0, 2, 1 }, .{ 1, 2, 0, 1 }, .{ 2, 1, 1, 0 } }) |pattern| {
        @memcpy(bytes[10 + 8 * 12 + 8 ..][0..4], &pattern);
        for (0..w * w) |i| {
            const x = i % w;
            const y = i / w;
            const lamp = x >= 12 and x < 20 and y >= 14 and y < 22;
            std.mem.writeInt(u16, bytes[640 + 2 * i ..][0..2], if (!lamp) 1000 else if (pattern[y % 2 * 2 + x % 2] == 1) 4095 else 3700, .little);
        }
        var grid = Grid{};
        defer grid.deinit(allocator);
        const frame = try prepare(try Ifd.root(&bytes), &grid);
        defer allocator.free(frame.colour.storage);
        try std.testing.expectEqual(48 * 40, frame.colour.storage.len);
        for (0..40) |y| for (0..48) |x| {
            const dx = @as(f64, @floatFromInt(x)) - 11.5;
            const dy = @as(f64, @floatFromInt(y)) - 9.5;
            const full = grid.area.at(y * 48 + x, 48, 40);
            if (@max(@abs(dx), @abs(dy)) < 4) try std.testing.expect(full > 0.98);
            if (@max(@abs(dx), @abs(dy)) > 12) try std.testing.expectEqual(0, full);
        };
    }
}

test "DNG constant defects use the active CFA even when the optional opcode disagrees" {
    // RGGB at (1,1) means BGGR at the stored origin. A corner cluster
    // leaves the first red only a diagonal red. White is a valid sample.
    var bytes = bayerFixture();
    var expected: [64]u16 = @splat(65535);
    for (1..7) |y| for (1..7) |x| {
        expected[y * 8 + x] = @intCast(1000 * (1 + (x - 1) % 2 + (y - 1) % 2));
    };
    expected[3 * 8 + 3] = 4000;
    expected[1 * 8 + 1] = 4000;
    expected[1 * 8 + 3] = 2500;
    expected[3 * 8 + 1] = 2500;
    expected[6 * 8 + 6] = 0;
    for (expected, 0..) |v, i| std.mem.writeInt(u16, bytes[640 + 2 * i ..][0..2], v, .little);
    const reference = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(reference.colour.storage);

    const sites = [_]usize{ 9, 11, 25, 10, 18 };
    for (sites) |i| std.mem.writeInt(u16, bytes[640 + 2 * i ..][0..2], 17, .little);
    var estimated = false;
    const g = try Geometry.read(try Ifd.root(&bytes), &estimated);
    var raw: [64]u16 = undefined;
    const plain = try Ifd.root(&bytes);
    try unpack(plain, g, 16, 1, &raw);
    const untouched = raw;
    try mosaicCorrections(plain, 51008, g, 0, &raw);
    try std.testing.expectEqualSlices(u16, &untouched, &raw);

    appendField(&bytes, 51008, 7, 28, 480);
    for ([_]u32{ 1, 4, 0x01030000, 1, 8, 17, 3 }, 0..) |v, i|
        std.mem.writeInt(u32, bytes[480 + 4 * i ..][0..4], v, .big);
    for ([_]u8{ 3, 1 }) |stored| {
        bytes[507] = stored;
        const file = try Ifd.root(&bytes);
        raw = untouched;
        try mosaicCorrections(file, 51008, g, 0, &raw);
        try std.testing.expectEqualSlices(u16, &expected, &raw);
        const frame = try prepare(file, null);
        defer allocator.free(frame.colour.storage);
        try std.testing.expect(!frame.estimated_start);
        try std.testing.expectEqualSlices(Camera, reference.colour.storage, frame.colour.storage);
    }

    // With the wrong hint, the same instruction can name zero instead.
    // The blue corner is then the only defect, even for a required record.
    bytes[503] = 0;
    for ([_]u8{ 0, 1 }) |flags| {
        bytes[495] = flags;
        raw = untouched;
        try mosaicCorrections(try Ifd.root(&bytes), 51008, g, 0, &raw);
        var blue = untouched;
        blue[6 * 8 + 6] = 3000;
        try std.testing.expectEqualSlices(u16, &blue, &raw);
    }
}

fn badPixels(data: []const u8, g: Geometry, red: usize, samples: []u16) !void {
    var defects = Defects{};
    defer defects.deinit();
    try defects.add(.{ .id = 5, .data = data, .optional = false }, g, red, false);
    try defects.apply(g, red, samples, 0);
}

test "bad points and rectangles exclude masked borders and each other without discarding real zeros" {
    var estimated = false;
    const g = Geometry{ .estimated = &estimated, .width = 12, .height = 10, .left = 1, .top = 1, .w = 10, .h = 8, .x = 0, .y = 0, .cols = 10, .rows = 8 };
    var raw: [120]u16 = @splat(65535);
    for (1..9) |y| for (1..11) |x| {
        raw[y * 12 + x] = @intCast(100 * (y % 2) + 50 * ((x + 1) % 2) + x - 1);
    };
    // A real zero at (2,1), then two adjacent bad sites of one phase. Also
    // include a whole bad row, requiring interpolation along columns.
    const original = raw;
    var list: [52]u8 = undefined;
    for ([_]u32{ 2, 1, 2, 2, 3, 2, 4, 3, 7, 5, 1, 6, 11 }, 0..) |v, i| std.mem.writeInt(u32, list[i * 4 ..][0..4], v, .big);
    raw[2 * 12 + 3] = 65000;
    @memset(raw[2 * 12 + 4 .. 2 * 12 + 7], 65000);
    @memset(raw[5 * 12 + 1 .. 5 * 12 + 11], 65000);
    try badPixels(&list, g, 1, &raw);
    try std.testing.expectEqualSlices(u16, &original, &raw);
    try std.testing.expectError(error.UnsupportedDefectPattern, badPixels(&list, g, 0, &raw));
    list[51] = 13;
    try std.testing.expectError(error.InvalidOpcode, badPixels(&list, g, 1, &raw));
}

test "a strip may pad storage after the JPEG end marker but cannot pad the scan" {
    // Two zero differences, four bits apiece. APP0 also contains the marker bytes.
    const header = "\xff\xd8\xff\xc3\x00\x0e\x0e\x00\x01\x00\x01\x02\x00\x11\x00\x01\x11\x00" ++
        "\xff\xc4\x00\x22\x00\x00\x00\x00\x0f" ++ @as([12]u8, @splat(0)) ++
        "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e" ++
        "\xff\xe0\x00\x04\xff\xd9\xff\xda\x00\x0a\x02\x00\x00\x01\x00\x01\x00\x00";
    const end = "\xff\xd9\xff\xff\x00\x12";
    var pixels: [2]u16 = undefined;
    try strip(header ++ "\x00" ++ end, 2, 16, 7, .little, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 8192, 8192 }, &pixels);
    try std.testing.expectError(error.Truncated, strip(header ++ end, 2, 16, 7, .little, &pixels));
    try std.testing.expectError(error.InvalidPadding, strip(header ++ "\x00\x00" ++ end, 2, 16, 7, .little, &pixels));
    try std.testing.expectError(error.UnsupportedJpeg, strip(header ++ "\x00", 2, 16, 7, .little, &pixels));
}

test "predictor 6 follows JPEG rows and floors negative odd gradients" {
    // A 3 by 2 scan in a 2 by 3 strip. The DC codes 0 and 11 both
    // represent zero. Code 10 is followed by the sign of a unit step.
    const jpeg = "\xff\xd8\xff\xc4\x00\x16\x00\x01\x02" ++ @as([14]u8, @splat(0)) ++
        "\x00\x01\x00\xff\xc3\x00\x0b\x0e\x00\x02\x00\x03\x01\x00\x11\x00" ++
        "\xff\xda\x00\x08\x01\x00\x00\x06\x00\x00\x5e\x74\xff\xd9";
    var pixels: [6]u16 = undefined;
    try strip(jpeg, 2, 14, 7, .little, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 8192, 8193, 8193, 8191, 8192, 8193 }, &pixels);
    try std.testing.expectError(error.InvalidDimensions, strip(jpeg, 2, 14, 7, .little, pixels[0..4]));
}

fn linearFixture() [640]u8 {
    var bytes: [640]u8 = @splat(0);
    @memcpy(bytes[0..8], "II*\x00\x08\x00\x00\x00");
    // Two 2 by 2 tiles, with the last column entirely outside the image.
    const fields = [_][4]u32{
        .{ 256, 4, 1, 3 },     .{ 257, 4, 1, 2 },      .{ 258, 3, 3, 300 }, .{ 262, 3, 1, 34892 },      .{ 274, 3, 1, 1 },       .{ 277, 3, 1, 3 },
        .{ 322, 4, 1, 2 },     .{ 323, 4, 1, 2 },      .{ 324, 4, 2, 308 }, .{ 325, 3, 2, 0x000c000c }, .{ 50706, 1, 4, 0x401 }, .{ 50721, 10, 9, 320 },
        .{ 50728, 5, 3, 400 }, .{ 51009, 7, 72, 440 },
    };
    bytes[8] = fields.len;
    for (fields, 0..) |f, i| dng.field(&bytes, 10 + i * 12, .little, @intCast(f[0]), @intCast(f[1]), f[2], f[3]);
    @memcpy(bytes[300..306], "\x08\x00\x08\x00\x08\x00");
    @memcpy(bytes[308..316], "\x68\x02\x00\x00\x74\x02\x00\x00");
    for (0..9) |i| {
        bytes[320 + i * 8] = @intFromBool(i % 4 == 0);
        bytes[324 + i * 8] = 1;
    }
    for (0..3) |i| {
        bytes[400 + i * 8] = 1;
        bytes[404 + i * 8] = 1;
    }
    // List 2 maps only green through y = x/2.
    for ([_]u32{ 1, 8, 0x01030000, 0, 52, 0, 0, 2, 3, 1, 1, 1, 1, 1 }, 0..) |word, i| std.mem.writeInt(u32, bytes[440 + 4 * i ..][0..4], word, .big);
    std.mem.writeInt(u64, bytes[504..512], @bitCast(@as(f64, 0.5)), .big);
    @memset(bytes[616..], 100);
    @memset(bytes[631..634], 255);
    @memset(bytes[637..640], 255);
    return bytes;
}

fn appendField(bytes: []u8, tag: u16, kind: u16, count: u32, offset: u32) void {
    dng.field(bytes, 10 + 12 * @as(usize, bytes[8]), .little, tag, kind, count, offset);
    bytes[8] += 1;
}

test "general Bayer and linear DNGs keep their picture across ratings and software changes" {
    const digest = @import("dng_digest.zig").sg_dng_digest;
    inline for (.{ bayerFixture(), linearFixture() }) |original| {
        var before: [32]u8 = undefined;
        var after: [32]u8 = undefined;
        try std.testing.expect(digest(&original, original.len, true, &before));
        var changed = original;
        appendField(&changed, 18246, 3, 1, 5);
        appendField(&changed, 305, 2, 4, 0x707061);
        try std.testing.expect(digest(&changed, changed.len, true, &after));
        try std.testing.expectEqual(before, after);
        changed[changed.len - 1] ^= 1;
        try std.testing.expect(digest(&changed, changed.len, true, &after));
        try std.testing.expect(!std.mem.eql(u8, &before, &after));
    }
}

test "cut RAW DNG tiles never produce a linear frame" {
    const file = linearFixture();
    for ([_]usize{ 30, 90 }) |percent| {
        const cut = file[0 .. file.len * percent / 100];
        if (prepare(try Ifd.root(cut), null)) |frame| {
            allocator.free(frame.colour.storage);
            return error.AcceptedCut;
        } else |_| {}
    }
}

test "DNG default levels match the full code range without a warning" {
    var bytes = linearFixture();
    const implicit = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(implicit.colour.storage);
    try std.testing.expect(!implicit.estimated_start);
    appendField(&bytes, 50717, 4, 3, 520);
    for (0..3) |c| bytes[520 + 4 * c] = 255;
    const explicit = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(explicit.colour.storage);
    try std.testing.expectEqualSlices(Camera, implicit.colour.storage, explicit.colour.storage);
}

test "DNG non-square pixels cannot be shown as square" {
    var bytes = linearFixture();
    appendField(&bytes, 50718, 5, 2, 520);
    for ([_]u8{ 1, 1, 2, 1 }, 0..) |v, i| bytes[520 + 4 * i] = v;
    try std.testing.expectError(error.UnsupportedScale, prepare(try Ifd.root(&bytes), null));
}

test "a required TrimBounds cannot leave the original edges in place" {
    var bytes = linearFixture();
    appendField(&bytes, 51022, 7, 36, 520);
    for ([_]u32{ 1, 6, 0x01030000, 0, 16, 0, 0, 2, 2 }, 0..) |v, i|
        std.mem.writeInt(u32, bytes[520 + 4 * i ..][0..4], v, .big);
    try std.testing.expectError(error.UnsupportedGeometry, prepare(try Ifd.root(&bytes), null));
}

test "interleaved DNG columns cannot be read in storage order" {
    inline for (.{ linearFixture, bayerFixture }) |fixture| {
        var bytes = fixture();
        appendField(&bytes, 52547, 4, 1, 2);
        try std.testing.expectError(error.UnsupportedColumns, prepare(try Ifd.root(&bytes), null));
    }
    const support = @import("raw_support.zig");
    const message = support.sg_raw_problem(support.dngStatus(error.UnsupportedColumns)) orelse return error.MissingMessage;
    try std.testing.expect(std.mem.findPos(u8, std.mem.span(message), 0, "columns") != null);
}

test "output-referred DNG values cannot be treated as scene light" {
    for ([_]u32{ 1, 2 }) |reference| {
        var bytes = linearFixture();
        appendField(&bytes, 50879, 3, 1, reference);
        try std.testing.expectError(error.UnsupportedColourReference, prepare(try Ifd.root(&bytes), null));
    }
}

test "DNG extra samples cannot stand in for camera channels" {
    var bytes = linearFixture();
    appendField(&bytes, 338, 3, 1, 1);
    try std.testing.expectError(error.UnsupportedSampleFormat, prepare(try Ifd.root(&bytes), null));
}

test "explicit DNG pixel layout defaults preserve linear samples" {
    var bytes = linearFixture();
    appendField(&bytes, 52547, 3, 1, 1);
    appendField(&bytes, 50975, 4, 1, 1);
    appendField(&bytes, 50974, 3, 2, 0x00010001);
    appendField(&bytes, 50879, 3, 1, 0);
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    for (bare(frame.colour.storage)) |pixel| try std.testing.expectEqual([3]u16{ 25700, 12850, 25700 }, pixel);
}

test "linear tiles honour edge padding and per-plane corrections and reject damaged input" {
    var bytes = linearFixture();
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    for (bare(frame.colour.storage)) |pixel| try std.testing.expectEqual([3]u16{ 25700, 12850, 25700 }, pixel);
    try std.testing.expectError(error.TruncatedBlock, prepare(try Ifd.root(bytes[0..639]), null));
    std.mem.writeInt(u32, bytes[18..22], 0xffffffff, .little);
    try std.testing.expectError(error.InvalidDimensions, prepare(try Ifd.root(&bytes), null));
    std.mem.writeInt(u32, bytes[18..22], 3, .little);
    bytes[404] = 0;
    const daylight = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(daylight.colour.storage);
    try std.testing.expect(daylight.estimated_start);
    try std.testing.expectEqualSlices(Camera, frame.colour.storage, daylight.colour.storage);
}

test "repeated RGB triplets and signed deltas scale by the highest actual black per plane" {
    var bytes = linearFixture();
    appendField(&bytes, 50713, 3, 2, 0x00020002);
    appendField(&bytes, 50714, 3, 12, 512);
    appendField(&bytes, 50715, 10, 3, 536);
    appendField(&bytes, 50716, 10, 2, 560);
    // Maxima in row 1, column 1. The largest deltas are in row 0, column 2.
    for ([_]u8{ 6, 10, 14, 24 }, 0..) |level, i| {
        for (0..3) |c| bytes[512 + 6 * i + 2 * c] = level + @as(u8, @intCast(c));
    }
    for ([_]i32{ 2, -2, 4, 3, -1 }, 0..) |v, i| {
        std.mem.writeInt(i32, bytes[536 + 8 * i ..][0..4], v, .little);
        bytes[540 + 8 * i] = 1;
    }
    for ([_]u8{ 11, 11, 13, 15, 21, 17 }, 0..) |b, i| {
        const offset = [_]usize{ 616, 619, 628, 622, 625, 634 };
        @memset(bytes[offset[i]..][0..3], 100 + b);
    }
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    for (bare(frame.colour.storage)) |pixel| try std.testing.expectEqual([3]u16{
        warp.quantize(100.0 * 65535 / 234.0),
        warp.quantize(0.5 * @as(f64, @floatFromInt(warp.quantize(99.0 * 65535 / 233.0)))),
        warp.quantize(98.0 * 65535 / 232.0),
    }, pixel);
    bytes[540] = 0;
    const partial = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(partial.colour.storage);
    try std.testing.expect(partial.estimated_start);
    try std.testing.expectEqual(warp.quantize(102.0 * 65535 / 232.0), partial.colour.storage[0][0].stored);
}

test "Bayer saturates past a short linearisation table" {
    var bytes = bayerFixture();
    appendField(&bytes, 50712, 3, 2, 4000 << 16);
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    for (bare(frame.colour.storage)) |pixel| try std.testing.expectEqual(@as([3]u16, @splat(65535)), pixel);
}

test "a short linearisation table saturates before subtraction and an empty table is invalid" {
    var bytes = linearFixture();
    appendField(&bytes, 50712, 3, 3, 520);
    @memcpy(bytes[520..526], "\x00\x00\x10\x00\x40\x00");
    appendField(&bytes, 50714, 3, 3, 532);
    bytes[532] = 16;
    bytes[616] = 1;
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    for (bare(frame.colour.storage), 0..) |pixel, i| try std.testing.expectEqual([3]u16{
        if (i == 0) 0 else warp.quantize(48.0 * 65535 / 239.0), 8224, 16448,
    }, pixel);
    bytes[10 + 14 * 12 + 4] = 0;
    const identity = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(identity.colour.storage);
    try std.testing.expect(identity.estimated_start);
    try std.testing.expectEqual([3]u16{ 0, 12850, 25700 }, bare(identity.colour.storage[0]));
}

test "xy, analogue balance and non-diagonal calibration agree on D50 and a green patch" {
    const pcs = [3]f64{ 0.3457 / 0.3585, 1, 0.2958 / 0.3585 };
    var bytes = linearFixture();
    dng.field(&bytes, 10 + 12 * 12, .little, 50729, 5, 2, 400);
    bytes[404] = 3;
    bytes[412] = 3;
    appendField(&bytes, 50723, 10, 9, 512);
    @memcpy(bytes[512..584], bytes[320..392]);
    bytes[520] = 1;
    bytes[524] = 2;
    appendField(&bytes, 50727, 5, 3, 584);
    @memcpy(bytes[584..608], "\x02\x00\x00\x00\x01\x00\x00\x00" ++ "\x01\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00");
    for ([_]bool{ false, true }) |forward| {
        if (forward) appendField(&bytes, 50964, 10, 9, 320);
        const frame = try prepare(try Ifd.root(&bytes), null);
        defer allocator.free(frame.colour.storage);
        for ([_]f64{ 1, 1.0 / 3.0, 1.0 / 3.0 }, frame.neutral) |reference, v| try std.testing.expectApproxEqAbs(reference, v, 1e-12);
        const t = try develop.profileTransform(frame.camera_profile.?, frame.neutral, .{});
        const grey = wb.multiply(t.forward, @splat(1));
        for (grey, pcs) |v, w| try std.testing.expectApproxEqAbs(w, v, 1e-10);
        if (forward) {
            // Reference green produces (1,1,0) in the camera, white produces (3,1,1).
            const green = wb.multiply(t.forward, .{ 1.0 / 3.0, 1, 0 });
            for (green, [_]f64{ 0, 1, 0 }) |v, w| try std.testing.expectApproxEqAbs(w, v, 1e-10);
        }
    }
    appendField(&bytes, 50931, 2, 2, 'a');
    appendField(&bytes, 50932, 2, 2, 'b');
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    for ([_]f64{ 1, 0.5, 0.5 }, frame.neutral) |reference, v| try std.testing.expectApproxEqAbs(reference, v, 1e-12);
    appendField(&bytes, 50728, 5, 3, 584);
    const conflict = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(conflict.colour.storage);
    try std.testing.expect(conflict.estimated_start);
}

test "reversing the light and matrix pairs preserves both neutral routes" {
    var p = Profile{
        .model = "DNG",
        .illuminant1 = 17,
        .illuminant2 = 21,
        .matrix1 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 0.6 },
        .matrix2 = .{ 0.6, 0, 0, 0, 1, 0, 0, 0, 1 },
    };
    for ([_]bool{ false, true }) |forward| {
        if (forward) {
            p.forward1 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
            p.forward2 = .{ 1, 0, 0, 0, 1, 0, 0.2, 0, 0.8 };
        }
        const neutral = [3]f64{ 0.78, 1, 0.66 };
        const a = try develop.profileTransform(p, neutral, .{});
        try std.testing.expect(a.share > 0 and a.share < 1);
        std.mem.swap(?u16, &p.illuminant1, &p.illuminant2);
        std.mem.swap(?[9]f64, &p.matrix1, &p.matrix2);
        std.mem.swap(?[9]f64, &p.forward1, &p.forward2);
        const b = try develop.profileTransform(p, neutral, .{});
        try std.testing.expectApproxEqAbs(1.0, a.share + b.share, 1e-8);
        for (a.forward, b.forward) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-8);
        const grey = wb.multiply(b.forward, @splat(1));
        for (grey, [_]f64{ 0.3457 / 0.3585, 1, 0.2958 / 0.3585 }) |x, y| try std.testing.expectApproxEqAbs(y, x, 1e-10);
    }
}

test "optional gain flattens only shaded samples after black and skips an invalid rectangle" {
    var bytes = linearFixture();
    dng.field(&bytes, 10 + 13 * 12, .little, 51009, 7, 120, 440);
    appendField(&bytes, 50714, 3, 3, 560);
    @memcpy(bytes[560..566], "\x0a\x00\x0a\x00\x0a\x00");
    for ([_]u32{ 1, 9, 0x01030000, 1, 100, 0, 0, 2, 3, 0, 3, 1, 1, 2, 3 }, 0..) |v, i| std.mem.writeInt(u32, bytes[440 + 4 * i ..][0..4], v, .big);
    for ([_]f64{ 0.5, 1.0 / 3.0, 0.25, 1.0 / 6.0 }, 0..) |v, i| std.mem.writeInt(u64, bytes[500 + 8 * i ..][0..8], @bitCast(v), .big);
    bytes[535] = 1;
    for ([_]usize{ 616, 619, 628, 622, 625, 634 }, 0..) |offset, i| {
        const gain: f32 = if (i % 3 == 1) 1 else 2;
        std.mem.writeInt(u32, bytes[536 + 4 * i ..][0..4], @bitCast(gain), .big);
        @memset(bytes[offset..][0..3], if (gain == 1) 100 else 55);
    }
    const corrected = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(corrected.colour.storage);
    for (bare(corrected.colour.storage)) |pixel| try std.testing.expectEqual(@as([3]u16, @splat(warp.quantize(90.0 * 65535 / 245.0))), pixel);
    std.mem.writeInt(u32, bytes[472..476], 5327, .big);
    try std.testing.expectError(error.InvalidOpcode, Map.read(bytes[460..560], 4032, 2, 3));
    const skipped = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(skipped.colour.storage);
    for (bare(skipped.colour.storage), 0..) |pixel, i| try std.testing.expectEqual(@as([3]u16, @splat(warp.quantize(if (i % 3 == 1) 90.0 * 65535 / 245.0 else 45.0 * 65535 / 245.0))), pixel);
    bytes[455] = 0;
    const required = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(required.colour.storage);
    try std.testing.expect(!corrected.lens_warning and skipped.lens_warning and required.lens_warning);
    try std.testing.expectEqualSlices(Camera, skipped.colour.storage, required.colour.storage);
}

test "a checked camera name in either field prevents generic decoding" {
    for ([_][]const u8{ "Leica Q3", "RICOH GR III       ", "NIKON ZR", "ILCE-7M4", "Canon EOS R6 Mark III", "Canon EOS 5D Mark IV", "iPhone 18 Pro", "Apple iPhone19,2 back camera" }) |model| {
        for ([_]u16{ 272, 50708 }) |tag| {
            var bytes = linearFixture();
            appendField(&bytes, tag, 2, @intCast(model.len + 1), 512);
            @memcpy(bytes[512..][0..model.len], model);
            var slot: ?*develop.Prepared = null;
            defer develop.sg_raw_release(slot);
            var w: usize = 0;
            var h: usize = 0;
            try std.testing.expect(develop.sg_raw_prepare(&bytes, bytes.len, null, &slot, &w, &h) != 0);
            try std.testing.expect(slot == null);
        }
    }
}

test "a tile inside the directory is not pixel data" {
    var bytes = linearFixture();
    std.mem.writeInt(u32, bytes[308..312], 10, .little);
    try std.testing.expectError(error.InvalidOffset, prepare(try Ifd.root(&bytes), null));
}

test "overlapping or repeated tiles fail before decoding in any compression" {
    var bytes = linearFixture();
    // Each tile is 12 bytes. Adjacent tiles need not be in file order.
    std.mem.writeInt(u32, bytes[308..312], 628, .little);
    std.mem.writeInt(u32, bytes[312..316], 616, .little);
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    for ([_]u32{ 617, 628, 308, 4 }) |offset| {
        std.mem.writeInt(u32, bytes[312..316], offset, .little);
        try std.testing.expectError(error.TruncatedBlock, prepare(try Ifd.root(&bytes), null));
        try std.testing.expect(@import("raw_support.zig").sg_raw_damaged(&bytes, bytes.len));
    }
    std.mem.writeInt(u32, bytes[312..316], 617, .little);
    for ([_]u32{ 7, 34892, 52546 }) |compression| {
        var compressed = bytes;
        appendField(&compressed, 259, 3, 1, compression);
        try std.testing.expectError(error.TruncatedBlock, prepare(try Ifd.root(&compressed), null));
    }
    dng.field(&bytes, 10 + 8 * 12, .little, 324, 4, 1, 616);
    try std.testing.expectError(error.TruncatedBlock, prepare(try Ifd.root(&bytes), null));
}

test "a one-byte overlap between Bayer strips cannot tear the second half" {
    var bytes = bayerFixture();
    appendField(&bytes, 278, 4, 1, 4);
    dng.field(&bytes, 10 + 4 * 12, .little, 273, 3, 2, 640 | (703 << 16));
    dng.field(&bytes, 10 + 6 * 12, .little, 279, 3, 2, 64 | (64 << 16));
    try std.testing.expectError(error.TruncatedBlock, prepare(try Ifd.root(&bytes), null));
    try std.testing.expect(@import("raw_support.zig").sg_raw_damaged(&bytes, bytes.len));
}

test "ten thousand small DNG mutations either refuse or return a complete image" {
    var rng = std.Random.DefaultPrng.init(127);
    const r = rng.random();
    for (0..10_000) |i| {
        var mosaic = bayerFixture();
        var rgb = linearFixture();
        const bytes: []u8 = if (i % 2 == 0) &mosaic else &rgb;
        for (0..1 + r.uintLessThan(usize, 3)) |_| {
            const index = r.uintLessThan(usize, bytes.len);
            bytes[index] ^= r.int(u8) | 1;
        }
        const len = if (i % 5 == 0) r.uintLessThan(usize, bytes.len) else bytes.len;
        var slot: ?*develop.Prepared = null;
        var w: usize = 0;
        var h: usize = 0;
        const status = develop.sg_raw_prepare(bytes.ptr, len, null, &slot, &w, &h);
        defer develop.sg_raw_release(slot);
        if (status == 0) {
            const frame = slot orelse return error.MissingFrame;
            try std.testing.expect(w > 0 and h > 0);
            try std.testing.expectEqual(w * h, frame.colour.storage.len);
        } else try std.testing.expect(slot == null);
    }
}

test "positive DNG exposure keeps bright greys distinct and leaves room for exposure edits" {
    var bytes = bayerFixture();
    std.mem.writeInt(i32, bytes[456..460], 7, .little); // +3.5 EV, offset -1.5 EV
    var slot: ?*develop.Prepared = null;
    var w: usize = 0;
    var h: usize = 0;
    try std.testing.expectEqual(0, develop.sg_raw_prepare(&bytes, bytes.len, null, &slot, &w, &h));
    const frame = slot.?;
    defer develop.sg_raw_release(frame);
    var normal: [12][4]u16 = undefined;
    var raised: [12][4]u16 = undefined;
    try std.testing.expectEqual(0, develop.sg_raw_profile(frame, 1, &normal, 3, 4, &.{}));
    try std.testing.expectEqual(0, develop.sg_raw_profile(frame, 1, &raised, 3, 4, &.{ .exposure_ev = 0.5 }));
    for (0..3) |c| {
        try std.testing.expect(normal[0][c] < raised[0][c]);
        try std.testing.expect(raised[0][c] < 65535);
    }

    // The green sites reach white before the other two. Preserving
    // their clipped ratio would draw a pink rim around a white light.
    frame.neutral = .{ 0.5, 1, 0.5 };
    @memset(bare(frame.colour.storage), .{ 49151, 65535, 49151 });
    try std.testing.expectEqual(0, develop.sg_raw_profile(frame, 1, &normal, 3, 4, &.{}));
    try std.testing.expectEqual(normal[0][0], normal[0][1]);
    try std.testing.expectEqual(normal[0][1], normal[0][2]);

    // A weak cast in an overexposed white should not become a
    // coloured fleck just because the shoulder brings it back.
    frame.neutral = @splat(1);
    @memset(bare(frame.colour.storage), .{ 32768, 32000, 32768 });
    try std.testing.expectEqual(0, develop.sg_raw_profile(frame, 1, &normal, 3, 4, &.{}));
    try std.testing.expectEqual(normal[0][0], normal[0][1]);
    try std.testing.expectEqual(normal[0][1], normal[0][2]);

    // All three channels exceed display white, but a blue sky
    // still has a strong signal in the difference between them.
    @memset(bare(frame.colour.storage), .{ 32768, 32768, 49151 });
    try std.testing.expectEqual(0, develop.sg_raw_profile(frame, 1, &normal, 3, 4, &.{}));
    try std.testing.expect(normal[0][2] > normal[0][0]);
    try std.testing.expect(normal[0][2] > normal[0][1]);
}

test "Bayer Colour restores a half-strength yellow without moving grey or Y" {
    var bytes = bayerFixture();
    var frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    frame.baseline = 0;

    // Mix equal parts of a working-space camera and grey at the same Y.
    const matrix = @import("dcp_matrix.zig");
    const xyz = @import("perspective.zig").inverse(matrix.prophoto).?;
    var weak = xyz;
    for (0..3) |r| {
        const white = xyz[3 * r] + xyz[3 * r + 1] + xyz[3 * r + 2];
        for (0..3) |c| weak[3 * r + c] = (xyz[3 * r + c] + white * xyz[3 + c]) / 2;
    }
    frame.camera_profile.?.forward1 = weak;
    frame.camera_profile.?.forward2 = weak;
    frame.colour.storage[0] = wrap([3]u16{ 19660, 16384, 6554 });
    frame.colour.storage[1] = @splat(.{ .stored = 13000 });
    var tables: develop.ProfileTables = undefined;
    const job = try develop.profileJob(&frame, .{}, &tables, &.{}, null);
    for (0..2) |i| {
        const light = try job.linearPixel(i);
        for (light, bare(frame.colour.storage[i])) |v, code|
            try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(code)) / 65535, v, 1e-10);
    }
}

test "positive DNG exposure suppresses colour noise when even the weakest channel passes white" {
    var bytes = bayerFixture();
    var frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    frame.baseline = 2;
    const xyz = @import("perspective.zig").inverse(@import("dcp_matrix.zig").prophoto).?;
    frame.camera_profile.?.forward1 = xyz;
    frame.camera_profile.?.forward2 = xyz;
    @memset(bare(frame.colour.storage), .{ 40960, 28672, 40960 });
    var tables: develop.ProfileTables = undefined;
    const job = try develop.profileJob(&frame, .{}, &tables, &.{}, null);
    const rgb = try job.develop(0);
    try std.testing.expect(@abs(rgb[0] - rgb[1]) < 0.05 * rgb[0]);
}

test "a tiny positive DNG baseline preserves sky colour across zero" {
    var bytes = bayerFixture();
    var slot: ?*develop.Prepared = null;
    var w: usize = 0;
    var h: usize = 0;
    try std.testing.expectEqual(0, develop.sg_raw_prepare(&bytes, bytes.len, null, &slot, &w, &h));
    const frame = slot.?;
    defer develop.sg_raw_release(frame);
    @memset(bare(frame.colour.storage), .{ 16000, 22000, 31000 });
    w = 2;
    h = 3;
    var zero: [6][4]u16 = undefined;
    frame.colour.storage[1] = wrap([3]u16{ 55000, 65535, 54000 });
    const preview = @import("preview.zig");
    var reduced: ?*develop.Prepared = null;
    try std.testing.expectEqual(0, develop.sg_raw_reduce(frame, w, h, &reduced));
    defer develop.sg_raw_release(reduced);
    for ([_]f64{ 0, -0.000001, 0.000001, 0.125, 0.5 }) |ev| {
        reduced.?.baseline = ev;
        var pixels: [6][4]u16 = undefined;
        try std.testing.expectEqual(0, develop.sg_raw_profile(reduced.?, 1, &pixels, w, h, &.{}));
        if (ev == 0) zero = pixels;
        if (@abs(ev) <= 0.000001) {
            for (pixels, zero) |a, b| for (a, b) |x, y| try std.testing.expect(@max(x, y) - @min(x, y) < 64);
        }
        if (!preview.sg_metal_available()) continue;
        var input: [*]f32 = undefined;
        const canvas = preview.sg_preview_prepare(w, h, 768, reduced, &input) orelse return error.Metal;
        defer preview.sg_preview_release(canvas);
        var elapsed: f64 = 0;
        const drawn = preview.sg_preview_render(canvas, &.{}, &elapsed) orelse return error.Metal;
        for (pixels, drawn[0..pixels.len]) |a, b| for (a, b) |x, y| try std.testing.expect(@max(x, y) - @min(x, y) <= 2);
    }
}

test "a preview SubIFD using TIFF type 13 preserves the Bayer image" {
    var bytes = bayerFixture();
    appendField(&bytes, 330, 13, 1, 512);
    bytes[512] = 1;
    dng.field(&bytes, 514, .little, 254, 4, 1, 1);
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    var hash: [32]u8 = undefined;
    try std.testing.expect(@import("dng_digest.zig").sg_dng_digest(&bytes, bytes.len, true, &hash));
    try std.testing.expectEqual(12, frame.colour.storage.len);
}

test "a broken preview pointer leaves the full image intact" {
    var bytes = bayerFixture();
    const original = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(original.colour.storage);
    for ([_]u32{ 0xffffffff, 0, 8, 512 }) |pointer| {
        var damaged = bytes;
        appendField(&damaged, 330, 13, 1, pointer);
        const frame = try prepare(try Ifd.root(&damaged), null);
        defer allocator.free(frame.colour.storage);
        var hash: [32]u8 = undefined;
        try std.testing.expect(@import("dng_digest.zig").sg_dng_digest(&damaged, damaged.len, true, &hash));
        try std.testing.expectEqualSlices(Camera, original.colour.storage, frame.colour.storage);
        try std.testing.expectEqual(original.estimated_start, frame.estimated_start);
    }
}

test "a bad sibling cannot hide a raw SubIFD or turn directory bytes into pixels" {
    var bytes = bayerFixture();
    std.mem.writeInt(u32, bytes[4..8], 512, .little);
    bytes[512] = 3;
    dng.field(&bytes, 514, .little, 254, 4, 1, 1);
    dng.field(&bytes, 526, .little, 330, 4, 2, 560);
    dng.field(&bytes, 538, .little, 50706, 1, 4, 0x401);
    std.mem.writeInt(u32, bytes[560..564], 514, .little);
    std.mem.writeInt(u32, bytes[564..568], 8, .little);
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    var hash: [32]u8 = undefined;
    try std.testing.expect(@import("dng_digest.zig").sg_dng_digest(&bytes, bytes.len, true, &hash));
    try std.testing.expectEqual(12, frame.colour.storage.len);
    dng.field(&bytes, 10 + 4 * 12, .little, 273, 4, 1, 512);
    try std.testing.expectError(error.InvalidOffset, prepare(try Ifd.root(&bytes), null));
    // If the only full image is malformed, keep its original diagnosis.
    dng.field(&bytes, 526, .little, 330, 4, 1, 8);
    appendField(&bytes, 254, 9, 1, 0);
    try std.testing.expectError(error.InvalidDirectory, prepare(try Ifd.root(&bytes), null));
}

test "16-bit DNG mosaic reads sparse tables and the lossless JPEG category 16 escape" {
    const frame = "\xff\xd8\xff\xc3\x00\x0e\x10\x00\x01\x00\x02\x02\x00\x11\x00\x01\x11\x00";
    const one = "\x01" ++ @as([15]u8, @splat(0));
    const bytes = frame ++ "\xff\xc4\x00\x14\x00" ++ one ++ "\x10" ++
        "\xff\xc4\x00\x14\x01" ++ one ++ "\x00\xff\xda\x00\x0a\x02\x00\x00\x01\x10\x01\x00\x00\x0f\xff\xd9";
    var pixels: [4]u16 = undefined;
    try std.testing.expectError(error.Truncated, block(bytes, 4, 1, 1, 16, 7, .little, false, &pixels));
    try block(bytes, 4, 1, 1, 16, 7, .little, true, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 0, 32768, 32768, 32768 }, &pixels);
    try std.testing.expectError(error.InvalidDimensions, block(bytes, 2, 2, 1, 16, 7, .little, true, &pixels));

    // DNG 1.0 includes the amplitude after a category 16 prefix.
    const legacy = bytes[0 .. bytes.len - 3] ++ "\x40\x00\x8f\xff\x00\xef\xff\xd9";
    try block(legacy, 4, 1, 1, 16, 7, .little, false, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 1, 32768, 32769, 32768 }, &pixels);

    const empty = frame[0..9] ++ "\x00\x04" ++ frame[11..] ++ "\xff\xc4\x00\x26\x00" ++ one ++ "\x00\x01" ++ one ++
        "\x00\xff\xda\x00\x0a\x02\x00\x00\x01\x10\x01\x00\x00\x00";
    var row: [8]u16 = undefined;
    const fill = empty ++ "\xff\x00\xff\xd9";
    try block(fill, 8, 1, 1, 16, 7, .little, false, &row);
    try std.testing.expectEqualSlices(u16, &@as([8]u16, @splat(32768)), &row);
    try std.testing.expectError(error.InvalidPadding, block(fill, 8, 1, 1, 16, 7, .little, true, &row));
    try std.testing.expectError(error.InvalidPadding, block(empty ++ "\x00\xff\xd9", 8, 1, 1, 16, 7, .little, false, &row));

    // All samples are present. Some writers pad the last byte with
    // zeroes. Mixed bits or even one extra byte are still invalid.
    var padded = bytes.*;
    padded[bytes.len - 3] = 0;
    try block(&padded, 4, 1, 1, 16, 7, .little, true, &pixels);
    try std.testing.expectEqualSlices(u16, &.{ 0, 32768, 32768, 32768 }, &pixels);
    padded[bytes.len - 3] = 1;
    try std.testing.expectError(error.InvalidPadding, block(&padded, 4, 1, 1, 16, 7, .little, true, &pixels));
    const extra = bytes[0 .. bytes.len - 3] ++ "\x00\x00\xff\xd9";
    try std.testing.expectError(error.InvalidPadding, block(extra, 4, 1, 1, 16, 7, .little, true, &pixels));
}

test "fractional user crop is relative to the default crop, before rotation" {
    var bytes = bayerFixture();
    appendField(&bytes, 51125, 5, 4, 480);
    for ([_]u8{ 1, 3, 1, 4, 1, 1, 3, 4 }, 0..) |v, i| bytes[480 + i * 4] = v;
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    try std.testing.expectEqual([2]usize{ 2, 2 }, [2]usize{ frame.width, frame.height });
}

test "broken corrections never hide intact pixels or authorise reading outside a tile" {
    for (0..500) |i| {
        const bad: u32 = 0xffffffff - @as(u32, @intCast(i));
        var bytes = linearFixture();
        std.mem.writeInt(u32, bytes[308..312], bad, .little);
        try std.testing.expectError(error.TruncatedBlock, prepare(try Ifd.root(&bytes), null));
        bytes = linearFixture();
        appendField(&bytes, 50717, 4, 3, 520);
        for (0..3) |c| bytes[520 + 4 * c] = 255;
        // An unrelated private tag must not affect the image.
        appendField(&bytes, 65000, 4, 2, bad);
        const reference = try prepare(try Ifd.root(&bytes), null);
        defer allocator.free(reference.colour.storage);
        switch (i % 5) {
            0 => appendField(&bytes, 50719, 5, 2, bad),
            1 => appendField(&bytes, 50713, 4, 2, bad),
            2 => appendField(&bytes, 51008, 7, 32, bad),
            3 => dng.field(&bytes, 10 + 4 * 12, .little, 274, 4, 1, bad),
            else => dng.field(&bytes, 10 + 14 * 12, .little, 50717, 4, 3, bad),
        }
        const frame = try prepare(try Ifd.root(&bytes), null);
        defer allocator.free(frame.colour.storage);
        try std.testing.expect(frame.estimated_start and !reference.estimated_start);
        for (bare(reference.colour.storage)) |pixel| try std.testing.expectEqual([3]u16{ 25700, 12850, 25700 }, pixel);
        try std.testing.expectEqualSlices(Camera, reference.colour.storage, frame.colour.storage);
    }
}

test "unexpected strip padding needs unambiguous same-colour neighbours" {
    var words: [2049]u8 = @splat(0);
    var pixels: [1024]u16 = undefined;
    try std.testing.expectError(error.AmbiguousPacking, Packing.resolve(&words, 64, 12, 2, &pixels));
    for ([_]std.lang.Endian{ .big, .little }) |order| {
        for (0..pixels.len) |i| {
            const code: u16 = @intCast(200 + 47 * (i % 64) + (i / 64) * 3);
            if (order == .big) std.mem.writeInt(u16, words[2 * i ..][0..2], code, .big) else std.mem.writeInt(u16, words[2 * i ..][0..2], code, .little);
        }
        try Packing.resolve(&words, 64, 12, 2, &pixels);
        for (pixels, 0..) |v, i| try std.testing.expectEqual(200 + 47 * (i % 64) + (i / 64) * 3, v);
    }
    for (0..512) |i| {
        const code: u16 = @intCast(100 + 61 * (i % 32) + 7 * (i / 32));
        words[3 * i] = @intCast(code >> 4);
        words[3 * i + 1] = @truncate((code << 4) | ((code + 13) >> 8));
        words[3 * i + 2] = @truncate(code + 13);
    }
    try Packing.resolve(words[0..1548], 64, 12, 2, &pixels);
    for (pixels, 0..) |v, i| try std.testing.expectEqual(100 + 61 * (i / 2 % 32) + 7 * (i / 64) + 13 * (i % 2), v);
}

test "an implausible read-noise floor must not turn a clean orange patch green" {
    var bytes: [1024 + 64 * 64 * 3]u8 = @splat(0);
    @memcpy(bytes[0..640], &linearFixture());
    for ([_][4]u32{
        .{ 256, 4, 1, 64 },   .{ 257, 4, 1, 64 },          .{ 322, 4, 1, 64 },    .{ 323, 4, 1, 64 },
        .{ 324, 4, 1, 1024 }, .{ 325, 4, 1, 64 * 64 * 3 }, .{ 50717, 3, 3, 530 },
    }, [_]usize{ 0, 1, 6, 7, 8, 9, 13 }) |field, i| {
        dng.field(&bytes, 10 + 12 * i, .little, @intCast(field[0]), @intCast(field[1]), field[2], field[3]);
    }
    @memcpy(bytes[530..536], "\xff\x00\xff\x00\xff\x00");
    appendField(&bytes, 51041, 12, 2, 544);
    std.mem.writeInt(u64, bytes[544..552], @bitCast(@as(f64, 0.01)), .little);
    std.mem.writeInt(u64, bytes[552..560], @bitCast(@as(f64, 0.002)), .little);
    for (0..64 * 64) |i| {
        const t: u8 = @intCast((i / 2 + i / 128) % 2);
        @memcpy(bytes[1024 + 3 * i ..][0..3], &[_]u8{ 80 + t, 52 + t, 14 + t });
    }
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    try std.testing.expect(frame.estimated_start);
    const measured = noise.estimateCamera(frame.colour.storage, 64, .{}).?;
    try std.testing.expectEqual(measured, frame.noise.?);
}

test "rectilinear DNG keeps both signs of radial correction without sampling outside the frame" {
    var estimated = false;
    const g = Geometry{
        .width = 96,
        .height = 80,
        .left = 0,
        .top = 0,
        .w = 96,
        .h = 80,
        .x = 0,
        .y = 0,
        .cols = 96,
        .rows = 80,
        .estimated = &estimated,
    };
    var src: [96 * 80][3]u16 = undefined;
    for (&src, 0..) |*v, i| v.* = @splat(@intCast(500 * (i % 96)));
    var out: [src.len][3]u16 = undefined;
    for ([_]f64{ -0.15, 0.15 }) |sign| {
        var bytes: [68]u8 = @splat(0);
        bytes[3] = 1;
        for ([_]f64{ 1, sign, 0, 0, 0, 0, 0.5, 0.5 }, 0..) |v, i|
            std.mem.writeInt(u64, bytes[4 + 8 * i ..][0..8], @bitCast(v), .big);
        var file = linearFixture();
        appendField(&file, 51022, 7, 88, 520);
        for ([_]u32{ 1, 1, 0x01030000, 1, bytes.len }, 0..) |v, i|
            std.mem.writeInt(u32, file[520 + i * 4 ..][0..4], v, .big);
        @memcpy(file[540..608], &bytes);
        const optional = try crop(try Ifd.root(&file), g, wrap(&src), .{});
        defer allocator.free(optional);
        const p = try Rectilinear.init(wrap(&src), .{}, g, &bytes);
        try warp.correct(std.testing.allocator, wrap(&out), g.cols, &p, Rectilinear.project, .{}, warp.storeMany);
        try std.testing.expectEqualSlices([3]u16, &out, bare(optional));
        try std.testing.expectEqual(src[40 * 96 + 48], out[40 * 96 + 48]);
        try std.testing.expect(out[0][0] > 0 and out[95][0] < src[95][0]);
        try std.testing.expect((out[0][0] > out[40 * 96][0]) == (sign < 0));
    }
}

test "DNG Noise cleans the filled mosaic without measuring replacements" {
    const w = 64;
    var bytes: [640 + 2 * w * w]u8 = undefined;
    @memcpy(bytes[0..640], bayerFixture()[0..640]);
    for ([_][2]u32{ .{ 0, w }, .{ 1, w }, .{ 6, 2 * w * w }, .{ 12, 65535 }, .{ 13, 0 }, .{ 14, w << 16 | w } }) |f|
        std.mem.writeInt(u32, bytes[10 + 12 * f[0] + 8 ..][0..4], f[1], .little);
    @memset(bytes[320..328], 0);
    @memcpy(bytes[328..336], "\x00\x00\x00\x00\x40\x00\x40\x00");
    appendField(&bytes, 51008, 7, 40, 480);
    for ([_]u32{ 1, 5, 0x01030000, 1, 20, 0, 1, 0, 30, 30 }, 0..) |v, i|
        std.mem.writeInt(u32, bytes[480 + 4 * i ..][0..4], v, .big);
    // Every noise patch overlaps the listed point. Its model must come
    // from the request even though the filled mosaic alone gives a good fit.
    var raw: [w * w]u16 = undefined;
    const point = 30 * w + 30;
    var gen = std.Random.DefaultPrng.init(210);
    for (&raw, 0..) |*v, i| {
        v.* = if (i == point) 0 else gen.random().intRangeAtMost(u16, 8000, 9000);
        std.mem.writeInt(u16, bytes[640 + 2 * i ..][0..2], v.*, .little);
    }
    raw[point] = (raw[point - 2] + raw[point + 2] + 1) / 2;
    const clean = @import("clean.zig");
    const known = noise.Model{ .a = @splat(0.01), .b = @splat(0.0001) };
    var request = clean.Request{ .body = .dng, .iso = 0, .noise = known };
    var grid = Grid{ .cleaning = &request };
    defer grid.deinit(allocator);
    const frame = try prepare(try Ifd.root(&bytes), &grid);
    defer allocator.free(frame.colour.storage);
    try std.testing.expect(request.done);
    try clean.mosaic(allocator, &raw, w, w, 0, 65535, .{}, known);
    const expected = try allocator.alloc(Camera, raw.len);
    defer allocator.free(expected);
    try @import("bayer.zig").rggb(.of(&raw, w, w, 0, 65535, frame.neutral), expected);
    try std.testing.expectEqualSlices(Camera, expected, frame.colour.storage);
}

test "DNG constant and list share only original neighbours in either order" {
    var bytes = bayerFixture();
    appendField(&bytes, 51008, 7, 64, 480);
    const constant = [_]u32{ 4, 0x01030000, 0, 8, 0, 0 };
    const list = [_]u32{ 5, 0x01030000, 1, 20, 0, 1, 0, 4, 6 };
    var estimated = false;
    const w = 12;
    const g = Geometry{ .estimated = &estimated, .width = w, .height = w, .left = 0, .top = 0, .w = w, .h = w, .x = 0, .y = 0, .cols = w, .rows = w };
    for ([_][16]u32{ [_]u32{2} ++ constant ++ list, [_]u32{2} ++ list ++ constant }) |words| {
        for (words, 0..) |v, i| std.mem.writeInt(u32, bytes[480 + 4 * i ..][0..4], v, .big);
        var raw: [w * w]u16 = @splat(1000);
        raw[4 * w + 4] = 0;
        raw[4 * w + 6] = 61000;
        raw[4 * w + 8] = 4000;
        try mosaicCorrections(try Ifd.root(&bytes), 51008, g, 0, &raw);
        try std.testing.expectEqual(1000, raw[4 * w + 4]);
        try std.testing.expectEqual(3000, raw[4 * w + 6]);
    }
}

test "DNG vertical interpolation never uses a horizontal replacement" {
    var estimated = false;
    const w = 12;
    const g = Geometry{ .estimated = &estimated, .width = w, .height = w, .left = 0, .top = 0, .w = w, .h = w, .x = 0, .y = 0, .cols = w, .rows = w };
    var raw: [w * w]u16 = @splat(1000);
    raw[2 * w + 2] = 9000;
    raw[2 * w + 6] = 9000;
    raw[2 * w + 4] = 65535;
    @memset(raw[4 * w .. 5 * w], 65535);
    var list: [36]u8 = undefined;
    for ([_]u32{ 0, 1, 1, 2, 4, 4, 0, 5, w }, 0..) |v, i| std.mem.writeInt(u32, list[4 * i ..][0..4], v, .big);
    try badPixels(&list, g, 0, &raw);
    try std.testing.expectEqual(9000, raw[2 * w + 4]);
    try std.testing.expectEqual(1000, raw[4 * w + 4]);
}

test "DNG crossing listed bands use measured neighbours only" {
    var estimated = false;
    const w = 16;
    var repairs = Repairs{};
    defer repairs.deinit();
    const g = Geometry{ .repairs = &repairs, .estimated = &estimated, .width = w, .height = w, .left = 0, .top = 0, .w = w, .h = w, .x = 0, .y = 0, .cols = w, .rows = w };
    var raw: [w * w]u16 = @splat(2000);
    raw[0] = 3000;
    for (0..w) |y| @memset(raw[y * w + 2 ..][0..9], 16000);
    @memset(raw[2 * w .. 11 * w], 16000);
    var list: [44]u8 = undefined;
    for ([_]u32{ 0, 0, 2, 2, 0, 11, w, 0, 2, w, 11 }, 0..) |v, i| std.mem.writeInt(u32, list[4 * i ..][0..4], v, .big);
    try badPixels(&list, g, 0, &raw);
    try std.testing.expectEqual(16000, raw[6 * w + 6]);
    try std.testing.expect(repairs.overlaps(6, 6, 1));
    try std.testing.expect(!repairs.overlaps(0, 0, 1));
    try std.testing.expectEqual(3000, raw[2 * w + 2]);
    try std.testing.expectEqual(2000, raw[6 * w + 14]);
}

test "DNG empty and invalid optional repairs leave pixels and noise alone" {
    var bytes = bayerFixture();
    var estimated = false;
    var repairs = Repairs{};
    defer repairs.deinit();
    var g = try Geometry.read(try Ifd.root(&bytes), &estimated);
    g.repairs = &repairs;
    appendField(&bytes, 51008, 7, 32, 480);
    var raw: [64]u16 = @splat(1000);
    raw[3 * 8 + 3] = 0;
    const original = raw;
    for ([_][8]u32{ .{ 1, 5, 0x01030000, 1, 12, 3, 0, 0 }, .{ 1, 5, 0x01030000, 1, 12, 3, 1, 0 }, .{ 1, 4, 0x01030000, 1, 8, 0, 99, 0 } }) |words| {
        if (words[1] == 4) dng.field(&bytes, 10 + 12 * @as(usize, bytes[8] - 1), .little, 51008, 7, 28, 480);
        for (words, 0..) |v, i| std.mem.writeInt(u32, bytes[480 + 4 * i ..][0..4], v, .big);
        try mosaicCorrections(try Ifd.root(&bytes), 51008, g, 0, &raw);
        try std.testing.expect(!estimated);
        try std.testing.expectEqualSlices(u16, &original, &raw);
        try std.testing.expectEqual(0, repairs.marked.len);
    }
}

test "linked DNG exposures leave the first image intact and warn independently of estimates" {
    var bytes = linearFixture() ++ @as([180]u8, @splat(0));
    const link = 10 + 12 * @as(usize, bytes[8]);
    std.mem.writeInt(u32, bytes[link..][0..4], 640, .little);
    @memcpy(bytes[640..][0 .. link - 8], bytes[8..link]);
    const frame = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(frame.colour.storage);
    try std.testing.expect(frame.primary_only and !frame.estimated_start);
    dng.field(&bytes, 642, .little, 254, 4, 1, 1);
    const preview = try prepare(try Ifd.root(&bytes), null);
    defer allocator.free(preview.colour.storage);
    try std.testing.expect(!preview.primary_only);
    try std.testing.expectEqualSlices(Camera, frame.colour.storage, preview.colour.storage);
}
