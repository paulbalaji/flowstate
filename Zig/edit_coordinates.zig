//! Original fractions and their upright EXIF projection.
const Point = [2]f64;
pub const V = @Vector(2, f64);

pub fn upright(p: Point, orientation: u8) V {
    return unturn(@as(V, p), V{ 1, 1 }, switch (orientation) {
        6 => 8,
        8 => 6,
        else => orientation,
    });
}

pub fn original(p: V, orientation: u8) Point {
    return unturn(p, V{ 1, 1 }, orientation);
}

pub fn unturn(p: anytype, aspect: @TypeOf(p), orientation: u8) @TypeOf(p) {
    const u = p[0];
    const v = p[1];
    const w = aspect[0];
    const h = aspect[1];
    return switch (orientation) {
        2 => .{ w - u, v },
        3 => .{ w - u, h - v },
        4 => .{ u, h - v },
        5 => .{ v, u },
        6 => .{ v, h - u },
        7 => .{ w - v, h - u },
        8 => .{ w - v, u },
        else => p,
    };
}
