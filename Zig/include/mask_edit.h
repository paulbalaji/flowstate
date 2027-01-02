#ifndef FLOWSTATE_MASK_EDIT_H
#define FLOWSTATE_MASK_EDIT_H

#include "develop.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    float low, high, width;
    uint32_t count;
    float picks[5][3];
} sg_mask_limit;

typedef struct sg_limit_cache sg_limit_cache;
bool sg_masks_limited(const struct sg_masks *set);
bool sg_limits_bind(struct sg_masks *set, sg_limit_cache **cache, uint32_t width, uint32_t height, const uint8_t *rgba, bool dragging);
void sg_limits_end_drag(sg_limit_cache *cache);
size_t sg_limits_bytes(const sg_limit_cache *cache);
void sg_limits_release(sg_limit_cache *cache);
bool sg_mask_pick(const sg_mask_view *, const uint8_t *rgba, sg_mask_point start, sg_mask_point end, float rgb[3]);

// Reading, changing and drawing masks for the interface. Text is UTF-8,
// not terminated and borrowed from the handle.
typedef struct { const uint8_t *bytes; size_t count; } sg_text;

typedef struct {
    sg_text id, name;
    sg_text kind; // what a locked mask was made with, otherwise empty
    bool locked, enabled, invert;
    double amount; // 0..200
    size_t parts;
    const sg_mask_limit *limit;
} sg_mask_item;
enum { SG_MASK_ADD, SG_MASK_SUBTRACT, SG_MASK_INTERSECT };
typedef struct {
    sg_text id, name;
    uint32_t combine;
    bool invert;
    bool editable; // false for a group, brush (kind 2) or Subject (kind 3)
    sg_gradient gradient;
} sg_mask_part;
size_t sg_masks_count(const struct sg_masks *set);
// False when no mask would change a pixel. Then develop without the set.
bool sg_masks_active(const struct sg_masks *set);
bool sg_masks_change_saturation(const struct sg_masks *set);
bool sg_masks_change_exposure(const struct sg_masks *set, bool lower_only);
bool sg_masks_raise_shadows(const struct sg_masks *set, float global);
bool sg_masks_sharpen(const struct sg_masks *set);
bool sg_masks_same_coverage(const struct sg_masks *a, const struct sg_masks *b, size_t mask);
bool sg_masks_item(const struct sg_masks *set, size_t mask, sg_mask_item *out);
// width and height are the photo's upright size before crop. Imported shapes need it.
bool sg_masks_part(const struct sg_masks *set, size_t mask, size_t part, size_t width, size_t height, sg_mask_part *out);

// The sliders to offer, in order. Unfinished ones are left out, so an index
// is only valid within one build. Names and groups are terminated and static.
typedef struct {
    const char *name, *group, *field, *action;
    double lower, upper;
    uint32_t digits;
} sg_mask_slider;
bool sg_mask_slider_at(size_t slider, sg_mask_slider *out);
double sg_masks_value(const struct sg_masks *set, size_t mask, size_t slider);

typedef enum sg_mask_action : uint32_t {
    SG_MASK_NEW,        // gradient. Selects the new mask
    SG_MASK_APPEND,     // mask, gradient, combine. Selects the new part
    SG_MASK_RESHAPE,    // mask, part, gradient
    SG_MASK_COMBINE,    // mask, part, combine
    SG_MASK_INVERT_PART,// mask, part
    SG_MASK_DELETE_PART,// mask, part. The last part takes the mask with it
    SG_MASK_DUPLICATE,  // mask. Selects the copy
    SG_MASK_DELETE,     // mask
    SG_MASK_REORDER,    // mask, to: its position afterwards
    SG_MASK_RENAME,     // mask, text
    SG_MASK_ENABLE,     // mask. Toggles
    SG_MASK_INVERT,     // mask. Toggles
    SG_MASK_AMOUNT,     // mask, value
    SG_MASK_SLIDE,      // mask, slider, value
    SG_MASK_RESET,      // mask. Sliders and Amount
    SG_MASK_LIMIT,      // mask, limited, limit
} sg_mask_action;
typedef struct {
    sg_mask_action action;
    uint32_t combine;
    size_t mask, part, to, slider;
    double value;
    sg_text text;
    const sg_gradient *gradient;
    bool subject, limited;
    sg_mask_limit limit;
} sg_mask_change;

// A book retains only immutable heads and their shared parents. The drag
// and its live mask set have one owner. Render synchronously between inputs.
typedef struct sg_brush_book sg_brush_book;
typedef struct sg_brush_drag sg_brush_drag;
typedef struct sg_brush_node sg_brush_node;
typedef struct { float radius, feather, flow; uint32_t follow; } sg_brush_settings;
int32_t sg_brush_select(const struct sg_masks *, const sg_brush_book *, const sg_brush_book *,
                        sg_brush_node *lift, sg_brush_book **out);
sg_brush_node *sg_subject_create(size_t w, size_t h, const float *pixels, size_t stride);
bool sg_has_subject(const sg_brush_book *);
bool sg_brush_incomplete(const sg_brush_book *);
bool sg_mask_missing(const sg_brush_book *, const struct sg_masks *, size_t index);
uint8_t *sg_brush_pack(const sg_brush_book *, size_t *len);
int32_t sg_brush_unpack(const struct sg_masks *, const uint8_t *, size_t len, sg_brush_book **out);
void sg_brush_release(sg_brush_book *);
bool sg_brush_guided(const sg_brush_book *);
bool sg_brush_changes_edges(const sg_brush_book *, const struct sg_masks *);
// Borrowed from the book until it is released.
sg_brush_node *sg_brush_parent(const struct sg_masks *, const sg_brush_book *, size_t mask, size_t part);
sg_brush_drag *sg_brush_open(uint32_t w, uint32_t h, const uint8_t *rgba, sg_brush_node *parent);
void sg_brush_close(sg_brush_drag *);
sg_brush_drag *sg_brush_recorder(void);
bool sg_brush_down(sg_brush_drag *, sg_brush_settings);
void sg_brush_break(sg_brush_drag *);
int32_t sg_brush_input(sg_brush_drag *, const sg_mask_view *, sg_mask_point, float pressure);
int32_t sg_brush_lift(sg_brush_drag *, sg_brush_node *parent, sg_brush_node **out);
void sg_brush_node_release(sg_brush_node *);
int32_t sg_masks_node(const struct sg_masks *, sg_mask_action, size_t mask, size_t part,
                       uint32_t combine, const sg_brush_node *, struct sg_masks **out, size_t *selected, size_t *index);
bool sg_brush_bind(struct sg_masks *, const sg_brush_book *, uint32_t w, uint32_t h,
                   const uint8_t *rgba, sg_brush_drag *live);
bool sg_brush_bind_layer(struct sg_masks *, const sg_brush_book *, uint32_t w, uint32_t h,
                         const uint8_t *rgba, size_t mask);
uint64_t sg_brush_fit_bytes(const sg_brush_book *, uint32_t w, uint32_t h);
bool sg_brush_bind_fit(struct sg_masks *, const sg_brush_book *, uint32_t w, uint32_t h,
                       uint32_t native_w, uint32_t native_h, const uint8_t *rgba);
bool sg_brush_fit_matches(const struct sg_masks *owner, const sg_brush_book *);
bool sg_brush_borrow_fit(struct sg_masks *, const struct sg_masks *owner);
void sg_brush_changed(struct sg_masks *);

// Make a changed copy of a set, or of no masks when set is NULL. On success the
// caller releases *out. selected and part say what to select afterwards.
// 0 success, 1 null argument, 2 impossible change, 3 locked mask or record,
// 4 allocation failed. A locked mask can be deleted and moved, nothing else.
int32_t sg_masks_change(const struct sg_masks *set, const sg_mask_change *change,
                        struct sg_masks **out, size_t *selected, size_t *part);
// Auto Sync. Carry what changed between before and after over to target, by
// mask ID, and leave the target's other masks and settings alone. Any set may
// be NULL for no masks. Shapes keep their place on the picture you see, whichever
// way up the files are. Status 3 means that one is from a newer version.
// Removing the last swatch and choosing Off have identical saved records.
// skipped_limit reports an incompatible limit once per recipient.
int32_t sg_masks_sync(const struct sg_masks *target, const struct sg_masks *before,
                      const struct sg_masks *after, bool removing_last, bool *skipped_limit, struct sg_masks **out);

// Add a preset's masks after the target's own (NULL for none). One that is
// already there unchanged is not added again. They keep their place on the
// picture you see, whichever way up the file is. Status 3: one is from a newer version.
int32_t sg_masks_add(const struct sg_masks *target, const struct sg_masks *added, struct sg_masks **out);

// The masks of one Lightroom photo, whose shapes follow the sides of a file with
// this EXIF orientation. Masks that cannot be drawn are left out.
int32_t sg_masks_stored(const struct sg_masks *set, uint32_t orientation, struct sg_masks **out);

// Outlines on the photo in sg_develop_size pixels, as three runs of
// SG_MASK_RUN points: full, middle and no effect for a linear gradient, the edge
// and the start of the feather for a radial one (third run unused). A point that
// cannot be shown is NaN.
enum { SG_MASK_RUN = 97 };
int32_t sg_mask_outline(const sg_mask_view *view, const sg_gradient *gradient, sg_mask_point *points, size_t count);

// What a press at p would drag, or -1. The five handles come first, then the lines.
enum { SG_GRIP_FIRST_OPPOSITE = 6, SG_GRIP_SECOND_OPPOSITE = 7, SG_GRIP_FIRST_LINE = 8, SG_GRIP_SECOND_LINE = 9 };
int32_t sg_mask_grip(const sg_mask_view *view, const sg_gradient *gradient, sg_mask_point p, double tolerance);
// Like sg_mask_drag for any grip. The handle keeps its distance to the pointer.
int32_t sg_mask_pull(const sg_mask_view *view, sg_gradient *gradient, uint32_t grip,
                     sg_mask_point from, sg_mask_point to, bool shift);

// Coverage as premultiplied sRGB RGBA8 in one colour, or as opaque grey when
// colour is NULL. count is output width * height * 4 bytes.
int32_t sg_masks_paint(struct sg_masks *set, size_t mask, const sg_mask_view *view,
                       const float colour[4], uint8_t *rgba, size_t count);

#ifdef __cplusplus
}
#endif
#endif
