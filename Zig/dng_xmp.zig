//! Check for embedded edits before replacing a DNG.
const tiff = @import("dng_warp.zig");

pub export fn sg_dng_packet(bytes: [*]const u8, len: usize, size: *usize) ?[*]const u8 {
    const root = tiff.Ifd.root(bytes[0..len]) catch return null;
    const version = root.read(50706, 1, 4) catch return null;
    if (version[0] != 1) return null;
    const row = root.find(700) orelse return null;
    const count = tiff.word(row[4..], root.order);
    if (count <= 4 or count > 8 << 20) return null;
    const packet = switch (tiff.short(row[2..], root.order)) {
        1 => root.read(700, 1, count),
        7 => root.read(700, 7, count),
        else => return null,
    } catch return null;
    size.* = packet.len;
    return packet.ptr;
}
