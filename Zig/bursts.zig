const std = @import("std");
const capture = @import("capture.zig");
const Span = @import("model.zig").Span;

const Frame = extern struct {
    source: Span,
    stem: Span,
    date: Span,
    fraction: Span,
    slot: usize,
    kind: u8,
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

// A zero group means no suggestion. Manual grouping uses the same pairing
// rules but accepts any dates, including frames with no timestamps.
export fn sg_bursts(bytes: [*]const u8, rows: [*]Frame, count: usize, manual: bool) void {
    const frames = rows[0..count];
    for (frames) |*f| {
        f.time = timestamp(f.date.read(bytes), f.fraction.read(bytes));
        f.group = 0;
    }
    std.mem.sort(Frame, frames, Order{ .bytes = bytes }, Order.less);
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
                if (shots >= 3) for (frames[start..i]) |*f| {
                    f.group = start + 1;
                };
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
    if (shots >= @as(usize, if (manual) 2 else 3)) {
        for (frames[start..]) |*f| f.group = start + 1;
    }
}
