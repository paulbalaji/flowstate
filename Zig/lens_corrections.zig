//! Read which lens corrections an original carries and which the prepared
//! picture includes. Only the file counts, never an installed lens profile.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const word = tiff.word;
const short = tiff.short;
const region = tiff.region;

pub const Set = extern struct {
    distortion: bool = false,
    vignetting: bool = false,
    chromatic: bool = false,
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

const Directory = struct {
    data: []const u8,
    order: std.lang.Endian,
    rows: []const [12]u8,

    // Camera makers do not always sort their directories.
    fn init(data: []const u8, order: std.lang.Endian, offset: usize) !Directory {
        const n: usize = short(try region(data, offset, 2), order);
        const bytes = try region(data, offset + 2, 12 * n);
        return .{ .data = data, .order = order, .rows = std.mem.bytesAsSlice([12]u8, bytes) };
    }

    fn find(self: Directory, tag: u16) ?[]const u8 {
        for (self.rows) |*row| {
            if (short(row, self.order) != tag) continue;
            const size = @as(usize, word(row[4..], self.order)) * @as(usize, switch (short(row[2..], self.order)) {
                1, 2, 6, 7 => 1,
                3, 8 => 2,
                4, 9, 11, 13 => 4,
                5, 10, 12 => 8,
                else => return null,
            });
            if (size <= 4) return row[8..][0..size];
            return region(self.data, word(row[8..], self.order), size) catch null;
        }
        return null;
    }

    fn pointer(self: Directory, tag: u16) !usize {
        for (self.rows) |*row| if (short(row, self.order) == tag) return word(row[8..], self.order);
        return error.MissingDirectory;
    }

    fn child(self: Directory, tag: u16, index: usize) !Directory {
        const offsets = self.find(tag) orelse return error.MissingDirectory;
        if (offsets.len < 4 * index + 4) return error.MissingDirectory;
        return init(self.data, self.order, word(offsets[4 * index ..], self.order));
    }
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

fn readDng(root: Directory, out: *Corrections) !void {
    const children = if (root.find(330)) |offsets| offsets.len / 4 else 0;
    for (0..@min(children, 32) + 1) |i| {
        const raw = if (i == 0) root else try root.child(330, i - 1);
        if (raw.find(254)) |kind| {
            if (kind.len != 4 or word(kind, raw.order) != 0) continue;
        }
        for ([_]u16{ 51008, 51009, 51022 }) |tag| {
            if (raw.find(tag)) |list| try opcodes(list, &out.carried);
        }
    }
    out.required = tiff.dngRequiresWarp(root.data);
    // Apple RAW ignores the corrections in a converted Nikon ZR file.
    out.adjustable = out.carried.distortion and !std.mem.startsWith(u8, root.find(271) orelse "", "NIKON");
}

fn readNikon(root: Directory, out: *Corrections) !void {
    const raw = try tiff.nefRaw(try tiff.Ifd.root(root.data));
    const entry = raw.find(0xc7d5) orelse return;
    const info = try raw.read(0xc7d5, 7, word(entry[4..], raw.order));
    if (info.len < 18 or tiff.nefVersion(info) == null or !std.mem.startsWith(u8, info[10..], "II*\x00")) return error.UnsupportedNef;
    const records = try Directory.init(info[10..], .little, word(info[14..], .little));
    // Byte 4 of each record: 1 on, 2 off. Distortion uses 3 for required.
    if (records.find(5)) |v| out.carried.distortion = v.len > 4 and (v[4] == 1 or v[4] == 3);
    if (records.find(6)) |v| out.carried.vignetting = v.len > 4 and v[4] == 1;
    if (records.find(7)) |v| out.carried.chromatic = v.len > 4 and v[4] == 1;
    out.required = tiff.nefRequiresWarp(root.data);
    out.adjustable = out.carried.distortion or out.carried.vignetting or out.carried.chromatic;
}

fn readSony(root: Directory, out: *Corrections) !void {
    const raw = try root.child(330, 0);
    // A count, then one table of 16 knots, or two for red and blue.
    if (raw.find(0x7032)) |v| out.carried.vignetting = v.len > 2 and varies(v[2..], 0);
    if (raw.find(0x7035)) |v| out.carried.chromatic = v.len > 2 and varies(v[2..], 0);
    if (raw.find(0x7037)) |v| out.carried.distortion = v.len > 2 and varies(v[2..], 0);
    // 17 means the lens relies on its distortion correction. Apple RAW offers
    // corrections for those lenses only.
    if (raw.find(0x7036)) |v| out.adjustable = out.carried.distortion and v.len == 2 and short(v, .little) == 17;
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

fn box(parent: []const u8, name: *const [4]u8, index: usize) ![]const u8 {
    var rest = parent;
    var left = index;
    while (rest.len >= 8) {
        const large = word(rest, .big) == 1;
        const start: usize = if (large) 16 else 8;
        if (rest.len < start) break;
        const size: u64 = if (large) std.mem.readInt(u64, rest[8..16], .big) else word(rest, .big);
        if (size < start or size > rest.len) break;
        const end: usize = @intCast(size);
        if (std.mem.eql(u8, rest[4..8], name)) {
            if (left == 0) return rest[start..end];
            left -= 1;
        }
        rest = rest[end..];
    }
    return error.MissingBox;
}

// The fourth track is timed metadata. One item holds a TIFF directory with
// the same table. Lossless and compact RAW share this layout.
fn readCr3(data: []const u8, out: *Corrections) !void {
    const movie = try box(data, "moov", 0);
    const track = try box(movie, "trak", 3);
    const samples = try box(try box(try box(track, "mdia", 0), "minf", 0), "stbl", 0);
    const offsets = try box(samples, "co64", 0);
    const sizes = try box(samples, "stsz", 0);
    if (offsets.len < 16 or sizes.len < 8) return error.InvalidTrack;
    const offset = std.math.cast(usize, std.mem.readInt(u64, offsets[8..16], .big)) orelse return error.InvalidTrack;
    var rest = try region(data, offset, word(sizes[4..], .big));
    while (rest.len >= 20) {
        const size: usize = word(rest, .little);
        if (size < 12 or size > rest.len) return error.InvalidTrack;
        const item = rest[0..size];
        rest = rest[size..];
        if (size < 30 or short(item[4..], .little) != 9 or word(item[16..], .little) != 0x927c) continue;
        const maker = try Directory.init(item[20..], .little, 8);
        try canon(maker.find(0x4015) orelse return, &out.carried);
        out.adjustable = out.carried.distortion;
        return;
    }
}

fn read(data: []const u8) !Corrections {
    var out = Corrections{};
    if (data.len < 16) return error.UnsupportedFile;
    if (std.mem.eql(u8, data[4..12], "ftypcrx ")) {
        try readCr3(data, &out);
    } else {
        const order: std.lang.Endian = if (std.mem.startsWith(u8, data, "II*\x00")) .little else if (std.mem.startsWith(u8, data, "MM\x00*")) .big else return error.UnsupportedFile;
        const root = try Directory.init(data, order, word(data[4..], order));
        const make = root.find(271) orelse "";
        if (root.find(50706) != null) {
            try readDng(root, &out);
        } else if (std.mem.startsWith(u8, make, "NIKON")) {
            try readNikon(root, &out);
        } else if (std.mem.startsWith(u8, make, "SONY")) {
            try readSony(root, &out);
        } else if (std.mem.startsWith(u8, make, "Canon")) {
            const exif = try root.child(34665, 0);
            const maker = try Directory.init(data, order, try exif.pointer(37500));
            if (maker.find(0x4015)) |table| try canon(table, &out.carried);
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
        var set = Set{ .distortion = @import("sony_distortion.zig").embedded(&input) != null };
        _ = input.lateralCA() catch return set;
        set.chromatic = true;
        return set;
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
