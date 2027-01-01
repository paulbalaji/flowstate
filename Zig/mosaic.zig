//! A decoded Bayer mosaic. Reconstruction accepts nothing else, so a new
//! step before it reaches every camera.
const std = @import("std");
const Scale = @import("sample.zig").Scale;
const Grid = @import("raw_shadows.zig").Grid;

/// One bit per listed site. An adjacent unlisted zero can be sensor noise.
pub const Repairs = struct {
    marked: []u8 = &.{},
    stride: usize = 0,
    red: usize = 0,
    width: usize = 0,

    pub fn init(w: usize, h: usize, red: usize) !Repairs {
        const stride = (w + 7) / 8;
        const marked = try std.heap.page_allocator.alloc(u8, stride * h);
        @memset(marked, 0);
        return .{ .marked = marked, .stride = stride, .red = red, .width = w };
    }

    pub fn deinit(self: Repairs) void {
        std.heap.page_allocator.free(self.marked);
    }

    fn bit(x: usize) u8 {
        return @as(u8, 1) << @truncate(x);
    }

    pub fn mark(self: Repairs, x: usize, y: usize) void {
        // Same reflection as the samples on the way to RGGB.
        const col = if (self.red & 1 != 0) self.width - 1 - x else x;
        const row = if (self.red & 2 != 0) self.marked.len / self.stride - 1 - y else y;
        self.marked[row * self.stride + col / 8] |= bit(col);
    }

    pub fn overlaps(self: Repairs, x: usize, y: usize, side: usize) bool {
        for (y..y + side) |row| {
            const base = row * self.stride;
            for (x..x + side) |col| if (self.marked[base + col / 8] & bit(col) != 0) return true;
        }
        return false;
    }
};

pub const Mosaic = struct {
    /// RGGB with one black level, capped at white.
    samples: []const u16,
    width: usize,
    height: usize,
    black: u16,
    white: u16,
    /// The code at which blown samples pile up. A few cameras stop below
    /// white. Only the rebuilding asks, so all other light stays as it is.
    stop: u16,
    /// As Shot, with green at one.
    neutral: [3]f64,
    /// The codes of these samples and of the frame made from them.
    scale: Scale = .{},
    /// The green adjustment needs the original noise estimate, even
    /// when rebuilding clipped colours changes the fit used later.
    original: ?struct { noise: ?@import("raw_noise.zig").Model } = null,
    repairs: ?*const Repairs = null,

    /// What every decoder calls on the way to its frame. Rebuilds clipped
    /// colours in place and tells the rest of the app through `found`.
    /// Reference renders pass none.
    pub fn init(allocator: std.mem.Allocator, samples: []u16, width: usize, height: usize, black: u16, white: u16, neutral: [3]f64, found: ?*Grid) !Mosaic {
        return prepare(allocator, samples, width, height, black, white, neutral, found, null);
    }

    pub fn prepare(allocator: std.mem.Allocator, samples: []u16, width: usize, height: usize, black: u16, white: u16, neutral: [3]f64, found: ?*Grid, repairs: ?*const Repairs) !Mosaic {
        var mosaic = of(samples, width, height, black, white, neutral);
        mosaic.repairs = repairs;
        const grid = found orelse return mosaic;
        if (grid.stop) |code| mosaic.stop = code;
        // Rebuilt light says nothing about noise any more, so ask before.
        const noise = if (grid.cleaning) |request| try request.measure(mosaic) else null;
        if (grid.cleaning == null) mosaic.original = .{ .noise = try @import("raw_noise.zig").estimateMosaic(mosaic) };
        // A core levelled for a guessed white would take on a tint.
        if (!grid.guessed_white) {
            grid.most = (@as(u32, mosaic.stop - black) * 65535 + (white - black) / 2) / (white - black);
            const area = try allocator.create(@import("rebuilt_area.zig").Area);
            errdefer allocator.destroy(area);
            mosaic.scale = try @import("raw_rebuild.zig").rebuild(allocator, mosaic, samples, area);
            if (mosaic.scale.headroom() == 1) allocator.destroy(area) else grid.setArea(allocator, area);
        }
        if (noise) |model| try grid.cleaning.?.run(allocator, mosaic, samples, model);
        grid.scale = mosaic.scale;
        return mosaic;
    }

    pub fn of(samples: []const u16, width: usize, height: usize, black: u16, white: u16, neutral: [3]f64) Mosaic {
        return .{ .samples = samples, .width = width, .height = height, .black = black, .white = white, .stop = white, .neutral = neutral };
    }
};

test "the rim of a lamp gets as smooth as the light around it, and as bright as without Noise" {
    const t = std.testing;
    const w = 300;
    const h = 300;
    const black = 512;
    const white = 16383;
    const neutral = [3]f64{ 0.5, 1, 0.65 };
    // The Q3 at ISO 100,000. Far out in the glow single sites still reach white.
    const noise = @import("raw_noise.zig").Model{ .a = @splat(0.0265), .b = @splat(1e-3) };
    var samples: [2][]u16 = undefined;
    for (&samples) |*s| s.* = try t.allocator.alloc(u16, w * h);
    defer for (samples) |s| t.allocator.free(s);
    var random = std.Random.DefaultPrng.init(3);
    for (samples[0], 0..) |*v, i| {
        const c = i % w % 2 + i / w % 2;
        const light = neutral[c] * 0.05 + neutral[c] * 4 / (1 + std.math.pow(f64, radius(i, w, h) / 40, 2));
        const code = light + @sqrt(noise.a[c] * light + noise.b[c]) * random.random().floatNorm(f64);
        v.* = black + @as(u16, @intFromFloat(@round((white - black) * std.math.clamp(code, 0, 1))));
    }
    @memcpy(samples[1], samples[0]);
    var request = @import("clean.zig").Request{ .body = .dng, .iso = 0, .noise = noise };
    var grids = [2]Grid{ .{}, .{ .cleaning = &request } };
    defer for (&grids) |*grid| grid.deinit(t.allocator);
    var far: [2]f64 = undefined;
    var bright: [2]f64 = undefined;
    for (samples, &grids, &far, &bright) |s, *grid, *off, *mean| {
        const scale = (try Mosaic.init(t.allocator, s, w, h, black, white, neutral, grid)).scale;
        try t.expectEqual(Scale.rebuilt, scale);
        // How many greens are brighter than 90% of white, and how many of
        // them lie on the wrong side of a circle with room for just as many?
        const line = black + 9 * (white - black) / 10;
        var inside: f64 = 0;
        for (s, 0..) |v, i| inside += @floatFromInt(@intFromBool((i % w + i / w) % 2 == 1 and scale.open(.{ .stored = v }) >= line));
        const round = @sqrt(2 * inside / std.math.pi);
        var wrong: f64 = 0;
        var sum: f64 = 0;
        var sites: f64 = 0;
        for (s, 0..) |v, i| {
            if ((i % w + i / w) % 2 == 0) continue;
            const light: f64 = @floatFromInt(scale.open(.{ .stored = v }));
            const r = radius(i, w, h);
            wrong += @floatFromInt(@intFromBool((light >= line) != (r < round)));
            if (@abs(r - 72) > 16) continue;
            sum += (light - black) / (white - black);
            sites += 1;
        }
        off.* = 2 * wrong / (2 * std.math.pi * round);
        mean.* = sum / sites;
    }
    try t.expect(request.done);
    try t.expectEqualSlices(u8, &grids[0].area.cells, &grids[1].area.cells);
    errdefer std.debug.print("{d:.2} px from the circle, {d:.2} without Noise. Light {d:.3} and {d:.3}\n", .{ far[1], far[0], bright[1], bright[0] });
    try t.expect(far[1] < 0.1 * far[0]);
    try t.expectApproxEqRel(bright[0], bright[1], 0.01);
}

fn radius(i: usize, w: usize, h: usize) f64 {
    return std.math.hypot(@as(f64, @floatFromInt(i % w)) - @as(f64, @floatFromInt(w / 2)), @as(f64, @floatFromInt(i / w)) - @as(f64, @floatFromInt(h / 2)));
}
