//! A drag needs one restart point. Keep the input to the control that
//! moved, replacing it on the first change of a different control.
const std = @import("std");
const d = @import("develop.zig");
const allocator = std.heap.page_allocator;
const Point = @import("curve.zig").Point;

// First setting read by each pass. Group controls that run together.
pub const Stage = enum {
    calibration,
    contrast,
    highlights,
    glow,
    vibrance,
    mixer,
    regions,
    grey_mix,
    saturation,
    grading,
    texture,
    clarity,
    dehaze,
    luminance,
    sharpen,
    distortion,
    vertical,
    vignette,
    grain,
};

pub const Cache = struct {
    work: []f32 = &.{},
    saved: []f32 = &.{},
    size: [4]usize = undefined,
    scene: ?@import("develop_local.zig").Scene = null,
    noise_floor: ?f32 = null,
    settings: d.Settings = .{},
    mask_changes: @import("masks.zig").Changes = @splat(0),
    knots: std.ArrayList(Point) = .empty,
    stage: ?Stage = null,
    grain: @import("grain.zig").Field = .{},

    pub fn deinit(self: *Cache) void {
        self.grain.deinit();
        allocator.free(self.work);
        allocator.free(self.saved);
        self.knots.deinit(allocator);
    }

    pub fn pixels(self: *Cache, n: usize) ![]f32 {
        if (self.work.len == 0) self.work = try allocator.alloc(f32, n);
        std.debug.assert(self.work.len == n);
        return self.work;
    }

    pub fn sameCurves(self: *const Cache, settings: d.Settings) bool {
        var start: usize = 0;
        for (self.settings.curves, settings.curves) |old, curve| {
            if (old.count != curve.count) return false;
            if (curve.count == 0) continue;
            const points = curve.points orelse return false;
            if (curve.count > (std.math.maxInt(usize) - @intFromPtr(points)) / @sizeOf(Point)) return false;
            if (!std.mem.eql(u8, std.mem.sliceAsBytes(self.knots.items[start..][0..curve.count]), std.mem.sliceAsBytes(points[0..curve.count]))) return false;
            start += curve.count;
        }
        return true;
    }

    pub fn changed(self: *const Cache, settings: d.Settings) Stage {
        if (self.stage == null) return .texture;
        // Pass order differs from the field order in the C struct.
        // Enabling grain can enlarge a small crop to its display size.
        var earliest: ?Stage = if (@import("grain.zig").on(settings) != @import("grain.zig").on(self.settings) and settings.edge != 0) .vertical else null;
        for (std.enums.values(Stage), self.mask_changes, @import("masks.zig").changes(settings.masks)) |key, old, now| {
            if (old != now) {
                if (earliest == null or @backingInt(key) < @backingInt(earliest.?)) earliest = key;
                break;
            }
        }
        comptime var stage: Stage = .contrast;
        inline for (@typeInfo(d.Settings).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "masks")) continue;
            if (comptime @hasField(Stage, name)) stage = @field(Stage, name);
            const equal = if (comptime std.mem.eql(u8, name, "curves"))
                self.sameCurves(settings)
            else
                std.meta.eql(@field(self.settings, name), @field(settings, name));
            // Switching to or from monochrome also switches Vibrance off or on.
            const first = if (stage == .grey_mix and settings.vibrance != 0) Stage.vibrance else stage;
            if (!equal and (earliest == null or @backingInt(first) < @backingInt(earliest.?))) earliest = first;
        }
        return earliest orelse self.stage.?;
    }

    pub fn restore(self: *const Cache, pic: *d.Picture) void {
        pic.width, pic.height, pic.full_long_edge, pic.grain_edge = self.size;
        pic.scene = self.scene;
        pic.noise_floor = self.noise_floor;
        pic.pixels = pic.pixels[0 .. 3 * pic.width * pic.height];
        @memcpy(pic.pixels, self.saved[0..pic.pixels.len]);
    }

    pub fn save(self: *Cache, pic: *const d.Picture, stage: Stage) !void {
        if (self.saved.len == 0) self.saved = try allocator.alloc(f32, self.work.len);
        @memcpy(self.saved[0..pic.pixels.len], pic.pixels);
        self.size = .{ pic.width, pic.height, pic.full_long_edge, pic.grain_edge };
        self.scene = pic.scene;
        self.noise_floor = pic.noise_floor;
        self.stage = stage;
    }

    // Copy only after successful validation and rendering. The caller can
    // mutate or free all four knot arrays as soon as the call returns.
    pub fn remember(self: *Cache, settings: d.Settings) !void {
        self.settings = settings;
        self.mask_changes = @import("masks.zig").changes(settings.masks);
        self.settings.masks = null;
        self.knots.clearRetainingCapacity();
        for (&self.settings.curves) |*curve| {
            if (curve.count != 0) try self.knots.appendSlice(allocator, curve.points.?[0..curve.count]);
            curve.points = null;
        }
    }
};
