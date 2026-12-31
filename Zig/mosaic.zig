//! A decoded Bayer mosaic. Reconstruction accepts nothing else, so a new
//! step before it reaches every camera.
const Scale = @import("sample.zig").Scale;
const Grid = @import("raw_shadows.zig").Grid;

pub const Mosaic = struct {
    /// RGGB with one black level, capped at white.
    samples: []const u16,
    width: usize,
    height: usize,
    black: u16,
    white: u16,
    /// As Shot, with green at one.
    neutral: [3]f64,
    /// The codes of these samples and of the frame made from them.
    scale: Scale = .{},

    /// What every decoder calls on the way to its frame. `found` tells the
    /// rest of the app about the samples. Reference renders pass none.
    pub fn init(samples: []u16, width: usize, height: usize, black: u16, white: u16, neutral: [3]f64, found: ?*Grid) Mosaic {
        const mosaic = of(samples, width, height, black, white, neutral);
        if (found) |grid| grid.scale = mosaic.scale;
        return mosaic;
    }

    pub fn of(samples: []const u16, width: usize, height: usize, black: u16, white: u16, neutral: [3]f64) Mosaic {
        return .{ .samples = samples, .width = width, .height = height, .black = black, .white = white, .neutral = neutral };
    }
};
