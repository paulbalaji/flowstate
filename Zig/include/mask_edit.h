#ifndef FLOWSTATE_MASK_EDIT_H
#define FLOWSTATE_MASK_EDIT_H

#include "develop.h"

#ifdef __cplusplus
extern "C" {
#endif

// Reading, changing and drawing masks for the interface. Text is UTF-8,
// not terminated and borrowed from the handle.
typedef struct { const uint8_t *bytes; size_t count; } sg_text;

typedef struct {
    sg_text id, name;
    sg_text kind; // what a locked mask was made with, otherwise empty
    bool locked, enabled, invert;
    double amount; // 0..200
    size_t parts;
} sg_mask_item;
enum { SG_MASK_ADD, SG_MASK_SUBTRACT, SG_MASK_INTERSECT };
typedef struct {
    sg_text id, name;
    uint32_t combine;
    bool invert;
    bool editable; // false for a group, which has no gradient of its own
    sg_gradient gradient;
} sg_mask_part;
size_t sg_masks_count(const struct sg_masks *set);
// False when no mask would change a pixel. Then develop without the set.
bool sg_masks_active(const struct sg_masks *set);
bool sg_masks_item(const struct sg_masks *set, size_t mask, sg_mask_item *out);
// width and height are the photo's upright size before crop. Imported shapes need it.
bool sg_masks_part(const struct sg_masks *set, size_t mask, size_t part, size_t width, size_t height, sg_mask_part *out);

// The sliders to offer, in order. Unfinished ones are left out, so an index
// is only valid within one build. Names and groups are terminated and static.
typedef struct {
    const char *name, *group;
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
} sg_mask_action;
typedef struct {
    sg_mask_action action;
    uint32_t combine;
    size_t mask, part, to, slider;
    double value;
    sg_text text;
    const sg_gradient *gradient;
} sg_mask_change;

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
int32_t sg_masks_sync(const struct sg_masks *target, const struct sg_masks *before,
                      const struct sg_masks *after, struct sg_masks **out);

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
