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

// A v1 JSON record is a snapshot. Use one handle per photo and render
// size. Do not render and update a handle concurrently. Input bytes are
// copied. On failure keep the prior record intact, including newer versions.
// 0 success, 1 null argument, 2 invalid record/layout, 3 locked record,
// 4 allocation failed. On 3 read returns a handle for exact JSON retrieval
// and release only. Only release handles from sg_masks_read.
struct sg_masks;
int32_t sg_masks_read(const uint8_t *bytes, size_t len, struct sg_masks **out);
const uint8_t *sg_masks_json(struct sg_masks *set, size_t *len); // borrowed
void sg_masks_release(struct sg_masks *set);

// Optional warm-up. Reuse the previous snapshot's unchanged weights.
// width and height are the uncropped upright input, in pixels.
int32_t sg_masks_prepare(struct sg_masks *set, const struct sg_masks *previous,
                         size_t width, size_t height);

typedef struct {
    uint32_t style; // 0 diffusion, 1 bloom, 2 halation, 3 motion, 4 streak
    float amount, range, spread, warmth; // 0 to 100, warmth signed
    float direction, softness; // -180 to 180 degrees, 0 to 100
    bool enabled; // defaults to true. Disabled entries keep their slot and Amount.
} sg_glow;

enum { SG_MAX_GLOWS = 5 }; // one of each style
typedef struct {
    uint32_t count;
    sg_glow entries[SG_MAX_GLOWS]; // independent, order has no effect
} sg_glow_list;

enum { SG_GLOW_SELECT, SG_GLOW_ADD, SG_GLOW_REMOVE, SG_GLOW_RESET, SG_GLOW_TOGGLE };
// Glows go by their style. Returns the style to show next.
uint32_t sg_glow_edit(sg_glow_list *, uint32_t selected, uint32_t command, uint32_t style);

typedef struct { float amount, size; uint32_t kind; } sg_stock_grain;
sg_stock_grain sg_film_grain(const char *key, float amount);

// Borrow the immutable table for the duration of a render.
typedef struct {
    const struct sg_film_table *table;
    uint64_t serial;
    float strength;
    const float *paper; // borrowed with the table, null on colour films
} sg_film_profile;
bool sg_film_build(const char *key, double push, const float *mix, bool finished, sg_film_profile *out);
void sg_film_release(const struct sg_film_table *table);

// Use sg_develop_defaults before setting individual sliders. All amounts in
// slider units, signed percentages except where indicated.
typedef struct {
    float contrast, whites, blacks, highlights, shadows;
    sg_glow_list glow;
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
    double upright[9]; // forward map of the lens-corrected unit square
    // Upright framing from sg_render_framing. Preserve fractional edges.
    double crop[4]; // normalised left, top, right, bottom
    double straighten; // degrees
    uint32_t sensor_orientation; // EXIF 1-8 for unstraightened imports, otherwise 0
    uint32_t turns; // clockwise quarter turns after framing
    double crop_ratio, centre_x, centre_y; // ratio crop after Transform if no framing
    size_t edge; // long edge limit, zero for original size
    float vignette, midpoint, roundness, feather, vignette_highlights;
    uint32_t vignette_style; // 1 highlight priority, 2 colour priority, 3 paint overlay
    float grain, size, roughness;
    uint32_t grain_type; // Standard, Speckled, Coarse, Night Colour
    sg_stock_grain film_grain;
    struct {
        float shadow_tint;
        float hue[3], saturation[3]; // red, green, blue primaries
    } calibration;
    struct sg_masks *masks; // one handle per photo and concurrent render
    sg_film_profile film;
} sg_develop_settings;

// Orientation is the EXIF value recorded with the mask, 1 if upright.
// Screen points are pixels in sg_develop_size output, top left origin.
typedef struct {
    size_t width, height;
    const sg_develop_settings *settings;
    uint32_t orientation;
} sg_mask_view;
typedef struct { double x, y; } sg_mask_point;
enum { SG_MASK_LINEAR, SG_MASK_RADIAL };
typedef struct {
    uint32_t kind;
    sg_mask_point a, b; // linear start/end or radial centre/radii
    double angle, feather; // clockwise degrees, fraction 0..1
} sg_gradient;
enum { SG_MASK_CREATE, SG_MASK_MOVE, SG_MASK_FIRST, SG_MASK_SECOND, SG_MASK_ROTATE, SG_MASK_FEATHER };
typedef struct { sg_mask_point move, first, second, rotate, feather; } sg_mask_points;
int32_t sg_mask_handles(const sg_mask_view *view, const sg_gradient *gradient, sg_mask_points *out);
// Return the nearest handle code within tolerance in output pixels or -1.
int32_t sg_mask_hit(const sg_mask_view *view, const sg_gradient *gradient,
                    sg_mask_point p, double tolerance);
// Pass the original gradient and mouse-down point for each drag update.
// Create needs just the kind in a zeroed gradient. No change on failure.
int32_t sg_mask_drag(const sg_mask_view *view, sg_gradient *gradient, uint32_t handle,
                     sg_mask_point from, sg_mask_point to, bool shift);
// One mask by zero-based index before amount and enabled. count is output
// width * height. A value of one means fully selected, zero unselected.
int32_t sg_masks_overlay(struct sg_masks *set, size_t index, const sg_mask_view *view,
                         float *weights, size_t count);
typedef struct { double x, y, end_x, end_y; } sg_guide;
bool sg_perspective_guides(const sg_guide *lines, size_t count, double aspect, double result[9]);
// Packed greyscale pixels, each side 64..512. No change on failure.
bool sg_perspective_auto(const uint8_t *grey, size_t w, size_t h, double result[9]);

void sg_develop_defaults(sg_develop_settings *out);
// Query the packed output dimensions before applying crop, rotation or resize.
int32_t sg_develop_size(size_t width, size_t height, const sg_develop_settings *settings,
                        size_t *out_width, size_t *out_height);
// Whether Transform, Distortion or their crop shows another part of the photo
// than the given rendering version did.
bool sg_develop_moved(size_t width, size_t height, const sg_develop_settings *settings, uint32_t version);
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
// One contrast value per pixel, measured once from the edited RGB guide.
int32_t sg_spot_contrast(const float *rgb, size_t count, size_t w, size_t h, float *contrast);
// Threshold 0..1. One output byte per contrast value.
int32_t sg_visualise_spots(const float *contrast, size_t count, float threshold, uint8_t *plane);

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
