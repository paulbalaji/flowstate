const std = @import("std");

// EXIF time has no implicit zone. Interpret it as a camera wall clock with
// 86400 seconds per day, independent of host time zone and DST.
const day_seconds = 86400;
const Timestamp = [19]u8;
const Action = enum(i32) { skip = 0, restore = 1, shift = 2 };
const Result = extern struct {
    action: Action = .skip,
    timestamp: Timestamp = @splat(0),
};

fn number(bytes: []const u8) ?u32 {
    var value: u32 = 0;
    for (bytes) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

// Match the Gregorian calendar used by the previous Foundation formatter.
// The Julian calendar runs through 1582-10-04, followed by 1582-10-15.
fn yearStart(year: u32) u32 {
    const prior = year - 1;
    const julian = 365 * prior + prior / 4;
    if (year <= 1582) return julian;
    const skipped_leaps = (prior / 100 - prior / 400) - (1582 / 100 - 1582 / 400);
    return julian - 10 - skipped_leaps;
}

fn monthDays(year: u32, month: u32) u32 {
    const leap = year % 4 == 0 and (year <= 1582 or year % 100 != 0 or year % 400 == 0);
    return switch (month) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        10 => if (year == 1582) 21 else 31,
        else => 31,
    };
}

pub fn parse(text: []const u8) ?i64 {
    if (text.len != 19 or text[4] != ':' or text[7] != ':' or text[10] != ' ' or text[13] != ':' or text[16] != ':') return null;
    const year = number(text[0..4]) orelse return null;
    const month = number(text[5..7]) orelse return null;
    var day = number(text[8..10]) orelse return null;
    const hour = number(text[11..13]) orelse return null;
    const minute = number(text[14..16]) orelse return null;
    const second = number(text[17..19]) orelse return null;
    if (year == 0 or month < 1 or month > 12 or hour >= 24 or minute >= 60 or second >= 60) return null;
    if (year == 1582 and month == 10 and day >= 5) {
        if (day < 15) return null;
        day -= 10;
    }
    if (day < 1 or day > monthDays(year, month)) return null;
    var days: i64 = yearStart(year) + day - 1;
    for (1..month) |m| days += monthDays(year, @intCast(m));
    return days * day_seconds + hour * 3600 + minute * 60 + second;
}

fn format(seconds: i64) ?Timestamp {
    if (seconds < 0 or seconds >= @as(i64, yearStart(10000)) * day_seconds) return null;
    const days: u32 = @intCast(@divTrunc(seconds, day_seconds));
    const clock: u32 = @intCast(@rem(seconds, day_seconds));
    var year: u32 = 1;
    var upper: u32 = 10000;
    while (year + 1 < upper) {
        const middle = (year + upper) / 2;
        if (yearStart(middle) <= days) year = middle else upper = middle;
    }
    var month: u32 = 1;
    var day = days - yearStart(year) + 1;
    while (day > monthDays(year, month)) : (month += 1) day -= monthDays(year, month);
    if (year == 1582 and month == 10 and day >= 5) day += 10;
    var bytes: Timestamp = undefined;
    _ = std.fmt.bufPrint(&bytes, "{d:0>4}:{d:0>2}:{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        year, month, day, clock / 3600, clock / 60 % 60, clock % 60,
    }) catch return null;
    return bytes;
}

pub export fn sg_capture_valid(text: ?[*]const u8, len: usize) bool {
    return len == 19 and parse((text orelse return false)[0..19]) != null;
}

// ImageIO drops OffsetTimeOriginal on camera RAWs. Read the primary EXIF
// directory in the verified source, never a timestamp from a preview.
const tiff = @import("dng_warp.zig");
const RawTime = extern struct {
    original: ?[*:0]const u8 = null,
    digitised: ?[*:0]const u8 = null,
    offset: ?[*:0]const u8 = null,
    digitised_offset: ?[*:0]const u8 = null,
    fraction: ?[*:0]const u8 = null,
    digitised_fraction: ?[*:0]const u8 = null,
};

fn ascii(exif: tiff.Ifd, tag: u16) ?[*:0]const u8 {
    const row = exif.find(tag) orelse return null;
    const count = tiff.word(row[4..], exif.order);
    if (count < 2 or count > 32) return null;
    const bytes = exif.read(tag, 2, count) catch return null;
    if (bytes[count - 1] != 0) return null;
    for (bytes[0 .. count - 1]) |c| if (!std.ascii.isPrint(c)) return null;
    return bytes[0 .. count - 1 :0].ptr;
}

const Camera = struct {
    root: tiff.Ifd,
    exif: tiff.Ifd,

    fn read(file: []const u8) !Camera {
        if (file.len >= 12 and std.mem.eql(u8, file[4..12], "ftypcrx ")) {
            const boxes = try @import("r6_container.zig").parse(file);
            return .{ .root = try tiff.Ifd.root(boxes.cmt1), .exif = try tiff.Ifd.root(boxes.cmt2) };
        }
        const data = if (std.mem.startsWith(u8, file, "FUJIFILMCCD-RAW ")) try rafExif(file) else file;
        const root = try tiff.Ifd.root(data);
        const offset = tiff.word(try root.read(34665, 4, 1), root.order);
        return .{ .root = root, .exif = try tiff.Ifd.init(data, root.order, offset) };
    }

    // RAF keeps its primary EXIF in the first APP1 segment of its JPEG.
    // Bound every TIFF pointer by APP1, not by the length of the RAW.
    fn rafExif(file: []const u8) ![]const u8 {
        if (file.len < 108) return error.InvalidHeader;
        var end: usize = 108;
        for ([_]usize{ 84, 92, 100 }) |p| {
            const offset = tiff.word(file[p..], .big);
            const length = tiff.word(file[p + 4 ..], .big);
            if (offset < end or length == 0) return error.InvalidOffset;
            _ = try tiff.region(file, offset, length);
            end = @as(usize, offset) + length;
        }
        const jpeg = try tiff.region(file, tiff.word(file[84..], .big), tiff.word(file[88..], .big));
        if (jpeg.len < 12 or !std.mem.startsWith(u8, jpeg, "\xff\xd8\xff\xe1") or
            !std.mem.eql(u8, jpeg[6..12], "Exif\x00\x00")) return error.InvalidHeader;
        const limit = 4 + @as(usize, tiff.short(jpeg[4..], .big));
        if (limit < 12 or limit > jpeg.len) return error.InvalidOffset;
        return jpeg[12..limit];
    }
};

pub export fn sg_capture_ranges(data: ?[*]const u8, len: usize, original: ?[*]const u8, original_len: usize, offsets: ?*[8]Field) usize {
    if (original_len != 19) return 0;
    const source = (original orelse return 0)[0..19];
    if (parse(source) == null) return 0;
    const file = (data orelse return 0)[0..len];
    const camera = Camera.read(file) catch return 0;
    const date = ascii(camera.exif, 0x9003) orelse return 0;
    if (!std.mem.eql(u8, std.mem.span(date), source)) return 0;
    var fields = ClockFields{ .offsets = offsets orelse return 0, .original = source, .file = file };
    fields.collect(camera.root) catch return 0;
    if (camera.exif.data.ptr != camera.root.data.ptr) fields.collect(camera.exif) catch return 0;
    if (camera.root.data.ptr == file.ptr and !fields.picture) return 0;
    std.mem.sort(Field, fields.offsets[0..fields.count], {}, Field.earlier);
    return fields.count;
}

// The project already holds a hash of every original byte. Save one common
// wall clock and its sorted offsets, never a second picture fingerprint.
const Proof = [19 + 8 * 4]u8;

pub export fn sg_capture_proof(data: ?[*]const u8, len: usize, out: ?*Proof) usize {
    const bytes = out orelse return 0;
    const time = sg_capture_raw_time(data, len).original orelse return 0;
    var fields: [8]Field = undefined;
    const n = sg_capture_ranges(data, len, time, std.mem.len(time), &fields);
    if (n == 0 or len > std.math.maxInt(u32)) return 0;
    bytes[0..19].* = fields[0].old;
    for (fields[0..n], 0..) |field, i| {
        std.mem.writeInt(u32, bytes[19 + i * 4 ..][0..4], @intCast(field.offset), .little);
    }
    return 19 + n * 4;
}

// Only a disposable, owned buffer may be passed here. Include torn dates:
// validate the restored file, then require the caller to hash it in full.
// A saved offset is never authority to ignore bytes at that position.
pub export fn sg_capture_restore_clock(scratch: ?[*]u8, len: usize, proof: ?[*]const u8, size: usize) bool {
    if (size < 23 or size > @sizeOf(Proof) or (size - 19) % 4 != 0) return false;
    const saved = (proof orelse return false)[0..size];
    const bytes = (scratch orelse return false)[0..len];
    var i: usize = 19;
    while (i < size) : (i += 4) {
        const offset = tiff.word(saved[i..], .little);
        if (offset > len or len - offset < 20) return false;
        @memcpy(bytes[offset..][0..19], saved[0..19]);
    }
    var expected: Proof = undefined;
    return sg_capture_proof(bytes.ptr, len, &expected) == size and std.mem.eql(u8, expected[0..size], saved);
}

const Field = extern struct {
    offset: usize,
    old: Timestamp,

    fn earlier(_: void, a: Field, b: Field) bool {
        return a.offset < b.offset;
    }
};

// The caller reads exactly len bytes back from the unpublished file and
// checks EOF. Prove every other byte, including the terminators, survived.
pub export fn sg_capture_verified(source: ?[*]const u8, copy: ?[*]const u8, len: usize, fields: ?[*]const Field, count: usize, target: ?[*]const u8, target_len: usize) bool {
    if (count == 0 or count > 8 or target_len != 19) return false;
    const original = (source orelse return false)[0..len];
    const result = (copy orelse return false)[0..len];
    const time = (target orelse return false)[0..19];
    if (parse(time) == null) return false;
    var start: usize = 0;
    for ((fields orelse return false)[0..count]) |field| {
        const p = field.offset;
        if (p < start or p > len or len - p < 20) return false;
        if (!std.mem.eql(u8, original[start..p], result[start..p]) or
            !std.mem.eql(u8, original[p..][0..19], &field.old) or
            !std.mem.eql(u8, result[p..][0..19], time)) return false;
        start = p + 19;
    }
    if (!std.mem.eql(u8, original[start..], result[start..])) return false;
    const date = sg_capture_raw_time(result.ptr, len).original orelse return false;
    return std.mem.eql(u8, std.mem.span(date), time);
}

// Each offset belongs to one ASCII value. A second reference to those bytes,
// even as another date, makes the file unsafe to patch.
const ClockFields = struct {
    offsets: *[8]Field,
    picture: bool = false,
    count: usize = 0,
    original: []const u8,
    file: []const u8,

    fn check(self: ClockFields, bytes: []const u8) !void {
        const start = @intFromPtr(bytes.ptr) - @intFromPtr(self.file.ptr);
        for (self.offsets[0..self.count]) |field| {
            if (start < field.offset + 20 and start + bytes.len > field.offset) return error.Overlap;
        }
    }

    fn collect(self: *ClockFields, root: tiff.Ifd) !void {
        const data = root.data;
        const order = root.order;
        var dirs: [32]tiff.Ifd = undefined;
        dirs[0] = root;
        var used: usize = 1;
        var i: usize = 0;
        while (i < used) : (i += 1) {
            const dir = dirs[i];
            for (dirs[0..i]) |prior| if (prior.offset == dir.offset) return error.Cycle;
            for ([_]u16{ 306, 0x9003, 0x9004 }) |tag| {
                if (dir.find(tag) == null) continue;
                const date = try dir.read(tag, 2, 20);
                if (date[19] != 0) return error.InvalidDate;
                // A later conversion or modification is not a camera clock.
                if (!std.mem.eql(u8, date[0..19], self.original)) continue;
                if (self.count == self.offsets.len) return error.TooManyDates;
                try self.check(date);
                self.offsets[self.count] = .{ .offset = @intFromPtr(date.ptr) - @intFromPtr(self.file.ptr), .old = date[0..19].* };
                self.count += 1;
            }
            for ([_]u16{ 330, 34665, 34853, 40965 }) |tag| {
                const row = dir.find(tag) orelse continue;
                const count = tiff.word(row[4..], order);
                if (count == 0 or (tag != 330 and count != 1) or count > dirs.len - used) return error.InvalidDirectory;
                const offsets = try dir.read(tag, 4, count);
                for (0..count) |j| {
                    const p = tiff.word(offsets[4 * j ..], order);
                    dirs[used] = if (tag == 34853) try tiff.Ifd.gps(data, order, p) else try tiff.Ifd.init(data, order, p);
                    used += 1;
                }
            }
            const next = tiff.word(data[dir.offset + 2 + dir.rows.len * 12 ..], order);
            if (next != 0) {
                if (used == dirs.len) return error.InvalidDirectory;
                dirs[used] = try tiff.Ifd.init(data, order, next);
                used += 1;
            }
        }

        // Inspect all referenced spans after finding the last clock, including
        // thumbnails, opaque maker notes, strips and tiles in sibling IFDs.
        for (dirs[0..used]) |dir| {
            try self.check(data[dir.offset..][0 .. 6 + dir.rows.len * 12]);
            for (dir.rows) |*row| {
                const tag = tiff.short(row, order);
                const width: usize = switch (tiff.short(row[2..], order)) {
                    1, 2, 6, 7 => 1,
                    3, 8 => 2,
                    4, 9, 11 => 4,
                    5, 10, 12 => 8,
                    else => return error.InvalidType,
                };
                const size = width * tiff.word(row[4..], order);
                if (size <= 4) continue;
                const span = try tiff.region(data, tiff.word(row[8..], order), size);
                if ((tag == 306 or tag == 0x9003 or tag == 0x9004) and std.mem.eql(u8, span[0..19], self.original)) continue;
                try self.check(span);
            }
            for ([_][2]u16{ .{ 273, 279 }, .{ 324, 325 }, .{ 513, 514 } }) |tags| {
                if (dir.find(tags[0]) == null and dir.find(tags[1]) == null) continue;
                const starts = try Numbers.read(dir, tags[0]);
                const lengths = try Numbers.read(dir, tags[1]);
                if (starts.count != lengths.count) return error.InvalidDirectory;
                for (0..starts.count) |j| {
                    const start = starts.at(j);
                    const len = lengths.at(j);
                    if (start == 0 and len == 0) continue; // unused NEF preview
                    if (len == 0) return error.InvalidDirectory;
                    try self.check(try tiff.region(data, start, len));
                    if (tags[0] != 513) self.picture = true;
                }
            }
        }
    }

    const Numbers = struct {
        data: []const u8,
        count: usize,
        order: std.lang.Endian,

        fn read(dir: tiff.Ifd, tag: u16) !Numbers {
            const row = dir.find(tag) orelse return error.MissingTag;
            const count = tiff.word(row[4..], dir.order);
            if (count == 0 or count > 65536) return error.InvalidDirectory;
            const data = switch (tiff.short(row[2..], dir.order)) {
                3 => try dir.read(tag, 3, count),
                4 => try dir.read(tag, 4, count),
                else => return error.InvalidType,
            };
            return .{ .data = data, .count = count, .order = dir.order };
        }

        fn at(self: Numbers, i: usize) usize {
            if (self.data.len == self.count * 2) return tiff.short(self.data[2 * i ..], self.order);
            return tiff.word(self.data[4 * i ..], self.order);
        }
    };
};

pub export fn sg_capture_raw_time(data: ?[*]const u8, len: usize) RawTime {
    const exif = (Camera.read((data orelse return .{})[0..len]) catch return .{}).exif;
    return .{
        .original = ascii(exif, 0x9003),
        .digitised = ascii(exif, 0x9004),
        .offset = ascii(exif, 0x9011),
        .digitised_offset = ascii(exif, 0x9012),
        .fraction = ascii(exif, 0x9291),
        .digitised_fraction = ascii(exif, 0x9292),
    };
}

pub export fn sg_capture_align(reference: ?[*]const u8, reference_len: usize, target: ?[*]const u8, target_len: usize, seconds: ?*i64) bool {
    const out = seconds orelse return false;
    if (reference_len != 19 or target_len != 19) return false;
    const start = parse((reference orelse return false)[0..19]) orelse return false;
    const end = parse((target orelse return false)[0..19]) orelse return false;
    out.* = end - start;
    return true;
}

const ClockPair = extern struct {
    target: usize,
    reference: usize,
    target_body: usize,
    reference_body: usize,
    seconds: i64,

    fn earlier(_: void, a: ClockPair, b: ClockPair) bool {
        return a.seconds < b.seconds;
    }
};

const Suggestion = extern struct { seconds: i64, support: usize, residual: i64 };

// Evidence comes from manually marked events. An original may only support
// one event, even if it appears under several paths or as a virtual copy.
pub export fn sg_capture_suggest(input: ?[*]ClockPair, count: usize, result: ?*Suggestion) bool {
    const out = result orelse return false;
    if (count < 2) return false;
    const pairs = (input orelse return false)[0..count];
    const first = pairs[0];
    if (first.target_body == 0 or first.reference_body == 0 or first.target_body == first.reference_body) return false;
    const limit = @as(i64, yearStart(10000)) * day_seconds;
    var used: usize = 0;
    next: for (pairs) |pair| {
        if (pair.target == 0 or pair.reference == 0 or pair.target == pair.reference or
            pair.target_body != first.target_body or pair.reference_body != first.reference_body or
            pair.seconds <= -limit or pair.seconds >= limit) return false;
        for (pairs[0..used]) |prior| {
            if (pair.target == prior.target and pair.reference == prior.reference and pair.seconds == prior.seconds) continue :next;
            if (pair.target == prior.target or pair.reference == prior.reference or
                pair.target == prior.reference or pair.reference == prior.target) return false;
        }
        pairs[used] = pair;
        used += 1;
    }
    if (used < 2) return false;

    // Check the longest window ending at each offset. Equal-sized windows
    // (including overlapping ones) cannot decide between candidate shifts.
    std.mem.sortUnstable(ClockPair, pairs[0..used], {}, ClockPair.earlier);
    var best: []const ClockPair = &.{};
    var tied = false;
    var start: usize = 0;
    for (pairs[0..used], 0..) |pair, end| {
        while (pair.seconds - pairs[start].seconds > 8) start += 1;
        const window = pairs[start .. end + 1];
        if (window.len > best.len) {
            best = window;
            tied = false;
        } else if (window.len == best.len) tied = true;
    }
    if (tied or best.len < 2) return false;
    const sum = best[(best.len - 1) / 2].seconds + best[best.len / 2].seconds;
    const median = @divFloor(sum + 1, 2); // Half-seconds round towards the later time.
    out.* = .{
        .seconds = median,
        .support = best.len,
        .residual = @max(median - best[0].seconds, best[best.len - 1].seconds - median),
    };
    return true;
}

pub export fn sg_capture_adjust(original: ?[*]const u8, original_len: usize, displayed: ?[*]const u8, displayed_len: usize, reset: bool, seconds: i64) Result {
    const source = if (original_len == 0) "" else (original orelse return .{})[0..original_len];
    const current = if (displayed_len == 0) "" else (displayed orelse return .{})[0..displayed_len];
    if (reset) {
        return if (std.mem.eql(u8, source, current)) .{} else .{ .action = .restore };
    }
    if (seconds == 0) return .{};
    const start = parse(current) orelse return .{};
    const shifted = format(std.math.add(i64, start, seconds) catch return .{}) orelse return .{};
    if (std.mem.eql(u8, source, &shifted)) return .{ .action = .restore };
    return .{ .action = .shift, .timestamp = shifted };
}

fn event(index: usize, seconds: i64) ClockPair {
    return .{ .target = index, .reference = index + 100, .target_body = 1, .reference_body = 2, .seconds = seconds };
}

test "unique eight-second group excludes outliers and duplicate votes" {
    var pairs = [_]ClockPair{ event(1, -1800), event(2, -1808), event(3, 42), event(4, -1804), event(1, -1800) };
    var result: Suggestion = undefined;
    try std.testing.expect(sg_capture_suggest(&pairs, pairs.len, &result));
    try std.testing.expectEqual(Suggestion{ .seconds = -1804, .support = 3, .residual = 4 }, result);
    var even = [_]ClockPair{ event(1, -5), event(2, -2) };
    try std.testing.expect(sg_capture_suggest(&even, even.len, &result));
    try std.testing.expectEqual(Suggestion{ .seconds = -3, .support = 2, .residual = 2 }, result);
}

test "clock suggestions abstain on overlapping ties, conflicting evidence and malformed spans" {
    const sentinel = Suggestion{ .seconds = 9, .support = 3, .residual = 2 };
    var out = sentinel;
    var overlap = [_]ClockPair{ event(1, 0), event(2, 8), event(3, 9) };
    try std.testing.expect(!sg_capture_suggest(&overlap, overlap.len, &out));
    var tied = [_]ClockPair{ event(1, 0), event(2, 0), event(3, 9), event(4, 9) };
    try std.testing.expect(!sg_capture_suggest(&tied, tied.len, &out));
    var conflict = [_]ClockPair{ event(1, 0), event(2, 4), event(1, 5) };
    try std.testing.expect(!sg_capture_suggest(&conflict, conflict.len, &out));
    conflict[2] = event(3, std.math.minInt(i64));
    try std.testing.expect(!sg_capture_suggest(&conflict, conflict.len, &out));
    try std.testing.expect(!sg_capture_suggest(&conflict, 1, &out));
    try std.testing.expect(!sg_capture_suggest(null, 2, &out));
    try std.testing.expect(!sg_capture_suggest(&conflict, 2, null));
    try std.testing.expectEqual(sentinel, out);
}

test "camera clock round trips across every year and leap century" {
    for (1..10000) |y| {
        const year: u32 = @intCast(y);
        var day = yearStart(year);
        for (1..13) |m| {
            day += monthDays(year, @intCast(m));
            const t = @as(i64, day) * day_seconds - 1;
            const text = format(t).?;
            try std.testing.expectEqual(t, parse(&text).?);
        }
        try std.testing.expectEqual(yearStart(year + 1), day);
    }
    try std.testing.expect(parse("1900:02:29 11:22:33") == null);
    try std.testing.expect(parse("2000:02:29 11:22:33") != null);
    try std.testing.expect(parse("1582:10:05 00:00:00") == null);
    try std.testing.expectEqual(@as(i64, 1), parse("1582:10:15 00:00:00").? - parse("1582:10:04 23:59:59").?);
}

test "invalid spans and impossible camera clocks are never normalised" {
    const valid = "2024:03:01 00:00:00";
    var difference: i64 = 17;
    try std.testing.expect(!sg_capture_align(null, 19, valid, 19, &difference));
    try std.testing.expect(!sg_capture_align(valid, 19, valid, 19, null));
    try std.testing.expectEqual(Action.skip, sg_capture_adjust(valid, 19, null, 19, false, 1).action);
    try std.testing.expectEqual(Action.skip, sg_capture_adjust(null, 0, null, 0, true, 0).action);
    for ([_][]const u8{
        "",                    "0000:01:01 00:00:00", "2024:00:01 00:00:00", "2024:13:01 00:00:00",
        "2024:01:00 00:00:00", "2024:04:31 00:00:00", "2024:05:01 24:00:00", "2024:05:01 00:60:00",
        "2024:05:01 00:00:60", "2024-05-01 07:00:00", "2024:05:01 00:00:0x", "2024:05:01 00:00:00Z",
    }) |bad| {
        try std.testing.expect(!sg_capture_align(valid, 19, bad.ptr, bad.len, &difference));
        try std.testing.expectEqual(Action.skip, sg_capture_adjust(valid, 19, bad.ptr, bad.len, false, 1).action);
    }
    try std.testing.expectEqual(@as(i64, 17), difference);
}

test "offsets never overflow or leave the four-digit EXIF year range" {
    const min = "0001:01:01 00:00:00";
    const max = "9999:12:31 23:59:59";
    try std.testing.expectEqual(Action.skip, sg_capture_adjust(min, 19, min, 19, false, -1).action);
    try std.testing.expectEqual(Action.skip, sg_capture_adjust(max, 19, max, 19, false, 1).action);
    try std.testing.expectEqual(Action.skip, sg_capture_adjust(max, 19, max, 19, false, std.math.maxInt(i64)).action);
    try std.testing.expectEqual(Action.skip, sg_capture_adjust(min, 19, min, 19, false, std.math.minInt(i64)).action);
}

test "aligned shifts preserve elapsed seconds and reset to the original" {
    const a = "2024:03:01 00:00:00";
    const b = "2024:02:29 23:59:59";
    var diff: i64 = 0;
    try std.testing.expect(sg_capture_align(a, 19, b, 19, &diff));
    try std.testing.expectEqual(@as(i64, -1), diff);
    const edit = sg_capture_adjust(a, 19, a, 19, false, diff);
    try std.testing.expectEqual(Action.shift, edit.action);
    try std.testing.expectEqualStrings(b, &edit.timestamp);
    try std.testing.expectEqual(Action.restore, sg_capture_adjust(a, 19, b, 19, false, 1).action);
    try std.testing.expectEqual(Action.restore, sg_capture_adjust(a, 19, b, 19, true, 0).action);
    try std.testing.expectEqual(Action.skip, sg_capture_adjust(a, 19, a, 19, true, 0).action);
    try std.testing.expectEqual(Action.skip, sg_capture_adjust(a, 19, b, 19, false, 0).action);
}

test "RAW copy changes matching clocks only, preserving the modification date and picture" {
    const camera = "2024:02:29 23:59:59";
    const source = "II*\x00\x08\x00\x00\x00" ++
        "\x04\x00" ++
        "\x11\x01\x04\x00\x01\x00\x00\x00\x98\x00\x00\x00" ++
        "\x17\x01\x04\x00\x01\x00\x00\x00\x14\x00\x00\x00" ++
        "\x32\x01\x02\x00\x14\x00\x00\x00\x5c\x00\x00\x00" ++
        "\x69\x87\x04\x00\x01\x00\x00\x00\x3e\x00\x00\x00" ++
        "\x00\x00\x00\x00" ++
        "\x02\x00" ++
        "\x03\x90\x02\x00\x14\x00\x00\x00\x70\x00\x00\x00" ++
        "\x04\x90\x02\x00\x14\x00\x00\x00\x84\x00\x00\x00" ++
        "\x00\x00\x00\x00" ++
        "2024:03:02 04:05:06\x00" ++ camera ++ "\x00" ++ camera ++ "\x00" ++ camera ++ "\x00";
    var offsets: [8]Field = undefined;
    const count = sg_capture_ranges(source, source.len, camera, camera.len, &offsets);
    try std.testing.expectEqual(2, count);
    try std.testing.expectEqual(112, offsets[0].offset);
    try std.testing.expectEqual(132, offsets[1].offset);
    try std.testing.expectEqualStrings(camera, &offsets[0].old);
    var copy = source.*;
    for (offsets[0..count]) |field| @memcpy(copy[field.offset..][0..19], "2024:03:01 00:00:00");
    try std.testing.expectEqualStrings("2024:03:01 00:00:00", std.mem.span(sg_capture_raw_time(&copy, copy.len).original.?));
    const target = "2024:03:01 00:00:00";
    try std.testing.expect(sg_capture_verified(source, &copy, copy.len, &offsets, count, target, target.len));
    for ([_]usize{ 0, 93, 112, 132, 152, copy.len - 1 }) |i| {
        copy[i] ^= 1;
        try std.testing.expect(!sg_capture_verified(source, &copy, copy.len, &offsets, count, target, target.len));
        copy[i] ^= 1;
    }
    var proof: Proof = undefined;
    const n = sg_capture_proof(source, source.len, &proof);
    try std.testing.expectEqual(27, n);
    var torn = copy;
    torn[112] = 0;
    try std.testing.expect(sg_capture_restore_clock(&torn, torn.len, &proof, n));
    try std.testing.expectEqualSlices(u8, source, &torn);
    for ([_]u32{ 0, 8, 132, 152, 0xffffffff }) |offset| {
        var forged = proof;
        std.mem.writeInt(u32, forged[19..23], offset, .little);
        torn = copy;
        try std.testing.expect(!sg_capture_restore_clock(&torn, torn.len, &forged, n));
    }
    try std.testing.expectEqual(0, sg_capture_ranges(&copy, copy.len, camera, camera.len, &offsets));
    for (0..source.len) |end| try std.testing.expectEqual(0, sg_capture_ranges(source, end, camera, camera.len, &offsets));
    for ([_]struct { usize, u8 }{
        .{ 18, 112 }, // strip points to a date
        .{ 72, 152 }, // date points to a strip
        .{ 84, 112 }, // two tags share the same bytes
        .{ 58, 8 }, // cyclic directory
        .{ 54, 8 }, // EXIF aliases IFD0
        .{ 66, 7 }, // undefined instead of ASCII
        .{ 131, 1 }, // missing terminator
    }) |fault| {
        var bad = source.*;
        bad[fault[0]] = fault[1];
        try std.testing.expectEqual(0, sg_capture_ranges(&bad, bad.len, camera, camera.len, &offsets));
    }
}
