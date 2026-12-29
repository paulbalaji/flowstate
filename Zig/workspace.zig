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

// Buttons and keys feed the same reducer. No catalogue or platform callbacks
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

fn tintGain(r: f32, g: f32, b: f32, strength: f32) f32 {
    // First derivatives of D65 Lab a* and b* at sRGB grey 35.
    // Limit the local chroma without amplifying near-grey noise.
    const a = 0.461 * (r - g) + 0.246 * (b - g);
    const v = 0.163 * (r - g) - 0.668 * (b - g);
    return strength * 9.4 / @max(6, @sqrt(a * a + v * v));
}

export fn sg_photo_rim(rgba: [*]u8, count: usize, shell: bool) void {
    for (0..count) |i| {
        const pixel = rgba[i * 4 ..][0..4];
        const r: f32 = @floatFromInt(pixel[0]);
        const g: f32 = @floatFromInt(pixel[1]);
        const b: f32 = @floatFromInt(pixel[2]);
        const grey = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        // Frost keeps most of the photo's light variation. The coloured rim
        // needs more chroma than panel light against the lighter mount.
        const base = if (shell) 148 + grey * (92.0 / 255.0) else 166 + grey * (46.0 / 255.0);
        const gain = if (shell) 0.20 else tintGain(r, g, b, 2.35);
        inline for (.{ r, g, b }, 0..) |channel, c| {
            pixel[c] = @intFromFloat(std.math.clamp(base + gain * (channel - grey), 0, 255));
        }
    }
}

/// The input is the blurred thumbnail, before edits. Quantise only once, after
/// the two falloffs. A shared rounding offset keeps neutral pixels neutral.
export fn sg_panel_light(rgba: [*]u8, width: usize, height: usize, shell: bool, left: f32, top: f32, right: f32, bottom: f32) void {
    var seed: u32 = 1;
    for (0..height) |row| {
        const y = @as(f32, @floatFromInt(row)) + 0.5;
        const dy = @max(top - y, y - bottom);
        for (0..width) |col| {
            const pixel = rgba[(row * width + col) * 4 ..][0..4];
            const r: f32 = @floatFromInt(pixel[0]);
            const g: f32 = @floatFromInt(pixel[1]);
            const b: f32 = @floatFromInt(pixel[2]);
            const grey = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            seed = seed *% 1664525 +% 1013904223;
            const noise = @as(f32, @floatFromInt(seed >> 16)) / 65536;
            if (shell) {
                // Six sRGB levels at this grey span less than three L*.
                @memset(pixel[0..3], @intFromFloat(39 + grey * (6.0 / 255.0) + noise));
                continue;
            }
            const x = @as(f32, @floatFromInt(col)) + 0.5;
            const dx = @max(left - x, x - right);
            const light = falloff(dx, 150) * falloff(dy, 150);
            const base = 17 + light * (17 + grey * (4.0 / 255.0)) + noise;
            const tint = falloff(dx, 32) * falloff(dy, 32);
            const gain = if (tint > 0) tintGain(r, g, b, tint) else 0;
            pixel[0] = @intFromFloat(base + gain * (r - grey));
            pixel[1] = @intFromFloat(base + gain * (g - grey));
            pixel[2] = @intFromFloat(base + gain * (b - grey) + 2 * (1 - light));
        }
    }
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

test "panel light keeps amber at the edge and clear of the sliders" {
    var row: [180][4]u8 = undefined;
    @memset(&row, .{ 225, 145, 52, 255 });
    sg_panel_light(std.mem.asBytes(&row), row.len, 1, false, 0, 0, 0, 1);
    try std.testing.expect(row[0][0] > row[0][2] + 12);
    for (row[32..]) |pixel| {
        try std.testing.expectEqual(pixel[0], pixel[1]);
        try std.testing.expect(pixel[2] >= pixel[0] and pixel[2] <= pixel[0] + 2);
        try std.testing.expectEqual(255, pixel[3]);
    }
    try std.testing.expect(row[80][0] > row[151][0]);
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
