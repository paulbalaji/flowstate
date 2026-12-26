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
