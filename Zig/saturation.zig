const std = @import("std");
const d = @import("develop.zig");
const scene = @import("import_scene.zig");

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    const amount = settings.saturation;
    if (amount == 0) return;
    if (!(@abs(amount) <= 100)) return error.InvalidSaturation;
    try d.parallel(picture, 1 + amount / 100, rows);
}

fn rows(factor: f32, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end)) |*rgb| {
        const y: f32 = @floatCast(scene.luminance(.{ rgb[0], rgb[1], rgb[2] }));
        for (rgb) |*value| value.* = y + (value.* - y) * factor;
    }
}
