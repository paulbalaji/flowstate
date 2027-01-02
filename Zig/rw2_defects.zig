//! Recover single sites and small groups of zero markers in Panasonic V4.
const std = @import("std");

pub const Repair = struct { site: usize, phase: usize, value: u16 };

// Read original codes throughout. The caller keeps them for damage detection.
pub fn find(allocator: std.mem.Allocator, raw: []const u16, stride: usize, crop: [4]usize, black: [4]u16, white: u16) ![]Repair {
    const left, const top, const width, const height = crop;
    if (width < 5 or height < 5) return &.{};
    var repairs: std.ArrayList(Repair) = .empty;
    errdefer repairs.deinit(allocator);
    for (top + 2..top + height - 2) |y| {
        const row = raw[y * stride ..][left + 2 .. left + width - 2];
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u16, row, start, 0)) |offset| {
            start = offset + 1;
            const x = left + 2 + offset;
            const site = y * stride + x;
            const phase = 2 * (y & 1) + (x & 1);
            const floor = black[phase];
            if (floor == 0) continue;
            const threshold = floor + (white - floor) / 24;
            const same = [8]u16{
                raw[site - 2 * stride - 2], raw[site - 2 * stride],     raw[site - 2 * stride + 2],
                raw[site - 2],              raw[site + 2],              raw[site + 2 * stride - 2],
                raw[site + 2 * stride],     raw[site + 2 * stride + 2],
            };
            var sum: u32 = 0;
            var count: u32 = 0;
            for (same) |value| {
                if (value == 0) continue;
                if (value <= threshold) break;
                sum += value;
                count += 1;
            } else {
                // Another phase can be missing within the same small dot.
                // Leave wider gaps and shadows for the ordinary decoder.
                if (count >= 7) try repairs.append(allocator, .{
                    .site = (y - top) * width + x - left,
                    .phase = phase,
                    .value = @intCast((sum + count / 2) / count),
                });
            }
        }
    }
    return repairs.toOwnedSlice(allocator);
}

test "Panasonic repair fills a lone zero and a small group without levelling a shadow or gap" {
    const t = std.testing;
    const w = 24;
    var raw: [w * w]u16 = @splat(900);
    raw[5 * w + 5] = 0;
    raw[7 * w + 9] = 1800;
    raw[11 * w + 11] = 0;
    raw[11 * w + 13] = 0;
    raw[15 * w + 11] = 0;
    raw[15 * w + 13] = 120;
    raw[19 * w + 7] = 0;
    raw[19 * w + 9] = 0;
    raw[19 * w + 11] = 0;
    raw[22 * w + 5] = 0;
    const fixes = try find(t.allocator, &raw, w, .{ 1, 1, w - 2, w - 2 }, @splat(128), 4095);
    defer t.allocator.free(fixes);
    try t.expectEqual(5, fixes.len);
    try t.expectEqual(4 * (w - 2) + 4, fixes[0].site);
    try t.expectEqual(900, fixes[0].value);
    try t.expectEqual(10 * (w - 2) + 10, fixes[1].site);
    try t.expectEqual(10 * (w - 2) + 12, fixes[2].site);
    try t.expectEqual(18 * (w - 2) + 6, fixes[3].site);
    try t.expectEqual(18 * (w - 2) + 10, fixes[4].site);
    try t.expectEqual(0, raw[5 * w + 5]);
}
