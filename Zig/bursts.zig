const std = @import("std");
const capture = @import("capture.zig");
const Span = @import("model.zig").Span;
const alloc = std.heap.c_allocator;

// The last shot given out in each stack. Several bursts can join the same one.
const Last = std.AutoHashMapUnmanaged([16]u8, u32);

const Frame = extern struct {
    source: Span,
    stem: Span,
    date: Span,
    fraction: Span,
    slot: usize,
    kind: u8,
    // Where the photo is stacked already. A zero rank means loose.
    stack: [16]u8,
    rank: u32,
    last: u32,
    fresh: bool,
    time: i64,
    group: usize,
    shot: usize,
};

const Order = struct {
    bytes: [*]const u8,
    fn less(o: Order, a: Frame, b: Frame) bool {
        const source = std.mem.order(u8, a.source.read(o.bytes), b.source.read(o.bytes));
        if (source != .eq) return source == .lt;
        if (a.time != b.time) return a.time < b.time;
        return std.mem.lessThan(u8, a.stem.read(o.bytes), b.stem.read(o.bytes));
    }
};

fn timestamp(date: []const u8, fraction: []const u8) i64 {
    const seconds = capture.parse(date) orelse return -1;
    var us: i64 = 0;
    var place: i64 = 100000;
    for (fraction) |digit| {
        if (!std.ascii.isDigit(digit)) return -1;
        us += place * (digit - '0');
        place = @divTrunc(place, 10);
    }
    return seconds * 1000000 + us;
}

// Only a run with a loose fresh frame is worth a suggestion. If part of it is stacked already, the rest
// joins behind that stack's last shot, so its top and order stay. Two stacks in one run were made on purpose.
fn suggest(run: []Frame, group: usize, given: *Last) void {
    var fresh = false;
    var stacked: ?Frame = null;
    for (run) |f| {
        if (f.rank == 0) {
            fresh = fresh or f.fresh;
        } else if (stacked) |s| {
            if (!std.mem.eql(u8, &s.stack, &f.stack)) return;
        } else stacked = f;
    }
    if (!fresh) return;
    if (stacked) |s| {
        const last = given.getOrPutValue(alloc, s.stack, s.last) catch @panic("out of memory");
        var i: usize = 0;
        while (i < run.len) {
            const shot = run[i].shot;
            var end = i;
            var rank: u32 = 0;
            while (end < run.len and run[end].shot == shot) : (end += 1) rank = @max(rank, run[end].rank);
            if (rank == 0) {
                last.value_ptr.* += 1;
                rank = last.value_ptr.*;
            }
            for (run[i..end]) |*f| f.shot = rank;
            i = end;
        }
    }
    for (run) |*f| f.group = group;
}

// A zero group means no suggestion. Manual grouping uses the same pairing
// rules but accepts any dates, including frames with no timestamps.
export fn sg_bursts(bytes: [*]const u8, rows: [*]Frame, count: usize, manual: bool) void {
    const frames = rows[0..count];
    for (frames) |*f| {
        f.time = timestamp(f.date.read(bytes), f.fraction.read(bytes));
        f.group = 0;
    }
    std.mem.sort(Frame, frames, Order{ .bytes = bytes }, Order.less);
    var given: Last = .empty;
    defer given.deinit(alloc);
    var i: usize = 0;
    var start: usize = 0;
    var shots: usize = 0;
    while (i < count) {
        const first = frames[i];
        var end = i + 1;
        while (end < count and frames[end].time == first.time and
            std.mem.eql(u8, first.source.read(bytes), frames[end].source.read(bytes)) and
            (!manual or std.mem.eql(u8, first.stem.read(bytes), frames[end].stem.read(bytes)))) end += 1;
        const pair = end == i + 2 and first.time >= 0 and first.source.length != 0 and
            (first.fraction.length == 0) == (frames[i + 1].fraction.length == 0) and
            ((first.kind == 1 and frames[i + 1].kind == 2) or (first.kind == 2 and frames[i + 1].kind == 1)) and
            std.mem.eql(u8, first.stem.read(bytes), frames[i + 1].stem.read(bytes));
        if (!manual) {
            const valid = first.source.length != 0 and first.time >= 0 and first.fraction.length > 0 and (end == i + 1 or pair);
            if (!valid or (shots > 0 and (!std.mem.eql(u8, first.source.read(bytes), frames[i - 1].source.read(bytes)) or
                first.time - frames[i - 1].time > 350000)))
            {
                if (shots >= 3) suggest(frames[start..i], start + 1, &given);
                start = i;
                shots = 0;
            }
            if (!valid) {
                i = end;
                start = end;
                continue;
            }
        }
        for (frames[i..end], 0..) |*f, j| {
            if (j == 0 or !pair) shots += 1;
            f.shot = shots;
        }
        i = end;
    }
    if (manual) {
        if (shots >= 2) for (frames) |*f| {
            f.group = 1;
        };
    } else if (shots >= 3) suggest(frames[start..], start + 1, &given);
}

test "a later import joins the stack its burst is in, and only new frames cause a suggestion" {
    const times = "2026:02:01 10:00:000123456789abcdefgh";
    const Shot = struct { digit: u32, kind: u8 = 1, stack: u8 = 0, rank: u32 = 0, fresh: bool = false };
    const Case = struct { shots: []const Shot, groups: []const bool, ranks: []const usize };
    for ([_]Case{
        // A stack with a chosen top, then two later frames.
        .{ .shots = &.{ .{ .digit = 0, .stack = 1, .rank = 2 }, .{ .digit = 1, .stack = 1, .rank = 3 }, .{ .digit = 2, .stack = 1, .rank = 1 }, .{ .digit = 3, .fresh = true }, .{ .digit = 4, .fresh = true } }, .groups = &.{ true, true, true, true, true }, .ranks = &.{ 2, 3, 1, 8, 9 } },
        // The JPEG of a stacked RAW takes the place of that shot.
        .{ .shots = &.{ .{ .digit = 0, .stack = 1, .rank = 1 }, .{ .digit = 0, .kind = 2, .fresh = true }, .{ .digit = 1, .stack = 1, .rank = 2 }, .{ .digit = 2, .stack = 1, .rank = 3 } }, .groups = &.{ true, true, true, true }, .ranks = &.{ 1, 1, 2, 3 } },
        // The rest of a burst whose import was stopped.
        .{ .shots = &.{ .{ .digit = 0 }, .{ .digit = 1 }, .{ .digit = 2, .fresh = true } }, .groups = &.{ true, true, true }, .ranks = &.{ 1, 2, 3 } },
        .{ .shots = &.{ .{ .digit = 0 }, .{ .digit = 1 }, .{ .digit = 2 } }, .groups = &.{ false, false, false }, .ranks = &.{ 1, 2, 3 } },
        .{ .shots = &.{ .{ .digit = 0, .stack = 1, .rank = 1 }, .{ .digit = 1, .fresh = true }, .{ .digit = 2, .stack = 2, .rank = 1 } }, .groups = &.{ false, false, false }, .ranks = &.{ 1, 2, 3 } },
    }) |case| {
        var frames: [5]Frame = undefined;
        for (case.shots, 0..) |shot, i| {
            const digit: Span = .{ .start = 19 + shot.digit, .length = 1 };
            frames[i] = .{ .source = .{ .start = 0, .length = 4 }, .stem = digit, .date = .{ .start = 0, .length = 19 }, .fraction = digit, .slot = i, .kind = shot.kind, .stack = @splat(shot.stack), .rank = shot.rank, .last = 7, .fresh = shot.fresh, .time = 0, .group = 0, .shot = 0 };
        }
        sg_bursts(times, &frames, case.shots.len, false);
        for (frames[0..case.shots.len]) |f| {
            try std.testing.expectEqual(case.groups[f.slot], f.group != 0);
            try std.testing.expectEqual(case.ranks[f.slot], f.shot);
        }
    }
}

test "two bursts that join one stack get shots of their own" {
    const text = "2026:02:01 10:00:002026:02:01 10:00:09cam012345";
    var frames: [6]Frame = undefined;
    for (&frames, 0..) |*f, i| {
        const digit: Span = .{ .start = 41 + i, .length = 1 };
        const stacked = i % 3 == 0;
        f.* = .{ .source = .{ .start = 38, .length = 3 }, .stem = digit, .date = .{ .start = 19 * (i / 3), .length = 19 }, .fraction = digit, .slot = i, .kind = 1, .stack = @splat(@intFromBool(stacked)), .rank = if (stacked) @intCast(i / 3 + 1) else 0, .last = if (stacked) 2 else 0, .fresh = true, .time = 0, .group = 0, .shot = 0 };
    }
    sg_bursts(text, &frames, frames.len, false);
    var ranks: [6]usize = undefined;
    for (frames) |f| {
        try std.testing.expect(f.group != 0);
        ranks[f.slot] = f.shot;
    }
    try std.testing.expectEqualSlices(usize, &.{ 1, 3, 4, 2, 5, 6 }, &ranks);
}
