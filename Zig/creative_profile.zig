//! User-supplied DNG big tables. Decode once when the preset is read.
//! No camera or profile files are accessed when the stages run.
const std = @import("std");
const d = @import("develop.zig");
const dcp = @import("dcp.zig");
const maps = @import("dcp_map.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const invalid = error.InvalidTable;
const limit = 4 << 20;
const RGB = [3]f32;

extern fn uncompress2([*]u8, *c_ulong, [*]const u8, *c_ulong) c_int;

fn word(bytes: Str, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn real(bytes: Str, offset: usize) f64 {
    return @bitCast(std.mem.readInt(u64, bytes[offset..][0..8], .little));
}

pub fn unpack(a: Allocator, encoded: Str, digest: Str) ![]u8 {
    const digits = comptime blk: {
        var map: [256]u8 = @splat(255);
        for ("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?`'|()[]{}@%$#", 0..) |ch, i| map[ch] = i;
        break :blk map;
    };
    const buf = try a.alloc(u8, encoded.len + 4);
    defer a.free(buf);
    var n: usize = 0;
    var place: u64 = 1;
    var value: u64 = 0;
    var count: usize = 0;
    for (encoded) |ch| {
        if (std.ascii.isWhitespace(ch)) continue;
        if (digits[ch] == 255) return invalid;
        value += place * digits[ch];
        place *= 85;
        count += 1;
        if (count == 5) {
            if (value > std.math.maxInt(u32)) return invalid;
            std.mem.writeInt(u32, buf[n..][0..4], @intCast(value), .little);
            n += 4;
            place = 1;
            value = 0;
            count = 0;
        }
    }
    if (count != 0) {
        if (count == 1 or value >= @as(u64, 1) << @intCast(8 * (count - 1))) return invalid;
        std.mem.writeInt(u32, buf[n..][0..4], @intCast(value), .little);
        n += count - 1;
    }
    if (n <= 4) return invalid;
    var length: c_ulong = word(buf, 0);
    if (length < 24 or length > limit) return invalid;
    const raw = try a.alloc(u8, length);
    errdefer a.free(raw);
    var consumed: c_ulong = n - 4;
    if (uncompress2(raw.ptr, &length, buf[4..].ptr, &consumed) != 0 or length != raw.len or consumed != n - 4) return invalid;
    // The XMP identifier is the fingerprint of the uncompressed table.
    var fingerprint: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(raw, &fingerprint, .{});
    if (!std.ascii.eqlIgnoreCase(digest, &std.fmt.bytesToHex(fingerprint, .lower))) return invalid;
    return raw;
}

fn range(bytes: Str, offset: usize, amount: f64) !f64 {
    if (bytes.len != offset + 16 and bytes.len != offset + 20) return invalid;
    if (bytes.len == offset + 20 and word(bytes, offset + 16) != 0) return error.UnsupportedTable;
    const low = real(bytes, offset);
    const high = real(bytes, offset + 8);
    if (!(low >= 0 and low <= 1 and high >= 1 and high <= 2)) return invalid;
    return std.math.clamp(amount, low, high);
}

pub fn hsv(bytes: []u8, amount: f64) !dcp.Table {
    if (bytes.len < 24 or word(bytes, 0) != 0) return invalid;
    const h: usize = word(bytes, 8);
    const s: usize = word(bytes, 12);
    const v: usize = word(bytes, 16);
    if (h < 1 or h > 360 or s < 2 or s > 256 or v < 1 or v > 256) return invalid;
    const end = 20 + h * s * v * 12;
    if (bytes.len < end + 4 or word(bytes, end) > 1) return invalid;
    const weight = switch (word(bytes, 4)) {
        1 => if (bytes.len == end + 4) amount else return invalid,
        2 => try range(bytes, end + 4, amount),
        else => return error.UnsupportedTable,
    };
    const table = dcp.Table{ .hues = h, .sats = s, .vals = v, .srgb = word(bytes, end) == 1, .bytes = bytes[20..end], .endian = .little };
    for (0..h * s * v) |i| {
        const entry = bytes[20 + i * 12 ..][0..12];
        for (0..3) |c| {
            const x: f32 = @bitCast(word(entry, c * 4));
            if (c == 0) {
                if (!(@abs(x) <= 180)) return invalid;
            } else if (!(x >= 0 and x <= 1000) or (c == 2 and i % s == 0 and x != 1)) return invalid;
            const base: f64 = if (c == 0) 0 else 1;
            const y: f32 = @floatCast(base + weight * (x - base));
            std.mem.writeInt(u32, entry[4 * c ..][0..4], @bitCast(y), .little);
        }
    }
    return table;
}

const Matrix = [3]RGB;

fn convert(matrix: Matrix, pixel: RGB) RGB {
    var result: RGB = undefined;
    inline for (&result, matrix) |*dst, row| dst.* = row[0] * pixel[0] + row[1] * pixel[1] + row[2] * pixel[2];
    return result;
}

// D50-adapted transforms from linear ProPhoto to sRGB and Adobe RGB and back.
pub const spaces = [_][2]Matrix{
    .{
        .{ .{ 2.034076, -0.727334, -0.306742 }, .{ -0.228813, 1.231730, -0.002917 }, .{ -0.008570, -0.153287, 1.161857 } },
        .{ .{ 0.529346, 0.330073, 0.140581 }, .{ 0.098374, 0.873461, 0.028165 }, .{ 0.016883, 0.117673, 0.865444 } },
    },
    .{
        .{ .{ 1.389521, -0.169320, -0.220201 }, .{ -0.228813, 1.231730, -0.002917 }, .{ -0.017637, -0.096265, 1.113902 } },
        .{ .{ 0.740176, 0.113207, 0.146617 }, .{ 0.137555, 0.833071, 0.029374 }, .{ 0.023607, 0.073788, 0.902605 } },
    },
};

const Transfer = [4097]f32;
fn sample(t: *const Transfer, x: f32) f32 {
    const p = std.math.clamp(x, 0, 1) * 4096;
    const i: usize = @min(4095, @as(usize, @intFromFloat(p)));
    return t[i] + (p - @as(f32, @floatFromInt(i))) * (t[i + 1] - t[i]);
}

pub const Table = struct {
    grid: []RGB,
    n: usize,
    space: u32,
    extend: bool,
    encode: Transfer = undefined,
    decode: Transfer = undefined,

    pub fn init(a: Allocator, bytes: Str, amount: f64) !*Table {
        if (bytes.len < 16 or word(bytes, 0) != 1) return invalid;
        if (word(bytes, 4) != 1) return error.UnsupportedTable;
        const dims = word(bytes, 8);
        const n: usize = word(bytes, 12);
        if (n < 2 or !((dims == 1 and n <= 4096) or (dims == 3 and n <= 32))) return invalid;
        const count = if (dims == 1) n else n * n * n;
        const end = 16 + count * 6;
        const weight = try range(bytes, end + 12, amount);
        const space = word(bytes, end);
        const gamma = word(bytes, end + 4);
        const gamut = word(bytes, end + 8);
        if (space > 2 or gamma > 3 or gamut > 1) return error.UnsupportedTable;
        const self = try a.create(Table);
        self.* = .{ .grid = try a.alloc(RGB, count), .n = n, .space = space, .extend = gamut == 1 };
        for (&self.encode, &self.decode, 0..) |*enc, *dec, i| {
            const x = @as(f64, @floatFromInt(i)) / 4096;
            const power: f64 = if (gamma == 2) 1.8 else 2.2;
            enc.* = @floatCast(switch (gamma) {
                0 => x,
                1 => maps.encode(x),
                else => std.math.pow(f64, x, 1 / power),
            });
            dec.* = @floatCast(switch (gamma) {
                0 => x,
                1 => maps.decode(x),
                else => std.math.pow(f64, x, power),
            });
        }
        for (self.grid, 0..) |*pixel, i| {
            const indices: [3]usize = if (dims == 1) @splat(i) else .{ i / (n * n), i / n % n, i % n };
            for (pixel, indices, 0..) |*channel, axis, c| {
                const delta = std.mem.readInt(u16, bytes[16 + i * 6 + c * 2 ..][0..2], .little);
                const code: u16 = @truncate((axis * 65535 + n / 2) / (n - 1));
                const base = @as(f64, @floatFromInt(axis)) / @as(f64, @floatFromInt(n - 1));
                const value = @as(f64, @floatFromInt(code +% delta)) / 65535;
                channel.* = @floatCast(base + weight * (value - base));
            }
        }
        return self;
    }

    fn interpolate(self: *const Table, rgb: RGB) RGB {
        var lo: [3]usize = undefined;
        var t: RGB = undefined;
        inline for (0..3) |c| {
            const x = sample(&self.encode, rgb[c]) * @as(f32, @floatFromInt(self.n - 1));
            lo[c] = @min(self.n - 2, @as(usize, @intFromFloat(x)));
            t[c] = x - @as(f32, @floatFromInt(lo[c]));
        }
        var result: RGB = undefined;
        if (self.grid.len == self.n) {
            inline for (0..3) |c| result[c] = self.grid[lo[c]][c] + t[c] * (self.grid[lo[c] + 1][c] - self.grid[lo[c]][c]);
        } else {
            // Tetrahedral interpolation. Visit the four corners in descending
            // fractional coordinate order, with blue the fastest axis.
            var axis = [3]usize{ 0, 1, 2 };
            inline for (.{ .{ 0, 1 }, .{ 1, 2 }, .{ 0, 1 } }) |pair| {
                if (t[axis[pair[0]]] < t[axis[pair[1]]]) std.mem.swap(usize, &axis[pair[0]], &axis[pair[1]]);
            }
            const stride = [3]usize{ self.n * self.n, self.n, 1 };
            var i = (lo[0] * self.n + lo[1]) * self.n + lo[2];
            result = self.grid[i];
            inline for (axis) |c| {
                const j = i + stride[c];
                inline for (0..3) |k| result[k] += t[c] * (self.grid[j][k] - self.grid[i][k]);
                i = j;
            }
        }
        return result;
    }

    fn map(self: *const Table, pixel: RGB) RGB {
        const rgb = if (self.space == 2) pixel else convert(spaces[self.space][0], pixel);
        var result = self.interpolate(rgb);
        inline for (0..3) |c| {
            result[c] = sample(&self.decode, result[c]);
            if (self.extend or self.space == 2) result[c] += rgb[c] - std.math.clamp(rgb[c], 0, 1);
        }
        return if (self.space == 2) result else convert(spaces[self.space][1], result);
    }
};

pub const Profile = struct {
    colour: ?dcp.Table = null,
    rgb: ?*const Table = null,
    curves: [4]d.Curve = @splat(.{}),

    fn colourRows(table: dcp.Table, picture: *d.Picture, first: usize, end: usize) void {
        for (picture.rows(first, end)) |*pixel| {
            const r, const g, const b = pixel.*;
            const result = maps.apply(table, .{ r, g, b });
            inline for (0..3) |c| pixel[c] += @as(f32, @floatCast(result[c])) - std.math.clamp(pixel[c], 0, 1);
        }
    }

    fn rgbRows(table: *const Table, picture: *d.Picture, first: usize, end: usize) void {
        for (picture.rows(first, end)) |*pixel| pixel.* = table.map(pixel.*);
    }
};

pub fn apply(picture: *d.Picture, settings: d.Settings, scratch: Allocator) !void {
    const profile = settings.profile orelse return;
    if (profile.colour) |table| try d.parallel(picture, table, Profile.colourRows);
    try @import("tone_curves.zig").apply(picture, .{ .curves = profile.curves }, scratch);
    if (profile.rgb) |table| try d.parallel(picture, table, Profile.rgbRows);
}
