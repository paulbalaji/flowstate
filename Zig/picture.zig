// Box averages on an upright grey thumbnail. The two grids have the same
// cell size when the query retains nine tenths of each side of the photo.
const std = @import("std");
pub const Signature = [400]u8;
pub const Query = [724]u8;

pub export fn sg_picture(grey: *const [180 * 180]u8, result: *Query) void {
    inline for (.{ 20, 18 }) |side| {
        const step = 180 / side;
        const start = if (side == 20) 0 else 400;
        for (0..side) |y| {
            for (0..side) |x| {
                var sum: u32 = 0;
                for (0..step) |dy| {
                    const i = (y * step + dy) * 180 + x * step;
                    for (grey[i..][0..step]) |pixel| sum += pixel;
                }
                result[start + y * side + x] = @intCast((sum + step * step / 2) / (step * step));
            }
        }
    }
}

// The import signature is grey with gamma 2.2. More than half of
// its boxes in the brightest stop is a cue to check exposure. It
// says nothing about whether the original sensor samples clipped.
pub export fn sg_picture_bright(photo: *const Signature) bool {
    const half = 186; // round(255 × 0.5^(1/2.2))
    var bright: usize = 0;
    for (photo) |cell| bright += @intFromBool(cell >= half);
    return bright > photo.len / 2;
}

// Compare the layout of tones independently of brightness and contrast.
// Require similar edges too. A bright sky above a dark foreground alone
// is poor evidence, as are two nearly blank frames.
fn similar(a: []const u8, b: []const u8, comptime side: usize) bool {
    var x: i32 = 0;
    var y: i32 = 0;
    var xx: i32 = 0;
    var yy: i32 = 0;
    var xy: i32 = 0;
    for (0..side) |i| {
        for (0..side) |j| {
            const u: i32 = a[i * side + j];
            const v: i32 = b[i * 20 + j];
            x += u;
            y += v;
            xx += u * u;
            yy += v * v;
            xy += u * v;
        }
    }
    const n: i64 = side * side;
    const vx = n * xx - @as(i64, x) * x;
    const vy = n * yy - @as(i64, y) * y;
    if (@min(vx, vy) < 36 * n * n or !correlated(vx, vy, n * xy - @as(i64, x) * y, 0.94)) return false;
    xx = 0;
    yy = 0;
    xy = 0;
    for (0..side - 1) |i| {
        for (0..side - 1) |j| {
            const p = i * side + j;
            const q = i * 20 + j;
            inline for (.{ 1, side }, .{ 1, 20 }) |du, dv| {
                const u = @as(i32, a[p]) - a[p + du];
                const v = @as(i32, b[q]) - b[q + dv];
                xx += u * u;
                yy += v * v;
                xy += u * v;
            }
        }
    }
    return @min(xx, yy) > 18 * n and correlated(xx, yy, xy, 0.72);
}

fn correlated(xx: i64, yy: i64, xy: i64, comptime threshold: f64) bool {
    const dot: f64 = @floatFromInt(xy);
    return dot > 0 and dot * dot >= threshold * threshold * @as(f64, @floatFromInt(xx)) * @as(f64, @floatFromInt(yy));
}

pub export fn sg_picture_matches(query: *const Query, photo: *const Signature) bool {
    if (similar(query[0..400], photo, 20)) return true;
    for (0..3) |y| {
        for (0..3) |x| {
            if (similar(query[400..], photo[y * 20 + x ..], 18)) return true;
        }
    }
    return false;
}
