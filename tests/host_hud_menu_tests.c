#include "isaac_host.h"

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static uint8_t g_guest[0x01000000];
uint8_t *recomp_mem_base = g_guest;
uint32_t g_isaac_ovf_n = 0;
uint32_t g_isaac_ovf[ISAAC_OVF_MAX][2];

void isaac_log(const char *fmt, ...) { (void)fmt; }

static float g_lr = 0.0f, g_rr = 0.0f, g_tr = 0.0f, g_br = 0.0f, g_extra = 0.0f;
static int g_safe_en = 1;
static int g_frame = 10;
static int g_last_pulse = 0;
static int g_last_step_vk = 0, g_last_step_cnt = 0;
static int g_canvas_taps = 0;
static double g_last_tap_nx = 0.0, g_last_tap_ny = 0.0;

void isaac_native_get_hud_pad(float *left_r, float *right_r, float *top_r, float *bottom_r,
                              int *enabled, float *extra_px) {
    if (left_r)   *left_r = g_lr;
    if (right_r)  *right_r = g_rr;
    if (top_r)    *top_r = g_tr;
    if (bottom_r) *bottom_r = g_br;
    if (enabled)  *enabled = g_safe_en;
    if (extra_px) *extra_px = g_extra;
}
int  isaac_native_get_frame_count(void) { return g_frame; }
void isaac_native_pulse_key(int vk) { g_last_pulse = vk; }
void isaac_native_schedule_steps(int vk, int count) { g_last_step_vk = vk; g_last_step_cnt = count; }
void isaac_native_push_canvas_tap(double nx, double ny) {
    g_canvas_taps++;
    g_last_tap_nx = nx;
    g_last_tap_ny = ny;
}

/* Symbols from host_shims_v19720.c under test */
void isaac_hud_apply_corner_shifts(CpuState *restrict cpu, uint32_t hud_va);
uint32_t isaac_hud_minimap_add_x_bits(uint32_t bits);
uint32_t isaac_hud_minimap_add_y_bits(uint32_t bits);
void isaac_note_menu_frame(uint32_t menu_id);
void isaac_guest_set_lua_menu_open(int open);
int  isaac_guest_menu_state(void);
void isaac_guest_handle_screen_tap(double nx, double ny, int phase);

static uint32_t f2u(float f) { uint32_t u = 0; memcpy(&u, &f, 4); return u; }
static float    u2f(uint32_t u) { float f = 0; memcpy(&f, &u, 4); return f; }

int main(void) {
    const uint32_t mgr_va = 0x00d10000u;
    const uint32_t mmgr_va = 0x00d20000u;
    const uint32_t game_va = 0x00d30000u;
    const uint32_t hud_va = 0x00d50000u;
    memset(g_guest, 0, sizeof g_guest);

    isaac_w32(0x00c9b194u, mgr_va);
    isaac_w32(0x00c9b9a4u, mmgr_va);
    isaac_w32(0x00c9a5f8u, game_va);

    /* 1. Standard 16:9 desktop with zero safe insets -> zero shift */
    isaac_w32(0x00c9ee7cu, f2u(480.0f));
    isaac_w32(0x00c9f0d0u, f2u(270.0f));
    isaac_w32(hud_va + 0x5934u, f2u(-20.0f));
    isaac_w32(hud_va + 0x593cu, f2u(24.0f));
    g_lr = g_rr = g_tr = g_br = 0.0f; g_extra = 10.0f; g_safe_en = 1;
    isaac_hud_apply_corner_shifts(NULL, hud_va);
    assert(fabsf(u2f(isaac_r32(hud_va + 0x5934u)) - (-20.0f)) < 1e-4f);
    assert(fabsf(u2f(isaac_hud_minimap_add_x_bits(f2u(24.0f))) - 24.0f) < 1e-4f);

    /* 2. iPhone Dynamic Island (59/852 = 0.0692 left inset) at 585x270, HUDOffset=0 */
    isaac_w32(0x00c9ee7cu, f2u(585.0f));
    isaac_w32(0x00c9f0d0u, f2u(270.0f));
    isaac_w32(mgr_va + 0x2a658u, f2u(0.0f));
    isaac_w32(hud_va + 0x5934u, f2u(-20.0f));
    isaac_w32(hud_va + 0x5944u, f2u(-22.0f));
    isaac_w32(hud_va + 0x593cu, f2u(24.0f));
    isaac_w32(hud_va + 0x594cu, f2u(16.0f));
    g_lr = 0.0692f; g_rr = 0.0f; g_tr = 0.0f; g_br = 0.07f; g_extra = 10.0f;
    isaac_hud_apply_corner_shifts(NULL, hud_va);
    float shifted_tl = u2f(isaac_r32(hud_va + 0x5934u));
    float shifted_tr = u2f(isaac_r32(hud_va + 0x593cu));
    float shifted_mm = u2f(isaac_hud_minimap_add_x_bits(f2u(24.0f)));
    assert(shifted_tl > 25.0f && shifted_tl < 40.0f); /* -20 + ~50.48 = ~+30.48 -> screen X ~50.48 > 40.5 island */
    assert(shifted_tr < 0.0f);                           /* shifted left away from right OLED corner */
    assert(shifted_mm < 0.0f);

    /* 3. When HUDOffset = 1.0, native margin already provides 20/24 px -> final margin stays aligned */
    isaac_w32(mgr_va + 0x2a658u, f2u(1.0f));
    isaac_w32(hud_va + 0x5934u, f2u(0.0f));
    isaac_hud_apply_corner_shifts(NULL, hud_va);
    float shifted_tl_max = u2f(isaac_r32(hud_va + 0x5934u));
    assert(fabsf((20.0f + shifted_tl_max) - (20.0f + shifted_tl)) < 0.01f);

    /* 4. Toggle disabled -> zero shift even on notch device */
    g_safe_en = 0;
    isaac_w32(hud_va + 0x5934u, f2u(-20.0f));
    isaac_hud_apply_corner_shifts(NULL, hud_va);
    assert(fabsf(u2f(isaac_r32(hud_va + 0x5934u)) - (-20.0f)) < 1e-4f);

    /* 5. Menu detection & Stardew-style Vanilla Save tap + Lua MCM isolation */
    assert(isaac_guest_menu_state() == 0);
    isaac_note_menu_frame(2u); /* Menu_Save */
    assert((isaac_guest_menu_state() & 1) == 1);
    isaac_w32(mmgr_va + 0x2f4u + 4u, 0u);
    g_last_pulse = 0; g_last_step_vk = 0; g_last_step_cnt = 0;
    isaac_guest_handle_screen_tap(0.50, 0.50, 0); /* Tap Save 2 while Save 1 focused */
    assert(g_last_step_vk == 0x27 && g_last_step_cnt == 1);
    isaac_w32(mmgr_va + 0x2f4u + 4u, 1u);
    isaac_guest_handle_screen_tap(0.50, 0.50, 0); /* Tap Save 2 while already focused */
    assert(g_last_pulse == 0x0D);

    /* Lua MCM open: tap forwards canvas_tap without injecting VK_RETURN */
    isaac_guest_set_lua_menu_open(1);
    assert((isaac_guest_menu_state() & 4) == 4);
    g_last_pulse = 0;
    isaac_guest_handle_screen_tap(0.42, 0.38, 0);
    assert(g_canvas_taps > 0 && fabs(g_last_tap_nx - 0.42) < 1e-6 && fabs(g_last_tap_ny - 0.38) < 1e-6);
    assert(g_last_pulse == 0);

    /* Swipes always pulse Up/Down/Left/Right cleanly */
    isaac_guest_handle_screen_tap(0.5, 0.5, 2);
    assert(g_last_pulse == 0x28);

    printf("HUD safe-area shifts & Stardew menu tap tests passed\n");
    return 0;
}
