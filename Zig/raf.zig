//! Offline reference only. The RAF directory and TIFF strip use different
//! byte orders and offset origins. No camera name participates in either.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const Rotation = @import("raw_rotation.zig").Rotation;
const stripes = @import("raf_stripes.zig");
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
        const jpeg = try block(data, 84);
        const meta = try block(data, 92);
        const section = try block(data, 100);
        const root = try tiff.Ifd.root(section);
        const sub = root.find(0xf000) orelse return invalid;
        if (root.order != .little or tiff.short(sub[2..], .little) != 13 or tiff.word(sub[4..], .little) != 1) return invalid;
        var raw = try tiff.Ifd.init(section, .little, tiff.word(sub[8..], .little));
        const offset = try long(raw, 0xf007);
        const bytes = try tiff.region(section, offset, try long(raw, 0xf008));
        if (offset < raw.offset + 6 + raw.rows.len * 12) return invalid;
        raw.data = section[0..offset];
        const w: usize = try long(raw, 0xf001);
        const h: usize = try long(raw, 0xf002);
        const bits = try long(raw, 0xf003);
        if (w < 6 or h < 6 or w > 20000 or h > 20000 or w * h > 100_000_000) return invalid;
        const mode: Mode = switch (tiff.word(data[108..], .big)) {
            0 => if (bits == 14 and bytes.len == w * h * 2) .words else if (bits == 12 and w % 2 == 0 and bytes.len == w * h / 2 * 3) .packed12 else return invalid,
            2 => if (bits == 14) .lossless else return invalid,
            3 => if (bits == 14) .lossy else return invalid,
            else => return invalid,
        };
        return .{ .metadata = meta, .jpeg = jpeg, .raw = raw, .bytes = bytes, .width = w, .height = h, .mode = mode };
    }

    pub fn unpack(file: Container, cfa: [36]u8, out: []u16) !void {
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
            .lossless, .lossy => try stripes.decode(src, file.mode == .lossy, file.width, file.height, cfa, out),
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
    raw_bias: ?f64,
    baseline: f64,

    pub fn read(file: Container) !Sensor {
        const meta = file.metadata;
        if (meta.len < 4) return invalid;
        var tags: [4]?[]const u8 = @splat(null);
        var bias: ?f64 = null;
        var at: usize = 4;
        for (0..tiff.word(meta, .big)) |_| {
            if (meta.len - at < 4) return invalid;
            const tag = tiff.short(meta[at..], .big);
            const len = tiff.short(meta[at + 2 ..], .big);
            const value = try tiff.region(meta, at + 4, len);
            at += 4 + @as(usize, len);
            const index: usize = switch (tag) {
                0x100 => 0,
                0x110 => 1,
                0x111 => 2,
                0x131 => 3,
                0x117 => {
                    if (!std.mem.allEqual(u8, value, 0)) return error.UnsupportedZoom;
                    continue;
                },
                0x9650 => {
                    if (bias != null or len != 4) return invalid;
                    const denom = tiff.short(value[2..], .big);
                    if (denom == 0) return invalid;
                    bias = @as(f64, @floatFromInt(std.mem.readInt(i16, value[0..2], .big))) / @as(f64, @floatFromInt(denom));
                    continue;
                },
                else => continue,
            };
            if (tags[index] != null or len != @as(usize, if (index == 3) 36 else 4)) return invalid;
            tags[index] = value;
        }
        for (tags) |tag| if (tag == null) return invalid;
        if (tiff.short(tags[0].?, .big) != file.height or tiff.short(tags[0].?[2..], .big) != file.width) return invalid;
        const top: usize = tiff.short(tags[1].?, .big);
        const left: usize = tiff.short(tags[1].?[2..], .big);
        const h = tiff.short(tags[2].?, .big);
        const w = tiff.short(tags[2].?[2..], .big);
        if (w < 6 or h < 6 or left + w > file.width or top + h > file.height) return invalid;
        var cfa: [36]u8 = undefined;
        var counts = [3]u8{ 0, 0, 0 };
        for (&cfa, 0..) |*v, i| {
            v.* = tags[3].?[35 - i];
            if (v.* > 2) return invalid;
            counts[v.*] += 1;
        }
        if (!std.mem.eql(u8, &counts, &.{ 8, 20, 8 })) return invalid;
        const levels = try file.raw.read(0xf00a, 4, 36);
        const black = tiff.word(levels, .little);
        const white: u16 = if (file.mode == .packed12) 4095 else 16383;
        if (black >= white) return invalid;
        for (1..36) |i| if (tiff.word(levels[i * 4 ..], .little) != black) return error.NonUniformBlack;
        const wb = try file.raw.read(0xf00e, 4, 3);
        const green: f64 = @floatFromInt(tiff.word(wb, .little));
        const red: f64 = @floatFromInt(tiff.word(wb[4..], .little));
        const blue: f64 = @floatFromInt(tiff.word(wb[8..], .little));
        if (@min(red, green, blue) <= 0) return invalid;
        const jpeg = file.jpeg;
        if (jpeg.len < 12 or !std.mem.startsWith(u8, jpeg, "\xff\xd8\xff\xe1") or !std.mem.eql(u8, jpeg[6..12], "Exif\x00\x00")) return invalid;
        const length = tiff.short(jpeg[4..], .big);
        if (length < 16 or length > jpeg.len - 4) return invalid;
        const exif = try tiff.Ifd.root(jpeg[12..][0 .. length - 8]);
        const offset = try long(exif, 34665);
        const photo = try tiff.Ifd.init(exif.data, exif.order, offset);
        return .{ .width = w, .height = h, .left = left, .top = top, .cfa = cfa, .neutral = .{ green / red, 1, green / blue }, .black = @intCast(black), .white = white, .iso = try tiff.exifSensitivity(photo), .rotation = try Rotation.fromRoot(exif), .raw_bias = bias, .baseline = exposure(photo) };
    }
};

// ExifTool FujiFilm tags. A MakerNote is optional and has its own
// little-endian directory, including a version at tag zero.
fn exposure(photo: tiff.Ifd) f64 {
    const entry = photo.find(37500) orelse return 0;
    const note = photo.read(37500, 7, tiff.word(entry[4..], photo.order)) catch return 0;
    if (note.len < 12 or !std.mem.startsWith(u8, note, "FUJIFILM")) return 0;
    const rows = tiff.entries(note, .little, tiff.word(note[8..], .little)) catch return 0;
    return development(rows);
}

fn development(rows: []const [12]u8) f64 {
    var range: ?u16 = null;
    var priority: ?u16 = null;
    for (rows) |*row| {
        const field = switch (tiff.short(row, .little)) {
            0x1403, 0x140b => &range, // DevelopmentDynamicRange, AutoDynamicRange
            0x1444, 0x1445 => &priority, // D-Range Priority strength
            else => continue,
        };
        if (field.* != null or tiff.short(row[2..], .little) != 3 or tiff.word(row[4..], .little) != 1) return 0;
        field.* = tiff.short(row[8..], .little);
    }
    // The range actually used takes precedence. Never add both gains.
    if (range) |percent| return switch (percent) {
        200 => 1,
        400 => 2,
        else => 0,
    };
    return switch (priority orelse 0) {
        1 => 1,
        2 => 2,
        else => 0,
    };
}

test "RAF development restores only the recorded dynamic range stops" {
    const expect = std.testing.expectEqual;
    try expect(0.0, development(&.{}));
    var row = [12]u8{ 3, 0x14, 3, 0, 1, 0, 0, 0, 100, 0, 0, 0 };
    try expect(0.0, development(&.{row}));
    std.mem.writeInt(u16, row[8..10], 400, .little);
    try expect(2.0, development(&.{row}));
    row[0] = 0x0b;
    std.mem.writeInt(u16, row[8..10], 200, .little);
    try expect(1.0, development(&.{row}));
    const auto = row;
    row[0] = 0x45;
    row[8] = 1;
    try expect(1.0, development(&.{row}));
    row[0] = 0x44;
    row[8] = 2;
    try expect(2.0, development(&.{row}));
    try expect(1.0, development(&.{ row, auto }));
    try expect(0.0, development(&.{ row, row }));
    row[8] = 3;
    try expect(0.0, development(&.{row}));
}
