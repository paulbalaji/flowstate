//! Forward homographies act on the upright, lens-corrected unit square.
//! Keep them independent of preview resolution and the final crop.
const std = @import("std");
pub const Point = @Vector(2, f64);
pub const Matrix = [9]f64;
pub const identity: Matrix = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };

pub fn product(a: Matrix, b: Matrix) Matrix {
    var result: Matrix = undefined;
    for (0..3) |i| {
        for (0..3) |j| result[3 * i + j] = a[3 * i] * b[j] + a[3 * i + 1] * b[j + 3] + a[3 * i + 2] * b[j + 6];
    }
    return result;
}

pub fn affine(x: Point, y: Point, origin: Point) Matrix {
    return .{ x[0], y[0], origin[0], x[1], y[1], origin[1], 0, 0, 1 };
}

pub fn scale(x: f64, y: f64) Matrix {
    return .{ x, 0, 0, 0, y, 0, 0, 0, 1 };
}

pub fn translate(p: Point) Matrix {
    return affine(.{ 1, 0 }, .{ 0, 1 }, p);
}

pub fn inverse(m: Matrix) ?Matrix {
    const a, const b, const c, const d, const e, const f, const g, const h, const i = m;
    const adj = Matrix{ e * i - f * h, c * h - b * i, b * f - c * e, f * g - d * i, a * i - c * g, c * d - a * f, d * h - e * g, b * g - a * h, a * e - b * d };
    const det = a * adj[0] + b * adj[3] + c * adj[6];
    if (!std.math.isFinite(det) or @abs(det) < 1e-10) return null;
    var out: Matrix = undefined;
    for (&out, adj) |*v, value| v.* = value / det;
    return out;
}

pub inline fn map(m: *const Matrix, p: Point) Point {
    const w = m[6] * p[0] + m[7] * p[1] + m[8];
    const xy = Point{ m[0] * p[0] + m[1] * p[1] + m[2], m[3] * p[0] + m[4] * p[1] + m[5] };
    return xy * @as(Point, @splat(1 / w));
}

pub fn valid(m: Matrix) bool {
    for (m) |v| if (!(@abs(v) <= 32)) return false;
    if (inverse(m) == null) return false;
    // No horizon through the source or flipped axis.
    if (m[8] != 1 or 1 + @min(0, m[6]) + @min(0, m[7]) < 0.05) return false;
    const origin = map(&m, .{ 0, 0 });
    const x = map(&m, .{ 1, 0 }) - origin;
    const y = map(&m, .{ 0, 1 }) - origin;
    const centre = map(&m, .{ 0.5, 0.5 });
    return x[0] * y[1] - x[1] * y[0] > 0.01 and @reduce(.And, @abs(centre - @as(Point, @splat(0.5))) < @as(Point, @splat(0.5)));
}

pub const Line = extern struct { x: f64, y: f64, end_x: f64, end_y: f64 };

const Family = struct {
    count: usize = 0,
    slope: f64 = 0,
    intercept: f64 = 0,
    convergence: f64 = 0,

    fn add(self: *Family, x: f64, y: f64, dx: f64, dy: f64) bool {
        const slope = dx / dy;
        const intercept = x - slope * y;
        if (self.count == 0) {
            self.slope = slope;
            self.intercept = intercept;
        } else {
            if (self.count == 2 or @abs(intercept - self.intercept) < 0.08) return false;
            // x = a + b*y. Parallel after projection iff b = roll + a*convergence.
            self.convergence = (slope - self.slope) / (intercept - self.intercept);
            self.slope -= self.convergence * self.intercept;
        }
        self.count += 1;
        return true;
    }
};

pub fn solve(lines: []const Line, aspect: f64) ?Matrix {
    if (lines.len < 2 or lines.len > 4 or !(aspect > 0)) return null;
    var vertical = Family{};
    var horizontal = Family{};
    for (lines) |line| {
        for ([_]f64{ line.x, line.y, line.end_x, line.end_y }) |v| if (!(v >= 0 and v <= 1)) return null;
        const dx = line.end_x - line.x;
        const dy = line.end_y - line.y;
        if (@max(@abs(dx), @abs(dy)) < 0.06) return null;
        if (@abs(dx) * aspect < @abs(dy)) {
            if (!vertical.add(line.x - 0.5, line.y - 0.5, dx, dy)) return null;
        } else if (!horizontal.add(line.y - 0.5, line.x - 0.5, dy, dx)) return null;
    }
    const a = if (vertical.count > 0) vertical.slope else -horizontal.slope / (aspect * aspect);
    const b = if (horizontal.count > 0) horizontal.slope else -vertical.slope * aspect * aspect;
    const det = 1 - a * b;
    if (!(det > 0.3)) return null;
    // Choose the vanishing line so the two numerators cancel their respective slopes.
    const p = (horizontal.convergence - b * vertical.convergence) / det;
    const q = (vertical.convergence - a * horizontal.convergence) / det;
    const centred = Matrix{ 1, -a, 0, -b, 1, 0, p, q, 1 };
    var m = product(translate(.{ 0.5, 0.5 }), product(centred, translate(.{ -0.5, -0.5 })));
    if (m[8] < 0.25 or m[8] > 1.75) return null;
    const w = m[8];
    for (&m) |*v| v.* /= w;
    return if (valid(m)) m else null;
}

pub export fn sg_perspective_guides(lines: [*]const Line, count: usize, aspect: f64, result: *Matrix) bool {
    if (count > 4) return false;
    result.* = solve(lines[0..count], aspect) orelse return false;
    return true;
}

test "two to four drawn edges become parallel to their intended image axes" {
    const guides = [_]Line{
        .{ .x = 0.23, .y = 0.15, .end_x = 0.12, .end_y = 0.92 },
        .{ .x = 0.91, .y = 0.82, .end_x = 0.78, .end_y = 0.18 },
        .{ .x = 0.12, .y = 0.12, .end_x = 0.8, .end_y = 0.2 },
        .{ .x = 0.78, .y = 0.76, .end_x = 0.07, .end_y = 0.82 },
    };
    for (2..5) |n| {
        const m = solve(guides[0..n], 1.5) orelse return error.NoCorrection;
        for (guides[0..n], 0..) |l, i| {
            const delta = map(&m, .{ l.x, l.y }) - map(&m, .{ l.end_x, l.end_y });
            try std.testing.expectApproxEqAbs(@as(f64, 0), if (i >= 2) delta[1] else delta[0], 1e-9);
        }
    }
    try std.testing.expect(solve(&.{ guides[0], guides[0] }, 1.5) == null);
}
