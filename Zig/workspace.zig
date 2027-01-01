const std = @import("std");
const shortcut = @import("shortcut.zig");
const layout = @import("layout.zig");

pub const Workspace = extern struct {
    thumbnail: f64 = layout.default_thumbnail,
    lights: u8 = 0,
    grid_style: u8 = 1,
    info: u8 = 0,
    develop: bool = false,
    loupe: bool = false,
    crop: bool = false,
    healing: bool = false,
    sampling: bool = false,
    clipping: bool = false,
    compare: bool = false,
    before: bool = false,
    auto_sync: bool = false,
    sidebar: bool = true,
    inspector: bool = true,
    toolbar: bool = true,
    strip: bool = true,
    full: bool = false,
    zoom: u8 = 0,
    previous_zoom: u8 = 1,
    masking: bool = false,
    close_up: bool = false,

    fn magnify(self: *Workspace, value: u8) void {
        if (value != self.zoom) {
            self.previous_zoom = self.zoom;
            self.zoom = value;
        }
    }

    fn single(self: Workspace) bool {
        return self.develop or self.loupe;
    }

    fn open(self: *Workspace, module: shortcut.Action) void {
        self.full = false;
        if (module == .develop) {
            if (!self.develop) self.before = false;
            self.develop = true;
        } else {
            self.close_up = false;
            self.develop = false;
            self.auto_sync = false;
            self.loupe = module == .loupe;
            self.compare = false;
            self.before = false;
            sg_end_tools(self);
        }
    }
};

export fn sg_workspace_init() Workspace {
    return .{};
}

export fn sg_can_close_up(s: Workspace) bool {
    return s.develop and !s.compare and !s.crop and !s.healing and !s.masking and !s.sampling and !s.before and !s.full;
}

export fn sg_show_close_up(s: Workspace) bool {
    return s.close_up and s.sidebar and s.zoom == 0 and sg_can_close_up(s);
}

export fn sg_set_zoom(s: *Workspace, value: u8) void {
    if (!s.single()) s.loupe = true;
    s.magnify(@min(value, 2));
}

export fn sg_end_tools(s: *Workspace) void {
    s.crop = false;
    s.healing = false;
    s.sampling = false;
    s.masking = false;
}

// Buttons and keys feed the same reducer. No project or platform callbacks
// occur while mutating the value, so the host observes one complete change.
export fn sg_workspace_send(s: *Workspace, cmd: shortcut.Command) bool {
    return send(s, cmd);
}

fn send(s: *Workspace, cmd: shortcut.Command) bool {
    switch (cmd.action) {
        .grid, .loupe, .develop => {
            // In Develop, D goes back from a tool to the photo.
            sg_end_tools(s);
            s.open(cmd.action);
        },
        .grid_style => s.grid_style = (s.grid_style % 3 + 1) % 3,
        .info => s.info = (s.info % 3 + 1) % 3,
        .full => s.full = !s.full,
        .lights => s.lights = @intCast(@mod(@as(i16, s.lights) + cmd.value, 3)),
        .clipping => s.clipping = !s.clipping,
        .crop, .balance, .heal => {
            s.open(.develop);
            s.before = false;
            const prior = s.*;
            sg_end_tools(s);
            // The tool's own key closes it again.
            switch (cmd.action) {
                .crop => s.crop = !prior.crop,
                .heal => s.healing = !prior.healing,
                else => s.sampling = !prior.sampling,
            }
            if (s.crop or s.healing) s.inspector = true;
        },
        // A new gradient opens Masking, the tool's own key also closes it.
        .mask, .gradient => {
            const open = !s.masking or cmd.action == .gradient;
            s.open(.develop);
            s.before = false;
            s.inspector = true;
            sg_end_tools(s);
            s.masking = open;
        },
        .compare => {
            s.open(.develop);
            s.compare = !s.compare;
            s.before = false;
        },
        .before => {
            s.before = !s.before;
            s.sampling = false;
            s.compare = false;
        },
        .close_up => {
            if (!sg_can_close_up(s.*)) return false;
            s.close_up = !sg_show_close_up(s.*);
            if (s.close_up) {
                s.sidebar = true;
                s.magnify(0);
            }
        },
        .space, .zoom => {
            if (s.single()) {
                s.magnify(s.previous_zoom);
            } else {
                s.loupe = true;
                s.magnify(@intFromBool(cmd.action == .zoom));
            }
        },
        .magnify => {
            if (!s.single() and cmd.value > 0) s.loupe = true;
            s.magnify(if (cmd.value > 0) @min(2, s.zoom + 1) else s.zoom -| 1);
        },
        .panels => {
            const show = !(s.sidebar or s.inspector or (cmd.shift and s.strip));
            s.sidebar = show;
            s.inspector = show;
            if (cmd.shift) s.strip = show;
        },
        .escape => {
            // First only the tool, so the zoom you work at stays.
            if (s.crop or s.healing or s.masking) {
                sg_end_tools(s);
                return true;
            }
            if (sg_show_close_up(s.*)) {
                s.close_up = false;
                return true;
            }
            if (!s.full and s.zoom == 0 and !s.develop and !s.compare) s.loupe = false;
            s.full = false;
            s.compare = false;
            s.magnify(0);
            sg_end_tools(s);
        },
        .finish_tool => sg_end_tools(s),
        .strip => s.strip = !s.strip,
        .sidebar => s.sidebar = !s.sidebar,
        .inspector => s.inspector = !s.inspector,
        .toolbar => s.toolbar = !s.toolbar,
        .resize => s.thumbnail = layout.resized(s.thumbnail, cmd.value),
        else => return false,
    }
    return true;
}

export fn sg_mark_selection(s: Workspace) bool {
    return !s.single() and !s.full;
}

export fn sg_sync_selection(s: Workspace, active_selected: bool) bool {
    return s.develop and s.auto_sync and active_selected;
}

const canvas_whites = [_]f64{ 1.0, 0.75, 0.54, 0.35, 0.18, 0.0 };
// Darker Grey, until the user picks another.
const default_shade = 4;

export fn sg_canvas_shade(preference: i32) i32 {
    return if (preference < 0 or preference >= canvas_whites.len) default_shade else preference;
}

export fn sg_canvas_white(state: Workspace, preference: i32) f64 {
    if (state.lights == 1) return 0.09;
    if (state.lights > 1 or state.full) return 0.0;
    if (!state.single()) return 0.074;
    return canvas_whites[@intCast(sg_canvas_shade(preference))];
}

fn falloff(distance: f32, reach: f32) f32 {
    const t = @min(1, @max(0, distance / reach));
    return 1 - t * t * (3 - 2 * t);
}

fn chroma(r: f32, g: f32, b: f32) f32 {
    // First derivatives of D65 Lab a* and b* at sRGB grey 35.
    const a = 0.461 * (r - g) + 0.246 * (b - g);
    const v = 0.163 * (r - g) - 0.668 * (b - g);
    return @sqrt(a * a + v * v);
}

fn luma(r: f32, g: f32, b: f32) f32 {
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

const transfer = @import("dcp_map.zig");
const LightPixel = @Vector(4, f32);

// A separable Gaussian. Copy one row or column so both passes can use the same storage.
fn soften(pixels: [*][4]f32, comptime width: usize, comptime height: usize, comptime sigma: f32) void {
    @setFloatMode(.optimized);
    const radius = comptime @as(usize, @intFromFloat(@ceil(3.5 * sigma)));
    const kernel = comptime blk: {
        var weights: [radius + 1]f32 = undefined;
        var sum: f32 = 0;
        for (&weights, 0..) |*v, i| {
            const x = @as(f32, @floatFromInt(i)) / sigma;
            v.* = @exp(-0.5 * x * x);
            sum += if (i == 0) v.* else 2 * v.*;
        }
        for (&weights) |*v| v.* /= sum;
        break :blk weights;
    };
    inline for (.{ width, height }, .{ 1, width }) |length, stride| {
        var line: [length + 2 * radius]LightPixel = undefined;
        for (0..width * height / length) |i| {
            const start = if (stride == 1) i * width else i;
            for (0..length) |j| line[radius + j] = pixels[start + j * stride];
            @memset(line[0..radius], line[radius]);
            @memset(line[radius + length ..], line[radius + length - 1]);
            for (0..length) |j| {
                const centre = j + radius;
                var total = line[centre] * @as(LightPixel, @splat(kernel[0]));
                for (1..radius + 1) |k| total += (line[centre - k] + line[centre + k]) * @as(LightPixel, @splat(kernel[k]));
                pixels[start + j * stride] = total;
            }
        }
    }
}

/// Stretch the thumbnail in sRGB as the window does, then spread the light in linear RGB.
/// Outside the photo the last pixel runs all the way to the edge of the window.
fn blurLight(source: *const [40][64]LightPixel, comptime width: usize, comptime height: usize, comptime sigma: f32, x: f32, y: f32, w: f32, h: f32, result: [*][4]f32) void {
    for (0..height) |row| {
        const v = std.math.clamp((@as(f32, @floatFromInt(row)) + 0.5 - y) * 40 / h - 0.5, 0, 39);
        const top: usize = @intFromFloat(v);
        const upper = &source[top];
        const lower = &source[@min(top + 1, 39)];
        for (0..width) |col| {
            const u = std.math.clamp((@as(f32, @floatFromInt(col)) + 0.5 - x) * 64 / w - 0.5, 0, 63);
            const i: usize = @intFromFloat(u);
            const j = @min(i + 1, 63);
            const p = mix(mix(upper[i], upper[j], u - @floor(u)), mix(lower[i], lower[j], u - @floor(u)), v - @floor(v));
            const pixel = &result[row * width + col];
            inline for (0..3) |c| pixel[c] = @floatCast(transfer.decode(p[c]));
            pixel[3] = 1;
        }
    }
    soften(result, width, height, sigma);
    for (result[0 .. width * height]) |*pixel| {
        inline for (0..3) |c| pixel[c] = @floatCast(transfer.encode(std.math.clamp(pixel[c], 0, 1)));
    }
}

/// The mount and Shell stretch one soft thumbnail. Glow also needs a softer copy placed at Fit.
export fn sg_blur_light(rgba: [*][4]u8, shell: bool, picture: ?[*][4]f32, x: f32, y: f32, w: f32, h: f32) void {
    var source: [40][64]LightPixel = undefined;
    for (&source, 0..) |*row, i| for (row, rgba[i * 64 ..][0..64]) |*pixel, p| {
        pixel.* = @as(LightPixel, @floatFromInt(@as(@Vector(4, u8), p))) / @as(LightPixel, @splat(255));
    };
    if (picture) |grid| blurLight(&source, 160, 100, 10.9, x, y, w, h, grid);
    var soft: [64 * 40][4]f32 = undefined;
    if (shell) blurLight(&source, 64, 40, 2.9, 0, 0, 64, 40, &soft) else blurLight(&source, 64, 40, 0.6, 0, 0, 64, 40, &soft);
    for (rgba[0..soft.len], soft) |*pixel, colour| {
        inline for (0..3) |i| pixel[i] = @intFromFloat(@round(255 * colour[i]));
    }
}

export fn sg_photo_rim(rgba: [*]u8, count: usize, shell: bool) void {
    for (0..count) |i| {
        const pixel = rgba[i * 4 ..][0..4];
        const r: f32 = @floatFromInt(pixel[0]);
        const g: f32 = @floatFromInt(pixel[1]);
        const b: f32 = @floatFromInt(pixel[2]);
        const grey = luma(r, g, b);
        // Frost keeps most of the photo's light variation. The coloured rim
        // needs more chroma than panel light against the lighter mount.
        const base = if (shell) 148 + grey * (92.0 / 255.0) else 166 + grey * (46.0 / 255.0);
        // Limit the local chroma without amplifying near-grey noise.
        const gain = if (shell) 0.20 else 2.35 * 9.4 / @max(6, chroma(r, g, b));
        inline for (.{ r, g, b }, 0..) |channel, c| {
            pixel[c] = @intFromFloat(std.math.clamp(base + gain * (channel - grey), 0, 255));
        }
    }
}

/// The input is the blurred thumbnail, before edits. Quantise only once, at the end.
export fn sg_shell_light(rgba: [*]u8, count: usize) void {
    var noise = Noise{};
    for (0..count) |i| {
        const pixel = rgba[i * 4 ..][0..4];
        const grey = luma(@floatFromInt(pixel[0]), @floatFromInt(pixel[1]), @floatFromInt(pixel[2]));
        // Six sRGB levels at this grey span less than three L*.
        @memset(pixel[0..3], @intFromFloat(39 + grey * (6.0 / 255.0) + noise.next()));
    }
}

/// Added before rounding. One offset for all three channels keeps neutral pixels neutral.
const Noise = struct {
    seed: u32 = 1,
    fn next(noise: *Noise) f32 {
        noise.seed = noise.seed *% 1664525 +% 1013904223;
        return @as(f32, @floatFromInt(noise.seed >> 16)) / 65536;
    }
};

// The light and its colour reach far into the panels, and every colour comes out about as strong. Only
// a cast too faint to see in the photo stays as faint here. Where a photo would leave text less than
// 4.5 to 1 or slider labels less than 7 to 1, `most` holds the light back, there and nowhere else.
const glow = .{ .base = 17, .light = 33, .reach = 320, .least = 0.3, .chroma = 33, .chroma_reach = 120, .knee = 6, .most = 0.035 };

/// `picture` is the blurred thumbnail, before edits, in sRGB from 0 to 1. It covers the window and the
/// photo lies in it where Fit shows it. In 8 bits its faint colours would come out in steps.
export fn sg_glow_light(rgba: [*]u8, width: usize, height: usize, picture: [*]const [4]f32, columns: usize, rows: usize, left: f32, top: f32, right: f32, bottom: f32) void {
    @setFloatMode(.optimized);
    const across = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(columns));
    const down = @as(f32, @floatFromInt(height)) / @as(f32, @floatFromInt(rows));
    // The brightest light that reaches a panel.
    var high: f32 = 96;
    for (0..rows) |row| for (0..columns) |col| {
        const x = (@as(f32, @floatFromInt(col)) + 0.5) * across;
        const y = (@as(f32, @floatFromInt(row)) + 0.5) * down;
        if (x > left and x < right and y > top and y < bottom) continue;
        const p = picture[row * columns + col];
        high = @max(high, 255 * luma(p[0], p[1], p[2]));
    };
    var noise = Noise{};
    for (0..height) |row| {
        const y = @as(f32, @floatFromInt(row)) + 0.5;
        const dy = @max(0, @max(top - y, y - bottom));
        const v = std.math.clamp(y / down - 0.5, 0, @as(f32, @floatFromInt(rows - 1)));
        const above: usize = @intFromFloat(v);
        const upper = picture[above * columns ..];
        const lower = picture[@min(above + 1, rows - 1) * columns ..];
        for (0..width) |col| {
            const x = @as(f32, @floatFromInt(col)) + 0.5;
            const dx = @max(0, @max(left - x, x - right));
            const u = std.math.clamp(x / across - 0.5, 0, @as(f32, @floatFromInt(columns - 1)));
            const i: usize = @intFromFloat(u);
            const j = @min(i + 1, columns - 1);
            const p = mix(mix(upper[i], upper[j], u - @floor(u)), mix(lower[i], lower[j], u - @floor(u)), v - @floor(v)) * @as(@Vector(4, f32), @splat(255));
            const grey = luma(p[0], p[1], p[2]);
            const distance = @sqrt(dx * dx + dy * dy);
            const near = @max(0, 1 - distance / glow.reach);
            const light = near * near;
            const level = glow.least + (1 - glow.least) * @min(1, grey / high);
            const base = glow.base + light * level * glow.light + noise.next();
            if (distance >= glow.chroma_reach) {
                const shade: u8 = @intFromFloat(base);
                rgba[(row * width + col) * 4 ..][0..4].* = .{ shade, shade, @intFromFloat(base + 2 * (1 - light)), 255 };
                continue;
            }
            const c = chroma(p[0], p[1], p[2]);
            const beside = @max(0, 1 - distance / glow.chroma_reach);
            const gain = glow.chroma * beside * beside * c / (c * c + glow.knee * glow.knee);
            const lit = held(.{ base + gain * (p[0] - grey), base + gain * (p[1] - grey), base + gain * (p[2] - grey) + 2 * (1 - light) });
            rgba[(row * width + col) * 4 ..][0..4].* = .{ @intFromFloat(lit[0]), @intFromFloat(lit[1]), @intFromFloat(lit[2]), 255 };
        }
    }
}

/// Darkens a colour to the luminance `glow.most`, in its own hue. Grey reaches it at 53, so only strong
/// colours do. It runs for every pixel, so a cubic stands in for the sRGB curve.
fn held(colour: @Vector(3, f32)) @Vector(3, f32) {
    const lit = @max(colour, @as(@Vector(3, f32), @splat(0)));
    const v = lit / @as(@Vector(3, f32), @splat(255));
    const linear = v * (v * (v * @as(@Vector(3, f32), @splat(0.3053)) + @as(@Vector(3, f32), @splat(0.6822))) + @as(@Vector(3, f32), @splat(0.0125)));
    const sum = luma(linear[0], linear[1], linear[2]);
    return lit * @as(@Vector(3, f32), @splat(@sqrt(glow.most / @max(glow.most, sum))));
}

fn mix(a: @Vector(4, f32), b: @Vector(4, f32), t: f32) @Vector(4, f32) {
    return a + (b - a) * @as(@Vector(4, f32), @splat(t));
}

export fn sg_next_rating(rating: i32, step: i32) i32 {
    return std.math.clamp(rating +| step, 0, 5);
}

export fn sg_rotate(turns: i32, step: i32) i32 {
    return @intCast(@mod(@as(i64, turns) + step, 4));
}

export fn sg_neighbor(index: isize, count: isize, delta: isize) isize {
    if (index < 0 or index >= count) return -1;
    const next = index +| delta;
    return if (next < 0 or next >= count) -1 else next;
}

/// A row of the window beside a stage that ends where the row begins, beside one colour.
fn besideStage(colour: [3]f32, brightest: f32, row: *[360][4]u8) void {
    // The brightest part of the photo is lower down, out of the row.
    const picture = [_][4]f32{ .{ colour[0], colour[1], colour[2], 1 }, .{ colour[0], colour[1], colour[2], 1 }, .{ brightest, brightest, brightest, 1 } };
    var rows: [6][360][4]u8 = undefined;
    sg_glow_light(std.mem.asBytes(&rows), 360, rows.len, &picture, 1, picture.len, -100, -100, 0, 100);
    row.* = rows[0];
}

test "Shell and Glow light a window without a graphics device" {
    // A white top and a black bottom. Blur in linear light, with no dark border from outside the picture.
    var thumbnail: [64 * 40][4]u8 = undefined;
    var picture: [160 * 100][4]f32 = undefined;
    for ([_]bool{ true, false }) |shell| {
        @memset(thumbnail[0 .. 64 * 20], .{ 255, 255, 255, 255 });
        @memset(thumbnail[64 * 20 ..], .{ 0, 0, 0, 255 });
        sg_blur_light(&thumbnail, shell, if (shell) null else &picture, 30, 10, 100, 60);
        try std.testing.expectEqual(255, thumbnail[0][0]);
        try std.testing.expectEqual(0, thumbnail[thumbnail.len - 1][0]);
        try std.testing.expect(thumbnail[64 * 20][0] > 0 and thumbnail[64 * 19][0] < 255);
    }
    // The horizon at 40 stays there after placing the picture above the middle of the window.
    try std.testing.expectApproxEqAbs(1, picture[0][0], 0.001);
    try std.testing.expectApproxEqAbs(0, picture[picture.len - 1][0], 0.001);
    try std.testing.expectApproxEqAbs(0.735, picture[40 * 160][0], 0.03);
    try std.testing.expectEqual(picture[40 * 160], picture[41 * 160 - 1]);
}

test "Glow lets the photo colour the panels, dark photos too" {
    // Left of the stage lies as much panel. Mean of the strongest channel less the weakest.
    for ([_][3]f32{ .{ 0.88, 0.57, 0.2 }, .{ 0.2, 0.26, 0.36 }, .{ 0.16, 0.2, 0.1 } }) |colour| {
        var row: [360][4]u8 = undefined;
        besideStage(colour, 0.9, &row);
        var sum: u32 = 0;
        for (row[0..225]) |p| sum += @max(p[0], p[1], p[2]) - @min(p[0], p[1], p[2]);
        try std.testing.expect(sum > 225 * 7);
        try std.testing.expect(row[0][1] > row[160][1] and row[160][1] > row[330][1]);
    }
}

test "a cast too faint to see in the photo stays faint in Glow" {
    var row: [360][4]u8 = undefined;
    besideStage(.{ 0.95, 0.94, 0.93 }, 0, &row);
    try std.testing.expect(row[0][0] <= row[0][2] + 10);
}

test "text stays readable on panels that any photo lights in Glow" {
    const relative = struct {
        fn of(pixel: [4]u8) f64 {
            var sum: f64 = 0.05;
            for (pixel[0..3], [_]f64{ 0.2126, 0.7152, 0.0722 }) |value, weight| {
                sum += weight * std.math.pow(f64, (@as(f64, @floatFromInt(value)) / 255 + 0.055) / 1.055, 2.4);
            }
            return sum;
        }
    }.of;
    for (0..27) |i| {
        const levels = [_]f32{ 0, 0.5, 1 };
        var row: [360][4]u8 = undefined;
        besideStage(.{ levels[i % 3], levels[i / 3 % 3], levels[i / 9] }, 0, &row);
        // Color.restInk on words, 8 pt from the stage. WorkspaceAppearance.sliderLabel, 10 pt from it.
        for (row[8..]) |pixel| try std.testing.expect(relative(@splat(160)) / relative(pixel) >= 4.5);
        for (row[10..]) |pixel| try std.testing.expect(relative(@splat(196)) / relative(pixel) >= 7);
    }
}

test "one reducer handles button and keyboard module changes" {
    var state = sg_workspace_init();
    try std.testing.expect(send(&state, shortcut.resolve('r', .{})));
    try std.testing.expect(state.develop and state.inspector and state.crop);
    try std.testing.expect(send(&state, .{ .action = .balance }));
    try std.testing.expect(!state.crop and state.sampling);
    try std.testing.expect(send(&state, .{ .action = .grid }));
    try std.testing.expect(sg_mark_selection(state) and !state.sampling);
    try std.testing.expect(send(&state, .{ .action = .full }));
    try std.testing.expect(!sg_mark_selection(state));
    try std.testing.expect(!send(&state, .{ .action = .paste }));
}

test "one tool at a time, and Escape and Return close it without losing the zoom" {
    const tools = [_]shortcut.Action{ .crop, .heal };
    for (tools) |tool| for ([_]shortcut.Action{ .escape, .finish_tool, tool }) |end| {
        var state = Workspace{ .develop = true, .zoom = 1, .inspector = false };
        _ = send(&state, .{ .action = .balance });
        for (tools) |other| {
            if (other != tool) _ = send(&state, .{ .action = other });
        }
        _ = send(&state, .{ .action = tool });
        try std.testing.expect(state.inspector and !state.sampling);
        try std.testing.expect(state.crop == (tool == .crop) and state.healing == (tool == .heal));
        _ = send(&state, .{ .action = end });
        try std.testing.expect(!state.crop and !state.healing and state.zoom == 1 and state.develop);
    };
}

test "white balance samples only the edited frame" {
    var state = sg_workspace_init();
    try std.testing.expect(send(&state, shortcut.resolve('w', .{})));
    try std.testing.expect(state.develop and state.sampling);
    try std.testing.expect(send(&state, shortcut.resolve('\\', .{ .develop = true, .single = true })));
    try std.testing.expect(state.before and !state.sampling);
    try std.testing.expect(send(&state, shortcut.resolve('w', .{ .develop = true, .single = true })));
    try std.testing.expect(!state.before and state.sampling);
}

test "panel visibility and photo navigation remain bounded" {
    var state = sg_workspace_init();
    _ = send(&state, .{ .action = .panels, .shift = true });
    try std.testing.expect(!state.sidebar and !state.inspector and !state.strip);
    _ = send(&state, .{ .action = .panels });
    try std.testing.expect(state.sidebar and state.inspector and !state.strip);
    try std.testing.expect(sg_neighbor(0, 2, -1) == -1 and sg_neighbor(0, 2, 1) == 1);
    try std.testing.expect(sg_neighbor(1, 2, std.math.maxInt(isize)) == -1);
    try std.testing.expect(sg_next_rating(5, 1) == 5 and sg_rotate(0, -1) == 3);
    state.open(.develop);
    state.auto_sync = true;
    try std.testing.expect(!sg_sync_selection(state, false) and sg_sync_selection(state, true));
}

test "canvas shades apply to Develop and Loupe and invalid preferences use medium grey" {
    for ([_]f64{ 1.0, 0.75, 0.54, 0.35, 0.18, 0.0 }, 0..) |white, index| {
        const preference: i32 = @intCast(index);
        try std.testing.expectEqual(preference, sg_canvas_shade(preference));
        try std.testing.expectEqual(white, sg_canvas_white(.{ .develop = true }, preference));
        try std.testing.expectEqual(white, sg_canvas_white(.{ .loupe = true }, preference));
        try std.testing.expectEqual(0.074, sg_canvas_white(.{}, preference));
    }
    for ([_]i32{ std.math.minInt(i32), -1, 6, std.math.maxInt(i32) }) |invalid| {
        try std.testing.expectEqual(4, sg_canvas_shade(invalid));
        try std.testing.expectEqual(0.18, sg_canvas_white(.{ .develop = true }, invalid));
    }
}

test "dimmed lights take precedence over full screen and lights out stays black" {
    try std.testing.expectEqual(0.09, sg_canvas_white(.{ .lights = 1 }, 0));
    try std.testing.expectEqual(0.09, sg_canvas_white(.{ .lights = 1, .full = true }, 5));
    try std.testing.expectEqual(0.0, sg_canvas_white(.{ .develop = true, .lights = 2 }, 0));
    try std.testing.expectEqual(0.0, sg_canvas_white(.{ .loupe = true, .full = true }, 0));
    try std.testing.expectEqual(0.0, sg_canvas_white(.{ .full = true }, 0));
}

test "Masking replaces the other tools, and Escape closes it without losing the zoom" {
    var state = sg_workspace_init();
    _ = send(&state, shortcut.resolve('r', .{}));
    _ = send(&state, shortcut.resolve('W', .{ .shift = true }));
    try std.testing.expect(state.develop and state.masking and !state.crop);
    _ = send(&state, shortcut.resolve('m', .{ .develop = true, .single = true, .masking = true }));
    _ = send(&state, .{ .action = .zoom });
    try std.testing.expect(state.masking and state.zoom != 0);
    _ = send(&state, .{ .action = .escape });
    try std.testing.expect(!state.masking and state.zoom != 0 and state.develop);
    _ = send(&state, shortcut.resolve('M', .{ .shift = true }));
    _ = send(&state, shortcut.resolve('W', .{ .shift = true }));
    try std.testing.expect(!state.masking);
    for ([_]shortcut.Action{ .crop, .balance, .grid }) |tool| {
        _ = send(&state, .{ .action = .gradient });
        _ = send(&state, .{ .action = tool });
        try std.testing.expect(!state.masking);
    }
}
