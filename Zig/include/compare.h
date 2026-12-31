#ifndef FLOWSTATE_COMPARE_H
#define FLOWSTATE_COMPARE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

bool sg_focus_area(const uint8_t *header, size_t length, size_t width, size_t height, double *x, double *y);

typedef struct {
    size_t index;
    double x, y;
} sg_compare_pane;

typedef struct {
    sg_compare_pane panes[6];
    size_t total, count, active;
    bool locked, zoom;
} sg_comparison;

sg_comparison sg_compare_start(size_t total, size_t chosen, size_t candidate, size_t selected);
sg_compare_pane sg_compare_get(sg_comparison, size_t slot);
void sg_compare_centre(sg_comparison *, size_t slot, double x, double y);
void sg_compare_step(sg_comparison *, int direction);
void sg_compare_swap(sg_comparison *);
void sg_compare_move(sg_comparison *, size_t slot, double x, double y, bool jump);
#endif
