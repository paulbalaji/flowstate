// Computed from Weta Digital sensor measurements and scitech reflectances
// (rawtoaces-data, Apache-2.0) with the CIE 1931 observer (CC BY 4.0).
// Regenerate with Scripts/camera_matrices.py. See docs/camera-profiles.md.
const Profile = @import("dcp.zig").Profile;

pub const eos5d4 = Profile{
    .matrix1 = .{ 0.73884827, -0.04733766, -0.04691949, -0.49974427, 1.38896980, 0.44938800, -0.12489853, 0.30618377, 0.85563304 },
    .matrix2 = .{ 0.50004575, 0.03217579, -0.06800088, -0.51183452, 1.20453056, 0.25974133, -0.20176320, 0.35029645, 0.57894079 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};
pub const a7iv = Profile{
    .matrix1 = .{ 0.73483046, -0.17966997, -0.01225909, -0.58795415, 1.49437087, 0.42548322, -0.10618671, 0.20020680, 0.88410526 },
    .matrix2 = .{ 0.49653086, -0.07672665, -0.03367929, -0.52203952, 1.20485482, 0.26826728, -0.14952570, 0.22994144, 0.61537371 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};

// Provisional donors only. No claim that the sensors are identical.
const r6_donor = Profile{
    .matrix1 = .{ 0.89500216, -0.16303166, -0.06710031, -0.53453320, 1.43403302, 0.43014360, -0.11411165, 0.24680695, 0.91331264 },
    .matrix2 = .{ 0.61103639, -0.04514760, -0.08754632, -0.53311690, 1.23571851, 0.25031443, -0.18515499, 0.29747409, 0.63455199 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};
const zr_donor = Profile{
    .matrix1 = .{ 1.13543759, -0.35279440, -0.03712694, -0.58148695, 1.50986568, 0.36199626, -0.13343913, 0.25470570, 1.03285715 },
    .matrix2 = .{ 0.78152444, -0.16613680, -0.07697789, -0.52489688, 1.24802414, 0.23224088, -0.20812359, 0.31265584, 0.71405906 },
    .illuminant1 = 17,
    .illuminant2 = 21,
};

pub const Body = enum { q3, eos5d4, eosr6iii, gr3, iphone, a7iv, zr };

const Calibration = struct {
    matrices: ?Profile = null,
    compress: bool = false,
    // Exposure offset for full-range sensor codes with no file baseline.
    exposure_ev: f64 = 0,
};

// DNG entries read both matrices from the photograph at runtime. No
// manufacturer coefficients are distributed. All other pairs use the
// Apache-2.0 measurements and CC BY 4.0 observer credited above.
pub const cameras = @import("std").EnumArray(Body, Calibration).init(.{
    .q3 = .{ .compress = true }, // Leica DNG
    .gr3 = .{}, // Ricoh DNG
    .iphone = .{}, // Apple linear DNG, per module
    .eos5d4 = .{ .matrices = eos5d4, .compress = true, .exposure_ev = 1.0 / 3.0 }, // EOS 5D Mark IV
    .eosr6iii = .{ .matrices = r6_donor }, // EOS R6 Mark II
    .a7iv = .{ .matrices = a7iv, .exposure_ev = 1.0 / 3.0 }, // ILCE-7M4
    .zr = .{ .matrices = zr_donor }, // Z f
});
