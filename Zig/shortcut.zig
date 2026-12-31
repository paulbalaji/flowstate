const std = @import("std");

// Fixed ABI tags shared with include/shortcut.h.
pub const Action = enum(u8) {
    none = 0,
    grid = 1,
    loupe = 2,
    develop = 3,
    grid_style = 4,
    info = 5,
    full = 6,
    lights = 7,
    clipping = 8,
    crop = 9,
    balance = 10,
    mono = 11,
    compare = 12,
    compare_photos = 54,
    zoom = 13,
    before = 14,
    navigate = 15,
    space = 16,
    panels = 17,
    escape = 18,
    strip = 20,
    sidebar = 21,
    inspector = 22,
    toolbar = 23,
    rate = 24,
    flag = 25,
    star = 26,
    rotate = 27,
    select_all = 28,
    copy = 29,
    paste = 30,
    reset = 31,
    ingest = 32,
    export_file = 33,
    auto = 34,
    reveal = 35,
    resize = 36,
    magnify = 37,
    adjust = 38,
    sync_settings = 39,
    paste_previous = 40,
    auto_sync = 41,
    sync_immediate = 42,
    match_total_exposures = 43,
    swap_crop_aspect = 44,
    finish_tool = 45,
    mask = 46,
    gradient = 47,
    mask_overlay = 48,
    invert_mask = 49,
    delete_mask = 50,
    step_mask = 51,
    rename_mask = 52,
    brush_size = 53,
    heal = 55,
    hide_spots = 56,
    delete_spot = 57,
    stack = 58,
    unstack = 59,
    toggle_stack = 60,
    promote = 61,
    add_target = 62,
    close_up = 63,
    _,
};

pub const Command = extern struct {
    action: Action = .none,
    value: i8 = 0,
    shift: bool = false,
    option: bool = false,
};

pub const Input = extern struct {
    command: bool = false,
    shift: bool = false,
    option: bool = false,
    control: bool = false,
    develop: bool = false,
    single: bool = false,
    cropping: bool = false,
    typing: bool = false,
    masking: bool = false,
    brushing: bool = false,
    healing: bool = false,
};

pub fn resolve(scalar: u32, input: Input) Command {
    if (input.typing or input.control) return .{};
    const key = if (scalar >= 'A' and scalar <= 'Z') scalar + ('a' - 'A') else scalar;
    const shift = input.shift;
    const direction: i8 = switch (key) {
        '+', '=' => 1,
        '-', '−', '_' => -1,
        else => 0,
    };

    // Command chords never fall through to unmodified photo actions.
    if (input.command) {
        if (input.option) {
            if (shift) return .{ .action = switch (key) {
                'a' => if (input.develop) .auto_sync else .none,
                'm' => .match_total_exposures,
                else => .none,
            } };
            return .{ .action = switch (key) {
                '1' => .loupe,
                '2' => .develop,
                's' => if (input.develop) .sync_immediate else .none,
                'v' => if (input.develop) .paste_previous else .none,
                else => .none,
            } };
        }
        if (direction != 0 and input.single) return .{ .action = .magnify, .value = direction };
        if (key == 'g') return .{ .action = if (shift) .unstack else .stack };
        if (key == 'u') return .{ .action = .auto, .shift = shift };
        if (shift) return .{ .action = switch (key) {
            'i' => .ingest,
            'e' => .export_file,
            'c' => .copy,
            'v' => .paste,
            'r' => .reset,
            's' => if (input.develop) .sync_settings else .none,
            else => .none,
        } };
        return switch (key) {
            'a' => .{ .action = .select_all },
            'r' => .{ .action = .reveal },
            '[', ']' => .{ .action = .rotate, .value = if (key == '[') -1 else 1 },
            else => .{},
        };
    }

    if (direction != 0) {
        if (input.develop) return .{ .action = .adjust, .value = direction, .shift = shift, .option = input.option };
        if (!input.single and !input.option) return .{ .action = .resize, .value = direction };
        return .{};
    }
    // The host moves focus instead when a control has the keyboard.
    if (key == '\t' or key == 0x19) return .{ .action = .panels, .shift = shift };
    // Up and Down walk the list of masks, and Option moves the mask itself.
    if (input.masking and !shift and (key == 0xf700 or key == 0xf701))
        return .{ .action = .step_mask, .value = if (key == 0xf700) -1 else 1, .option = input.option };
    if (input.option) return .{};
    switch (key) {
        '0'...'5' => return .{ .action = .rate, .value = @intCast(key - '0'), .shift = shift },
        'p' => return .{ .action = .flag, .value = 1, .shift = shift },
        'x' => {
            if (input.cropping) return .{ .action = if (shift) .none else .swap_crop_aspect };
            return .{ .action = .flag, .value = -1, .shift = shift };
        },
        'u' => return .{ .action = .flag, .shift = shift },
        'l' => return .{ .action = .lights, .value = if (shift) -1 else 1 },
        'm' => return .{ .action = .gradient, .value = @intFromBool(shift) },
        0xf702, 0xf703 => return .{ .action = .navigate, .value = if (key == 0xf702) -1 else 1, .shift = shift },
        else => {},
    }
    if (key == 's' and !input.masking and !input.cropping) return .{ .action = if (shift) .promote else .toggle_stack };
    if (input.masking and input.brushing and (key == '[' or key == ']'))
        return .{ .action = .brush_size, .value = if (key == '[') -1 else 1, .shift = shift };
    if (input.masking) switch (key) {
        'o' => return .{ .action = .mask_overlay, .value = @intFromBool(shift) },
        '\'' => return .{ .action = if (shift) .none else .invert_mask },
        0x08, 0x7f, 0xf728 => return .{ .action = if (shift) .none else .delete_mask },
        '\r', 0x03 => return .{ .action = if (shift) .none else .rename_mask },
        else => {},
    };
    if (shift) return .{ .action = if (key == 'w') .mask else .none };
    if (input.healing) switch (key) {
        '[', ']' => return .{ .action = .brush_size, .value = if (key == '[') -1 else 1 },
        'h' => return .{ .action = .hide_spots },
        0x7f, 0x08, 0xf728 => return .{ .action = .delete_spot },
        else => {},
    };
    if (key == '[' or key == ']') return .{ .action = .star, .value = if (key == '[') -1 else 1 };
    return .{ .action = switch (key) {
        '\r', 0x03 => if (input.cropping or input.healing) .finish_tool else .none,
        0x1b => .escape,
        0xf709 => .strip,
        0xf70a => .sidebar,
        0xf70b => .inspector,
        ' ' => .space,
        't' => .toolbar,
        'c' => if (input.develop) .none else .compare_photos,
        'b' => .add_target,
        'g' => .grid,
        'e' => .loupe,
        'd' => .develop,
        'f' => .full,
        'j' => if (input.develop) .clipping else if (!input.single) .grid_style else .none,
        'i' => if (input.single) .info else .none,
        'r' => .crop,
        'q' => .heal,
        'w' => .balance,
        'v' => .mono,
        'y' => .compare,
        'z' => .zoom,
        'n' => if (input.develop) .close_up else .none,
        '\\' => if (input.develop) .before else .none,
        else => .none,
    } };
}

pub fn allowsRepeat(action: Action) bool {
    return switch (action) {
        .adjust, .navigate, .star, .resize, .step_mask, .brush_size => true,
        else => false,
    };
}

pub export fn sg_shortcut(key: u32, input: Input) Command {
    return resolve(key, input);
}

pub export fn sg_shortcut_repeats(action: Action) bool {
    return allowsRepeat(action);
}

fn expectKey(key: u32, context: Input, expected: Command) !void {
    try std.testing.expectEqual(expected, sg_shortcut(key, context));
    var blocked = context;
    blocked.typing = true;
    try std.testing.expectEqual(Command{}, sg_shortcut(key, blocked));
    blocked = context;
    blocked.control = true;
    try std.testing.expectEqual(Command{}, sg_shortcut(key, blocked));
}

test "command ABI and key repeat policy" {
    try std.testing.expectEqual(4, @sizeOf(Command));
    try std.testing.expectEqual(11, @sizeOf(Input));
    for (0..256) |i| {
        const action: Action = @fromBackingInt(@intCast(i));
        const expected = action == .navigate or action == .star or action == .resize or action == .adjust or action == .step_mask or action == .brush_size;
        try std.testing.expectEqual(expected, sg_shortcut_repeats(action));
    }
}

test "bare keys, function keys and view-specific overlays" {
    const keys = [_]u32{ 'g', 'e', 'D', 'f', 'r', 'w', 'v', 'y', 'z', ' ', 't', 0x1b, 0xf709, 0xf70a, 0xf70b };
    const actions = [_]Action{ .grid, .loupe, .develop, .full, .crop, .balance, .mono, .compare, .zoom, .space, .toolbar, .escape, .strip, .sidebar, .inspector };
    for (keys, actions) |k, action| {
        try expectKey(k, .{}, .{ .action = action });
        try expectKey(k, .{ .shift = true }, .{ .action = if (k == 'w') .mask else .none });
        try expectKey(k, .{ .option = true }, .{});
    }
    const modes = [_]Input{ .{}, .{ .single = true }, .{ .single = true, .develop = true } };
    for (modes, [_]Action{ .grid_style, .none, .clipping }, [_]Action{ .none, .info, .info }, [_]Action{ .none, .none, .before }) |mode, j, i, before| {
        try expectKey('j', mode, .{ .action = j });
        try expectKey('i', mode, .{ .action = i });
        try expectKey('\\', mode, .{ .action = before });
    }
    for ([_]u32{ 0, '?', 0xf704, 0xf708, 0x1f4f7, 0x110067 }) |key| try expectKey(key, .{}, .{});
}

test "ratings, flags, selection, panels and lighting direction" {
    for ([_]bool{ false, true }) |shift| {
        const input = Input{ .shift = shift };
        for (0..6) |stars| {
            try expectKey(@intCast('0' + stars), input, .{ .action = .rate, .value = @intCast(stars), .shift = shift });
        }
        try expectKey('6', input, .{});
        for ("pXu", [_]i8{ 1, -1, 0 }) |key, value| {
            try expectKey(key, input, .{ .action = .flag, .value = value, .shift = shift });
            try expectKey(key, .{ .shift = shift, .option = true }, .{});
        }
        try expectKey('l', input, .{ .action = .lights, .value = if (shift) -1 else 1 });
        for ([_]u32{ 0xf702, 0xf703 }, [_]i8{ -1, 1 }) |key, value| {
            try expectKey(key, input, .{ .action = .navigate, .value = value, .shift = shift });
        }
        for ([_]u8{ '\t', 0x19 }) |key| {
            for ([_]bool{ false, true }) |option| {
                try expectKey(key, .{ .option = option, .shift = shift }, .{ .action = .panels, .shift = shift });
            }
        }
    }
}

test "crop shortcuts require unmodified keys and protect against rejection" {
    for ([_]u8{ 'X', '\r', 0x03 }, [_]Action{ .swap_crop_aspect, .finish_tool, .finish_tool }) |key, action| {
        try expectKey(key, .{ .cropping = true }, .{ .action = action });
        try expectKey(key, .{ .cropping = true, .shift = true }, .{});
        try expectKey(key, .{ .cropping = true, .option = true }, .{});
        try expectKey(key, .{ .cropping = true, .command = true }, .{});
    }
    try expectKey('\r', .{}, .{});
    try expectKey(0x03, .{}, .{});
}

test "command chords take precedence and never trigger bare actions" {
    const cmd = Input{ .command = true };
    const shifted = Input{ .command = true, .shift = true };
    const option = Input{ .command = true, .option = true, .single = true, .develop = true };
    for ("[]", [_]i8{ -1, 1 }) |key, value| {
        try expectKey(key, .{}, .{ .action = .star, .value = value });
        try expectKey(key, cmd, .{ .action = .rotate, .value = value });
        try expectKey(key, shifted, .{});
    }
    try expectKey('a', cmd, .{ .action = .select_all });
    try expectKey('r', cmd, .{ .action = .reveal });
    try expectKey('u', cmd, .{ .action = .auto });
    try expectKey('u', shifted, .{ .action = .auto, .shift = true });
    for ("ieCvR", [_]Action{ .ingest, .export_file, .copy, .paste, .reset }) |key, action| {
        try expectKey(key, shifted, .{ .action = action });
    }
    for ("12", [_]Action{ .loupe, .develop }) |key, action| {
        try expectKey(key, option, .{ .action = action });
        try expectKey(key, .{ .command = true, .option = true, .shift = true }, .{});
    }
    try expectKey('g', cmd, .{ .action = .stack });
    try expectKey('g', shifted, .{ .action = .unstack });
    for ("pxbs13vzc") |key| try expectKey(key, cmd, .{});
    for ("3pxu+Rc") |key| try expectKey(key, option, .{});
}

test "match total exposures requires exact modifiers in Grid, Loupe and Develop" {
    const modes = [_]Input{ .{}, .{ .single = true }, .{ .single = true, .develop = true } };
    for (modes) |mode| {
        for (0..8) |flags| {
            var input = mode;
            input.command = flags & 1 != 0;
            input.option = flags & 2 != 0;
            input.shift = flags & 4 != 0;
            try expectKey('M', input, switch (flags) {
                0, 4 => .{ .action = .gradient, .value = @intFromBool(input.shift) },
                7 => .{ .action = .match_total_exposures },
                else => .{},
            });
        }
    }
}

test "sync and previous settings require Develop and exact command modifiers" {
    for ([_]bool{ false, true }) |develop| {
        const shifted = Input{ .command = true, .shift = true, .single = true, .develop = develop };
        const option = Input{ .command = true, .option = true, .single = true, .develop = develop };
        var both = option;
        both.shift = true;
        try expectKey('S', shifted, .{ .action = if (develop) .sync_settings else .none });
        try expectKey('s', option, .{ .action = if (develop) .sync_immediate else .none });
        try expectKey('v', option, .{ .action = if (develop) .paste_previous else .none });
        try expectKey('A', both, .{ .action = if (develop) .auto_sync else .none });
        try expectKey('v', shifted, .{ .action = .paste });
        try expectKey('a', option, .{});
        try expectKey('v', both, .{});
        try expectKey('s', both, .{});
    }
}

test "size keys distinguish grid, loupe, magnification and slider step modifiers" {
    for ([_]u32{ '+', '=', '-', '−', '_' }, [_]i8{ 1, 1, -1, -1, -1 }) |key, value| {
        for ([_]bool{ false, true }) |shift| {
            try expectKey(key, .{ .shift = shift }, .{ .action = .resize, .value = value });
            try expectKey(key, .{ .single = true, .shift = shift }, .{});
            try expectKey(key, .{ .command = true, .shift = shift }, .{});
            try expectKey(key, .{ .command = true, .shift = shift, .single = true, .develop = true }, .{ .action = .magnify, .value = value });
            try expectKey(key, .{ .option = true, .shift = shift }, .{});
            for ([_]bool{ false, true }) |option| {
                try expectKey(key, .{ .develop = true, .single = true, .shift = shift, .option = option }, .{ .action = .adjust, .value = value, .shift = shift, .option = option });
            }
        }
    }
}

test "mask keys act only while Masking is open and Delete never reaches the library" {
    for ([_]bool{ false, true }) |option| for ([_]u32{ 0xf700, 0xf701 }, [_]i8{ -1, 1 }) |key, value| {
        try expectKey(key, .{ .masking = true, .option = option }, .{ .action = .step_mask, .value = value, .option = option });
        try expectKey(key, .{ .develop = true, .option = option }, .{});
    };
    // Brackets normally change the photo's star rating.
    for ([_]u32{ '[', ']' }, [_]i8{ -1, 1 }) |key, step| {
        try expectKey(key, .{ .masking = true }, .{ .action = .star, .value = step });
        for ([_]bool{ false, true }) |shift| {
            try expectKey(key, .{ .masking = true, .brushing = true, .shift = shift }, .{ .action = .brush_size, .value = step, .shift = shift });
        }
    }
    try expectKey('\r', .{ .masking = true }, .{ .action = .rename_mask });
    for ([_]u32{ 'O', '\'', 0x08, 0x7f, 0xf728 }, [_]Action{ .mask_overlay, .invert_mask, .delete_mask, .delete_mask, .delete_mask }) |key, action| {
        try expectKey(key, .{ .develop = true, .single = true, .masking = true }, .{ .action = action });
        try expectKey(key, .{ .develop = true, .single = true }, .{});
        try expectKey(key, .{ .masking = true, .command = true }, .{});
        try expectKey(key, .{ .masking = true, .option = true }, .{});
        try expectKey(key, .{ .masking = true, .shift = true }, if (action == .mask_overlay) .{ .action = action, .value = 1 } else .{});
    }
}
