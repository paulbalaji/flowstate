const std = @import("std");

const Pane = extern struct { index: usize = 0, x: f64 = 0.5, y: f64 = 0.5 };
const Comparison = extern struct {
    panes: [6]Pane = @splat(.{}),
    total: usize,
    count: usize,
    active: usize = 1,
    locked: bool = true,
    zoom: bool = false,

    fn candidate(self: Comparison) usize {
        return @max(self.active, 1);
    }
};

// Indices refer to a snapshot of the shoot order, even if a mark changes
// the current filter or moves a photo in a grid sorted by rating.
export fn sg_compare_start(total: usize, chosen: usize, candidate: usize, selected: usize) Comparison {
    std.debug.assert(total >= 2 and chosen < total);
    var s = Comparison{ .total = total, .count = @min(total, 6, @max(2, selected)) };
    s.panes[0].index = chosen;
    if (s.count == 2) {
        s.panes[1].index = if (candidate < total and candidate != chosen) candidate else if (chosen + 1 < total) chosen + 1 else chosen - 1;
    } else {
        for (1..s.count) |i| s.panes[i].index = if (i <= chosen) i - 1 else i;
    }
    return s;
}

export fn sg_compare_get(s: Comparison, slot: usize) Pane {
    return s.panes[slot];
}

// Start each pane at its own area. Locked pans keep these offsets.
export fn sg_compare_centre(s: *Comparison, slot: usize, x: f64, y: f64) void {
    if (slot >= s.count or s.zoom) return;
    s.panes[slot].x = x;
    s.panes[slot].y = y;
}

export fn sg_compare_step(s: *Comparison, direction: c_int) void {
    const slot = s.candidate();
    if (s.total == s.count) {
        // The whole selection is on screen. Move the highlight instead.
        s.active = if (direction > 0)
            (if (s.active + 1 < s.count) s.active + 1 else 1)
        else
            (if (s.active > 1) s.active - 1 else s.count - 1);
        return;
    }
    var next = s.panes[slot].index;
    while (true) {
        next = if (direction > 0) (next + 1) % s.total else if (next == 0) s.total - 1 else next - 1;
        for (s.panes[0..s.count]) |pane| {
            if (next == pane.index) break;
        } else break;
    }
    s.active = slot;
    s.panes[slot] = s.panes[0];
    s.panes[slot].index = next;
}

export fn sg_compare_swap(s: *Comparison) void {
    std.mem.swap(Pane, &s.panes[0], &s.panes[s.candidate()]);
    s.active = 0;
}

// A jump aligns the same point in all photos. Linked drags preserve any
// offsets made while unlocked. The host converts device pixels to fractions.
export fn sg_compare_move(s: *Comparison, slot: usize, x: f64, y: f64, jump: bool) void {
    if (slot >= s.count) return;
    s.active = slot;
    var dx = x;
    var dy = y;
    if (s.locked and !jump) {
        for (s.panes[0..s.count]) |pane| {
            dx = std.math.clamp(dx, -pane.x, 1 - pane.x);
            dy = std.math.clamp(dy, -pane.y, 1 - pane.y);
        }
    }
    for (s.panes[0..s.count], 0..) |*pane, i| {
        if (!jump and !s.locked and i != slot) continue;
        pane.x = std.math.clamp(if (jump) x else pane.x + dx, 0, 1);
        pane.y = std.math.clamp(if (jump) y else pane.y + dy, 0, 1);
    }
}

test "Compare never drops the chosen frame or duplicates a candidate" {
    for (2..13) |n| {
        for (0..n) |chosen| {
            for ([_]usize{ 1, n }) |selected| {
                var s = sg_compare_start(n, chosen, n, selected);
                try std.testing.expectEqual(@min(n, 6, @max(2, selected)), s.count);
                for (0..n * 2) |_| {
                    try std.testing.expectEqual(chosen, s.panes[0].index);
                    for (s.panes[0..s.count], 0..) |p, i| {
                        try std.testing.expect(p.index < n);
                        for (s.panes[0..i]) |other| try std.testing.expect(p.index != other.index);
                    }
                    const next = s.panes[1].index;
                    sg_compare_step(&s, 1);
                    if (s.total > s.count) try std.testing.expect(next != s.panes[1].index);
                }
                const winner = s.panes[s.active].index;
                sg_compare_swap(&s);
                try std.testing.expectEqual(winner, s.panes[0].index);
                sg_compare_step(&s, -1);
                try std.testing.expectEqual(winner, s.panes[0].index);
            }
        }
    }
}

test "aligning a shifted frame survives linked panning and promotion" {
    var s = sg_compare_start(6, 0, 1, 6);
    sg_compare_move(&s, 4, 0.25, 0.75, true);
    s.locked = false;
    sg_compare_move(&s, 4, 0.125, -0.25, false);
    s.locked = true;
    sg_compare_move(&s, 4, 0.25, -0.25, false);
    sg_compare_swap(&s);
    for (s.panes, 0..) |pane, i| {
        try std.testing.expectEqual(if (i == 0) @as(f64, 0.625) else 0.5, pane.x);
        try std.testing.expectEqual(if (i == 0) @as(f64, 0.25) else 0.5, pane.y);
    }
}

test "linked panning preserves manual alignment at opposite edges" {
    var s = sg_compare_start(2, 0, 1, 2);
    s.locked = false;
    sg_compare_move(&s, 1, 0.2, -0.2, false);
    s.locked = true;
    for ([_]f64{ 0.05, -0.05 }) |step| {
        for (0..10) |_| sg_compare_move(&s, 1, step, -step, false);
        try std.testing.expectApproxEqAbs(0.2, s.panes[1].x - s.panes[0].x, 1e-12);
        try std.testing.expectApproxEqAbs(-0.2, s.panes[1].y - s.panes[0].y, 1e-12);
    }
}
