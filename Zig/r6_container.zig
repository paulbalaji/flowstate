//! Borrowed slices from a Canon CR3 still. The optional Dual Pixel track is not a second exposure.
//! Container only. Check camera identity and decode the sensor stream separately.
const std = @import("std");
const Bytes = []const u8;
const invalid = error.InvalidContainer;
pub const Layout = struct {
    sensor_width: u16,
    masked: u16,
    sensor_height: u16,
    left: u16,
    top: u16,
    width: u16,
    height: u16,
};

pub const Container = struct {
    layout: Layout,
    compressed: bool,
    tiles: usize,
    grid: bool,
    cmt1: Bytes,
    cmt2: Bytes,
    cmt3: Bytes,
    color: Bytes,
    lens: Bytes,
    corrections: Bytes,
    raw: Bytes,
};

fn le16(p: Bytes) u16 {
    return std.mem.readInt(u16, p[0..2], .little);
}
fn le32(p: Bytes) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}
fn be32(p: Bytes) u32 {
    return std.mem.readInt(u32, p[0..4], .big);
}
fn be64(p: Bytes) u64 {
    return std.mem.readInt(u64, p[0..8], .big);
}
fn slice(p: Bytes, start: usize, n: usize) !Bytes {
    if (start > p.len or n > p.len - start) return invalid;
    return p[start..][0..n];
}

// Maker directories are unsorted and omit the TIFF next-IFD pointer.
pub fn field(tiff: Bytes, tag: u16, kind: u16, count: u32) !Bytes {
    if (tiff.len < 10 or !std.mem.startsWith(u8, tiff, "II*\x00\x08\x00\x00\x00")) return invalid;
    return try optionalField(tiff, tag, kind, count) orelse invalid;
}

// DNG MakN preserves the directory and its offsets but replaces the first eight bytes.
pub fn optionalField(tiff: Bytes, tag: u16, kind: u16, count: u32) !?Bytes {
    if (tiff.len < 10) return invalid;
    const rows = try slice(tiff, 10, 12 * @as(usize, le16(tiff[8..])));
    const stride: usize = switch (kind) {
        1, 2, 7 => 1,
        3 => 2,
        4, 9 => 4,
        5, 10 => 8,
        else => return invalid,
    };
    const size = std.math.mul(usize, count, stride) catch return invalid;
    var value: ?Bytes = null;
    var rest = rows;
    while (rest.len != 0) : (rest = rest[12..]) {
        if (le16(rest) != tag) continue;
        if (value != null or le16(rest[2..]) != kind or le32(rest[4..]) != count or size == 0) return invalid;
        if (size <= 4) {
            value = rest[8..][0..size];
        } else {
            const offset = le32(rest[8..]);
            if (offset < 10 + rows.len) return invalid;
            value = try slice(tiff, offset, size);
        }
    }
    return value;
}

// Canon varies the length of these SHORT arrays between metadata revisions.
pub fn shorts(tiff: Bytes, tag: u16) !Bytes {
    return variable(tiff, tag, 3);
}

pub fn exposure(maker: Bytes) !f64 {
    if (maker.len == 0) return 0;
    const lighting = try @import("dng_warp.zig").cameraSetting(variable(maker, 0x4018, 4)) orelse return 0;
    if (lighting.len < 16 or le32(lighting) != lighting.len) return error.DamagedFile;
    return @import("canon_illumination.zig").exposure(lighting, null);
}

test "CR3 lighting restores Highlight Tone Priority and ignores Auto Lighting Optimizer" {
    var maker: [24 + 56]u8 = @splat(0);
    @memcpy(maker[0..22], "II*\x00\x08\x00\x00\x00\x01\x00\x18\x40\x04\x00\x0e\x00\x00\x00\x18\x00\x00\x00");
    maker[24] = 56;
    for (0..4) |mode| {
        maker[36] = @intCast(mode);
        try std.testing.expectEqual(@as(f64, if (mode == 1 or mode == 2) 1 else 0), try exposure(&maker));
    }
    maker[36] = 0;
    try std.testing.expectEqual(0.0, try exposure(&maker));
    maker[32] = 3;
    try std.testing.expectEqual(0.0, try exposure(&maker));
    maker[36] = 1;
    try std.testing.expectError(error.DamagedFile, exposure(maker[0 .. maker.len - 1]));
    maker[24] = 12;
    try std.testing.expectError(error.DamagedFile, exposure(&maker));
}

fn variable(tiff: Bytes, tag: u16, kind: u16) !Bytes {
    const rows = try slice(tiff, 10, 12 * @as(usize, le16(try slice(tiff, 8, 2))));
    var i: usize = 0;
    while (i < rows.len) : (i += 12) {
        if (le16(rows[i..]) == tag) return field(tiff, tag, kind, le32(rows[i + 4 ..]));
    }
    return error.MissingTag;
}

// Only the observed single-sample still layout. Consume each box inside its
// parent in order so a duplicate track or box cannot replace a validated one.
fn box(rest: *Bytes, name: *const [4]u8) !Bytes {
    const p = rest.*;
    if (p.len < 8 or !std.mem.eql(u8, p[4..8], name)) return invalid;
    const size = be32(p);
    const large = size == 1;
    const start: usize = if (large) 16 else 8;
    if (p.len < start) return error.DamagedFile;
    const end: u64 = if (large) be64(p[8..]) else size;
    if (end < start or end > p.len) return error.DamagedFile;
    rest.* = p[@intCast(end)..];
    return p[start..@intCast(end)];
}

// An unknown sibling is harmless. Every box still has to fit its
// parent, and two copies of a requested box are ambiguous.
fn child(parent: Bytes, name: *const [4]u8) !Bytes {
    var rest = parent;
    var found: ?Bytes = null;
    while (rest.len != 0) {
        if (rest.len < 8) return error.DamagedFile;
        const kind = rest[4..8];
        const item = try box(&rest, kind);
        if (std.mem.eql(u8, kind, name)) {
            if (found != null) return invalid;
            found = item;
        }
    }
    return found orelse error.MissingTag;
}

// The camera leaves out the padding before the RAW data when none is needed.
fn padding(rest: *Bytes) !void {
    if (rest.len >= 8 and std.mem.eql(u8, rest.*[4..8], "free")) _ = try box(rest, "free");
}

fn words(p: Bytes, values: []const u32) !void {
    if (p.len != values.len * 4) return invalid;
    for (values, 0..) |v, i| if (be32(p[i * 4 ..]) != v) return invalid;
}

const Track = struct { entry: Bytes, sample: Bytes };
fn track(movie: *Bytes, id: u32, file: Bytes, lower: *usize) !Track {
    const meta = id == 4;
    var trak = try box(movie, "trak");
    const header = try box(&trak, "tkhd");
    if (header.len < 16 or header[0] != 0 or be32(header[12..]) != id) return invalid;
    var media = try box(&trak, "mdia");
    _ = try box(&media, "mdhd");
    const handler = try box(&media, "hdlr");
    if (handler.len < 12 or !std.mem.eql(u8, handler[8..12], if (meta) "meta" else "vide")) return invalid;
    var info = try box(&media, "minf");
    _ = try box(&info, if (meta) "nmhd" else "vmhd");
    _ = try box(&info, "dinf");
    var table = try box(&info, "stbl");
    if (trak.len != 0 or media.len != 0 or info.len != 0) return invalid;
    var desc = try box(&table, "stsd");
    if (desc.len < 8 or be64(desc) != 1) return invalid;
    desc = desc[8..];
    const entry = try box(&desc, if (meta) "CTMD" else "CRAW");
    if (desc.len != 0 or entry.len < 8 or be64(entry) != 1) return invalid;
    const times = try box(&table, "stts");
    if (times.len >= 12 and be32(times[8..]) > 1) return error.BurstRoll;

    try words(try box(&table, "stsc"), &.{ 0, 1, 1, 1, 1 });
    try padding(&table);
    const sizes = try box(&table, "stsz");
    // A single sample can have either a constant size or one table entry.
    if (sizes.len < 12 or be32(sizes) != 0) return invalid;
    if (be32(sizes[8..]) == 0) return error.DamagedFile;
    if (be32(sizes[8..]) != 1) return invalid;
    const fixed = be32(sizes[4..]);
    if (sizes.len == 12 and fixed == 0) return error.DamagedFile;
    if (sizes.len != (if (fixed == 0) @as(usize, 16) else 12)) return invalid;
    const size = if (fixed == 0) be32(sizes[12..]) else fixed;
    try padding(&table);
    const offsets = try box(&table, "co64");
    if (offsets.len >= 8 and be32(offsets[4..]) == 0) return error.DamagedFile;
    if (table.len != 0 or offsets.len != 16 or be64(offsets) != 1) return invalid;
    const offset = be64(offsets[8..]);
    if (offset < lower.* or offset > file.len or size == 0 or size > file.len - offset) return error.DamagedFile;
    const sample = try slice(file, @intCast(offset), size);
    lower.* = @as(usize, @intCast(offset)) + size;
    return .{ .entry = entry, .sample = sample };
}

// CTMD declares each item's format, ID and length in big endian. The
// corresponding sample uses little endian and nests maker TIFFs in 0x927c.
fn makers(t: Track) ![3]Bytes {
    if (t.entry.len < 12) return invalid;
    const count = be32(t.entry[8..]);
    if ((count != 7 and count != 8) or t.entry.len != 12 + count * 8) return invalid;
    var out: [3]Bytes = @splat(&.{});
    var rest = t.sample;
    const ids = [_]u16{ 1, 3, 4, 5, 7, 8, 9, 14 };
    for (ids[0..count], 0..) |id, i| {
        const desc = t.entry[12 + 8 * i ..];
        const size = be32(desc[4..]);
        const flag: u32 = if (id >= 7 and id <= 9) 0x01010000 else 0;
        // Older descriptors leave the high flags zero, even on maker items.
        if ((be32(desc) != flag + id and be32(desc) != id) or size < 12 or size > 1 << 20) return invalid;
        const item = try slice(rest, 0, size);
        rest = rest[size..];
        if (le32(item) != size or le32(item[4..]) != flag + id) return invalid;
        if (id == 8 or id == 9) {
            if (size < 30 or le32(item[12..]) != size - 12 or le32(item[16..]) != 0x927c) return invalid;
            out[id - 8] = item[20..];
        } else if (id == 14) {
            if (size != 12 and (size != 340 or le32(item[8..]) != 0xffff0100)) return invalid;
            out[2] = item[12..];
        }
    }
    if (rest.len != 0) return invalid;
    return out;
}

// A box that claims more bytes than the file has left was cut short.
fn complete(file: Bytes) bool {
    var rest = file;
    while (rest.len >= 8) {
        const large = be32(rest) == 1;
        if (large and rest.len < 16) return false;
        const size: u64 = if (large) be64(rest[8..]) else be32(rest);
        if (size < (if (large) @as(u64, 16) else 8)) return false;
        if (size > rest.len) return false;
        rest = rest[@intCast(size)..];
    }
    return rest.len == 0;
}

fn lensTable(tiff: Bytes) !Bytes {
    if (!std.mem.startsWith(u8, tiff, "II*\x00\x08\x00\x00\x00")) return invalid;
    if (tiff.len < 10) return invalid;
    const count = le16(tiff[8..]);
    if (count == 3) {
        const block = try variable(tiff, 0x4015, 7);
        if (block.len != 632 and block.len != 1012 and block.len != 1100 and block.len != 1334 and block.len != 1500) return invalid;
        return block;
    }
    const value = try optionalField(tiff, 0x4015, 7, 1500);
    if (le16(tiff[8..]) <= 4 and value == null) return &.{};
    const lens = value orelse return invalid;
    if (lens.ptr != tiff.ptr + 70) return invalid;
    return lens;
}

fn be16(p: Bytes) u16 {
    return std.mem.readInt(u16, p[0..2], .big);
}

// Both IAD1 and SensorInfo store inclusive crop ends.
fn crop(full: Layout, left: u16, top: u16, right: u16, bottom: u16) !Layout {
    if (left >= right or right >= full.sensor_width or top >= bottom or bottom >= full.sensor_height or
        (left | top) & 1 != 0 or (right & bottom) & 1 == 0 or right - left < 31 or bottom - top < 31) return invalid;
    var result = full;
    result.left = left;
    result.top = top;
    result.width = right - left + 1;
    result.height = bottom - top + 1;
    if (left >= 24) result.masked = 24;
    return result;
}

fn sensorCrop(full: Layout, maker: Bytes) !Layout {
    const info = try field(maker, 0xe0, 3, 17);
    if (le16(info[2..]) != full.sensor_width or le16(info[4..]) != full.sensor_height) return invalid;
    return crop(full, le16(info[10..]), le16(info[12..]), le16(info[14..]), le16(info[16..]));
}

fn imageCrop(full: Layout, cdi: Bytes) !Layout {
    if (cdi.len < 36 or !std.mem.eql(u8, cdi[8..12], "IAD1") or
        be16(cdi[16..]) != full.sensor_width or be16(cdi[18..]) != full.sensor_height) return invalid;
    const right = be16(cdi[32..]);
    var result = try crop(full, be16(cdi[28..]), be16(cdi[30..]), right, be16(cdi[34..]));
    if (cdi.len >= 60) {
        // A cropped frame can store the auxiliary mask at another origin.
        const x = be16(cdi[52..]);
        const y = be16(cdi[54..]);
        const end = be16(cdi[56..]);
        const base = be16(cdi[58..]);
        // Origins may differ, but the mask must accommodate the active
        // image. Padded rows can end below the last coded row.
        if (x < 24 or x > result.left or y > result.top or end >= full.sensor_width or
            end -| x < result.width - 1 or base -| y < result.height - 1 or base -| y >= full.sensor_height)
            return invalid;
        const masked = x + (right -| end);
        if (masked <= result.left) result.masked = masked;
    }
    return result;
}

fn area(cdi: Bytes, maker: Bytes, w: u32, h: u32, dimensions: u32) !Layout {
    if (w < 64 or h < 64 or w > 12288 or h > 12288 or w * h > 64_000_000 or (w | h) & 1 != 0) return invalid;
    const full = Layout{ .masked = 0, .sensor_width = @intCast(w), .sensor_height = @intCast(h), .left = 0, .top = 0, .width = @intCast(w), .height = @intCast(h) };
    const sensor = if (maker.len != 0 and
        (optionalField(maker, 0xe0, 3, 17) catch return error.DamagedFile) != null)
        sensorCrop(full, maker) catch return error.DamagedFile
    else
        null;
    var layout = sensor orelse full;
    if (cdi.len != 0) {
        layout = imageCrop(full, cdi) catch return error.DamagedFile;
        if (sensor) |s| {
            if (s.left != layout.left or s.top != layout.top or s.width != layout.width or
                s.height != layout.height) return error.DamagedFile;
        }
    }
    // The track can describe the coded sensor or the visible rectangle.
    const width = dimensions >> 16;
    const height = dimensions & 0xffff;
    if ((width != w or height != h) and (width != layout.width or height != layout.height)) return error.DamagedFile;
    return layout;
}

fn sensorTrack(p: Bytes) !u32 {
    if (p.len < 12 or be64(p) != 1) return invalid;
    const count = be32(p[8..]);
    if (count != 3 and count != 4) return invalid;
    var rows = p[12..];
    var id: u32 = 0;
    for (0..count) |_| {
        const row = try box(&rows, "CCDT");
        if (row.len != 16) return invalid;
        if (be64(row) == 0 and be32(row[8..]) == 0) {
            if (id != 0) return invalid;
            id = be32(row[12..]);
        }
    }
    if (id == 0 or id > 3) return error.DamagedFile;
    if (rows.len != 0) return invalid;
    return id;
}

pub fn parse(file: Bytes) !Container {
    if (file.len < 12 or !std.mem.eql(u8, file[4..12], "ftypcrx ")) return invalid;
    if (!complete(file)) return error.DamagedFile;
    var rest = file;
    _ = try box(&rest, "ftyp");
    if (rest.len == 0) return error.DamagedFile;
    var movie = try box(&rest, "moov");
    while (rest.len >= 8 and std.mem.eql(u8, rest[4..8], "uuid")) {
        const item = try box(&rest, "uuid");
        if (item.len >= 16 and be64(item) == 0x5766b829bb6a47c5 and be64(item[8..]) == 0xbcfb8b9f2260d06d) return error.BurstRoll;
    }
    if (file.len > 256 << 20) return invalid;
    try padding(&rest);
    // A cut exactly at the box boundary leaves no partial length to check.
    if (rest.len == 0) return error.DamagedFile;
    const data = try box(&rest, "mdat");
    const media_end = file.len - rest.len;
    while (rest.len != 0) _ = try box(&rest, "free");
    var lower = media_end - data.len;

    const uuid = try box(&movie, "uuid");
    try words(try slice(uuid, 0, 16), &.{ 0x85c0b687, 0x820f11e0, 0x8111f4ce, 0x462b6a48 });
    const canon = uuid[16..];
    const pointers = try child(canon, "CCTP");
    const primary = try sensorTrack(pointers);
    const optional = @import("dng_warp.zig").cameraSetting;
    const cmt1 = try optional(child(canon, "CMT1")) orelse &.{};
    const cmt2 = try optional(child(canon, "CMT2")) orelse &.{};
    const cmt3 = try optional(child(canon, "CMT3")) orelse &.{};

    _ = try box(&movie, "mvhd");
    var picture: ?Track = null;
    for (1..4) |id| {
        const t = try track(&movie, @intCast(id), file, &lower);
        if (id == primary) picture = t;
    }
    var tables = [3]Bytes{ "", "", "" };
    if (movie.len != 0) tables = makers(try track(&movie, 4, file, &lower)) catch return error.DamagedFile;
    if (be32(pointers[8..]) == 4 and movie.len != 0) _ = try track(&movie, 5, file, &lower);
    if (lower > media_end) return error.DamagedFile;
    if (movie.len != 0) return invalid;
    const raw = picture orelse return invalid;
    if (raw.entry.len < 82 or be32(raw.entry[78..]) != 0x10001) return invalid;
    const dimensions = be32(raw.entry[24..]);
    const details = raw.entry[82..];
    const cmp1 = try child(details, "CMP1");
    if (cmp1.len != 52) return invalid;
    const w = be32(cmp1[8..]);
    const h = be32(cmp1[12..]);
    if (w == 0 or h == 0 or be32(cmp1[16..]) == 0 or be32(cmp1[20..]) == 0) return error.DamagedFile;
    const layout = try area(try optional(child(details, "CDI1")) orelse &.{}, cmt3, w, h, dimensions);
    if (cmt2.len != 0) {
        for ([_]u16{ 40962, 40963 }, [_]u16{ layout.width, layout.height }) |tag, size| {
            if (optionalField(cmt2, tag, 3, 1) catch return error.DamagedFile) |value| {
                if (le16(value) != size) return error.DamagedFile;
            }
        }
    }
    const tiles: u32 = if (be32(cmp1[16..]) == w) 1 else 2;
    if (w % (tiles * 2) != 0) return invalid;
    // Four unbalanced RGGB planes. Other precisions need a different Rice seed and validated level records.
    const bits = cmp1[24];
    if (bits != 14) return invalid;
    const compressed = cmp1[26] == 3;
    const grid = be32(cmp1) == 0xff100030;
    if (grid and (!compressed or tiles != 1)) return invalid;
    const header: u32 = if (grid) 868 else if (compressed) 540 else 108;
    const coding: u32 = if (!compressed) 0 else if (tiles == 1) 0x300 else 0x380;
    const planes = @as(u32, bits) << 24 | 0x400000 | coding;
    const length = (header * tiles + 7) & ~@as(u32, 7);
    try words(cmp1, &.{
        if (grid) 0xff100030 else 0xff000030,
        if (grid) 0x02000000 else 0x01000000,
        w,
        h,
        w / tiles,
        h,
        planes,
        length,
        0,
        0x01010000,
        0x01010000,
        0x01010000,
        0x01010000,
    });

    const color = if (tables[0].len == 0) &.{} else try optional(shorts(tables[0], 0x4001)) orelse &.{};
    const lens = if (tables[1].len == 0) &.{} else try optional(lensTable(tables[1])) orelse &.{};
    return .{
        .layout = layout,
        .tiles = tiles,
        .grid = grid,
        .compressed = compressed,
        .cmt1 = cmt1,
        .cmt2 = cmt2,
        .cmt3 = cmt3,
        .color = color,
        .lens = lens,
        .corrections = tables[2],
        .raw = raw.sample,
    };
}

test "BMFF boxes cannot escape parents or be implicitly zero-sized" {
    for ([_]Bytes{
        "",
        "\x00\x00\x00\x00mdat",
        "\x00\x00\x00\x04mdat",
        "\x00\x00\x00\x09mdat",
        "\x00\x00\x00\x01mdat",
        "\x00\x00\x00\x01mdat" ++ "\xff\xff\xff\xff\xff\xff\xff\xff",
    }) |bad| {
        var rest = bad;
        try std.testing.expectError(if (bad.len == 0) invalid else error.DamagedFile, box(&rest, "mdat"));
    }
}

test "CR3 padding before the RAW data is optional but stays inside the file" {
    for ([_]Bytes{ "\x00\x00\x00\x0cfree1234\x00\x00\x00\x09mdat5", "\x00\x00\x00\x09mdat5" }) |good| {
        var rest = good;
        try padding(&rest);
        try std.testing.expectEqualStrings("5", try box(&rest, "mdat"));
        try std.testing.expectEqual(0, rest.len);
    }
    var cut: Bytes = "\x00\x00\x00\x0dfree1234";
    try std.testing.expectError(error.DamagedFile, padding(&cut));
    var other: Bytes = "\x00\x00\x00\x0cuuid1234";
    try padding(&other);
    try std.testing.expectError(invalid, box(&other, "mdat"));
}

test "CTMD maker values stay inside the current item and reject duplicate tags" {
    const head = "II*\x00\x08\x00\x00\x00";
    const row = "\x15\x40\x07\x00\x05\x00\x00\x00";
    const ptr = "\x16\x00\x00\x00";
    const first = head ++ "\x01\x00" ++ row;
    try std.testing.expectEqualStrings("12345", try field(first ++ ptr ++ "12345", 0x4015, 7, 5));
    for ([_]Bytes{
        first ++ ptr ++ "1234",
        first ++ "\xff\xff\xff\xff" ++ "12345",
        first ++ "\x15\x00\x00\x00" ++ "12345",
        head ++ "\x02\x00" ++ row ++ "\x22\x00\x00\x00" ++ row ++ "\x22\x00\x00\x00" ++ "12345",
    }) |bad| try std.testing.expectError(invalid, field(bad, 0x4015, 7, 5));
}

test "CTMD only accepts an absent lens block with the shorter directory" {
    var tiff: [1570]u8 = @splat(0);
    @memcpy(tiff[0..8], "II*\x00\x08\x00\x00\x00");
    tiff[8] = 4;
    try std.testing.expectEqual(0, (try lensTable(tiff[0..58])).len);
    tiff[8] = 5;
    try std.testing.expectError(invalid, lensTable(&tiff));
    @memcpy(tiff[10..22], "\x15\x40\x07\x00\xdc\x05\x00\x00\x46\x00\x00\x00");
    try std.testing.expectEqual(1500, (try lensTable(&tiff)).len);
    try std.testing.expectError(invalid, lensTable(tiff[0..1569]));
    tiff[18] = 69;
    try std.testing.expectError(invalid, lensTable(&tiff));
}

test "CR3 burst roll is never mistaken for a single still or a cut-off file" {
    const roll = "\x00\x00\x00\x18ftypcrx \x00\x00\x00\x01crx isom" ++
        "\x00\x00\x00\x08moov" ++
        "\x00\x00\x00\x18uuid\x57\x66\xb8\x29\xbb\x6a\x47\xc5\xbc\xfb\x8b\x9f\x22\x60\xd0\x6d" ++
        "\x00\x00\x00\x08mdat";
    try std.testing.expectError(error.BurstRoll, parse(roll));
    for (12..roll.len) |end| {
        if (parse(roll[0..end])) |_| return error.AcceptedCut else |_| {}
    }
}

test "CR3 damaged optional rectangles never extend the decoded sensor" {
    var cdi: [60]u8 = @splat(0);
    @memcpy(cdi[8..12], "IAD1");
    std.mem.writeInt(u32, cdi[16..20], 256 << 16 | 128, .big);
    std.mem.writeInt(u32, cdi[28..32], 32 << 16 | 8, .big);
    std.mem.writeInt(u32, cdi[32..36], 223 << 16 | 119, .big);
    std.mem.writeInt(u32, cdi[52..56], 24 << 16 | 4, .big);
    std.mem.writeInt(u32, cdi[56..60], 231 << 16 | 123, .big);
    try std.testing.expectEqual(192, (try area(&cdi, "", 256, 128, 256 << 16 | 128)).width);
    try std.testing.expectEqual(192, (try area(&cdi, "", 256, 128, 192 << 16 | 112)).width);
    const mask = cdi[52..60].*;
    for ([_]u32{ 0, 0xffffffff, 12 << 16 | 2, 48 << 16 | 8 }) |origin| {
        std.mem.writeInt(u32, cdi[52..56], origin, .big);
        try std.testing.expectError(error.DamagedFile, area(&cdi, "", 256, 128, 256 << 16 | 128));
    }
    cdi[52..60].* = mask;
    try std.testing.expectError(error.DamagedFile, area(&cdi, "", 256, 128, 254 << 16 | 128));
    for (0..512) |i| {
        std.mem.writeInt(u16, cdi[32..34], @intCast(256 + i), .big);
        try std.testing.expectError(error.DamagedFile, area(&cdi, "", 256, 128, 256 << 16 | 128));
    }
    try std.testing.expectError(invalid, area(&cdi, "", 12288, 12288, 0));
    try std.testing.expectError(invalid, area(&cdi, "", 255, 128, 0));
}

test "CR3 unknown sibling boxes preserve payload boundaries and duplicate detection" {
    const sample = "\x00\x00\x00\x09CMP1A";
    var extra = ("\x00\x00\x00\x0aTEST00" ++ sample).*;
    for (0..512) |i| {
        std.mem.writeInt(u16, extra[8..10], @intCast(i), .big);
        try std.testing.expectEqualStrings("A", try child(&extra, "CMP1"));
    }
    try std.testing.expectError(invalid, child(sample ++ sample, "CMP1"));
}
