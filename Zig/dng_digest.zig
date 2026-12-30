//! Identify the picture independently of the placement of TIFF data.
//! Only the supported camera readers can qualify a file. Never rely on
//! a digest claimed by the writer of the new file.
const std = @import("std");
const dng = @import("dng_warp.zig");
const short = dng.short;
const word = dng.word;
const region = dng.region;
const Dir = enum { root, sensor, auxiliary, preview, exif, ricoh, apple, leica };
const Hash = std.crypto.hash.sha2.Sha256;

pub export fn sg_dng_digest(bytes: [*]const u8, len: usize, check_clock: bool, out: *[32]u8) bool {
    const data = bytes[0..len];
    const order = dng.byteOrder(data) catch return false;
    inline for (.{
        @import("gr3_dng.zig").parse,
        @import("iphone_dng.zig").parse,
        @import("iphone_mosaic.zig").parse,
        @import("r6_mosaic.zig").Five.read,
        @import("r6_mosaic.zig").rawIfd,
        dng.q3Strip,
    }) |parse| {
        if (parse(data)) |_| break else |_| {}
    } else return false;
    var state = Digest{ .order = order, .budget = len * 2, .check_clock = check_clock };
    state.hash.update(data[0..4]);
    state.directory(data, word(data[4..], order), .root) catch return false;
    state.hash.final(out);
    return true;
}

const Digest = struct {
    hash: Hash = .init(.{}),
    order: std.lang.Endian,
    budget: usize,
    check_clock: bool,

    fn add(self: *Digest, value: []const u8) !void {
        if (value.len > self.budget) return error.InvalidDirectory;
        self.budget -= value.len;
        var size: [8]u8 = undefined;
        std.mem.writeInt(u64, &size, value.len, .little);
        self.hash.update(&size);
        self.hash.update(value);
    }

    // Recurse only from IFD0 to its direct children and from EXIF to a
    // recognised maker note. Include each tag, type, count and value by
    // default. A mask is another image, even when Develop ignores it.
    fn directory(self: *Digest, data: []const u8, offset: usize, dir: Dir) anyerror!void {
        const order = self.order;
        const count: usize = short(try region(data, offset, 2), order);
        if (count > 1024) return error.InvalidDirectory;
        const table = try region(data, offset, 6 + count * 12);
        if (word(table[table.len - 4 ..], order) != 0) return error.UnknownChain;
        const rows = std.mem.bytesAsSlice([12]u8, table[2 .. table.len - 4]);
        const ifd = dng.Ifd{ .data = data, .order = order, .rows = rows };
        const image = dir == .sensor or dir == .auxiliary or (dir == .root and ifd.find(330) == null);
        try self.add(&.{@backingInt(dir)});
        var prior: ?u16 = null;
        for (rows) |*row| {
            const tag = short(row, order);
            if (prior != null and tag <= prior.?) return error.InvalidDirectory;
            prior = tag;
            const kind = short(row[2..], order);
            const n: usize = word(row[4..], order);
            const size = n * @as(usize, switch (kind) {
                1, 2, 6, 7 => 1,
                3, 8 => 2,
                4, 9, 11 => 4,
                5, 10, 12, 16, 17 => 8,
                else => return error.UnknownType,
            });
            const ptr = word(row[8..], order);
            const value = if (size <= 4) row[8..][0..size] else try region(data, ptr, size);
            switch (dir) {
                .apple, .leica, .ricoh => {
                    // Ricoh's private JPEG length and offset.
                    if (dir == .ricoh and (tag == 3 or tag == 4)) continue;
                },
                else => {
                    switch (tag) {
                        269, 270, 282, 283, 285, 296, 305, 306, 315, 316, 33432 => continue, // TIFF description, resolution, software, date and credits
                        700, 33723, 34377 => continue, // XMP, IPTC, Photoshop
                        18246, 18249, 40091...40095 => continue, // Ratings and Windows text
                        // Check for damage only if the project recorded a valid clock.
                        // A missing or already malformed date never identified the picture.
                        36867 => {
                            if (self.check_clock and (kind != 2 or n != 20 or value[19] != 0 or
                                @import("capture.zig").parse(value[0..19]) == null)) return error.InvalidExif;
                            continue;
                        },
                        36868, 36880...36882, 37510, 37520...37522 => continue, // EXIF dates and comment
                        50966...50971, 59932 => continue, // Preview details and padding
                        34665 => {
                            if (dir != .root or kind != 4 or n != 1) return error.InvalidExif;
                            try self.directory(data, ptr, .exif);
                            continue;
                        },
                        330 => {
                            if (dir != .root or kind != 4 or n == 0 or n > 64) return error.InvalidChildren;
                            for (0..n) |i| {
                                const child = word(value[i * 4 ..], order);
                                const sub = try dng.Ifd.init(data, order, child);
                                const role = word(try sub.read(254, 4, 1), order);
                                if (i == 0 and role != 0) return error.InvalidSensor;
                                try self.directory(data, child, if (i == 0) .sensor else if (role == 1) .preview else .auxiliary);
                            }
                            continue;
                        },
                        37500, 50740 => {
                            // Leica offsets are file-relative. Apple and Ricoh use the start of the note.
                            const note = dir == .exif and tag == 37500 and kind == 7;
                            if (note and std.mem.startsWith(u8, value, "LEICA\x00\x0a\x00")) {
                                try self.directory(data, @as(usize, ptr) + 8, .leica);
                            } else if (note and std.mem.startsWith(u8, value, "Apple iOS\x00\x00\x01MM")) {
                                try self.directory(value, 14, .apple);
                            } else if (dir == .root and tag == 50740 and kind == 1 and std.mem.startsWith(u8, value, "RICOH\x00II")) {
                                try self.directory(value, 8, .ricoh);
                            } else {
                                try self.add(row[0..8]);
                                try self.add(value);
                            }
                            continue;
                        },
                        34853, 40965, 50933 => {
                            if (dir != .root or tag != 34853 or kind != 4 or n != 1) return error.UnknownPointer;
                            // GPS is descriptive. Do not skip unknown GPS extensions.
                            const gps: usize = short(try region(data, ptr, 2), order);
                            const fields = try region(data, ptr, 6 + gps * 12);
                            if (gps > 32 or word(fields[fields.len - 4 ..], order) != 0) return error.InvalidGPS;
                            for (0..gps) |i| if (short(fields[2 + 12 * i ..], order) > 31) return error.InvalidGPS;
                            continue;
                        },
                        else => {},
                    }
                    if (image and (tag == 273 or tag == 324)) continue;
                    if (!image and (dir == .root or dir == .preview)) switch (tag) {
                        256...259, 262, 273, 277...279, 284, 322...325, 513, 514, 529...532 => continue,
                        else => {},
                    };
                },
            }
            try self.add(row[0..8]);
            try self.add(value);
        }
        try self.add(&.{});
        if (!image) return;
        const tiled = ifd.find(324) != null;
        if (tiled and ifd.find(273) != null) return error.Ambiguous;
        const tag: u16 = if (tiled) 324 else 273;
        const n = word((ifd.find(tag) orelse return error.MissingPixels)[4..], order);
        if (n == 0 or n > 1_000_000) return error.InvalidCount;
        const offsets = try ifd.read(tag, 4, n);
        const sizes = try ifd.read(if (tiled) 325 else 279, 4, n);
        for (0..n) |i| {
            const size = word(sizes[4 * i ..], order);
            if (size == 0) return error.Empty;
            try self.add(try region(data, word(offsets[4 * i ..], order), size));
        }
    }
};

test "a relocated strip and new preview keep the picture, a different sensor, interpretation or unknown tag does not" {
    const original = @import("gr3_dng.zig").fixture();
    var expected: [32]u8 = undefined;
    var actual: [32]u8 = undefined;
    try std.testing.expect(sg_dng_digest(&original, original.len, true, &expected));
    var moved = original ++ original[656..660].*;
    dng.field(&moved, 250, .little, 273, 4, 1, original.len);
    @memset(moved[656..660], 0);
    moved[448] = 2;
    dng.field(&moved, 462, .little, 256, 4, 1, 640);
    try std.testing.expect(sg_dng_digest(&moved, moved.len, true, &actual));
    try std.testing.expectEqual(expected, actual);
    for ([_]usize{ 661, 54, 576, 624, 608, 462 }) |offset| {
        var changed = moved;
        if (offset == 462) {
            dng.field(&changed, 462, .little, 65000, 4, 1, 640);
        } else changed[offset] ^= if (offset == 54) @as(u8, 7) else 1;
        try std.testing.expect(!sg_dng_digest(&changed, changed.len, true, &actual) or !std.mem.eql(u8, &expected, &actual));
    }
}

test "DNG picture check allows an absent or shifted capture time but rejects a damaged one" {
    var data: [698]u8 = @splat(0);
    data[0..660].* = @import("gr3_dng.zig").fixture();
    var hash: [32]u8 = undefined;
    try std.testing.expect(sg_dng_digest(&data, data.len, true, &hash));
    data[8] += 1;
    @memmove(data[82..166], data[70..154]);
    dng.field(&data, 70, .little, 34665, 4, 1, 660);
    data[660] = 1;
    dng.field(&data, 662, .little, 36867, 2, 20, 678);
    @memcpy(data[678..697], "2026:05:01 10:00:00");
    try std.testing.expect(sg_dng_digest(&data, data.len, true, &hash));
    const before = hash;
    data[690] = '1';
    try std.testing.expect(sg_dng_digest(&data, data.len, true, &hash));
    try std.testing.expectEqual(before, hash);
    data[678] = ' ';
    try std.testing.expect(!sg_dng_digest(&data, data.len, true, &hash));
    try std.testing.expect(sg_dng_digest(&data, data.len, false, &hash));
    try std.testing.expectEqual(before, hash);
}
