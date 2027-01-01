//! Film profiles v1. See films/CREDITS.txt for the data and films/CHANGELOG.txt
//! for the changes from spektrafilm. The grid holds signed 1/2.2 powers so
//! interpolating the deep shadows does not wash out the toe of the film.
const std = @import("std");
const develop = @import("develop.zig");

pub const Key = enum { n1, n6, n8, n9, c3, s1, s2, s4, b1, b3, b2, b4 };
pub const edge = 49;
const RGB = [3]f64;
const Pixel = [3]f32;
const Matrix = [3]RGB;
const grey = 0.09176194113184369;

fn axis(i: usize) f64 {
    return (@exp2(@as(f64, @floatFromInt(i)) * (@log2(4097.0) / 48.0)) - 1) / 512;
}

fn dot(a: RGB, b: RGB) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn mix(a: f64, b: f64, t: f64) f64 {
    return a + (b - a) * t;
}

fn power(x: f64, comptime p: f64) f64 {
    if (x == 0) return 0;
    return std.math.copysign(@exp2(@log2(@abs(x)) * p), x);
}

// At a given print density the paper has one tint, even after a channel
// curve or a local colour edit. Sample it by final lightness, independently
// of the negative and the hue of whatever was printed on it.
pub const Tint = [257]Pixel;

pub fn paperTint(key: Key, push: f64) Tint {
    const silver = switch (key) {
        inline .b2, .b4 => |k| Silver.init(@embedFile("films/" ++ @tagName(k) ++ ".dat"), k, push),
        else => return @splat(@splat(0)),
    };
    const p = silver.paper;
    const black = mix(silver.a.black, silver.b.black, silver.t);
    const scale = mix(silver.a.scale, silver.b.scale, silver.t);
    var table: Tint = undefined;
    var i: usize = 511;
    for (&table, 0..) |*delta, k| {
        const x = @as(f64, @floatFromInt(k)) / 256;
        const y = std.math.clamp(x * x / scale + black, p.luminance[512], p.luminance[0]);
        while (i > 0 and p.luminance[i] < y) i -= 1;
        const t = (p.luminance[i] - y) / (p.luminance[i] - p.luminance[i + 1]);
        for (delta, p.colour[i], p.colour[i + 1]) |*v, a, b| v.* = @floatCast(mix(a, b, t) / y - 1);
    }
    return table;
}

pub const Table = struct {
    points: [edge * edge * edge]Pixel,
    paper: Tint = undefined,
    wheel: ?@import("mixer.zig").Wheel = null,

    pub fn build(self: *Table, key: Key, push: f64) void {
        self.generate(key, push, edge);
    }

    pub fn generate(self: *Table, key: Key, push: f64, strips: usize) void {
        self.adjusted(key, push, strips, null);
    }

    pub fn adjusted(self: *Table, key: Key, push: f64, strips: usize, adjustment: anytype) void {
        const stops = std.math.clamp(push, 0, 2);
        switch (key) {
            inline else => |k| {
                const bytes = @embedFile("films/" ++ @tagName(k) ++ ".dat");
                const T = switch (k) {
                    .b1, .b2, .b3, .b4 => Silver,
                    else => Colour,
                };
                const job = T.init(bytes, k, stops);
                develop.strips(.{ .table = self, .job = &job, .adjustment = adjustment }, edge, strips, rows);
            },
        }
    }

    fn rows(ctx: anytype, first: usize, end: usize) void {
        const light = comptime blk: {
            var v: [edge]f64 = undefined;
            for (&v, 0..) |*p, i| p.* = axis(i);
            break :blk v;
        };
        for (first..end) |r| for (0..edge) |g| for (0..edge) |b| {
            const input = RGB{ light[r], light[g], light[b] };
            const value = ctx.job.print(if (@TypeOf(ctx.adjustment) == @TypeOf(null)) input else ctx.adjustment.apply(input, .{ r, g, b }));
            const out = &ctx.table.points[(r * edge + g) * edge + b];
            inline for (0..3) |c| out[c] = @floatCast(power(value[c], 1.0 / 2.2));
        };
    }

    /// The four corners on a path through the cell in descending order of
    /// fractional distance. Equal channels cross their faces together.
    pub fn read(self: *const Table, light: Pixel) Pixel {
        return self.blend(light, light, 1, false, false);
    }

    pub fn blend(self: *const Table, light: Pixel, base: Pixel, strength: f32, mono: bool, finished: bool) Pixel {
        var index: usize = 0;
        var f: Pixel = undefined;
        var stride = [_]usize{ edge * edge, edge, 1 };
        inline for (0..3) |c| {
            const u: f32 = if (finished)
                @floatCast(48 * power(std.math.clamp(light[c], 0, 1), 256.0 / 461.0))
            else
                @log2(1 + 512 * std.math.clamp(light[c], 0, 8)) * (48.0 / @log2(4097.0));
            const i: usize = @min(@as(usize, @intFromFloat(u)), edge - 2);
            index += i * stride[c];
            f[c] = u - @as(f32, @floatFromInt(i));
        }
        inline for ([_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 0, 1 } }) |pair| {
            const i, const j = pair;
            if (f[i] < f[j]) {
                std.mem.swap(f32, &f[i], &f[j]);
                std.mem.swap(usize, &stride[i], &stride[j]);
            }
        }
        var out: Pixel = undefined;
        const a = self.points[index];
        const b = self.points[index + stride[0]];
        const d = self.points[index + edge * edge + edge + 1];
        const c = self.points[index + edge * edge + edge + 1 - stride[2]];
        // The negative already includes the mix. The other end of
        // Strength must include it too, using the original colour as guide.
        var plain = base;
        if (mono and strength < 1) {
            var y: f32 = @floatCast(@import("import_scene.zig").luminance(.{ base[0], base[1], base[2] }));
            if (self.wheel) |*wheel| y *= @import("grey_mix.zig").factor(wheel, base, y);
            plain = @splat(y);
        }
        inline for (0..3) |i| {
            const v = a[i] * (1 - f[0]) + b[i] * (f[0] - f[1]) + c[i] * (f[1] - f[2]) + d[i] * f[2];
            var encoded = v;
            if (strength < 1) {
                encoded = @floatCast(mix(power(@max(0, plain[i]), 1.0 / 2.2), v, strength));
            }
            out[i] = @floatCast(power(encoded, 2.2));
        }
        return out;
    }
};

// Data is little-endian and read directly from the executable. No parsing,
// allocation or I/O on selection.
const Curve = extern struct {
    start: f64,
    rate: f64,
    values: [256]RGB,
    fn sample(self: *align(1) const Curve, values: *align(1) const [256]RGB, x: f64, c: usize) f64 {
        const p = std.math.clamp((x - self.start) * self.rate, 0, 255);
        const i: usize = @min(254, @as(usize, @intFromFloat(p)));
        return mix(values[i][c], values[i + 1][c], p - @as(f64, @floatFromInt(i)));
    }
};

const Spectrum = extern struct {
    dye: [3][84]f64,
    response: [3][84]f64,

    // 81 samples, 380 to 780 nm in 5 nm steps, padded with zero response.
    fn transmit(self: *align(1) const Spectrum, d: RGB) RGB {
        const V = @Vector(4, f64);
        var sum: [3]V = @splat(@splat(0));
        var w: usize = 0;
        while (w < 84) : (w += 4) {
            var x: V = @splat(0);
            inline for (0..3) |c| {
                const dye: V = self.dye[c][w..][0..4].*;
                x = @mulAdd(V, dye, @as(V, @splat(-@log2(10.0) * d[c])), x);
            }
            // 2^x. The nearest integral power is exact, leaving a small
            // residual in [-ln(2)/2,ln(2)/2] for the exponential.
            const n = @round(x);
            const y = (x - n) * @as(V, @splat(@log(2.0)));
            var e: V = @splat(1.0 / 362880.0);
            inline for ([_]f64{ 40320, 5040, 720, 120, 24, 6, 2, 1, 1 }) |factorial|
                e = @mulAdd(V, e, y, @as(V, @splat(1.0 / factorial)));
            const scale: V = @bitCast((@as(@Vector(4, i64), @intFromFloat(n)) + @as(@Vector(4, i64), @splat(1023))) << @splat(52));
            inline for (0..3) |c| {
                const response: V = self.response[c][w..][0..4].*;
                sum[c] = @mulAdd(V, e * scale, response, sum[c]);
            }
        }
        return .{ @reduce(.Add, sum[0]), @reduce(.Add, sum[1]), @reduce(.Add, sum[2]) };
    }
};

const Balance = extern struct {
    shift: RGB,
    gain: f64,
    offset: RGB,
    black: f64,
    scale: f64,
};
const Stock = extern struct {
    matrix: Matrix,
    correction: [5]RGB,
    norm: RGB,
    top: RGB,
    coupling: Matrix,
    film: Curve,
    before: [256]RGB,
    view: Spectrum,
    to_rgb: Matrix,
    balance: [3]Balance,
    faces: [3][33][33]Pixel,
    padding: f32,
};
const Paper = extern struct { lamp: Spectrum, curve: Curve };

fn terms(r: f64, g: f64, b: f64) [2]f64 {
    return .{ 3 * std.math.tanh((r - g) / (3 * @log(2.0))), 3 * std.math.tanh((b - g) / (3 * @log(2.0))) };
}

const Colour = struct {
    stock: *align(1) const Stock,
    paper: ?*align(1) const Paper,
    balance: Balance,
    steeper: RGB,

    fn init(comptime bytes: []const u8, comptime key: Key, stops: f64) Colour {
        const negative = comptime switch (key) {
            .s1, .s2, .s4 => false,
            else => true,
        };
        comptime std.debug.assert(bytes.len == @sizeOf(Stock) + if (negative) @sizeOf(Paper) else 0);
        const stock: *align(1) const Stock = @ptrCast(bytes.ptr);
        const k: usize = if (stops < 1) 0 else 1;
        const t = stops - @as(f64, @floatFromInt(k));
        const slope = [3]RGB{ .{ 1, 1, 1 }, .{ 0.63 / 0.52, 0.56 / 0.49, 0.66 / 0.54 }, .{ 0.69 / 0.52, 0.63 / 0.49, 0.73 / 0.54 } };
        const a = stock.balance[k];
        const b = stock.balance[k + 1];
        var v = Colour{ .stock = stock, .paper = if (negative) @ptrCast(bytes.ptr + @sizeOf(Stock)) else null, .balance = .{ .gain = mix(a.gain, b.gain, t), .shift = undefined, .offset = undefined, .black = mix(a.black, b.black, t), .scale = mix(a.scale, b.scale, t) }, .steeper = undefined };
        inline for (0..3) |c| {
            v.steeper[c] = mix(slope[k][c], slope[k + 1][c], t);
            v.balance.shift[c] = mix(a.shift[c], b.shift[c], t);
            v.balance.offset[c] = mix(a.offset[c], b.offset[c], t);
        }
        return v;
    }

    // Smooth reflectance for ordinary colours. Very saturated colours
    // approach the fitted matrix as the smooth spectrum becomes too narrow.
    fn layers(self: *const Colour, rgb: RGB) RGB {
        const s = self.stock;
        const m: usize = if (rgb[0] >= rgb[1] and rgb[0] >= rgb[2]) 0 else if (rgb[1] >= rgb[2]) 1 else 2;
        const top = @max(1e-9, rgb[m]);
        const low = @min(rgb[0], rgb[1], rgb[2]);
        const u = @sqrt(rgb[if (m == 0) @as(usize, 1) else 0] / top) * 32;
        const v = @sqrt(rgb[if (m == 2) @as(usize, 1) else 2] / top) * 32;
        const i: usize = @min(31, @as(usize, @intFromFloat(u)));
        const j: usize = @min(31, @as(usize, @intFromFloat(v)));
        const a = u - @as(f64, @floatFromInt(i));
        const b = v - @as(f64, @floatFromInt(j));
        const face = &s.faces[m];
        const z = std.math.clamp((0.4 - low / top) / 0.35, 0, 1);
        const t = z * z * (3 - 2 * z);
        var e: RGB = undefined;
        inline for (0..3) |c| e[c] = dot(s.matrix[c], rgb);
        const floor = 0.01 * @max(1e-9, e[0], e[1], e[2]);
        inline for (0..3) |c| {
            const x = e[c];
            const matrix = (x + @sqrt(x * x + floor * floor)) * 0.5;
            const l = mix(face[i][j][c], face[i][j + 1][c], b);
            const h = mix(face[i + 1][j][c], face[i + 1][j + 1][c], b);
            e[c] = mix(@max(@log(1e-9), mix(l, h, a) + @log(top)), @log(matrix), t);
        }
        const x, const y = terms(@max(@log(1e-9), e[0]), @max(@log(1e-9), e[1]), @max(@log(1e-9), e[2]));
        inline for (0..3) |c| {
            var adjust: f64 = 0;
            inline for ([_]f64{ x, y, x * x, x * y, y * y }, 0..) |term, k| adjust += term * s.correction[k][c];
            const log_e = (e[c] + adjust * @log(2.0) - s.norm[c]) / @log(10.0);
            e[c] = @max(-10, log_e) * self.steeper[c] + self.balance.gain;
        }
        return e;
    }

    fn print(self: *const Colour, rgb: RGB) RGB {
        const s = self.stock;
        const e = self.layers(rgb);
        var silver: RGB = undefined;
        inline for (0..3) |c| {
            const d = s.film.sample(&s.film.values, e[c], c);
            silver[c] = if (self.paper == null) s.top[c] - d else d;
        }
        // The published curve already includes inhibition for a neutral.
        // 'before' removes that effect before applying the actual neighbours.
        var density: RGB = undefined;
        inline for (0..3) |c| {
            var loss: f64 = 0;
            inline for (0..3) |k| loss += silver[k] * s.coupling[k][c];
            density[c] = s.film.sample(&s.before, e[c] - loss, c);
        }
        if (self.paper) |paper| {
            const light = paper.lamp.transmit(density);
            inline for (0..3) |c| density[c] = paper.curve.sample(&paper.curve.values, @log10(@max(1e-12, light[c])) + self.balance.shift[c], c);
        }
        inline for (0..3) |c| density[c] += self.balance.offset[c];
        const xyz = s.view.transmit(density);
        var out: RGB = @splat(0);
        inline for (0..3) |c| {
            inline for (0..3) |k| out[c] += xyz[k] * s.to_rgb[k][c];
            out[c] = (out[c] - self.balance.black) * self.balance.scale;
        }
        return out;
    }
};

const Negative = extern struct { x: [137]f64, y: [137]f64, shift: f64, black: f64, scale: f64 };
const Print = extern struct { weights: RGB, correction: [9]f64, colour: [513]RGB, luminance: [513]f64, x: [113]f64, y: [113]f64 };
fn lookup(xs: []align(1) const f64, ys: []align(1) const f64, x: f64) f64 {
    if (x <= xs[0]) return ys[0];
    var i: usize = 0;
    var j = xs.len - 1;
    if (x >= xs[j]) return ys[j];
    while (j > i + 1) {
        const mid = (i + j) / 2;
        if (x < xs[mid]) j = mid else i = mid;
    }
    return mix(ys[i], ys[j], (x - xs[i]) / (xs[j] - xs[i]));
}

const Silver = struct {
    paper: *align(1) const Print,
    a: *align(1) const Negative,
    b: *align(1) const Negative,
    t: f64,
    fn init(comptime bytes: []const u8, comptime key: Key, stops: f64) Silver {
        const n = comptime switch (key) {
            .b3 => 1,
            .b1 => 2,
            else => 3,
        };
        comptime std.debug.assert(bytes.len == @sizeOf(Print) + n * @sizeOf(Negative));
        const series: *align(1) const [n]Negative = @ptrCast(bytes.ptr + @sizeOf(Print));
        const u = stops * (0.5 * (n - 1));
        const i: usize = @intFromFloat(u);
        return .{ .paper = @ptrCast(bytes.ptr), .a = &series[i], .b = &series[@min(i + 1, n - 1)], .t = u - @as(f64, @floatFromInt(i)) };
    }
    fn developPrint(self: *const Silver, f: *align(1) const Negative, e: f64) RGB {
        const p = self.paper;
        const d = if (e > f.x[136]) f.y[136] + (e - f.x[136]) * (f.y[136] - f.y[128]) / (f.x[136] - f.x[128]) else lookup(&f.x, &f.y, e);
        const u = lookup(&p.x, &p.y, f.shift - d) * (512.0 / 3.0);
        // Black is subtracted before taking the 1/2.2 power, which magnifies
        // even a tiny interpolation error. Use five points across paper density.
        const i = std.math.clamp(@as(usize, @intFromFloat(@round(u))), 2, 510);
        const x = u - @as(f64, @floatFromInt(i));
        const a = x * x - 1;
        const b = x * x - 4;
        const weights = [_]f64{
            x * (x - 2) * a / 24, x * (1 - x) * b / 6,  a * b / 4,
            -x * (1 + x) * b / 6, x * (x + 2) * a / 24,
        };
        var y: f64 = 0;
        var out: RGB = @splat(0);
        inline for (weights, 0..) |weight, k| {
            y += weight * p.luminance[i - 2 + k];
            inline for (0..3) |c| out[c] += weight * p.colour[i - 2 + k][c];
        }
        inline for (0..3) |c| out[c] *= (y - f.black) * f.scale / y;
        return out;
    }
    fn print(self: *const Silver, rgb: RGB) RGB {
        const p = self.paper;
        const floor = 0.001 * @max(1e-9, rgb[0], rgb[1], rgb[2]);
        var l: RGB = undefined;
        inline for (0..3) |c| l[c] = @log(@max(1e-9, rgb[c]) + floor);
        const x, const y = terms(l[0], l[1], l[2]);
        var adjust: f64 = 0;
        inline for ([_]f64{ x, y, x * x, x * y, y * y, x * x * x, x * x * y, x * y * y, y * y * y }, 0..) |v, i| adjust += v * p.correction[i];
        const exposure = @log10(@max(1e-9, dot(rgb, p.weights))) + std.math.clamp(adjust, -2, 2) * @log10(2.0);
        var a = self.developPrint(self.a, exposure);
        if (self.t == 0) return a;
        const b = self.developPrint(self.b, exposure);
        inline for (0..3) |c| a[c] = mix(a[c], b[c], self.t);
        return a;
    }
};

test "film Strength keeps out-of-gamut print values through the last step" {
    const table = try std.testing.allocator.create(Table);
    defer std.testing.allocator.destroy(table);
    @memset(&table.points, .{ -0.2, 0.3, 0.5 });
    const light: Pixel = @splat(0.1);
    const near = table.blend(light, light, 0.99, false, false);
    const full = table.read(light);
    try std.testing.expect(near[0] < 0 and @abs(full[0] - near[0]) < 0.003);
}

test "film v1 matches the trial on shadows, midtones, colours and highlights at each stop" {
    const table = try std.testing.allocator.create(Table);
    defer std.testing.allocator.destroy(table);
    const points = [_][3]usize{ .{ 7, 8, 9 }, .{ 23, 23, 23 }, .{ 26, 18, 11 }, .{ 18, 22, 30 }, .{ 31, 40, 36 }, .{ 48, 48, 48 } };
    const keys = std.enums.values(Key);
    const checks: *align(1) const [keys.len][3][points.len]Pixel = @ptrCast(@embedFile("films/checks.dat"));
    for (keys, 0..) |key, k| for (0..3) |stop| {
        table.build(key, @floatFromInt(stop));
        for (points, 0..) |pos, j| {
            const value = table.points[(pos[0] * edge + pos[1]) * edge + pos[2]];
            for (value, 0..) |v, c| try std.testing.expectApproxEqAbs(checks[k][stop][j][c], v, 1.0 / 65535.0);
        }
    };
}

test "film Soft keeps middle grey neutral, highlights bright and the axes in order" {
    const table = try std.testing.allocator.create(Table);
    defer std.testing.allocator.destroy(table);
    table.build(.n1, 0);
    const middle = table.read(@splat(grey));
    for (middle) |v| try std.testing.expectApproxEqAbs(@as(f32, 0.184), v, 0.0003);
    const warm = table.read(.{ 0.7, 0.12, 0.04 });
    for (warm, Pixel{ 0.372757, 0.073497, 0.016065 }) |v, want| try std.testing.expectApproxEqAbs(want, v, 0.00001);

    // Only middle grey is neutral. The casts at the ends belong to the film.
    // Luminance never falls after clipping to sRGB or P3. Above white the
    // reference falls from 1.01399 to 1.01354, so allow a fall of at most 0.001.
    const gamut = @import("gamut.zig");
    var peak: f64 = 0;
    var previous = [_]f64{ 0, 0 };
    for (0..4097) |i| {
        const light = 0.001 * @exp2(@as(f32, @floatFromInt(i)) * (@log2(8000.0) / 4096.0));
        const pixel = table.read(@splat(light));
        const rgb = RGB{ pixel[0], pixel[1], pixel[2] };
        const y = dot(rgb, .{ 0.2880402, 0.7118741, 0.0000857 });
        peak = @max(peak, y);
        try std.testing.expect(y >= peak - 0.001);
        for ([_]Matrix{ gamut.srgb, gamut.display_p3 }, [_]RGB{ .{ 0.2126, 0.7152, 0.0722 }, .{ 0.229, 0.6917, 0.0793 } }, &previous) |matrix, weights, *last| {
            var clipped: RGB = undefined;
            for (matrix, &clipped) |row, *v| v.* = std.math.clamp(dot(row, rgb), 0, 1);
            const l = dot(clipped, weights);
            try std.testing.expect(l >= last.*);
            last.* = l;
        }
    }
}
