//! The RAF directory and TIFF strip use different
//! byte orders and offset origins. No camera name participates in either.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const Rotation = @import("raw_rotation.zig").Rotation;
const xtrans = @import("xtrans.zig");
const pages = @import("pages.zig");
const stripes = @import("raf_stripes.zig");
const lens = @import("raf_lens.zig");
const invalid = error.InvalidRaf;

fn block(data: []const u8, at: usize) ![]const u8 {
    const pos = tiff.word(data[at..], .big);
    if (pos < 112) return invalid;
    return tiff.region(data, pos, tiff.word(data[at + 4 ..], .big));
}

fn long(raw: tiff.Ifd, tag: u16) !u32 {
    return tiff.word(try raw.read(tag, 4, 1), raw.order);
}

pub const Mode = enum { words, packed12, lossless, lossy };
pub const Container = struct {
    metadata: []const u8,
    jpeg: []const u8,
    raw: tiff.Ifd,
    bytes: []const u8,
    width: usize,
    height: usize,
    mode: Mode,

    pub fn read(data: []const u8) !Container {
        if (data.len < 112 or !std.mem.startsWith(u8, data, "FUJIFILMCCD-RAW ")) return invalid;
        const jpeg = if (tiff.word(data[84..], .big) == 0 and tiff.word(data[88..], .big) == 0) &.{} else try block(data, 84);
        if (tiff.word(data[84..], .big) != 0 and !std.mem.endsWith(u8, jpeg, "\xff\xd9")) return error.DamagedFile;
        const meta = try block(data, 92);
        const section = try block(data, 100);
        const root = try tiff.Ifd.root(section);
        const sub = root.find(0xf000) orelse return invalid;
        if (root.order != .little or tiff.short(sub[2..], .little) != 13 or tiff.word(sub[4..], .little) != 1) return invalid;
        var raw = try tiff.Ifd.init(section, .little, tiff.word(sub[8..], .little));
        const offset = try long(raw, 0xf007);
        const bytes = try tiff.region(section, offset, try long(raw, 0xf008));
        if (offset < raw.offset + 6 + raw.rows.len * 12 or bytes.len != section.len - offset) return error.DamagedFile;
        raw.data = section[0..offset];
        const w: usize = try long(raw, 0xf001);
        const h: usize = try long(raw, 0xf002);
        const bits = try long(raw, 0xf003);
        if (w < 6 or h < 6 or w > 20000 or h > 20000 or w * h > 100_000_000) return invalid;
        const mode: Mode = switch (tiff.word(data[108..], .big)) {
            0 => if (bits == 14 and bytes.len >= w * h * 2) .words else if (bits == 12 and w % 2 == 0 and bytes.len >= w * h / 2 * 3) .packed12 else return invalid,
            2 => if (bits == 14) .lossless else return invalid,
            3 => if (bits == 14) .lossy else return invalid,
            else => return error.UnsupportedRaf,
        };
        return .{ .metadata = meta, .jpeg = jpeg, .raw = raw, .bytes = bytes, .width = w, .height = h, .mode = mode };
    }

    pub fn unpack(file: Container, layout: ?*const stripes.Layout, out: []u16) !void {
        if (out.len != file.width * file.height) return invalid;
        const src = file.bytes;
        switch (file.mode) {
            .words => for (out, 0..) |*v, i| {
                v.* = tiff.short(src[i * 2 ..], .little);
                if (v.* > 16383) return invalid;
            },
            .packed12 => for (0..out.len / 2) |i| {
                const pair = std.mem.readInt(u24, src[3 * i ..][0..3], .little);
                out[i * 2] = @intCast(pair & 4095);
                out[i * 2 + 1] = @intCast(pair >> 12);
            },
            .lossless, .lossy => try (layout orelse return invalid).decode(out),
        }
    }
};

pub const Sensor = struct {
    top: usize,
    left: usize,
    width: usize,
    height: usize,
    cfa: [36]u8,
    black: u16,
    white: u16,
    neutral: [3]f64,
    iso: u32,
    rotation: Rotation,
    baseline: f64,
    layout: ?stripes.Layout = null,
    estimated_white: bool = false,

    pub fn cameraFrame(sensor: Sensor, alloc: std.mem.Allocator, file: Container) ![]xtrans.Pixel {
        const w = sensor.width;
        const h = sensor.height;
        const p = lens.distortion(file.raw, w, h) orelse return sensor.reconstruct(alloc, file);
        // Keep actual sensor neighbours for the shared four-tap filter.
        const border = 3;
        if (sensor.left < border or sensor.top < border or sensor.left + w + border > file.width or sensor.top + h + border > file.height) return sensor.reconstruct(alloc, file);
        var outer = sensor;
        outer.left -= border;
        outer.top -= border;
        outer.width += 2 * border;
        outer.height += 2 * border;
        const source = try outer.reconstruct(alloc, file);
        defer pages.discard(alloc, source);
        const out = try pages.buffer(alloc, xtrans.Pixel, w * h);
        errdefer pages.discard(alloc, out);
        try @import("warp_probe.zig").cameraCrop(alloc, source, out, w, .{
            .width = outer.width,
            .height = outer.height,
            .stride = outer.width,
            .left = border,
            .top = border,
            .cx = @as(f64, @floatFromInt(outer.width - 1)) / 2,
            .cy = @as(f64, @floatFromInt(outer.height - 1)) / 2,
            .radius = @sqrt(@as(f64, @floatFromInt(w * w + h * h))) / 2,
            .planes = @splat(p),
        });
        return out;
    }

    fn reconstruct(sensor: Sensor, alloc: std.mem.Allocator, file: Container) ![]xtrans.Pixel {
        const raw = try pages.buffer(alloc, u16, file.width * file.height);
        defer pages.discard(alloc, raw);
        try file.unpack(if (sensor.layout) |*layout| layout else null, raw);
        // Compact towards the start of the same allocation after decoding.
        const w = sensor.width;
        for (0..sensor.height) |y| {
            const from = (sensor.top + y) * file.width + sensor.left;
            @memmove(raw[y * w ..][0..w], raw[from..][0..w]);
        }
        const n = w * sensor.height;
        var frame = xtrans.Frame{
            .raw = raw[0..n],
            .lateral = lens.lateral(file.raw),
            .transmission = lens.transmission(file.raw),
            .width = w,
            .height = sensor.height,
            .black = sensor.black,
            .white = sensor.white,
            .neutral = .{ @floatCast(sensor.neutral[0]), 1, @floatCast(sensor.neutral[2]) },
            .cfa = undefined,
        };
        for (&frame.cfa, 0..) |*v, i| {
            v.* = sensor.cfa[(sensor.top + i / 6) % 6 * 6 + (sensor.left + i % 6) % 6];
        }
        if (frame.lateral) |*correction| lens.refine(frame, correction);
        const pixels = try pages.buffer(alloc, xtrans.Pixel, n);
        errdefer pages.discard(alloc, pixels);
        try frame.reconstruct(alloc, pixels);
        return pixels;
    }

    pub fn read(file: Container) !Sensor {
        const meta = file.metadata;
        if (meta.len < 4) return invalid;
        var origin: ?[]const u8 = null;
        var size: ?[]const u8 = null;
        var pattern: ?[]const u8 = null;
        var full: ?[]const u8 = null;
        var at: usize = 4;
        for (0..tiff.word(meta, .big)) |_| {
            if (meta.len - at < 4) return error.DamagedFile;
            const tag = tiff.short(meta[at..], .big);
            const len = tiff.short(meta[at + 2 ..], .big);
            const value = try tiff.region(meta, at + 4, len);
            at += 4 + @as(usize, len);
            switch (tag) {
                0x100 => if (len != 4 or tiff.short(value, .big) != file.height or tiff.short(value[2..], .big) != file.width)
                    return error.DamagedFile,
                0x110 => origin = if (origin == null) value else &.{},
                0x111 => size = if (size == null) value else &.{},
                0x112 => full = value,
                0x131 => {
                    if (pattern != null or len != 36) return invalid;
                    pattern = value;
                },
                else => {},
            }
        }
        if (at != meta.len) return error.DamagedFile;
        const sites = pattern orelse return error.UnsupportedRaf;
        var cfa: [36]u8 = undefined;
        for (&cfa, 0..) |*v, i| v.* = sites[35 - i];
        if (!xtrans.validPattern(cfa)) return invalid;

        const white: u16 = if (file.mode == .packed12) 4095 else 16383;
        try lens.checkHeader(file.raw);
        const neutral = try tiff.cameraSetting(balance(file.raw));
        var sensor = Sensor{
            .width = file.width,
            .height = file.height,
            .left = 0,
            .top = 0,
            .cfa = cfa,
            .layout = switch (file.mode) {
                .lossless, .lossy => try stripes.layout(file.bytes, file.mode == .lossy, file.width, file.height, cfa),
                else => null,
            },
            .black = try tiff.cameraSetting(pedestal(file.raw, white)) orelse 0,
            .white = white,
            .neutral = neutral orelse @splat(1),
            .estimated_white = neutral == null,
            .iso = 0,
            .rotation = .none,
            .baseline = 0,
        };
        if ((origin != null and origin.?.len != 4) or (size != null and size.?.len != 4)) return error.DamagedFile;
        if (origin != null and size != null) {
            try sensor.crop(origin.?, size.?);
            if (full) |dimensions| {
                // The full active rectangle is vertically centred to
                // within a six-row filter repeat. Side borders need not match.
                const bottom = file.height - sensor.height - sensor.top;
                if (@max(sensor.top, bottom) - @min(sensor.top, bottom) >= 6) return error.DamagedFile;
                if (dimensions.len != 4 or sensor.width != tiff.short(dimensions, .big) or
                    sensor.height != tiff.short(dimensions[2..], .big)) return error.DamagedFile;
            }
        }
        try sensor.settings(file.jpeg);
        return sensor;
    }

    fn crop(sensor: *Sensor, origin: []const u8, size: []const u8) !void {
        const top: usize = tiff.short(origin, .big);
        const left: usize = tiff.short(origin[2..], .big);
        const h = tiff.short(size, .big);
        const w = tiff.short(size[2..], .big);
        if (w < 6 or h < 6 or left + w > sensor.width or top + h > sensor.height) return error.DamagedFile;
        sensor.left = left;
        sensor.top = top;
        sensor.width = w;
        sensor.height = h;
    }

    fn pedestal(raw: tiff.Ifd, white: u16) !u16 {
        const levels = try raw.read(0xf00a, 4, 36);
        const level = tiff.word(levels, .little);
        if (level == 0 or level >= white) return invalid;
        for (1..36) |i| if (tiff.word(levels[i * 4 ..], .little) != level) return invalid;
        return @intCast(level);
    }

    fn balance(raw: tiff.Ifd) ![3]f64 {
        const wb = try raw.read(0xf00e, 4, 3);
        // The first word is the gain unit shared with the automatic
        // balance record. Red and blue may differ for a manual setting.
        if (try tiff.cameraSetting(raw.read(0xf00d, 4, 3))) |auto| {
            if (tiff.word(wb, .little) != tiff.word(auto, .little)) return invalid;
        }
        const green: f64 = @floatFromInt(tiff.word(wb, .little));
        const red: f64 = @floatFromInt(tiff.word(wb[4..], .little));
        const blue: f64 = @floatFromInt(tiff.word(wb[8..], .little));
        if (@min(red, green, blue) <= 0 or @max(red, green, blue) > 65535) return invalid;
        for ([_]f64{ green / red, green / blue }) |v| if (v < 0.0625 or v > 2) return invalid;
        return .{ green / red, 1, green / blue };
    }

    fn settings(sensor: *Sensor, jpeg: []const u8) !void {
        if (jpeg.len == 0) return;
        if (!std.mem.startsWith(u8, jpeg, "\xff\xd8")) return error.DamagedFile;
        if (jpeg.len < 12 or !std.mem.startsWith(u8, jpeg, "\xff\xd8\xff\xe1") or !std.mem.eql(u8, jpeg[6..12], "Exif\x00\x00")) return;
        const length = tiff.short(jpeg[4..], .big);
        if (length < 16 or length > jpeg.len - 4) return error.DamagedFile;
        const exif = try tiff.Ifd.root(jpeg[12..][0 .. length - 8]);
        sensor.rotation = try tiff.cameraSetting(Rotation.fromRoot(exif)) orelse .none;
        const offset = try tiff.cameraSetting(long(exif, 34665)) orelse return;
        if (offset < exif.offset + 6 + 12 * exif.rows.len) return error.DamagedFile;
        const photo = try tiff.Ifd.init(exif.data, exif.order, offset);
        if (photo.rows.len == 0) return error.DamagedFile;
        sensor.iso = try tiff.cameraIso(photo);
        sensor.baseline = try exposure(photo);
    }
};

// ExifTool FujiFilm tags. A MakerNote is optional and has its own
// little-endian directory, including a version at tag zero.
fn exposure(photo: tiff.Ifd) !f64 {
    const entry = photo.find(37500) orelse return 0;
    const note = try photo.read(37500, 7, tiff.word(entry[4..], photo.order));
    if (note.len < 12 or !std.mem.startsWith(u8, note, "FUJIFILM")) return error.DamagedFile;
    const rows = try tiff.entries(note, .little, tiff.word(note[8..], .little));
    return development(rows);
}

fn development(rows: []const [12]u8) !f64 {
    var range: ?u16 = null;
    var priority: ?u16 = null;
    for (rows) |*row| {
        const field = switch (tiff.short(row, .little)) {
            0x1403, 0x140b => &range, // DevelopmentDynamicRange, AutoDynamicRange
            0x1444, 0x1445 => &priority, // D-Range Priority strength
            else => continue,
        };
        if (field.* != null or tiff.short(row[2..], .little) != 3 or tiff.word(row[4..], .little) != 1) return error.DamagedFile;
        field.* = tiff.short(row[8..], .little);
    }
    // The range actually used takes precedence. Never add both gains.
    if (range) |percent| return switch (percent) {
        200 => 1,
        400 => 2,
        100 => 0,
        else => error.DamagedFile,
    };
    return switch (priority orelse 0) {
        1 => 1,
        2 => 2,
        0 => 0,
        else => error.DamagedFile,
    };
}

test "RAF development restores only the recorded dynamic range stops" {
    const expect = std.testing.expectEqual;
    try expect(0.0, try development(&.{}));
    var row = [12]u8{ 3, 0x14, 3, 0, 1, 0, 0, 0, 100, 0, 0, 0 };
    try expect(0.0, try development(&.{row}));
    std.mem.writeInt(u16, row[8..10], 400, .little);
    try expect(2.0, try development(&.{row}));
    row[0] = 0x0b;
    std.mem.writeInt(u16, row[8..10], 200, .little);
    try expect(1.0, try development(&.{row}));
    const auto = row;
    row[0] = 0x45;
    row[8] = 1;
    try expect(1.0, try development(&.{row}));
    row[0] = 0x44;
    row[8] = 2;
    try expect(2.0, try development(&.{row}));
    try expect(1.0, try development(&.{ row, auto }));
    try std.testing.expectError(error.DamagedFile, development(&.{ row, row }));
    row[8] = 3;
    try std.testing.expectError(error.DamagedFile, development(&.{row}));
}

test "RAF rejects a damaged trim or colour record and permits a missing one" {
    var meta = [_]u8{ 0, 0, 0, 3, 1, 16, 0, 4, 0, 0, 0, 1, 1, 17, 0, 4, 0, 6, 0, 6, 1, 49, 0, 36 } ++ [_]u8{
        1, 0, 1, 1, 2, 1, 2, 1, 2, 0, 1, 0, 1, 0, 1, 1, 2, 1,
        1, 2, 1, 1, 0, 1, 0, 1, 0, 2, 1, 2, 1, 2, 1, 1, 0, 1,
    };
    const file = Container{
        .metadata = &meta,
        .jpeg = &.{},
        .raw = .{ .data = &.{}, .order = .little, .rows = &.{} },
        .bytes = &.{},
        .width = 6,
        .height = 6,
        .mode = .words,
    };
    try std.testing.expectError(error.DamagedFile, Sensor.read(file));
    meta[11] = 0;
    var rows: [1][12]u8 = undefined;
    var bad = file;
    bad.raw = .{ .data = &@as([200]u8, @splat(0)), .order = .little, .offset = 24, .rows = &rows };
    for ([_]u16{ 0xf00a, 0xf00e }, [_]u32{ 36, 3 }) |tag, count| {
        for ([_]u32{ 0, 48, 0xffffffff }) |offset| {
            tiff.field(&rows[0], 0, .little, tag, 4, count, offset);
            try std.testing.expectError(error.DamagedFile, Sensor.read(bad));
        }
    }
    const sensor = try Sensor.read(file);
    try std.testing.expect(sensor.estimated_white);
    try std.testing.expectEqual(0, sensor.left);
    try std.testing.expectEqual(6, sensor.width);
    try std.testing.expectEqual(0, sensor.baseline);
    try std.testing.expectEqual([3]f64{ 1, 1, 1 }, sensor.neutral);
    // A complete TIFF strip can still declare a stripe beyond its end.
    var compressed = file;
    compressed.mode = .lossless;
    var strip: [48]u8 = @splat(0);
    strip[0..16].* = .{ 'I', 'S', 1, 16, 14, 0, 6, 3, 0, 0, 6, 3, 0, 1, 0, 1 };
    strip[19] = 17;
    compressed.bytes = &strip;
    try std.testing.expectError(error.InvalidStripe, Sensor.read(compressed));
    strip[19] = 16;
    _ = try Sensor.read(compressed);
    strip[19] = 0;
    try std.testing.expectError(error.InvalidStripe, Sensor.read(compressed));
    // Swapping a green and a red leaves the totals unchanged.
    std.mem.swap(u8, &meta[24], &meta[25]);
    try std.testing.expectError(invalid, Sensor.read(file));
    std.mem.swap(u8, &meta[24], &meta[25]);
    meta[24] = 3;
    try std.testing.expectError(invalid, Sensor.read(file));
}

test "RAF lateral correction moves red and blue in opposite directions on a ramp" {
    const w = 192;
    const h = 96;
    var strip: [2 * w * h]u8 = undefined;
    for (0..w * h) |i| std.mem.writeInt(u16, strip[2 * i ..][0..2], @intCast(80 * (i % w)), .little);
    var data: [32 + 29 * 8]u8 = @splat(0);
    data[8..22].* = .{ 1, 0, 15, 240, 10, 0, 29, 0, 0, 0, 32, 0, 0, 0 };
    const entries = data[32..];
    for (0..29) |i| {
        const n: i32 = switch (i) {
            0, 28 => 108,
            1...9 => @intFromFloat(@round(1000 * @sqrt(@as(f64, @floatFromInt(i)) / 8))),
            10...18 => -3,
            else => 3,
        };
        std.mem.writeInt(i32, entries[8 * i ..][0..4], n, .little);
        std.mem.writeInt(i32, entries[8 * i + 4 ..][0..4], if (i == 0 or i == 28) 9 else 1000, .little);
    }
    const file = Container{ .metadata = &.{}, .jpeg = &.{}, .raw = try tiff.Ifd.init(&data, .little, 8), .bytes = &strip, .width = w, .height = h, .mode = .words };
    const sensor = Sensor{ .left = 8, .top = 8, .width = w - 16, .height = h - 16, .cfa = .{
        1, 1, 0, 1, 1, 2, 1, 1, 2, 1, 1, 0, 2, 0, 1, 0, 2, 1,
        1, 1, 2, 1, 1, 0, 1, 1, 0, 1, 1, 2, 0, 2, 1, 2, 0, 1,
    }, .black = 0, .white = 16383, .neutral = @splat(1), .iso = 100, .rotation = .none, .baseline = 0 };
    const a = std.testing.allocator;
    const pixels = try sensor.cameraFrame(a, file);
    defer pages.discard(a, pixels);
    const p = pixels[40 * sensor.width + 150];
    try std.testing.expect(p[0] + 32 < p[1] and p[1] + 32 < p[2]);
    // A bad offset, denominator, radius or repeated header invalidates
    // the whole optional record, never just one colour.
    for ([_]usize{ 18, 32 + 8 + 4, 32 + 8 * 7, 32 + 8 * 28, 32 + 8 * 19 + 4 }) |at| {
        const saved = data[at..][0..4].*;
        @memset(data[at..][0..4], 0);
        try std.testing.expect(lens.lateral(file.raw) == null);
        data[at..][0..4].* = saved;
    }
    std.mem.writeInt(i32, entries[80..84], std.math.maxInt(i32), .little);
    try std.testing.expect(lens.lateral(file.raw) == null);
}
