#ifndef ISAAC_FRAME_METRICS_H
#define ISAAC_FRAME_METRICS_H

#include <stdlib.h>

enum { ISAAC_FRAME_WINDOW = 120 };

typedef struct {
    double last_ms;
    double intervals[ISAAC_FRAME_WINDOW];
    unsigned count;
    unsigned failed_presents;
    unsigned missed_ticks;
} IsaacFrameWindow;

typedef struct {
    double fps, p95_ms, p99_ms, max_ms;
    unsigned failed_presents, missed_ticks;
} IsaacFrameReport;

static inline int isaac_compare_frame_ms(const void *a, const void *b) {
    const double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

/* Sample successful drawable presents. A failed present extends the next
 * interval so it is visible in the frame timing as well as the failure count. */
static inline int isaac_frame_sample(IsaacFrameWindow *window, double now_ms, int presented,
                                     int missed_tick, IsaacFrameReport *report) {
    window->missed_ticks += missed_tick != 0;
    if (!presented) {
        ++window->failed_presents;
        return 0;
    }
    const double previous = window->last_ms;
    window->last_ms = now_ms;
    if (previous <= 0 || now_ms <= previous) return 0;
    window->intervals[window->count++] = now_ms - previous;
    if (window->count != ISAAC_FRAME_WINDOW) return 0;

    double total_ms = 0;
    for (unsigned i = 0; i < ISAAC_FRAME_WINDOW; ++i) total_ms += window->intervals[i];
    qsort(window->intervals, ISAAC_FRAME_WINDOW, sizeof(double), isaac_compare_frame_ms);
    report->fps = 1000.0 * ISAAC_FRAME_WINDOW / total_ms;
    report->p95_ms = window->intervals[(ISAAC_FRAME_WINDOW * 95 + 99) / 100 - 1];
    report->p99_ms = window->intervals[(ISAAC_FRAME_WINDOW * 99 + 99) / 100 - 1];
    report->max_ms = window->intervals[ISAAC_FRAME_WINDOW - 1];
    report->failed_presents = window->failed_presents;
    report->missed_ticks = window->missed_ticks;
    window->count = window->failed_presents = window->missed_ticks = 0;
    return 1;
}

#endif
