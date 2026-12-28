// The picture of a project and the screen that shows one for each. Mirrors include/projects.h.
const std = @import("std");
const alloc = std.heap.c_allocator;

const most = 9;
const most_extras = 12;
/// With fewer, a picture would show the same few photos over and over.
const least_extras = 4;

const Photo = extern struct {
    family: usize,
    rating: i64 = 0,
    day: u32 = 0,
    second: u32 = 0,
    flag: u8 = 0,
    edited: bool = false,
    hidden: bool = false,
    repeated: bool = false,

    fn worth(p: Photo) i64 {
        return @as(i64, @intFromBool(p.flag == 1)) * 100 + std.math.clamp(p.rating, 0, 5) * 10 + @intFromBool(p.edited);
    }
};

fn better(photos: []const Photo, a: usize, b: usize, middle: usize, at: usize, held: usize) bool {
    const x = photos[a].worth();
    const y = photos[b].worth();
    if (x != y) return x > y;
    return @max(at, middle) - @min(at, middle) < @max(held, middle) - @min(held, middle);
}

// Frames within ten seconds of the one before, and a minute at most. A shoot without
// breaks has as many moments as minutes.
fn oneOfEach(photos: []const Photo, items: []usize) usize {
    var kept: usize = 0;
    var start: usize = 0;
    for (1..items.len + 1) |at| {
        if (at < items.len) {
            const p = photos[items[at]];
            const first = photos[items[start]];
            if (p.day != 0 and p.day == first.day and p.second - photos[items[at - 1]].second <= 10 and p.second - first.second <= 60) continue;
        }
        var held = start;
        var repeated = false;
        for (start..at) |i| {
            repeated = repeated or photos[items[i]].repeated;
            if (better(photos, items[i], items[held], (start + at) / 2, i, held)) held = i;
        }
        start = at;
        if (repeated) continue;
        items[kept] = items[held];
        kept += 1;
    }
    return if (items.len == 0) 0 else kept;
}

fn choose(photos: []const Photo, count: usize, moments: bool, out: []usize) !usize {
    var shown: std.ArrayList(usize) = .empty;
    defer shown.deinit(alloc);
    try shown.ensureTotalCapacity(alloc, photos.len);
    // One of each photo and its virtual copies.
    const none = std.math.maxInt(usize);
    const best = try alloc.alloc(usize, photos.len);
    defer alloc.free(best);
    @memset(best, none);
    for (photos, 0..) |p, i| {
        if (p.hidden or p.flag == 2 or p.family >= photos.len or (p.repeated and !moments)) continue;
        const held = &best[p.family];
        if (held.* == none or p.worth() > photos[held.*].worth()) held.* = i;
    }
    for (best) |i| if (i != none) shown.appendAssumeCapacity(i);
    // Photos without a time come last and keep their import order.
    std.mem.sort(usize, shown.items, photos, struct {
        fn less(all: []const Photo, a: usize, b: usize) bool {
            const x = all[a];
            const y = all[b];
            if ((x.day == 0) != (y.day == 0)) return y.day == 0;
            if (x.day != y.day) return x.day < y.day;
            return if (x.second != y.second) x.second < y.second else a < b;
        }
    }.less);
    const items = shown.items[0..if (moments) oneOfEach(photos, shown.items) else shown.items.len];
    const wanted = @min(count, items.len, most_extras);
    if (wanted == 0) return 0;

    var days: std.ArrayList([2]usize) = .empty;
    defer days.deinit(alloc);
    for (items, 0..) |i, at| {
        if (at == 0 or photos[i].day != photos[items[at - 1]].day) try days.append(alloc, .{ at, at });
        days.items[days.items.len - 1][1] = at + 1;
    }
    // More days than photos: neighbouring days share one.
    var parts: [most_extras][2]usize = undefined;
    const n = @min(days.items.len, wanted);
    for (0..n) |k| parts[k] = .{ days.items[k * days.items.len / n][0], days.items[(k + 1) * days.items.len / n - 1][1] };
    var share: [most_extras]usize = @splat(1);
    // What is left goes to the days with the most photos for each one shown.
    for (n..wanted) |_| {
        var next: ?usize = null;
        for (0..n) |k| {
            const size = parts[k][1] - parts[k][0];
            if (share[k] >= size) continue;
            const held = next orelse {
                next = k;
                continue;
            };
            if (size * share[held] > (parts[held][1] - parts[held][0]) * share[k]) next = k;
        }
        share[next.?] += 1;
    }
    var written: usize = 0;
    for (0..n) |k| {
        const start = parts[k][0];
        const size = parts[k][1] - start;
        for (0..share[k]) |j| {
            const low = start + j * size / share[k];
            const high = start + (j + 1) * size / share[k];
            const middle = (low + high) / 2;
            var held = low;
            for (low + 1..high) |at| if (better(photos, items[at], items[held], middle, at, held)) {
                held = at;
            };
            out[written] = items[held];
            written += 1;
        }
    }
    return written;
}

export fn sg_mosaic_choose(photos: [*]const Photo, length: usize, count: usize, moments: bool, slots: [*]usize) isize {
    return @intCast(choose(photos[0..length], count, moments, slots[0..@min(count, most_extras)]) catch return -1);
}

fn extras(photos: []const Photo, shown: []const usize, out: []usize) !usize {
    const rest = try alloc.dupe(Photo, photos);
    defer alloc.free(rest);
    const taken = try alloc.alloc(bool, photos.len);
    defer alloc.free(taken);
    @memset(taken, false);
    for (shown) |i| taken[photos[i].family] = true;
    for (rest) |*p| p.repeated = p.repeated or (p.family < taken.len and taken[p.family]);
    // Nothing from the moments on show, unless little else is left.
    var n = try choose(rest, most_extras, true, out);
    if (n < least_extras) n = try choose(rest, most_extras, false, out);
    std.mem.sort(usize, out[0..n], photos, struct {
        fn less(all: []const Photo, a: usize, b: usize) bool {
            return all[a].worth() > all[b].worth();
        }
    }.less);
    return if (n < least_extras) 0 else n;
}

export fn sg_mosaic_extras(photos: [*]const Photo, length: usize, shown: [*]const usize, shown_count: usize, slots: *[most_extras]usize) isize {
    return @intCast(extras(photos[0..length], shown[0..shown_count], slots) catch return -1);
}

const Turn = extern struct { frame: u32, extra: u32 };
const most_turns = 12;

/// Every frame but the largest has a turn before any has a second one.
export fn sg_mosaic_turns(frames: [*]const Frame, count: usize, ratios: [*]const f64, extra_count: usize, seed: u64, turns: *[most_turns]Turn) usize {
    if (count < 2 or count > most or extra_count < least_extras or extra_count > most_extras) return 0;
    var random = std.Random.DefaultPrng.init(seed);
    var largest: usize = 0;
    for (0..count) |i| {
        if (frames[i].width * frames[i].height > frames[largest].width * frames[largest].height) largest = i;
    }
    var order: [most]usize = undefined;
    var n: usize = 0;
    for (0..count) |i| if (i != largest) {
        order[n] = i;
        n += 1;
    };
    var on_show: [most]?usize = @splat(null);
    var last_seen: [most_extras]usize = @splat(0);
    var last: usize = largest;
    var made: usize = 0;
    while (made < most_turns) {
        const before = made;
        random.random().shuffle(usize, order[0..n]);
        if (n > 1 and order[0] == last) std.mem.swap(usize, &order[0], &order[n - 1]);
        for (order[0..n]) |frame| {
            if (made == most_turns or frame == last) continue;
            const tall = frames[frame].width < frames[frame].height;
            var next: ?usize = null;
            for (0..extra_count) |i| {
                if ((ratios[i] < 1) != tall or std.mem.indexOfScalar(?usize, &on_show, i) != null) continue;
                // The best that wasn't there yet, then the one that was away the longest.
                if (next == null or last_seen[i] < last_seen[next.?]) next = i;
            }
            const extra = next orelse continue;
            if (on_show[frame]) |gone| last_seen[gone] = made + 1;
            on_show[frame] = extra;
            turns[made] = .{ .frame = @intCast(frame), .extra = @intCast(extra) };
            made += 1;
            last = frame;
        }
        if (made == before) break;
    }
    return made;
}

const side = 16;
const Look = extern struct {
    pixels: [side * side][3]u8,

    /// How far apart the same places are.
    fn places(a: *const Look, b: *const Look) f64 {
        const blocks = 4;
        var sums: [blocks * blocks][3]i32 = @splat(@splat(0));
        for (a.pixels, b.pixels, 0..) |x, y, i| {
            const block = i / side / (side / blocks) * blocks + i % side / (side / blocks);
            for (0..3) |k| sums[block][k] += @as(i32, x[k]) - y[k];
        }
        var total: f64 = 0;
        for (sums) |block| for (block) |sum| {
            total += @floatFromInt(@abs(sum));
        };
        return total / (side * side * 3);
    }

    /// How far apart the colours are, wherever they are.
    fn colours(a: *const Look, b: *const Look) f64 {
        var total: f64 = 0;
        for (0..3) |k| {
            var x: [side * side]i32 = undefined;
            var y: [side * side]i32 = undefined;
            for (&x, a.pixels) |*v, p| v.* = value(p, k);
            for (&y, b.pixels) |*v, p| v.* = value(p, k);
            std.mem.sort(i32, &x, {}, std.sort.asc(i32));
            std.mem.sort(i32, &y, {}, std.sort.asc(i32));
            for (x, y) |v, w| total += @floatFromInt(@abs(v - w));
        }
        return total / (side * side * 3);
    }

    fn value(p: [3]u8, k: usize) i32 {
        return switch (k) {
            0 => @divTrunc(@as(i32, p[0]) + p[1] + p[2], 3),
            1 => @as(i32, p[0]) - p[1],
            else => @as(i32, p[2]) - p[1],
        };
    }

    fn brightness(a: *const Look) f64 {
        var total: f64 = 0;
        for (a.pixels) |p| total += @floatFromInt(@as(u32, p[0]) + p[1] + p[2]);
        return total / (side * side * 3);
    }

    // Limits from 86 pictures of 19 places. Of the pairs from two places, 4 % count as alike.
    fn alike(a: *const Look, b: *const Look, same_day: bool) bool {
        // Dark photos differ less in numbers than to the eye.
        const light = std.math.clamp((a.brightness() + b.brightness()) / 160, 0.5, 1);
        const apart = a.places(b) / light;
        if (!same_day) return apart < 14;
        return apart < 28 or (apart < 40 and a.colours(b) / light < 13);
    }
};

export fn sg_mosaic_repeat(photos: [*]const Photo, slots: [*]const usize, looks: [*]const Look, count: usize) isize {
    for (0..count) |i| for (0..i) |j| {
        const a = photos[slots[j]];
        const b = photos[slots[i]];
        if (looks[j].alike(&looks[i], a.day == b.day)) return @intCast(if (b.worth() > a.worth()) j else i);
    };
    return -1;
}

const Frame = extern struct { x: f64 = 0, y: f64 = 0, width: f64 = 0, height: f64 = 0 };

/// The share of one side a photo keeps at least. An upright one alone needs this much to fill the picture.
const kept_side = 0.65;
/// Added when no arrangement fills the picture.
const unfilled: f64 = 1000;

// Every way to break the photos into rows, and the same into columns. Of
// 512 at most, the one that crops least and keeps the photos alike in size.
export fn sg_mosaic_arrange(ratios: [*]const f64, count: usize, width: f64, height: f64, gap: f64, frames: [*]Frame) f64 {
    var lowest = std.math.inf(f64);
    if (count == 0 or count > most) return lowest;
    for ([_]bool{ false, true }) |columns| {
        const along = if (columns) height else width;
        const across = if (columns) width else height;
        for (0..@as(usize, 1) << @intCast(count - 1)) |breaks| {
            const lines = @popCount(breaks) + 1;
            if (lines > 4) continue;
            var thick: [4]f64 = undefined;
            var placed: [most]usize = undefined;
            var line: usize = 0;
            var sum: f64 = 0;
            var members: f64 = 0;
            var total: f64 = 0;
            for (0..count) |i| {
                placed[i] = line;
                sum += if (columns) 1 / ratios[i] else ratios[i];
                members += 1;
                if (i + 1 < count and breaks >> @intCast(i) & 1 == 0) continue;
                thick[line] = (along - (members - 1) * gap) / sum;
                total += thick[line];
                line += 1;
                sum = 0;
                members = 0;
            }
            const gaps = @as(f64, @floatFromInt(lines - 1)) * gap;
            // Above one, each line gets thicker than its photos. Below, thinner.
            const stretch = (across - gaps) / total;
            const n: f64 = @floatFromInt(count);
            var mean: f64 = 0;
            var small: f64 = 0;
            var logs: [most]f64 = undefined;
            for (0..count) |i| {
                const length = thick[placed[i]] * (if (columns) 1 / ratios[i] else ratios[i]);
                const depth = thick[placed[i]] * stretch;
                logs[i] = @log(length * depth);
                mean += logs[i] / n;
                const edge_length = @min(length, depth) / width;
                small += @max(0, 0.255 - edge_length) * 8 / @sqrt(n) + @max(0, 0.16 - edge_length) * 40;
            }
            var uneven: f64 = 0;
            for (logs[0..count]) |v| uneven += (v - mean) * (v - mean) / n;
            const crop = @log(stretch);
            // Too much would be lost. Show the photos whole, with room around them.
            const whole = stretch < kept_side or stretch > 1.0 / kept_side;
            const cost = crop * crop * 60 + uneven * 0.35 + small + if (whole) unfilled else 0;
            if (!(cost < lowest)) continue;
            lowest = cost;
            const depth = if (whole) @min(1, stretch) else stretch;
            const scale = if (whole) @min(1, stretch) else 1;
            var at = if (whole) (across - total * depth - gaps) / 2 else 0;
            line = 0;
            const edge = (along - along * scale) / 2;
            var x = edge;
            for (0..count) |i| {
                if (placed[i] != line) {
                    at += thick[line] * depth + gap;
                    line = placed[i];
                    x = edge;
                }
                const length = thick[line] * (if (columns) 1 / ratios[i] else ratios[i]) * scale;
                frames[i] = if (columns)
                    .{ .x = at, .y = x, .width = thick[line] * depth, .height = length }
                else
                    .{ .x = x, .y = at, .width = length, .height = thick[line] * depth };
                x += length + gap;
            }
        }
    }
    // Fewer photos are only better if they fit much better.
    return lowest + (most - @as(f64, @floatFromInt(count))) * 0.09;
}

const Wall = extern struct { tile: f64, picture_width: f64, picture_height: f64, margin: f64, spacing: f64, columns: u32 };

// Picture sizes are in the same ratio as the saved picture.
const picture_ratio = 338.0 / 334.0;
const margin = 8;
const border = 8;
const between = 12;
const text = 41;

fn widest(available: f64, columns: u32) f64 {
    const n: f64 = @floatFromInt(columns);
    return (available - between * (n - 1)) / n;
}

export fn sg_wall_layout(count: usize, width: f64, height: f64) Wall {
    const available = @max(260, width - 2 * margin);
    const most_columns: u32 = @trunc((available + between) / (260 + between));
    var columns = most_columns;
    var tile = widest(available, columns);
    var found = false;
    // The largest tile that shows every project. Otherwise as many across as fit, and scroll.
    var c: u32 = @min(3, most_columns);
    while (c <= most_columns) : (c += 1) {
        const rows: f64 = @floatFromInt(std.math.divCeil(usize, @max(count, 1), c) catch unreachable);
        const wide = @min(460, widest(available, c), ((height - 2 * margin + between) / rows - between - text - 2 * border) * picture_ratio + 2 * border);
        if (wide < 260 or (found and wide <= tile + 0.5)) continue;
        found = true;
        columns = c;
        tile = wide;
    }
    tile = @floor(tile);
    const inside = tile - 2 * border;
    const n: f64 = @floatFromInt(columns);
    // What is left over goes to both sides. Less than a row starts at the left.
    const left = if (count < columns) margin else @floor((width - tile * n - between * (n - 1)) / 2);
    return .{
        .tile = tile,
        .picture_width = inside,
        .picture_height = @floor(inside / picture_ratio),
        .margin = @max(margin, left),
        .spacing = between,
        .columns = columns,
    };
}

export fn sg_wall_move(position: isize, count: usize, columns: u32, dx: i32, dy: i32) isize {
    if (count == 0) return -1;
    const last: isize = @intCast(count - 1);
    if (position < 0 or position > last) return 0;
    const c: isize = columns;
    if (dy == 0) return std.math.clamp(position + dx, 0, last);
    const next = position + dy * c;
    if (next < 0) return position;
    // Down from above a gap in the last row goes to its end.
    if (next > last) return if (@divTrunc(position, c) < @divTrunc(last, c)) last else position;
    return next;
}

export fn sg_wall_find(names: [*]const u8, length: usize, typed: [*]const u8, typed_length: usize) isize {
    if (typed_length == 0) return -1;
    var index: isize = 0;
    var all = std.mem.splitScalar(u8, names[0..length], 0);
    while (all.next()) |name| : (index += 1) {
        var start = true;
        for (name, 0..) |letter, i| {
            if (start and std.mem.startsWith(u8, name[i..], typed[0..typed_length])) return index;
            // Every byte of a letter outside ASCII is above 127.
            start = letter < 128 and !std.ascii.isAlphanumeric(letter);
        }
    }
    return -1;
}

const testing = std.testing;

test "a project's picture has a photo from every day, never a reject, and prefers picks" {
    var random = std.Random.DefaultPrng.init(139);
    const r = random.random();
    var photos: [400]Photo = undefined;
    for (0..300) |_| {
        const length = r.uintLessThan(usize, photos.len);
        const days = 1 + r.uintLessThan(u32, 14);
        for (photos[0..length], 0..) |*p, i| p.* = .{
            .family = if (i > 0 and r.uintLessThan(u8, 8) == 0) photos[i - 1].family else i,
            .rating = r.uintLessThan(u8, 6),
            .day = if (r.uintLessThan(u8, 20) == 0) 0 else 20260600 + r.uintLessThan(u32, days) + 1,
            .second = r.uintLessThan(u32, 86400),
            .flag = r.uintLessThan(u8, 3),
            .hidden = r.uintLessThan(u8, 5) == 0,
        };
        var slots: [most]usize = undefined;
        const wanted = 1 + r.uintLessThan(usize, most);
        const found: usize = @intCast(sg_mosaic_choose(&photos, length, wanted, false, &slots));
        try testing.expect(found <= wanted);
        var day_seen: [16]bool = @splat(false);
        var day_shown: [16]bool = @splat(false);
        var families: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer families.deinit(testing.allocator);
        for (photos[0..length]) |p| if (!p.hidden and p.flag != 2) {
            try families.put(testing.allocator, p.family, {});
        };
        try testing.expectEqual(@min(wanted, families.count()), found);
        // Which day a family stands on is up to its best version, so count days without copies.
        var plain = true;
        for (photos[0..length], 0..) |p, i| plain = plain and p.family == i;
        for (photos[0..length]) |p| if (!p.hidden and p.flag != 2) {
            day_seen[if (p.day == 0) 0 else p.day - 20260600] = true;
        };
        for (slots[0..found], 0..) |slot, i| {
            const p = photos[slot];
            try testing.expect(!p.hidden and p.flag != 2);
            day_shown[if (p.day == 0) 0 else p.day - 20260600] = true;
            for (slots[0..i]) |before| {
                const q = photos[before];
                try testing.expect(q.family != p.family);
                try testing.expect(p.day == 0 or (q.day != 0 and (q.day < p.day or (q.day == p.day and q.second <= p.second))));
            }
        }
        if (plain and std.mem.count(bool, &day_seen, &.{true}) <= found) try testing.expectEqual(day_seen, day_shown);
    }
    // One day of five frames: the pick, not the middle one or the one with more stars.
    var day: [5]Photo = undefined;
    for (&day, 0..) |*p, i| p.* = .{ .family = i, .day = 20260614, .second = @intCast(i) };
    var one: [1]usize = undefined;
    try testing.expect(sg_mosaic_choose(&day, 5, 1, false, &one) == 1 and one[0] == 2);
    day[4].edited = true;
    try testing.expect(sg_mosaic_choose(&day, 5, 1, false, &one) == 1 and one[0] == 4);
    day[1].rating = 5;
    try testing.expect(sg_mosaic_choose(&day, 5, 1, false, &one) == 1 and one[0] == 1);
    day[3].flag = 1;
    try testing.expect(sg_mosaic_choose(&day, 5, 1, false, &one) == 1 and one[0] == 3);
}

test "a burst counts as one photo and a repeated one makes way for another moment" {
    // Forty frames in ten seconds at noon, one an hour later, one in the evening.
    var photos: [42]Photo = undefined;
    for (&photos, 0..) |*p, i| p.* = .{ .family = i, .day = 20260614, .second = @intCast(43200 + i / 4) };
    photos[17].rating = 3;
    photos[40].second = 46800;
    photos[41].second = 68400;
    var slots: [most]usize = undefined;
    try testing.expectEqual(3, sg_mosaic_choose(&photos, 42, 9, true, &slots));
    try testing.expectEqualSlices(usize, &.{ 17, 40, 41 }, slots[0..3]);
    try testing.expectEqual(9, sg_mosaic_choose(&photos, 42, 9, false, &slots));
    photos[17].repeated = true;
    try testing.expectEqual(2, sg_mosaic_choose(&photos, 42, 9, true, &slots));

    var looks: [3]Look = undefined;
    for (&looks, 0..) |*look, k| for (&look.pixels, 0..) |*p, i| {
        // The second is the first, moved a little and brighter. The third is something else.
        p.* = if (k == 2) .{ 200, @intCast(i / 16 * 10), 20 } else .{ @intCast((i % 16 + k) * 10), 90 + @as(u8, @intCast(k)) * 4, 160 };
    };
    const three = [_]usize{ 0, 40, 41 };
    try testing.expectEqual(1, sg_mosaic_repeat(&photos, &three, &looks, 3));
    photos[40].flag = 1;
    try testing.expectEqual(0, sg_mosaic_repeat(&photos, &three, &looks, 3));
    std.mem.swap(Look, &looks[1], &looks[2]);
    try testing.expectEqual(-1, sg_mosaic_repeat(&photos, &three, &looks, 2));
}

test "photos in a project's picture never overlap, leave it or become strips" {
    const width = 338;
    const height = 334;
    const shapes = [_]f64{ 1.5, 1.5, 1.5, 2.0 / 3.0, 2.0 / 3.0, 4.0 / 3.0, 0.75, 1, 16.0 / 9.0, 9.0 / 16.0, 3 };
    var random = std.Random.DefaultPrng.init(9);
    const r = random.random();
    for (0..2000) |_| {
        const count = 1 + r.uintLessThan(usize, most);
        var ratios: [most]f64 = undefined;
        for (ratios[0..count]) |*ratio| ratio.* = shapes[r.uintLessThan(usize, shapes.len)];
        var f: [most]Frame = undefined;
        const cost = sg_mosaic_arrange(&ratios, count, width, height, 2, &f);
        try testing.expect(std.math.isFinite(cost));
        for (f[0..count], 0..) |a, i| {
            // A panorama is a strip by itself.
            try testing.expect(@min(a.width, a.height) > 0.1 * width or std.mem.indexOfScalar(f64, ratios[0..count], 3) != null);
            try testing.expect(a.x > -0.01 and a.y > -0.01 and a.x + a.width < width + 0.01 and a.y + a.height < height + 0.01);
            const kept = (a.width / a.height) / ratios[i];
            try testing.expect(kept > kept_side - 0.01 and kept < 1.0 / kept_side + 0.02);
            // With the gap between them.
            for (f[0..i]) |b| try testing.expect(a.x + a.width + 1.99 < b.x or b.x + b.width + 1.99 < a.x or
                a.y + a.height + 1.99 < b.y or b.y + b.height + 1.99 < a.y);
        }
    }
    // A new project has few photos. Up to four of the usual shapes fill the picture, except
    // one across with one upright. No crop of a third makes those two square.
    var f: [most]Frame = undefined;
    try testing.expect(std.math.isInf(sg_mosaic_arrange(&.{}, 0, width, height, 2, &f)));
    for (1..5) |count| for (0..std.math.pow(usize, 4, count)) |mix| {
        var ratios: [4]f64 = undefined;
        var across: usize = 0;
        for (ratios[0..count], 0..) |*ratio, i| {
            ratio.* = ([_]f64{ 1.5, 4.0 / 3.0, 0.75, 2.0 / 3.0 })[mix / std.math.pow(usize, 4, i) % 4];
            across += @intFromBool(ratio.* > 1);
        }
        const filled = sg_mosaic_arrange(&ratios, count, width, height, 2, &f) < unfilled;
        try testing.expectEqual(count != 2 or across != 1, filled);
        var area: f64 = 0;
        for (f[0..count]) |a| area += (a.width + 2) * (a.height + 2);
        if (filled) try testing.expectApproxEqAbs((width + 2) * (height + 2), area, 0.1);
    };
    // Three uprights: a tall one beside two.
    _ = sg_mosaic_arrange(&.{ 2.0 / 3.0, 2.0 / 3.0, 2.0 / 3.0 }, 3, width, height, 2, &f);
    const tall = if (f[0].height > f[2].height) f[0] else f[2];
    try testing.expect(@abs(tall.height - height) < 0.01 and @abs(f[1].height * 2 + 2 - height) < 0.01);
}

test "every project is on the screen, or five across at the usual size, and the arrows reach each one" {
    for ([_][2]f64{ .{ 1440, 828 }, .{ 1320, 758 }, .{ 820, 428 }, .{ 2560, 1300 } }) |size| {
        for (1..60) |count| {
            const w = sg_wall_layout(count, size[0], size[1]);
            const c: f64 = @floatFromInt(w.columns);
            try testing.expect(w.tile >= 260 and w.tile <= 460 and w.margin >= margin);
            const right = size[0] - w.margin - w.tile * c - w.spacing * (c - 1);
            try testing.expect(if (count < w.columns) w.margin == margin and right >= margin else @abs(right - w.margin) <= 1);
            const rows: f64 = @floatFromInt((count + w.columns - 1) / w.columns);
            const high = rows * (w.picture_height + text + 2 * border + between) - between + 2 * margin;
            try testing.expect(high <= size[1] or w.columns == @as(u32, @trunc((size[0] - 2 * margin + between) / (260 + between))));
            var at: isize = 0;
            for (1..count) |_| at = sg_wall_move(at, count, w.columns, 1, 0);
            try testing.expectEqual(@as(isize, @intCast(count - 1)), at);
            try testing.expectEqual(at, sg_wall_move(at, count, w.columns, 1, 0));
            for (0..count) |_| at = sg_wall_move(at, count, w.columns, 0, -1);
            try testing.expect(at >= 0 and at < w.columns);
            for (0..count) |_| at = sg_wall_move(at, count, w.columns, 0, 1);
            try testing.expectEqual((count - 1) / w.columns, @as(usize, @intCast(at)) / w.columns);
        }
    }
    try testing.expectEqual(4, sg_wall_layout(8, 1440, 828).columns);
    try testing.expectEqual(5, sg_wall_layout(40, 1440, 828).columns);
    try testing.expectEqual(3, sg_wall_layout(40, 820, 428).columns);
}

test "typing finds the first name with a word that starts like it" {
    const names = "lake mcdonald\x00going-to-the-sun road\x00zoë & sün\x00sunday lake";
    for ([_]struct { []const u8, isize }{
        .{ "la", 0 },     .{ "mc", 0 }, .{ "sun", 1 }, .{ "sun r", 1 }, .{ "sund", 3 },
        .{ "sün", 2 },
        .{ "onald", -1 },
        .{ "ë", -1 },
        .{ "", -1 },
    }) |c| try testing.expectEqual(c[1], sg_wall_find(names, names.len, c[0].ptr, c[0].len));
}

test "extra photos are none of those on show, the best first, and enough or none" {
    var random = std.Random.DefaultPrng.init(153);
    const r = random.random();
    var photos: [200]Photo = undefined;
    for (0..300) |round| {
        const length = r.uintLessThan(usize, if (round % 2 == 0) 20 else photos.len);
        for (photos[0..length], 0..) |*p, i| p.* = .{
            .family = if (i > 0 and r.uintLessThan(u8, 6) == 0) photos[i - 1].family else i,
            .rating = r.uintLessThan(u8, 6),
            .day = 20260601 + r.uintLessThan(u32, 3),
            .second = r.uintLessThan(u32, 3000),
            .flag = r.uintLessThan(u8, 3),
            .hidden = r.uintLessThan(u8, 5) == 0,
        };
        var shown: [most]usize = undefined;
        const m: usize = @intCast(sg_mosaic_choose(&photos, length, most, true, &shown));
        var slots: [most_extras]usize = undefined;
        const n: usize = @intCast(sg_mosaic_extras(&photos, length, &shown, m, &slots));
        try testing.expect(n == 0 or (n >= least_extras and n <= most_extras));
        for (slots[0..n], 0..) |slot, i| {
            const p = photos[slot];
            try testing.expect(!p.hidden and p.flag != 2);
            for (shown[0..m]) |s| try testing.expect(photos[s].family != p.family);
            for (slots[0..i]) |s| try testing.expect(photos[s].family != p.family and photos[s].worth() >= p.worth());
        }
    }
    // Everything else is from the moment on show. Better that than nothing.
    var burst: [8]Photo = undefined;
    for (&burst, 0..) |*p, i| p.* = .{ .family = i, .day = 20260614, .second = 100 };
    var slots: [most_extras]usize = undefined;
    try testing.expectEqual(7, sg_mosaic_extras(&burst, 8, &.{3}, 1, &slots));
    try testing.expectEqual(0, sg_mosaic_extras(&burst, 4, &.{3}, 1, &slots));
}

test "a photo turns up only in a frame of its shape, once at a time, and the largest frame stays" {
    var random = std.Random.DefaultPrng.init(1530);
    const r = random.random();
    for (0..2000) |round| {
        const count = 1 + r.uintLessThan(usize, most);
        const n = r.uintLessThan(usize, most_extras + 1);
        var shapes: [most]f64 = undefined;
        for (shapes[0..count]) |*v| v.* = if (r.boolean()) 1.5 else 2.0 / 3.0;
        var ratios: [most_extras]f64 = undefined;
        for (ratios[0..n]) |*v| v.* = if (r.uintLessThan(u8, 3) == 0) 2.0 / 3.0 else 1.5;
        var frames: [most]Frame = undefined;
        _ = sg_mosaic_arrange(&shapes, count, 338, 334, 2, &frames);
        var turns: [most_turns]Turn = undefined;
        const made = sg_mosaic_turns(&frames, count, &ratios, n, round, &turns);
        if (n < least_extras or count < 2) try testing.expectEqual(0, made);
        var on_show: [most]?usize = @splat(null);
        for (turns[0..made], 0..) |turn, i| {
            const f = frames[turn.frame];
            for (frames[0..count], 0..) |other, k| {
                if (k != turn.frame and other.width * other.height > f.width * f.height) break;
            } else for (frames[0..turn.frame]) |other| {
                if (other.width * other.height == f.width * f.height) break;
            } else return error.LargestFrameChanged;
            try testing.expect(turn.extra < n and (ratios[turn.extra] < 1) == (f.width < f.height));
            try testing.expect(i == 0 or turns[i - 1].frame != turn.frame);
            for (on_show) |v| try testing.expect(v != turn.extra);
            on_show[turn.frame] = turn.extra;
        }
        // Nothing stands in the way: all twelve, and every photo once first.
        const wide = for (ratios[0..n]) |v| {
            if (v < 1) break false;
        } else for (frames[0..count]) |f| {
            if (f.width < f.height) break false;
        } else true;
        if (wide and count > 2 and n > count) {
            try testing.expectEqual(most_turns, made);
            for (turns[0..n], 0..) |turn, i| for (turns[0..i]) |t| try testing.expect(t.extra != turn.extra);
        }
    }
}
