// A DNG copy keeps every strip, tile, SubIFD and maker note at its original
// offset. Append a new IFD0 and packet, then redirect only the header.
const std = @import("std");
const tiff = @import("dng_warp.zig");
const alloc = std.heap.c_allocator;
const invalid = error.InvalidDng;

const Directory = struct {
    order: std.lang.Endian,
    rows: []const [12]u8,
    next: []const u8,
    packet: []const u8,

    fn read(data: []const u8) !Directory {
        const order = try tiff.byteOrder(data);
        const offset: usize = tiff.word(data[4..], order);
        const root = try tiff.Ifd.init(data, order, offset);
        if ((try root.read(50706, 1, 4))[0] != 1) return invalid;
        if (root.find(274) != null) _ = try root.read(274, 3, 1);
        const next = try tiff.region(data, offset + 2 + root.rows.len * 12, 4);
        var packet: []const u8 = &.{};
        if (root.find(700)) |row| {
            const kind = tiff.short(row[2..], order);
            const count = tiff.word(row[4..], order);
            if ((kind != 1 and kind != 7) or count <= 4 or count > 8 << 20) return invalid;
            packet = try tiff.region(data, tiff.word(row[8..], order), count);
        }
        return .{ .order = order, .rows = root.rows, .next = next, .packet = packet };
    }

    fn embed(self: Directory, data: []const u8, xmp: []const u8, orientation: u16) ![]u8 {
        if (data.len > std.math.maxInt(u32) or xmp.len <= 4 or xmp.len > 8 << 20) return invalid;
        const order = self.order;
        const count = self.rows.len + @as(usize, @intFromBool(self.packet.len == 0));
        const offset = std.mem.alignForward(usize, data.len, 2);
        const start = offset + 6 + count * 12;
        if (count > 1024 or start + xmp.len > std.math.maxInt(u32)) return invalid;
        const copy = try alloc.alloc(u8, start + xmp.len);
        @memcpy(copy[0..data.len], data);
        // Nothing points at the old packet any more, but it can hold a name that was cleared.
        if (self.packet.len != 0) @memset(copy[@intFromPtr(self.packet.ptr) - @intFromPtr(data.ptr) ..][0..self.packet.len], 0);
        if (offset != data.len) copy[data.len] = 0;
        std.mem.writeInt(u32, copy[4..8], @intCast(offset), order);
        std.mem.writeInt(u16, copy[offset..][0..2], @intCast(count), order);
        var out = copy[offset + 2 ..];
        var inserted = false;
        for (self.rows) |*row| {
            const tag = tiff.short(row, order);
            // DNGVersion (50706) always sorts after XMP (700).
            if (!inserted and tag >= 700) {
                std.mem.writeInt(u16, out[0..2], 700, order);
                std.mem.writeInt(u16, out[2..4], 1, order);
                std.mem.writeInt(u32, out[4..8], @intCast(xmp.len), order);
                std.mem.writeInt(u32, out[8..12], @intCast(start), order);
                inserted = true;
                out = out[12..];
            }
            if (tag == 700) continue;
            @memcpy(out[0..12], row);
            if (tag == 274) std.mem.writeInt(u16, out[8..10], orientation, order);
            out = out[12..];
        }
        @memcpy(out[0..4], self.next);
        @memcpy(out[4..], xmp);
        return copy;
    }
};

pub export fn sg_dng_packet(bytes: [*]const u8, len: usize, size: *usize) ?[*]const u8 {
    const dir = Directory.read(bytes[0..len]) catch return null;
    size.* = dir.packet.len;
    return if (dir.packet.len == 0) bytes else dir.packet.ptr;
}

pub export fn sg_dng_embed(bytes: [*]const u8, len: usize, xml: [*]const u8, n: usize, orientation: u16, size: *usize) ?[*]u8 {
    const dir = Directory.read(bytes[0..len]) catch return null;
    const copy = dir.embed(bytes[0..len], xml[0..n], orientation) catch return null;
    size.* = copy.len;
    return copy.ptr;
}

test "replacing XMP on a big-endian copy preserves the next IFD and rejects a truncated packet" {
    const source = "MM\x00\x2a\x00\x00\x00\x08" ++ "\x00\x02" ++
        "\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00" ++
        "\xc6\x12\x00\x01\x00\x00\x00\x04\x01\x04\x00\x00" ++
        "\x00\x00\x00\x26" ++ "\x00\x00\x00\x00\x00\x00";
    const original = try Directory.read(source);
    const first = try original.embed(source, "<first/>", 3);
    defer alloc.free(first);
    const written = try Directory.read(first);
    try std.testing.expectError(error.InvalidOffset, Directory.read(first[0 .. first.len - 1]));
    const second = try written.embed(first, "<second/>", 8);
    defer alloc.free(second);
    const result = try Directory.read(second);
    try std.testing.expectEqualSlices(u8, "<second/>", result.packet);
    try std.testing.expect(std.mem.indexOf(u8, second, "<first/>") == null);
    try std.testing.expectEqualSlices(u8, original.next, result.next);
    try std.testing.expectEqual(3, result.rows.len);
    try std.testing.expectEqual(8, tiff.short(result.rows[0][8..], result.order));
    try std.testing.expectEqualSlices(u8, source[8..], second[8..source.len]);
}

test "a turned copy has the digest that its original predicts, and any other change shows" {
    const digest = @import("dng_digest.zig").sg_dng_digest;
    const original = @import("gr3_dng.zig").fixture();
    var plain: [32]u8 = undefined;
    var expected: [32]u8 = undefined;
    var actual: [32]u8 = undefined;
    try std.testing.expect(digest(&original, original.len, 0, &plain));
    for ([_]u16{ 1, 3, 6, 8 }) |turn| {
        var size: usize = 0;
        const copy = (sg_dng_embed(&original, original.len, "<turned/>", 9, turn, &size) orelse return error.TestUnexpectedResult)[0..size];
        defer alloc.free(copy);
        try std.testing.expect(digest(&original, original.len, turn, &expected));
        try std.testing.expect(digest(copy.ptr, copy.len, 0, &actual));
        try std.testing.expectEqual(expected, actual);
        try std.testing.expectEqual(turn == 1, std.mem.eql(u8, &plain, &actual));
        // Another turn than the one asked for, and a changed sensor byte.
        try std.testing.expect(digest(&original, original.len, 9 - turn, &expected));
        try std.testing.expect(!std.mem.eql(u8, &expected, &actual));
        copy[656] ^= 1;
        try std.testing.expect(!digest(copy.ptr, copy.len, 0, &expected) or !std.mem.eql(u8, &expected, &actual));
    }
}
