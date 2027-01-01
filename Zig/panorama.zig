//! Joins overlapping photos into one wide camera frame. The photos are matched,
//! lit and cut on small pictures. The full-size merge repeats that plan and
//! only ever holds one photo.
const std = @import("std");
const align_ = @import("panorama_align.zig");
const seams = @import("panorama_seams.zig");
const sift = @import("sift.zig");
const perspective = @import("perspective.zig");
const develop = @import("raw_develop.zig");
const sensor = @import("sample.zig");
const headroom = @import("profile_headroom.zig");
const srgb = @import("dcp_map.zig");
const strips = @import("develop.zig").strips;
const file = @import("panorama_file.zig");
const Prepared = develop.Prepared;
const Matrix = perspective.Matrix;
const Vec = align_.Vec;
pub const RGB = @Vector(3, f32);

/// Long edge of the pictures that everything is measured on.
const proof = 768;
/// Places to match in each photo, and in each picture of a sketch. With half as
/// many, a quarter of the loose sets that the originals join had no sketch.
const points = 1400;
const few_points = 1000;
pub const most = 32;
pub const Cancelled = ?*const fn () callconv(.c) bool;

pub const Status = enum(c_int) {
    ok = 0,
    invalid = 1,
    cancelled = 2,
    /// The photos in `apart` show too little of what the others show.
    apart = 3,
    /// The photos go too far around, or up to the zenith.
    round = 4,
    memory = 5,
    /// More light than one file can hold.
    light = 6,
    size = 7,
    /// See errno.
    disk = 8,
    /// The camera has already processed `photo`.
    processed = 9,
};

fn number(n: anytype) f64 {
    return @floatFromInt(n);
}

fn float(n: anytype) f32 {
    return @floatFromInt(n);
}

pub const Source = struct {
    /// The caller's number for this photo.
    index: usize = 0,
    /// A checksum of what it shows.
    content: u64 = 0,
    /// Upright linear camera values. Sensor white is 1.
    small: []RGB = &.{},
    width: usize = 0,
    height: usize = 0,
    full: [2]usize = .{ 0, 0 },
    /// Light the camera let in, from the exposure settings. 0 when unknown.
    exposure: f64 = 0,
    focal: ?f64 = null,
    /// Quarter turns clockwise that the photographer gave it.
    turns: u2 = 0,
    features: sift.Features = .{ .points = &.{}, .descriptors = &.{} },
    uprights: [][2][2]f64 = &.{},
    camera: align_.Camera = .{ .focal = 1 },
    gain: f32 = 1,
    rebuilt: bool = false,

    /// The mosaic already supplied the missing light. Estimating green again
    /// or filling individual channels from a neighbour would change its hue.
    pub fn highlight(self: *const Source, code: RGB, neutral: RGB) struct { value: RGB, cut: RGB } {
        if (self.rebuilt) return .{ .value = code, .cut = @splat(0) };
        return .{ .value = recovered(code, neutral), .cut = seams.cutBy(code) };
    }

    pub fn photo(self: *const Source) align_.Photo {
        return .{ .features = self.features, .width = self.width, .height = self.height, .focal = self.focal };
    }

    pub fn view(self: *const Source, w: usize, h: usize) View {
        const f = self.camera.focal * number(w) / number(self.width);
        const x = (number(w) - 1) / 2;
        const y = (number(h) - 1) / 2;
        return .{
            .matrix = perspective.product(.{ f, 0, 0, 0, f, 0, 0, 0, 1 }, align_.transpose(self.camera.turn)),
            .middle = .{ x, y },
            .corner = 1 / (x * x + y * y),
            .bend = self.camera.bend,
        };
    }
};

/// One photo at a certain size, seen from the panorama.
pub const View = struct {
    matrix: Matrix,
    middle: [2]f64,
    corner: f64,
    bend: f64,

    pub fn contains(self: *const View, ray: Vec) bool {
        const x, const y = self.at(ray) orelse return false;
        return @min(x, y, 2 * self.middle[0] - x, 2 * self.middle[1] - y) >= -0.5;
    }

    /// Where a ray of the panorama meets the photo. Null behind it or far outside,
    /// where a bend would lead back in.
    pub inline fn at(self: *const View, ray: Vec) ?[2]f64 {
        const q = align_.times(self.matrix, ray);
        if (q[2] <= 0) return null;
        const u = q[0] / q[2];
        const v = q[1] / q[2];
        const r = (u * u + v * v) * self.corner;
        if (r > 2) return null;
        const out = 1 + self.bend * r;
        return .{ self.middle[0] + u * out, self.middle[1] + v * out };
    }
};

/// The panorama as a sphere rolled out. One pixel is `1 / scale` radians, twice
/// as much as in a proof.
pub const Canvas = struct {
    scale: f64,
    left: f64,
    top: f64,
    width: usize,
    height: usize,

    pub fn ray(self: Canvas, x: f64, y: f64) Vec {
        const across = (self.left + x) / self.scale;
        const down = (self.top + y) / self.scale;
        return .{ @sin(across) * @cos(down), @sin(down), @cos(across) * @cos(down) };
    }

    /// The part of the canvas that holds this photo: left, top, right, bottom.
    pub fn bounds(self: Canvas, s: *const Source) [4]usize {
        const reach = extent(s).?;
        const corner = @Vector(2, f64){ self.left, self.top };
        const size = @Vector(2, f64){ number(self.width), number(self.height) };
        const by: @Vector(2, f64) = @splat(self.scale);
        const low = std.math.clamp(@floor(reach[0] * by - corner), @as(@Vector(2, f64), @splat(0)), size);
        const high = std.math.clamp(@ceil(reach[1] * by - corner) + @as(@Vector(2, f64), @splat(1)), low, size);
        return .{ @intFromFloat(low[0]), @intFromFloat(low[1]), @intFromFloat(high[0]), @intFromFloat(high[1]) };
    }
};

pub const Panorama = struct {
    arena: std.heap.ArenaAllocator,
    lock: std.atomic.Mutex = .unlocked,
    /// In the caller's order until they are solved.
    sources: []Source,
    /// The first photo as a small frame. Its camera and white balance develop the
    /// result. A sketch has none: its pictures are developed already.
    donor: ?*Prepared = null,
    canvas: Canvas = undefined,
    /// Which photo every canvas pixel comes from.
    owners: []u8 = &.{},
    /// Whole-cell contributors. Check each output pixel on a rim.
    covered: []u32 = &.{},
    /// Additional photos that supply part of a rim cell in the file.
    rim: u32 = 0,
    /// One per photo, for the canvas before it was cropped by `crop`.
    lights: []seams.Light = &.{},
    crop: [2]f64 = .{ 0, 0 },
    shade: f64 = 0,
    /// Stops the values are held down so that the brightest photo keeps its highlights.
    headroom: f64 = 0,
    size: [2]usize = .{ 0, 0 },
    output: ?Output = null,

    fn deinit(self: *Panorama) void {
        if (self.donor) |d| develop.sg_raw_release(d);
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }

    fn add(self: *Panorama, index: usize, frame: *const Prepared, full: [2]usize, exposure: f64, focal35: f64, turns: u2) !void {
        const scale = @min(1, number(proof) / number(@max(frame.width, frame.height)));
        const w: usize = @round(number(frame.width) * scale);
        const h: usize = @round(number(frame.height) * scale);
        var reduced: ?*Prepared = null;
        if (develop.sg_raw_reduce(frame, w, h, &reduced) != 0) return error.OutOfMemory;
        defer if (self.donor != reduced) develop.sg_raw_release(reduced);
        const small = reduced.?;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        const pixels = try temporary.alloc(RGB, w * h);
        for (0..h) |y| for (0..w) |x| {
            const v: RGB = small.colour.averages[small.sensorIndex(x, y)];
            pixels[y * w + x] = @max(v / @as(RGB, @splat(65535)), @as(RGB, @splat(0)));
        };
        try self.measure(temporary, index, .{
            .small = pixels,
            .rebuilt = small.colour.scale.headroom() > 1,
            .width = w,
            .height = h,
            .full = full,
            .exposure = exposure,
            .focal = if (focal35 > 0) focal35 / @sqrt(24.0 * 24 + 36 * 36) * @sqrt(number(w * w + h * h)) else null,
            .turns = turns,
        }, points);
        if (index == 0) self.donor = small;
    }

    fn sketch(self: *Panorama, index: usize, rgba: []const [4]u8, w: usize, h: usize, full: [2]usize, turns: u2) !void {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        var light: [256]f32 = undefined;
        for (&light, 0..) |*v, code| v.* = @floatCast(srgb.decode(number(code) / 255));
        const pixels = try temporary.alloc(RGB, w * h);
        for (pixels, rgba) |*p, code| p.* = .{ light[code[0]], light[code[1]], light[code[2]] };
        try self.measure(temporary, index, .{ .small = pixels, .width = w, .height = h, .full = full, .turns = turns }, few_points);
    }

    // Finds the places to match and keeps `source` with a copy of its pixels.
    fn measure(self: *Panorama, temporary: std.mem.Allocator, index: usize, source: Source, limit: usize) !void {
        const w = source.width;
        const h = source.height;
        const grey = try temporary.alloc(f32, w * h);
        for (grey, source.small) |*g, p| g.* = @reduce(.Add, p) / 3;
        const sorted = try temporary.dupe(f32, grey);
        std.mem.sortUnstable(f32, sorted, {}, std.sort.asc(f32));
        const white = @max(1e-4, sorted[sorted.len * 98 / 100]);
        for (grey) |*g| g.* = @min(255, @round(@sqrt(g.* / white) * 220));
        const found = try sift.detect(temporary, grey, w, h, limit, 0.012);
        // The search only knows edges along the height of the picture.
        const edges = if (source.turns % 2 == 0) try uprights(temporary, grey, w, h) else &.{};
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        const keep = self.arena.allocator();
        var own = source;
        own.index = index;
        own.content = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(grey));
        own.small = try keep.dupe(RGB, source.small);
        own.features = .{ .points = try keep.dupe(sift.Feature, found.points), .descriptors = try keep.dupe(sift.Descriptor, found.descriptors) };
        own.uprights = try keep.dupe([2][2]f64, edges);
        self.sources[index] = own;
    }

    // Upright edges are found at half the size, back in proof pixels.
    fn uprights(allocator: std.mem.Allocator, grey: []const f32, w: usize, h: usize) ![][2][2]f64 {
        const cols = w / 2;
        const lines = h / 2;
        const half = try allocator.alloc(u8, cols * lines);
        for (0..lines) |y| for (0..cols) |x| {
            const k = 2 * y * w + 2 * x;
            half[y * cols + x] = @round((grey[k] + grey[k + 1] + grey[k + w] + grey[k + w + 1]) / 4);
        };
        const found = try @import("auto_perspective.zig").uprights(allocator, half, cols, lines);
        for (found) |*line| for (line) |*point| for (point) |*v| {
            v.* = v.* * 2 + 0.5;
        };
        return found;
    }

    fn solve(self: *Panorama, cancelled: Cancelled, apart: *u32) !Status {
        const keep = self.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        // The same photos in any order take the same steps.
        std.mem.sort(Source, self.sources, {}, struct {
            fn before(_: void, a: Source, b: Source) bool {
                return a.content < b.content;
            }
        }.before);
        const photos = try temporary.alloc(align_.Photo, self.sources.len);
        const known = for (self.sources) |s| {
            if (s.focal == null) break false;
        } else true;
        for (photos, self.sources) |*p, *s| {
            if (s.small.len == 0) return .invalid;
            if (!known) s.focal = null;
            p.* = s.photo();
        }
        const cameras = switch (try align_.solve(temporary, photos, cancelled)) {
            .apart => |set| {
                apart.* = 0;
                for (self.sources, 0..) |s, i| if (set & bit(i) != 0) {
                    apart.* |= bit(s.index);
                };
                return .apart;
            },
            .cameras => |c| c,
        };
        var edges: std.ArrayList(align_.Edge) = .empty;
        for (self.sources, photos, cameras) |s, p, c| for (s.uprights) |line| {
            try edges.append(temporary, .{
                align_.times(c.turn, p.ray(line[0][0], line[0][1], c)),
                align_.times(c.turn, p.ray(line[1][0], line[1][1], c)),
            });
        };
        const turns = try temporary.alloc(u2, cameras.len);
        for (turns, self.sources) |*n, s| n.* = s.turns;
        try align_.level(temporary, cameras, turns, edges.items);
        for (self.sources, cameras) |*s, c| s.camera = c;
        if (cancelled) |f| if (f()) return .cancelled;
        self.canvas = layout(self.sources) orelse return .round;
        // The seams go from left to right.
        std.mem.sort(Source, self.sources, {}, struct {
            fn before(_: void, a: Source, b: Source) bool {
                return ahead(a) < ahead(b);
            }

            fn ahead(s: Source) f64 {
                const way = align_.times(s.camera.turn, .{ 0, 0, 1 });
                return std.math.atan2(way[0], way[2]);
            }
        }.before);
        self.shade = try seams.light(temporary, self.sources);
        for (self.sources) |s| if (!(s.gain > 1.0 / 32.0 and s.gain < 32)) return .light;
        if (cancelled) |f| if (f()) return .cancelled;
        const layers = try seams.roll(temporary, self.sources, self.shade, self.neutral(), self.canvas);
        self.lights = try seams.unchanged(keep, layers);
        // A sketch has to be there at once.
        const owners = if (self.donor == null) try seams.closest(temporary, layers, self.canvas) else cut: {
            try seams.even(temporary, layers, self.lights);
            if (cancelled) |f| if (f()) return .cancelled;
            const found = try seams.owners(temporary, layers, self.canvas, cancelled);
            try seams.meet(temporary, layers, self.lights, found, self.canvas.width);
            break :cut found;
        };
        self.trim(temporary, layers, owners) catch |err| return if (err == error.Empty) .invalid else err;
        // Room for the brightest place. Every channel stays below 15/16 of its
        // white, where Develop starts to take the colour out of highlights.
        var top: f32 = 1;
        for (layers) |layer| {
            for (layer.pixels) |p| top = @max(top, @reduce(.Max, p / self.neutral()));
        }
        self.headroom = @log2(top * 16.0 / 15.0);
        return .ok;
    }

    // A cell on a rim may span two photos. Start with those cells included.
    // Each rejected crop removes at least one cell. Rounding a new crop to
    // output pixels moves their centres, so check the surviving rims again.
    fn trim(self: *Panorama, temporary: std.mem.Allocator, layers: []const seams.Layer, owners: []u8) !void {
        const ratios = try temporary.alloc(f64, self.sources.len);
        for (ratios, self.sources) |*r, s| r.* = 2 * number(s.full[0]) / number(s.width);
        std.mem.sort(f64, ratios, {}, std.sort.asc(f64));
        const factor = ratios[ratios.len / 2];
        const original = self.canvas;
        var rims: std.ArrayList(usize) = .empty;
        for (layers, 0..) |layer, index| for (layer.cover, 0..) |cover, k| {
            if (cover >= 0) continue;
            const at = (layer.top + k / layer.width) * original.width + layer.left + k % layer.width;
            if (owners[at] != seams.nobody) continue;
            owners[at] = @intCast(index);
            try rims.append(temporary, at);
        };
        while (true) {
            const box = try seams.rectangle(temporary, owners, original.width);
            const l, const top, const right, const bottom = box;
            const w = right - l;
            const h = bottom - top;
            self.canvas = .{ .left = original.left + number(l), .top = original.top + number(top), .width = w, .height = h, .scale = original.scale };
            self.size = .{ @round(number(w) * factor), @round(number(h) * factor) };
            const window = self.shown(2400);
            self.rim = 0;
            var valid = true;
            for (rims.items) |at| {
                const x = at % original.width;
                const y = at / original.width;
                if (x < l or y < top or x >= right or y >= bottom) continue;
                const mask = self.cell(x - l, y - top, self.size, false) orelse 0;
                if (mask == 0 or self.cell(x - l, y - top, window, true) == null) {
                    owners[at] = seams.nobody;
                    valid = false;
                } else {
                    owners[at] = @intCast(@ctz(mask));
                    self.rim |= mask & ~bit(owners[at]);
                }
            }
            if (!valid) continue;
            const keep = self.arena.allocator();
            self.covered = try seams.coverage(keep, layers, box);
            self.owners = try keep.alloc(u8, w * h);
            for (0..h) |y| @memcpy(self.owners[y * w ..][0..w], owners[(top + y) * original.width + l ..][0..w]);
            self.crop = .{ number(l), number(top) };
            return;
        }
    }

    // Null if even one output pixel misses all photos.
    fn cell(self: *const Panorama, x: usize, y: usize, size: [2]usize, small: bool) ?u32 {
        const w = self.canvas.width;
        const h = self.canvas.height;
        var mask: u32 = 0;
        for (firstPixel(y, h, size[1])..firstPixel(y + 1, h, size[1])) |row| {
            const v = positionOnCanvas(row, h, size[1]);
            for (firstPixel(x, w, size[0])..firstPixel(x + 1, w, size[0])) |col| {
                const ray = self.canvas.ray(positionOnCanvas(col, w, size[0]), v);
                const held = seams.holding(self.sources, ray, small);
                if (held == 0) return null;
                mask |= held;
            }
        }
        return mask;
    }

    fn position(self: *const Panorama, index: usize) usize {
        return for (self.sources, 0..) |s, i| {
            if (s.index == index) break i;
        } else unreachable;
    }

    fn neutral(self: *const Panorama) RGB {
        return if (self.donor) |d| @floatCast(@as(Vec, d.neutral)) else @splat(1);
    }

    fn composer(self: *const Panorama, comptime Pixel: type, photo: Picture(Pixel), index: usize, size: [2]usize) Compose(Pixel) {
        return .{
            .panorama = self,
            .photo = photo,
            .index = index,
            .view = self.sources[index].view(photo.width, photo.height),
            .gain = self.sources[index].gain,
            .neutral = self.neutral(),
            .held = @exp2(-@as(f32, @floatCast(self.headroom))),
            .scale = if (Pixel == RGB) 1 else 1.0 / 65535.0,
            .size = size,
        };
    }

    /// The proofs have twice the detail of the canvas.
    fn shown(self: *const Panorama, edge: usize) [2]usize {
        const scale = @min(2, number(edge) / number(@max(self.canvas.width, self.canvas.height)));
        return .{ @max(1, @as(usize, @round(number(self.canvas.width) * scale))), @max(1, @as(usize, @round(number(self.canvas.height) * scale))) };
    }

    fn draw(self: *const Panorama, w: usize, h: usize, out: []RGB) void {
        @memset(out, @splat(0));
        const across, const down = file.tiles(.{ w, h });
        for (self.sources, 0..) |s, i| {
            const photo = Picture(RGB){ .pixels = s.small, .width = s.width, .height = s.height, .right = 1, .down = @intCast(s.width) };
            strips(Preview{ .composer = self.composer(RGB, photo, i, .{ w, h }), .out = out }, across * down, across * down, Preview.tiles);
        }
    }

    fn preview(self: *const Panorama, edge: usize) !*Prepared {
        const w, const h = self.shown(edge);
        const out = try std.heap.page_allocator.alloc(RGB, w * h);
        defer std.heap.page_allocator.free(out);
        self.draw(w, h, out);
        const frame = try develop.joined(self.donor.?, w, h, @max(self.size[0], self.size[1]), self.headroom);
        for (frame.colour.averages, out) |*v, p| v.* = capped(p * @as(RGB, @splat(65535)));
        return frame;
    }

    /// Makes room for the file. What it says about the shot starts with the first photo's original.
    fn begin(self: *Panorama, original: []const u8, frame: *const Prepared, fd: c_int, room: usize) !Status {
        if (self.owners.len == 0) return .invalid;
        const first = &self.sources[self.position(0)];
        if (!std.meta.eql(first.full, .{ frame.width, frame.height })) return .invalid;
        if (@max(self.size[0], self.size[1]) > 65535 or self.size[0] * self.size[1] > 320_000_000) return .size;
        const header = try file.Header.init(self.arena.allocator(), original, frame, self.size, self.headroom, first.gain * @exp2(-self.headroom));
        const across, const down = file.tiles(self.size);
        try reserve(fd, header.size + across * down * file.tile_bytes);
        self.output = .{ .fd = fd, .header = header, .room = room };
        return .ok;
    }

    /// Adds one photo at full size to the tiles it reaches. The last one writes the
    /// start of the file.
    fn merge(self: *Panorama, photo_index: usize, original: []const u8, frame: *const Prepared, cancelled: Cancelled) !Status {
        const output = &(self.output orelse return .invalid);
        if (photo_index >= self.sources.len) return .invalid;
        const index = self.position(photo_index);
        if (output.merged & bit(index) != 0 or frame.colour.storage.len < frame.width * frame.height or
            !std.meta.eql(self.sources[index].full, .{ frame.width, frame.height })) return .invalid;
        try output.header.shots.agree(original);
        const origin = frame.sensorIndex(0, 0);
        const photo = Picture(sensor.Camera){
            .codes = frame.colour.scale,
            .pixels = frame.colour.storage[0 .. frame.width * frame.height],
            .width = frame.width,
            .height = frame.height,
            .origin = origin,
            .right = @as(isize, @intCast(frame.sensorIndex(1, 0))) - @as(isize, @intCast(origin)),
            .down = @as(isize, @intCast(frame.sensorIndex(0, 1))) - @as(isize, @intCast(origin)),
        };
        var job = Output.Job{ .output = output, .composer = self.composer(sensor.Camera, photo, index, self.size) };
        const across, const down = file.tiles(self.size);
        // Only this thread knows whether the task was cancelled.
        const batch = 64;
        var first: usize = 0;
        while (first < across * down) : (first += batch) {
            if (cancelled) |f| if (f()) return .cancelled;
            const count = @min(batch, across * down - first);
            job.first = first;
            strips(&job, count, count, Output.Job.tiles);
            if (job.problem.load(.monotonic) != 0) {
                std.c._errno().* = job.problem.load(.monotonic);
                return .disk;
            }
        }
        // Report in selection order, before the solver rearranged the shots.
        if (!job.used.load(.monotonic)) output.left_out |= bit(photo_index);
        output.merged |= bit(index);
        if (@popCount(output.merged) == self.sources.len) try output.put(try output.header.write(), 0);
        return .ok;
    }
};

// fstore_t in sys/fcntl.h
const Space = extern struct {
    const preallocate = 42;
    flags: c_uint = 4, // F_ALLOCATEALL
    mode: c_int = 3, // F_PEOFPOSMODE
    offset: i64 = 0,
    length: i64,
    allocated: i64 = 0,
};

// Asks for the whole space at once. Some drives can't promise it.
fn reserve(fd: c_int, length: usize) !void {
    if (comptime @import("builtin").os.tag.isDarwin()) {
        var space = Space{ .length = @intCast(length) };
        if (std.c.fcntl(fd, Space.preallocate, &space) == -1 and std.c._errno().* == @backingInt(std.c.E.NOSPC)) return error.Disk;
    }
    if (std.c.ftruncate(fd, @intCast(length)) != 0) return error.Disk;
}

const bit = align_.bit;

fn transfer(comptime call: anytype, fd: c_int, bytes: anytype, offset: usize) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = call(fd, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
        if (n < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
        if (n <= 0) return error.Disk;
        done += @intCast(n);
    }
}

const Preview = struct {
    composer: Compose(RGB),
    out: []RGB,

    fn tiles(self: @This(), first: usize, end: usize) void {
        for (first..end) |i| {
            const box = self.composer.tile(i);
            _ = self.composer.add(box, self.out[box.top * self.composer.size[0] + box.left ..], self.composer.size[0]);
        }
    }
};

const Output = struct {
    fd: c_int,
    header: file.Header,
    /// Where a check pretends that the drive is full.
    room: usize,
    /// A bit for every photo in the file so far.
    merged: u32 = 0,
    left_out: u32 = 0,

    fn put(self: *const Output, bytes: []const u8, at: usize) !void {
        if (at + bytes.len > self.room) {
            std.c._errno().* = @backingInt(std.c.E.NOSPC);
            return error.Disk;
        }
        try transfer(std.c.pwrite, self.fd, bytes, at);
    }

    const Job = struct {
        output: *const Output,
        composer: Compose(sensor.Camera),
        first: usize = 0,
        used: std.atomic.Value(bool) = .init(false),
        problem: std.atomic.Value(c_int) = .init(0),

        const Tile = struct {
            light: [file.edge * file.edge]RGB,
            codes: [file.edge * file.edge][3]u16,
        };

        fn tiles(self: *Job, first: usize, end: usize) void {
            for (self.first + first..self.first + end) |i| self.write(i) catch |err| {
                self.problem.store(if (err == error.OutOfMemory) @backingInt(std.c.E.NOMEM) else std.c._errno().*, .monotonic);
            };
        }

        fn write(self: *Job, i: usize) !void {
            const box = self.composer.tile(i);
            const photos = self.composer.reached(box);
            if (photos & bit(self.composer.index) == 0) return;
            const tile = try std.heap.c_allocator.create(Tile);
            defer std.heap.c_allocator.destroy(tile);
            const at = self.output.header.size + i * file.tile_bytes;
            const bytes = std.mem.sliceAsBytes(&tile.codes);
            if (photos & self.output.merged != 0) try transfer(std.c.pread, self.output.fd, bytes, at) else @memset(bytes, 0);
            @memset(&tile.light, @splat(0));
            if (self.composer.add(box, &tile.light, file.edge)) self.used.store(true, .monotonic);
            for (&tile.codes, &tile.light) |*code, light| {
                const sum = @as(RGB, @floatFromInt(@as(@Vector(3, u16), code.*))) + light * @as(RGB, @splat(65535));
                code.* = @as(@Vector(3, u16), @round(capped(sum)));
            }
            try self.output.put(bytes, at);
        }
    };
};

// A small bright point may exceed the headroom measured on the proof.
// Keep the channel ratios in both the preview and the file.
fn capped(value: RGB) RGB {
    const peak = @reduce(.Max, value);
    return if (peak > 65535) value * @as(RGB, @splat(65535 / peak)) else value;
}

/// Develop estimates green that is cut off near sensor white, and calls a place
/// white where every channel is. Values that a panorama holds down never get
/// there, so the same happens here, on what the photo itself says.
pub fn recovered(code: RGB, neutral: RGB) RGB {
    if (code[1] <= 0.5) return code;
    const value: RGB = @floatCast(@as(Vec, headroom.recoverGreen(@as(Vec, code), @as(Vec, neutral))));
    const cut = @reduce(.Min, seams.cutBy(code));
    if (cut == 0) return value;
    const white = neutral * @as(RGB, @splat(@reduce(.Max, value / neutral)));
    return value + (white - value) * @as(RGB, @splat(cut));
}

// A photo in the order its sensor wrote it. `right` and `down` step to the next
// upright pixel.
pub fn Picture(comptime Pixel: type) type {
    return struct {
        pixels: []const Pixel,
        codes: sensor.Scale = .{},
        width: usize,
        height: usize,
        origin: usize = 0,
        right: isize,
        down: isize,

        inline fn at(self: @This(), x: isize, y: isize) RGB {
            const v = self.pixels[@intCast(@as(isize, @intCast(self.origin)) + x * self.right + y * self.down)];
            if (Pixel == RGB) return v;
            return @floatFromInt(self.codes.openRgb(v));
        }

        // Catmull-Rom. The outermost pixels repeat.
        inline fn sample(self: @This(), x: f32, y: f32) RGB {
            const fx = @floor(x);
            const fy = @floor(y);
            const wx = cubic(x - fx);
            const wy = cubic(y - fy);
            const cx: isize = @intFromFloat(fx);
            const cy: isize = @intFromFloat(fy);
            const right: isize = @intCast(self.width - 1);
            const bottom: isize = @intCast(self.height - 1);
            var sum: RGB = @splat(0);
            inline for (0..4) |j| {
                const v = std.math.clamp(cy + @as(isize, j) - 1, 0, bottom);
                var row: RGB = @splat(0);
                inline for (0..4) |i| {
                    row += self.at(std.math.clamp(cx + @as(isize, i) - 1, 0, right), v) * @as(RGB, @splat(wx[i]));
                }
                sum += row * @as(RGB, @splat(wy[j]));
            }
            return @max(sum, @as(RGB, @splat(0)));
        }
    };
}

fn cubic(t: f32) [4]f32 {
    return .{
        ((2 - t) * t - 1) * t / 2,
        ((3 * t - 5) * t * t + 2) / 2,
        ((4 - 3 * t) * t + 1) * t / 2,
        (t - 1) * t * t / 2,
    };
}

// A cell contains the output centres in [cell - 0.5, cell + 0.5).
fn firstPixel(cell: usize, count: usize, pixels: usize) usize {
    return (2 * cell * pixels + count - 1) / (2 * count);
}

fn positionOnCanvas(pixel: usize, count: usize, pixels: usize) f64 {
    return (number(pixel) + 0.5) * number(count) / number(pixels) - 0.5;
}

const Box = struct { left: usize, top: usize, width: usize, height: usize };

// One photo's share of the panorama at a certain size.
fn Compose(comptime Pixel: type) type {
    return struct {
        panorama: *const Panorama,
        photo: Picture(Pixel),
        index: usize,
        view: View,
        gain: f32,
        scale: f32,
        neutral: RGB,
        /// Makes room for highlights.
        held: f32,
        size: [2]usize,

        fn tile(self: *const @This(), i: usize) Box {
            const across = file.tiles(self.size)[0];
            const left = i % across * file.edge;
            const top = i / across * file.edge;
            return .{ .left = left, .top = top, .width = @min(file.edge, self.size[0] - left), .height = @min(file.edge, self.size[1] - top) };
        }

        fn place(self: *const @This(), axis: u1, v: usize) f64 {
            const canvas = self.panorama.canvas;
            return positionOnCanvas(v, if (axis == 0) canvas.width else canvas.height, self.size[axis]);
        }

        /// A bit for every photo that may show in this box.
        fn reached(self: *const @This(), box: Box) u32 {
            const canvas = self.panorama.canvas;
            const left: usize = @intFromFloat(@max(0, @floor(self.place(0, box.left)) - 1));
            const top: usize = @intFromFloat(@max(0, @floor(self.place(1, box.top)) - 1));
            const right = @min(canvas.width, @as(usize, @intFromFloat(@max(0, self.place(0, box.left + box.width - 1)))) + 3);
            const bottom = @min(canvas.height, @as(usize, @intFromFloat(@max(0, self.place(1, box.top + box.height - 1)))) + 3);
            var photos: u32 = 0;
            for (top..bottom) |y| {
                for (y * canvas.width + left..y * canvas.width + right) |k| {
                    // A rim pixel can come from a photo with no cell of its own.
                    if (self.panorama.covered[k] == seams.rim) photos |= self.panorama.rim;
                    photos |= bit(self.panorama.owners[k]);
                }
            }
            return photos;
        }

        fn add(self: *const @This(), box: Box, out: []RGB, stride: usize) bool {
            var used = false;
            const canvas = self.panorama.canvas;
            const cx = float(self.photo.width - 1) / 2;
            const cy = float(self.photo.height - 1) / 2;
            const corner = 1 / (cx * cx + cy * cy);
            const lights = &self.panorama.lights[self.index];
            var places: [file.edge]f64 = undefined;
            var turns: [file.edge][2]f64 = undefined;
            for (places[0..box.width], turns[0..box.width], box.left..) |*x, *turn, column| {
                x.* = self.place(0, column);
                const across = (canvas.left + x.*) / canvas.scale;
                turn.* = .{ @sin(across), @cos(across) };
            }
            for (0..box.height) |row| {
                const y = self.place(1, box.top + row);
                const down = (canvas.top + y) / canvas.scale;
                const up = [2]f64{ @sin(down), @cos(down) };
                for (out[row * stride ..][0..box.width], places[0..box.width], turns[0..box.width]) |*o, x, turn| {
                    const ray = Vec{ turn[0] * up[1], up[0], turn[1] * up[1] };
                    const column: usize = @intFromFloat(x + 0.5);
                    const line: usize = @intFromFloat(y + 0.5);
                    const mask = self.panorama.covered[line * canvas.width + column];
                    const held = if (mask == seams.rim) seams.holding(self.panorama.sources, ray, Pixel == RGB) else mask;
                    const share = seams.share(self.panorama.owners, held, canvas.width, canvas.height, x, y, @intCast(self.index));
                    if (share == 0) continue;
                    const at = self.view.at(ray) orelse continue;
                    const u: f32 = @floatCast(at[0]);
                    const v: f32 = @floatCast(at[1]);
                    const r = ((u - cx) * (u - cx) + (v - cy) * (v - cy)) * corner;
                    const code = self.photo.sample(u, v) * @as(RGB, @splat(self.scale));
                    const px = x + self.panorama.crop[0];
                    const py = y + self.panorama.crop[1];
                    const light = @as(RGB, @splat(self.gain * @exp(@as(f32, @floatCast(self.panorama.shade)) * r))) * @exp(lights.gain.at(px, py));
                    const sample = self.panorama.sources[self.index].highlight(code, self.neutral);
                    var value = sample.value * light;
                    const cut = sample.cut;
                    if (@reduce(.Or, cut > @as(RGB, @splat(0)))) value = @max(code * light, value * @exp(lights.fill.at(px, py) * cut));
                    o.* += value * @as(RGB, @splat(share * self.held));
                    used = true;
                }
            }
            return used;
        }
    };
}

// Where a photo lies on the sphere, in radians. Null with the zenith or nadir
// inside, which spreads it over every direction, or across the back.
fn extent(s: *const Source) ?[2]@Vector(2, f64) {
    var low = @Vector(2, f64){ std.math.inf(f64), std.math.inf(f64) };
    var high = -low;
    const p = s.photo();
    for ([_]f64{ -1, 1 }) |pole| {
        const at = s.view(s.width, s.height).at(.{ 0, pole, 0 }) orelse continue;
        if (@abs(at[0] - number(s.width) / 2) < number(s.width) / 2 and @abs(at[1] - number(s.height) / 2) < number(s.height) / 2) return null;
    }
    const around = 2 * (s.width + s.height);
    for (0..around) |i| {
        const x = if (i < s.width) i else if (i < s.width + s.height) s.width - 1 else if (i < 2 * s.width + s.height) i - s.width - s.height else 0;
        const y = if (i < s.width) 0 else if (i < s.width + s.height) i - s.width else if (i < 2 * s.width + s.height) s.height - 1 else i - 2 * s.width - s.height;
        const ray = align_.times(s.camera.turn, p.ray(number(x), number(y), s.camera));
        const at = @Vector(2, f64){ std.math.atan2(ray[0], ray[2]), std.math.atan2(ray[1], @sqrt(ray[0] * ray[0] + ray[2] * ray[2])) };
        low = @min(low, at);
        high = @max(high, at);
    }
    return if (high[0] - low[0] > std.math.pi * 1.9) null else .{ low, high };
}

// The smallest canvas that holds every photo.
fn layout(sources: []const Source) ?Canvas {
    var focals: [most]f64 = undefined;
    for (sources, focals[0..sources.len]) |s, *f| f.* = s.camera.focal;
    std.mem.sort(f64, focals[0..sources.len], {}, std.sort.asc(f64));
    const scale = focals[sources.len / 2] / 2;
    var low = @Vector(2, f64){ std.math.inf(f64), std.math.inf(f64) };
    var high = -low;
    for (sources) |*s| {
        const reach = extent(s) orelse return null;
        low = @min(low, reach[0]);
        high = @max(high, reach[1]);
    }
    if (high[0] - low[0] > std.math.pi * 1.9) return null;
    const first = @floor(low * @as(@Vector(2, f64), @splat(scale)));
    const last = @ceil(high * @as(@Vector(2, f64), @splat(scale)));
    return .{ .scale = scale, .left = first[0], .top = first[1], .width = @intFromFloat(last[0] - first[0] + 1), .height = @intFromFloat(last[1] - first[1] + 1) };
}

pub export fn sg_panorama_made(start: [*]const u8, len: usize) bool {
    return file.record(start[0..len]) != null;
}

pub export fn sg_panorama_create(count: usize) ?*Panorama {
    if (count < 2 or count > most) return null;
    const self = std.heap.c_allocator.create(Panorama) catch return null;
    self.* = .{ .arena = .init(std.heap.page_allocator), .sources = undefined };
    self.sources = self.arena.allocator().alloc(Source, count) catch {
        std.heap.c_allocator.destroy(self);
        return null;
    };
    @memset(self.sources, .{});
    return self;
}

pub export fn sg_panorama_release(self: ?*Panorama) void {
    if (self) |p| p.deinit();
}

pub export fn sg_panorama_add(self: *Panorama, index: usize, frame: *const Prepared, width: usize, height: usize, exposure: f64, focal: f64, turns: c_int) c_int {
    if (index >= self.sources.len or @min(frame.width, frame.height) < 64) return @backingInt(Status.invalid);
    if (frame.model == .iphone and !frame.model.iphone.bayer) return @backingInt(Status.processed);
    self.add(index, frame, .{ width, height }, exposure, focal, @intCast(@mod(turns, 4))) catch return @backingInt(Status.memory);
    return 0;
}

pub export fn sg_panorama_sketch(self: *Panorama, index: usize, rgba: [*]const [4]u8, w: usize, h: usize, width: usize, height: usize, turns: c_int) c_int {
    if (index >= self.sources.len or @min(w, h) < 64) return @backingInt(Status.invalid);
    self.sketch(index, rgba[0 .. w * h], w, h, .{ width, height }, @intCast(@mod(turns, 4))) catch return @backingInt(Status.memory);
    return 0;
}

pub export fn sg_panorama_solve(self: *Panorama, cancelled: Cancelled, apart: *u32) c_int {
    const status = self.solve(cancelled, apart) catch |err| return @backingInt(if (err == error.Cancelled) Status.cancelled else Status.memory);
    return @backingInt(status);
}

pub export fn sg_panorama_size(self: *const Panorama, size: *[2]usize) void {
    size.* = self.size;
}

pub export fn sg_panorama_preview(self: *const Panorama, edge: usize, size: *[2]usize) ?*Prepared {
    if (self.owners.len == 0) return null;
    const frame = self.preview(edge) catch return null;
    size.* = .{ frame.width, frame.height };
    return frame;
}

pub export fn sg_panorama_sketched(self: *const Panorama, edge: usize, size: *[2]usize, rgba: ?[*][4]u8) bool {
    if (self.owners.len == 0 or self.donor != null) return false;
    size.* = self.shown(edge);
    const picture = rgba orelse return true;
    const out = std.heap.page_allocator.alloc(RGB, size[0] * size[1]) catch return false;
    defer std.heap.page_allocator.free(out);
    self.draw(size[0], size[1], out);
    const held: RGB = @splat(@exp2(@as(f32, @floatCast(self.headroom))));
    for (picture, out) |*code, p| {
        for (code[0..3], @as([3]f32, @min(p * held, @as(RGB, @splat(1))))) |*c, v| c.* = @round(255 * srgb.encode(v));
        code[3] = 255;
    }
    return true;
}

/// `fd` is empty and open for reading and writing. The first photo's original supplies the shot data.
pub export fn sg_panorama_begin(self: *Panorama, original: [*]const u8, len: usize, frame: *const Prepared, fd: c_int, room: usize) c_int {
    return @backingInt(self.begin(original[0..len], frame, fd, room) catch |err| if (err == error.Disk) Status.disk else if (err == error.OutOfMemory) Status.memory else Status.invalid);
}

pub export fn sg_panorama_left_out(self: *const Panorama) u32 {
    return if (self.output) |*output| output.left_out else 0;
}

pub export fn sg_panorama_merge(self: *Panorama, index: usize, original: [*]const u8, len: usize, frame: *const Prepared, cancelled: Cancelled) c_int {
    return @backingInt(self.merge(index, original[0..len], frame, cancelled) catch |err| if (err == error.Disk) Status.disk else Status.memory);
}

test "photos of different light join without a step, a blown out one included" {
    const t = std.testing;
    const w = 480;
    const h = 320;
    const focal = 460.0;
    const Scene = struct {
        fn corner(x: i32, y: i32) f64 {
            var random = std.Random.DefaultPrng.init(@as(u64, @bitCast([2]i32{ x, y })));
            return random.random().float(f64);
        }
        fn noise(x: f64, y: f64) f64 {
            const u = @floor(x);
            const v = @floor(y);
            const i: i32 = @intFromFloat(u);
            const j: i32 = @intFromFloat(v);
            const a = corner(i, j) * (u + 1 - x) + corner(i + 1, j) * (x - u);
            const b = corner(i, j + 1) * (u + 1 - x) + corner(i + 1, j + 1) * (x - u);
            return a * (v + 1 - y) + b * (y - v);
        }
        // Brighter towards the right.
        fn light(across: f64, down: f64) f64 {
            const detail = noise(across * 30 + 90, down * 30 + 90) * 0.5 + noise(across * 80 + 200, down * 80 + 200) * 0.5;
            return 0.11 * (0.6 + 0.8 * detail) * @exp(0.9 * across);
        }
    };
    const self = sg_panorama_create(3).?;
    defer sg_panorama_release(self);
    // The middle one is a stop brighter and gets stray light from one side.
    for ([_]f64{ 1, 8, 1 }, 0..) |exposure, i| {
        const yaw = (number(i) - 1) * 0.5;
        const pixels = try t.allocator.alloc([3]f32, w * h);
        defer t.allocator.free(pixels);
        const frame = Prepared{ .model = .{ .dng = .linear }, .width = w, .height = h, .neutral = .{ 0.5, 1, 0.65 }, .baseline = 0, .colour = .{ .averages = pixels }, .reduced = true };
        for (0..h) |y| for (0..w) |x| {
            const across = std.math.atan2(number(x) - 239.5, focal) + yaw;
            const down = std.math.atan2(number(y) - 159.5, std.math.hypot(number(x) - 239.5, focal));
            const veil = if (i == 1) 0.04 * (1 - number(x) / w) else 0;
            const v = (Scene.light(across, down) + veil) * exposure;
            for (&pixels[y * w + x], frame.neutral) |*o, n| o.* = @floatCast(@min(1, v * n) * 65535);
        };
        try t.expectEqual(0, sg_panorama_add(self, i, &frame, w * 4, h * 4, exposure, 0, 0));
    }
    var apart: u32 = undefined;
    try t.expectEqual(0, sg_panorama_solve(self, null, &apart));
    var size: [2]usize = undefined;
    // Around the cuts both photos say the same, and white keeps its colour.
    const owners = try t.allocator.dupe(u8, self.owners);
    defer t.allocator.free(owners);
    for (owners) |*o| o.* = @intCast(self.sources[o.*].index);
    var alone: [3]*Prepared = undefined;
    for (&alone, 0..) |*f, i| {
        @memset(self.owners, @intCast(self.position(i)));
        @memset(self.covered, bit(self.position(i)));
        f.* = sg_panorama_preview(self, 4096, &size).?;
    }
    defer for (alone) |f| develop.sg_raw_release(f);
    var sums: [2]f64 = @splat(0);
    var counts: [2]f64 = @splat(0);
    var cast: f64 = 0;
    for (0..self.canvas.height) |row| for (1..self.canvas.width) |column| {
        const i = owners[row * self.canvas.width + column - 1];
        const j = owners[row * self.canvas.width + column];
        if (i == j) continue;
        const k = 2 * row * size[0] + 2 * column;
        const a = alone[i].colour.averages[k];
        const b = alone[j].colour.averages[k];
        sums[@min(i, j)] += @log(@as(f64, a[1]) / b[1]);
        counts[@min(i, j)] += 1;
        cast += @abs(@log(b[0] / 0.5 / b[1]));
    };
    const steps = [2]f64{ sums[0] / counts[0], sums[1] / counts[1] };
    cast /= counts[0] + counts[1];
    try t.expect(@max(@abs(steps[0]), @abs(steps[1])) < 0.025);
    try t.expect(cast < 0.02);
}

test "the same photos in any order make the same panorama" {
    const t = std.testing;
    const w = 384;
    const h = 256;
    const pixels = try t.allocator.alloc([3]f32, w * h);
    defer t.allocator.free(pixels);
    const frame = Prepared{ .model = .{ .dng = .linear }, .width = w, .height = h, .neutral = .{ 0.5, 1, 0.65 }, .baseline = 0, .colour = .{ .averages = pixels }, .reduced = true };
    // A row, a loose grid, and a row with little to match in its last photo: turn, tilt and how much of it shows blocks.
    const sets = [_][]const [3]f64{
        &.{ .{ 0, 0, 1 }, .{ 0.45, 0.03, 1 }, .{ 0.9, -0.02, 1 }, .{ 1.33, 0.02, 1 } },
        &.{ .{ 0, 0, 1 }, .{ 0.47, 0.05, 1 }, .{ 0.88, -0.04, 1 }, .{ 0.04, 0.33, 1 }, .{ 0.43, 0.29, 1 }, .{ 0.93, 0.36, 1 } },
        &.{ .{ 0, 0, 1 }, .{ 0.4, 0.02, 1 }, .{ 0.86, 0, 0.2 } },
    };
    var random = std.Random.DefaultPrng.init(24);
    for (sets) |set| {
        const self = sg_panorama_create(set.len).?;
        defer sg_panorama_release(self);
        for (set, 0..) |photo, i| {
            for (0..h) |y| for (0..w) |x| {
                // Blocks of any brightness, seen from a turning camera.
                const u = number(x) - number(w - 1) / 2.0;
                const v = number(y) - number(h - 1) / 2.0;
                const down = v * @cos(photo[1]) - 370 * @sin(photo[1]);
                const front = 370 * @cos(photo[1]) + v * @sin(photo[1]);
                const across = std.math.atan2(u, front) + photo[0];
                var block = std.Random.DefaultPrng.init(@bitCast([2]i32{ @floor(across * 24), @floor(std.math.atan2(down, std.math.hypot(u, front)) * 24) }));
                const light = if (number(x) < w * photo[2]) block.random().float(f64) else 0.5;
                for (&pixels[y * w + x], frame.neutral) |*c, n| c.* = @floatCast((0.05 + 0.6 * light) * n * 65535);
            };
            try t.expectEqual(0, sg_panorama_add(self, i, &frame, w, h, 1, 0, 0));
        }
        var first: ?*Prepared = null;
        defer develop.sg_raw_release(first);
        for (0..24) |_| {
            random.random().shuffle(Source, self.sources);
            for (self.sources, 0..) |*s, i| s.index = i;
            var apart: u32 = undefined;
            try t.expectEqual(0, sg_panorama_solve(self, null, &apart));
            var size: [2]usize = undefined;
            const next = sg_panorama_preview(self, 4096, &size).?;
            if (first) |before| {
                defer develop.sg_raw_release(next);
                try t.expectEqual([2]usize{ before.width, before.height }, size);
                try t.expectEqualSlices([3]f32, before.colour.averages, next.colour.averages);
            } else first = next;
        }
    }
}

test "rebuilt channels need no further recovery or fill at sensor white" {
    const t = std.testing;
    const neutral: RGB = .{ 0.5, 1, 0.5 };
    const rebuilt = Source{ .rebuilt = true };
    for (1..8) |mask| {
        var code: RGB = .{ 0.65, 0.8, 0.55 };
        inline for (0..3) |c| if (mask & (1 << c) != 0) {
            code[c] = 1;
        };
        const sample = rebuilt.highlight(code, neutral);
        try t.expectEqual(code, sample.value);
        try t.expectEqual(@as(RGB, @splat(0)), sample.cut);
    }
    // A linear file has no mosaic to rebuild.
    const plain = (Source{}).highlight(.{ 0.625, 1, 0.625 }, neutral);
    try t.expectEqual(RGB{ 0.625, 1.25, 0.625 }, plain.value);
    try t.expectEqual(RGB{ 0, 1, 0 }, plain.cut);
}

test "a point brighter than the proof keeps its colour at the file limit" {
    try std.testing.expectEqual(RGB{ 32767.5, 65535, 16383.75 }, capped(.{ 65535, 131070, 32767.5 }));
}

test "the merged file shows what the preview showed, with a turned photo in it" {
    try mergedFile(.plain);
}

test "a neutral lamp stays neutral beside a shorter exposure in the preview and the DNG" {
    try mergedFile(.equal);
    try mergedFile(.bracket);
}

fn mergedFile(scene: enum { plain, equal, bracket }) !void {
    const rebuilt = scene != .plain;
    const t = std.testing;
    const w = 900;
    const h = 600;
    const focal = 860.0;
    const Scene = struct {
        // Smooth enough to look the same in the preview, with corners to match.
        fn light(across: f64, down: f64) f64 {
            var sum: f64 = 0;
            for (0..90) |i| {
                var random = std.Random.DefaultPrng.init(i);
                const r = random.random();
                const x = r.float(f64) * 2 - 0.75;
                const y = r.float(f64) * 0.9 - 0.45;
                const size = 0.012 + 0.03 * r.float(f64);
                const d = ((across - x) * (across - x) + (down - y) * (down - y)) / (size * size);
                sum += (0.3 + r.float(f64)) * @exp(-d);
            }
            return 0.08 + 0.25 * sum / (1 + sum);
        }
    };
    const self = sg_panorama_create(2).?;
    defer sg_panorama_release(self);
    var frames: [2]Prepared = undefined;
    var made: usize = 0;
    defer for (frames[0..made]) |f| t.allocator.free(f.colour.storage);
    for (&frames, 0..) |*frame, i| {
        const exposure: f64 = if (scene == .bracket and i == 1) 0.5 else 1;
        const clipped = rebuilt and exposure == 1;
        const pixels = try t.allocator.alloc(sensor.Camera, w * h);
        frame.* = .{
            .model = .{ .dng = .linear },
            .camera_profile = @import("camera_profiles.zig").all_sensors,
            .width = w,
            .height = h,
            .rotation = if (i == 1) .right else .none,
            .neutral = .{ 0.5, 1, 0.65 },
            .baseline = 0,
            .colour = .{ .storage = pixels, .scale = if (clipped) .rebuilt else .{} },
        };
        made += 1;
        for (0..h) |y| for (0..w) |x| {
            const dx = number(x) - number(w - 1) / 2.0;
            const dy = number(y) - number(h - 1) / 2.0;
            const across = std.math.atan2(dx, focal) + 0.45 * number(i);
            const down = std.math.atan2(dy, std.math.hypot(dx, focal));
            const v = Scene.light(across, down);
            // Both photos see the same lamp halfway between their centres.
            const offset = across - 0.225;
            const lamp = if (rebuilt) @exp(-(offset * offset + (down - 0.19) * (down - 0.19)) / 0.0011) else 0;
            const k = frame.sensorIndex(x, y);
            for (&pixels[k], frame.neutral) |*code, n|
                code.* = frame.colour.scale.round((v + 1.4 * lamp) * n * exposure * 65535);
        };
        if (clipped) frame.colour.area = &.{ .cells = @splat(255) };
        try t.expectEqual(0, sg_panorama_add(self, i, frame, w, h, exposure, 0, 0));
    }
    var apart: u32 = undefined;
    try t.expectEqual(0, sg_panorama_solve(self, null, &apart));
    const stdio = struct {
        extern fn tmpfile() ?*std.c.FILE;
        extern fn fileno(file: *std.c.FILE) c_int;
    };
    const out = stdio.tmpfile() orelse return error.Disk;
    defer _ = std.c.fclose(out);
    const fd = stdio.fileno(out);
    // No drive holds this much.
    if (comptime @import("builtin").os.tag.isDarwin()) {
        try t.expectError(error.Disk, reserve(fd, 1 << 45));
        try t.expectEqual(@backingInt(std.c.E.NOSPC), std.c._errno().*);
    }
    try t.expectEqual(0, sg_panorama_begin(self, "", 0, &frames[0], fd, std.math.maxInt(usize)));
    for ([_]usize{ 1, 0 }) |i| try t.expectEqual(0, sg_panorama_merge(self, i, "", 0, &frames[i], null));
    try t.expectEqual(1, sg_panorama_merge(self, 0, "", 0, &frames[0], null));
    const across, const down = file.tiles(self.size);
    const data = try t.allocator.alloc(u8, self.output.?.header.size + across * down * file.tile_bytes);
    defer t.allocator.free(data);
    try transfer(std.c.pread, fd, data, 0);
    var joined: ?*Prepared = null;
    var size: [2]usize = undefined;
    try t.expectEqual(0, develop.sg_raw_prepare(data.ptr, data.len, &.{ .built_in = true }, &joined, &size[0], &size[1]));
    defer develop.sg_raw_release(joined);
    try t.expectEqual(self.size, size);
    var shown: [2]usize = undefined;
    const preview = sg_panorama_preview(self, @max(size[0], size[1]) / 2, &shown).?;
    defer develop.sg_raw_release(preview);
    var proof_dng: ?*Prepared = null;
    if (rebuilt) try t.expectEqual(0, develop.sg_raw_reduce(joined.?, shown[0], shown[1], &proof_dng));
    defer develop.sg_raw_release(proof_dng);
    var peak: f32 = 0;
    var worst: f32 = 0;
    for (8..shown[1] - 8) |y| for (8..shown[0] - 8) |x| {
        const want = preview.colour.averages[y * shown[0] + x];
        const got = if (proof_dng) |small| small.colour.averages[y * shown[0] + x] else blk: {
            const codes = sensor.bare(joined.?.colour.storage)[(y * size[1] / shown[1]) * size[0] + x * size[0] / shown[0]];
            break :blk [3]f32{ float(codes[0]), float(codes[1]), float(codes[2]) };
        };
        if (rebuilt) for (want, got, frames[0].neutral) |a, b, n| {
            try t.expectApproxEqAbs(want[1] * n, a, 32);
            try t.expectApproxEqAbs(got[1] * n, b, 32);
        };
        peak = @max(peak, got[1]);
        for (want, got, frames[0].neutral) |a, b, n| worst = @max(worst, @abs(a - b) / 65535 / @as(f32, @floatCast(n)));
    };
    if (rebuilt) try t.expect(@as(f64, peak) * @exp2(self.headroom) > 1.4 * 65535 * @exp2(if (scene == .bracket) @as(f64, -0.5) else 0));
    try t.expect(worst < 0.01);
    try t.expectEqual(0, sg_panorama_left_out(self));
    if (scene == .plain) {
        // The crop keeps only the first photo, even where both overlap.
        @memset(self.owners, @intCast(self.position(0)));
        @memset(self.covered, bit(0) | bit(1));
        try t.expectEqual(0, sg_panorama_begin(self, "", 0, &frames[0], fd, std.math.maxInt(usize)));
        for (0..2) |i| try t.expectEqual(0, sg_panorama_merge(self, i, "", 0, &frames[i], null));
        try t.expectEqual(bit(1), sg_panorama_left_out(self));
    }
}

test "panorama keeps both sides of a narrow overlap that leans across one cell" {
    const t = std.testing;
    var sources: [3]Source = undefined;
    var p = Panorama{ .arena = .init(t.allocator), .sources = &sources };
    defer p.arena.deinit();
    const a = p.arena.allocator();
    const yaw = (std.math.atan(@as(f64, 0.5)) + std.math.atan(@as(f64, 0.479))) / 2;
    const roll = std.math.degreesToRadians(@as(f64, 1.8));
    for (&sources, [_]f64{ -1, 0, 1 }, 0..) |*s, side, i| {
        const h: usize = if (i == 1) 64 else 128;
        const pixels = try a.alloc(RGB, 192 * h);
        @memset(pixels, @splat(0.1 * float(i + 1)));
        s.* = .{
            .small = pixels,
            .width = 192,
            .height = h,
            .full = .{ 192, h },
            .camera = .{ .focal = 192, .turn = perspective.product(align_.rotation(.{ 0, side * yaw, 0 }), align_.rotation(.{ 0, 0, -side * roll })) },
        };
    }
    p.canvas = .{ .width = 177, .height = 55, .left = -88, .top = -27, .scale = 96 };
    const layers = try seams.roll(a, &sources, 0, @splat(1), p.canvas);
    p.lights = try seams.unchanged(a, layers);
    const labels = try seams.owners(a, layers, p.canvas, null);
    try p.trim(a, layers, labels);
    try t.expect(p.canvas.width >= 173 and p.canvas.height >= 53);

    // At the bottom of the overlap, the left and right pixels in the
    // very same cell can only come from the left and right photo respectively.
    const w, const h = p.size;
    const out = try a.alloc(RGB, w * h);
    p.draw(w, h, out);
    const x: usize = @intFromFloat(-p.canvas.left);
    const y: usize = @intFromFloat(26 - p.canvas.top);
    const k = 2 * (y * w + x);
    try t.expectApproxEqAbs(@as(f32, 0.1), out[k][0], 1e-5);
    try t.expectApproxEqAbs(@as(f32, 0.3), out[k + 1][0], 1e-5);
}
