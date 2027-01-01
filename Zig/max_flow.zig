//! The cheapest cut through a picture between two sides (Boykov and Kolmogorov).
//! Ported from opencv modules/geometry/include/opencv2/geometry/detail/gcgraph.hpp e4f78fbcf1a773fbed69e14500e8b734963eb585
//!
//! Copyright (C) 2000, Intel Corporation, all rights reserved.
//! Third party copyrights are property of their respective owners.
//!
//! Redistribution and use in source and binary forms, with or without modification,
//! are permitted provided that the following conditions are met:
//!   * Redistribution's of source code must retain the above copyright notice,
//!     this list of conditions and the following disclaimer.
//!   * Redistribution's in binary form must reproduce the above copyright notice,
//!     this list of conditions and the following disclaimer in the documentation
//!     and/or other materials provided with the distribution.
//!   * The name of Intel Corporation may not be used to endorse or promote products
//!     derived from this software without specific prior written permission.
//!
//! This software is provided by the copyright holders and contributors "as is" and
//! any express or implied warranties, including, but not limited to, the implied
//! warranties of merchantability and fitness for a particular purpose are disclaimed.
//! In no event shall the Intel Corporation or contributors be liable for any direct,
//! indirect, incidental, special, exemplary, or consequential damages
//! (including, but not limited to, procurement of substitute goods or services;
//! loss of use, data, or profits; or business interruption) however caused
//! and on any theory of liability, whether in contract, strict liability,
//! or tort (including negligence or otherwise) arising in any way out of
//! the use of this software, even if advised of the possibility of such damage.
const std = @import("std");
const Allocator = std.mem.Allocator;

const terminal = -1;
const orphan = -2;
const nil = std.math.maxInt(u32);

const Node = struct {
    /// The next active node, or null when this one isn't in the queue.
    next: ?u32 = null,
    /// Edge to the parent in its tree. 0 is free.
    parent: i32 = 0,
    first: u32 = 0,
    stamp: u32 = 0,
    distance: u32 = 0,
    weight: f32 = 0,
    sink: bool = false,
};
/// Edges come in pairs, so `edge ^ 1` runs the other way.
const Edge = struct { to: u32 = 0, next: u32 = 0, weight: f32 = 0 };

pub const Graph = struct {
    nodes: []Node,
    edges: std.ArrayList(Edge),
    arena: Allocator,

    pub fn init(arena: Allocator, nodes: usize, edges: usize) !Graph {
        var self = Graph{ .nodes = try arena.alloc(Node, nodes), .edges = try .initCapacity(arena, 2 * edges + 2), .arena = arena };
        @memset(self.nodes, .{});
        // Edge 0 means none.
        self.edges.appendNTimesAssumeCapacity(.{}, 2);
        return self;
    }

    /// The same price in both directions.
    pub fn connect(self: *Graph, a: usize, b: usize, weight: f32) void {
        const i: u32 = @intCast(self.edges.items.len);
        self.edges.appendAssumeCapacity(.{ .to = @intCast(b), .next = self.nodes[a].first, .weight = weight });
        self.edges.appendAssumeCapacity(.{ .to = @intCast(a), .next = self.nodes[b].first, .weight = weight });
        self.nodes[a].first = i;
        self.nodes[b].first = i + 1;
    }

    /// Positive ties the node to the first side, negative to the second.
    pub fn tie(self: *Graph, node: usize, weight: f32) void {
        self.nodes[node].weight = weight;
    }

    /// Nodes that neither tree reaches have to stay together. They go first.
    pub fn first(self: *const Graph, node: usize) bool {
        return self.nodes[node].parent == 0 or !self.nodes[node].sink;
    }

    pub fn cut(self: *Graph) !void {
        const nodes = self.nodes;
        const edges = self.edges.items;
        var orphans: std.ArrayList(u32) = .empty;
        var head: u32 = nil;
        var tail: u32 = nil;
        const Queue = struct {
            fn push(all: []Node, front: *u32, back: *u32, i: u32) void {
                if (all[i].next != null) return;
                all[i].next = nil;
                if (front.* == nil) front.* = i else all[back.*].next = i;
                back.* = i;
            }
        };
        for (nodes, 0..) |*v, i| {
            if (v.weight == 0) continue;
            v.distance = 1;
            v.parent = terminal;
            v.sink = v.weight < 0;
            Queue.push(nodes, &head, &tail, @intCast(i));
        }
        var now: u32 = 0;
        while (true) {
            // Grow both trees until an edge connects them.
            const bridge: u32 = grow: while (head != nil) {
                const i = head;
                const v = &nodes[i];
                const side: u32 = @intFromBool(v.sink);
                if (v.parent != 0) {
                    var e = v.first;
                    while (e != 0) : (e = edges[e].next) {
                        if (edges[e ^ side].weight == 0) continue;
                        const u = &nodes[edges[e].to];
                        if (u.parent == 0) {
                            u.sink = v.sink;
                            u.parent = @intCast(e ^ 1);
                            u.stamp = v.stamp;
                            u.distance = v.distance + 1;
                            Queue.push(nodes, &head, &tail, edges[e].to);
                        } else if (u.sink != v.sink) {
                            break :grow e ^ side;
                        } else if (u.distance > v.distance + 1 and u.stamp <= v.stamp) {
                            u.parent = @intCast(e ^ 1);
                            u.stamp = v.stamp;
                            u.distance = v.distance + 1;
                        }
                    }
                }
                head = v.next.?;
                v.next = null;
            } else 0;
            if (bridge == 0) return;

            // Push what fits along the whole path. Saturated steps lose their parent.
            var least = edges[bridge].weight;
            for ([_]u32{ 1, 0 }) |k| {
                var i = edges[bridge ^ k].to;
                while (nodes[i].parent >= 0) {
                    const e: u32 = @intCast(nodes[i].parent);
                    least = @min(least, edges[e ^ k].weight);
                    i = edges[e].to;
                }
                least = @min(least, @abs(nodes[i].weight));
            }
            edges[bridge].weight -= least;
            edges[bridge ^ 1].weight += least;
            for ([_]u32{ 1, 0 }) |k| {
                var i = edges[bridge ^ k].to;
                while (nodes[i].parent >= 0) {
                    const e: u32 = @intCast(nodes[i].parent);
                    edges[e ^ k ^ 1].weight += least;
                    edges[e ^ k].weight -= least;
                    if (edges[e ^ k].weight == 0) {
                        try orphans.append(self.arena, i);
                        nodes[i].parent = orphan;
                    }
                    i = edges[e].to;
                }
                nodes[i].weight += if (k == 1) -least else least;
                if (nodes[i].weight == 0) {
                    try orphans.append(self.arena, i);
                    nodes[i].parent = orphan;
                }
            }

            // Find a new parent for each, or set it free.
            now += 1;
            while (orphans.pop()) |index| {
                const v = &nodes[index];
                const side: u32 = @intFromBool(v.sink);
                var nearest: u32 = std.math.maxInt(u32);
                var parent: u32 = 0;
                var e = v.first;
                while (e != 0) : (e = edges[e].next) {
                    if (edges[e ^ side ^ 1].weight == 0) continue;
                    var i = edges[e].to;
                    if (nodes[i].sink != v.sink or nodes[i].parent == 0) continue;
                    var d: u32 = 0;
                    const rooted = while (true) {
                        const u = &nodes[i];
                        if (u.stamp == now) {
                            d += u.distance;
                            break true;
                        }
                        d += 1;
                        if (u.parent == orphan) break false;
                        if (u.parent == terminal) {
                            u.stamp = now;
                            u.distance = 1;
                            break true;
                        }
                        i = edges[@intCast(u.parent)].to;
                    };
                    if (!rooted) continue;
                    d += 1;
                    if (d < nearest) {
                        nearest = d;
                        parent = e;
                    }
                    i = edges[e].to;
                    while (nodes[i].stamp != now) {
                        d -= 1;
                        nodes[i].stamp = now;
                        nodes[i].distance = d;
                        i = edges[@intCast(nodes[i].parent)].to;
                    }
                }
                v.parent = @intCast(parent);
                if (parent != 0) {
                    v.stamp = now;
                    v.distance = nearest;
                    continue;
                }
                v.stamp = 0;
                e = v.first;
                while (e != 0) : (e = edges[e].next) {
                    const i = edges[e].to;
                    const u = &nodes[i];
                    if (u.sink != v.sink or u.parent == 0) continue;
                    if (edges[e ^ side ^ 1].weight != 0) Queue.push(nodes, &head, &tail, i);
                    if (u.parent > 0 and edges[@intCast(u.parent)].to == index) {
                        try orphans.append(self.arena, i);
                        u.parent = orphan;
                    }
                }
            }
        }
    }
};

test "the cut follows the cheap column and costs as little as trying every one" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    // Small random grids, compared with every possible split.
    for (0..200) |_| {
        const w = 4;
        const h = 3;
        var g = try Graph.init(arena.allocator(), w * h, 2 * w * h);
        var pairs: [2 * w * h]struct { usize, usize, f32 } = undefined;
        var n: usize = 0;
        var ties: [w * h]f32 = undefined;
        for (0..w * h) |i| {
            ties[i] = if (r.boolean()) 0 else @floatFromInt(r.intRangeAtMost(i32, -9, 9));
            g.tie(i, ties[i]);
            if (i % w + 1 < w) {
                pairs[n] = .{ i, i + 1, @floatFromInt(r.uintLessThan(u32, 8)) };
                n += 1;
            }
            if (i + w < w * h) {
                pairs[n] = .{ i, i + w, @floatFromInt(r.uintLessThan(u32, 8)) };
                n += 1;
            }
        }
        for (pairs[0..n]) |p| g.connect(p[0], p[1], p[2]);
        try g.cut();
        var best: f32 = std.math.inf(f32);
        var found: f32 = 0;
        for (0..(1 << (w * h)) + 1) |choice| {
            var cost: f32 = 0;
            const last = choice == 1 << (w * h);
            const side = struct {
                fn of(graph: *const Graph, bits: usize, own: bool, i: usize) bool {
                    return if (own) graph.first(i) else bits >> @intCast(i) & 1 == 1;
                }
            }.of;
            for (ties, 0..) |weight, i| {
                if ((weight > 0) != side(&g, choice, last, i)) cost += @abs(weight);
            }
            for (pairs[0..n]) |p| {
                if (side(&g, choice, last, p[0]) != side(&g, choice, last, p[1])) cost += p[2];
            }
            if (last) found = cost else best = @min(best, cost);
        }
        try t.expectEqual(best, found);
    }
}
