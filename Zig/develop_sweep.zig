//! Diagnostic bridge for Scripts/develop_sweep.py. Keep the picture, setting
//! layout, output dimensions and actual processing in the Develop modules.
const std = @import("std");
const d = @import("develop.zig");
const Point = @import("curve.zig").Point;
const Allocator = std.mem.Allocator;
const pages = std.heap.page_allocator;

const Recipe = struct {
    settings: d.Settings = .{},
    knots: [4][3]Point = undefined,
};

// Flatten the controls once, including every colour channel. A curve sweep
// moves the middle knot between black and white with both endpoints fixed.
const Controls = struct {
    index: usize = 0,
    knots: *[4][3]Point,
    curve: usize = 0,
    names: ?[*][*:0]const u8 = null,
    values: [*]f64,

    fn visit(self: *Controls, comptime name: [:0]const u8, ptr: anytype) void {
        const T = @TypeOf(ptr.*);
        // Masks are a list of their own, not a control to sweep.
        if (@typeInfo(T) == .optional) return;
        // Sweep one instance of the same controls as a Lightroom preset.
        if (T == @import("glow.zig").List) {
            const g = &ptr.entries[0];
            self.scalar("glow", &g.amount);
            var style: u32 = @backingInt(g.style);
            self.scalar("glow_style", &style);
            g.style = @fromBackingInt(style);
            self.scalar("glow_range", &g.range);
            self.scalar("glow_spread", &g.spread);
            self.scalar("glow_warmth", &g.warmth);
            self.scalar("glow_direction", &g.direction);
            self.scalar("glow_directional_softness", &g.softness);
            ptr.count = @intFromBool(g.amount != 0);
        } else if (T == d.Curve) {
            self.scalar(name, &self.knots[self.curve][1].y);
            self.curve += 1;
        } else switch (@typeInfo(T)) {
            .@"struct" => |info| inline for (info.field_names) |field| {
                const prefix = if (name.len == 0) "" else name ++ ".";
                self.visit(prefix ++ field, &@field(ptr.*, field));
            },
            .array => |info| inline for (0..info.len) |i| {
                self.visit(name ++ std.fmt.comptimePrint(".{d}", .{i}), &ptr[i]);
            },
            else => self.scalar(name, ptr),
        }
    }

    fn scalar(self: *Controls, comptime name: [:0]const u8, ptr: anytype) void {
        const integer = @typeInfo(@TypeOf(ptr.*)) == .int;
        const boolean = @TypeOf(ptr.*) == bool;
        if (self.names) |names| {
            names[self.index] = name.ptr;
            self.values[self.index] = if (boolean) @floatFromInt(@intFromBool(ptr.*)) else if (integer) @floatFromInt(ptr.*) else ptr.*;
        } else {
            const value = self.values[self.index];
            ptr.* = if (boolean) value != 0 else if (integer) @intFromFloat(value) else @floatCast(value);
        }
        self.index += 1;
    }

    fn fill(self: *Controls, recipe: *Recipe) void {
        @setEvalBranchQuota(50000);
        recipe.* = .{};
        for (&recipe.settings.curves, &recipe.knots) |*curve, *knots| {
            knots.* = .{ .{ .x = 0, .y = 0 }, .{ .x = 0.5, .y = 0.5 }, .{ .x = 1, .y = 1 } };
            curve.* = .{ .points = knots, .count = knots.len };
        }
        self.visit("", &recipe.settings);
        for (&recipe.settings.curves, recipe.knots) |*curve, knots| {
            if (knots[1].y == 0.5) curve.* = .{};
        }
    }
};

export fn sweep_controls(names: [*][*:0]const u8, values: [*]f64, size: *usize) usize {
    var recipe: Recipe = undefined;
    var controls = Controls{ .knots = &recipe.knots, .names = names, .values = values };
    controls.fill(&recipe);
    size.* = @sizeOf(Recipe);
    return controls.index;
}

export fn sweep_settings(recipe: *Recipe, values: [*]f64) *const d.Settings {
    var controls = Controls{ .knots = &recipe.knots, .values = values };
    controls.fill(recipe);
    return &recipe.settings;
}

// Count live requested bytes, excluding allocator padding, stacks and the
// read-only input held by the harness. The in-place picture stays live.
const Memory = struct {
    live: usize = 0,
    peak: usize = 0,

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        const buf = pages.rawAlloc(len, alignment, ra) orelse return null;
        self.live += len;
        self.peak = @max(self.live, self.peak);
        return buf;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        self.live -= buf.len;
        pages.rawFree(buf, alignment, ra);
    }

    const vtable = Allocator.VTable{ .alloc = alloc, .free = free, .resize = Allocator.noResize, .remap = Allocator.noRemap };
};

export fn sweep_apply(settings: *const d.Settings, pixels: [*]f32, width: usize, height: usize, edge: usize, result: *[3]usize) ?[*:0]const u8 {
    var memory = Memory{};
    var picture = d.Picture{ .pixels = pixels[0 .. width * height * 3], .width = width, .height = height, .full_long_edge = edge };
    d.apply(&picture, settings.*, .{ .ptr = &memory, .vtable = &Memory.vtable }) catch |err| return @errorName(err);
    if (memory.live != 0) return "ScratchLeak";
    result.* = .{ picture.width, picture.height, memory.peak + width * height * 3 * @sizeOf(f32) };
    return null;
}

// Integrate fractional pixels in linear light, including partial last rows.
// Use the same filter for the unedited source and the finished export.
export fn sweep_reduce(src: [*]const [3]f32, w: usize, h: usize, dst: [*][3]f32, width: usize, height: usize) void {
    const RGB = @Vector(3, f32);
    for (0..height) |y| {
        const top = y * h;
        const bottom = top + h;
        for (0..width) |x| {
            const left = x * w;
            const right = left + w;
            var sum: RGB = @splat(0);
            for (top / height..(bottom - 1) / height + 1) |j| {
                const dy = @min(bottom, (j + 1) * height) - @max(top, j * height);
                for (left / width..(right - 1) / width + 1) |i| {
                    const dx = @min(right, (i + 1) * width) - @max(left, i * width);
                    const rgb: RGB = src[j * w + i];
                    sum += rgb * @as(RGB, @splat(@floatFromInt(dx * dy)));
                }
            }
            dst[y * width + x] = sum / @as(RGB, @splat(@floatFromInt(w * h)));
        }
    }
}

// RAW preparation owns its buffers and doesn't borrow our scratch allocator.
// Sample current resident bytes during each render. Process high-water marks
// would carry the most expensive previous edit into every later measurement.
export fn sweep_resident_bytes() usize {
    if (comptime !@import("builtin").os.tag.isDarwin()) return 0;
    var count = std.c.TASK.VM.INFO_COUNT;
    var info: std.c.task_vm_info_data_t = undefined;
    if (std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &count) != 0) return 0;
    return info.resident_size;
}

const raw = @import("raw_develop.zig");

// A finished picture's Metal preview brings colours into ProPhoto as the camera's does.
export fn sweep_deliver(pixels: [*][3]f32, count: usize) void {
    for (pixels[0..count]) |*pixel| pixel.* = @import("gamut.zig").deliver(pixel.*);
}

pub export fn sweep_profile(frame: *const raw.Prepared, pixels: [*][4]u16, w: usize, h: usize, options: *const raw.Settings) c_int {
    return raw.sg_raw_profile(frame, if (options.monochrome) 2 else 1, pixels, w, h, options);
}
