#ifndef SILVERGRAIN_KERNELS_H
#define SILVERGRAIN_KERNELS_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include "shortcut.h"
#include "layout.h"
#include "slider.h"
#include "workspace.h"
#include "selection.h"
#include "capture.h"
#include "recovery.h"
#include "folders.h"
#include "delivery.h"
#include "histogram.h"
#include "render.h"
#include "develop.h"
#include "catalogue.h"

#ifdef __cplusplus
extern "C" {
#endif

// True when a DNG declares a mandatory full-resolution rectilinear warp.
bool sg_dng_requires_warp(const uint8_t *bytes, size_t len);

// Upright width, height, optical centre x/y, active radius and four radial
// coefficients per RGB channel. Unsupported files leave the result untouched.
bool sg_q3_geometry(const uint8_t *bytes, size_t len, double values[17]);
bool sg_zr_rectilinear(const uint8_t *bytes, size_t len, double values[17]);

// iPhone 18 Pro linear DNG, orientation 6. Preflight checks the layout and
// embedded Apple profile without decoding the compressed tiles.
// Both return 0 on success, 1 for an unsupported layout, 3 for a bad profile
// or processing failure. Rendering also returns 2 for incorrect dimensions.
int32_t sg_iphone_import_check(const uint8_t *raw, size_t len);
// Upright 6048 x 8064 opaque native-endian ProPhoto RGBA16. Discard on error.
int32_t sg_iphone_import(const uint8_t *raw, size_t len, uint16_t *rgba,
                         size_t width, size_t height);

// RenderPairs only. Opaque native-endian RGBA16 sRGB, one upright crop.
// The caller supplies width * height * 4 disjoint output words. Discard on error.
int32_t sg_q3_profile(const uint8_t *bytes, size_t len, const uint8_t *profile,
                      size_t profile_len, uint16_t *rgba, size_t width, size_t height);

// Desktop Q3 profile TIFFs require the 60 MP layout at ISO 100 to 500
// and a matching Adobe Standard v2 DCP. RenderPairs accepts a wider range.
bool sg_q3_profile_supported(const uint8_t *bytes, size_t len);
bool sg_q3_profile_v2(const uint8_t *dcp, size_t len);

// Prepare Q3, GR III, linear iPhone 18 Pro and supported Sony a7 IV or
// lossless Nikon ZR originals. The frame owns RGB16, black calibration
// and, when another interpolation is needed, a copy of the compressed RAW.
// ProRAW may also retain its embedded profile. The caller may release
// the input bytes when preparation returns.
// On success (0) the caller owns *out. Release each handle once, after
// outstanding reads finish. On failure *out is unchanged.
typedef struct sg_raw_frame sg_raw_frame;
int32_t sg_raw_prepare(const uint8_t *bytes, size_t len, sg_raw_frame **out,
                       size_t *width, size_t *height);
// Area-average to smaller dimensions. Round the short edge to the nearest pixel.
// The reduced frame can outlive the source. Use a distinct output slot.
int32_t sg_raw_reduce(const sg_raw_frame *source, size_t width, size_t height,
                      sg_raw_frame **out);
void sg_raw_release(sg_raw_frame *frame);

// Zero-initialise for As Shot at 0 EV. For a custom white supply both
// temperature in K (2000..50000) and tint (-150..150). Slider gains
// blend from the original camera white near the As Shot position.
typedef struct {
    double exposure_ev;  // -5..5
    double temperature;
    double tint;
    bool monochrome;
    bool custom_white;
    const sg_develop_settings *develop; // NULL for no further edits
    // Asked between Develop stages on the calling thread. NULL never cancels.
    // True makes the render return 9. Discard its output.
    bool (*cancelled)(void);
} sg_raw_settings;

// A preview owns shared input, intermediates and packed ProPhoto RGBA16
// output. Use one handle per picture and one render at a time. For RAW,
// borrow the reduced frame and the immutable profile data until release.
// For RGB pass NULL for source and fill *input once with linear ProPhoto
// f32 triples before the first render. edge is the original long edge.
// A NULL preparation result leaves the existing Zig path available.
// Render returns NULL on error. Consume its output before the next render
// or release. Query output dimensions with sg_develop_size. Exports use Zig.
typedef struct sg_preview sg_preview;
typedef struct {
    const sg_raw_frame *frame;
    const uint8_t *profile;
    size_t profile_len;
    const uint8_t *table;
    size_t table_len;
    const uint8_t *points;
    size_t points_len;
} sg_preview_source;
sg_preview *sg_preview_prepare(size_t width, size_t height, size_t edge,
                               const sg_preview_source *source, float **input);
const uint16_t *sg_preview_render(sg_preview *preview, const sg_raw_settings *settings,
                                  double *gpu_seconds);
void sg_preview_release(sg_preview *preview);

// Pass the complete UTF-8 XMP or .lrtemplate file (8 MiB maximum).
// On success the handle owns the settings, curves, profile and key strings.
// The file buffer can be released immediately. Errors leave *out null.
// 1 invalid argument, 2 malformed file, 3 invalid table, 4 allocation failure.
typedef struct sg_preset sg_preset;
int32_t sg_preset_read(const uint8_t *bytes, size_t len, sg_preset **out);
const sg_raw_settings *sg_preset_settings(const sg_preset *preset);
// Borrowed name or NULL. When present, tell the user which profile replaced
// it and apply develop->black_and_white (true Monochrome, false Colour)
// even if the preset omitted ConvertToGrayscale.
const char *sg_preset_unavailable_profile(const sg_preset *preset);
// Enumerate original Lightroom keys from index zero until NULL. An applied
// zero is an explicit reset. Omitted settings retain their default values.
const char *sg_preset_key(const sg_preset *preset, bool applied, size_t index);
void sg_preset_release(sg_preset *preset);

// Initialise the sliders within their ranges at 0 EV. As Shot always
// uses the capture white, including outside these ranges. Set
// custom_white when either slider moves, preserving the other value.
// With custom_white false both slider values are ignored. For the embedded
// ProRAW profile pass NULL and zero here and in sg_raw_look.
int32_t sg_raw_as_shot(const sg_raw_frame *frame, const uint8_t *profile,
                       size_t profile_len, sg_raw_settings *out);

// Supply Adobe Standard (v2 for Q3). For Adobe Color or Adobe Monochrome,
// also pass the decoded table and native Float32 curve pairs. Otherwise
// pass NULL and zero for both blobs and leave monochrome false.
// For ProRAW use the matching rear camera profile or pass NULL and zero
// for all three blobs to edit the embedded Apple profile with monochrome false.
// Pass the input frame dimensions. For Develop, query sg_develop_size for
// the output dimensions. Supply disjoint output with an even row_bytes stride
// of at least output width * 8 bytes. rgba_len is the capacity in bytes.
// The last row needs no trailing padding. Padding is left untouched.
// Exposure applies scene gain with a fixed capture shoulder at both sizes.
// Output is upright opaque ProPhoto RGBA16. Reduced frames share the colour
// interpolation and omit native-scale detail. Discard output on failure.
int32_t sg_raw_look(const sg_raw_frame *frame, const uint8_t *profile,
                    size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                    size_t rgba_len, size_t row_bytes,
                    const uint8_t *table, size_t table_len, const uint8_t *points,
                    size_t points_len, const sg_raw_settings *settings);

typedef struct {
    double exposure_ev;  // -5..5
    double temperature;  // 2000..50000 K. 6500 leaves the picture as it is
    double tint;         // -150..150. 0 leaves the picture as it is
    const sg_develop_settings *profile; // Colour and tone before develop. NULL for none
    const sg_develop_settings *develop; // NULL for no further edits
    bool (*cancelled)(void); // As in sg_raw_settings
} sg_rgb_settings;

// Same Develop stages for a finished RGB picture. Source and output are
// tightly packed ProPhoto RGBA16 with premultiplied alpha and must not
// overlap. Geometry moves the alpha too, no other edit changes it. Query
// sg_develop_size for the output dimensions.
// 0 = success, 1 = null, 2 = invalid layout, 5 = memory, 7 = processing,
// 8 = invalid settings, 9 = cancelled. Discard output on failure.
int32_t sg_rgb_look(const uint16_t *source, size_t width, size_t height,
                    size_t full_long_edge, const sg_rgb_settings *settings,
                    uint16_t *rgba, size_t out_width, size_t out_height);

// Develop's support checks. sg_raw_offered is a hint from catalogue fields.
// sg_raw_profile_name reads the original and names the static Adobe Standard
// camera profile to load, or returns NULL when the file is unsupported.
bool sg_raw_offered(const char *model, int64_t iso);
const char *sg_raw_profile_name(const uint8_t *bytes, size_t len);

// Original CR3 with a measured RF lens table. Does not decode the mosaic.
bool sg_r6_lens_supported(const uint8_t *bytes, size_t len);

// The profile renderers return 11 before decoding if the white balance
// needs a gain outside the measured highlight range.

// Edited lens-on, automatic CA off. Original R6 Mark III CR3 at ISO 100.
// Supply Adobe Color for default detail, or omit the Look for neutral.
int32_t sg_r6_lens(const uint8_t *bytes, size_t len, const uint8_t *profile,
                   size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                   const uint8_t *table, size_t table_len, const uint8_t *points,
                   size_t points_len);

// Upright ISO 100 R6 Mark III lossless CR3 or converted DNG, controlled 0 or +1 EV.
bool sg_r6_supported(const uint8_t *bytes, size_t len);
int32_t sg_r6_sdr(const uint8_t *bytes, size_t len, const uint8_t *profile,
                  size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                  const uint8_t *table, size_t table_len, const uint8_t *points,
                  size_t points_len, bool monochrome, bool perturbed, bool replay_source);

// Same output layout in single-gamma ProPhoto RGB.
// Pass a decoded Look table and native Float32 curve pairs together, or
// zero byte counts for neutral. Monochrome requires a Look. Import requires a colour Look.
// Imports with Adobe Standard v2 at ISO 100 to 500 include local detail.
// perturbed selects +1 EV for controlled renders only.
int32_t sg_q3_sdr(const uint8_t *bytes, size_t len, const uint8_t *profile,
                  size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                  const uint8_t *table, size_t table_len, const uint8_t *points,
                  size_t points_len, bool monochrome, bool imported, bool perturbed);

// Neutral input for calibrated Q3 Monochrome replay. Retains local green directions.
int32_t sg_q3_mono_neutral(const uint8_t *bytes, size_t len, const uint8_t *profile,
                           size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                           bool perturbed);

// Monochrome input for calibrated replay at 0 or +1 EV. Requires a Look and
// skips the local contrast applied to native ISO 100 to 500 Monochrome.
int32_t sg_q3_sdr_replay(const uint8_t *bytes, size_t len, const uint8_t *profile,
                         size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                         const uint8_t *table, size_t table_len, const uint8_t *points,
                         size_t points_len, bool perturbed);

// Disjoint, equally sized ProPhoto RGBA16 outputs at ISO 100 to 500.
// rgba and plain are the replay inputs before local detail. The plain image
// skips noise reduction and sharpening. Non-null detail also receives the
// ordinary import with local detail and requires Adobe Standard v2.
int32_t sg_q3_import_pair(const uint8_t *bytes, size_t len, const uint8_t *profile,
                          size_t profile_len, uint16_t *rgba, uint16_t *plain,
                          uint16_t *detail, size_t width, size_t height, const uint8_t *table,
                          size_t table_len, const uint8_t *points, size_t points_len);

// Disjoint, equally sized ProPhoto RGBA16 outputs for Adobe Standard v2 with
// Adobe Color at ISO 100 to 500. rgba receives the untouched import with
// detail and controlled receives the controlled Color render.
int32_t sg_q3_color_import(const uint8_t *bytes, size_t len, const uint8_t *profile,
                           size_t profile_len, uint16_t *rgba, uint16_t *controlled,
                           size_t width, size_t height, const uint8_t *table,
                           size_t table_len, const uint8_t *points, size_t points_len);

// Q3 untouched Adobe Color import detail, ISO 100 to 500 or 3200 to 12500.
int32_t sg_q3_import_detail(const uint8_t *bytes, size_t len, const uint8_t *profile,
                            size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                            const uint8_t *table, size_t table_len, const uint8_t *points,
                            size_t points_len);

// Controlled linear iPhone 18 Pro DNG, orientation 6, 6048 x 8064 upright.
// Static NUL-terminated rear camera model, or NULL for unsupported input.
const char *sg_iphone_profile_model(const uint8_t *bytes, size_t len);
// mono_neutral selects the calibration shoulder without a Look.
// replay_source skips local contrast and requires a Monochrome Look.
int32_t sg_iphone_sdr(const uint8_t *bytes, size_t len, const uint8_t *profile,
                      size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                      const uint8_t *table, size_t table_len, const uint8_t *points,
                      size_t points_len, bool monochrome, bool perturbed, bool mono_neutral, bool replay_source);

// The desktop GR III TIFF export and RenderPairs share these two calls.
// Same SDR layout and Look inputs. Query the oriented GR III crop first.
// Preflight for desktop exports. Import also needs a valid EXIF ISO.
bool sg_gr3_profile_supported(const uint8_t *bytes, size_t len, bool imported);
bool sg_gr3_dimensions(const uint8_t *bytes, size_t len, size_t *width, size_t *height);
// Detail import requires the measured ISO 500 layout and Adobe Color.
// Perturbed adds one stop to controlled renders only.
int32_t sg_gr3_sdr(const uint8_t *bytes, size_t len, const uint8_t *profile,
                   size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                   const uint8_t *table, size_t table_len, const uint8_t *points,
                   size_t points_len, bool monochrome, bool imported, bool detail_import, bool perturbed);

// Calibrated GR III replay inputs. Adobe Color import at 0 EV or controlled Monochrome at 0 or +1 EV.
int32_t sg_gr3_sdr_replay(const uint8_t *bytes, size_t len, const uint8_t *profile,
                          size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                          const uint8_t *table, size_t table_len, const uint8_t *points,
                          size_t points_len, bool imported, bool perturbed);

// Desktop 5D Mark IV profile exports require upright full-size ISO 100 CR2,
// standard or Dual Pixel. Leave imported, perturbed and color_detail false for 0 EV.
bool sg_5d4_profile_supported(const uint8_t *bytes, size_t len);

// Same SDR layout and Look inputs. Query the oriented 5D Mark IV crop first.
bool sg_5d4_dimensions(const uint8_t *bytes, size_t len, size_t *width, size_t *height);
// Perturbed applies +1 EV to controlled renders only. Color detail requires
// a controlled high-ISO Adobe Color render with high optical black levels.
// Replay sources retain the directional neutral and Monochrome calibration at 0 and +1 EV.
int32_t sg_5d4_sdr(const uint8_t *bytes, size_t len, const uint8_t *profile,
                   size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                   const uint8_t *table, size_t table_len, const uint8_t *points,
                   size_t points_len, bool monochrome, bool imported, bool perturbed, bool color_detail,
                   bool replay_source);

// Desktop preflight checks the original NEF layout, correction metadata and ISO 100.
bool sg_zr_profile_supported(const uint8_t *bytes, size_t len);

// Same SDR layout and Look inputs. Upright lossless Nikon ZR, 6048 × 4032 crop.
// perturbed selects +1 EV for controlled renders only.
int32_t sg_zr_sdr(const uint8_t *bytes, size_t len, const uint8_t *profile,
                  size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                  const uint8_t *table, size_t table_len, const uint8_t *points,
                  size_t points_len, bool monochrome, bool imported, bool perturbed);

// Desktop profile export requires compressed ISO 250 or lossless ISO 100.
bool sg_a7iv_profile_supported(const uint8_t *bytes, size_t len);

// Desktop Import Detail lens selection. 1 for the compressed FE 50mm F2.5 G,
// 2 for the lossless FE 24-105mm F4 G OSS, 0 for unsupported metadata.
int sg_a7iv_import_lens(const uint8_t *bytes, size_t len);

// Same SDR layout and Look inputs. α7 IV requires an upright 7008 × 4672 crop.
// perturbed selects +1 EV for controlled renders only.
// signed_noise requires a lossless ISO 12800 ARW, with either Adobe
// Monochrome or the Adobe Color import and its lens profile.
// Only import supplies LCP rows. Each row has five doubles, sorted by
// focal length in mm then APEX aperture, with three shading coefficients.
int32_t sg_a7iv_sdr(const uint8_t *bytes, size_t len, const uint8_t *profile,
                    size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                    const uint8_t *table, size_t table_len, const uint8_t *points,
                    size_t points_len, bool monochrome, bool signed_noise,
                    const double *rows, size_t row_count, bool zoom, bool perturbed);

// Directional Monochrome input for the calibrated replay, before local contrast.
int32_t sg_a7iv_sdr_replay(const uint8_t *bytes, size_t len, const uint8_t *profile,
                           size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                           const uint8_t *table, size_t table_len, const uint8_t *points,
                           size_t points_len, bool perturbed);

// Controlled neutral or Adobe Color with signed reconstruction on lossless ISO 12800.
int32_t sg_a7iv_sdr_noise(const uint8_t *bytes, size_t len, const uint8_t *profile,
                          size_t profile_len, uint16_t *rgba, size_t width, size_t height,
                          const uint8_t *table, size_t table_len, const uint8_t *points,
                          size_t points_len, bool perturbed);

// True only for a recognised Nikon ZR NEF declaring required distortion correction.
bool sg_nef_requires_warp(const uint8_t *bytes, size_t len);

// Synchronous calls, no allocation and no retained pointers. Caller owns
// aligned, non-overlapping buffers. 0 = success, 1 = invalid arguments.
int32_t sg_focus(const uint8_t *pixels, size_t byte_count, size_t width,
                 size_t height, size_t stride, double *result);

// 8 mixer bands (red through magenta), 3 primaries (RGB), 4 wheels
// (shadows, midtones, highlights, global). mix enables the hue adjustments.
// Output is 33^3 RGBA samples, red varying fastest. Counts are in elements.
int32_t sg_colour_cube(const sg_control *controls, size_t control_count,
                       uint32_t mix, double blending, double balance,
                       double shadow_tint, float *out, size_t out_count);

// Eight B&W Mix sliders in mixer order. Same RGBA layout as sg_colour_cube.
int32_t sg_gray_mix_cube(const double *controls, size_t control_count,
                         float *out, size_t out_count);

#ifdef __cplusplus
}
#endif
#endif
