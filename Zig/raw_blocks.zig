//! Bounded scratch for independent RAW tiles, planes and row groups.
//! Allocate on the calling thread. Workers own disjoint output and scratch.
const std = @import("std");

pub fn run(comptime T: type, allocator: std.mem.Allocator, size: usize, count: usize, context: anytype, comptime process: anytype) !void {
    const limit = 16;
    const n = @min(count, limit);
    const scratch = try allocator.alloc(T, n * size);
    defer allocator.free(scratch);
    const Job = struct {
        ctx: @TypeOf(context),
        memory: []T,
        length: usize,
        workers: usize,
        errors: [limit]?anyerror = @splat(null),

        fn part(self: *@This(), first: usize, end: usize) void {
            const span = self.memory.len / self.workers;
            for (first..end) |index| {
                const begin = self.length * index / self.workers;
                const stop = self.length * (index + 1) / self.workers;
                process(self.ctx, self.memory[index * span ..][0..span], begin, stop) catch |err| {
                    self.errors[index] = err;
                };
            }
        }
    };
    var job = Job{ .ctx = context, .memory = scratch, .workers = n, .length = count };
    @import("develop.zig").strips(&job, n, n, Job.part);
    for (job.errors[0..n]) |err| if (err) |failure| return failure;
}

// Quarter turn after reconstruction. Each worker writes complete
// destination rows and reads a short contiguous span of each sensor row.
pub fn rotateLeft(src: anytype, dst: anytype, stride: usize, width: usize, height: usize) void {
    const Turn = struct {
        source: @TypeOf(src),
        output: @TypeOf(dst),
        pitch: usize,
        w: usize,
        h: usize,

        fn columns(self: *const @This(), first: usize, end: usize) void {
            for (0..self.h) |y| {
                for (first..end) |x| self.output[(self.w - 1 - x) * self.h + y] = self.source[y * self.pitch + x];
            }
        }
    };
    const turn = Turn{ .source = src, .output = dst, .pitch = stride, .w = width, .h = height };
    @import("develop.zig").strips(&turn, width, 1 + (width - 1) / 32, Turn.columns);
}
