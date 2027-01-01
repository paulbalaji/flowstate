//! Native guides for one stationary viewport. The pyramid and surround
//! maps cover the whole photo. Only the finite windows need a halo.
const std = @import("std");

pub const Guides = struct {
    phase: enum { scene, section, drag } = .scene,
    // Changes to a preceding filter can require a new finite window.
    reuse: struct { texture: bool = true, colour: bool = true, light: bool = true, sharpen: bool = true } = .{},

    storage: std.heap.FixedBufferAllocator = undefined,
    scene: @import("develop_local.zig").Scene = undefined,
    tone: @import("local_tone_pyramid.zig").Level = undefined,
    soften: []@Vector(1, f32) = &.{},
    enhance: []@Vector(2, f32) = &.{},
    haze: []@Vector(3, f32) = &.{},
    taps: []@import("geometry.zig").Tap = &.{},
    // Pooled light of the whole photo, which every glow starts from.
    light_source: []const [3]f32 = &.{},
    texture: []@Vector(6, f32) = &.{},
    colour: []@Vector(7, f32) = &.{},
    light: []@Vector(2, f32) = &.{},
    sharpen: []@Vector(4, f32) = &.{},
    pub fn preparing(pic: *@import("develop.zig").Picture) bool {
        return if (pic.guides) |g| g.phase == .section else false;
    }
};
