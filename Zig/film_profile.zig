//! A table is immutable while in use. The serial distinguishes a rebuilt
//! table at the same address from the one that produced cached pixels.
const std = @import("std");
const film = @import("film.zig");
const mixer = @import("mixer.zig");
const alloc = std.heap.page_allocator;
var serial = std.atomic.Value(u64).init(0);

pub const Profile = extern struct {
    table: ?*const film.Table = null,
    serial: u64 = 0,
    strength: f32 = 0,
    mono: u32 = 0,

    pub fn apply(self: Profile, light: [3]f32) [3]f32 {
        return self.table.?.blend(light, self.strength, self.mono != 0);
    }
};

// Apply the mix to the light before exposing the negative. Doing this at
// the grid points keeps the tint of the paper and shares it with Metal.
const Mix = struct {
    wheel: mixer.Wheel,

    pub fn apply(self: *const Mix, light: [3]f64) [3]f64 {
        const guide = @import("sdr_profile.zig").narrow(light);
        const factor = @import("grey_mix.zig").factor(&self.wheel, guide, @floatCast(@import("import_scene.zig").luminance(light)));
        return .{ light[0] * factor, light[1] * factor, light[2] * factor };
    }
};

pub export fn sg_film_build(name: [*:0]const u8, push: f64, amounts: *const [8]f32, out: *Profile) bool {
    const key = std.meta.stringToEnum(film.Key, std.mem.span(name)) orelse return false;
    if (!(push >= 0 and push <= 2)) return false;
    const mono = @tagName(key)[0] == 'b';
    const table = alloc.create(film.Table) catch return false;
    if (mono and !std.mem.allEqual(f32, amounts, 0)) {
        var controls: [8]@import("develop.zig").Control = undefined;
        for (&controls, amounts) |*c, v| c.* = .{ .hue = 0, .saturation = 0, .luminance = v };
        const adjustment = Mix{ .wheel = mixer.wheel(controls) catch {
            alloc.destroy(table);
            return false;
        } };
        table.adjusted(key, push, film.edge, &adjustment);
    } else table.build(key, push);
    out.* = .{ .table = table, .serial = serial.fetchAdd(1, .monotonic) + 1, .strength = 1, .mono = @intFromBool(mono) };
    return true;
}

pub export fn sg_film_release(table: *const film.Table) void {
    alloc.destroy(table);
}

test "film Strength mixes in lightness and Frost retains its tint with a mix" {
    const light = [3]f32{ 0.18, 0.07, 0.03 };
    var plain: Profile = .{};
    try std.testing.expect(sg_film_build("b4", 0, &@splat(0), &plain));
    defer sg_film_release(plain.table.?);
    var edited: Profile = .{};
    try std.testing.expect(sg_film_build("b4", 0, &@splat(35), &edited));
    defer sg_film_release(edited.table.?);
    const full = edited.apply(light);
    try std.testing.expect(@abs(full[1] - plain.apply(light)[1]) > 0.01);
    try std.testing.expect(full[2] > full[0]);
    edited.strength = 0;
    const grey = edited.apply(light);
    try std.testing.expectEqual(grey[0], grey[2]);
    edited.strength = 0.5;
    for (grey, full, edited.apply(light)) |a, b, mid| {
        const pow = std.math.pow;
        const expected = pow(f32, (pow(f32, a, 1.0 / 2.2) + pow(f32, b, 1.0 / 2.2)) / 2, 2.2);
        try std.testing.expectApproxEqAbs(expected, mid, 1e-6);
    }
}
