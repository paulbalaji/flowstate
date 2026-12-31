// DNG 1.4, one uncompressed LinearRaw IFD. All payloads and tile arrays
// precede the pixels so a seek never targets an unfinished directory.
const std = @import("std");
const profiles = @import("profiles");

pub const edge = 256;
pub const tile_bytes = edge * edge * 6;

const Directory = struct {
    bytes: []u8,
    entries: u16 = 0,
    next: u32 = 512,

    fn field(self: *Directory, tag: u16, kind: u16, count: u32, value: u32) void {
        const row = self.bytes[10 + 12 * self.entries ..][0..12];
        std.mem.writeInt(u16, row[0..2], tag, .little);
        std.mem.writeInt(u16, row[2..4], kind, .little);
        std.mem.writeInt(u32, row[4..8], count, .little);
        std.mem.writeInt(u32, row[8..12], value, .little);
        self.entries += 1;
    }

    fn block(self: *Directory, tag: u16, kind: u16, count: u32, data: []const u8) void {
        self.field(tag, kind, count, self.next);
        @memcpy(self.bytes[self.next..][0..data.len], data);
        self.next += @intCast((data.len + 1) & ~@as(usize, 1));
    }

    fn ratios(self: *Directory, tag: u16, values: []const f64) void {
        self.field(tag, if (tag == 50728) 5 else 10, @intCast(values.len), self.next);
        for (values) |v| {
            std.mem.writeInt(i32, self.bytes[self.next..][0..4], @intFromFloat(@round(v * 1000000)), .little);
            std.mem.writeInt(i32, self.bytes[self.next + 4 ..][0..4], 1000000, .little);
            self.next += 8;
        }
    }
};

pub fn header(allocator: std.mem.Allocator, width: u32, height: u32, tiles: u32, profile: u32, neutral: [3]f32, ev: f32) ![]u8 {
    const start = 1024 + tiles * 8;
    const bytes = try allocator.alloc(u8, start);
    @memset(bytes, 0);
    @memcpy(bytes[0..8], "II*\x00\x08\x00\x00\x00");
    var dir = Directory{ .bytes = bytes };
    dir.field(254, 4, 1, 0);
    dir.field(256, 4, 1, width);
    dir.field(257, 4, 1, height);
    dir.block(258, 3, 3, std.mem.asBytes(&[3]u16{ 16, 16, 16 }));
    dir.field(259, 3, 1, 1);
    dir.field(262, 3, 1, 34892);
    dir.field(274, 3, 1, 1);
    dir.field(277, 3, 1, 3);
    dir.field(284, 3, 1, 1);
    dir.field(322, 4, 1, edge);
    dir.field(323, 4, 1, edge);
    dir.field(324, 4, tiles, if (tiles == 1) start else 1024);
    dir.field(325, 4, tiles, if (tiles == 1) tile_bytes else 1024 + 4 * tiles);
    for (0..tiles) |i| {
        std.mem.writeInt(u32, bytes[1024 + i * 4 ..][0..4], start + @as(u32, @intCast(i)) * tile_bytes, .little);
        std.mem.writeInt(u32, bytes[1024 + tiles * 4 + i * 4 ..][0..4], tile_bytes, .little);
    }
    dir.field(50706, 1, 4, 0x401);
    dir.field(50707, 1, 4, 0x101);
    const name = "flowstate panorama\x00";
    dir.block(50708, 2, name.len, name);
    dir.block(50717, 4, 3, std.mem.asBytes(&[3]u32{ 65535, 65535, 65535 }));
    const p = switch (profile) {
        1 => profiles.arw,
        2 => profiles.cr3,
        else => profiles.all_sensors,
    };
    dir.ratios(50721, &p.matrix1.?);
    dir.ratios(50722, &p.matrix2.?);
    dir.ratios(50728, &.{ neutral[0], neutral[1], neutral[2] });
    dir.ratios(50730, &.{ev});
    dir.field(50778, 3, 1, p.illuminant1.?);
    dir.field(50779, 3, 1, p.illuminant2.?);
    if (p.forward1) |m| dir.ratios(50964, &m);
    if (p.forward2) |m| dir.ratios(50965, &m);
    std.mem.writeInt(u16, bytes[8..10], dir.entries, .little);
    return bytes;
}
