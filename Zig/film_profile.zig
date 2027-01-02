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
    paper: ?*const film.Tint = null,

    pub fn partialPrint(self: Profile) bool {
        return self.paper != null and self.table != null and self.strength < 1;
    }

    pub fn paperColour(self: Profile, rgb: [3]f32) [3]f32 {
        if (self.paper == null) return rgb;
        const y: f32 = @floatCast(@import("import_scene.zig").luminance(.{ rgb[0], rgb[1], rgb[2] }));
        return self.paperLight(y);
    }

    pub fn paperLight(self: Profile, y: f32) [3]f32 {
        const paper = self.paper.?;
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

    pub fn apply(self: Profile, light: [3]f32, base: [3]f32) [3]f32 {
        return self.table.?.blend(light, base, if (self.paper != null) 1 else self.strength, false);
    }

    pub fn picture(self: Profile, value: [3]f32) [3]f32 {
        return self.table.?.blend(value, value, if (self.paper != null) 1 else self.strength, true);
    }
};

// The light behind a finished picture, at the 49³ points that every film asks for. Working it out takes
// 4 seconds of processor time, so it comes with the app. A test works it out again.
const Light = [film.edge][film.edge][film.edge][3]f16;
const finished_light: *align(1) const Light = @ptrCast(@embedFile("films/finished.dat"));

// Apply the mix to the light before exposing the negative. Doing this at
// the grid points keeps the tint of the paper and shares it with Metal.
const Mix = struct {
    wheel: ?mixer.Wheel = null,
    finished: bool = false,

    pub fn apply(self: *const Mix, sample: [3]f64, at: [3]usize) [3]f64 {
        const light: [3]f64 = if (self.finished)
            @as(@Vector(3, f64), @floatCast(@as(@Vector(3, f16), finished_light[at[0]][at[1]][at[2]])))
        else
            sample;
        if (self.wheel == null) return light;
        const guide = @import("sdr_profile.zig").narrow(light);
        const factor = @import("grey_mix.zig").factor(&self.wheel.?, guide, @floatCast(@import("import_scene.zig").luminance(light)));
        return .{ light[0] * factor, light[1] * factor, light[2] * factor };
    }
};

pub export fn sg_film_build(name: [*:0]const u8, push: f64, amounts: *const [8]f32, finished: bool, out: *Profile) bool {
    const key = std.meta.stringToEnum(film.Key, std.mem.span(name)) orelse return false;
    if (!(push >= 0 and push <= 2)) return false;
    const mono = @tagName(key)[0] == 'b';
    var adjustment = Mix{ .finished = finished };
    if (mono and !std.mem.allEqual(f32, amounts, 0)) {
        var controls: [8]@import("develop.zig").Control = undefined;
        for (&controls, amounts) |*c, v| c.* = .{ .hue = 0, .saturation = 0, .luminance = v };
        adjustment.wheel = mixer.wheel(controls) catch return false;
    }
    const table = alloc.create(film.Table) catch return false;
    if (finished or adjustment.wheel != null) {
        table.adjusted(key, push, film.edge, &adjustment);
    } else table.build(key, push);
    table.wheel = adjustment.wheel;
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
    const full = edited.apply(light, light);
    try std.testing.expect(@abs(full[1] - plain.apply(light, light)[1]) > 0.01);
    try std.testing.expect(full[2] > full[0]);
    const grey: f32 = 0.25;
    const y: f32 = @floatCast(@import("import_scene.zig").luminance(.{ full[0], full[1], full[2] }));
    const pow = std.math.pow;
    const expected = pow(f32, (pow(f32, grey, 1.0 / 2.2) + pow(f32, y, 1.0 / 2.2)) / 2, 2.2);
    try std.testing.expectApproxEqAbs(expected, @import("grey_mix.zig").blend(grey, y, 0.5), 1e-6);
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
            @memset(pic.rows(0, 8), profile.apply(@splat(0.09), @splat(0.09)));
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
                const rgb = profile.apply(@splat(mid), @splat(mid));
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

test "film Strength moves smoothly from the plain picture with either B&W Mix" {
    const rgb = @import("rgb_develop.zig");
    const Pixel = [4]u16;
    const input = [_]Pixel{ .{ 43000, 17000, 12000, 65535 }, .{ 6000, 32000, 62000, 65535 }, .{ 7000, 42000, 14000, 65535 } };
    var largest: u16 = 0;
    for (std.enums.values(film.Key)) |key| {
        for ([_]f32{ -60, 60 }) |amount| {
            var p = Profile{};
            try std.testing.expect(sg_film_build(@tagName(key), 0, &@splat(amount), true, &p));
            defer sg_film_release(p.table.?);
            var previous: [input.len]Pixel = undefined;
            for (0..101) |step| {
                p.strength = @as(f32, @floatFromInt(step)) / 100;
                const settings: @import("develop.zig").Settings = if (step > 0) .{ .film = p } else if (p.paper != null)
                    .{ .black_and_white = true, .grey_mix = @splat(amount) }
                else
                    .{};
                var out: [input.len]Pixel = undefined;
                try std.testing.expectEqual(0, rgb.sg_rgb_look(&input, input.len, 1, input.len, &.{ .develop = &settings }, &out, input.len, 1));
                if (step != 0) for (previous, out) |a, b| {
                    for (a, b) |x, y| largest = @max(largest, @max(x, y) - @min(x, y));
                };
                previous = out;
            }
        }
    }
    // Less than one percent of the 16-bit range in a single step.
    try std.testing.expect(largest < 656);
}

fn processor() i128 {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.PROCESS_CPUTIME_ID, &now);
    return @as(i128, now.sec) * std.time.ns_per_s + now.nsec;
}

test "the first film on a finished picture takes no longer than on a RAW" {
    _ = @import("sdr_profile.zig").tables();
    var cost: [2]i128 = undefined;
    for (&cost, [_]bool{ false, true }) |*used, finished| {
        const start = processor();
        var profile: Profile = undefined;
        try std.testing.expect(sg_film_build("n1", 0, &@splat(0), finished, &profile));
        used.* = processor() - start;
        sg_film_release(profile.table.?);
    }
    // Both expose the same negative. Only the light comes from another table.
    errdefer std.debug.print("RAW {d} ms, finished {d} ms\n", .{ @divTrunc(cost[0], 1_000_000), @divTrunc(cost[1], 1_000_000) });
    try std.testing.expect(cost[1] < 4 * cost[0]);
}

/// Works out `finished.dat`.
const Inverse = struct {
    const PictureLight = @import("picture_light.zig").PictureLight;
    source: PictureLight,
    points: *Light,

    fn rows(self: *const Inverse, first: usize, end: usize) void {
        for (first..end) |r| for (0..film.edge) |g| for (0..film.edge) |b| {
            const at = [3]usize{ r, g, b };
            var code: @Vector(3, f32) = @floatFromInt(@as(@Vector(3, usize), at));
            // The blue edge at zero green is outside P3. There the
            // inverse can return a bright blue for an almost black code.
            // Extend P3's blue to that edge so its neighbours interpolate
            // against the same brightness. Leave the interior untouched.
            if (at[1] == 0 and at[2] > at[0]) {
                const red_row, const green_row, _ = @import("gamut.zig").display_p3;
                const det = red_row[0] * green_row[1] - red_row[1] * green_row[0];
                const red = (red_row[1] * green_row[2] - red_row[2] * green_row[1]) / det;
                const green = (red_row[2] * green_row[0] - red_row[0] * green_row[2]) / det;
                code[0] = @max(code[0], code[2] * @as(f32, @floatCast(@exp2(@log2(red) * (256.0 / 461.0)))));
                code[1] = code[2] * @as(f32, @floatCast(@exp2(@log2(green) * (256.0 / 461.0))));
            }
            self.points[r][g][b] = @as(@Vector(3, f16), @floatCast(self.source.at(code / @as(@Vector(3, f32), @splat(film.edge - 1)))));
        };
    }
};

test "the light in finished.dat is what Colour turns into each finished picture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const inverse = Inverse{ .source = try .init(arena.allocator(), 0), .points = try arena.allocator().create(Light) };
    @import("develop.zig").strips(&inverse, film.edge, film.edge, Inverse.rows);
    if (std.c.getenv("FINISHED_LIGHT")) |path| {
        const file = std.c.fopen(path, "wb") orelse return error.FileNotFound;
        defer _ = std.c.fclose(file);
        try std.testing.expectEqual(1, std.c.fwrite(@ptrCast(inverse.points), @sizeOf(Light), 1, file));
        return;
    }
    const then: *align(1) const [film.edge * film.edge * film.edge * 3]f16 = @ptrCast(finished_light);
    // Allow one half-precision step just below white. Both Safe and Fast
    // on arm64 macOS reproduce the shipped table exactly.
    const tolerance: f32 = 1.0 / 2048.0;
    var largest: f32 = 0;
    var channel: usize = 0;
    for (@as(*const [then.len]f16, @ptrCast(inverse.points)), then, 0..) |now, was, i| {
        const difference = @abs(@as(f32, now) - @as(f32, was));
        if (difference > largest or !std.math.isFinite(difference)) {
            largest = difference;
            channel = i;
        }
    }
    errdefer std.debug.print(
        \\The largest linear light difference is {d} at channel {d} (limit {d}).
        \\If Colour was meant to change, write the file again with this command.
        \\FINISHED_LIGHT=$PWD/Zig/films/finished.dat Scripts/zig.sh test-core
        \\
    , .{ largest, channel, tolerance });
    try std.testing.expect(largest <= tolerance);
}
