//! Local repairs on the upright original, before exposure and every other
//! control. No slider can then change what a repair copied.
//! For Heal, interpolate target minus donor across the hole.
const std = @import("std");
const r = @import("spot_record.zig");
const patch = @import("spot_patch.zig");
const Image = patch.Image;
const Patch = patch.Patch;
const RGB = patch.RGB;
const luminance = @import("neighbourhood.zig").luminance;
const Allocator = std.mem.Allocator;
const strips = @import("develop.zig").strips;
const buffers = @import("pages.zig");
const pages = std.heap.page_allocator;

fn scalar(f: f32) RGB {
    return @splat(f);
}

// Solve Laplace's equation for the missing values. Coarse levels propagate
// the boundary into wide holes before relaxing the finer grids. Missing
// neighbours at the photo edge reflect the last available value.
fn fill(a: Allocator, values: []RGB, alpha: []const f32, w: usize, h: usize) !void {
    const cols = (w + 1) / 2;
    const rows = (h + 1) / 2;
    if (w > 3 or h > 3) {
        const coarse = try a.alloc(RGB, cols * rows);
        const missing = try a.alloc(f32, cols * rows);
        for (0..rows) |y| for (0..cols) |x| {
            var sum: RGB = @splat(0);
            var n: f32 = 0;
            for (2 * y..@min(h, 2 * y + 2)) |j| for (2 * x..@min(w, 2 * x + 2)) |i| {
                if (alpha[j * w + i] == 0) {
                    sum += values[j * w + i];
                    n += 1;
                }
            };
            coarse[y * cols + x] = sum / scalar(@max(1, n));
            missing[y * cols + x] = if (n == 0) 1 else 0;
        };
        try fill(a, coarse, missing, cols, rows);
        for (0..h) |y| for (0..w) |x| {
            if (alpha[y * w + x] != 0) values[y * w + x] = coarse[(y / 2) * cols + x / 2];
        };
    }
    for (0..6) |pass| {
        for (0..h) |row| {
            const y = if (pass % 2 == 0) row else h - 1 - row;
            for (0..w) |col| {
                const x = if (pass % 2 == 0) col else w - 1 - col;
                const i = y * w + x;
                if (alpha[i] == 0) continue;
                const left = if (x == 0) i else i - 1;
                const right = if (x + 1 == w) i else i + 1;
                const top = if (y == 0) i else i - w;
                const bottom = if (y + 1 == h) i else i + w;
                values[i] = (values[left] + values[right] + values[top] + values[bottom]) * scalar(0.25);
            }
        }
    }
}

fn repair(a: Allocator, image: Image, output: anytype, set: *const r.Set, index: usize) !void {
    const s = set.record.spots[index];
    const orientation = set.record.orientation;
    const mask = try Patch.init(a, image, set, index, true);
    if (s.opacity == 0 or std.mem.allEqual(f32, mask.alpha, 0)) return;
    const shift = Patch.donor(image, s, orientation);
    output.load(mask.box);
    output.load(mask.box.moved(shift, image));
    const donor = try a.alloc(RGB, mask.alpha.len);
    const field = if (s.mode == .heal) try a.alloc(RGB, mask.alpha.len) else null;
    // The donor's own light at the rim, carried inwards like the difference.
    const level = if (field != null) try a.alloc(RGB, mask.alpha.len) else donor;
    // Read the entire donor before the first write, including for overlapping
    // manual clones. Only earlier repairs can contribute to this one.
    var samples: std.ArrayList(RGB) = .empty;
    var lights: std.ArrayList(RGB) = .empty;
    var low = scalar(std.math.inf(f32));
    var high = scalar(-std.math.inf(f32));
    for (donor, 0..) |*value, i| {
        const pos = mask.index(i, image.width);
        const sample = mask.sample(i, image, shift);
        value.* = image.pixels[sample];
        if (field) |diff| {
            diff[i] = @splat(0);
            if (mask.collar(i)) {
                const target: RGB = image.pixels[pos];
                diff[i] = target - value.*;
                try samples.append(a, diff[i]);
                try lights.append(a, value.*);
                const y = luminance(target);
                const colour = if (y > 0) target / scalar(y) else scalar(1);
                low = @min(low, colour);
                high = @max(high, colour);
            }
        }
    }
    if (field) |diff| {
        if (samples.items.len == 0) return error.NoSource;
        // Unrelated pixels in the corners must not bleed into coarser levels.
        const rim = try patch.Rim.init(a, samples.items);
        const own_centre = (try patch.Rim.init(a, lights.items)).centre;
        for (diff, level, donor, 0..) |*value, *own, source, i| {
            if (mask.alpha[i] != 0) continue;
            const weight = scalar(if (mask.collar(i)) rim.weight(value.*) else 0);
            value.* = rim.centre + weight * (value.* - rim.centre);
            own.* = own_centre + weight * (source - own_centre);
        }
        try fill(a, diff, mask.alpha, mask.box.width, mask.box.height);
        try fill(a, level, mask.alpha, mask.box.width, mask.box.height);
    }
    // On a single coloured surface, keep the donor's texture but bound
    // its tint by the rim. Leave mixed edges and neutral rims alone.
    const consistent_tint = field != null and @reduce(.And, (low - scalar(1)) * (high - scalar(1)) > scalar(0));
    for (mask.alpha, 0..) |alpha, i| {
        if (alpha == 0) continue;
        const pos = mask.index(i, image.width);
        const before: RGB = image.pixels[pos];
        var after = donor[i];
        if (field) |diff| {
            // Darken by scaling, so that the darkest grain and gaps never fall below black.
            const scale = @max(scalar(0), scalar(1) + diff[i] / @max(level[i], scalar(1e-6)));
            after = @select(f32, diff[i] < scalar(0), after * scale, after + diff[i]);
        }
        if (consistent_tint) {
            const y = luminance(after);
            if (y > 0) after = @min(high * scalar(y), @max(low * scalar(y), after));
        }
        const weight = alpha * s.opacity;
        output.put(pos, if (weight == 1) after else before + (after - before) * scalar(weight));
    }
}

// Pixels that are already linear and in memory.
const Flat = struct {
    pixels: [][3]f32,
    fn load(_: Flat, _: patch.Box) void {}
    fn put(self: Flat, pos: usize, value: [3]f32) void {
        self.pixels[pos] = value;
    }
};

// Converts to linear only what a repair reads, and writes back only what it
// paints. The rest of the original keeps its exact codes.
fn Window(comptime Store: type) type {
    return struct {
        store: Store,
        pixels: [][3]f32,
        width: usize,

        fn load(self: @This(), box: patch.Box) void {
            for (box.y..box.y + box.height) |y| {
                for (box.x..box.x + box.width, self.pixels[y * self.width + box.x ..][0..box.width]) |x, *v| v.* = self.store.read(x, y);
            }
        }
        fn put(self: @This(), pos: usize, value: [3]f32) void {
            self.store.write(pos % self.width, pos / self.width, value);
        }
    };
}

fn unchanged(a: r.Spot, b: r.Spot) bool {
    // Separate reads own separate strings. Compare the stroke hashes by value.
    if (!std.mem.eql(u8, a.id, b.id) or a.strokes.len != b.strokes.len) return false;
    for (a.strokes, b.strokes) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    var pin = a;
    pin.id = b.id;
    pin.strokes = b.strokes;
    return std.meta.eql(pin, b);
}

// A single moved pin can reuse independent repairs. Deletions, reordering
// and changes to several pins take the ordinary full replay.
pub fn affected(image: Image, reach: []const [2]patch.Box, prior: *const r.Set, set: *const r.Set) !?[]bool {
    if (prior.record.orientation != set.record.orientation or prior.record.spots.len != reach.len) return null;
    var change: ?usize = null;
    for (prior.record.spots, set.record.spots, 0..) |a, b, i| {
        if (unchanged(a, b)) continue;
        if (change != null) return null;
        change = i;
    }
    const moved = change orelse return null;
    const redo = try pages.alloc(bool, reach.len);
    errdefer pages.free(redo);
    @memset(redo, false);
    const queue = try pages.alloc(usize, reach.len + 1);
    defer pages.free(queue);
    // Invalidate readers of the old position as well as the new one.
    const old = try Patch.reach(image, prior, moved);
    queue[0] = moved;
    queue[1] = moved;
    redo[moved] = true;
    var next: usize = 0;
    var end: usize = 2;
    while (next < end) : (next += 1) {
        const index = queue[next];
        const target = if (next == 0) old[0] else reach[index][0];
        for (reach, 0..) |other, i| {
            if (redo[i]) continue;
            // A copied target already includes later overlapping repairs.
            // Replay earlier targets read by this donor in their original order.
            if (target.meets(other[0]) or (index < i and target.meets(other[1])) or
                (i < index and other[0].meets(reach[index][1])))
            {
                redo[i] = true;
                queue[end] = i;
                end += 1;
            }
        }
    }
    return redo;
}

/// The store reads and writes linear RGB by upright position.
pub fn apply(store: anytype, w: usize, h: usize, full_edge: usize, set: *const r.Set) !void {
    if (set.locked) return error.UnknownVersion;
    if (!matchesOriginal(set, w, h, full_edge)) return error.InvalidPicture;
    // Address space for the whole photo. Only the pages a repair visits use memory.
    const pixels = try buffers.buffer(pages, [3]f32, w * h);
    defer buffers.discard(pages, pixels);
    const image = Image{ .pixels = pixels, .width = w, .height = h };
    const window = Window(@TypeOf(store)){ .store = store, .pixels = pixels, .width = w };
    const reach = try pages.alloc([2]patch.Box, set.record.spots.len);
    defer pages.free(reach);
    for (reach, 0..) |*area, i| area.* = try Patch.reach(image, set, i);
    const redo: ?[]bool = if (@hasDecl(@TypeOf(store), "reuse")) try store.reuse(image, set, reach) else null;
    defer if (redo) |flags| pages.free(flags);
    // A repair can copy what an earlier one painted. Neighbours in the list
    // that share no pixel run side by side with the same result.
    const Run = struct {
        image: Image,
        window: @TypeOf(window),
        set: *const r.Set,
        first: usize,
        failed: *std.atomic.Value(u16),

        fn run(job: @This(), begin: usize, end: usize) void {
            var arena = std.heap.ArenaAllocator.init(pages);
            defer arena.deinit();
            for (begin..end) |i| {
                repair(arena.allocator(), job.image, job.window, job.set, job.first + i) catch |err| job.failed.store(@intFromError(err), .monotonic);
                _ = arena.reset(.retain_capacity);
            }
        }
    };
    var first: usize = 0;
    while (first < reach.len) {
        if (comptime @hasDecl(@TypeOf(store), "reuse")) {
            if (redo != null and !redo.?[first]) {
                // Copy in order. An earlier donor must not see this target.
                store.copy(reach[first][0]);
                first += 1;
                continue;
            }
        }
        var end = first + 1;
        while (end < reach.len and (redo == null or redo.?[end]) and apart(reach[first..end], reach[end])) end += 1;
        var failed = std.atomic.Value(u16).init(0);
        strips(Run{ .image = image, .window = window, .set = set, .first = first, .failed = &failed }, end - first, @min(end - first, 16), Run.run);
        if (failed.raw != 0) return @errorFromInt(failed.raw);
        first = end;
    }
}

fn apart(done: []const [2]patch.Box, next: [2]patch.Box) bool {
    for (done) |other| for (other) |a| for (next) |b| if (a.meets(b)) return false;
    return true;
}

pub fn process(pixels: [][3]f32, w: usize, h: usize, full_edge: usize, set: *const r.Set) !void {
    return apply(struct {
        pixels: [][3]f32,
        width: usize,
        fn read(self: @This(), x: usize, y: usize) [3]f32 {
            return self.pixels[y * self.width + x];
        }
        fn write(self: @This(), x: usize, y: usize, value: [3]f32) void {
            self.pixels[y * self.width + x] = value;
        }
    }{ .pixels = pixels, .width = w }, w, h, full_edge, set);
}

fn matchesOriginal(set: *const r.Set, w: usize, h: usize, edge: usize) bool {
    const size = set.record.original orelse return edge == @max(w, h);
    if (@max(size[0], size[1]) != edge) return false;
    const scale = @as(f64, @floatFromInt(@max(w, h))) / @as(f64, @floatFromInt(edge));
    for (size, [2]usize{ w, h }) |full, reduced| {
        if (@abs(@as(f64, @floatFromInt(full)) * scale - @as(f64, @floatFromInt(reduced))) >= 1) return false;
    }
    return true;
}

fn imageFrom(data: ?[*]const [3]f32, count: usize, width: usize, height: usize) !Image {
    const pixels = data orelse return error.InvalidPicture;
    if (width == 0 or height == 0 or width > std.math.maxInt(u32) or height > std.math.maxInt(u32) or
        count % 3 != 0 or width * height != count / 3 or count > (std.math.maxInt(usize) - @intFromPtr(pixels)) / 4) return error.InvalidPicture;
    return .{ .pixels = pixels[0 .. count / 3], .width = width, .height = height };
}

pub fn repairStatus(err: anyerror) c_int {
    return switch (err) {
        error.NoSource => 5,
        error.SpotTooLarge => 8,
        error.NoRoom => 9,
        else => 4,
    };
}

fn light(rgb: [3]f32) f32 {
    return @sqrt(@max(0, 0.288 * rgb[0] + 0.712 * rgb[1]));
}

pub export fn sg_spot_contrast(data: ?[*]const [3]f32, count: usize, w: usize, h: usize, dest: ?[*]f32) c_int {
    const image = imageFrom(data, count, w, h) catch return 2;
    const out = dest orelse return 1;
    const step = @max(1, @max(w, h) / 450);
    for (0..h) |y| for (0..w) |x| {
        const mean = (light(image.pixels[(y -| step) * w + x]) + light(image.pixels[@min(h - 1, y + step) * w + x]) +
            light(image.pixels[y * w + (x -| step)]) + light(image.pixels[y * w + @min(w - 1, x + step)])) * 0.25;
        out[y * w + x] = @abs(light(image.pixels[y * w + x]) - mean);
    };
    return 0;
}

pub export fn sg_visualise_spots(contrast: ?[*]const f32, count: usize, threshold: f32, dest: ?[*]u8) c_int {
    const values = contrast orelse return 1;
    const out = dest orelse return 1;
    if (!(threshold >= 0 and threshold <= 1)) return 2;
    const gain = 8 * @exp2(6 * threshold);
    for (values[0..count], out[0..count]) |value, *byte| {
        const weight = std.math.clamp(value * gain - 0.03, 0, 1);
        byte.* = @intFromFloat(weight * 255);
    }
    return 0;
}

// Only an explicit edit or sync requests new sources. Publish them together
// so a failed match cannot overwrite part of the old value.
pub export fn sg_spots_choose(ptr: ?*r.Set, index: usize, data: ?[*]const [3]f32, count: usize, w: usize, h: usize, full_edge: usize, failed: ?*usize) c_int {
    const set = ptr orelse return 1;
    if (set.locked) return 3;
    const image = imageFrom(data, count, w, h) catch return 2;
    if (@max(w, h) != @min(full_edge, 1024) or !matchesOriginal(set, w, h, full_edge)) return 2;
    var work = std.heap.ArenaAllocator.init(pages);
    defer work.deinit();
    var record = set.record;
    record.spots = work.allocator().dupe(r.Spot, set.record.spots) catch return 4;
    if (index != std.math.maxInt(usize) and index >= record.spots.len) return 2;
    for (record.spots, 0..) |*s, i| {
        if (index != std.math.maxInt(usize) and i != index) continue;
        var arena = std.heap.ArenaAllocator.init(pages);
        defer arena.deinit();
        s.source = @import("spot_search.zig").choose(arena.allocator(), image, set, i) catch |err| {
            if (failed) |slot| slot.* = i;
            return repairStatus(err);
        };
    }
    set.snapshot.replace(record) catch |err| return if (err == error.OutOfMemory) 4 else 2;
    @memcpy(set.record.spots, record.spots);
    return 0;
}

test "ordered repairs retain manual sources and stroke holes across a saved edit" {
    const stroke =
        \\{"points":[[-0.05,0],[0.05,0]],"pressure":[1,1]}
    ;
    const erase =
        \\{"points":[[0,0]],"scale":0.5,"erase":true}
    ;
    var buf: [1024]u8 = undefined;
    const json = try std.fmt.bufPrint(&buf,
        \\{{"version":1,"orientation":1,"spots":[
        \\{{"id":"a","mode":"clone","target":[0.5,0.5],"source":[0.5,0.2],"size":0.05,"strokes":["{s}","{s}"]}},
        \\{{"id":"b","mode":"clone","target":[0.45,0.5],"source":[0.55,0.5],"size":0.02,"opacity":0.5}}]}}
    , .{ r.digest(stroke), r.digest(erase) });
    const blobs = [_]r.Blob{ .{ .data = stroke, .len = stroke.len }, .{ .data = erase, .len = erase.len } };
    var set: ?*r.Set = null;
    try std.testing.expectEqual(6, r.sg_spots_read(json.ptr, json.len, &blobs, 1, &set));
    try std.testing.expectEqual(0, r.sg_spots_read(json.ptr, json.len, &blobs, 2, &set));
    defer r.sg_spots_release(set);
    var pixels: [40000][3]f32 = @splat(@splat(0));
    pixels[8100] = @splat(1);
    pixels[8110] = @splat(0.8);
    pixels[8090] = @splat(0.4);
    try process(&pixels, 200, 200, 200, set.?);
    try std.testing.expectEqual(@as(f32, 0), pixels[20100][0]);
    try std.testing.expectEqual(@as(f32, 0.8), pixels[20110][0]);
    try std.testing.expectEqual(@as(f32, 0.6), pixels[20090][0]);
    try std.testing.expectEqual(@as(f32, 1), pixels[8100][0]);
    // Same brush, but on a narrow picture the stroke exceeds the limit.
    try std.testing.expectError(error.SpotTooLarge, process(pixels[0..20000], 200, 100, 200, set.?));
}

test "repairs side by side match the same list one after the other" {
    const spot =
        \\{{"id":"s{d}","mode":"{s}","target":[{d},{d}],"source":[{d},{d}],"size":0.05}}
    ;
    var random = std.Random.DefaultPrng.init(5);
    const next = random.random();
    const pixels = try std.testing.allocator.alloc([3]f32, 400 * 300);
    defer std.testing.allocator.free(pixels);
    for (pixels) |*p| p.* = .{ next.float(f32), next.float(f32), next.float(f32) };
    const expected = try std.testing.allocator.dupe([3]f32, pixels);
    defer std.testing.allocator.free(expected);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    for (0..60) |i| {
        var buf: [512]u8 = undefined;
        const mode = if (i % 3 == 0) "clone" else "heal";
        const x, const y = .{ 0.1 + 0.8 * next.float(f64), 0.1 + 0.8 * next.float(f64) };
        const one = try std.fmt.bufPrint(&buf, spot, .{ i, mode, x, y, 0.1 + 0.8 * next.float(f64), 0.1 + 0.8 * next.float(f64) });
        if (i > 0) try list.append(std.testing.allocator, ',');
        try list.appendSlice(std.testing.allocator, one);
        try processJSON(expected, one);
    }
    try processJSON(pixels, list.items);
    try std.testing.expectEqualSlices([3]f32, expected, pixels);
}

fn processJSON(pixels: [][3]f32, spots: []const u8) !void {
    const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"version\":1,\"orientation\":1,\"spots\":[{s}]}}", .{spots});
    defer std.testing.allocator.free(json);
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json.ptr, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    try process(pixels, 400, 300, 400, set.?);
}

test "automatic sources reject impossible repairs atomically and protect newer records" {
    const json =
        \\{"version":1,"orientation":1,"spots":[{"id":"a","mode":"heal","target":[0.5,0.5],"size":0.10},{"id":"b","mode":"clone","target":[0.5,0.5],"source":[0.25,0.25],"size":0.11}]}
    ;
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    const pixels: [4096][3]f32 = @splat(@splat(0.4));
    var failed: usize = 0;
    try std.testing.expectEqual(8, sg_spots_choose(set, std.math.maxInt(usize), &pixels, 12288, 64, 64, 64, &failed));
    try std.testing.expectEqual(1, failed);
    try std.testing.expect(set.?.record.spots[0].source == null);
    var out = pixels;
    try std.testing.expectEqual(0, sg_spots_choose(set, 0, &pixels, 12288, 64, 64, 64, null));
    try std.testing.expectError(error.SpotTooLarge, process(&out, 64, 64, 64, set.?));
    const future =
        \\{"version":2,"unknown":[1,2,3]}
    ;
    var locked: ?*r.Set = null;
    try std.testing.expectEqual(3, r.sg_spots_read(future, future.len, null, 0, &locked));
    defer r.sg_spots_release(locked);
    try std.testing.expectEqualSlices(u8, future, locked.?.snapshot.bytes);
    try std.testing.expectEqual(3, sg_spots_choose(locked, 0, &pixels, 12288, 64, 64, 64, &failed));
}

test "repair choices survive reopening at 1024, 2048 and full size without changing unpainted pixels" {
    const json =
        \\{"version":1,"orientation":6,"original":[4096,512],"spots":[
        \\{"id":"edge","mode":"heal","target":[0.5,1],"size":0.03125},
        \\{"id":"tile","mode":"clone","target":[0.5,0.50],"size":0.03125},
        \\{"id":"dust","mode":"heal","target":[0.5,0.25],"size":0.03125}]}
    ;
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    const allocator = std.testing.allocator;
    const full = 4096;
    for ([_]usize{ 1024, 2048, full }) |w| {
        const h = w / 8;
        const scale = w / 1024;
        const source = try allocator.alloc([3]f32, w * h);
        defer allocator.free(source);
        for (source, 0..) |*rgb, i| {
            const x = i % w;
            const y = i / w;
            const centre = if (x < w / 4) 0 else if (x < w * 5 / 8) w / 2 else w * 3 / 4;
            const dx = @max(x, centre) - @min(x, centre);
            const dy = @max(y, h / 2) - @min(y, h / 2);
            const tile: f32 = if (x >= w / 4 and x < w * 5 / 8 and (x / (4 * scale)) % 2 == 0) 0.3 else 0;
            rgb.* = if (dx * dx + dy * dy < 25 * scale * scale) @splat(0) else @splat(0.25 + tile);
        }
        if (w == 1024) try std.testing.expectEqual(0, sg_spots_choose(set, std.math.maxInt(usize), source.ptr, source.len * 3, w, h, full, null));
        var reopened: ?*r.Set = null;
        const saved = set.?.snapshot.bytes;
        try std.testing.expectEqual(0, r.sg_spots_read(saved.ptr, saved.len, null, 0, &reopened));
        defer r.sg_spots_release(reopened);
        const pixels = try allocator.dupe([3]f32, source);
        defer allocator.free(pixels);
        try process(pixels, w, h, full, reopened.?);
        for (pixels, source, 0..) |rgb, before, i| {
            const x = i % w;
            const tile: f32 = if (x >= w / 4 and x < w * 5 / 8 and (x / (4 * scale)) % 2 == 0) 0.3 else 0;
            if (before[0] == 0) {
                try std.testing.expectApproxEqAbs(0.25 + tile, rgb[0], 1e-5);
            } else try std.testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&rgb));
        }
    }
}

test "repair search avoids clean collars around hidden specks, else takes the closest match, and preserves skin texture on a gradient" {
    const json =
        \\{"version":1,"orientation":1,"spots":[{"id":"freckle","mode":"heal","target":[0.25,0.25],"size":0.09375}]}
    ;
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    var pixels: [256 * 256][3]f32 = undefined;
    for (&pixels, 0..) |*rgb, i| {
        const x = i % 256;
        const y = i / 256;
        const dx = @max(x, 64) - @min(x, 64);
        const dy = @max(y, 64) - @min(y, 64);
        const grain: f32 = if ((x + y) % 2 == 0) 0.006 else -0.006;
        const tone = @as(f32, @floatFromInt(x)) / 1024 + grain;
        rgb.* = if ((x % 12 == 0 and y % 12 == 0 and dx * dx + dy * dy > 225) or dx * dx + dy * dy < 16) @splat(0) else .{ 0.45 + tone, 0.24 + tone, 0.18 + tone };
    }
    // Every place has a speck. The source still keeps clear of the target and the edge.
    try std.testing.expectEqual(0, sg_spots_choose(set, 0, &pixels, 256 * 256 * 3, 256, 256, 256, null));
    const crowded: @Vector(2, f64) = set.?.record.spots[0].source.?;
    try std.testing.expect(@reduce(.Max, @abs(crowded - @as(@Vector(2, f64), .{ 0.25, 0.25 }))) >= 24.0 / 256.0);
    try std.testing.expect(@reduce(.And, crowded > @as(@Vector(2, f64), @splat(12.0 / 256.0))));
    for (48..80) |y| for (88..120) |x| {
        const grain: f32 = if ((x + y) % 2 == 0) 0.006 else -0.006;
        const tone = @as(f32, @floatFromInt(x)) / 1024 + grain;
        pixels[y * 256 + x] = .{ 0.45 + tone, 0.24 + tone, 0.18 + tone };
    };
    try std.testing.expectEqual(0, sg_spots_choose(set, 0, &pixels, 256 * 256 * 3, 256, 256, 256, null));
    try process(&pixels, 256, 256, 256, set.?);
    const centre = pixels[64 * 256 + 64];
    try std.testing.expectApproxEqAbs(0.5185, centre[0], 0.001);
    try std.testing.expectApproxEqAbs(0.21, centre[0] - centre[1], 0.001);
    try std.testing.expect(@abs(centre[0] - pixels[64 * 256 + 65][0]) > 0.009);
}

test "a crowded sky lends its dimmest place, and a brighter donor never leaves holes" {
    // Spaced so that no source of this size misses every star.
    var pixels: [256 * 256][3]f32 = undefined;
    for (&pixels, 0..) |*rgb, i| {
        const x = i % 256;
        const y = i / 256;
        const star = x % 10 < 2 and y % 10 < 2;
        const dim = x >= 80 and x < 120 and y >= 40 and y < 88;
        rgb.* = @splat(if (star) if (dim) @as(f32, 0.35) else 1 else 0.05);
    }
    var set: ?*r.Set = null;
    const sky =
        \\{"version":1,"orientation":1,"spots":[{"id":"star","mode":"heal","target":[0.25,0.25],"size":0.08}]}
    ;
    try std.testing.expectEqual(0, r.sg_spots_read(sky, sky.len, null, 0, &set));
    defer r.sg_spots_release(set);
    try std.testing.expectEqual(0, sg_spots_choose(set, 0, &pixels, 256 * 256 * 3, 256, 256, 256, null));
    try process(&pixels, 256, 256, 256, set.?);
    for (60..69) |y| for (60..69) |x| try std.testing.expect(pixels[y * 256 + x][0] < 0.5);

    // Gaps at a quarter of the light, once the donor is darkened to a third.
    for (&pixels, 0..) |*rgb, i| {
        const level: f32 = if (i % 256 < 128) 0.2 else 0.6;
        rgb.* = @splat(if (i % 256 > 128 and (i % 5 == 0 and (i / 256) % 5 == 0)) level / 4 else level);
    }
    var wall: ?*r.Set = null;
    const patched =
        \\{"version":1,"orientation":1,"spots":[{"id":"wall","mode":"heal","target":[0.25,0.5],"source":[0.75,0.5],"size":0.08}]}
    ;
    try std.testing.expectEqual(0, r.sg_spots_read(patched, patched.len, null, 0, &wall));
    defer r.sg_spots_release(wall);
    try process(&pixels, 256, 256, 256, wall.?);
    for (120..136) |y| for (56..72) |x| try std.testing.expect(pixels[y * 256 + x][0] > 0.02 and pixels[y * 256 + x][0] < 0.3);
}

test "an uneven bright donor meets a darker target all the way round" {
    // The donor runs from a little to eight times brighter than the target.
    var pixels: [256 * 256][3]f32 = undefined;
    for (&pixels, 0..) |*rgb, i| {
        const x: f32 = @floatFromInt(i % 256);
        rgb.* = @splat(if (x < 128) 0.1 else 0.2 + 0.6 * std.math.clamp((x - 172) / 40, 0, 1));
    }
    var set: ?*r.Set = null;
    const json =
        \\{"version":1,"orientation":1,"spots":[{"id":"ramp","mode":"heal","target":[0.25,0.5],"source":[0.75,0.5],"size":0.08}]}
    ;
    try std.testing.expectEqual(0, r.sg_spots_read(json, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    try process(&pixels, 256, 256, 256, set.?);
    for (50..78) |x| try std.testing.expectApproxEqAbs(0.1, pixels[128 * 256 + x][0], 0.02);
}

test "only a photo without room for a second spot has no source" {
    const pixels: [4096][3]f32 = @splat(@splat(0.4));
    for ([_]struct { f64, usize, c_int }{ .{ 0.1, 2, 9 }, .{ 0.001, 64, 0 }, .{ 0.1, 64, 0 } }) |case| {
        const size, const edge, const status = case;
        for ([_]f64{ 0, 0.5, 1 }) |at| {
            var buf: [256]u8 = undefined;
            const json = try std.fmt.bufPrint(&buf, "{{\"version\":1,\"orientation\":1,\"spots\":[{{\"id\":\"a\",\"mode\":\"heal\",\"target\":[{d},{d}],\"size\":{d}}}]}}", .{ at, at, size });
            var set: ?*r.Set = null;
            try std.testing.expectEqual(0, r.sg_spots_read(json.ptr, json.len, null, 0, &set));
            defer r.sg_spots_release(set);
            try std.testing.expectEqual(status, sg_spots_choose(set, 0, &pixels, 3 * edge * edge, edge, edge, edge, null));
        }
    }
}

test "repair continues stripes through a hole despite identical seams on a nearer rotated patch" {
    const json =
        \\{"version":1,"orientation":1,"spots":[{"id":"weave","mode":"heal","target":[0.25,0.125],"size":0.09375,"feather":0.25}]}
    ;
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    var pixels: [256 * 256][3]f32 = @splat(@splat(1));
    for ([_]usize{ 32, 64, 108 }) |cx| {
        for (18..46) |y| for (cx - 14..cx + 14) |x| {
            const dx = @max(x, cx) - @min(x, cx);
            const dy = @max(y, 32) - @min(y, 32);
            const core = dx * dx + dy * dy < 100;
            const stripe = if (cx == 32 and core) y else x;
            pixels[y * 256 + x] = @splat(if (cx == 64 and core) 0 else if (stripe % 2 == 0) 0.25 else 0.375);
        };
    }
    try std.testing.expectEqual(0, sg_spots_choose(set, 0, &pixels, pixels.len * 3, 256, 256, 256, null));
    try process(&pixels, 256, 256, 256, set.?);
    for (27..37) |y| for (59..69) |x| {
        try std.testing.expectApproxEqAbs(if (x % 2 == 0) @as(f32, 0.25) else 0.375, pixels[y * 256 + x][0], 1e-5);
    };
}

test "repair keeps the ends of a cable from darkening a clean donor" {
    const json =
        \\{"version":1,"orientation":1,"spots":[{"id":"wire","mode":"heal","target":[0.2,0.2],"size":0.10,"feather":0}]}
    ;
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    var pixels: [320 * 320][3]f32 = @splat(@splat(0.7));
    @memset(pixels[62 * 320 .. 66 * 320], @splat(0.02));
    try std.testing.expectEqual(0, sg_spots_choose(set, 0, &pixels, pixels.len * 3, 320, 320, 320, null));
    try process(&pixels, 320, 320, 320, set.?);
    for (62..66) |y| for (49..79) |x| {
        try std.testing.expectApproxEqAbs(0.7, pixels[y * 320 + x][0], 1e-5);
    };
    try std.testing.expectEqual(@as(f32, 0.02), pixels[64 * 320 + 47][0]);
}

test "repair keeps a blue donor fleck out of warm skin while preserving its texture" {
    const json =
        \\{"version":1,"orientation":1,"spots":[
        \\{"id":"a","mode":"heal","target":[0.5,0.5],"source":[0.25,0.5],"size":0.09375},
        \\{"id":"b","mode":"clone","target":[0.75,0.5],"source":[0.25,0.5],"size":0.09375}]}
    ;
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    const skin = RGB{ 0.15, 0.1, 0.05 };
    var pixels: [128 * 128][3]f32 = @splat(skin);
    const row = 64 * 128;
    pixels[row + 32] = .{ 0.18, 0.12, 0.16 };
    pixels[row + 33] = .{ 0.12, 0.08, 0.14 };
    try process(&pixels, 128, 128, 128, set.?);
    for (0..2) |i| {
        const donor = pixels[row + 32 + i];
        const healed = pixels[row + 64 + i];
        try std.testing.expectApproxEqAbs(luminance(donor), luminance(healed), 1e-5);
        try std.testing.expectApproxEqAbs(0.5, healed[2] / healed[1], 1e-5);
        try std.testing.expectEqual(donor, pixels[row + 96 + i]);
    }
}

test "expanded donor snapshot fails atomically at the reader limit" {
    var json: std.ArrayList(u8) = .empty;
    const a = std.testing.allocator;
    defer json.deinit(a);
    try json.appendSlice(a, "{\"version\":1,\"orientation\":1,\"spots\":[");
    for (0..80000) |i| {
        if (i != 0) try json.append(a, ',');
        try json.print(a,
            \\{{"id":"{d}","mode":"heal","target":[0.5,0.5],"size":0.05}}
        , .{i});
    }
    try json.appendSlice(a, "]}");
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json.items.ptr, json.items.len, null, 0, &set));
    defer r.sg_spots_release(set);
    const pixels: [4096][3]f32 = @splat(@splat(0.4));
    try std.testing.expectEqual(2, sg_spots_choose(set, 0, &pixels, 12288, 64, 64, 64, null));
    try std.testing.expect(set.?.record.spots[0].source == null);
    try std.testing.expectEqualStrings(json.items, set.?.snapshot.bytes);
}

test "rounded preview cannot admit an oversized full frame repair" {
    const json =
        \\{"version":1,"orientation":1,"original":[6000,4000],"spots":[{"id":"a","mode":"clone","target":[0.5,0.5],"source":[0.25,0.25],"size":0.08166}]}
    ;
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(json, json.len, null, 0, &set));
    defer r.sg_spots_release(set);
    const pixels = try std.testing.allocator.alloc([3]f32, 1024 * 683);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, @splat(0.25));
    try std.testing.expectError(error.SpotTooLarge, process(pixels, 1024, 683, 6000, set.?));
}

test "a donor touching the edge remains available across preview sizes" {
    const raw =
        \\{"version":1,"orientation":1,"original":[600,400],"spots":[{"id":"a","mode":"clone","target":[0.5,0.5],"source":[0.025,0.5],"size":0.05}]}
    ;
    var set: ?*r.Set = null;
    try std.testing.expectEqual(0, r.sg_spots_read(raw, raw.len, null, 0, &set));
    defer r.sg_spots_release(set);
    for ([_]usize{ 103, 600 }) |w| {
        const h = (w * 2 + 1) / 3;
        const pixels = try std.testing.allocator.alloc([3]f32, w * h);
        defer std.testing.allocator.free(pixels);
        for (pixels, 0..) |*pixel, i| pixel.* = @splat(if (i % w < w / 4) 1 else 0);
        try process(pixels, w, h, 600, set.?);
        try std.testing.expectEqual(@as(f32, 1), pixels[h / 2 * w + w / 2][0]);
    }
}
