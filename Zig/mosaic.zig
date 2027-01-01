//! A decoded Bayer mosaic. Reconstruction accepts nothing else, so a new
//! step before it reaches every camera.
const std = @import("std");
const Scale = @import("sample.zig").Scale;
const Grid = @import("raw_shadows.zig").Grid;

pub const Mosaic = struct {
    /// RGGB with one black level, capped at white.
    samples: []const u16,
    width: usize,
    height: usize,
    black: u16,
    white: u16,
    /// The code at which blown samples pile up. A few cameras stop below
    /// white. Only the rebuilding asks, so all other light stays as it is.
    stop: u16,
    /// As Shot, with green at one.
    neutral: [3]f64,
    /// The codes of these samples and of the frame made from them.
    scale: Scale = .{},

    /// What every decoder calls on the way to its frame. Rebuilds clipped
    /// colours in place and tells the rest of the app through `found`.
    /// Reference renders pass none, and so do photos without As Shot. A
    /// core levelled for a guessed white would take on a tint.
    pub fn init(allocator: std.mem.Allocator, samples: []u16, width: usize, height: usize, black: u16, white: u16, neutral: [3]f64, found: ?*Grid) !Mosaic {
        var mosaic = of(samples, width, height, black, white, neutral);
        const grid = found orelse return mosaic;
        if (grid.stop) |code| {
            mosaic.stop = code;
            grid.most = (@as(u32, code - black) * 65535 + (white - black) / 2) / (white - black);
        }
        const area = try allocator.create(@import("rebuilt_area.zig").Area);
        errdefer allocator.destroy(area);
        mosaic.scale = try @import("raw_rebuild.zig").rebuild(allocator, mosaic, samples, area);
        if (mosaic.scale.headroom() == 1) allocator.destroy(area) else grid.setArea(allocator, area);
        grid.scale = mosaic.scale;
        return mosaic;
    }

    pub fn of(samples: []const u16, width: usize, height: usize, black: u16, white: u16, neutral: [3]f64) Mosaic {
        return .{ .samples = samples, .width = width, .height = height, .black = black, .white = white, .stop = white, .neutral = neutral };
    }
};
