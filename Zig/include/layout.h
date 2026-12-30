#ifndef FLOWSTATE_LAYOUT_H
#define FLOWSTATE_LAYOUT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// All dimensions are in window points. Layout calls return values by copy,
// have no side effects and take 0/1 flags. No retained objects or pointers.
typedef struct { double width, height; } sg_extent;
typedef struct {
    sg_extent minimum, initial;
    double thumbnail_min, thumbnail_max, thumbnail_default;
} sg_layout_defaults;

typedef struct {
    double left, right, canvas, gap, navigator, project;
    double toolbar_height, toolbar_spacing, thumbnail_rail, status_height;
    double strip, strip_gap, strip_inset;
    sg_extent strip_cell;
    uint32_t compact_toolbar;
} sg_workspace_metrics;

typedef struct {
    double cell, height, gap, inset;
    uint32_t columns;
} sg_grid_metrics;

typedef struct {
    double gap;
    uint32_t stacked;
} sg_comparison_metrics;

typedef struct {
    double histogram, toolbox, footer;
    double panel_inset;
    double wheel, single_wheel, detail_inset, detail_magnified;
} sg_inspector_metrics;

// right and top count from the stage's top right corner to the panel's.
typedef struct {
    double right, top, height;
    uint32_t tight;
} sg_floating_metrics;

sg_layout_defaults sg_layout_config(void);
// Places of the marks on a photo, in points from the top left of its frame.
typedef struct {
    double flag_x, top;                // the flag, and the top of the warning beside it
    double warning_right, warning_room; // from the right of the frame, and the width left for its words
    double lift;                       // from the bottom of the frame to whatever is at the bottom left
    double centre_y;
    uint32_t small;                    // the stack count takes its small form
} sg_mark_places;
// flag and warning share one row at the top. below is the height of what sits at the bottom left, 0 if nothing can.
sg_mark_places sg_place_marks(sg_extent frame, sg_extent photo, sg_extent flag, double warning, double below, double small, sg_extent centre);

// A flag lies on the photo without a plate, so its colour depends on what is under it.
enum { SG_FLAG_LIGHT = 1, SG_FLAG_DARK = 2, SG_FLAG_RED = 3 };
typedef struct { uint8_t ink; bool outlined; } sg_flag_look;
typedef struct { double x, y, width, height, corner; } sg_flag_area;   // fractions of the photo and corner luminance (-1 at 100%)
typedef struct { double light, dark, red; } sg_flag_inks;       // relative luminances
double sg_flag_corner(const uint8_t *rgba, size_t width, size_t height);
// rgba is a small copy of the photo or NULL. surface is the grey around it and behind a dimmed one, from 0 to 1.
// other is the opacity a rejected photo has when it is current, or when it isn't. Otherwise the same as opacity.
// last is how the same flag looked until now, zeroes at first. It keeps the flag from flickering.
sg_flag_look sg_flag_look_on(const uint8_t *rgba, size_t width, size_t height, sg_flag_area flag, double opacity,
                             double other, double surface, sg_flag_inks inks, bool rejected, sg_flag_look last);

sg_extent sg_initial_size(double available_width, double available_height);
sg_workspace_metrics sg_workspace_layout(double width, double height, uint32_t left, uint32_t right);
sg_grid_metrics sg_grid_layout(double width, double preferred, double viewport_height, uint8_t style);
sg_grid_metrics sg_review_layout(double width, double viewport_height, uint8_t style, size_t photos, double frame_width, double frame_height);
double sg_resize_thumbnail(double preferred, int32_t direction);
sg_comparison_metrics sg_comparison_layout(double width, double height,
                                           double image_width, double image_height,
                                           int32_t quarter_turns);
// All arguments in pixels, except the normalised centre and magnification.
typedef struct { double x, y, width, height; } sg_viewport;
sg_viewport sg_viewport_pixels(double width, double height, double screen_w, double screen_h,
                              double centre_x, double centre_y, int32_t zoom);
// Keeps a panel over the photo inside the stage, at most `height` tall. Close to
// any corner it snaps there. Pass 0, 0 for top right. A tight stage starts folded.
sg_floating_metrics sg_floating_layout(double width, double height, double panel_width, double panel_height,
                                       double right, double top, double margin);
sg_inspector_metrics sg_inspector_layout(double width, double height, double measured_panel_width);

#ifdef __cplusplus
}
#endif
#endif
