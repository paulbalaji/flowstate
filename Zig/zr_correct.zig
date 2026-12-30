//! Nikon capture metadata and camera-space correction before orientation.
const std = @import("std");
const Rotation = @import("raw_rotation.zig").Rotation;
const dng = @import("dng_warp.zig");
const ratio = dng.zrRatio;
const frame = @import("zr_frame.zig");
const Lens = @import("zr_lens.zig").Lens;
const warp = @import("nikon_warp.zig");
const quantize = @import("warp_probe.zig").quantize;
const Camera = [3]u16;

const Codec = union(enum) { info, plain, packed14, packed12, small, predictive: []const u8 };

pub const Exposure = struct {
    ev: f64,
    lift_shadows: bool = false,
};

pub const Metadata = struct {
    codec: Codec = .info,
    estimated: bool = false,
    estimated_white: bool = false,
    maker: ?dng.Ifd = null,
    iso: u32 = 0,
    size: [2]usize,
    white: u16 = 16383,
    area: frame.Area,
    rotation: Rotation = .none,
    root: dng.Ifd,
    raw: dng.Ifd,
    records: dng.Ifd,
    lens: Lens,
    skipped_lens: bool = false,
    black: u16,
    neutral: [3]f64,
    vignette: ?[5]f64,

    pub fn exposure(self: Metadata) Exposure {
        // Earlier files without a measured black can already be too bright.
        const base = Exposure{ .ev = if (self.black == 0) 0 else @import("camera_profiles.zig").nef_exposure };
        const maker = if (self.codec == .info) self.maker orelse return base else self.records;
        const adl = maker.read(0x22, 3, 1) catch return base;
        // High and Extra High Active D-Lighting reserve highlight room
        // at capture. Restore a stop through the white-anchored curve.
        return switch (dng.short(adl, maker.order)) {
            5, 7 => .{ .ev = 1 },
            // Normal and Auto leave the sky exposed correctly.
            3, 65535 => .{ .ev = base.ev, .lift_shadows = self.black != 0 },
            else => base,
        };
    }
};

pub fn parse(data: []const u8) !Metadata {
    const layout = dng.zrLayout(data, .profile) catch |err| switch (err) {
        error.OlderNef => return older(data),
        else => return err,
    };
    return metadata(layout);
}

// Recheck the original even if the project reports a different ISO.
pub export fn sg_zr_profile_supported(bytes: [*]const u8, len: usize, imported: bool) bool {
    const layout = dng.zrLayout(bytes[0..len], if (imported) .mandatory else .profile) catch return false;
    if (!dng.isZr(layout.root) or layout.rotation != .none) return false;
    if (layout.area.w != frame.width or layout.area.h != frame.height) {
        if ((layout.records.read(5, 7, 84) catch return false)[4] != 2) return false;
    }
    const input = metadata(layout) catch return false;
    if (input.estimated or input.black != 1008) return false;
    _ = losslessRecord(input) catch return false;
    return supportsProfile(dng.sensitivity(input.root) catch return false, imported, input.vignette != null);
}

pub fn supportsProfile(iso: u32, imported: bool, shading: bool) bool {
    return if (imported) iso == 100 and shading else iso >= 100 and iso <= 4000;
}

test "ZR profile range is independent of the ISO 100 import calibration" {
    for ([_]u16{ 0, 99, 100, 101, 200, 320, 400, 401, 1600, 4000, 4001 }) |iso| {
        try std.testing.expectEqual(iso >= 100 and iso <= 4000, supportsProfile(iso, false, false));
        try std.testing.expectEqual(iso == 100, supportsProfile(iso, true, true));
        try std.testing.expect(!supportsProfile(iso, true, false));
    }
    try std.testing.expect(!sg_zr_profile_supported("", 0, false));
}

fn metadata(layout: dng.ZrLayout) !Metadata {
    const records = layout.records;
    // NEFInfo offsets are relative to the inner TIFF. The records used
    // by this decoder must follow its directory and next-IFD pointer.
    const first = 14 + 12 * records.rows.len;
    for (records.rows) |*row| switch (dng.short(row, .little)) {
        13, 14 => if (dng.word(row[8..], .little) < first) return error.DamagedFile,
        else => {},
    };

    const exif = try dng.cameraSetting(photo(layout.root));
    const maker = if (exif) |e| try dng.cameraSetting(makerRecords(e)) else null;
    // NEFInfo duplicates the camera's gains, pedestal and active crop.
    // An offset into another valid record can pass a range check alone.
    if (maker) |m| {
        inline for (.{ 9, 10, 11 }, .{ 12, 0x3d, 0x45 }, .{ 5, 3, 3 }, .{ 36, 14, 14 }) |tag, copy, kind, size| {
            if (m.find(copy) != null and records.find(tag) != null) {
                const a = m.read(copy, kind, 4) catch return error.DamagedFile;
                const b = records.read(tag, 7, size) catch return error.DamagedFile;
                if (m.order == records.order and !std.mem.eql(u8, a, b[if (tag == 9) 0 else 4..][0..a.len])) return error.DamagedFile;
            }
        }
    }
    const level = try dng.cameraSetting(blackLevel(records, true, 14));
    const neutral = try dng.cameraSetting(asShot(records, true));
    const bounds = layout.area.active();
    const iso = if (exif) |e| try dng.cameraIso(e) else 0;
    return .{
        .size = .{ bounds[2], bounds[3] },
        .black = level orelse 0,
        .maker = maker,
        .iso = iso,
        .estimated = layout.estimated or level == null or neutral == null or iso == 0,
        .estimated_white = neutral == null,
        .area = layout.area,
        .rotation = layout.rotation,
        .root = layout.root,
        .raw = layout.raw,
        .records = records,
        .lens = layout.lens,
        .neutral = neutral orelse @splat(1),
        .skipped_lens = layout.skipped_lens,
        .vignette = vignetteInfo(records) catch |err| switch (err) {
            error.MissingTag, error.UnsupportedNef => null,
            else => return error.DamagedFile,
        },
    };
}

// Cameras before NEFInfo 1.2 put sensor levels, crop and compression
// in the EXIF MakerNote. Its TIFF offsets are relative to its own header.
fn photo(root: dng.Ifd) !dng.Ifd {
    return dng.Ifd.init(root.data, root.order, dng.word(try root.read(34665, 4, 1), root.order));
}

fn makerRecords(exif: dng.Ifd) !dng.Ifd {
    const note = exif.find(37500) orelse return error.MissingTag;
    const payload = try exif.read(37500, 7, dng.word(note[4..], exif.order));
    // The original MakerNote is an IFD with file-relative offsets.
    if (payload.len >= 6 and !std.mem.startsWith(u8, payload, "Nikon") and exif.order == .big and 6 + 12 * @as(usize, dng.short(payload, exif.order)) <= payload.len) {
        const dir = try dng.Ifd.init(exif.data, exif.order, dng.word(note[8..], exif.order));
        if (!std.mem.eql(u8, try dir.read(1, 7, 4), "0101")) return error.UnsupportedNef;
        return dir;
    }
    if (!std.mem.startsWith(u8, payload, "Nikon\x00\x02") or payload.len < 10) return error.UnsupportedNef;
    return dng.Ifd.root(payload[10..]);
}

fn blackLevel(records: dng.Ifd, info: bool, precision: u16) !u16 {
    const levels = if (info) blk: {
        const record = try records.read(10, 7, 14);
        if (!std.mem.startsWith(u8, record, "0100")) return error.UnsupportedNef;
        break :blk record[4..];
    } else try records.read(0x3d, 3, 4);
    const level = dng.short(levels, records.order);
    for (1..4) |i| if (dng.short(levels[2 * i ..], records.order) != level) return error.UnsupportedNef;
    // The older black record uses 14-bit units even for 12-bit samples.
    if (level >= (if (precision == 12) @as(u16, 16380) else 16383)) return error.UnsupportedNef;
    return if (precision == 12) level / 4 else level;
}

fn olderArea(maker: dng.Ifd, w: usize, h: usize) !frame.Area {
    if (try dng.cameraSetting(maker.read(0x45, 3, 4))) |crop| {
        var active: [4]usize = undefined;
        for (&active, 0..) |*v, i| v.* = dng.short(crop[i * 2 ..], maker.order);
        return frame.Area.checked(w, h, active) catch error.DamagedFile;
    }
    return frame.Area.checked(w, h, @import("camera_profiles.zig").nefCrop(w, h));
}

fn outputSize(maker: dng.Ifd, area: frame.Area) ![2]usize {
    const bounds = area.active();
    const size = [2]usize{ bounds[2], bounds[3] };
    const smaller = try dng.cameraSetting(maker.read(0x46, 3, 2)) orelse return size;
    const sw = dng.short(smaller, maker.order);
    const sh = dng.short(smaller[2..], maker.order);
    // Rounding both active edges to Bayer cells can change the aspect by a pixel.
    const x = sw * size[1];
    const y = sh * size[0];
    if (sw == 0 and sh == 0) return size;
    if (sw < 64 or sh < 64 or sw > size[0] or sh > size[1] or @max(x, y) - @min(x, y) > @max(size[0], size[1])) return error.DamagedFile;
    return .{ sw, sh };
}

fn olderCodec(raw: dng.Ifd, maker: dng.Ifd, precision: u16, w: usize, h: usize) !Codec {
    const colours = try raw.read(33422, 1, 4);
    if (try raw.matches(259, &.{1})) {
        if (maker.find(0x93) != null or maker.find(0x96) != null or
            (raw.find(317) != null and !try raw.matches(317, &.{1})) or
            (raw.find(266) != null and !try raw.matches(266, &.{1}))) return error.UnsupportedNef;
        // Only the layouts with verified packing and byte order.
        if ((precision == 14 and raw.order == .little) or (precision == 12 and raw.order == .big)) return .plain;
        return error.UnsupportedNef;
    }
    // The compression label is optional on early NEFs. The predictor
    // record is authoritative. Without one require an exact packed strip.
    const mode: u16 = if (maker.find(0x93) != null)
        dng.short(try maker.read(0x93, 3, 1), maker.order)
    else if (maker.find(0x96)) |entry|
        switch (dng.word(entry[4..], maker.order)) {
            46 => 3,
            624 => 4,
            1412 => 1,
            else => return error.UnsupportedNef,
        }
    else if (precision == 14) 10 else 6;
    if (maker.find(0x93) == null and maker.find(0x96) == null) {
        // Without a label, never mistake a damaged predictive stream for packed samples.
        const bytes = dng.word(try raw.read(279, 4, 1), raw.order);
        const row = @as(usize, w) * precision / 8;
        const pitch = if (precision == 14 or raw.find(0xc7d5) != null) std.mem.alignForward(usize, row, 16) else row;
        if ((precision != 14 and precision != 12) or w > 12000 or h > 12000 or bytes != pitch * h) return error.UnsupportedNef;
    }
    if ((colours[0] == 2) != (mode == 1) or
        (colours[0] == 1 and mode != 4)) return error.UnsupportedNef;
    return switch (mode) {
        1 => blk: {
            if (precision != 12) return error.UnsupportedNef;
            const record = if (maker.find(0x96) != null)
                try maker.read(0x96, 7, 1412)
            else
                try maker.read(0x8c, 7, 3290);
            if (!std.mem.startsWith(u8, record, if (record.len == 1412) "D\x10" else "DX")) return error.UnsupportedNef;
            break :blk .{ .predictive = record };
        },
        8 => if (precision == 12 and maker.find(0x96) == null) .small else return error.UnsupportedNef,
        13, 14 => return error.HighEfficiency,
        10 => if (precision == 14 and maker.find(0x96) == null) .packed14 else return error.UnsupportedNef,
        6 => if (precision == 12 and maker.find(0x96) == null) .packed12 else return error.UnsupportedNef,
        3, 4 => blk: {
            if (precision != 12 and precision != 14) return error.UnsupportedNef;
            const record = try maker.read(0x96, 7, if (mode == 3) 46 else 624);
            if (!std.mem.startsWith(u8, record, if (mode == 3) "F0" else "D")) return error.UnsupportedNef;
            break :blk .{ .predictive = record };
        },
        else => return error.UnsupportedNef,
    };
}

fn older(data: []const u8) !Metadata {
    const root = try dng.Ifd.root(data);
    const raw = try dng.nefRaw(root);
    const exif = try photo(root);
    const maker = try makerRecords(exif);
    const precision = dng.short(try raw.read(258, 3, 1), raw.order);
    const w = dng.word(try raw.read(256, 4, 1), raw.order);
    const h = dng.word(try raw.read(257, 4, 1), raw.order);
    const codec = try olderCodec(raw, maker, precision, w, h);
    if (codec == .packed14 or codec == .packed12 or codec == .plain) {
        // Different sensor widths can round to the same 16-byte pitch.
        // CropHiSpeed also records the raster before the active crop.
        if (maker.read(0x1b, 3, 7)) |crop| {
            const columns = dng.short(crop[6..], maker.order);
            if (columns != 0 and columns != w) return error.InvalidStrip;
        } else |_| {}
    }
    const area = if (codec == .small)
        try frame.Area.checked(w, h, .{ 0, 0, w, h })
    else
        try olderArea(maker, w, h);
    // Mode 8 already contains the final raster, not a sensor crop.
    var size = if (codec == .small) [2]usize{ w, h } else try outputSize(maker, area);
    if (codec == .predictive and codec.predictive.len == 3290) {
        // Two columns per row at the same physical distance.
        const x = try raw.read(282, 5, 1);
        const y = try raw.read(283, 5, 1);
        const xd = dng.word(x[4..], raw.order);
        const yd = dng.word(y[4..], raw.order);
        const xn = dng.word(x, raw.order);
        const yn = dng.word(y, raw.order);
        if (xd == 0 or yd == 0 or yn == 0 or @as(u128, xn) * yd != 2 * @as(u128, yn) * xd or
            size[1] > 6000 or size[0] * size[1] > 32000000) return error.UnsupportedNef;
        size[1] *= 2;
    }
    const neutral = try dng.cameraSetting(asShot(maker, false));
    const optics = dng.nefInfo(raw) catch null;
    const lens = if (optics) |info| dng.zrOptics(info, .capture) catch null else null;
    return .{
        .area = area,
        .size = size,
        .rotation = try dng.cameraSetting(Rotation.fromRoot(root)) orelse try dng.cameraSetting(Rotation.fromRoot(raw)) orelse .none,
        .root = root,
        .raw = raw,
        .records = maker,
        .iso = try dng.cameraIso(exif),
        .codec = codec,
        .lens = lens orelse .{ .shift = @splat(0), .radial = .{ 1, 0, 0, 0 }, .red = @splat(0), .blue = @splat(0) },
        .skipped_lens = lens == null,
        .neutral = neutral orelse @splat(1),
        .estimated_white = neutral == null,
        .black = try dng.cameraSetting(blackLevel(maker, false, precision)) orelse 0,
        .white = if (precision == 12) 4095 else 16383,
        .vignette = if (optics) |info| vignetteInfo(info) catch null else null,
    };
}

fn asShot(records: dng.Ifd, info: bool) ![3]f64 {
    if (!info and records.find(12) == null) {
        const balance = try records.read(0x97, 7, 140);
        if (!std.mem.startsWith(u8, balance, "0103")) return error.UnsupportedNef;
        // Four short gains in R, G, B, G order.
        const red = dng.short(balance[20..], records.order);
        const green = dng.short(balance[22..], records.order);
        const blue = dng.short(balance[24..], records.order);
        if (green == 0 or green != dng.short(balance[26..], records.order) or
            @min(red, blue) < green or @max(red, blue) > @as(u32, green) * 16) return error.UnsupportedNef;
        const g: f64 = @floatFromInt(green);
        return .{ g / @as(f64, @floatFromInt(red)), 1, g / @as(f64, @floatFromInt(blue)) };
    }
    // R, B, G, G gains. The MakerNote uses its own TIFF byte order.
    const gains = if (info) try records.read(9, 7, 36) else try records.read(12, 5, 4);
    var values: [4]f64 = undefined;
    for (&values, 0..) |*value, i| {
        const n = dng.word(gains[8 * i ..], records.order);
        const d = dng.word(gains[8 * i + 4 ..], records.order);
        if (d == 0) return error.UnsupportedNef;
        value.* = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(d));
    }
    const red, const blue, const green, const second_green = values;
    if (red < 1 or red > 16 or blue < 1 or blue > 16 or green != 1 or second_green != 1) return error.UnsupportedNef;
    return .{ 1 / red, 1, 1 / blue };
}

fn vignetteInfo(records: dng.Ifd) !?[5]f64 {
    // VignetteInfo stores descending powers r^8 through r^0.
    const v = try records.read(6, 7, 116);
    const disabled = std.mem.startsWith(u8, v, "0100\x02\x01");
    if ((!disabled and !std.mem.startsWith(u8, v, "0100\x01\x01")) or v[16] != 8 or
        try ratio(v, 8) != 88474.0 / 4096.0 or try ratio(v, 84) != 1)
        return error.UnsupportedNef;
    for ([_]usize{ 28, 44, 60, 76 }) |offset| if (try ratio(v, offset) != 0) return error.UnsupportedNef;
    const strength = try ratio(v, 96);
    if (strength < 0 or strength > 1 or (strength == 0) != disabled) return error.UnsupportedNef;

    return if (strength == 0) null else .{ try ratio(v, 68), try ratio(v, 52), try ratio(v, 36), try ratio(v, 20), strength };
}

// The conversions use white 15892. Active shading already returns
// integral camera codes. Without it the warp may overshoot either end.
fn scaleWhite(code: f64) u16 {
    const scale = (16383.0 - 1008.0) / (15892.0 - 1008.0);
    const sample: f64 = @floatFromInt(quantize(std.math.clamp(code, 0, 65535)));
    return quantize(@min(65535, sample * scale));
}

// High Efficiency NEFs share the strip and TIFF compression tag but have
// no F0 record. Check the format without judging the compressed data.
fn losslessRecord(input: Metadata) ![]const u8 {
    if (dng.word(try input.raw.read(278, 4, 1), input.raw.order) != input.area.h or
        !try input.raw.matches(284, &.{1})) return error.UnsupportedNef;
    const record = try input.records.read(14, 7, 52);
    if (!std.mem.startsWith(u8, record, "0100") or !frame.supported(record[4..50])) return error.UnsupportedNef;
    return record[4..50];
}

test "ZR preflight accepts only the lossless strip and compression record" {
    const cases = [_]struct { rows: u32, planar: u32, tag: u16, record: []const u8, supported: bool }{
        .{ .rows = 4040, .planar = 1, .tag = 14, .record = "0100F0", .supported = true },
        .{ .rows = 4039, .planar = 1, .tag = 14, .record = "0100F0", .supported = false },
        .{ .rows = 4040, .planar = 2, .tag = 14, .record = "0100F0", .supported = false },
        .{ .rows = 4040, .planar = 1, .tag = 15, .record = "0100F0", .supported = false }, // High Efficiency
        .{ .rows = 4040, .planar = 1, .tag = 14, .record = "0100D0", .supported = false },
        .{ .rows = 4040, .planar = 1, .tag = 14, .record = "0200F0", .supported = false },
    };
    for (cases) |case| {
        var data: [108]u8 = @splat(0);
        data[8] = 2;
        dng.field(&data, 10, .little, 278, 4, 1, case.rows);
        dng.field(&data, 22, .little, 284, 3, 1, case.planar);
        data[38] = 1;
        dng.field(&data, 40, .little, case.tag, 7, 52, 56);
        @memcpy(data[56..62], case.record);
        @memcpy(data[62..72], "\x00\x08\x00\x08\x00\x08\x00\x08\x22\x00");
        var input: Metadata = undefined;
        input.area = frame.Area.fx;
        input.raw = try dng.Ifd.init(&data, .little, 8);
        input.records = try dng.Ifd.init(&data, .little, 38);
        try std.testing.expectEqual(case.supported, if (losslessRecord(input)) |_| true else |_| false);
    }
}

pub fn checkHeader(input: Metadata) !void {
    _ = try strip(input);
    switch (input.codec) {
        .info => _ = try losslessRecord(input),
        .predictive => |record| {
            var curve: [16384]u16 = undefined;
            _ = try frame.predictor(record, input.white, input.records.order, input.area.h, &curve);
        },
        else => {},
    }
}

fn strip(input: Metadata) ![]const u8 {
    const raw = input.raw;
    if (raw.find(284) != null and !try raw.matches(284, &.{1})) return error.InvalidStrip;
    if (input.codec == .plain) {
        const rows = dng.word(try raw.read(278, 4, 1), raw.order);
        if (rows == 0) return error.InvalidStrip;
        const count: u32 = @intCast((input.area.h - 1) / rows + 1);
        const offsets = try raw.read(273, 4, count);
        const sizes = try raw.read(279, 4, count);
        const start = dng.word(offsets, raw.order);
        const pitch = if (input.white == 4095) input.area.w / 2 * 3 else input.area.w * 2;
        const length = pitch * input.area.h;
        if (raw.overlaps(start, length) or input.root.overlaps(start, length)) return error.InvalidStrip;
        // Every strip must describe the corresponding whole rows. Only
        // contiguous data can be decoded as a single span below.
        for (0..count) |i| {
            const y = i * rows;
            if (dng.word(offsets[4 * i ..], raw.order) != start + pitch * y or
                dng.word(sizes[4 * i ..], raw.order) != pitch * @min(rows, input.area.h - y)) return error.InvalidStrip;
        }
        return dng.region(raw.data, start, length);
    }
    const offset = dng.word(try raw.read(273, 4, 1), raw.order);
    const size = dng.word(try raw.read(279, 4, 1), raw.order);
    if (size == 0 or raw.overlaps(offset, size) or input.root.overlaps(offset, size)) return error.InvalidStrip;
    // NEFInfo stores a single terminal strip. A shorter span can still
    // meet the minimum bit count, but starts in the preview or ends early.
    if (input.codec == .info and @as(usize, offset) + size != raw.data.len) return error.InvalidStrip;
    const w = input.area.w;
    const h = input.area.h;
    switch (input.codec) {
        .packed12 => _ = try frame.packedPitch(12, raw.find(0xc7d5) != null, size, w, h),
        .packed14 => _ = try frame.packedPitch(14, true, size, w, h),
        .small => try checkSmall(size, w * h),
        .info, .predictive => if (size < w * h / 4) return error.InvalidStrip, // At least two prefix bits per site.
        .plain => unreachable,
    }
    if (raw.find(278) != null and dng.word(try raw.read(278, 4, 1), raw.order) < input.area.h) return error.InvalidStrip;
    return dng.region(raw.data, offset, size);
}

pub fn decodeStrip(input: Metadata, payload: []const u8, raw: []u16) !void {
    const area = input.area;
    if (raw.len != area.w * area.h) return error.InvalidDimensions;
    switch (input.codec) {
        .info => {
            const record = try input.records.read(14, 7, 52);
            if (!std.mem.startsWith(u8, record, "0100F0")) return error.UnsupportedNef;
            try frame.predictOrdered(payload, record[4..50], area.w, raw, input.white, .little, 0);
        },
        .small => return error.UnsupportedNef, // No mosaic.
        .plain => {
            if (input.white == 4095) {
                if (payload.len != raw.len / 2 * 3) return error.InvalidStrip;
                for (0..raw.len / 2) |i| {
                    const bits = std.mem.readInt(u24, payload[3 * i ..][0..3], .big);
                    raw[2 * i] = @intCast(bits >> 12);
                    raw[2 * i + 1] = @intCast(bits & 4095);
                }
            } else {
                if (payload.len != raw.len * 2) return error.InvalidStrip;
                for (raw, 0..) |*sample, i| {
                    sample.* = dng.short(payload[2 * i ..], .little);
                    if (sample.* > input.white) return error.InvalidSample;
                }
            }
        },
        .packed14 => try frame.packedRows(14, true, payload, area.w, raw),
        .packed12 => try frame.packedRows(12, input.raw.find(0xc7d5) != null, payload, area.w, raw),
        .predictive => |record| {
            const count = input.raw.read(278, 4, 1) catch null;
            const rows = if (count) |v| dng.word(v, input.raw.order) else area.h;
            try frame.predictOrdered(payload, record, area.w, raw, input.white, input.records.order, rows -| area.h);
        },
    }
}

fn chroma(a: u48, b: u48) f64 {
    return @as(f64, @floatFromInt((a & 4095) + (b & 4095))) * 0.5 - 2048;
}

fn checkSmall(size: usize, count: usize) !void {
    const expected = count * 3;
    if (size < expected or size - expected >= 6) return error.InvalidStrip;
}

fn smallFrame(payload: []const u8, width: usize, pixels: []Camera, neutral: [3]f64) !void {
    // Nikon RAW Size S stores two lumas and a shared Cb, Cr pair in
    // little-endian 12-bit codes. Interpolate only within the current row.
    if (width == 0 or width % 2 != 0 or pixels.len % width != 0) return error.InvalidStrip;
    try checkSmall(payload.len, pixels.len);
    for (0..pixels.len / 2) |i| {
        const pair = std.mem.readInt(u48, payload[6 * i ..][0..6], .little);
        const next = if ((i + 1) % (width / 2) == 0) pair else std.mem.readInt(u48, payload[6 * (i + 1) ..][0..6], .little);
        inline for (0..2) |j| {
            const y: f64 = @floatFromInt((pair >> (12 * j)) & 4095);
            const right = if (j == 0) pair else next;
            // The two chroma channels are unreliable above nominal white.
            const cb = if (y > 2047) 0 else chroma(pair >> 24, right >> 24);
            const cr = if (y > 2047) 0 else chroma(pair >> 36, right >> 36);
            // Approximate inverse of the in-camera tone curve. Remove
            // capture gains so the shared transform applies them once.
            // Full-range BT.601 chroma. The calibrated forward matrix
            // supplies the camera colour after the inverse tone curve.
            const rgb = [3]f64{ y + 1.402 * cr, y - 0.34414 * cb - 0.71414 * cr, y + 1.772 * cb };
            for (&pixels[2 * i + j], rgb, neutral) |*dst, code, white| {
                const level = std.math.clamp(code / 2047, 0, 1);
                dst.* = @intFromFloat(level * level * white * 65535 + 0.5);
            }
        }
    }
}

pub fn generalFrame(allocator: std.mem.Allocator, input: Metadata, noise: *?@import("raw_noise.zig").Model, iso: u32) ![]Camera {
    const n = @import("raw_noise.zig");
    const area = input.area;
    const payload = try strip(input);
    if (input.codec == .small) {
        const pixels = try allocator.alloc(Camera, area.w * area.h);
        errdefer allocator.free(pixels);
        try smallFrame(payload, area.w, pixels, input.neutral);
        return pixels;
    }
    const raw = try allocator.alloc(u16, area.w * area.h);
    defer allocator.free(raw);
    try decodeStrip(input, payload, raw);
    const full = try allocator.alloc(Camera, raw.len);
    defer allocator.free(full);
    const white = input.white;
    // A horizontal reflection of an even row turns GRBG into RGGB
    // and GBRG into BGGR. Restore sensor coordinates before projection.
    const colours = try input.raw.read(33422, 1, 4);
    const reflect = colours[0] == 1;
    const bggr = colours[0] == 2 or colours[1] == 2;
    if (reflect) for (0..area.h) |y| std.mem.reverse(u16, raw[y * area.w ..][0..area.w]);
    var neutral = input.neutral;
    if (bggr) std.mem.swap(f64, &neutral[0], &neutral[2]);
    try @import("bayer.zig").rggb(raw, area.w, area.h, full, neutral, input.black, white);
    noise.* = if (iso >= n.minimum_measured_iso) n.measure(raw, full, area.w, input.black, white) else n.estimate(raw, area.w, input.black, white);
    if (reflect) for (0..area.h) |y| std.mem.reverse(Camera, full[y * area.w ..][0..area.w]);
    if (bggr) for (full) |*pixel| {
        std.mem.swap(u16, &pixel[0], &pixel[2]);
    };
    const crop = try corrected(allocator, area, full, input.lens, input.vignette, .general);
    const bounds = area.active();
    if (bounds[2] == input.size[0] and bounds[3] == input.size[1]) return crop;
    defer allocator.free(crop);
    return resample(allocator, crop, bounds[2], bounds[3], input.size);
}

// Resample at pixel centres, extending the outer rows for non-square sites.
fn resample(allocator: std.mem.Allocator, src: []const Camera, w: usize, h: usize, size: [2]usize) ![]Camera {
    const dst = try allocator.alloc(Camera, size[0] * size[1]);
    const dx_scale = 2 * size[0];
    const dy_scale = 2 * size[1];
    const total = dx_scale * dy_scale;
    for (0..size[1]) |y| {
        const sy = (2 * y + 1) * h -| size[1];
        const y0 = sy / dy_scale;
        const y1 = @min(y0 + 1, h - 1);
        const dy = sy % dy_scale;
        for (0..size[0]) |x| {
            const sx = (2 * x + 1) * w - size[0];
            const x0 = sx / dx_scale;
            const x1 = @min(x0 + 1, w - 1);
            const dx = sx % dx_scale;
            inline for (0..3) |c| {
                const a = src[y0 * w + x0][c] * (dx_scale - dx) + src[y0 * w + x1][c] * dx;
                const b = src[y1 * w + x0][c] * (dx_scale - dx) + src[y1 * w + x1][c] * dx;
                dst[y * size[0] + x][c] = @intCast((a * (dy_scale - dy) + b * dy + total / 2) / total);
            }
        }
    }
    return dst;
}

pub fn cameraFrame(allocator: std.mem.Allocator, input: Metadata, directions: frame.DirectionMode, noise: ?*?@import("raw_noise.zig").Model, iso: u32) ![]Camera {
    const compression = try losslessRecord(input);
    const payload = try strip(input);
    const full = try frame.cameraFrame(allocator, input.area, payload, compression, input.neutral, directions, noise, iso);
    defer allocator.free(full);
    return corrected(allocator, input.area, full, input.lens, input.vignette, .lossless);
}

pub fn heCameraFrame(allocator: std.mem.Allocator, raw: []const u16, neutral: [3]f64, lens: Lens, vignette: [5]f64) ![]Camera {
    const full = try frame.fromMosaic(allocator, frame.Area.fx, raw, neutral, .local);
    defer allocator.free(full);
    return corrected(allocator, frame.Area.fx, full, lens, vignette, .he_star);
}

fn corrected(allocator: std.mem.Allocator, area: frame.Area, camera: []const Camera, lens: Lens, vignette: ?[5]f64, compression: warp.Compression) ![]Camera {
    if (camera.len != area.w * area.h) return error.InvalidDimensions;
    _, _, const width, const height = area.active();
    const crop = try allocator.alloc(Camera, width * height);
    errdefer allocator.free(crop);
    const Projection = struct {
        source: [*]const Camera,
        sensor: frame.Area,
        optics: Lens,
        shading: ?*const [5]f64,
        mode: warp.Compression,

        fn rows(self: *const @This(), dst: [*][3]f32, y: usize, n: usize) !void {
            const x, const first, _, _ = self.sensor.active();
            if (warp.warpRows(self.source, self.sensor.w, self.sensor.h, x, first, dst, y, n, &self.optics, self.shading, self.mode) != 0)
                return error.InvalidLensCorrection;
        }
    };
    const shading = if (vignette) |*v| v else null;
    const projection = Projection{ .source = camera.ptr, .sensor = area, .optics = lens, .shading = shading, .mode = compression };
    const project = @import("warp_probe.zig").correct;
    if (compression == .general) {
        project(allocator, crop, width, &projection, Projection.rows, quantize) catch |err| {
            if (err != error.InvalidLensCorrection) return err;
            // A bad projection must not leave a partially warped image.
            for (0..height) |y| {
                const start = (area.top + y) * area.w + area.left;
                @memcpy(crop[y * width ..][0..width], camera[start..][0..width]);
            }
        };
    } else try project(allocator, crop, width, &projection, Projection.rows, scaleWhite);
    return crop;
}

test "ZR white scaling rounds half to even and saturates after shading" {
    try std.testing.expectEqual(0, scaleWhite(-1.5));
    try std.testing.expectEqual(65535, scaleWhite(65600));
    try std.testing.expectEqual(7688, scaleWhite(7442));
    try std.testing.expectEqual(23062, scaleWhite(22326));
    try std.testing.expectEqual(15375, scaleWhite(14884));
    try std.testing.expectEqual(65535, scaleWhite(65535));
}

test "ZR controls require matched levels, gains and active even-power shading" {
    var info: [216]u8 = @splat(0);
    info[8] = 3;
    dng.field(&info, 10, .little, 6, 7, 116, 50);
    dng.field(&info, 22, .little, 9, 7, 36, 166);
    dng.field(&info, 34, .little, 10, 7, 14, 202);
    const v = info[50..166];
    @memcpy(v[0..6], "0100\x01\x01");
    dng.zrPair(v, 8, 88474, 4096);
    v[16] = 8;
    for ([_]i32{ 4, 0, -3, 0, 2, 0, 1, 0, 16 }, 0..) |n, i| dng.zrPair(v, 20 + 8 * i, n, 16);
    dng.zrPair(v, 96, 3, 8);
    @memcpy(info[202..206], "0100");
    for ([_]i32{ 10, 8, 5, 5 }, 0..) |gain, i| {
        dng.zrPair(&info, 166 + 8 * i, gain, 5);
        std.mem.writeInt(u16, info[206 + 2 * i ..][0..2], 1008, .little);
    }

    const records = try dng.Ifd.init(&info, .little, 8);
    const layout = dng.ZrLayout{ .root = records, .raw = records, .records = records, .lens = std.mem.zeroes(Lens) };
    const input = try metadata(layout);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 0.625 }, input.neutral);
    try std.testing.expectEqual([5]f64{ 1.0 / 16.0, 2.0 / 16.0, -3.0 / 16.0, 4.0 / 16.0, 3.0 / 8.0 }, input.vignette.?);
    try std.testing.expectError(error.InvalidDimensions, corrected(std.testing.allocator, frame.Area.fx, &.{}, input.lens, input.vignette, .lossless));

    v[4] = 2;
    try std.testing.expectError(error.UnsupportedNef, vignetteInfo(records));
    dng.zrPair(v, 96, 0, 1);
    try std.testing.expect((try metadata(layout)).vignette == null);
    v[4] = 1;
    try std.testing.expectError(error.UnsupportedNef, vignetteInfo(records));
    dng.zrPair(v, 96, 3, 8);

    // Unknown gains and black levels cannot use the calibrated path.
    for ([_]usize{ 190, 212 }) |offset| {
        info[offset] ^= 1;
        try std.testing.expectError(error.DamagedFile, metadata(layout));
        info[offset] ^= 1;
    }
    for ([_]usize{ 54, 66, 78, 94, 110, 126, 134 }) |offset| {
        info[offset] ^= 1;
        const fallback = try metadata(layout);
        try std.testing.expect(fallback.vignette == null);
        info[offset] ^= 1;
    }
    dng.zrPair(v, 96, 9, 8);
    try std.testing.expectError(error.UnsupportedNef, vignetteInfo(records));
    dng.zrPair(v, 96, 1, 0);
    try std.testing.expectError(error.InvalidWarp, vignetteInfo(records));
    dng.zrPair(v, 96, 3, 8);
    info[18] = 49;
    try std.testing.expectError(error.DamagedFile, metadata(layout));
    info[18] = 50;
    info[30] = 49;
    try std.testing.expectError(error.DamagedFile, metadata(layout));
}

test "NEF small pairs share chroma across columns only and undo capture gains once" {
    var samples: [8]Camera = undefined;
    var encoded: [24]u8 = undefined;
    for ([_]u16{ 2048, 2148, 2048, 2048 }, 0..) |cr, i| {
        const pair: u48 = 1024 | (1024 << 12) | (2048 << 24) | (@as(u48, cr) << 36);
        std.mem.writeInt(u48, encoded[i * 6 ..][0..6], pair, .little);
    }
    const white = [3]f64{ 0.5, 1, 0.75 };
    try smallFrame(&encoded, 4, &samples, white);
    try std.testing.expectEqual(samples[0], samples[4]);
    try std.testing.expectEqual(samples[2], samples[3]);
    // A 100-code Cr offset raises red by 140.2 before linearisation.
    const red = @sqrt(@as(f64, @floatFromInt(samples[2][0])) / (65535 * white[0])) * 2047;
    try std.testing.expectApproxEqAbs(1164.2, red, 0.1);
    try std.testing.expect(samples[0][0] < samples[1][0] and samples[1][0] < samples[2][0]);
    try std.testing.expect(samples[0][1] > samples[2][1]);
    try std.testing.expectEqual(samples[0][2], samples[2][2]);
    try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(samples[0][1])), @as(f64, @floatFromInt(samples[0][0])) * 2, 1);
    try std.testing.expectError(error.InvalidStrip, smallFrame(encoded[0..23], 4, &samples, white));
    try std.testing.expectError(error.InvalidStrip, smallFrame(&encoded, 2, samples[0..4], white));
}

test "NEF plain strips cover all rows once including a short last strip" {
    var data: [122]u8 = @splat(0);
    data[8] = 5;
    dng.field(&data, 10, .little, 259, 3, 1, 1);
    dng.field(&data, 22, .little, 273, 4, 2, 80);
    dng.field(&data, 34, .little, 278, 4, 1, 3);
    dng.field(&data, 46, .little, 279, 4, 2, 88);
    dng.field(&data, 58, .little, 284, 3, 1, 1);
    data[80] = 106;
    data[84] = 118;
    data[88] = 12;
    data[92] = 4;
    var input: Metadata = undefined;
    input.area = .{ .w = 2, .h = 4, .top = 0, .left = 0 };
    input.white = 16383;
    input.codec = .plain;
    input.raw = try dng.Ifd.init(&data, .little, 8);
    input.root = input.raw;
    try std.testing.expectEqual(16, (try strip(input)).len);
    data[84] -= 1;
    try std.testing.expectError(error.InvalidStrip, strip(input));
    data[84] += 1;
    data[92] -= 1;
    try std.testing.expectError(error.InvalidStrip, strip(input));
}

test "NEF older colour record keeps the as-shot gains when the rational tag is absent" {
    var data: [168]u8 = @splat(0);
    data[9] = 1;
    dng.field(&data, 10, .big, 0x97, 7, 140, 28);
    @memcpy(data[28..32], "0103");
    data[48..56].* = .{ 2, 0, 1, 0, 1, 128, 1, 0 };
    const maker = try dng.Ifd.init(&data, .big, 8);
    try std.testing.expectEqual([3]f64{ 0.5, 1, 2.0 / 3.0 }, try asShot(maker, false));
    data[50] = 0;
    try std.testing.expectError(error.UnsupportedNef, asShot(maker, false));
}

test "NEF older raster has the same active crop without a model name" {
    var data: [14]u8 = @splat(0);
    const empty = try dng.Ifd.init(&data, .little, 8);
    try std.testing.expectEqual([4]usize{ 32, 10, 4288, 2848 }, (try olderArea(empty, 4352, 2868)).active());
    try std.testing.expectEqual([4]usize{ 0, 0, 4352, 2870 }, (try olderArea(empty, 4352, 2870)).active());
}

test "NEF strip refuses impossible lengths before opening an embedded preview" {
    var data: [80]u8 = @splat(0);
    data[8] = 2;
    dng.field(&data, 10, .little, 273, 4, 1, 48);
    dng.field(&data, 22, .little, 279, 4, 1, 0);
    var input: Metadata = undefined;
    input.raw = try dng.Ifd.init(&data, .little, 8);
    input.root = input.raw;
    input.area = .{ .w = 4, .h = 2, .top = 0, .left = 0 };
    input.codec = .packed14;
    try std.testing.expectError(error.InvalidStrip, strip(input));
    data[30] = 31;
    try std.testing.expectError(error.InvalidStrip, strip(input));
    data[30] = 32;
    try std.testing.expectEqual(32, (try strip(input)).len);
    input.codec = .small;
    try std.testing.expectError(error.InvalidStrip, strip(input));
}
