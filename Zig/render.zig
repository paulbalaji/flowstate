// Crop geometry.
const std = @import("std");

pub const Rect = extern struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
};

pub const Bounds = extern struct {
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,
};

// Match Swift min for NaN, unlike @min.
fn least(a: f64, b: f64) f64 {
    return if (b < a) b else a;
}

// Classic records opposite corners in sensor coordinates. Straighten
// the diagonal in pixels before mapping to the already oriented decoder.
pub export fn sg_render_framing(sensor: ?*const Bounds, degrees: f64, width: i64, height: i64, orientation: i64, result: ?*Bounds) i32 {
    const r = sensor orelse return 1;
    const out = result orelse return 1;
    if (width <= 0 or height <= 0) return 1;
    if (!(degrees >= -45 and degrees <= 45 and
        r.left >= 0 and r.left < r.right and r.right <= 1 and
        r.top >= 0 and r.top < r.bottom and r.bottom <= 1)) return 1;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const cx = (r.left + r.right) / 2;
    const cy = (r.top + r.bottom) / 2;
    const dx = (r.right - r.left) * w;
    const dy = (r.bottom - r.top) * h;
    const radians = degrees * std.math.pi / 180;
    const c = @cos(radians);
    const s = @sin(radians);
    const x = (dx * c + dy * s) / 2;
    const y = (dy * c - dx * s) / 2;
    // Allow half a pixel for rounded catalogue coordinates at the sensor edge.
    if (x < 0.5 or y < 0.5 or x * c + y * @abs(s) > @min(cx, 1 - cx) * w + 0.5 or
        y * c + x * @abs(s) > @min(cy, 1 - cy) * h + 0.5) return 1;
    const left = @max(0, cx - x / w);
    const right = @min(1, cx + x / w);
    const top = @max(0, cy - y / h);
    const bottom = @min(1, cy + y / h);
    // The decoder already rotated the image. Rotate the bounds about its
    // centre after straightening in sensor pixels. Rotations preserve angle.
    out.* = switch (orientation) {
        1 => .{ .left = left, .top = top, .right = right, .bottom = bottom },
        3 => .{ .left = 1 - right, .top = 1 - bottom, .right = 1 - left, .bottom = 1 - top },
        6 => .{ .left = 1 - bottom, .top = left, .right = 1 - top, .bottom = right },
        8 => .{ .left = top, .top = 1 - right, .right = bottom, .bottom = 1 - left },
        else => return 1,
    };
    return 0;
}

// Complementing normalised coordinates can move an exact half pixel
// just below the tie. Use the same half-up rule on both sensor axes.
fn frameRound(value: f64) f64 {
    return @round(value + 1e-9);
}

// An unstraightened Classic crop snaps the sensor origin and the two
// lengths independently, then rotates that integer region for display.
// Work from the far edge for axes reversed by EXIF rotation.
pub export fn sg_render_framed_region(box: Bounds, width: f64, height: f64, orientation: i64) Rect {
    const w = @min(width, @max(1, frameRound((box.right - box.left) * width)));
    const h = @min(height, @max(1, frameRound((box.bottom - box.top) * height)));
    const x = if (orientation == 3 or orientation == 6)
        width - w - frameRound((1 - box.right) * width)
    else
        frameRound(box.left * width);
    const y = if (orientation == 3 or orientation == 8)
        height - h - frameRound((1 - box.bottom) * height)
    else
        frameRound(box.top * height);
    return .{
        .x = std.math.clamp(x, 0, width - w),
        .y = std.math.clamp(y, 0, height - h),
        .width = w,
        .height = h,
    };
}

// Classic rounds the long edge of a straightened frame first. Preserve
// the aspect ratio when deriving the other edge, even for portrait crops.
pub export fn sg_render_framed_size(width: f64, height: f64) Rect {
    const longest = @max(width, height);
    const scale = if (longest > 0) frameRound(longest) / longest else 1;
    return .{
        .x = 0,
        .y = 0,
        .width = @max(1, frameRound(width * scale)),
        .height = @max(1, frameRound(height * scale)),
    };
}

pub export fn sg_render_crop(extent: ?*const Rect, ratio: f64, center_x: f64, center_y: f64, result: ?*Rect) i32 {
    const rect = extent orelse return 1;
    const out = result orelse return 1;
    if (!(ratio > 0)) return 1;
    const w = @floor(least(rect.width, rect.height * ratio));
    const h = @floor(least(rect.height, rect.width / ratio));
    out.* = .{
        .x = rect.x + @round((rect.width - w) * center_x),
        .y = rect.y + @round((rect.height - h) * (1 - center_y)),
        .width = w,
        .height = h,
    };
    return 0;
}

pub export fn sg_crop_position(start: f64, delta: f64, travel: f64) f64 {
    if (!std.math.isFinite(start)) return 0.5;
    // A rounded preview can leave a sliver on a dimension that already fits.
    if (!std.math.isFinite(delta) or !std.math.isFinite(travel) or travel < 1) return start;
    return std.math.clamp(start + delta / travel, 0, 1);
}

const testing = std.testing;

test "crop honours origin, centre and downward vertical axis" {
    const extent = Rect{ .x = 10, .y = -20, .width = 300, .height = 200 };
    var crop: Rect = undefined;
    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 1, 0.5, 0.5, &crop));
    try testing.expectEqual(Rect{ .x = 60, .y = -20, .width = 200, .height = 200 }, crop);
    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 1, 1, 0.5, &crop));
    try testing.expectEqual(Rect{ .x = 110, .y = -20, .width = 200, .height = 200 }, crop);
    // 2:1 leaves 50 spare rows. A centre near the top maps to a high Core Image y.
    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 2, 0.5, 0, &crop));
    try testing.expectEqual(Rect{ .x = 10, .y = 30, .width = 300, .height = 150 }, crop);
    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 2, 0.5, 0.25, &crop));
    try testing.expectEqual(@as(f64, 18), crop.y); // 37.5 rounds to 38
    try testing.expectEqual(@as(i32, 1), sg_render_crop(&extent, 0, 0.5, 0.5, &crop));
}

test "drag moves a preset within its spare width or height and stops at either edge" {
    const extent = Rect{ .x = 0, .y = 0, .width = 300, .height = 200 };
    var crop: Rect = undefined;
    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 1, 0.5, 0.5, &crop));
    const x = sg_crop_position(0.5, 25, extent.width - crop.width);
    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 1, x, 0.5, &crop));
    try testing.expectEqual(@as(f64, 75), crop.x);
    try testing.expectEqual(@as(f64, 0.5), sg_crop_position(0.5, 25, extent.height - crop.height));

    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 2, 0.5, 0.5, &crop));
    const y = sg_crop_position(0.5, 10, extent.height - crop.height);
    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 2, 0.5, y, &crop));
    try testing.expectEqual(@as(f64, 15), crop.y);
    try testing.expectEqual(@as(f64, 0), sg_crop_position(y, -100, 50));
    try testing.expectEqual(@as(f64, 1), sg_crop_position(y, 100, 50));
}

test "invalid drag inputs never produce nonfinite crop positions" {
    try testing.expectEqual(@as(f64, 0.25), sg_crop_position(0.25, 10, -1));
    try testing.expectEqual(@as(f64, 0.25), sg_crop_position(0.25, 10, 0.5));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |bad| {
        try testing.expectEqual(@as(f64, 0.5), sg_crop_position(bad, 10, 50));
        try testing.expectEqual(@as(f64, 0.25), sg_crop_position(0.25, bad, 50));
        try testing.expectEqual(@as(f64, 0.25), sg_crop_position(0.25, 10, bad));
    }
}

test "crop floors its size and rounds its offset" {
    const extent = Rect{ .x = 0, .y = 0, .width = 101, .height = 50 };
    var crop: Rect = undefined;
    try testing.expectEqual(@as(i32, 0), sg_render_crop(&extent, 1.25, 0.5, 0.5, &crop));
    // Width 62.5 floors to 62, and the 19.5 offset rounds away from zero.
    try testing.expectEqual(Rect{ .x = 20, .y = 0, .width = 62, .height = 50 }, crop);
}

test "sensor diagonal straightens in pixels before mapping to EXIF orientation" {
    const sensor = Bounds{ .left = 380.0 / 900.0, .top = 0.1, .right = 520.0 / 900.0, .bottom = 0.9 };
    var frame: Bounds = undefined;
    try testing.expectEqual(@as(i32, 0), sg_render_framing(&sensor, 36.86989764584402, 900, 600, 1, &frame));
    try testing.expectApproxEqAbs(@as(f64, 400), (frame.right - frame.left) * 900, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 300), (frame.bottom - frame.top) * 600, 1e-9);
    const left = Bounds{ .left = 0, .top = 0.25, .right = 0.5, .bottom = 1 };
    try testing.expectEqual(@as(i32, 0), sg_render_framing(&left, 0, 900, 600, 3, &frame));
    try testing.expectEqual(Bounds{ .left = 0.5, .top = 0, .right = 1, .bottom = 0.75 }, frame);
    try testing.expectEqual(@as(i32, 0), sg_render_framing(&left, 0, 900, 600, 6, &frame));
    try testing.expectEqual(Bounds{ .left = 0, .top = 0, .right = 0.75, .bottom = 0.5 }, frame);
    try testing.expectEqual(@as(i32, 0), sg_render_framing(&left, 0, 900, 600, 8, &frame));
    try testing.expectEqual(Bounds{ .left = 0.25, .top = 0.5, .right = 1, .bottom = 1 }, frame);
}

test "unstraightened crop snaps the origin in sensor space before rotation" {
    const box = Bounds{ .left = 0.13313, .top = 0.18494, .right = 0.73455, .bottom = 0.88134 };
    const targets = [_]Rect{
        .{ .x = 799, .y = 740, .width = 3609, .height = 2786 },
        .{ .x = 1592, .y = 474, .width = 3609, .height = 2786 },
        .{ .x = 474, .y = 799, .width = 2786, .height = 3609 },
        .{ .x = 740, .y = 1592, .width = 2786, .height = 3609 },
    };
    for ([_]i64{ 1, 3, 6, 8 }, targets) |orientation, expected| {
        var frame: Bounds = undefined;
        try testing.expectEqual(@as(i32, 0), sg_render_framing(&box, 0, 6000, 4000, orientation, &frame));
        const size: Rect = if (orientation < 5)
            sg_render_framed_region(frame, 6000, 4000, orientation)
        else
            sg_render_framed_region(frame, 4000, 6000, orientation);
        try testing.expectEqual(expected, size);
    }
}

test "half-pixel ties survive reversal of both sensor axes" {
    const box = Bounds{ .left = 0.1, .top = 0.126625, .right = 0.22625, .bottom = 0.8 };
    for ([_]i64{ 1, 3 }) |orientation| {
        var frame: Bounds = undefined;
        try testing.expectEqual(@as(i32, 0), sg_render_framing(&box, 0, 6000, 4000, orientation, &frame));
        const region = sg_render_framed_region(frame, 6000, 4000, orientation);
        try testing.expectEqual(@as(f64, 758), region.width);
        try testing.expectEqual(@as(f64, 507), if (orientation == 1) region.y else 4000 - region.y - region.height);
    }
}

test "straightened crop derives the short edge from the rounded long edge" {
    // Two independent proportions where rounding each edge would add a pixel.
    const phone = sg_render_framed_size(4233.6, 4838.4);
    try testing.expectEqual(@as(f64, 4233), phone.width);
    try testing.expectEqual(@as(f64, 4838), phone.height);
    const ricoh = sg_render_framed_size(3895.0466, 1765.5061);
    try testing.expectEqual(@as(f64, 3895), ricoh.width);
    try testing.expectEqual(@as(f64, 1765), ricoh.height);
    const thin = sg_render_framed_size(0.1, 0.2);
    try testing.expectEqual(@as(f64, 1), thin.width);
    try testing.expectEqual(@as(f64, 1), thin.height);
}

test "invalid sensor framing leaves output untouched" {
    const full = Bounds{ .left = 0, .top = 0, .right = 1, .bottom = 1 };
    var frame = full;
    try testing.expectEqual(@as(i32, 1), sg_render_framing(null, 0, 900, 600, 1, &frame));
    try testing.expectEqual(@as(i32, 1), sg_render_framing(&full, 0, 900, 600, 1, null));
    try testing.expectEqual(@as(i32, 1), sg_render_framing(&full, 0, 0, 600, 1, &frame));
    for ([_]i64{ 0, 2, 4, 5, 7, 9 }) |orientation| {
        try testing.expectEqual(@as(i32, 1), sg_render_framing(&full, 0, 900, 600, orientation, &frame));
    }
    for ([_]f64{ -46, -5, 5, 46, std.math.nan(f64) }) |degrees| {
        try testing.expectEqual(@as(i32, 1), sg_render_framing(&full, degrees, 900, 600, 1, &frame));
    }
    var invalid = full;
    for ([_]f64{ -1, 1, 2, std.math.nan(f64) }) |x| {
        invalid.left = x;
        try testing.expectEqual(@as(i32, 1), sg_render_framing(&invalid, 0, 900, 600, 1, &frame));
    }
    try testing.expectEqual(full, frame);
}

// Inverse of sg_render_framing. A free crop precedes the user's turns,
// whereas a ratio crop is positioned on the already turned picture.
pub fn sensorCrop(settings: *@import("develop.zig").Settings, width: i64, height: i64, orientation: u32) !u32 {
    const Rotation = @import("raw_rotation.zig").Rotation;
    const initial: usize = @backingInt(try Rotation.fromTag(std.math.cast(u16, orientation) orelse return error.InvalidOrientation));
    const final = (initial + settings.turns % 4) % 4;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    if (width <= 0 or height <= 0) return error.InvalidCrop;
    var turns = initial;
    if (settings.crop_ratio > 0) {
        turns = final;
        const sideways = initial % 2 == 1;
        const plan = try @import("geometry.zig").Plan.init(@intCast(if (sideways) height else width), @intCast(if (sideways) width else height), settings.*);
        const cols = if (turns % 2 == 0) w else h;
        const rows = if (turns % 2 == 0) h else w;
        const far = plan.origin + plan.size;
        settings.crop = .{ plan.origin[0] / cols, plan.origin[1] / rows, far[0] / cols, far[1] / rows };
    }
    while (turns > 0) : (turns -= 1) {
        const l, const t, const r, const b = settings.crop;
        settings.crop = .{ t, 1 - r, b, 1 - l };
    }
    const l, const t, const r, const b = settings.crop;
    const radians = settings.straighten * std.math.pi / 180;
    const x = ((r - l) * @cos(radians) - (b - t) * (h / w) * @sin(radians)) / 2;
    const y = ((b - t) * @cos(radians) + (r - l) * (w / h) * @sin(radians)) / 2;
    const cx = (l + r) / 2;
    const cy = (t + b) / 2;
    const diagonal = Bounds{ .left = @max(0, cx - x), .top = @max(0, cy - y), .right = @min(1, cx + x), .bottom = @min(1, cy + y) };
    var check: Bounds = undefined;
    if (sg_render_framing(&diagonal, settings.straighten, width, height, 1, &check) != 0 or
        @abs(check.left - l) * w > 0.5 or @abs(check.top - t) * h > 0.5 or
        @abs(check.right - r) * w > 0.5 or @abs(check.bottom - b) * h > 0.5) return error.InvalidCrop;
    settings.crop = .{ diagonal.left, diagonal.top, diagonal.right, diagonal.bottom };
    return @as(Rotation, @fromBackingInt(@intCast(final))).tag();
}
