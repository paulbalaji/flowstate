//! Source-space selections. Geometry resamples the already adjusted RGB.
//! Positions are fractions of each axis. Distances use the long edge.
const std = @import("std");
const limits = @import("mask_limits.zig");
const brush = @import("brush.zig");
const d = @import("develop.zig");
const Point = [2]f32;
const Vec = @Vector(2, f32);
const clamp = std.math.clamp;
const invalid = error.InvalidMask;

fn unit(x: f32) f32 {
    return clamp(x, 0, 1);
}

fn length2(delta: Vec) f32 {
    return @reduce(.Add, delta * delta);
}

fn valid(p: Point) bool {
    return @abs(p[0]) <= 16 and @abs(p[1]) <= 16;
}

// Grey-card exposure sweeps give a fourth-order linear gradient. Radial
// feather has a short tail beyond the ellipse, even at zero. Interpolate
// monotone profiles at fifths of the radius, contracting the narrowest
// profile about the edge. The GPU receives the same eight ordinates.
const Feather = struct {
    scale: f32 = 1,
    knots: [8]f32 = @splat(0),

    fn init(amount: f32) Feather {
        const profiles = [_]@Vector(8, f32){
            .{ 1, 0.98, 0.95, 0.85, 0.63, 0.21, 0.03, 0 },
            .{ 1, 1, 0.995, 0.94, 0.71, 0.21, 0.012, 0 },
            .{ 1, 0.994, 0.95, 0.80, 0.48, 0.193, 0.046, 0 },
            .{ 1, 0.917, 0.79, 0.615, 0.37, 0.157, 0.04, 0 },
            .{ 1, 0.84, 0.63, 0.434, 0.26, 0.123, 0.033, 0 },
        };
        const i: usize = @intFromFloat(@min(3, amount * 4));
        const f = amount * 4 - @as(f32, @floatFromInt(i));
        return .{ .scale = 1 / @min(1, 0.01 + 3.96 * amount), .knots = profiles[i] + (profiles[i + 1] - profiles[i]) * @as(@Vector(8, f32), @splat(f)) };
    }

    fn slope(a: f32, b: f32) f32 {
        return if (a + b == 0) 0 else 2 * a * b / (a + b);
    }

    fn at(self: *const Feather, r: f32) f32 {
        const x = 5 * (1 + (r - 1) * self.scale);
        if (x >= 7) return 0;
        if (x <= 0) return 1;
        const i: usize = @intFromFloat(x);
        const t = x - @as(f32, @floatFromInt(i));
        const k = &self.knots;
        const a = k[i];
        const b = k[i + 1];
        const left = slope(a - k[i -| 1], b - a);
        const right = slope(b - a, k[@min(7, i + 2)] - b);
        return a + (b - a) * t * t * (3 - 2 * t) + t * (1 - t) * ((1 - t) * left - t * right);
    }
};

pub const Grid = struct {
    width: usize,
    height: usize,
    aspect: Vec,
    step: f32,
    orientation: u8,

    pub fn init(width: usize, height: usize, orientation: u8) Grid {
        const step = 1 / @as(f32, @floatFromInt(@max(width, height)));
        const aspect = Vec{ @as(f32, @floatFromInt(width)) * step, @as(f32, @floatFromInt(height)) * step };
        return .{ .width = width, .height = height, .step = step, .orientation = orientation, .aspect = if (orientation >= 5) .{ aspect[1], aspect[0] } else aspect };
    }

    pub fn original(self: Grid, p: Vec) Vec {
        return @import("edit_coordinates.zig").unturn(p * @as(Vec, @splat(self.step)), self.aspect, self.orientation);
    }
    fn centre(self: Grid, i: usize) Vec {
        const p = Vec{ @floatFromInt(i % self.width), @floatFromInt(i / self.width) };
        return self.original(p + @as(Vec, @splat(0.5)));
    }
};

pub const Linear = struct { start: Point, end: Point };
/// `radii` can point either way along an axis when they are the `diagonal` to a corner.
pub const Radial = struct { centre: Point, radii: Point, diagonal: bool = false, angle: f32 = 0, feather: f32 = 0.5 };
pub const Component = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    edge: f32 = 0,
    feather: f32 = 0,
    combine: enum { add, subtract, intersect } = .add,
    invert: bool = false,
    shape: union(enum) { linear: Linear, radial: Radial, brush: []const u8, subject: []const u8, group: []const Component },

    pub fn validate(self: Component) error{InvalidMask}!void {
        if (self.edge != 0 or self.feather != 0) return invalid;
        switch (self.shape) {
            .brush, .subject => |key| _ = try brush.head(key),
            .group => |items| {
                if (items.len == 0) return invalid;
                for (items) |item| {
                    if (item.shape == .group) return invalid;
                    try item.validate();
                }
            },
            .linear => |l| if (!valid(l.start) or !valid(l.end) or std.meta.eql(l.start, l.end)) return invalid,
            .radial => |r| {
                if (!valid(r.centre) or !valid(r.radii) or !(@reduce(.Min, if (r.diagonal) @abs(@as(Vec, r.radii)) else @as(Vec, r.radii)) >= 1e-6 and @abs(r.angle) <= 360 and r.feather >= 0 and r.feather <= 1)) return invalid;
            },
        }
    }
};

// Project once per shape. Radii use the long edge on both axes.
pub const Selection = struct {
    component: Component,
    origin: Vec = @splat(0),
    axis: Vec = @splat(0),
    feather: Feather = .{},
    coverage: []const u16 = &.{},
    children: []const Selection = &.{},
    pub fn init(grid: Grid, component: Component, a: Allocator) error{ InvalidMask, OutOfMemory }!Selection {
        return resolve(grid, component, a, &.empty);
    }

    pub fn resolve(grid: Grid, component: Component, a: Allocator, planes: *const brush.Planes) error{ InvalidMask, OutOfMemory }!Selection {
        try component.validate();
        var result = Selection{ .component = component };
        switch (component.shape) {
            .brush, .subject => |key| {
                const canvas = planes.get(try brush.head(key)) orelse return invalid;
                if (canvas.width != grid.width or canvas.height != grid.height) return invalid;
                result.coverage = canvas.pixels;
            },
            .linear => |shape| {
                // The falloff is steeper at one end. Lightroom inverts it by swapping the ends.
                const l = if (component.invert) @TypeOf(shape){ .start = shape.end, .end = shape.start } else shape;
                result.component.invert = false;
                result.origin = grid.aspect * @as(Vec, l.start);
                // Subtract before scaling, so a short valid gradient cannot
                // collapse when two endpoints round to the same pixel.
                const offset = grid.aspect * (@as(Vec, l.end) - @as(Vec, l.start));
                result.axis = offset / @as(Vec, @splat(@max(1e-30, length2(offset))));
            },
            .radial => |r| {
                // Lightroom stores opposite corners relative to each original
                // axis. Defer conversion until the source dimensions are known.

                result.origin = grid.aspect * @as(Vec, r.centre);
                result.feather = Feather.init(r.feather);
                const angle = std.math.degreesToRadians(r.angle);
                result.axis = .{ @cos(angle), @sin(angle) };
                if (r.diagonal) {
                    const delta = grid.aspect * @as(Vec, r.radii);
                    result.component.shape.radial.radii = @max(@as(Vec, @splat(1e-6)), @abs(Vec{ @reduce(.Add, delta * result.axis), delta[1] * result.axis[0] - delta[0] * result.axis[1] }));
                    result.component.shape.radial.diagonal = false;
                }
            },
            .group => |parts| {
                const children = try a.alloc(Selection, parts.len);
                for (children, parts, 0..) |*child, part, i| {
                    child.* = try Selection.resolve(grid, part, a, planes);
                    if (i == 0) child.component.combine = .add;
                }
                result.children = children;
            },
        }
        return result;
    }

    fn value(self: *const Selection, pos: Vec, index: usize) f32 {
        switch (self.component.shape) {
            .brush, .subject => return @as(f32, @floatFromInt(self.coverage[index])) * (1.0 / 65535.0),
            .group => {
                var sum: f32 = 0;
                for (self.children) |*child| sum = child.combine(sum, pos, index);
                return sum;
            },
            .linear => {
                const t = unit(1 - @reduce(.Add, (pos - self.origin) * self.axis));
                return t * t * (2 - t * t);
            },
            .radial => |r| {
                const delta = pos - self.origin;
                const local = Vec{ @reduce(.Add, delta * self.axis), delta[1] * self.axis[0] - delta[0] * self.axis[1] };
                return self.feather.at(@sqrt(length2(local / @as(Vec, r.radii))));
            },
        }
    }

    fn combine(self: *const Selection, weight: f32, pos: Vec, index: usize) f32 {
        const v = self.value(pos, index);
        const w = if (self.component.invert) 1 - v else v;
        return switch (self.component.combine) {
            .add => weight + (1 - weight) * w,
            .subtract => weight * (1 - w),
            .intersect => weight * w,
        };
    }
};

pub const Plane = struct {
    grid: Grid,
    selections: []const Selection,
    weights: []u16 = &.{},
    uniform: bool = false,

    fn evaluate(self: *const Plane, i: usize) f32 {
        const pos = self.grid.centre(i);
        var w: f32 = 0;
        for (self.selections) |*s| w = s.combine(w, pos, i);
        return w;
    }

    pub fn at(self: *const Plane, i: usize) f32 {
        if (self.weights.len != 0) return @as(f32, @floatFromInt(self.weights[i])) * (1.0 / 65535.0);
        // A single brush or subject already supplies the weight at each
        // pixel. It needs neither a position nor a pass over the components.
        if (self.selections.len == 1 and self.selections[0].coverage.len != 0) {
            const s = &self.selections[0];
            const w = @as(f32, @floatFromInt(s.coverage[i])) * (1.0 / 65535.0);
            return if (s.component.invert) 1 - w else w;
        }
        return self.evaluate(i);
    }

    pub fn rows(self: *const Plane, first: usize, end: usize) void {
        for (first * self.grid.width..end * self.grid.width) |i| self.weights[i] = @intFromFloat(@round(unit(self.evaluate(i)) * 65535));
    }
};

const cache = @import("develop_cache.zig");
const Allocator = std.mem.Allocator;

pub const Edits = struct {
    exposure: f32 = 0,
    temperature: f32 = 0,
    tint: f32 = 0,
    contrast: f32 = 0,
    whites: f32 = 0,
    blacks: f32 = 0,
    highlights: f32 = 0,
    shadows: f32 = 0,
    hue: f32 = 0,
    saturation: f32 = 0,
    texture: f32 = 0,
    clarity: f32 = 0,
    dehaze: f32 = 0,
    noise: f32 = 0,
    sharpness: f32 = 0,

    pub fn jsonStringify(self: Edits, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (@typeInfo(Edits).@"struct".field_names) |name| {
            const value = @field(self, name);
            if (value != 0) {
                try writer.objectField(name);
                try writer.write(value);
            }
        }
        try writer.endObject();
    }

    // Map local slider units once, before summing layers. Full coverage
    // then uses the unmodified global filter at the equivalent amount.
    pub fn strength(self: Edits, comptime name: []const u8) f32 {
        const value = @field(self, name);
        if (comptime std.mem.eql(u8, name, "sharpness")) return value * 3 / 5;
        if (comptime std.mem.eql(u8, name, "dehaze")) {
            // Positive local Dehaze is stronger on the full-frame sweeps.
            // Taper the extra gain to zero at the global limit.
            if (value > 0) {
                const x = value / 100;
                return value * (1 + (1 - x * x) / 3);
            }
        }
        if (comptime std.mem.eql(u8, name, "clarity")) {
            // Local softening is milder. Positive Clarity starts more
            // strongly, then converges on the global maximum.
            return if (value < 0) value * 0.75 else value * (2 - value / 100);
        }
        return value;
    }

    pub fn validate(self: Edits) !void {
        // Lightroom switches to a blur at the negative end.
        if (self.sharpness < 0) return invalid;
        inline for (@typeInfo(Edits).@"struct".field_names) |name| {
            const value = @field(self, name);
            if (@TypeOf(value) == f32) {
                const limit: f32 = if (comptime std.mem.eql(u8, name, "exposure")) 4 else if (comptime std.mem.eql(u8, name, "hue")) 180 else 100;
                if (!(@abs(value) <= limit)) return invalid;
            }
        }
    }
};

pub const Range = @import("mask_range.zig").Range;

pub const Mask = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    enabled: bool = true,
    invert: bool = false,
    amount: f32 = 100,
    limit: ?Range = null,
    components: []const Component,
    feather: f32 = 0,
    edge: f32 = 0,
    unsupported: ?struct { kind: []const u8, data: []const u8 } = null,
    edits: Edits = .{},

    // A record without limits must still open in the version 1 reader.
    pub fn jsonStringify(self: Mask, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (@typeInfo(Mask).@"struct".field_names) |name| {
            if (!std.mem.eql(u8, name, "limit") or self.limit != null) {
                try writer.objectField(name);
                try writer.write(@field(self, name));
            }
        }
        try writer.endObject();
    }

    pub fn validate(self: Mask) !void {
        if (self.limit) |limit| try limit.validate();
        if (!(self.amount >= 0 and self.amount <= 200) or self.feather != 0 or self.edge != 0) return invalid;
        for (self.components) |part| try part.validate();
        try self.edits.validate();
    }

    pub fn active(self: Mask) bool {
        return self.unsupported == null and self.enabled and self.amount != 0 and self.components.len != 0;
    }
};

pub const Layer = struct {
    mask: *const Mask,
    plane: Plane,
    scale: f32,
    match: []const u8 = &.{},

    fn weight(self: *const Layer, i: usize) f32 {
        return self.scale * self.coverage(i);
    }

    pub fn coverage(self: *const Layer, i: usize) f32 {
        const value = self.plane.at(i);
        const shape = if (self.mask.invert) 1 - value else value;
        return if (self.match.len == 0) shape else shape * (@as(f32, @floatFromInt(self.match[i])) * (1.0 / 255.0));
    }
};

pub const Frame = struct {
    layers: []Layer = &.{},
    width: usize = 0,
    height: usize = 0,

    pub fn has(self: Frame, comptime name: []const u8) bool {
        for (self.layers) |*layer| if (layer.scale != 0 and @field(layer.mask.edits, name) != 0) return true;
        return false;
    }

    pub fn varies(self: Frame, comptime name: []const u8) bool {
        for (self.layers) |*layer| if (layer.scale != 0 and (layer.match.len != 0 or !layer.plane.uniform) and @field(layer.mask.edits, name) != 0) return true;
        return false;
    }

    pub inline fn delta(self: Frame, comptime name: []const u8, i: usize) f32 {
        var result: f32 = 0;
        for (self.layers) |*layer| {
            const change = layer.mask.edits.strength(name);
            if (change != 0 and layer.scale != 0) result += change * layer.weight(i);
        }
        return result;
    }

    pub inline fn amount(self: Frame, comptime name: []const u8, i: usize, global: f32) f32 {
        return clamp(global + self.delta(name, i), -100, 100);
    }

    pub fn exposure(self: Frame, i: usize) f32 {
        return clamp(self.delta("exposure", i), -10, 10);
    }

    // Stops and relative white balance operate in the linear working space.
    // Absolute camera white balance has already run before Develop.
    pub fn gains(self: Frame, pic: *d.Picture, first: usize, end: usize) void {
        const wb = self.has("temperature") or self.has("tint");
        for (pic.rows(first, end), first * pic.width..) |*rgb, i| {
            const ev = if (pic.camera == null) self.exposure(i) else 0;
            if (!wb) {
                @import("rgb_develop.zig").expose(rgb, ev);
                continue;
            }
            // Relative white balance bends each channel between black and
            // white. Preserve signed values and highlight headroom. The two
            // directions of Temp have different slopes on the grey ramp.
            const t = self.amount("temperature", i, 0) / 100;
            const u = self.amount("tint", i, 0) / 100;
            const RGB = @Vector(3, f32);
            const strength: RGB = if (t < 0) .{ 0.93, 0.53, -1.54 } else .{ 1.04, 0.59, -1.72 };
            const roll: RGB = if (t < 0) .{ 0.17, 0.15, 0.25 } else .{ 0.9, 0.5, 0.72 };
            const tint = RGB{ 0.02 - 0.03 * u, -0.368, 0.35 + 0.022 * u };
            const one: RGB = @splat(1);
            const temp = strength * @as(RGB, @splat(t)) / (one + roll * @as(RGB, @splat(@abs(t))));
            const gain = @exp2(temp + tint * @as(RGB, @splat(u)));
            inline for (rgb, 0..) |*value, c| {
                const x = value.*;
                value.* = if (x > 0 and x < 1) x * gain[c] / (1 + x * (gain[c] - 1)) else x;
            }
            if (ev != 0) @import("rgb_develop.zig").expose(rgb, ev);
        }
    }
};

pub const Changes = [std.enums.values(cache.Stage).len]u64;
const Snapshot = @import("edit_snapshot.zig");

fn stages(edits: Edits) Changes {
    var result: Changes = @splat(0);
    if (edits.exposure != 0 or edits.temperature != 0 or edits.tint != 0 or edits.contrast != 0 or edits.whites != 0 or edits.blacks != 0) result[@backingInt(cache.Stage.contrast)] = 1;
    if (edits.highlights != 0 or edits.shadows != 0) result[@backingInt(cache.Stage.highlights)] = 1;
    if (edits.hue != 0) result[@backingInt(cache.Stage.mixer)] = 1;
    if (edits.texture != 0) result[@backingInt(cache.Stage.texture)] = 1;
    if (edits.clarity != 0) result[@backingInt(cache.Stage.clarity)] = 1;
    if (edits.dehaze != 0) result[@backingInt(cache.Stage.dehaze)] = 1;
    if (edits.noise != 0) result[@backingInt(cache.Stage.luminance)] = 1;
    if (edits.sharpness != 0) result[@backingInt(cache.Stage.sharpen)] = 1;
    if (edits.saturation != 0) result[@backingInt(cache.Stage.saturation)] = 1;
    return result;
}

// One owner per source photo and size. Keep parameters separate from
// derived planes so a resize never converts an existing bitmap.
pub const Set = struct {
    masks: []const Mask,
    frame: Frame = .{},
    changes: Changes = @splat(0),
    orientation: u8 = 1,
    locked: bool = false,
    // Only the map belongs to the set. Its planes live through the render.
    brushes: brush.Planes = .empty,
    limits: []const ?*limits.Plane = &.{},
    owned_brushes: std.ArrayList(*brush.Canvas) = .empty,
    snapshot: Snapshot = .{},
    owner: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    storage: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    pub fn match(self: *const Set, index: usize, grid: Grid) !*const limits.Plane {
        if (index >= self.limits.len) return invalid;
        const plane = self.limits[index] orelse return invalid;
        if (plane.width != grid.width or plane.height != grid.height) return invalid;
        return plane;
    }

    pub fn deinit(self: *Set) void {
        for (self.limits) |entry| if (entry) |plane| plane.release();
        for (self.owned_brushes.items) |plane| plane.deinit();
        self.snapshot.deinit();
        self.owner.deinit();
        self.storage.deinit();
    }

    pub fn init(masks: []const Mask) !Set {
        var self = Set{ .masks = masks };
        const id = Snapshot.revision();
        for (masks) |mask| {
            try mask.validate();
            if (mask.active()) {
                for (stages(mask.edits), &self.changes) |active, *key| if (active != 0) {
                    key.* = id;
                };
            }
        }
        return self;
    }

    // The update list is built without opening the original. Matching
    // selections have the same weight at every pixel, even on a lost drive.
    pub fn lowersExposure(self: *const Set) bool {
        for (self.masks) |mask| {
            if (!mask.active() or mask.edits.exposure >= 0) continue;
            var ev: f32 = 0;
            for (self.masks) |other| {
                if (other.active() and other.edits.exposure != 0 and mask.invert == other.invert and
                    sameComponents(mask.components, other.components))
                    ev += other.edits.exposure * (other.amount / 100);
            }
            if (ev < 0) return true;
        }
        return false;
    }

    pub fn markChanged(self: *Set) void {
        const id = Snapshot.revision();
        for (&self.changes) |*key| if (key.* != 0) {
            key.* = id;
        };
    }

    pub fn invalidate(self: *Set) void {
        self.markChanged();
        self.frame = .{};
        _ = self.storage.reset(.retain_capacity);
    }

    pub fn prepare(self: *Set, w: usize, h: usize, previous: ?*const Set) !void {
        if (self.locked) return error.UnknownVersion;
        if (self.frame.width == w and self.frame.height == h) return;
        if (w == 0 or h == 0 or w > std.math.maxInt(u32) or h > std.math.maxInt(u32)) return invalid;
        const area = w * h;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const grid = Grid.init(w, h, self.orientation);
        const layers = try a.alloc(Layer, self.masks.len);
        // Beyond 256 MiB sample further gradients on demand.
        var available: usize = 128 * 1024 * 1024;
        var changed: Changes = @splat(0);
        const retained = try a.alloc(bool, if (previous) |prior| prior.masks.len else 0);
        @memset(retained, false);
        for (self.masks, layers, 0..) |*mask, *layer, index| {
            const old: ?*const Layer = match: {
                const prior = previous orelse break :match null;
                for (prior.frame.layers, 0..) |*candidate, j| {
                    if (if (mask.id.len != 0) std.mem.eql(u8, mask.id, candidate.mask.id) else index == j) {
                        retained[j] = true;
                        break :match candidate;
                    }
                }
                break :match null;
            };
            const same = if (old) |prior| previous.?.orientation == self.orientation and sameComponents(prior.mask.components, mask.components) else false;
            if (previous != null and (!same or old.?.mask.active() != mask.active() or old.?.mask.invert != mask.invert or !std.meta.eql(old.?.mask.limit, mask.limit) or old.?.mask.amount != mask.amount or !std.meta.eql(old.?.mask.edits, mask.edits))) {
                include(&changed, mask.*);
                if (old) |prior| include(&changed, prior.mask.*);
            }
            if (!mask.active()) {
                layer.* = .{ .mask = mask, .scale = 0, .plane = .{ .grid = grid, .selections = &.{} } };
                continue;
            }
            const selections = try a.alloc(Selection, mask.components.len);
            for (mask.components, selections) |part, *s| s.* = try Selection.resolve(grid, part, a, &self.brushes);
            if (selections.len > 0) selections[0].component.combine = .add;
            layer.* = .{ .mask = mask, .scale = mask.amount / 100, .plane = .{ .grid = grid, .selections = selections } };
            if (mask.limit != null) layer.match = (try self.match(index, grid)).pixels;
            if (area <= available and !(selections.len == 1 and selections[0].coverage.len > 0)) {
                layer.plane.weights = try a.alloc(u16, area);
                available -= area;
                if (same and old.?.plane.grid.width == w and old.?.plane.weights.len == area)
                    @memcpy(layer.plane.weights, old.?.plane.weights)
                else
                    d.strips(&layer.plane, h, @min(4, h, 1 + area / 32768), Plane.rows);
                layer.plane.uniform = std.mem.allEqual(u16, layer.plane.weights, layer.plane.weights[0]);
            }
        }
        if (previous) |prior| {
            for (prior.masks, 0..) |mask, i| if (!retained[i]) {
                include(&changed, mask);
            };
            for (&self.changes, prior.changes, changed) |*key, old, diff| if (diff == 0) {
                key.* = old;
            };
        }
        self.storage.deinit();
        self.storage = arena;
        self.frame = .{ .layers = layers, .width = w, .height = h };
    }
};

fn include(dirty: *Changes, mask: Mask) void {
    if (mask.active()) for (stages(mask.edits), dirty) |used, *flag| {
        flag.* |= used;
    };
}

pub fn sameComponents(a: []const Component, b: []const Component) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (left.combine != right.combine or left.invert != right.invert or std.meta.activeTag(left.shape) != std.meta.activeTag(right.shape)) return false;
        switch (left.shape) {
            .brush => |key| if (!std.mem.eql(u8, key, right.shape.brush)) return false,
            .subject => |key| if (!std.mem.eql(u8, key, right.shape.subject)) return false,
            .group => |before| if (!sameComponents(before, right.shape.group)) return false,
            else => if (!std.meta.eql(left.shape, right.shape)) return false,
        }
    }
    return true;
}

pub fn changes(set: ?*Set) Changes {
    return if (set) |s| s.changes else @splat(0);
}

const full = Component{ .shape = .{ .linear = .{ .start = .{ 1, 0 }, .end = .{ 2, 0 } } } };

test "mask coverage follows the source through rotation, straighten, distortion, crop and resize" {
    const w = 128;
    const h = 96;
    const shape = Component{ .shape = .{ .radial = .{ .centre = .{ 0.37, 0.61 }, .radii = .{ 0.17, 0.11 }, .angle = 34, .feather = 0.7 } } };
    var set = try Set.init(&.{.{ .components = &.{shape}, .edits = .{ .exposure = 1 } }});
    defer set.deinit();
    var source: [w * h * 3]f32 = @splat(0.25);
    var actual = source;
    var a = d.Picture{ .pixels = &source, .width = w, .height = h, .full_long_edge = w };
    var b = a;
    b.pixels = &actual;
    try d.apply(&a, .{ .masks = &set }, std.testing.allocator);
    try std.testing.expect(source[3 * (59 * w + 47)] > 0.49 and source[0] == 0.25);
    var settings = d.Settings{ .crop = .{ 0.12, 0.04, 0.89, 0.93 }, .distortion = 45, .turns = 1, .straighten = 4, .edge = 64 };
    try d.apply(&a, settings, std.testing.allocator);
    settings.masks = &set;
    try d.apply(&b, settings, std.testing.allocator);
    try std.testing.expect(a.width < a.height and a.height == 64);
    try std.testing.expectEqualSlices(f32, a.pixels, b.pixels);
    var preview: [w * h * 3 / 4]f32 = @splat(0.25);
    var p = d.Picture{ .pixels = &preview, .width = w / 2, .height = h / 2, .full_long_edge = w };
    try d.apply(&p, .{ .masks = &set }, std.testing.allocator);
    @memset(&source, 0.25);
    a = .{ .pixels = &source, .width = w, .height = h, .full_long_edge = w };
    try d.apply(&a, .{ .masks = &set, .edge = w / 2 }, std.testing.allocator);
    for (a.pixels, p.pixels) |x, y| try std.testing.expectApproxEqAbs(x, y, 0.006);
}

test "mask full strength matches shared tone and colour stages and a restart sees removed edits" {
    const edits = Edits{ .contrast = 45, .whites = -60, .blacks = 12, .highlights = -50, .shadows = 31, .saturation = 40 };
    var set = try Set.init(&.{.{ .components = &.{full}, .edits = edits }});
    defer set.deinit();
    const global = d.Settings{ .contrast = 45, .whites = -60, .blacks = 12, .highlights = -50, .shadows = 31, .saturation = 40 };
    var data: [63 * 23 * 3]f32 = undefined;
    for (&data, 0..) |*v, i| v.* = @as(f32, @floatFromInt((i * 43) % 173)) / 152 - 0.015;
    var other = data;
    var pic = d.Picture{ .pixels = &data, .width = 63, .height = 23, .full_long_edge = 63 };
    try d.apply(&pic, global, std.testing.allocator);
    pic.pixels = &other;
    try d.apply(&pic, .{ .masks = &set }, std.testing.allocator);
    try std.testing.expectEqualSlices(f32, &data, &other);
    var restart = cache.Cache{ .stage = .texture };
    defer restart.deinit();
    try restart.remember(.{ .masks = &set });
    try std.testing.expectEqual(cache.Stage.contrast, restart.changed(.{}));
    try std.testing.expectEqual(cache.Stage.saturation, restart.changed(.{ .masks = &set, .saturation = 3 }));
}

test "mask detail at full coverage preserves the exact global filters and leaves empty areas alone" {
    const w = 143;
    const h = 61;
    var source: [w * h * 3]f32 = undefined;
    for (&source, 0..) |*v, i| v.* = @as(f32, @floatFromInt(15 + ((i / 3) * 37 % 29))) / 100;
    const half = Component{ .shape = .{ .linear = .{ .start = .{ 0.45, 0 }, .end = .{ 0.55, 0 } } } };
    inline for (.{ "texture", "clarity", "clarity", "dehaze", "noise", "sharpness" }, .{ "texture", "clarity", "clarity", "dehaze", "luminance", "sharpen" }, .{ 61, -40, 50, 50, 60, 50 }, .{ 61, -30, 75, 62.5, 60, 30 }) |local, global, value, equivalent| {
        var settings = d.Settings{};
        @field(settings, global) = equivalent;
        var edits = Edits{};
        @field(edits, local) = value;
        var expected = source;
        var pic = d.Picture{ .pixels = &expected, .width = w, .height = h, .full_long_edge = w };
        try d.apply(&pic, settings, std.testing.allocator);
        try std.testing.expect(!std.mem.eql(f32, &source, &expected));
        for ([_]Component{ full, half }, 0..) |component, n| {
            var actual = source;
            var set = try Set.init(&.{.{ .components = &.{component}, .edits = edits }});
            defer set.deinit();
            pic.pixels = &actual;
            try d.apply(&pic, .{ .masks = &set }, std.testing.allocator);
            if (n == 0) try std.testing.expectEqualSlices(f32, &expected, &actual) else {
                for (0..h) |y| {
                    const row = y * w * 3;
                    try std.testing.expectEqualSlices(f32, expected[row..][0..60], actual[row..][0..60]);
                    try std.testing.expectEqualSlices(f32, source[row + 3 * w - 60 ..][0..60], actual[row + 3 * w - 60 ..][0..60]);
                }
            }
        }
    }
}

test "an inverted linear gradient falls off like the one in Lightroom" {
    // Read from Exposure in Lightroom Classic 16.1 on a RAW and a JPEG, by distance from the full end.
    const measured = [_][2]f32{ .{ 0.15, 0.042 }, .{ 0.25, 0.117 }, .{ 0.35, 0.222 }, .{ 0.45, 0.347 }, .{ 0.55, 0.515 }, .{ 0.65, 0.672 }, .{ 0.75, 0.818 }, .{ 0.85, 0.935 } };
    const shape = Component{ .invert = true, .shape = .{ .linear = .{ .start = .{ 0, 0 }, .end = .{ 1, 0 } } } };
    const selection = try Selection.init(Grid.init(100, 100, 1), shape, std.testing.allocator);
    for (measured) |point| try std.testing.expectApproxEqAbs(point[1], selection.combine(0, .{ point[0], 0 }, 0), 0.02);
}

test "mask add, subtract and intersect stay distinct from overlapping exposures and zero edits" {
    const ramp = Component{ .shape = .{ .linear = .{ .start = .{ 0, 0 }, .end = .{ 1, 0 } } } };
    const edits = Edits{ .exposure = -1 };
    const source = [_]f32{ 0.5, 0.5, 0.5 };
    const cases = [_]struct { []const Mask, f32 }{
        .{ &.{}, 0 },
        .{ &.{.{ .components = &.{ramp}, .amount = 0, .edits = edits }}, 0 },
        .{ &.{.{ .components = &.{ramp}, .enabled = false, .edits = edits }}, 0 },
        .{ &.{.{ .components = &.{ ramp, ramp }, .edits = edits }}, 0.68359375 },
        .{ &.{.{ .components = &.{ full, .{ .shape = ramp.shape, .combine = .subtract }, .{ .shape = ramp.shape, .combine = .intersect } }, .edits = edits }}, 0.24609375 },
        .{ &.{ .{ .components = &.{ramp}, .edits = edits }, .{ .components = &.{ramp}, .edits = edits } }, 0.875 },
        .{ &.{ .{ .components = &.{ramp}, .edits = edits }, .{ .components = &.{ramp}, .edits = .{ .exposure = 1 } } }, 0 },
    };
    for (cases) |case| {
        var set = try Set.init(case[0]);
        defer set.deinit();
        var actual = source;
        var pic = d.Picture{ .pixels = &actual, .width = 1, .height = 1, .full_long_edge = 1 };
        try d.apply(&pic, .{ .masks = &set }, std.testing.allocator);
        var expected = source;
        @import("rgb_develop.zig").expose(&expected, -case[1]);
        if (case[1] == 0) try std.testing.expectEqualSlices(f32, &source, &actual) else try std.testing.expectApproxEqAbs(expected[0], actual[0], 0.00001);
    }
}

test "mask white balance keeps a neutral ramp ordered through white and into headroom" {
    const w = 259;
    for ([_]Edits{ .{ .temperature = -100 }, .{ .temperature = 100 }, .{ .tint = -100 }, .{ .tint = 100 } }) |edits| {
        var set = try Set.init(&.{.{ .edits = edits, .components = &.{full} }});
        defer set.deinit();
        var data: [w][3]f32 = undefined;
        for (&data, 0..) |*rgb, i| rgb.* = @splat((@as(f32, @floatFromInt(i)) - 1) / 256);
        var pic = d.Picture{ .width = w, .height = 1, .pixels = @ptrCast(&data), .full_long_edge = w };
        try d.apply(&pic, .{ .masks = &set }, std.testing.allocator);
        for (data[1..], data[0 .. w - 1]) |now, previous| {
            for (now, previous) |a, b| try std.testing.expect(a > b);
        }
        for ([_]usize{ 0, 1, 257, 258 }) |i| for (data[i]) |c| try std.testing.expectEqual((@as(f32, @floatFromInt(i)) - 1) / 256, c);
        const mid = data[129];
        if (edits.temperature != 0) try std.testing.expect((mid[0] - mid[2]) * edits.temperature > 0) else try std.testing.expect((mid[0] - mid[1]) * edits.tint > 0);
    }
}
