#ifndef FLOWSTATE_KERNELS_H
#define FLOWSTATE_KERNELS_H

#include <stdint.h>
#include "preview_numbers.h"
#include <stddef.h>
#include <stdbool.h>
#include "shortcut.h"
#include "layout.h"
#include "slider.h"
#include "workspace.h"
#include "selection.h"
#include "compare.h"
#include "capture.h"
#include "recovery.h"
#include "folders.h"
#include "delivery.h"
#include "histogram.h"
#include "render.h"
#include "crop.h"
#include "develop.h"
#include "mask_edit.h"
#include "project.h"
#include "model.h"
#include "projects.h"
#include "jobs.h"
#include "lens.h"
#include "meter.h"
#include "panorama.h"
#include "double.h"

#ifdef __cplusplus
extern "C" {
#endif

// Upright width, height, optical centre x/y, active radius and four radial
// coefficients per RGB channel. Unsupported files leave the result untouched.
bool sg_q3_geometry(const uint8_t *bytes, size_t len, double values[17]);
bool sg_zr_rectilinear(const uint8_t *bytes, size_t len, double values[17]);

// iPhone 18 Pro linear DNG. Preflight checks the layout and
// embedded Apple profile without decoding tiles. 1 means unsupported layout,
// 3 means a recognised file has an invalid embedded profile.
int32_t sg_iphone_import_check(const uint8_t *raw, size_t len);
// Q3 reference TIFFs require the 60 MP layout at ISO 100 to 50000 (import detail to 500)
// and a matching Adobe Standard v2 DCP. The built-in profiles have no ISO limit.
bool sg_q3_profile_supported(const uint8_t *bytes, size_t len, bool imported);
bool sg_q3_profile_v2(const uint8_t *dcp, size_t len);

// Full camera JPEG length, zero to use the container, -1 for a mismatched crop.
intptr_t sg_camera_preview(const uint8_t *bytes, size_t len, size_t *start);

// Prepare supported originals. The frame owns RGB16, black calibration
// and, when another interpolation is needed, a copy of the compressed RAW.
// ProRAW may also retain its embedded profile. The caller may release
// the input bytes when preparation returns.
// 1 means another camera or layout, 5 a damaged file, 9 an unsupported reference detail setting,
// 11 a multiple exposure, 12 a High Efficiency NEF and 13 an unsupported required correction.
// On success (0) the caller owns *out. Release each handle once, after
// outstanding reads finish. On failure *out is unchanged.
typedef struct sg_raw_frame sg_raw_frame;
typedef struct {
    bool imported;
    bool detail;
    bool lens;
    bool signed_noise;
    bool zoom;
    bool srgb; // Q3 directional reference only
    bool built_in; // No alternative reference interpolation after decode
    bool keeps_sensor; // For one sg_raw_clean soon after, which then needn't unpack the file again
    const double *shading_rows; // borrowed during prepare, five doubles per row
    size_t row_count;
} sg_raw_input;
// Preparation and colour noise reduction return 14 on a graphics failure.
#define SG_RAW_GRAPHICS_FAILURE 14
#define SG_RAW_DAMAGED 17
int32_t sg_raw_prepare(const uint8_t *bytes, size_t len, const sg_raw_input *options, sg_raw_frame **out,
                       size_t *width, size_t *height);
// EXIF orientation of a file-calibrated DNG, or zero for another reader.
uint16_t sg_dng_orientation(const sg_raw_frame *frame);
// Static explanation for a DNG refusal, or NULL for another status.
const char *sg_raw_problem(int32_t status);
// The same photo from its mosaic without the noise, only for sg_noise below.
// Pass the bytes given to sg_raw_prepare. Keep source alive until
// sg_raw_release(*out). *out stays NULL for a file without a Bayer mosaic. Returns
// 9 once cancelled says so, which it is asked before the samples are cleaned.
int32_t sg_raw_clean(sg_raw_frame *source, const uint8_t *bytes, size_t len, bool (*cancelled)(void), sg_raw_frame **out);
bool sg_raw_cleans(const sg_raw_frame *frame);
struct sg_masks;
// Noise mixes the cleaned photo into the other one. Masks can add to amount or
// take away from it. The last three are Colour Noise.
typedef struct {
    const sg_raw_frame *clean;
    float amount;
    struct sg_masks *masks;
    float colour, detail, smoothness;
} sg_noise;
// Mix into a frame that nobody else holds, after Colour Noise and before
// repairs. After a failure only release it.
int32_t sg_raw_mix(sg_raw_frame *frame, const sg_noise *noise);
// Reduce the photo so that sg_raw_stage can draw any setting of Noise.
int32_t sg_raw_reduce_stages(const sg_raw_frame *source, size_t width, size_t height,
                             const sg_noise *noise, sg_raw_frame **out);
// Keep source alive until sg_raw_release(*out).
int32_t sg_raw_stage(const sg_raw_frame *source, float amount, struct sg_masks *masks, sg_raw_frame **out);
// Filter native colour before reducing or rendering. Keep source alive until
// sg_raw_release(*out). Pass zero chroma in subsequent Develop settings.
int32_t sg_raw_colour(const sg_raw_frame *source, float amount, float detail, float smoothness, sg_raw_frame **out);
// Apply once to a newly prepared frame owned only by this export.
int32_t sg_raw_export_colour(sg_raw_frame *frame, float amount, float detail, float smoothness);
// A frame with the repairs in its own colour, before white balance, exposure and
// every other control. Works on native and reduced frames. Keep source alive
// until sg_raw_release(*out). Status as sg_spots_read and sg_spots_choose.
struct sg_spots;
// Optional previous result on this source. Reuse only for a single change.
typedef struct { const sg_raw_frame *frame; const struct sg_spots *spots; } sg_repair_change;
int32_t sg_raw_repair(const sg_raw_frame *source, const struct sg_spots *repairs,
                      const sg_repair_change *change, sg_raw_frame **out);
// Area-average for Fit, up to native size. Round the short edge to the nearest pixel.
// For built-in profiles, release the source after reduction. The preview
// owns its camera averages and never retains the full frame. Use a distinct output slot.
int32_t sg_raw_reduce(const sg_raw_frame *source, size_t width, size_t height,
                      sg_raw_frame **out);
// Change native colour noise and reduce directly from the untouched original.
int32_t sg_raw_colour_reduce(const sg_raw_frame *source, size_t width, size_t height,
                             float amount, float detail, float smoothness, sg_raw_frame **out);
// For sg_raw_render only. Cache the reference colour transform and Develop results.
int32_t sg_raw_reference_reduce(const sg_raw_frame *source, size_t width, size_t height,
                                sg_raw_frame **out);
// From a reduced preview, draw the area under the eyedropper using fractions
// (left, top, right, bottom) of the shown picture. Only the crop, rotation,
// Transform and distortion of settings count. 3 if the area is not in the photo.
int32_t sg_raw_meter_area(const sg_raw_frame *source, const sg_develop_settings *settings,
                          const double sides[4], sg_raw_frame **out, size_t size[2]);
bool sg_raw_partial_damage(const sg_raw_frame *frame);
bool sg_raw_primary_only(const sg_raw_frame *frame);
bool sg_raw_lens_warning(const sg_raw_frame *frame);
const char *sg_raw_iso_warning(const sg_raw_frame *frame);
bool sg_raw_estimated(const sg_raw_frame *frame);
bool sg_raw_estimated_white(const sg_raw_frame *frame);
const char *sg_raw_camera(const sg_raw_frame *frame);
void sg_raw_release(sg_raw_frame *frame);
// Reduced, unrepaired frames only. Pass a null buffer to query the size.
size_t sg_raw_store(const sg_raw_frame *, size_t native_width, size_t native_height, uint8_t *buffer, size_t size);
sg_raw_frame *sg_raw_restore(uint8_t *buffer, size_t size, size_t dimensions[4]);

// Zero-initialise for As Shot at 0 EV. For a custom white supply both
// temperature in K (2000..50000) and tint (-150..150). The As Shot
// white sets the channel gain limits for extreme selections.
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

// Borrowed id<MTLLibrary> shared by preview and presentation.
void *sg_metal_library(void);
bool sg_metal_warm(void);
bool sg_metal_ready(void);

// Use one preview per picture and one render at a time. For RAW, lend
// a reduced frame until release. Leave *input untouched. For RGB, pass
// NULL for frame and fill *input once with linear ProPhoto f32 triples.
// edge is the original long edge. Output is packed ProPhoto RGBA16.
// Preparation or rendering returns NULL on failure. Consume the borrowed
// output before the next render or release. Query size with sg_develop_size.
typedef struct sg_preview sg_preview;
sg_preview *sg_preview_prepare(size_t width, size_t height, size_t edge,
                               const sg_raw_frame *frame, float **input);
const uint16_t *sg_preview_render(sg_preview *preview, const sg_raw_settings *settings,
                                  double *gpu_seconds);
void sg_preview_release(sg_preview *preview);

typedef enum { SG_WB_MANUAL, SG_WB_AS_SHOT, SG_WB_AUTO, SG_WB_UNSUPPORTED } sg_white_mode;
sg_white_mode sg_preset_white_mode(const char *mode);

// Pass the complete UTF-8 XMP or .lrtemplate file (8 MiB maximum).
// On success the handle owns the settings, masks, curves and key strings.
// The file buffer can be released immediately. Errors leave *out null.
// 1 invalid argument, 2 malformed file, 3 invalid table, 4 allocation failure.
typedef struct sg_preset sg_preset;
// The app keeps valid fields and lists omissions. The strict reader below
// rejects an invalid recipe. Status 5 means an unverified catalogue process.
typedef enum { SG_STRICT, SG_XMP, SG_TEMPLATE, SG_CATALOGUE } sg_preset_source;
typedef struct {
    const char *title, *group;
    sg_white_mode mode;
    bool treatment, crop;
} sg_preset_details;
typedef struct { const char *key; double value; bool adapted; } sg_preset_slider;
int32_t sg_preset_translate(sg_preset_source source, const uint8_t *bytes, size_t len, sg_preset **out);
// Convert manual framing once the destination shape is known.
bool sg_manual_fits(double width, double height, const sg_develop_settings *settings);
bool sg_exif_mirrored(int64_t tag);
bool sg_preset_axes(double width, double height, int64_t orientation, double *rotation, double *scale, double *x, double *y);
bool sg_preset_inset(const sg_preset *preset, double width, double height, int64_t orientation, sg_crop_frame *frame);
sg_preset_details sg_preset_info(const sg_preset *preset);
const sg_preset_slider *sg_preset_control(const sg_preset *preset, size_t index);
const char *sg_preset_requested(const sg_preset *preset, size_t index);
int32_t sg_preset_read(const uint8_t *bytes, size_t len, sg_preset **out);
const sg_raw_settings *sg_preset_settings(const sg_preset *preset);
// Map catalogue metadata or the profile fields of a preset. Absent strings
// may be NULL. The selection is SG_COLOUR or SG_MONOCHROME.
typedef struct { int32_t selection; bool replaced; } sg_profile_mapping;
sg_profile_mapping sg_map_profile(const char *profile, const char *name, const char *group,
                                  const char *camera, bool grayscale, bool table_monochrome);
// Final editable sliders when creative profile strength was translated.
// Colour adjusts Saturation. Monochrome adjusts Contrast and the Aqua and Blue bands.
const sg_develop_settings *sg_preset_adapted(const sg_preset *preset);
int32_t sg_preset_profile(const sg_preset *preset);
// Borrowed original name when replaced, otherwise NULL.
const char *sg_preset_unavailable_profile(const sg_preset *preset);
// Enumerate Lightroom keys, and mask names from zero until NULL. An applied
// zero is an explicit reset. Omitted settings retain their default values.
const char *sg_preset_key(const sg_preset *preset, bool applied, size_t index);
void sg_preset_release(sg_preset *preset);

// Borrowed XMP packet, or NULL when absent or unreadable.
const uint8_t *sg_dng_packet(const uint8_t *bytes, size_t len, size_t *size);

// Upright opaque ProPhoto RGBA16. Supply output dimensions from
// sg_develop_size and space for width * height * 4 codes. Exposure and
// white balance precede the selected profile and Develop adjustments.
// Missing camera calibration returns 4. No external profile or fallback.
enum { SG_COLOUR = 1, SG_MONOCHROME = 2 };
int32_t sg_raw_profile(const sg_raw_frame *frame, int32_t selection,
                       uint16_t *rgba, size_t width, size_t height,
                       const sg_raw_settings *settings);
// Check potential candidates again with the decoded frame.
bool sg_raw_needs_fit(const sg_raw_frame *frame, double iso);
// Same render before delivery with dimension-preserving settings.
// Supply width * height * 3 floats for
// upright linear ProPhoto RGB.
int32_t sg_raw_profile_linear(const sg_raw_frame *frame, int32_t selection,
                              float *pixels, size_t count, const sg_raw_settings *settings);

// Upright pixel before Develop geometry. Pick a 7 by 7 patch in camera
// space, including for Monochrome. Update only the white balance on success.
// 1 missing argument, 2 outside frame, 4 missing calibration, 8 unusable patch.
int32_t sg_raw_pick_white(const sg_raw_frame *frame, size_t x, size_t y, sg_raw_settings *settings);

// Initialise the sliders within their ranges at 0 EV. As Shot always
// uses the capture white, including outside these ranges. Set
// custom_white when either slider moves, preserving the other value.
// With custom_white false both slider values are ignored. Pass NULL and
// zero for sg_raw_profile or for the embedded ProRAW treatment.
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
// Exposure interpolates the calibrated responses at both sizes.
// Output is upright opaque ProPhoto RGBA16. Reduced frames share the colour
// interpolation and omit native-scale detail. Discard output on failure.
int32_t sg_raw_render(const sg_raw_frame *frame, const uint8_t *profile,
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

// Native rectangles use integer pixels from the top left of the finished crop.
// Exactly one of camera and picture supplies the original. Output is ProPhoto RGBA16.
typedef struct { size_t x, y, width, height; } sg_region;
// Optional for pans. Zero initially except for permission to keep the
// whole frame. One serial owner must release on any change to the
// original or edits. Never retain settings pointers.
typedef struct { float *pixels; sg_region rect; float floor; bool whole; } sg_scene;
void sg_scene_release(sg_scene *scene);
// Borrow completed scene maps only for the same original and edits.
typedef struct sg_guides sg_guides;
int32_t sg_native_region(const sg_raw_frame *camera, const sg_raw_settings *raw,
                         const uint16_t *picture, const sg_rgb_settings *rgb,
                         size_t width, size_t height, sg_region region, uint16_t *output, sg_scene *scene, const sg_guides *maps);
// One serial owner. Retain the camera until release. Output has the
// prepared region's dimensions. False means the guides no longer apply.
sg_guides *sg_guides_prepare(const sg_raw_frame *frame, const sg_raw_settings *raw, sg_region region, bool allow_scene);
// The preparing task can complete the deferred scene while the serial
// owner draws local edits. Keep the handle alive until both finish.
bool sg_guides_complete(sg_guides *guides, const sg_raw_settings *raw);
// fit is the whole photo, reduced. Glow needs it, everything else ignores it.
// Pass noise as for sg_preview_section.
bool sg_guides_texture(sg_guides *guides, const sg_raw_settings *raw, sg_preview *fit, const sg_noise *noise, void *target);
bool sg_guides_render(sg_guides *guides, const sg_raw_settings *raw, uint16_t *output);
void sg_guides_release(sg_guides *guides);
// A live section borrows the original for the lifetime of the preview. rect is
// in the edited photo, and the edits can turn, crop and transform it.
bool sg_preview_local(const sg_develop_settings *edits);
sg_preview *sg_preview_region(const sg_raw_frame *frame, sg_region rect);
// Draw that section. fit is the whole photo, reduced. Only Glow needs it.
// Pass noise only when it differs from the frame's own.
bool sg_preview_section(sg_preview *section, const sg_raw_settings *settings, sg_preview *fit, const sg_noise *noise, void *target);

// Decode opaque ProPhoto samples once into the prepared input. False for
// transparency. Draw into a caller-owned, writable RGBA16Unorm MTLTexture
// of the exact edited size. The command has completed when the call returns.
bool sg_preview_decode(float *input, const uint16_t *source, size_t width, size_t height);
bool sg_preview_texture(sg_preview *preview, const sg_raw_settings *settings, void *target);
// Only a live brush may reuse its last texture with unchanged settings.
// Returns the output bounds written, or empty bounds for a full redraw.
typedef struct { uint32_t x, y, right, bottom; } sg_brush_region;
bool sg_rgb_texture(sg_preview *preview, const sg_rgb_settings *settings, void *target, sg_brush_region *reuse);

// Same Develop stages for a finished RGB picture. Source and output are
// tightly packed ProPhoto RGBA16 with premultiplied alpha. They may
// start at the same address, but must otherwise be disjoint. All reads
// finish before encoding. Geometry alone moves the alpha. Query
// sg_develop_size for the output dimensions.
// 0 = success, 1 = null, 2 = invalid layout, 5 = memory, 7 = processing,
// 8 = invalid settings, 9 = cancelled. Discard output on failure.
int32_t sg_rgb_look(const uint16_t *source, size_t width, size_t height,
                    size_t full_long_edge, const sg_rgb_settings *settings,
                    uint16_t *rgba, size_t out_width, size_t out_height);

// The same repairs in place on a finished picture, tightly packed ProPhoto RGBA16.
int32_t sg_rgb_repair(uint16_t *pixels, size_t width, size_t height, size_t full_long_edge,
                      const struct sg_spots *repairs);
// Copy a large buffer. The two share memory until either is written.
void *sg_pages_copy(const void *source, size_t count);
void sg_pages_release(void *copy, size_t count);

// Reduce an original with the export weights, without a full linear buffer.
// read supplies width * rows ProPhoto RGBA16 pixels from the top, or cancels.
int32_t sg_rgb_reduce(const void *context,
                      bool (*read)(const void *context, size_t first, size_t rows, uint16_t *pixels),
                      size_t width, size_t height, uint16_t *out, size_t out_width, size_t out_height);

size_t sg_raw_maximum_sites(void);
// Sensor sites before crop, or zero if the header is incomplete or unknown.
size_t sg_raw_sites(const uint8_t *bytes, size_t len);
// Check the camera layout behind an embedded preview without decoding pixels.
int32_t sg_raw_check(const uint8_t *bytes, size_t len);
// A recognised RAW with invalid storage or an incomplete picture.
bool sg_raw_damaged(const uint8_t *bytes, size_t len);
bool sg_dng_digest(const uint8_t *bytes, size_t len, bool check_clock, uint8_t out[32]);

bool sg_r6_dimensions(const uint8_t *bytes, size_t len, size_t *width, size_t *height);
const char *sg_iphone_profile_model(const uint8_t *bytes, size_t len);
bool sg_gr3_profile_supported(const uint8_t *bytes, size_t len, bool imported);
bool sg_5d4_profile_supported(const uint8_t *bytes, size_t len, bool imported);
bool sg_zr_profile_supported(const uint8_t *bytes, size_t len, bool imported);
bool sg_a7iv_profile_supported(const uint8_t *bytes, size_t len, bool imported);

// Desktop Import Detail lens selection. 1 for the compressed FE 50mm F2.5 G,
// 2 for the lossless FE 24-105mm F4 G OSS, 0 for unsupported metadata.
int sg_a7iv_import_lens(const uint8_t *bytes, size_t len);
// True only for a recognised Nikon ZR NEF declaring required distortion correction.
bool sg_nef_requires_warp(const uint8_t *bytes, size_t len);

// Synchronous calls, no allocation and no retained pointers. Caller owns
// aligned, non-overlapping buffers. 0 = success, 1 = invalid arguments.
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
