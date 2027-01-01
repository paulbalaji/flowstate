#ifndef FLOWSTATE_WORKSPACE_H
#define FLOWSTATE_WORKSPACE_H
#include "shortcut.h"

#ifdef __cplusplus
extern "C" {
#endif

// One value per project, owned by the host. No retained pointers.
typedef struct {
    double thumbnail;
    uint8_t lights, grid_style, info;
    bool develop, loupe, crop, healing, sampling, clipping, compare, before, auto_sync;
    bool sidebar, inspector, toolbar, strip, full;
    uint8_t zoom, previous_zoom;
    bool masking, close_up;
} sg_workspace;

sg_workspace sg_workspace_init(void);
// True means the engine consumed the action. Other commands require a host effect.
bool sg_workspace_send(sg_workspace *workspace, sg_command command);
bool sg_can_close_up(sg_workspace workspace);
bool sg_show_close_up(sg_workspace workspace);
void sg_set_zoom(sg_workspace *workspace, uint8_t scale);
void sg_end_tools(sg_workspace *workspace);
bool sg_mark_selection(sg_workspace workspace);
bool sg_sync_selection(sg_workspace workspace, bool active_selected);
// White through black (0...5). Invalid preferences use medium grey (2).
int32_t sg_canvas_shade(int32_t preference);
double sg_canvas_white(sg_workspace state, int32_t preference);
// Soften a 64 x 40 sRGB thumbnail in place. For Glow, also fill a 160 x 100 RGBA float grid around the fitted rectangle.
void sg_blur_light(uint8_t *rgba, bool shell, float *picture, float x, float y, float w, float h);
// The light on the panels as one RGBA8 sRGB still, one pixel per point. Shell turns the photo into its own.
void sg_shell_light(uint8_t *rgba, uintptr_t count);
// `picture` is RGBA float in sRGB, top row first, and covers the window. The stage's bounds are in points.
void sg_glow_light(uint8_t *rgba, uintptr_t width, uintptr_t height, const float *picture, uintptr_t columns, uintptr_t rows,
                   float left, float top, float right, float bottom);
void sg_photo_rim(uint8_t *rgba, uintptr_t count, bool shell);
int32_t sg_next_rating(int32_t rating, int32_t step);
int32_t sg_rotate(int32_t turns, int32_t step);
intptr_t sg_neighbor(intptr_t index, intptr_t count, intptr_t delta);
#ifdef __cplusplus
}
#endif
#endif
