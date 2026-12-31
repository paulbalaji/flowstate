//! How a frame stores camera light. In every calculation 65535 is sensor
//! white. A photo with rebuilt highlights holds up to four times that, so
//! its codes bend. Up to the knee they are light, above it each counts for
//! eight. Dark tones and all other photos keep their exact codes.
const std = @import("std");

pub const white = 65535;

/// One stored sample. Open it to calculate and close the result.
pub const Sample = packed struct(u16) { stored: u16 };
pub const Camera = [3]Sample;

pub const Scale = struct {
    knee: u16 = white,

    pub const rebuilt = Scale{ .knee = 37447 };

    /// How many times sensor white a sample can hold, one or four.
    pub inline fn headroom(self: Scale) u32 {
        return if (self.knee == white) 1 else 4;
    }

    /// The brightest light a step may leave in the frame. It has a code of
    /// its own, so a site at the limit still reads as one after closing.
    pub inline fn limit(self: Scale) u32 {
        return if (self.knee == white) white else 4 * white - 5;
    }

    pub inline fn open(self: Scale, sample: Sample) u32 {
        return @as(u32, sample.stored) + 7 * @as(u32, sample.stored -| self.knee);
    }

    pub inline fn openRgb(self: Scale, pixel: Camera) @Vector(3, u32) {
        return self.many(3, @bitCast(pixel));
    }

    pub inline fn many(self: Scale, comptime n: usize, stored: @Vector(n, u16)) @Vector(n, u32) {
        const knee: @Vector(n, u16) = @splat(self.knee);
        const seven: @Vector(n, u32) = @splat(7);
        return @as(@Vector(n, u32), stored) + seven * @as(@Vector(n, u32), stored -| knee);
    }

    pub inline fn close(self: Scale, light: u32) Sample {
        const code = @min(light, self.knee) + ((light -| self.knee) + 4) / 8;
        return .{ .stored = @intCast(@min(white, code)) };
    }

    pub inline fn closeRgb(self: Scale, light: @Vector(3, u32)) Camera {
        return @bitCast(self.closeMany(3, light));
    }

    /// Whole vectors, because the compiler doesn't make them from a loop
    /// over single samples.
    pub inline fn closeMany(self: Scale, comptime n: usize, light: @Vector(n, u32)) @Vector(n, u16) {
        const V = @Vector(n, u32);
        const knee: V = @splat(self.knee);
        const code = @min(light, knee) + ((light -| knee) +| @as(V, @splat(4))) / @as(V, @splat(8));
        return @intCast(@min(code, @as(V, @splat(white))));
    }

    /// Cut off at both ends and round to the nearest whole step of light.
    pub inline fn round(self: Scale, light: f64) Sample {
        return self.close(@intFromFloat(@round(std.math.clamp(light, 0, @as(f64, @floatFromInt(self.limit()))))));
    }
};

/// Reference profiles, probes and frames that never hold light above
/// white read and write their codes as they are.
pub fn bare(pixels: anytype) Swapped(@TypeOf(pixels), Sample, u16) {
    return if (@typeInfo(@TypeOf(pixels)) == .pointer) @ptrCast(pixels) else @bitCast(pixels);
}

pub fn wrap(codes: anytype) Swapped(@TypeOf(codes), u16, Sample) {
    return if (@typeInfo(@TypeOf(codes)) == .pointer) @ptrCast(codes) else @bitCast(codes);
}

fn Swapped(comptime T: type, comptime From: type, comptime To: type) type {
    if (T == From) return To;
    return switch (@typeInfo(T)) {
        .array => |a| [a.len]Swapped(a.child, From, To),
        .pointer => |p| switch (p.size) {
            .slice => if (p.attrs.@"const") []const Swapped(p.child, From, To) else []Swapped(p.child, From, To),
            .many => if (p.attrs.@"const") [*]const Swapped(p.child, From, To) else [*]Swapped(p.child, From, To),
            else => if (p.attrs.@"const") *const Swapped(p.child, From, To) else *Swapped(p.child, From, To),
        },
        else => @compileError("no camera samples in " ++ @typeName(T)),
    };
}

test "a plain scale keeps every code and a bent one stays exact up to its knee" {
    const straight = Scale{};
    const bent = Scale.rebuilt;
    try std.testing.expectEqual(65535, straight.limit());
    try std.testing.expectEqual(1, straight.headroom());
    try std.testing.expectEqual(4, bent.headroom());
    try std.testing.expectEqual(bent.limit(), bent.open(bent.close(bent.limit())));
    for (0..65536) |i| {
        const sample = Sample{ .stored = @intCast(i) };
        try std.testing.expectEqual(i, straight.open(sample));
        try std.testing.expectEqual(sample, straight.close(@intCast(i)));
        try std.testing.expectEqual(sample, bent.close(bent.open(sample)));
        if (i <= bent.knee) try std.testing.expectEqual(i, bent.open(sample));
    }
    // Sensor white itself survives, the rest is at most half a step off.
    try std.testing.expectEqual(65535, bent.open(bent.close(65535)));
    for (0..bent.limit() + 1) |i| {
        const light: u32 = @intCast(i);
        try std.testing.expect(@abs(@as(i64, bent.open(bent.close(light))) - light) <= 4);
        inline for (.{ straight, bent }) |scale| try std.testing.expectEqual([2]u16{ scale.close(light).stored, scale.close(light + 9).stored }, @as([2]u16, scale.closeMany(2, .{ light, light + 9 })));
    }
    try std.testing.expectEqual([4]u16{ 0, 1, 40958, 65533 }, bare([4]Sample{ bent.round(-3), bent.round(0.5), bent.round(65535), bent.round(1e9) }));
    try std.testing.expectEqual(65535, straight.round(1e9).stored);
    try std.testing.expectEqual([3]u32{ 7, 65535, 262151 }, @as([3]u32, bent.openRgb(wrap([3]u16{ 7, 40958, 65535 }))));
}
