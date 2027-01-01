const std = @import("std");
const d = @import("develop.zig");
const scene = @import("import_scene.zig");

pub fn apply(picture: *d.Picture, settings: d.Settings, _: std.mem.Allocator) !void {
    // As for Monochrome, saturation cannot colour the grey. Preserve the paper.
    if (settings.film.paper != null) return;
    const amount = settings.saturation;
    const variable = picture.local.has("saturation");
    if (amount == 0 and !variable) return;
    if (!(@abs(amount) <= 100)) return error.InvalidSaturation;
    try d.parallel(picture, amount, rows);
}

fn rows(amount: f32, picture: *d.Picture, first: usize, end: usize) void {
    for (picture.rows(first, end), first * picture.width..) |*rgb, i| {
        const slider = picture.local.amount("saturation", i, amount);
        if (slider == 0) continue;
        const factor = 1 + slider / 100;
        const y: f32 = @floatCast(scene.luminance(.{ rgb[0], rgb[1], rgb[2] }));
        for (rgb) |*value| value.* = y + (value.* - y) * factor;
    }
}
