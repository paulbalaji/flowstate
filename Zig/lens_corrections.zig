//! Read which lens corrections an original carries and which the prepared
//! picture includes. Only the file counts, never an installed lens profile.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const word = tiff.word;
const short = tiff.short;

pub const Set = extern struct {
    distortion: bool = false,
    vignetting: bool = false,
    chromatic: bool = false,

    // Decide once, after all ways of applying the recorded corrections.
    pub fn missingFrom(enabled: Set, applied: Set) bool {
        return (enabled.distortion and !applied.distortion) or
            (enabled.vignetting and !applied.vignetting) or
            (enabled.chromatic and !applied.chromatic);
    }
};

// Keep in sync with include/lens.h.
const Corrections = extern struct {
    carried: Set = .{},
    applied: Set = .{},
    // The file asks for its distortion correction even without a lens profile.
    required: bool = false,
    // Enable Profile Corrections changes the picture under the standard profiles.
    adjustable: bool = false,
};

fn varies(bytes: []const u8, neutral: u16) bool {
    var i: usize = 0;
    while (i + 2 <= bytes.len) : (i += 2) if (short(bytes[i..], .little) != neutral) return true;
    return false;
}

// Opcode headers and parameters are big-endian in every DNG.
fn opcodes(list: []const u8, set: *Set) !void {
    if (list.len < 4) return error.InvalidList;
    var rest = list[4..];
    for (0..word(list, .big)) |_| {
        if (rest.len < 16) return error.InvalidList;
        const size: usize = word(rest[12..], .big);
        const id = word(rest, .big);
        if (size > rest.len - 16) return error.InvalidList;
        const params = rest[16..][0..size];
        rest = rest[16 + size ..];
        switch (id) {
            // Rectilinear, fisheye and the DNG 1.6 rectilinear warp. Each
            // stores the coefficients per plane, then the optical centre.
            1, 2, 14 => {
                if (size < 20) return error.InvalidList;
                const n = word(params, .big);
                if (n == 0 or n > 4) return error.InvalidList;
                const each = (size - 20) / n;
                const first = params[4..][0..each];
                const unit = comptime std.mem.toBytes(std.mem.nativeToBig(u64, @bitCast(@as(f64, 1))));
                if (id != 1 or each != 48 or !std.mem.eql(u8, first[0..8], &unit) or !std.mem.allEqual(u8, first[8..], 0)) set.distortion = true;
                for (1..n) |i| {
                    if (!std.mem.eql(u8, first, params[4 + i * each ..][0..each])) set.chromatic = true;
                }
            },
            3, 9 => set.vignetting = true, // FixVignetteRadial, GainMap
            else => {},
        }
    }
}

fn readDng(root: tiff.Ifd, out: *Corrections) !void {
    const children = root.subIfds() catch &.{};
    for (0..@min(children.len / 4, 32) + 1) |i| {
        const raw = if (i == 0) root else try tiff.Ifd.init(root.data, root.order, word(children[(i - 1) * 4 ..], root.order));
        if (try raw.scalar(254) != 0) continue;
        for ([_]u16{ 51008, 51009, 51022 }) |tag| {
            if (raw.get(tag)) |list| try opcodes(list, &out.carried);
        }
    }
    out.required = tiff.dngRequiresWarp(root.data);
    // Apple RAW ignores the corrections in a converted Nikon ZR file.
    out.adjustable = out.carried.distortion and !std.mem.startsWith(u8, root.get(271) orelse "", "NIKON");
}

fn readNikon(root: tiff.Ifd, out: *Corrections) !void {
    const raw = try tiff.nefRaw(root);
    if (raw.find(0xc7d5) == null) return;
    const records = try tiff.nefInfo(raw);
    // Byte 4 of each record: 1 on, 2 off. Distortion uses 3 for required.
    if (records.get(5)) |v| out.carried.distortion = v.len > 4 and (v[4] == 1 or v[4] == 3);
    if (records.get(6)) |v| out.carried.vignetting = v.len > 4 and v[4] == 1;
    if (records.get(7)) |v| out.carried.chromatic = v.len > 4 and v[4] == 1;
    out.required = tiff.nefRequiresWarp(root.data);
    out.adjustable = out.carried.distortion or out.carried.vignetting or out.carried.chromatic;
}

fn readSony(root: tiff.Ifd, out: *Corrections) !void {
    const raw = try tiff.Ifd.init(root.data, root.order, word(try root.subIfds(), root.order));
    // A count, then one grid of 11 or 16 knots, or two packed grids for red and blue.
    if (raw.get(0x7032)) |v| out.carried.vignetting = v.len > 2 and varies(v[2..], 0);
    if (raw.get(0x7035)) |v| out.carried.chromatic = v.len > 2 and varies(v[2..], 0);
    if (raw.get(0x7037)) |v| out.carried.distortion = v.len > 2 and varies(v[2..], 0);
    // 17 means the lens relies on its distortion correction. Apple RAW offers
    // corrections for those lenses only.
    if (raw.get(0x7036)) |v| out.adjustable = out.carried.distortion and v.len == 2 and short(v, .little) == 17;
}

// Canon's table 0x4015 holds light falloff as a share of 8191 and radial
// positions around 16384. The knot counts and positions depend on its version.
fn canon(table: []const u8, set: *Set) !void {
    const words = std.mem.bytesAsSlice([2]u8, table[0 .. table.len & ~@as(usize, 1)]);
    const Block = struct { light: usize, colour: [2]usize, shape: usize, counts: [3]usize };
    const at = struct {
        fn at(all: []const [2]u8, i: usize) u16 {
            return short(&all[i], .little);
        }
    }.at;
    const block: Block = if (words.len == 750 and at(words, 0) == 0x5004)
        .{ .colour = .{ 476, 499 }, .light = 246, .shape = 545, .counts = .{ at(words, 243), at(words, 244), at(words, 245) } }
    else if (words.len == 306 and at(words, 0) == 0x3000)
        if (at(words, 19) != 0) .{ .colour = .{ 31, 37 }, .light = 19, .shape = 49, .counts = @splat(6) } else .{ .colour = .{ 113, 136 }, .light = 67, .shape = 182, .counts = .{ at(words, 64), at(words, 65), at(words, 66) } }
    else
        return error.UnsupportedTable;
    for (block.counts) |n| if (n > 23) return error.UnsupportedTable;
    const colour, const light, const shape = block.counts;
    set.vignetting = varies(table[2 * block.light ..][0 .. 2 * light], 8191);
    set.distortion = varies(table[2 * block.shape ..][0 .. 2 * shape], 16384);
    for (block.colour) |start| if (varies(table[2 * start ..][0 .. 2 * colour], 16384)) {
        set.chromatic = true;
    };
}

fn readCr3(file: @import("r6_container.zig").Container) !Corrections {
    var out = Corrections{};
    if (file.lens.len != 0) try canon(file.lens, &out.carried);
    out.adjustable = out.carried.distortion;
    // The renderer checks both copies of the lateral map. A conflicting
    // pair still carries a correction, but leaves the planes alone.
    if (out.carried.chromatic or file.corrections.len != 0) {
        const frame = try @import("r6_cr3.zig").fromContainer(file);
        if (frame.geometry.corrected) {
            out.carried.chromatic = true;
            out.applied.chromatic = true;
        }
    }
    return out;
}

fn read(data: []const u8) !Corrections {
    var out = Corrections{};
    if (data.len < 16) return error.UnsupportedFile;
    if (std.mem.eql(u8, data[4..12], "ftypcrx ")) {
        return readCr3(try @import("r6_container.zig").parse(data));
    } else {
        const root = try tiff.Ifd.root(data);
        const make = root.get(271) orelse "";
        if (root.find(50706) != null) {
            try readDng(root, &out);
        } else if (std.mem.startsWith(u8, make, "NIKON")) {
            try readNikon(root, &out);
        } else if (std.mem.startsWith(u8, make, "SONY")) {
            try readSony(root, &out);
        } else if (std.mem.startsWith(u8, make, "Canon")) {
            const maker = try @import("cr2_ifd.zig").canonNotes(try root.exif());
            if (maker.get(0x4015)) |table| try canon(table, &out.carried);
        } else return error.UnsupportedFile;
    }
    const all = applies(data);
    inline for (@typeInfo(Set).@"struct".field_names) |name| {
        @field(out.applied, name) = @field(out.carried, name) and @field(all, name);
    }
    return out;
}

// What sg_raw_prepare corrects in the camera pixels. Update both together.
fn applies(data: []const u8) Set {
    if (@import("iphone_mosaic.zig").parse(data)) |input| return input.applied else |_| {}
    // Q3 warps each colour plane by the DNG's own polynomials.
    if (tiff.q3Geometry(data)) |grid| {
        return .{ .distortion = grid.corrected, .chromatic = grid.corrected };
    } else |_| {}
    if (@import("zr_correct.zig").parse(data)) |input| {
        return .{ .distortion = !input.skipped_lens, .chromatic = !input.skipped_lens, .vignetting = input.vignette != null };
    } else |_| {}
    if (@import("arw2_input.zig").parse(data)) |input| {
        return @import("sony_frame.zig").plan(&input, 0).applied;
    } else |_| {}
    const root = tiff.Ifd.root(data) catch return .{};
    const reader = @import("dng_reader.zig");
    if (root.find(50706) != null and !(reader.checkedCamera(root) catch true)) {
        return reader.corrections(root) catch .{};
    }
    return .{};
}

/// 0 on success, 1 when the file is not a RAW this can read.
pub export fn sg_read_lens_corrections(bytes: ?[*]const u8, len: usize, out: ?*Corrections) c_int {
    if (bytes == null or out == null) return 1;
    out.?.* = read(bytes.?[0..len]) catch return 1;
    return 0;
}

test "each file states its own corrections and damaged files never read past the end" {
    const le = std.mem.writeInt;
    const row = struct {
        fn row(b: []u8, at: usize, tag: u16, kind: u16, count: u32, value: u32) void {
            le(u16, b[at..][0..2], tag, .little);
            le(u16, b[at + 2 ..][0..2], kind, .little);
            le(u32, b[at + 4 ..][0..4], count, .little);
            le(u32, b[at + 8 ..][0..4], value, .little);
        }
    }.row;

    // DNG: one warp whose red plane differs from green, then a gain map.
    var file: [400]u8 = @splat(0);
    @memcpy(file[0..4], "II*\x00");
    file[4] = 8;
    file[8] = 3;
    row(&file, 10, 254, 4, 1, 0);
    row(&file, 22, 50706, 1, 4, 0x00000401);
    row(&file, 34, 51022, 7, 4 + 16 + 164 + 16 + 4, 60);
    const list = file[60..];
    le(u32, list[0..4], 2, .big);
    le(u32, list[4..8], 1, .big);
    le(u32, list[16..20], 164, .big);
    const warp = list[20..];
    le(u32, warp[0..4], 3, .big);
    for (0..3) |i| le(u64, warp[4 + 48 * i ..][0..8], @bitCast(@as(f64, 1)), .big);
    le(u32, list[184..188], 9, .big);
    le(u32, list[196..200], 4, .big);
    try std.testing.expectEqual(Set{ .vignetting = true }, (try read(&file)).carried); // identity warp
    warp[4 + 12] = 1;
    try std.testing.expectEqual(Set{ .distortion = true, .vignetting = true, .chromatic = true }, (try read(&file)).carried);
    try std.testing.expectEqual(Set{}, (try read(&file)).applied);
    le(u32, list[196..200], 5, .big);
    try std.testing.expectError(error.InvalidList, read(&file));
    for (0..file.len) |n| _ = read(file[0..n]) catch {};
    for (0..file.len) |i| {
        var bad = file;
        bad[i] = 0xff;
        _ = read(&bad) catch {};
    }

    // Canon: a table recorded without lens data is flat or empty.
    var table: [1500]u8 = @splat(0);
    le(u16, table[0..2], 0x5004, .little);
    var set = Set{};
    try canon(&table, &set);
    try std.testing.expectEqual(Set{}, set);
    for ([_]usize{ 243, 244, 245 }) |i| table[2 * i] = 2;
    for ([_]usize{ 476, 477, 499, 500, 545, 546 }) |i| le(u16, table[2 * i ..][0..2], 16384, .little);
    for ([_]u16{ 8191, 8000 }, 246..) |v, i| le(u16, table[2 * i ..][0..2], v, .little);
    try canon(&table, &set);
    try std.testing.expectEqual(Set{ .vignetting = true }, set);
    table[2 * 243] = 24;
    try std.testing.expectError(error.UnsupportedTable, canon(&table, &set));
}

test "R6 fringe correction requires matching non-neutral colour grids" {
    var maker: [26]u8 = @splat(0);
    maker[8] = 1;
    tiff.field(&maker, 10, .little, 0x10, 4, 1, @import("r6_identity.zig").model_id);
    var colour: [662]u16 = @splat(0);
    colour[0] = 66;
    colour[105..109].* = .{ 2048, 1024, 1024, 2048 };
    colour[110..114].* = colour[105..109].*;
    colour[656..662].* = .{ 512, 512, 512, 512, 13200, 13995 };
    var lens: [750]u16 = @splat(0);
    lens[0..3].* = .{ 0x5004, 1500, 352 };
    lens[195..197].* = .{ 6960, 4640 };
    lens[243] = 12;
    for (0..12) |i| {
        lens[522 + i] = @intCast(370 * i);
        lens[476 + i] = @intCast(16384 + 30 * i);
        lens[499 + i] = 16384;
    }
    var copy: [164]u16 = @splat(0);
    copy[0] = lens[243];
    copy[49..118].* = lens[476..545].*;
    const tile = @import("r6_crx.zig").tileFixture();
    const file = @import("r6_container.zig").Container{
        .layout = .{ .masked = 160, .sensor_width = 7144, .sensor_height = 4760, .top = 108, .left = 172, .width = 6960, .height = 4640 },
        .compressed = false,
        .tiles = 1,
        .grid = false,
        .cmt3 = try tiff.Ifd.init(&maker, .little, 8),
        .color = std.mem.asBytes(&colour),
        .lens = std.mem.asBytes(&lens),
        .corrections = std.mem.asBytes(&copy),
        .raw = &tile,
    };
    try std.testing.expect((try readCr3(file)).applied.chromatic);
    @memset(copy[49..61], 16384);
    try std.testing.expect(!(try readCr3(file)).applied.chromatic);
    @memset(lens[476..488], 16384);
    try std.testing.expect(!(try readCr3(file)).applied.chromatic);
}

fn sonyFringeFixture() ![]u8 {
    const arw = @import("arw2_input.zig");
    const data = try std.testing.allocator.alloc(u8, 482 + 3968 * 2648);
    data[0..416].* = arw.fixture();
    tiff.field(data, 142, .little, 256, 3, 1, 3968);
    tiff.field(data, 154, .little, 257, 3, 1, 2648);
    tiff.field(data, 262, .little, 273, 4, 1, 482);
    tiff.field(data, 286, .little, 279, 4, 1, 3968 * 2648);
    tiff.field(data, 298, .little, 0x7034, 3, 1, 1);
    tiff.field(data, 346, .little, 0x7035, 8, 33, 416);
    for ([_]u32{ 12, 12, 3936, 2624 }, 0..) |v, i|
        std.mem.writeInt(u32, data[400 + 4 * i ..][0..4], v, .little);
    @memset(data[416..482], 0);
    data[416] = 22;
    std.mem.writeInt(i16, data[460..462], 1408, .little);
    return data;
}

test "Sony fringe correction skips a flipped bit in the last blue knot" {
    const data = try sonyFringeFixture();
    defer std.testing.allocator.free(data);
    try std.testing.expect((try read(data)).applied.chromatic);
    data[461] ^= 0x40; // 1408 to 17792
    try std.testing.expect(!(try read(data)).applied.chromatic);
}

test "Sony fringe correction skips an extreme inward map" {
    const data = try sonyFringeFixture();
    defer std.testing.allocator.free(data);
    for (0..11) |i| std.mem.writeInt(i16, data[440 + i * 2 ..][0..2], -32768, .little);
    try std.testing.expect(!(try read(data)).applied.chromatic);
}
