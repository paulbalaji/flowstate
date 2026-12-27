#ifndef FLOWSTATE_DEVELOP_H
#define FLOWSTATE_DEVELOP_H

#include "curve.h"
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    double hue;
    double saturation;
    double luminance;
} sg_control;

typedef struct {
    const sg_curve_point *points; // increasing x in [0,1], hold y outside the knots
    size_t count; // zero for identity
} sg_develop_curve;

// Use sg_develop_defaults before setting individual sliders. All amounts in
// slider units, signed percentages except where indicated.
typedef struct {
    float contrast, whites, blacks, highlights, shadows;
    float regions[4]; // shadows, darks, lights, highlights
    float splits[3]; // increasing percentages
    sg_develop_curve curves[4]; // composite, red, green, blue
    sg_control mixer[8]; // red, orange, yellow, green, aqua, blue, purple, magenta
    float grey_mix[8]; // same order, nonzero selects B&W
    bool black_and_white; // convert even with a neutral mix
    float vibrance, saturation;
    sg_control grading[4]; // shadows, midtones, highlights, global. Hue in degrees
    float blending, balance;
    float texture, clarity, dehaze;
    float luminance, luma_detail, luma_contrast, chroma, chroma_detail, smoothness;
    float sharpen, radius, detail, masking;
    float distortion, lens_amount, lens_midpoint;
    float vertical, horizontal, rotation, aspect, scale, offset_x, offset_y;
    // Upright framing from sg_render_framing. Preserve fractional edges.
    double crop[4]; // normalised left, top, right, bottom
    double straighten; // degrees
    uint32_t sensor_orientation; // 1/3/6/8 for unstraightened imports, otherwise 0
    uint32_t turns; // clockwise quarter turns after framing
    double crop_ratio, centre_x, centre_y; // ratio crop after Transform if no framing
    size_t edge; // long edge limit, zero for original size
    float vignette, midpoint, roundness, feather, vignette_highlights;
    uint32_t vignette_style; // 1 highlight priority, 2 colour priority, 3 paint overlay
    float grain, size, roughness;
    uint32_t grain_type; // Standard, Speckled, Coarse, Soft Colour, Night Colour
    struct {
        float shadow_tint;
        float hue[3], saturation[3]; // red, green, blue primaries
    } calibration;
} sg_develop_settings;

void sg_develop_defaults(sg_develop_settings *out);
// Query the packed output dimensions before applying crop, rotation or resize.
int32_t sg_develop_size(size_t width, size_t height, const sg_develop_settings *settings,
                        size_t *out_width, size_t *out_height);
// In place, linear ProPhoto RGB. count is input width * height * 3 floats.
// The result occupies the first out_width * out_height * 3 floats.
// full_long_edge is the original long edge in pixels, before preview scaling.
// All buffers are disjoint and borrowed until return. Discard on failure.
// 0 success, 1 null argument, 2 invalid layout, 7 processing error.
int32_t sg_develop(float *pixels, size_t count, size_t width, size_t height,
                   size_t full_long_edge, const sg_develop_settings *settings);

// Repairs on the original, before every control. See sg_raw_repair and
// sg_rgb_repair in grain.h.
// Set original to [upright width, height] before editing a reduced image.
// Records without dimensions can only be used on the native image.
// Status 1 null, 2 invalid, 3 locked version (preserve original bytes),
// 4 allocation failed, 5 no suitable source, 6 missing stroke blob.
// sg_spots_choose and both repairs return SG_SPOT_TOO_LARGE
// if a repair's bounding rectangle exceeds 1% of the uncropped frame.
// Include the target dab and all stroke points at full brush diameter
// (including scale), before clipping, pressure, erasing or pixel rounding.
enum { SG_SPOT_TOO_LARGE = 8 };
typedef struct { const uint8_t *data; size_t len; } sg_spot_blob;
int32_t sg_spots_read(const uint8_t *json, size_t len, const sg_spot_blob *blobs,
                      size_t count, struct sg_spots **out);
const uint8_t *sg_spots_entry(struct sg_spots *, size_t index, size_t *len);
const uint8_t *sg_spots_blob(const struct sg_spots *, size_t index, size_t stroke, size_t *len);
void sg_spots_release(struct sg_spots *);
// Explicit edit. Use SIZE_MAX for all. Supply a 1024 px long edge guide
// (native size if smaller). On failure no source changes. Save the new JSON
// before releasing. No concurrent readers during choose.
int32_t sg_spots_choose(struct sg_spots *, size_t index, const float *guide,
                        size_t count, size_t w, size_t h, size_t full_edge, size_t *failed);
// One float per pixel, threshold 0..1. count always counts RGB floats.
int32_t sg_visualise_spots(const float *rgb, size_t count, size_t w, size_t h,
                           float threshold, float *plane);

typedef struct { double x, y; } sg_spot_point;
typedef struct { size_t width, height; const sg_develop_settings *settings; uint32_t orientation; } sg_spot_view;
typedef struct { sg_spot_point target, source; double size; } sg_spot_pin;
typedef struct { sg_spot_point target, source, resize; } sg_spot_points;
enum { SG_SPOT_CREATE, SG_SPOT_TARGET, SG_SPOT_SOURCE, SG_SPOT_RESIZE };
// View dimensions before crop. Display points and tolerance in output pixels.
// Pin positions in original fractions, size is diameter / original long edge.
int32_t sg_spot_handles(const sg_spot_view *, const sg_spot_pin *, sg_spot_points *);
bool sg_spot_outline(const sg_spot_view *, sg_spot_point from, sg_spot_point to, double diameter,
                     sg_spot_point *out, size_t count);
int32_t sg_spot_hit(const sg_spot_view *, const sg_spot_pin *, sg_spot_point at, double tolerance);
int32_t sg_spot_drag(const sg_spot_view *, sg_spot_pin *, uint32_t action,
                     sg_spot_point from, sg_spot_point to);

// One private draft per gesture update. Discard it on failure. Add accepts
// output pixels, anchors the stroke at the first point and leaves its source
// for sg_spots_choose. Read back the JSON and blobs only after success.
typedef struct { sg_spot_pin pin; float feather, opacity; bool clone; } sg_repair;
size_t sg_spots_count(const struct sg_spots *);
bool sg_spots_item(const struct sg_spots *, size_t index, sg_repair *);
int32_t sg_spots_pick(const struct sg_spots *, const sg_spot_view *, sg_spot_point at,
                      double tolerance, size_t selected, size_t *index);
enum { SG_REPAIR_ADD, SG_REPAIR_UPDATE, SG_REPAIR_DELETE, SG_REPAIR_FIT };
int32_t sg_spots_edit(struct sg_spots *, const sg_spot_view *, uint32_t action,
                      size_t index, sg_repair, const sg_spot_point *path, size_t count);

// Row-major linear ProPhoto to output RGB, with white mapped to (1,1,1).
// For display, supply the screen's own matrix in the same convention.
// Map in place after Develop, before the output transfer function.
// count is width * height * 3 floats. Result is linear destination RGB.
// 0 success, 1 null argument, 2 invalid layout or matrix, 7 processing error.
int32_t sg_deliver(float *pixels, size_t count, size_t width, size_t height,
                   const double matrix[9]);

#ifdef __cplusplus
}
#endif
#endif
