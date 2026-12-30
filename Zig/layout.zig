const std = @import("std");

// Mirrors include/layout.h. Return complete snapshots so controls sharing a
// viewport use one set of dimensions throughout a SwiftUI layout pass.
const Extent = extern struct { width: f64, height: f64 };
const Defaults = extern struct {
    minimum: Extent = .{ .width = 820, .height = 500 },
    initial: Extent = .{ .width = 1320, .height = 830 },
    thumbnail_min: f64 = 130,
    thumbnail_max: f64 = 330,
    thumbnail_default: f64 = 210,
};
const defaults = Defaults{};
pub const default_thumbnail: f64 = defaults.thumbnail_default;

const Workspace = extern struct {
    left: f64,
    right: f64,
    canvas: f64,
    gap: f64,
    navigator: f64,
    project: f64,
    toolbar_height: f64,
    toolbar_spacing: f64,
    thumbnail_rail: f64,
    status_height: f64,
    strip: f64,
    strip_gap: f64,
    strip_inset: f64,
    strip_cell: Extent,
    compact_toolbar: u32,
};

const Grid = extern struct {
    cell: f64,
    height: f64,
    gap: f64,
    inset: f64,
    columns: u32,
};

const Comparison = extern struct { gap: f64, stacked: u32 };
const Inspector = extern struct {
    histogram: f64,
    toolbox: f64,
    footer: f64,
    panel_inset: f64,
    wheel: f64,
    single_wheel: f64,
    detail_inset: f64,
    detail_magnified: f64,
};

const Floating = extern struct { right: f64, top: f64, height: f64, tight: u32 };

const MarkPlaces = extern struct { flag_x: f64, top: f64, warning_right: f64, warning_room: f64, lift: f64, centre_y: f64, small: u32 };
/// The least space between two marks.
const mark_gap = 2;

fn dimension(value: f64) f64 {
    return if (std.math.isFinite(value)) @max(0, value) else 0;
}

pub export fn sg_layout_config() Defaults {
    return defaults;
}

// AppKit already removed the menu bar and Dock. Leave a small
// margin around new windows without changing restored window sizes.
pub export fn sg_initial_size(available_width: f64, available_height: f64) Extent {
    const margin = 12;
    return .{
        .width = std.math.clamp(dimension(available_width) - 2 * margin, defaults.minimum.width, defaults.initial.width),
        .height = std.math.clamp(dimension(available_height) - 2 * margin, defaults.minimum.height, defaults.initial.height),
    };
}

pub export fn sg_workspace_layout(width: f64, height: f64, show_left: u32, show_right: u32) Workspace {
    const w = @max(defaults.minimum.width, dimension(width));
    const h = @max(defaults.minimum.height, dimension(height));
    const left = if (show_left != 0) std.math.clamp(@round(w * 0.17), 186, 260) else 0;
    const right = if (show_right != 0) std.math.clamp(@round(w * 0.23), 268, 350) else 0;
    const gap: f64 = 1;
    const canvas = w - left - right - (if (show_left != 0) gap else 0) - (if (show_right != 0) gap else 0);
    const compact = canvas < 510;
    // Match the side and lower gutters, leaving one divider above the frames.
    const strip_inset = std.math.clamp(@round((h - 500) / 46) + 8, 8, 15);
    const tile = std.math.clamp(@round(h * 0.092), 50, 110);
    return .{
        .left = left,
        .right = right,
        .canvas = canvas,
        .gap = gap,
        // A landscape 3:2 photo fills the width of the panel between its margins.
        .navigator = @min(@round(@max(0, left - 20) / 1.5), @max(64, @round(h * 0.25 - 61))),
        // From the window buttons (83) to 24 before the wordmark, half of which is 29.
        .project = @min(320, w / 2 - 83 - 24 - 29),
        .toolbar_height = 32,
        .toolbar_spacing = if (compact) 6 else 11,
        .thumbnail_rail = if (compact) 64 else 88,
        .status_height = 30,
        .strip = tile + gap + strip_inset,
        .strip_gap = 1,
        .strip_inset = strip_inset,
        .strip_cell = .{ .width = tile, .height = tile },
        .compact_toolbar = @intFromBool(compact),
    };
}

pub export fn sg_floating_layout(width: f64, height: f64, panel_width: f64, panel_height: f64, right: f64, top: f64, margin: f64) Floating {
    const snap = 24;
    const stage_width = dimension(width);
    const tallest = @max(0, dimension(height) - 2 * margin);
    const xmax = @max(margin, stage_width - dimension(panel_width) - margin);
    const ymax = @max(margin, margin + tallest - dimension(panel_height));
    var x = std.math.clamp(dimension(right), margin, xmax);
    var y = std.math.clamp(dimension(top), margin, ymax);
    const corner_x = if (x - margin <= xmax - x) margin else xmax;
    const corner_y = if (y - margin <= ymax - y) margin else ymax;
    if (@abs(x - corner_x) <= snap and @abs(y - corner_y) <= snap) {
        x = corner_x;
        y = corner_y;
    }
    // The open panel would cover almost half of a stage this narrow.
    return .{ .right = x, .top = y, .height = tallest, .tight = @intFromBool(stage_width < 528) };
}

fn preference(value: f64) f64 {
    return if (dimension(value) > 0) value else defaults.thumbnail_default;
}

pub fn resized(current: f64, direction: i8) f64 {
    return sg_resize_thumbnail(current, direction);
}

pub export fn sg_resize_thumbnail(preferred: f64, direction: i32) f64 {
    return std.math.clamp(preference(preferred) + @as(f64, @floatFromInt(direction)) * 20, defaults.thumbnail_min, defaults.thumbnail_max);
}

pub export fn sg_grid_layout(width: f64, preferred: f64, viewport_height: f64, style: u8) Grid {
    return gridLayout(width, preferred, viewport_height, style, null);
}

const Review = struct { photos: usize, frame_width: f64, frame_height: f64 };

pub export fn sg_review_layout(width: f64, viewport_height: f64, style: u8, photos: usize, frame_width: f64, frame_height: f64) Grid {
    return gridLayout(width, defaults.thumbnail_min, viewport_height, style, .{ .photos = photos, .frame_width = frame_width, .frame_height = frame_height });
}

fn gridLayout(width: f64, preferred: f64, viewport_height: f64, style: u8, review: ?Review) Grid {
    const inset = 5;
    const gap = 3;
    const span = @max(1, dimension(width) - 2 * inset) + gap;
    // A wide single-column tile must still fit in a short window with its
    // filename and camera settings visible. Grid style 0 omits both rows.
    const labels: f64 = switch (style) {
        0 => 0,
        1 => 23,
        else => 23 + 19,
    };
    // Import and Try choose the columns before the frame takes its space,
    // then fit them inside it. A full card starts at the smallest Library size.
    const room = span + if (review) |r| dimension(r.frame_width) else 0;
    var columns = std.math.clamp(@round(room / (preference(preferred) + gap)), 1, 65535);
    if (review) |r| {
        const total: f64 = @floatFromInt(@max(1, r.photos));
        columns = @min(columns, total);
        while (columns > 1) {
            const rows = @ceil(total / (columns - 1));
            const row = (room / (columns - 1) - gap) * 0.72 + labels + gap;
            if (rows * row - gap + 2 * inset > dimension(viewport_height) + dimension(r.frame_height)) break;
            columns -= 1;
        }
    }
    const cell = span / columns - gap;
    const available = @max(1, dimension(viewport_height) - 2 * inset - labels);
    const height = if (viewport_height > 0) @min(cell * 0.72, available) else cell * 0.72;
    return .{ .cell = cell, .height = height, .gap = gap, .inset = inset, .columns = @intFromFloat(columns) };
}

pub export fn sg_comparison_layout(width: f64, height: f64, image_width: f64, image_height: f64, turns: i32) Comparison {
    const rotated = @mod(turns, 2) != 0;
    const w = if (rotated) image_height else image_width;
    const h = if (rotated) image_width else image_height;
    const aspect = dimension(w) / @max(1, dimension(h));
    // Splitting along the longer relative axis maximises the fitted image area.
    return .{ .gap = 2, .stacked = @intFromBool(dimension(width) < dimension(height) * aspect) };
}

const Viewport = extern struct { x: f64, y: f64, width: f64, height: f64 };

// Snap the origin to a photo pixel. Rounding the centre instead would move
// the image by half a pixel when the backing width changes parity.
pub export fn sg_viewport_pixels(w: f64, h: f64, screen_w: f64, screen_h: f64, x: f64, y: f64, zoom: i32) Viewport {
    if (zoom <= 0) return .{ .x = 0, .y = 0, .width = w, .height = h };
    const scale: f64 = @floatFromInt(zoom);
    const width = @min(w, @max(1, @ceil(screen_w / scale)));
    const height = @min(h, @max(1, @ceil(screen_h / scale)));
    return .{
        .x = std.math.clamp(@round(x * w - width / 2), 0, w - width),
        .y = std.math.clamp(@round(y * h - height / 2), 0, h - height),
        .width = width,
        .height = height,
    };
}

pub export fn sg_inspector_layout(width: f64, height: f64, measured_panel_width: f64) Inspector {
    // The same on both sides. The scrollbar only shows while scrolling and may pass over the last letters.
    const inset = 10;
    const span = dimension(width);
    const h = dimension(height);
    const compact = h < 540;
    // The width inside a permanent scroll bar. Without one it is the whole width.
    const measured = dimension(measured_panel_width);
    const panel = (if (measured > 0) measured else span) - 2 * inset;
    const wheel = @max(60, @floor(panel / 2) - 26);
    return .{
        .histogram = @round(@max(40, @min(span * 0.34, h * 0.16))),
        .toolbox = if (compact) 30 else 36,
        .footer = if (compact) 32 else 41,
        .panel_inset = inset,
        .wheel = wheel,
        .single_wheel = wheel * 1.7,
        .detail_inset = 34,
        .detail_magnified = 810,
    };
}

test "workspace reserves exactly one gap for each visible side panel" {
    for ([_]u32{ 0, 1 }) |left| {
        for ([_]u32{ 0, 1 }) |right| {
            const layout = sg_workspace_layout(1320, 830, left, right);
            const gaps: f64 = @floatFromInt(left + right);
            try std.testing.expectEqual(@as(f64, 1320), layout.left + layout.right + layout.canvas + gaps * layout.gap);
            try std.testing.expectEqual(@as(f64, if (left != 0) 224 else 0), layout.left);
            try std.testing.expectEqual(@as(f64, if (right != 0) 304 else 0), layout.right);
            try std.testing.expectEqual(@as(f64, if (left != 0) 136 else 0), layout.navigator);
        }
    }
}

// The flag, the warning and what sits at the bottom left keep to the corners of the photo itself. Where two would
// touch, they give way outwards into the empty space of the frame. If that is still too little, the stack count takes
// its small form and only then the flag leaves the photo's edge.
pub export fn sg_place_marks(frame: Extent, photo: Extent, flag: Extent, warning: f64, below: f64, small: f64, centre: Extent) MarkPlaces {
    const scale = if (photo.width > 0 and photo.height > 0) @min(frame.width / photo.width, frame.height / photo.height) else 0;
    const shown: Extent = if (scale > 0) .{ .width = photo.width * scale, .height = photo.height * scale } else frame;
    const side = (frame.width - shown.width) / 2;
    const edge = (frame.height - shown.height) / 2;

    const crowded = @max(0, flag.width + mark_gap + warning - shown.width);
    const warning_right = @max(0, side - crowded);
    const flag_x = @max(0, @min(side, frame.width - warning_right - warning - mark_gap - flag.width));

    var top = @max(0, @min(edge, frame.height - flag.height));
    const room = frame.height - top - flag.height - mark_gap;
    const bare = below > room;
    const lift = if (bare) 0 else @min(edge, room - below);
    if (bare) top = @max(0, @min(top, frame.height - small - mark_gap - flag.height));

    const under = top + flag.height + mark_gap;
    const left = (frame.width - centre.width) / 2;
    const beside = left >= flag_x + flag.width + mark_gap and left + centre.width + mark_gap <= frame.width - warning_right - warning;
    const middle = (frame.height - centre.height) / 2;
    return .{
        .flag_x = flag_x,
        .top = top,
        .warning_right = warning_right,
        .warning_room = frame.width - warning_right - flag_x - flag.width - mark_gap,
        .lift = lift,
        .centre_y = @min(if (beside) middle else @max(middle, under), frame.height - centre.height),
        .small = @intFromBool(bare),
    };
}

const Box = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,

    fn apart(a: Box, b: Box) bool {
        const near = mark_gap - 1e-9;
        return a.x + a.width + near <= b.x or b.x + b.width + near <= a.x or
            a.y + a.height + near <= b.y or b.y + b.height + near <= a.y;
    }
};

test "marks on a photo never touch, from the smallest filmstrip to the largest grid, whatever its shape" {
    const Case = struct { frame: Extent, flag: Extent, warning: f64, below: f64, small: f64, centre: Extent };
    const cases = [_]Case{
        // The smallest and the largest filmstrip, a virtual copy, and the smallest and the largest grid.
        .{ .frame = .{ .width = 44, .height = 33 }, .flag = .{ .width = 12, .height = 12 }, .warning = 12, .below = 16, .small = 10, .centre = .{ .width = 14, .height = 14 } },
        .{ .frame = .{ .width = 44, .height = 33 }, .flag = .{ .width = 12, .height = 12 }, .warning = 12, .below = 10, .small = 10, .centre = .{ .width = 14, .height = 14 } },
        .{ .frame = .{ .width = 96, .height = 85 }, .flag = .{ .width = 15, .height = 15 }, .warning = 15, .below = 16, .small = 10, .centre = .{ .width = 17, .height = 17 } },
        .{ .frame = .{ .width = 118, .height = 89 }, .flag = .{ .width = 20, .height = 20 }, .warning = 20, .below = 24, .small = 10, .centre = .{ .width = 20, .height = 20 } },
        .{ .frame = .{ .width = 318, .height = 233 }, .flag = .{ .width = 20, .height = 20 }, .warning = 20, .below = 24, .small = 10, .centre = .{ .width = 20, .height = 20 } },
    };
    for (cases) |c| {
        var step: f64 = -40;
        while (step <= 40) : (step += 1) {
            const shape = @exp2(step / 10); // from 1:16 to 16:1
            const m = sg_place_marks(c.frame, .{ .width = 1000 * shape, .height = 1000 }, c.flag, c.warning, c.below, c.small, c.centre);
            const height = if (m.small != 0) c.small else c.below;
            // The count can be as wide as the frame.
            const boxes = [_]Box{
                .{ .x = m.flag_x, .y = m.top, .width = c.flag.width, .height = c.flag.height },
                .{ .x = c.frame.width - m.warning_right - c.warning, .y = m.top, .width = c.warning, .height = c.flag.height },
                .{ .x = 0, .y = c.frame.height - m.lift - height, .width = c.frame.width, .height = height },
            };
            for (boxes, 0..) |a, i| {
                try std.testing.expect(a.x >= -1e-9 and a.y >= -1e-9 and a.x + a.width <= c.frame.width + 1e-9 and a.y + a.height <= c.frame.height + 1e-9);
                for (boxes[i + 1 ..], i + 1..) |b, j| if (!a.apart(b)) {
                    std.debug.print("marks {d} and {d} touch on a photo of {d:.2}:1 in {d} by {d}\n", .{ i, j, shape, c.frame.width, c.frame.height });
                    return error.MarksTouch;
                };
            }
            // During an export the middle holds a mark and there is no count.
            const middle: Box = .{ .x = (c.frame.width - c.centre.width) / 2, .y = m.centre_y, .width = c.centre.width, .height = c.centre.height };
            try std.testing.expect(middle.y + middle.height <= c.frame.height + 1e-9);
            for (boxes[0..2]) |top| try std.testing.expect(top.apart(middle));
            // Words beside the warning stay clear of the flag too.
            try std.testing.expect(m.warning_room >= c.warning - 1e-9 and c.frame.width - m.warning_right - m.warning_room >= m.flag_x + c.flag.width + mark_gap - 1e-9);
        }
        // An ordinary photo has room for all of them on its own corners.
        const usual = sg_place_marks(c.frame, .{ .width = 3, .height = 2 }, c.flag, c.warning, c.below, c.small, c.centre);
        const height = c.frame.width / 1.5;
        try std.testing.expect(usual.small == 0 and usual.flag_x == 0 and usual.warning_right == 0);
        try std.testing.expectApproxEqAbs((c.frame.height - height) / 2, usual.top, 1e-9);
    }
}

test "filmstrip has square cells and responsive three-sided gutters" {
    const compact = sg_workspace_layout(820, 500, 1, 1);
    try std.testing.expect(compact.strip + compact.status_height == 89);
    try std.testing.expect(compact.strip_cell.height == 50);
    try std.testing.expect(sg_workspace_layout(1320, 830, 1, 1).strip_cell.height == 76);
    var previous: f64 = 0;
    for (500..1441) |height| {
        const layout = sg_workspace_layout(1320, @floatFromInt(height), 1, 1);
        const side = layout.strip_cell.width;
        try std.testing.expect(side == layout.strip_cell.height and side >= previous and side <= 110);
        try std.testing.expect(layout.strip == side + layout.strip_gap + layout.strip_inset);
        try std.testing.expect(layout.strip_gap == 1 and layout.strip_inset >= 8 and layout.strip_inset <= 15);
        previous = side;
    }
}

test "minimum, compact breakpoint and large screen limits" {
    const small = sg_workspace_layout(std.math.nan(f64), -20, 1, 1);
    try std.testing.expect(small.canvas == 364 and small.project == 274 and small.strip == 59);
    try std.testing.expect(small.compact_toolbar == 1 and small.thumbnail_rail == 64);
    try std.testing.expect(sg_workspace_layout(965, 580, 1, 1).compact_toolbar == 1);
    try std.testing.expect(sg_workspace_layout(966, 580, 1, 1).compact_toolbar == 0);
    const large = sg_workspace_layout(3600, 2160, 1, 1);
    try std.testing.expect(large.left == 260 and large.right == 350 and large.strip == 126 and large.project == 320);
}

test "grid fills the available width and rounds midpoint ties upwards" {
    const grid = sg_grid_layout(539.5, 210, 600, 1);
    try std.testing.expect(grid.columns == 3);
    try std.testing.expectApproxEqAbs(@as(f64, 539.5), 3 * grid.cell + 2 * grid.gap + 2 * grid.inset, 1e-9);
    try std.testing.expect(sg_grid_layout(0, 0, 0, 0).columns == 1);
    try std.testing.expect(sg_grid_layout(std.math.floatMax(f64), 210, 0, 0).columns == 65535);
    try std.testing.expect(resized(default_thumbnail, 1) == 230);
    try std.testing.expect(resized(322, 1) == 330 and resized(134, -1) == 130);
}

test "initial window and largest grid previews fit reduced work areas" {
    const laptop = sg_initial_size(1280, 720);
    try std.testing.expect(laptop.width == 1256 and laptop.height == 696);
    try std.testing.expectEqual(defaults.initial, sg_initial_size(1900, 1050));
    try std.testing.expectEqual(defaults.minimum, sg_initial_size(810, 480));
    try std.testing.expect(sg_grid_layout(504, 330, 353, 0).height == 343);
    try std.testing.expect(sg_grid_layout(504, 330, 353, 1).height == 320);
    try std.testing.expect(sg_grid_layout(504, 330, 353, 2).height == 301);
    try std.testing.expect(sg_grid_layout(504, 330, 750, 2).height == 494 * 0.72);
}

test "comparison considers turns and defaults to horizontal at equal aspect" {
    try std.testing.expect(sg_comparison_layout(700, 600, 3, 2, 0).stacked == 1);
    try std.testing.expect(sg_comparison_layout(700, 600, 3, 2, -1).stacked == 0);
    try std.testing.expect(sg_comparison_layout(900, 600, 3, 2, 2).stacked == 0);
    try std.testing.expect(sg_comparison_layout(700, 600, 0, 0, 0).stacked == 0);
    const retina = sg_viewport_pixels(9528, 6328, 913, 360, 1, 0, 1);
    try std.testing.expect(retina.x == 8615 and retina.y == 0 and retina.width == 913 and retina.height == 360);
    const small = sg_viewport_pixels(320, 500, 913, 360, 0, 0.5, 2);
    try std.testing.expect(small.x == 0 and small.y == 160 and small.width == 320 and small.height == 180);
}

test "inspector keeps the tools in one place and accounts for a visible scrollbar" {
    const narrow = sg_inspector_layout(268, 380, 0);
    try std.testing.expect(narrow.histogram == 61 and narrow.toolbox == 30 and narrow.footer == 32);
    try std.testing.expect(narrow.wheel == 98);
    const normal = sg_inspector_layout(304, 540, 0);
    try std.testing.expect(normal.histogram == 86 and normal.toolbox == 36 and normal.footer == 41);
    try std.testing.expect(normal.wheel == 116);
    const scrolled = sg_inspector_layout(304, 540, 261);
    try std.testing.expect(scrolled.wheel == 94);
}

test "a floating panel snaps to its corner and stays inside every stage" {
    const home = sg_floating_layout(790, 640, 240, 300, 0, 0, 10);
    try std.testing.expectEqual(Floating{ .right = 10, .top = 10, .height = 620, .tight = 0 }, home);
    try std.testing.expectEqual(home, sg_floating_layout(790, 640, 240, 300, 34, 30, 10));
    try std.testing.expectEqual(home, sg_floating_layout(790, 640, 240, 300, std.math.nan(f64), -50, 10));
    // Down the edge it stays where it was let go.
    try std.testing.expectEqual(@as(f64, 200), sg_floating_layout(790, 640, 240, 300, 12, 200, 10).top);
    const far = sg_floating_layout(790, 640, 240, 300, 5000, 5000, 10);
    try std.testing.expectEqual(@as(f64, 540), far.right);
    try std.testing.expectEqual(@as(f64, 330), far.top);
    const small = sg_floating_layout(364, 380, 240, 900, 5000, 5000, 10);
    try std.testing.expectEqual(Floating{ .right = 114, .top = 10, .height = 360, .tight = 1 }, small);
    try std.testing.expectEqual(far, sg_floating_layout(790, 640, 240, 300, 520, 320, 10));
    const inset = sg_floating_layout(790, 640, 240, 300, 10, 10, 6);
    try std.testing.expectEqual(Floating{ .right = 6, .top = 6, .height = 628, .tight = 0 }, inset);
}
