#include "isaac_frame_metrics.h"
#include "isaac_mod_path.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static void expect_mod_folder(const char *path, const char *expected) {
    size_t length = 0;
    const char *folder = isaac_mod_folder(path, &length);
    if (!expected) {
        assert(folder == NULL);
        return;
    }
    assert(folder && strlen(expected) == length && memcmp(folder, expected, length) == 0);
}

int main(void) {
    expect_mod_folder("@C:\\Isaac\\Mods\\Repentogon\\main.lua", "Repentogon");
    expect_mod_folder("@//mods//repentogon/main.lua", "repentogon");
    expect_mod_folder("./mods/repentogon/api_more.lua", "repentogon");
    expect_mod_folder("@/Documents/Isaac/mods/带模组/main.lua", "带模组");
    expect_mod_folder("resources/scripts/main.lua", NULL);
    expect_mod_folder("resources/antimods/repentogon/main.lua", NULL);
    expect_mod_folder("mods/repentogon/", NULL);
    expect_mod_folder(NULL, NULL);

    IsaacFrameWindow window = {0};
    IsaacFrameReport report;
    assert(!isaac_frame_sample(&window, 1000.0, 1, 0, &report));
    for (int i = 1; i <= ISAAC_FRAME_WINDOW; ++i) {
        const int ready = isaac_frame_sample(&window, 1000.0 + i * (1000.0 / 60.0), 1, 0, &report);
        assert(ready == (i == ISAAC_FRAME_WINDOW));
    }
    assert(report.fps > 59.99 && report.fps < 60.01 && report.p99_ms < 17);

    double ms = 3000.0;
    for (int i = 1; i <= ISAAC_FRAME_WINDOW; ++i) {
        if (i == 10) assert(!isaac_frame_sample(&window, ms + 17.0, 0, 1, &report));
        ms += (i <= 3) ? 40.0 : (i == 10) ? 120.0 : 17.0;
        const int ready = isaac_frame_sample(&window, ms, 1, 0, &report);
        assert(ready == (i == ISAAC_FRAME_WINDOW));
    }
    assert(report.max_ms == 120.0 && report.p99_ms == 40.0 && report.p95_ms == 17.0);
    assert(report.failed_presents == 1 && report.missed_ticks == 1 && report.fps < 56.0);
    puts("Frame statistics and mod paths passed");
    return 0;
}
