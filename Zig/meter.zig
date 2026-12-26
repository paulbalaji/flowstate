//! Auto and the eyedropper. Measure a picture drawn before any edits, in linear
//! light, and choose the settings to draw next. The caller draws them and asks
//! again, so every answer has been seen in the picture itself.
const std = @import("std");
const Vec = @Vector(4, f32);

// Keep these types in sync with include/meter.h.
const Picture = extern struct {
    pixels: ?[*]const u8,
    width: usize,
    height: usize,
    row_bytes: usize,
    wide: bool,

    fn valid(self: *const Picture) bool {
        const pixel: usize = if (self.wide) 8 else 4;
        return self.pixels != null and self.width > 0 and self.height > 0 and self.width <= 1 << 16 and self.height <= 1 << 16 and
            self.row_bytes >= self.width * pixel and (!self.wide or (@intFromPtr(self.pixels.?) | self.row_bytes) % 2 == 0);
    }

    fn same(self: *const Picture, other: *const Picture) bool {
        return self.width == other.width and self.height == other.height and self.wide == other.wide;
    }

    fn encoded(self: *const Picture, x: usize, y: usize) Vec {
        const row = self.pixels.? + y * self.row_bytes;
        if (self.wide) {
            const p: *const [4]u16 = @ptrCast(@alignCast(row + 8 * x));
            return @as(Vec, @floatFromInt(@as(@Vector(4, u16), p.*))) / @as(Vec, @splat(65535));
        }
        const p: *const [4]u8 = row[4 * x ..][0..4];
        return @as(Vec, @floatFromInt(@as(@Vector(4, u8), p.*))) / @as(Vec, @splat(255));
    }

    fn linear(self: *const Picture, code: Vec) Vec {
        // Zero stays zero through the logarithm's guard.
        const safe = @max(code, @as(Vec, @splat(1e-9)));
        if (self.wide) return @exp2(@log2(safe) * @as(Vec, @splat(461.0 / 256.0)));
        const toe = code / @as(Vec, @splat(12.92));
        const curve = @exp2(@log2((safe + @as(Vec, @splat(0.055))) / @as(Vec, @splat(1.055))) * @as(Vec, @splat(2.4)));
        return @select(f32, code <= @as(Vec, @splat(0.04045)), toe, curve);
    }

    fn light(self: *const Picture, rgb: Vec) f32 {
        const weights: Vec = if (self.wide) .{ 0.288037, 0.711877, 0.000086, 0 } else .{ 0.2126, 0.7152, 0.0722, 0 };
        return @reduce(.Add, rgb * weights);
    }
};

// A channel at its limit has lost its colour. Black is also what Transform and
// lens corrections leave outside the photo.
fn state(code: Vec) enum { usable, bright, dark } {
    const most = @max(code[0], code[1], code[2]);
    return if (most >= 0.992) .bright else if (most <= 0) .dark else .usable;
}

const done = 0;
const draw = 1;
const coloured = 2;
const bright = 3;
const dark = 4;
const invalid = 5;

const Grid = struct {
    step: usize,

    // Enough for either measurement, whatever the picture's size.
    fn init(p: *const Picture) Grid {
        return .{ .step = std.math.sqrt((p.width * p.height - 1) / 100_000) + 1 };
    }
};

const Reading = struct { rgb: [3]f64, share: f64 };

// The reference picture decides which pixels count, so that they stay the same
// while the settings move.
fn patch(reference: *const Picture, picture: *const Picture, area: [4]f64) error{ Bright, Dark }!Reading {
    const w: f64 = @floatFromInt(picture.width);
    const h: f64 = @floatFromInt(picture.height);
    const left: usize = @intFromFloat(@min(w - 1, @round(area[0] * w)));
    const top: usize = @intFromFloat(@min(h - 1, @round(area[1] * h)));
    const right = @max(left + 1, @as(usize, @intFromFloat(@round(area[2] * w))));
    const bottom = @max(top + 1, @as(usize, @intFromFloat(@round(area[3] * h))));
    var sum: @Vector(4, f64) = @splat(0);
    var count: [3]usize = @splat(0);
    for (top..bottom) |row| for (left..right) |column| {
        const kind = state(reference.encoded(column, row));
        count[@backingInt(kind)] += 1;
        if (kind == .usable) sum += @floatCast(picture.linear(picture.encoded(column, row)));
    };
    const n = count[0];
    if (2 * n < count[0] + count[1] + count[2]) return if (count[1] > count[2]) error.Bright else error.Dark;
    const mean = sum / @as(@Vector(4, f64), @splat(@floatFromInt(n)));
    if (picture.light(@floatCast(mean)) < 0.001) return error.Dark;
    return .{ .rgb = .{ mean[0], mean[1], mean[2] }, .share = 1 };
}

// Colours close to neutral decide Auto, mostly along the line from daylight to
// tungsten. They must outweigh the camera's own reading, so a photo of one strong
// colour keeps As Shot.
fn overall(reference: *const Picture, picture: *const Picture) error{ Bright, Dark }!Reading {
    const step = Grid.init(picture).step;
    var sum: @Vector(4, f64) = @splat(0);
    var weight: f64 = 0;
    var count: [3]usize = @splat(0);
    var y = step / 2;
    while (y < picture.height) : (y += step) {
        var x = step / 2;
        while (x < picture.width) : (x += step) {
            const code = reference.encoded(x, y);
            const kind = state(code);
            count[@backingInt(kind)] += 1;
            if (kind != .usable) continue;
            const rgb = reference.linear(code);
            const level = reference.light(rgb);
            if (level < 0.005) continue;
            const logs = @log(@max(rgb, @as(Vec, @splat(1e-5))));
            const warm = (logs[0] - logs[2]) / 2;
            const green = logs[1] - (logs[0] + logs[2]) / 2;
            const near = @exp(-(warm * warm) / (0.35 * 0.35) - (green * green) / (0.1 * 0.1));
            // Weigh colours, not light. A bright sky must not decide alone.
            sum += @floatCast(picture.linear(picture.encoded(x, y)) * @as(Vec, @splat(near / level)));
            weight += near;
        }
    }
    const n = count[0];
    if (100 * n < count[0] + count[1] + count[2]) return if (count[1] > count[2]) error.Bright else error.Dark;
    if (weight <= 0) return .{ .rgb = @splat(1), .share = 0 };
    return .{ .rgb = .{ sum[0], sum[1], sum[2] }, .share = weight / (weight + 0.25 * @as(f64, @floatFromInt(n))) };
}

// Solve for two colour ratios in Temp (as mired, where equal steps look equal)
// and Tint. Learn the slopes from the picture, since the profile changes them.
const White = extern struct {
    temperature: f64,
    tint: f64,
    highest: f64,
    count: u32 = 0,
    goal: [2]f64 = @splat(0),
    at: [2]f64 = @splat(0),
    cast: [2]f64 = @splat(0),
    slope: [2][2]f64 = @splat(@splat(0)),

    fn set(self: *White, next: [2]f64) c_int {
        self.temperature = 1e6 / next[0];
        self.tint = next[1];
        return draw;
    }

    fn step(self: *White, reading: Reading, tolerance: f64) c_int {
        const rgb = reading.rgb;
        const least = 1e-3 * @max(rgb[0], rgb[1], rgb[2]);
        const g = @log(@max(least, rgb[1]));
        const cast = [2]f64{ @log(@max(least, rgb[0])) - g, @log(@max(least, rgb[2])) - g };
        const now = [2]f64{ 1e6 / self.temperature, self.tint };
        defer self.count += 1;
        if (self.count == 0) {
            for (&self.goal, cast) |*goal, c| goal.* = (1 - reading.share) * c;
        }
        const off = [2]f64{ cast[0] - self.goal[0], cast[1] - self.goal[1] };
        if (@max(@abs(off[0]), @abs(off[1])) < tolerance) return done;
        const low = [2]f64{ 1e6 / self.highest, -150 };
        const high = [2]f64{ 1e6 / 2000.0, 150 };
        switch (self.count) {
            0 => {
                self.at = now;
                self.cast = off;
                return self.set(.{ if (now[0] + 15 > high[0]) now[0] - 15 else now[0] + 15, now[1] });
            },
            1 => {
                for (&self.slope, off, self.cast) |*row, a, b| row[0] = (a - b) / (now[0] - self.at[0]);
                return self.set(.{ self.at[0], if (self.at[1] + 15 > high[1]) self.at[1] - 15 else self.at[1] + 15 });
            },
            2 => for (&self.slope, off, self.cast) |*row, a, b| {
                row[1] = (a - b) / (now[1] - self.at[1]);
            },
            else => {
                // Broyden: correct the slopes along the step just taken.
                const moved = [2]f64{ now[0] - self.at[0], now[1] - self.at[1] };
                const length = moved[0] * moved[0] + moved[1] * moved[1];
                if (length < 1e-6 or self.count > 14) return coloured;
                for (&self.slope, off, self.cast) |*row, a, b| {
                    const miss = (a - b - row[0] * moved[0] - row[1] * moved[1]) / length;
                    row[0] += miss * moved[0];
                    row[1] += miss * moved[1];
                }
                self.at = now;
                self.cast = off;
            },
        }
        const s = self.slope;
        const det = s[0][0] * s[1][1] - s[0][1] * s[1][0];
        if (!(@abs(det) > 1e-9)) return coloured;
        const move = [2]f64{
            (s[1][1] * self.cast[0] - s[0][1] * self.cast[1]) / det,
            (s[0][0] * self.cast[1] - s[1][0] * self.cast[0]) / det,
        };
        var next: [2]f64 = undefined;
        for (&next, self.at, move, low, high) |*v, from, by, a, b| v.* = std.math.clamp(from - std.math.clamp(by, -120, 120), a, b);
        return self.set(next);
    }
};

// Middle grey is L* 50. Average lightness, not light, so a small bright area
// does not decide for the whole photo.
const middle = 0.5;
const Exposure = extern struct {
    exposure: f64 = 0,
    count: u32 = 0,
    low: f64 = -3,
    high: f64 = 3,
    under: f64 = 0,
    over: f64 = 0,

    fn step(self: *Exposure, reference: *const Picture, picture: *const Picture) c_int {
        const grid = Grid.init(picture).step;
        var sum: f64 = 0;
        var bins: [256]u32 = @splat(0);
        var count: [3]usize = @splat(0);
        var y = grid / 2;
        while (y < picture.height) : (y += grid) {
            var x = grid / 2;
            while (x < picture.width) : (x += grid) {
                const kind = state(reference.encoded(x, y));
                count[@backingInt(kind)] += 1;
                if (kind != .usable) continue;
                const light = std.math.clamp(picture.light(picture.linear(picture.encoded(x, y))), 0, 1);
                const lightness = if (light > 0.008856) 1.16 * std.math.cbrt(light) - 0.16 else 9.033 * light;
                sum += lightness;
                bins[@intFromFloat(lightness * 255)] += 1;
            }
        }
        const n = count[0];
        if (100 * n < count[0] + count[1] + count[2]) return if (count[1] > count[2]) bright else dark;
        var off = sum / @as(f64, @floatFromInt(n)) - middle;
        const mean = off + middle;
        if (self.exposure > 0) {
            // Brighten only until one pixel in a hundred comes close to white.
            var above: usize = 0;
            var bin: usize = 256;
            while (bin > 0 and 100 * above <= n) {
                bin -= 1;
                above += bins[bin];
            }
            off = @max(off, @as(f64, @floatFromInt(bin)) / 255 - 0.97);
        }
        defer self.count += 1;
        const now = self.exposure;
        if (@abs(off) < 0.004 or self.count > 12) return done;
        if (off < 0) {
            if (now >= self.high) return done;
            self.low = now;
            self.under = off;
        } else {
            if (now <= self.low) return done;
            self.high = now;
            self.over = off;
        }
        if (self.high - self.low < 0.01) {
            // Stay below the highlight limit.
            self.exposure = self.low;
            return done;
        }
        const width = self.high - self.low;
        var next = if (self.under < 0 and self.over > 0)
            self.low + width * self.under / (self.under - self.over)
        else
            now + 3 * std.math.log2(middle / @max(0.02, mean));
        // Halve the interval when the line does not.
        if (self.count > 3 and self.count % 2 == 0) next = self.low + width / 2;
        self.exposure = if (self.under == 0 or self.over == 0)
            std.math.clamp(next, self.low, self.high)
        else
            std.math.clamp(next, self.low + 0.05 * width, self.high - 0.05 * width);
        return draw;
    }
};

pub export fn sg_meter_white(search: ?*White, reference: ?*const Picture, picture: ?*const Picture, area: ?*const [4]f64) c_int {
    const s = search orelse return invalid;
    const a = reference orelse return invalid;
    const b = picture orelse return invalid;
    if (!a.valid() or !b.valid() or !a.same(b) or !(s.highest >= 2000 and s.temperature >= 2000 and s.temperature <= s.highest and @abs(s.tint) <= 150)) return invalid;
    if (area) |r| if (!(r[0] >= 0 and r[0] <= r[2] and r[2] <= 1 and r[1] >= 0 and r[1] <= r[3] and r[3] <= 1)) return invalid;
    const reading = (if (area) |r| patch(a, b, r.*) else overall(a, b)) catch |err| return switch (err) {
        error.Bright => bright,
        error.Dark => dark,
    };
    // Eight bits resolve half a per cent at best.
    const status = s.step(reading, if (b.wide) 0.004 else 0.012);
    // Auto stops at the end of Temp or Tint. Only a picked area must be neutral.
    return if (status == coloured and area == null) done else status;
}

pub export fn sg_meter_exposure(search: ?*Exposure, reference: ?*const Picture, picture: ?*const Picture) c_int {
    const s = search orelse return invalid;
    const a = reference orelse return invalid;
    const b = picture orelse return invalid;
    if (!a.valid() or !b.valid() or !a.same(b) or !std.math.isFinite(s.exposure)) return invalid;
    if (s.count == 0) s.* = .{};
    return s.step(a, b);
}

// A camera whose white, exposure and tone curve are known exactly.
const Scene = struct {
    pixels: []const [3]f64,
    out: [][4]u16,

    fn render(self: Scene, ev: f64, temperature: f64, tint: f64) Picture {
        const warm = (1e6 / temperature - 200) * 0.0035;
        const gain = [3]f64{ @exp(-warm + tint * 0.002), @exp(-tint * 0.004), @exp(warm + tint * 0.002) };
        for (self.pixels, self.out) |rgb, *out| {
            for (0..3) |c| {
                const v = rgb[c] * gain[c] * @exp2(ev);
                // A shoulder, like every camera profile has.
                const tone = if (rgb[c] >= 1) 1 else v * 1.5 / (1 + v * 0.5);
                out[c] = @intFromFloat(@round(std.math.pow(f64, std.math.clamp(tone, 0, 1), 256.0 / 461.0) * 65535));
            }
            out[3] = 65535;
        }
        return .{ .pixels = @ptrCast(self.out.ptr), .width = 32, .height = self.out.len / 32, .row_bytes = 256, .wide = true };
    }

    fn white(self: Scene, base: [][4]u16, area: ?*const [4]f64, highest: f64) !White {
        const reference = (Scene{ .pixels = self.pixels, .out = base }).render(0, 5000, 0);
        var search = White{ .temperature = 5000, .tint = 0, .highest = highest };
        for (0..20) |_| {
            const picture = self.render(0, search.temperature, search.tint);
            switch (sg_meter_white(&search, &reference, &picture, area)) {
                done => return search,
                draw => {},
                coloured => return error.Coloured,
                bright => return error.Bright,
                dark => return error.Dark,
                else => return error.Invalid,
            }
        }
        return error.Endless;
    }

    fn exposure(self: Scene, base: [][4]u16) !struct { f64, Picture } {
        const reference = (Scene{ .pixels = self.pixels, .out = base }).render(0, 5000, 0);
        var search = Exposure{};
        for (0..20) |_| {
            const picture = self.render(search.exposure, 5000, 0);
            switch (sg_meter_exposure(&search, &reference, &picture)) {
                done => return .{ search.exposure, self.render(search.exposure, 5000, 0) },
                draw => {},
                bright => return error.Bright,
                dark => return error.Dark,
                else => return error.Invalid,
            }
        }
        return error.Endless;
    }
};

test "the eyedropper leaves its area neutral or says why it cannot" {
    var pixels: [32 * 32][3]f64 = undefined;
    var out: [32 * 32][4]u16 = undefined;
    var base: [32 * 32][4]u16 = undefined;
    const scene = Scene{ .pixels = &pixels, .out = &out };
    const centre = [4]f64{ 0.45, 0.45, 0.55, 0.55 };
    // Daylight to deep tungsten and green, from near black to near white.
    for ([_][3]f64{ .{ 0.3, 0.3, 0.3 }, .{ 0.5, 0.3, 0.1 }, .{ 0.2, 0.3, 0.6 }, .{ 0.2, 0.3, 0.2 }, .{ 0.004, 0.003, 0.002 }, .{ 0.7, 0.8, 0.75 } }) |colour| {
        @memset(&pixels, colour);
        for (0..pixels.len) |i| {
            // Noise, and a clipped edge that must not count.
            for (&pixels[i]) |*v| v.* *= if (i % 2 == 0) 0.96 else 1.04;
            if (i % 32 == 14) pixels[i] = @splat(1);
        }
        const found = try scene.white(&base, &centre, 50000);
        const rounded = scene.render(0, @round(found.temperature), @round(found.tint));
        const reference = (Scene{ .pixels = &pixels, .out = &base }).render(0, 5000, 0);
        const rgb = (try patch(&reference, &rounded, centre)).rgb;
        try std.testing.expect(@max(rgb[0], rgb[1], rgb[2]) / @min(rgb[0], rgb[1], rgb[2]) < 1.012);
    }
    for ([_]struct { [3]f64, anyerror }{
        .{ .{ 0.9, 0.05, 0.02 }, error.Coloured }, .{ .{ 1, 1, 1 }, error.Bright }, .{ .{ 1, 0.4, 0.4 }, error.Bright }, .{ .{ 0, 0, 0 }, error.Dark },
    }) |case| {
        @memset(&pixels, case[0]);
        try std.testing.expectError(case[1], scene.white(&base, &centre, 50000));
    }
}

test "Auto stays bounded from black to white and ignores one strong colour" {
    var pixels: [32 * 32][3]f64 = undefined;
    var out: [32 * 32][4]u16 = undefined;
    var base: [32 * 32][4]u16 = undefined;
    const scene = Scene{ .pixels = &pixels, .out = &out };
    // A ramp from shadow to highlight at every overall level.
    var previous: f64 = 4;
    for ([_]f64{ 0.0005, 0.005, 0.03, 0.1, 0.3, 0.9 }) |level| {
        for (&pixels, 0..) |*p, i| p.* = @splat(level * (0.1 + 0.9 * @as(f64, @floatFromInt(i % 32)) / 31));
        const ev, const picture = try scene.exposure(&base);
        try std.testing.expect(ev <= previous and @abs(ev) <= 3);
        previous = ev;
        var near_white: usize = 0;
        for (out) |p| near_white += @intFromBool(p[1] > 64500);
        try std.testing.expect(ev <= 0 or near_white * 50 <= out.len);
        _ = picture;
    }
    // A dark room with a bright window keeps the window.
    for (&pixels, 0..) |*p, i| p.* = @splat(if (i % 32 < 3) 0.8 else 0.01);
    const window, _ = try scene.exposure(&base);
    try std.testing.expect(window > 0 and window < 2);

    // Mostly grey under tungsten light: remove most of the cast. All leaves or
    // all sunset: keep As Shot within a few mired.
    for (&pixels, 0..) |*p, i| p.* = if (i % 4 == 0) .{ 0.1, 0.3, 0.05 } else .{ 0.36, 0.3, 0.22 };
    const room = try scene.white(&base, null, 50000);
    try std.testing.expect(room.temperature < 4600 and room.temperature > 3500);
    for ([_][3]f64{ .{ 0.1, 0.3, 0.05 }, .{ 0.7, 0.2, 0.03 } }) |colour| {
        @memset(&pixels, colour);
        const kept = try scene.white(&base, null, 50000);
        try std.testing.expect(@abs(1e6 / kept.temperature - 200) < 12 and @abs(kept.tint) < 6);
    }
    // A blue cast beyond the highest Temp stops there. The eyedropper refuses it.
    @memset(&pixels, .{ 0.2, 0.25, 0.32 });
    try std.testing.expectApproxEqAbs(6000, (try scene.white(&base, null, 6000)).temperature, 1);
    try std.testing.expectError(error.Coloured, scene.white(&base, &.{ 0, 0, 1, 1 }, 6000));
    for ([_]struct { f64, anyerror }{ .{ 1, error.Bright }, .{ 0, error.Dark } }) |case| {
        @memset(&pixels, @splat(case[0]));
        try std.testing.expectError(case[1], scene.white(&base, null, 50000));
        try std.testing.expectError(case[1], scene.exposure(&base));
    }
}
