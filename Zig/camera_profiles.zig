// Computed from Weta Digital sensor measurements and scitech reflectances
// (rawtoaces-data, Apache-2.0) with the CIE 1931 observer (CC BY 4.0).
// Regenerate with Scripts/camera_matrices.py. See docs/camera-profiles.md.
const Profile = @import("dcp.zig").Profile;

// Mean XYZ-to-camera pair across the 12 sensors in camera_matrices.py.
// Use when the file transform is missing or cannot represent the capture white.
pub const all_sensors = Profile{
    .matrix1 = .{ 0.84878901, -0.18168294, -0.04328118, -0.56109606, 1.46828932, 0.41587506, -0.11577281, 0.23822130, 0.88324864 },
    .matrix2 = .{ 0.58047530, -0.06501002, -0.06675683, -0.53353144, 1.23577491, 0.25062221, -0.17977227, 0.28380694, 0.61110271 },
    .model = "All sensors",
    .illuminant1 = 17,
    .illuminant2 = 21,
};

pub const eos5d4 = Profile{
    .matrix1 = .{ 0.73884827, -0.04733766, -0.04691949, -0.49974427, 1.38896980, 0.44938800, -0.12489853, 0.30618377, 0.85563304 },
    .matrix2 = .{ 0.50004575, 0.03217579, -0.06800088, -0.51183452, 1.20453056, 0.25974133, -0.20176320, 0.35029645, 0.57894079 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};
pub const sony_measured = "ILCE-7M4";
pub const a7iv = Profile{
    .matrix1 = .{ 0.73483046, -0.17966997, -0.01225909, -0.58795415, 1.49437087, 0.42548322, -0.10618671, 0.20020680, 0.88410526 },
    .matrix2 = .{ 0.49653086, -0.07672665, -0.03367929, -0.52203952, 1.20485482, 0.26826728, -0.14952570, 0.22994144, 0.61537371 },
    .model = "Sony_" ++ sony_measured,
    .forward1 = .{ 0.65833935, 0.22234026, 0.08351726, 0.19546679, 0.91945125, -0.11491804, 0.09786481, -0.43987470, 1.16713248 },
    .forward2 = .{ 0.86754534, 0.11426936, -0.01761784, 0.37348152, 0.91997398, -0.29345550, 0.04278277, -0.21841561, 1.00075543 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};

// With the camera's balanced matrix, match the spread of colours in
// the camera JPEGs across daylight, indoor and studio photographs.
const SonyAdjustment = struct { chroma: f64, exposure_ev: f64 };
pub const sony = @import("std").StaticStringMap(SonyAdjustment).initComptime(.{
    .{ "ILCE-7", SonyAdjustment{ .chroma = 1.5, .exposure_ev = 1.0 / 6.0 } },
});

// Provisional donors only. No claim that the sensors are identical.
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

pub const Body = enum { r6, canon5d4, q3, gr3, iphone, a7iv, zr, arw };

const Calibration = struct {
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
    .q3 = .{ .noise_curve = true, .sample_noise = true }, // Leica DNG
    .gr3 = .{ .noise_curve = true }, // Ricoh DNG
    .iphone = .{}, // Apple linear DNG, per module
    .canon5d4 = .{ .noise_curve = true, .matrices = eos5d4, .exposure_ev = 1.0 / 3.0 }, // EOS 5D Mark IV
    .r6 = .{ .noise_curve = true, .matrices = r6_donor }, // EOS R6 Mark II
    .arw = .{ .noise_curve = true }, // File calibration
    .a7iv = .{ .noise_curve = true, .matrices = a7iv, .exposure_ev = 1.0 / 3.0 }, // ILCE-7M4
    .zr = .{ .matrices = zr_donor, .exposure_ev = 1.0 / 6.0 }, // Z f
});
