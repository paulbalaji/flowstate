//! A drag needs one restart point. Keep the input to the control that
//! moved, replacing it on the first change of a different control.
const std = @import("std");
const d = @import("develop.zig");
const allocator = std.heap.page_allocator;
const Point = @import("curve.zig").Point;

// First setting read by each pass. Group controls that run together.
pub const Stage = enum {
    calibration,
    profile,
    contrast,
    highlights,
    mixer,
    regions,
    grey_mix,
    vibrance,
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
    size: [3]usize = undefined,
    settings: d.Settings = .{},
    had_profile: bool = false,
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

    fn sameCurves(self: *const Cache, settings: d.Settings) bool {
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
        // A borrowed profile can change in place or be released between calls.
        if (settings.profile != null or self.had_profile) return .profile;
        // The mixer runs before curves, which precede it in the C struct.
        var earliest: ?Stage = null;
        comptime var stage: Stage = .contrast;
        inline for (@typeInfo(d.Settings).@"struct".field_names) |name| {
            if (comptime @hasField(Stage, name)) stage = @field(Stage, name);
            const equal = if (comptime std.mem.eql(u8, name, "curves"))
                self.sameCurves(settings)
            else
                std.meta.eql(@field(self.settings, name), @field(settings, name));
            if (!equal and (earliest == null or @backingInt(stage) < @backingInt(earliest.?))) earliest = stage;
        }
        return earliest orelse self.stage.?;
    }

    pub fn restore(self: *const Cache, pic: *d.Picture) void {
        pic.width, pic.height, pic.full_long_edge = self.size;
        pic.pixels = pic.pixels[0 .. 3 * pic.width * pic.height];
        @memcpy(pic.pixels, self.saved[0..pic.pixels.len]);
    }

    pub fn save(self: *Cache, pic: *const d.Picture, stage: Stage) !void {
        if (self.saved.len == 0) self.saved = try allocator.alloc(f32, self.work.len);
        @memcpy(self.saved[0..pic.pixels.len], pic.pixels);
        self.size = .{ pic.width, pic.height, pic.full_long_edge };
        self.stage = stage;
    }

    // Copy only after successful validation and rendering. The caller can
    // mutate or free all four knot arrays as soon as the call returns.
    pub fn remember(self: *Cache, settings: d.Settings) !void {
        self.settings = settings;
        self.had_profile = settings.profile != null;
        self.settings.profile = null;
        self.knots.clearRetainingCapacity();
        for (&self.settings.curves) |*curve| {
            if (curve.count != 0) try self.knots.appendSlice(allocator, curve.points.?[0..curve.count]);
            curve.points = null;
        }
    }
};
