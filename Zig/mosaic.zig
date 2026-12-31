//! A decoded Bayer mosaic. Reconstruction accepts nothing else, so a new
//! step before it reaches every camera.

pub const Mosaic = struct {
    /// RGGB with one black level, capped at white.
    samples: []const u16,
    width: usize,
    height: usize,
    black: u16,
    white: u16,
    /// As Shot, with green at one.
    neutral: [3]f64,

    pub fn of(samples: []const u16, width: usize, height: usize, black: u16, white: u16, neutral: [3]f64) Mosaic {
        return .{ .samples = samples, .width = width, .height = height, .black = black, .white = white, .neutral = neutral };
    }
};
