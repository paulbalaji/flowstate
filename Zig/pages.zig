//! Large buffers that cost only the pages written.
const std = @import("std");
const allocator = std.heap.page_allocator;
const darwin = @import("builtin").os.tag.isDarwin();

extern "c" const mach_task_self_: u32;
extern "c" fn mach_vm_remap(target: u32, address: *u64, size: u64, mask: u64, flags: c_int, source: u32, from: u64, copy: c_int, current: *c_int, maximum: *c_int, inheritance: c_uint) c_int;

/// For large buffers whose producer writes each sample before it is read.
/// Avoid filling them with undefined bytes on both allocation and release.
pub fn buffer(a: std.mem.Allocator, comptime T: type, count: usize) ![]T {
    const bytes = std.math.mul(usize, count, @sizeOf(T)) catch return error.OutOfMemory;
    if (bytes == 0) return &.{};
    const ptr = a.rawAlloc(bytes, .of(T), @returnAddress()) orelse return error.OutOfMemory;
    return @as([*]T, @ptrCast(@alignCast(ptr)))[0..count];
}

pub fn discard(a: std.mem.Allocator, memory: anytype) void {
    if (memory.len == 0) return;
    a.rawFree(std.mem.sliceAsBytes(memory), .of(@TypeOf(memory[0])), @returnAddress());
}

/// The caller owns the result and gives it back with release.
pub fn copy(comptime T: type, source: []const T) ![]T {
    const bytes = std.mem.sliceAsBytes(source);
    if (darwin and bytes.len > 0) {
        const page = std.heap.pageSize();
        const offset = @intFromPtr(bytes.ptr) % page;
        var address: u64 = 0;
        var protection: [2]c_int = undefined;
        // The kernel shares both copies' pages until one of them is written.
        if (mach_vm_remap(mach_task_self_, &address, offset + bytes.len, 0, 1, mach_task_self_, @intFromPtr(bytes.ptr) - offset, 1, &protection[0], &protection[1], 1) == 0)
            return @as([*]T, @ptrFromInt(@as(usize, @intCast(address)) + offset))[0..source.len];
    }
    const result = try buffer(allocator, T, source.len);
    @memcpy(result, source);
    return result;
}

pub fn release(comptime T: type, memory: []const T) void {
    if (memory.len == 0) return;
    const bytes = std.mem.sliceAsBytes(memory);
    const offset = @intFromPtr(bytes.ptr) % std.heap.pageSize();
    // A checked free first writes over every page, which would copy them all.
    allocator.rawFree((@constCast(bytes.ptr) - offset)[0 .. bytes.len + offset], .of(T), @returnAddress());
}

pub export fn sg_pages_copy(source: ?[*]const u8, count: usize) ?[*]u8 {
    return (copy(u8, (source orelse return null)[0..count]) catch return null).ptr;
}

pub export fn sg_pages_release(memory: ?[*]u8, count: usize) void {
    if (memory) |bytes| release(u8, bytes[0..count]);
}

test "a copy never changes its source, wherever that starts in a page" {
    const source = try allocator.alloc(u16, 100_000);
    defer allocator.free(source);
    for (source, 0..) |*v, i| v.* = @truncate(i);
    for ([_]usize{ 0, 7, 40_000 }) |start| {
        const other = try copy(u16, source[start..]);
        defer release(u16, other);
        try std.testing.expectEqualSlices(u16, source[start..], other);
        other[3] = 9;
        try std.testing.expectEqual(@as(u16, @truncate(start + 3)), source[start + 3]);
    }
}
