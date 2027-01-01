// Computed from Weta Digital sensor measurements and scitech reflectances
// (rawtoaces-data, Apache-2.0) with the CIE 1931 observer (CC BY 4.0).
// Regenerate the base matrices with Scripts/camera_matrices.py. The original
// α7 red correction comes from chart photographs. See docs/camera-profiles.md.
const Profile = @import("dcp.zig").Profile;

// Mean XYZ-to-camera pair across the 12 sensors in camera_matrices.py.
// Only for a missing optional transform with a valid capture neutral.
pub const all_sensors = Profile{
    .matrix1 = .{ 0.84878901, -0.18168294, -0.04328118, -0.56109606, 1.46828932, 0.41587506, -0.11577281, 0.23822130, 0.88324864 },
    .matrix2 = .{ 0.58047530, -0.06501002, -0.06675683, -0.53353144, 1.23577491, 0.25062221, -0.17977227, 0.28380694, 0.61110271 },
    .model = "All sensors",
    .illuminant1 = 17,
    .illuminant2 = 21,
};

// Equal weights for the six measured Canon sensors.
pub const cr3 = Profile{
    .matrix1 = .{ 0.83524573, -0.11997833, -0.05849704, -0.52895392, 1.42604166, 0.43563270, -0.11299950, 0.25313494, 0.85608697 },
    .matrix2 = .{ 0.56562684, -0.01659710, -0.07763448, -0.52588831, 1.21989056, 0.25709878, -0.18270549, 0.29842014, 0.59109647 },
    .model = "Canon sensors",
    .forward1 = .{ 0.68678249, 0.14935629, 0.12805808, 0.17874532, 0.95977842, -0.13852374, 0.08579281, -0.61958074, 1.35891052 },
    .forward2 = .{ 0.88884623, -0.06825053, 0.14360116, 0.37991717, 0.85008961, -0.23000678, 0.05084826, -0.32193485, 1.09620918 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};

// Average the four measured Sony sensors after balancing each to white.
pub const arw_red = [2]f64{ 0.05, -0.15 };
// With the general matrix, a quarter correction keeps reds from turning pink.
pub const raf_red = [2]f64{ 0.0125, -0.0375 };
pub const arw = Profile{
    .matrix1 = .{ 0.72479474, -0.17678943, -0.01308644, -0.57601514, 1.48367510, 0.41894708, -0.10683831, 0.20360858, 0.86820573 },
    .matrix2 = .{ 0.49078246, -0.07634627, -0.03385411, -0.51224060, 1.19654246, 0.26662937, -0.15112854, 0.23264892, 0.60430940 },
    .model = "Sony sensors",
    .forward1 = .{ 0.65658411, 0.22206157, 0.08555118, 0.18888643, 0.92548997, -0.11437640, 0.10081323, -0.45745206, 1.18176142 },
    .forward2 = .{ 0.86460399, 0.11424313, -0.01465026, 0.36788279, 0.92418279, -0.29206558, 0.04443370, -0.22763653, 1.00832542 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};

// Starting exposure estimated from camera JPEGs with a recorded black level.
pub const nef_exposure = 1.0 / 6.0;

// The D850 and Z f contribute equally at both lights.
const nef = Profile{
    .matrix1 = .{ 1.13798465, -0.37687671, -0.05788130, -0.62774230, 1.56470417, 0.35091552, -0.14184544, 0.26260224, 0.99547175 },
    .matrix2 = .{ 0.78911126, -0.18950402, -0.09006876, -0.57877493, 1.31361423, 0.21718453, -0.22029557, 0.32423102, 0.69449973 },
    .model = "Nikon sensors",
    .forward1 = .{ 0.60880893, 0.25421595, 0.10117198, 0.18939853, 0.88696543, -0.07636396, 0.10157770, -0.46819739, 1.19174228 },
    .forward2 = .{ 0.73867053, 0.17182878, 0.05369755, 0.32123151, 0.86802756, -0.18925907, 0.05197424, -0.24963556, 1.02278391 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};

pub const eos5d4 = Profile{
    .matrix1 = .{ 0.73884827, -0.04733766, -0.04691949, -0.49974427, 1.38896980, 0.44938800, -0.12489853, 0.30618377, 0.85563304 },
    .matrix2 = .{ 0.50004575, 0.03217579, -0.06800088, -0.51183452, 1.20453056, 0.25974133, -0.20176320, 0.35029645, 0.57894079 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};
pub const a7iv = Profile{
    .matrix1 = .{ 0.73483046, -0.17966997, -0.01225909, -0.58795415, 1.49437087, 0.42548322, -0.10618671, 0.20020680, 0.88410526 },
    .matrix2 = .{ 0.49653086, -0.07672665, -0.03367929, -0.52203952, 1.20485482, 0.26826728, -0.14952570, 0.22994144, 0.61537371 },
    .model = "Sony_ILCE-7M4",
    .forward1 = .{ 0.65833935, 0.22234026, 0.08351726, 0.19546679, 0.91945125, -0.11491804, 0.09786481, -0.43987470, 1.16713248 },
    .forward2 = .{ 0.86754534, 0.11426936, -0.01761784, 0.37348152, 0.91997398, -0.29345550, 0.04278277, -0.21841561, 1.00075543 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};

// Provisional donors only. No claim that the sensors are identical.
const a7_donor = Profile{
    .matrix1 = .{ 0.72973145, -0.17823510, -0.00661371, -0.57521499, 1.48580825, 0.41022737, -0.11031005, 0.21144033, 0.86406107 },
    .matrix2 = .{ 0.49564464, -0.07399150, -0.03166499, -0.51562245, 1.20837302, 0.25958699, -0.15713504, 0.24348636, 0.60249283 },
    .exposure_offset = 1.0 / 6.0,
    .illuminant1 = 17,
    .illuminant2 = 21,
};

pub const Sony = struct {
    matrices: Profile,
    base_iso: u32 = 0,
    // Green and blue response to excess red in balanced linear ProPhoto.
    red: [2]f64 = @splat(0),

    // Below native sensitivity the camera exposes longer at the same gain.
    pub fn baseline(self: *const Sony, iso: u32) f64 {
        if (iso == 0 or iso >= self.base_iso) return 0;
        return @log2(@as(f64, @floatFromInt(iso)) / @as(f64, @floatFromInt(self.base_iso)));
    }
};

const r6_donor = Profile{
    .matrix1 = .{ 0.89500216, -0.16303166, -0.06710031, -0.53453320, 1.43403302, 0.43014360, -0.11411165, 0.24680695, 0.91331264 },
    .matrix2 = .{ 0.61103639, -0.04514760, -0.08754632, -0.53311690, 1.23571851, 0.25031443, -0.18515499, 0.29747409, 0.63455199 },
    .model = "Canon_EOS_R6m2",
    .forward1 = .{ 0.66580465, 0.17822686, 0.12016535, 0.17560615, 0.95262346, -0.12822960, 0.08628780, -0.55608910, 1.29492389 },
    .forward2 = .{ 0.84449935, -0.01143044, 0.13112795, 0.36232486, 0.85862683, -0.22095169, 0.04623439, -0.28335644, 1.06224465 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};
const zr_donor = Profile{
    .matrix1 = .{ 1.13543759, -0.35279440, -0.03712694, -0.58148695, 1.50986568, 0.36199626, -0.13343913, 0.25470570, 1.03285715 },
    .matrix2 = .{ 0.78152444, -0.16613680, -0.07697789, -0.52489688, 1.24802414, 0.23224088, -0.20812359, 0.31265584, 0.71405906 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};

pub const Body = enum { r6, canon5d4, q3, gr3, iphone, a7iv, zr, dng, arw, nef, cr2, cr3, raf, bayer };

pub const Calibration = struct {
    // Project identity is a shortlist, never proof a file can be read.
    model: []const u8 = "",
    format: []const u8 = "",
    converted_dng: bool = false,
    sony: ?Sony = null,
    // For a new layout, favour a full Fit render until measured.
    fit_iso: u32 = 0,
    estimate_floor: bool = true,
    pooled_black: bool = false,
    gains: []const @import("raw_noise.zig").Gain = &.{},
    matrices: ?Profile = null,
    // Relative to the file baseline, or full-range codes without one.
    exposure_ev: f64 = 0,
    warm_cast: f64 = 0,
    sample_noise: bool = false,
    noise_curve: bool = false,
};

// Linear DNG. The telephoto control overstates mid-grey lightness
// and shows a weak yellow cast. Keep the capture white intact.
pub const telephoto = Calibration{ .exposure_ev = -1.0 / 12.0, .warm_cast = 0.5 };

// DNG entries read both matrices from the photograph at runtime. No
// manufacturer coefficients are distributed. All other pairs use the
// Apache-2.0 measurements and CC BY 4.0 observer credited above.
pub const cameras = @import("std").EnumArray(Body, Calibration).init(.{
    .cr2 = .{ .noise_curve = true, .matrices = all_sensors },
    .cr3 = .{ .noise_curve = true, .matrices = cr3 },
    .arw = .{
        .model = "ILCE-7",
        .format = "ARW",
        .fit_iso = 6400,
        .noise_curve = true,
        .sony = .{ .matrices = a7_donor, .base_iso = 100, .red = .{ 0.05, -0.15 } },
    },
    .raf = .{ .noise_curve = true },
    .bayer = .{ .noise_curve = true, .matrices = all_sensors },
    .dng = .{ .noise_curve = true, .estimate_floor = false },
    .q3 = .{
        .model = "Leica Q3",
        .format = "DNG",
        .fit_iso = 3200,
        .noise_curve = true,
        .sample_noise = true,
        // Fotopolis church series, ISO 1600 to 50000.
        .gains = &.{
            .{ .iso = 1600, .a = .{ 0.001246, 0.001282, 0.001151 }, .b = .{ 2.62e-6, 2.64e-6, 2.48e-6 } },
            .{ .iso = 25000, .a = .{ 0.000898, 0.000829, 0.000877 }, .b = .{ 9.23e-7, 1.05e-6, 9.16e-7 } },
        },
    },
    .gr3 = .{
        .model = "RICOH GR III",
        .format = "DNG",
        .fit_iso = 12800,
        .noise_curve = true,
        // Six c't frames. The two highest sensitivities use a narrower
        // span. Below them no positive intercept was resolved reliably.
        .gains = &.{
            .{ .iso = 1600, .a = .{ 0.000492, 0.001181, 0.000549 }, .b = @splat(0) },
            .{ .iso = 25600, .a = .{ 0.000647, 0.001153, 0.000677 }, .b = .{ 9.76e-7, 1.26e-6, 1.34e-6 } },
            .{ .iso = 51200, .a = .{ 0.000752, 0.001008, 0.000784 }, .b = .{ 1.91e-6, 3.11e-6, 2.04e-6 } },
        },
    },
    .iphone = .{
        .model = "iPhone 18 Pro",
        .format = "DNG",
        .fit_iso = 800,
        .estimate_floor = false,
    },
    .canon5d4 = .{
        .model = "Canon EOS 5D Mark IV",
        .format = "CR2",
        .converted_dng = true,
        .matrices = eos5d4,
        .exposure_ev = 1.0 / 3.0,
        .fit_iso = 6400,
        .estimate_floor = false,
        .pooled_black = true,
        .noise_curve = true,
        // Photography Blog, FroKnowsPhoto and the ISO 6400 CR2.
        .gains = &.{.{ .iso = 2000, .a = .{ 0.000451, 0.000463, 0.000528 }, .b = .{ 7.22e-7, 7.70e-7, 1.03e-6 } }},
    },
    .r6 = .{
        .model = "Canon EOS R6 Mark III",
        .format = "CR3",
        .converted_dng = true,
        .matrices = r6_donor,
        .fit_iso = 6400,
        .estimate_floor = false,
        .pooled_black = true,
        .noise_curve = true,
        // Four lossless CR3s, black 2048, white 14351.
        .gains = &.{.{ .iso = 3200, .a = .{ 0.000566, 0.000554, 0.000588 }, .b = .{ 8.49e-7, 9.34e-7, 1.15e-6 } }},
    },
    .a7iv = .{
        .model = "ILCE-7M4",
        .format = "ARW",
        .matrices = a7iv,
        .exposure_ev = 1.0 / 3.0,
        .fit_iso = 6400,
        .pooled_black = true,
        .noise_curve = true,
        // Ten full-size ARWs across all three compression settings.
        .gains = &.{.{ .iso = 1600, .a = .{ 0.000524, 0.000523, 0.000386 }, .b = .{ 3.40e-7, 2.48e-7, 2.79e-7 } }},
    },
    .nef = .{ .matrices = nef, .noise_curve = true, .estimate_floor = false },
    .zr = .{
        .model = "NIKON ZR",
        .format = "NEF",
        .matrices = zr_donor,
        .exposure_ev = 1.0 / 6.0,
        .fit_iso = 4000,
        .estimate_floor = false,
    },
});

pub fn find(camera: []const u8, format: []const u8) ?*const Calibration {
    const std = @import("std");
    const model = std.mem.trim(u8, camera, " ");
    for (&cameras.values) |*record| {
        if (record.model.len == 0 or !std.ascii.eqlIgnoreCase(model, record.model)) continue;
        if (std.ascii.eqlIgnoreCase(format, record.format) or
            (record.converted_dng and std.ascii.eqlIgnoreCase(format, "DNG"))) return record;
    }
    return null;
}

// Centred margins inferred from the raster and full-size camera JPEG.
// Earlier MakerNotes can omit the active area on several bodies sharing a sensor.
pub fn nefCrop(w: usize, h: usize) [4]usize {
    const Entry = struct { width: usize, height: usize, left: usize, top: usize };
    const entries = [_]Entry{
        .{ .width = 3040, .height = 2014, .left = 16, .top = 7 },
        .{ .width = 3904, .height = 2616, .left = 16, .top = 12 },
        .{ .width = 4288, .height = 2844, .left = 16, .top = 6 },
        .{ .width = 4352, .height = 2868, .left = 32, .top = 10 },
        .{ .width = 4620, .height = 3084, .left = 6, .top = 6 },
        .{ .width = 5584, .height = 3726, .left = 8, .top = 7 },
        .{ .width = 6016, .height = 4016, .left = 8, .top = 8 },
        .{ .width = 6080, .height = 4028, .left = 32, .top = 6 },
        .{ .width = 7380, .height = 4928, .left = 10, .top = 8 },
    };
    for (entries) |entry| {
        if (w == entry.width and h == entry.height)
            return .{ entry.left, entry.top, w - 2 * entry.left, h - 2 * entry.top };
    }
    return .{ 0, 0, w, h };
}
