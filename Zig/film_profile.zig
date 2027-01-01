//! A table is immutable while in use. The serial distinguishes a rebuilt
//! table at the same address from the one that produced cached pixels.
const std = @import("std");
const film = @import("film.zig");
const PictureLight = @import("picture_light.zig").PictureLight;
const mixer = @import("mixer.zig");
const alloc = std.heap.page_allocator;
var serial = std.atomic.Value(u64).init(0);

pub const Profile = extern struct {
    table: ?*const film.Table = null,
    serial: u64 = 0,
    strength: f32 = 0,
    paper: ?*const film.Tint = null,

    pub fn paperColour(self: Profile, rgb: [3]f32) [3]f32 {
        const paper = self.paper orelse return rgb;
        const y: f32 = @floatCast(@import("import_scene.zig").luminance(.{ rgb[0], rgb[1], rgb[2] }));
        const u = 256 * @sqrt(std.math.clamp(y, 0, 1));
        const i: usize = @min(255, @as(usize, @intFromFloat(u)));
        const t = u - @as(f32, @floatFromInt(i));
        var result: [3]f32 = undefined;
        for (&result, paper[i], paper[i + 1]) |*v, a, b| v.* = y * (1 + self.strength * (a + t * (b - a)));
        return result;
    }

    pub fn paperRows(self: Profile, pic: *@import("develop.zig").Picture, first: usize, end: usize) void {
        for (pic.rows(first, end)) |*rgb| rgb.* = self.paperColour(rgb.*);
    }

    pub fn apply(self: Profile, light: [3]f32) [3]f32 {
        return self.table.?.blend(light, self.strength, self.paper != null, false);
    }

    pub fn picture(self: Profile, value: [3]f32) [3]f32 {
        return self.table.?.blend(value, self.strength, self.paper != null, true);
    }
};

// Apply the mix to the light before exposing the negative. Doing this at
// the grid points keeps the tint of the paper and shares it with Metal.
const Mix = struct {
    wheel: ?mixer.Wheel = null,
    source: ?PictureLight = null,

    pub fn apply(self: *const Mix, sample: [3]f64, at: [3]usize) [3]f64 {
        // For JPEG, HEIC and TIFF the table runs over the picture's codes.
        // Undo Colour once per grid point, before exposing the negative.
        var light = sample;
        if (self.source) |*source| {
            var code: @Vector(3, f32) = @floatFromInt(@as(@Vector(3, usize), at));
            // The blue edge at zero green is outside P3. There the
            // inverse can return a bright blue for an almost black code.
            // Extend P3's blue to that edge so its neighbours interpolate
            // against the same brightness. Leave the interior untouched.
            if (at[1] == 0 and at[2] > at[0]) {
                const r, const g, _ = @import("gamut.zig").display_p3;
                const det = r[0] * g[1] - r[1] * g[0];
                const red = (r[1] * g[2] - r[2] * g[1]) / det;
                const green = (r[2] * g[0] - r[0] * g[2]) / det;
                code[0] = @max(code[0], code[2] * @as(f32, @floatCast(@exp2(@log2(red) * (256.0 / 461.0)))));
                code[1] = code[2] * @as(f32, @floatCast(@exp2(@log2(green) * (256.0 / 461.0))));
            }
            light = @as(@Vector(3, f64), @floatCast(filmLight(source, code / @as(@Vector(3, f32), @splat(film.edge - 1)))));
        }
        if (self.wheel == null) return light;
        const guide = @import("sdr_profile.zig").narrow(light);
        const factor = @import("grey_mix.zig").factor(&self.wheel.?, guide, @floatCast(@import("import_scene.zig").luminance(light)));
        return .{ light[0] * factor, light[1] * factor, light[2] * factor };
    }
};

// In saturated blues, undo tone per channel and taper excess red towards violet.
// Reversing Colour's hue correction here would print a band across smooth skies.
fn filmLight(source: *const PictureLight, code: @Vector(3, f32)) @Vector(3, f32) {
    const decode = &@import("sdr_profile.zig").tables().decode;
    var picture: [3]f64 = undefined;
    for (&picture, @as([3]f32, code)) |*v, c| v.* = decode[@round(c * 65535)];
    const red, const green, const blue = picture;
    if (@max(red, green) >= 0.7 * blue) return source.at(code);

    const amount = @import("colour.zig").smooth((0.7 - @max(red, green) / blue) / 0.3);
    var light: [3]f64 = undefined;
    for (&light, picture) |*v, c| v.* = source.colour.unresponse(c);
    const r, const g, const b = light;
    const excess = r - g;
    light[0] -= @max(0, @min(excess / 2, ((b - g) / 2 - excess) / 3));
    if (amount < 1) {
        for (&light, @as([3]f32, source.at(code))) |*v, x| v.* = x + amount * (v.* - x);
    }
    return @floatCast(@as(@Vector(3, f64), light));
}

pub export fn sg_film_build(name: [*:0]const u8, push: f64, amounts: *const [8]f32, finished: bool, out: *Profile) bool {
    const key = std.meta.stringToEnum(film.Key, std.mem.span(name)) orelse return false;
    if (!(push >= 0 and push <= 2)) return false;
    const mono = @tagName(key)[0] == 'b';
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var adjustment = Mix{};
    if (finished) adjustment.source = PictureLight.init(arena.allocator(), 0) catch return false;
    if (mono and !std.mem.allEqual(f32, amounts, 0)) {
        var controls: [8]@import("develop.zig").Control = undefined;
        for (&controls, amounts) |*c, v| c.* = .{ .hue = 0, .saturation = 0, .luminance = v };
        adjustment.wheel = mixer.wheel(controls) catch return false;
    }
    const table = alloc.create(film.Table) catch return false;
    if (finished or adjustment.wheel != null) {
        table.adjusted(key, push, film.edge, &adjustment);
    } else table.build(key, push);
    if (mono) table.paper = film.paperTint(key, push);
    out.* = .{ .table = table, .serial = serial.fetchAdd(1, .monotonic) + 1, .strength = 1, .paper = if (mono) &table.paper else null };
    return true;
}

pub export fn sg_film_release(table: *const film.Table) void {
    alloc.destroy(table);
}

test "film Strength mixes in lightness and Frost retains its tint with a mix" {
    const light = [3]f32{ 0.18, 0.07, 0.03 };
    var plain: Profile = .{};
    try std.testing.expect(sg_film_build("b4", 0, &@splat(0), false, &plain));
    defer sg_film_release(plain.table.?);
    var edited: Profile = .{};
    try std.testing.expect(sg_film_build("b4", 0, &@splat(35), false, &edited));
    defer sg_film_release(edited.table.?);
    // The last interval reads both 255 and 256, including above white.
    for ([_]f32{ 1, 2 }) |white| {
        for (edited.paperColour(@splat(white))) |channel| try std.testing.expectApproxEqAbs(white, channel, 0.0001);
    }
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

test "film soft blues near black stay near black on a finished picture" {
    var profile = Profile{};
    try std.testing.expect(sg_film_build("n1", 0, &@splat(0), true, &profile));
    defer sg_film_release(profile.table.?);
    const decode = &@import("sdr_profile.zig").tables().decode;
    // A near-black JPEG with a little blue borrowed a bright corner of
    // the table. Its blue reached 10665 in 16-bit ProPhoto, even without grain.
    const dark = profile.picture(.{ @floatCast(decode[1022]), @floatCast(decode[1022]), @floatCast(decode[1700]) });
    try std.testing.expect(dark[2] < decode[4096]);
}

test "film profiles keep a finished blue sky free of bands" {
    // Seven 16-bit ProPhoto samples along each of six sky gradients,
    // concentrated where blue reaches its shoulder before red and green.
    const lines = [_][7][3]u16{
        .{ .{ 17143, 13588, 44612 }, .{ 22406, 19346, 56905 }, .{ 23764, 20923, 59997 }, .{ 25105, 22679, 62734 }, .{ 26128, 24906, 63757 }, .{ 26963, 27015, 64082 }, .{ 32943, 37988, 64403 } },
        .{ .{ 20986, 17809, 53610 }, .{ 24854, 22290, 62293 }, .{ 25447, 23341, 63177 }, .{ 25929, 24428, 63611 }, .{ 26485, 25956, 63872 }, .{ 27186, 27502, 64162 }, .{ 31697, 36241, 64360 } },
        .{ .{ 19368, 15958, 49886 }, .{ 23921, 21059, 60267 }, .{ 24971, 22435, 62389 }, .{ 25617, 23683, 63283 }, .{ 26325, 25463, 63788 }, .{ 27047, 27102, 64100 }, .{ 31576, 35806, 64368 } },
        .{ .{ 20807, 17608, 53152 }, .{ 24475, 21805, 61494 }, .{ 25200, 22863, 62850 }, .{ 25734, 23962, 63413 }, .{ 26289, 25325, 63795 }, .{ 26840, 26696, 64033 }, .{ 30904, 34917, 64334 } },
        .{ .{ 18994, 15404, 49174 }, .{ 23387, 20374, 59245 }, .{ 24505, 21724, 61712 }, .{ 25352, 23117, 63196 }, .{ 26160, 25131, 63756 }, .{ 26964, 27076, 64064 }, .{ 32363, 37192, 64387 } },
        .{ .{ 20151, 16800, 51730 }, .{ 25080, 22610, 62731 }, .{ 25802, 24115, 63455 }, .{ 26300, 25349, 63803 }, .{ 27053, 27146, 64119 }, .{ 27791, 28847, 64239 }, .{ 32410, 37075, 64363 } },
    };
    const decode = &@import("sdr_profile.zig").tables().decode;
    for (std.enums.values(film.Key)) |key| {
        var profile = Profile{};
        try std.testing.expect(sg_film_build(@tagName(key), 0, &@splat(0), true, &profile));
        defer sg_film_release(profile.table.?);
        for (lines, 0..) |line, i| {
            var print: [line.len][3]f32 = undefined;
            for (line, &print) |code, *p| {
                p.* = profile.picture(.{ @floatCast(decode[code[0]]), @floatCast(decode[code[1]]), @floatCast(decode[code[2]]) });
            }
            for (@import("gamut.zig").srgb, 0..) |row, channel| {
                var values: [line.len]f64 = undefined;
                for (print, &values) |p, *v| {
                    const x = row[0] * p[0] + row[1] * p[1] + row[2] * p[2];
                    v.* = 255 * @import("dcp_map.zig").encode(std.math.clamp(x, 0, 1));
                }
                // A peak or a dip has to turn by more than three steps on both sides.
                for (1..values.len - 1) |j| {
                    const left = values[0..j];
                    const right = values[j + 1 ..];
                    const peak = values[j] - @max(std.mem.min(f64, left), std.mem.min(f64, right));
                    const dip = @min(std.mem.max(f64, left), std.mem.max(f64, right)) - values[j];
                    errdefer std.debug.print("{s} line {d} channel {d}: {any}\n", .{ @tagName(key), i, channel, values });
                    try std.testing.expect(@max(peak, dip) <= 3);
                }
            }
        }
    }
}

test "film colour controls leave only the paper tint at the edited lightness" {
    const d = @import("develop.zig");
    const m = @import("masks.zig");
    const scene = @import("import_scene.zig");
    const points = [_]@import("curve.zig").Point{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = 0.62 }, .{ .x = 1, .y = 1 } };
    const even = m.Component{ .shape = .{ .linear = .{ .start = .{ 1, 0 }, .end = .{ 2, 0 } } } };
    const cases = [_]m.Edits{ .{ .temperature = 70 }, .{ .tint = 80 }, .{ .saturation = 80 }, .{ .hue = 60 } };
    for ([_][*:0]const u8{ "b1", "b2", "b3", "b4" }) |name| {
        var profile = Profile{};
        try std.testing.expect(sg_film_build(name, 0, &@splat(0), false, &profile));
        defer sg_film_release(profile.table.?);
        for (0..14 + cases.len) |i| {
            var settings = d.Settings{ .film = profile };
            var set: ?m.Set = null;
            defer if (set) |*mask| mask.deinit();
            switch (i) {
                0...2 => settings.curves[i + 1] = .{ .points = &points, .count = points.len },
                3...5 => settings.calibration.hue[i - 3] = 70,
                6...8 => settings.calibration.saturation[i - 6] = 75,
                9 => settings.calibration.shadow_tint = 60,
                10 => settings.mixer[5] = .{ .hue = 40, .saturation = 80, .luminance = 10 },
                11 => settings.saturation = 65,
                12 => settings.vibrance = 80,
                13 => settings.grey_mix[4] = 50,
                else => {
                    set = try m.Set.init(&.{.{ .components = &.{even}, .edits = cases[i - 14] }});
                    settings.masks = &set.?;
                },
            }
            var pixels: [8 * 8 * 3]f32 = undefined;
            var pic = d.Picture{ .pixels = &pixels, .width = 8, .height = 8, .full_long_edge = 8 };
            @memset(pic.rows(0, 8), profile.apply(@splat(0.09)));
            try d.apply(&pic, settings, std.testing.allocator);
            const v = pic.rows(4, 5)[4];
            const actual = scene.toLab(.{ v[0], v[1], v[2] });
            // Look up the unedited film at the same L*. Comparing the
            // original pixel instead would confuse a tone change with a cast.
            var low: f32 = 0;
            var high: f32 = 8;
            var plain: [3]f64 = undefined;
            for (0..26) |_| {
                const mid = (low + high) / 2;
                const rgb = profile.apply(@splat(mid));
                plain = scene.toLab(.{ rgb[0], rgb[1], rgb[2] });
                if (plain[0] < actual[0]) low = mid else high = mid;
            }
            errdefer std.debug.print("{s} control {d}: unedited {any}, result {any}\n", .{ name, i, plain, actual });
            try std.testing.expect(std.math.hypot(plain[1] - actual[1], plain[2] - actual[2]) < 0.1);
        }
    }
}

test "film Shadows grade warms Monochrome, Classic and Silver by the same amount" {
    const d = @import("develop.zig");
    const scene = @import("import_scene.zig");
    var reference: f64 = 0;
    for ([_]?[*:0]const u8{ null, "b1", "b2" }) |name| {
        var s = d.Settings{ .black_and_white = name == null };
        if (name) |key| try std.testing.expect(sg_film_build(key, 0, &@splat(0), false, &s.film));
        defer if (s.film.table) |table| sg_film_release(table);
        var warmth: f64 = 0;
        for ([_]f64{ 0, 40 }) |amount| {
            s.grading[0] = .{ .hue = 40, .saturation = amount, .luminance = 0 };
            // Hold lightness fixed at the entrance to the grey step.
            var rgb = [3]f32{ 0.05, 0.05, 0.05 };
            var picture = d.Picture{ .pixels = &rgb, .width = 1, .height = 1, .full_long_edge = 1 };
            try d.apply(&picture, s, std.testing.allocator);
            const lab = scene.toLab(.{ rgb[0], rgb[1], rgb[2] });
            warmth = lab[2] - warmth;
        }
        if (name == null) reference = warmth;
        try std.testing.expect(warmth > 1);
        try std.testing.expectApproxEqRel(reference, warmth, 0.15);
    }
}
