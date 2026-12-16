/* host_shims_v19720.c -- Additional shims required by Repentance+ v1.9.7.20.J514
 * (MSVC C++11 std::mutex _Mtx_* in-situ runtime, towupper, CreateFileA, Steam Init).
 */
#include "isaac_host.h"
#include "shim_decls.h"

#include <ctype.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- MSVC C++11 std::mutex (_Mtx_*) ----
 * The recompiled engine executes cooperatively on one guest CPU thread, so
 * in-situ std::mutex objects only need zero-initialization and success (0).
 * Calling convention in msvcp140.dll: __cdecl.
 */

void imp_msvcp140___Mtx_init_in_situ(CpuState *restrict cpu) {
    uint32_t mtx = isaac_arg(cpu, 0);
    uint32_t type = isaac_arg(cpu, 1);
    (void)type;
    if (mtx && isaac_is_guest_va(mtx + 48u)) {
        memset(isaac_g(mtx), 0, 48u);
        isaac_w32(mtx, type);
    }
    cpu->EAX = 0; /* _Thrd_success */
}

void imp_msvcp140___Mtx_destroy_in_situ(CpuState *restrict cpu) {
    uint32_t mtx = isaac_arg(cpu, 0);
    if (mtx && isaac_is_guest_va(mtx + 48u)) {
        memset(isaac_g(mtx), 0, 48u);
    }
    cpu->EAX = 0;
}

void imp_msvcp140___Mtx_lock(CpuState *restrict cpu) {
    uint32_t mtx = isaac_arg(cpu, 0);
    if (mtx && isaac_is_guest_va(mtx + 8u)) {
        uint32_t cnt = isaac_r32(mtx + 4u);
        isaac_w32(mtx + 4u, cnt + 1u);
    }
    cpu->EAX = 0; /* _Thrd_success */
}

void imp_msvcp140___Mtx_unlock(CpuState *restrict cpu) {
    uint32_t mtx = isaac_arg(cpu, 0);
    if (mtx && isaac_is_guest_va(mtx + 8u)) {
        uint32_t cnt = isaac_r32(mtx + 4u);
        if (cnt > 0u) isaac_w32(mtx + 4u, cnt - 1u);
    }
    cpu->EAX = 0; /* _Thrd_success */
}

void imp_msvcp140____Throw_C_error_std__YAXH_Z(CpuState *restrict cpu) {
    int err = (int)isaac_arg(cpu, 0);
    isaac_log("[isaac][msvcp] std::_Throw_C_error(%d) reached at caller 0x%08x",
              err, isaac_r32(cpu->ESP));
    abort();
}

/* ---- CRT string wide helper ---- */

void imp_api_ms_win_crt_string__towupper(CpuState *restrict cpu) {
    uint32_t ch = isaac_arg(cpu, 0) & 0xFFFFu;
    if (ch >= 'a' && ch <= 'z') ch = ch - 'a' + 'A';
    cpu->EAX = ch;
}

/* ---- Steam SDK v1.9.7.20 graceful offline init ---- */

void imp_steam_api__SteamInternal_SteamAPI_Init(CpuState *restrict cpu) {
    /* Return k_ESteamAPIInitResult_NoSteamClient (2) or 0?
     * Check caller behavior: returning 1 (FailedGeneric) or 2 tells Isaac Steam
     * is offline so it cleanly falls back to local saves + our EOS Co-op layer. */
    static int logged = 0;
    if (!logged) {
        logged = 1;
        isaac_log("[isaac][steam] SteamInternal_SteamAPI_Init -> offline (2, using local saves + EOS Co-op)");
    }
    cpu->EAX = 2; /* k_ESteamAPIInitResult_NoSteamClient */
}

void imp_steam_api__SteamAPI_GetHSteamUser(CpuState *restrict cpu) {
    cpu->EAX = 0;
}

void imp_steam_api__SteamInternal_FindOrCreateUserInterface(CpuState *restrict cpu) {
    cpu->EAX = 0;
}

void imp_steam_api__SteamAPI_RegisterCallResult(CpuState *restrict cpu) {
    cpu->EAX = 0;
}

void imp_steam_api__SteamAPI_UnregisterCallResult(CpuState *restrict cpu) {
    cpu->EAX = 0;
}

void imp_steam_api__SteamAPI_Shutdown(CpuState *restrict cpu) {
    cpu->EAX = 0;
}

/* ---- Simplified Chinese J514 runtime localization & CJK typography fixes ---- */

#define ZH_IID_ARENA_VA (ISAAC_TEB_VA + 0xf000u)

int isaac_is_zh_lang(void) {
    const char *locale = getenv("ISAAC_GAME_LANGUAGE");
    return (locale && locale[0] == 'z' && locale[1] == 'h' && locale[2] == '\0') ? 1 : 0;
}

static int g_isaac_zh_iid_can_break = 0;

int isaac_zh_iid_can_break(void) {
    return (g_isaac_zh_iid_can_break && isaac_is_zh_lang()) ? 1 : 0;
}

/* 0x00a09339: decode UTF-8 multi-byte codepoints before glyph_map.find(out_iter, &key)
 * so lanapixel.fnt renders CJK glyphs cleanly and tracks line-break eligibility. */
void isaac_zh_iid_pre_glyph(CpuState *restrict cpu) {
    static uint32_t s_unicode = 0;
    static int s_rem = 0;
    g_isaac_zh_iid_can_break = 0;
    if (!isaac_is_zh_lang()) {
        s_unicode = 0;
        s_rem = 0;
        return;
    }
    uint32_t key_ptr = isaac_r32(cpu->ESP + 8u);
    if (!key_ptr || !isaac_is_guest_va(key_ptr + 3u)) return;
    uint32_t raw = isaac_r32(key_ptr);
    uint8_t b = (uint8_t)(raw & 0xFFu);
    if ((b & 0x80u) == 0u) {
        s_unicode = 0;
        s_rem = 0;
        return;
    }
    if ((b & 0xC0u) == 0x80u) {
        if (s_rem > 0) {
            s_rem--;
            s_unicode = (s_unicode << 6) | (uint32_t)(b & 0x3Fu);
            if (s_rem == 0) {
                isaac_w32(key_ptr, s_unicode);
                /* Allow wrapping right after CJK glyphs, except opening brackets/quotes. */
                g_isaac_zh_iid_can_break =
                    (s_unicode == 0xFF08u || s_unicode == 0x300Au || s_unicode == 0x201Cu) ? 0 : 1;
            }
        }
    } else if ((b & 0xE0u) == 0xC0u) {
        s_unicode = (uint32_t)(b & 0x1Fu);
        s_rem = 1;
    } else if ((b & 0xF0u) == 0xE0u) {
        s_unicode = (uint32_t)(b & 0x0Fu);
        s_rem = 2;
    } else if ((b & 0xF8u) == 0xF0u) {
        s_unicode = (uint32_t)(b & 0x07u);
        s_rem = 3;
    } else {
        s_unicode = 0;
        s_rem = 0;
    }
}

/* 0x00856e30: translate Internal Item Descriptions stat property labels in-place. */
void isaac_zh_iid_rewrite_stat_label(CpuState *restrict cpu) {
    if (!isaac_is_zh_lang()) return;
    uint32_t pstr = isaac_r32(cpu->ESP + 4u);
    if (!pstr || !isaac_is_guest_va(pstr + 23u)) return;
    uint32_t len = isaac_r32(pstr + 16u);
    uint32_t cap = isaac_r32(pstr + 20u);
    uint32_t buf_va = (cap >= 16u) ? isaac_r32(pstr) : pstr;
    if (!buf_va || !isaac_is_guest_va(buf_va + 15u)) return;
    const char *s = (const char *)isaac_g(buf_va);
    static const struct { const char *en; size_t en_len; const char *zh; size_t zh_len; } tbl[] = {
        { " Speed",      6u, " \xe7\xa7\xbb\xe9\x80\x9f", sizeof(" \xe7\xa7\xbb\xe9\x80\x9f") - 1u },
        { " Tears",      6u, " \xe5\xb0\x84\xe9\x80\x9f", sizeof(" \xe5\xb0\x84\xe9\x80\x9f") - 1u },
        { " Damage",     7u, " \xe4\xbc\xa4\xe5\xae\xb3", sizeof(" \xe4\xbc\xa4\xe5\xae\xb3") - 1u },
        { " Range",      6u, " \xe5\xb0\x84\xe7\xa8\x8b", sizeof(" \xe5\xb0\x84\xe7\xa8\x8b") - 1u },
        { " Shot Speed", 11u," \xe5\xbc\xb9\xe9\x80\x9f", sizeof(" \xe5\xbc\xb9\xe9\x80\x9f") - 1u },
        { " Luck",       5u, " \xe5\xb9\xb8\xe8\xbf\x90", sizeof(" \xe5\xb9\xb8\xe8\xbf\x90") - 1u },
    };
    for (unsigned i = 0; i < (unsigned)(sizeof(tbl) / sizeof(tbl[0])); ++i) {
        if (len == tbl[i].en_len && memcmp(s, tbl[i].en, len) == 0 && tbl[i].zh_len <= cap) {
            memcpy(isaac_g(buf_va), tbl[i].zh, tbl[i].zh_len + 1u);
            isaac_w32(pstr + 16u, (uint32_t)tbl[i].zh_len);
            return;
        }
    }
}

/* 0x00858c10: translate hardcoded Internal Item Descriptions health/pickup phrases. */
static uint32_t zh_iid_lookup_va(uint32_t orig_va, uint32_t *out_len) {
    static const struct { uint32_t va; const char *zh; } items[] = {
        { 0x00b92870u, " \xe7\xba\xa2\xe5\xbf\x83" },                                     /* " health" -> " 红心" */
        { 0x00b92878u, " \xe7\xa9\xba\xe5\xbf\x83\xe4\xb9\x8b\xe5\xae\xb9\xe5\x99\xa8" }, /* " empty red health" -> " 空心之容器" */
        { 0x00b9284cu, "\xe5\x9b\x9e\xe6\xbb\xa1\xe6\x89\x80\xe6\x9c\x89\xe7\xba\xa2\xe5\xbf\x83" }, /* "Heals all red hearts" -> "回满所有红心" */
        { 0x00b92838u, "\xe5\x9b\x9e\xe5\xa4\x8d " },                                     /* "Heals " -> "回复 " */
        { 0x00b92864u, " \xe7\xba\xa2\xe5\xbf\x83" },                                     /* " red heart" -> " 红心" */
        { 0x00b8a4b8u, "" },                                                              /* "s" plural suffix -> "" */
        { 0x00b92840u, " \xe9\xad\x82\xe5\xbf\x83" },                                     /* " soul heart" -> " 魂心" */
        { 0x00b92820u, " \xe9\xbb\x91\xe5\xbf\x83" },                                     /* " black heart" -> " 黑心" */
        { 0x00b92830u, " \xe7\x82\xb8\xe5\xbc\xb9" },                                     /* " bomb" -> " 炸弹" */
        { 0x00b928ccu, " \xe9\x92\xa5\xe5\x8c\x99" },                                     /* " key" -> " 钥匙" */
        { 0x00b928d4u, " \xe7\xa1\xac\xe5\xb8\x81" },                                     /* " coin" -> " 硬币" */
    };
    static uint32_t vas[sizeof(items) / sizeof(items[0])] = {0};
    static uint32_t lens[sizeof(items) / sizeof(items[0])] = {0};
    static int inited = 0;
    if (!inited) {
        uint32_t off = 0;
        for (unsigned i = 0; i < (unsigned)(sizeof(items) / sizeof(items[0])); ++i) {
            size_t n = strlen(items[i].zh);
            uint32_t va = ZH_IID_ARENA_VA + off;
            memcpy(isaac_g(va), items[i].zh, n + 1u);
            vas[i] = va;
            lens[i] = (uint32_t)n;
            off += (uint32_t)((n + 4u) & ~3u);
        }
        inited = 1;
    }
    for (unsigned i = 0; i < (unsigned)(sizeof(items) / sizeof(items[0])); ++i) {
        if (orig_va == items[i].va) {
            if (out_len) *out_len = lens[i];
            return vas[i];
        }
    }
    return 0u;
}

void isaac_zh_iid_fix_str2(CpuState *restrict cpu) {
    if (!isaac_is_zh_lang()) return;
    uint32_t orig_va = isaac_r32(cpu->ESP + 4u);
    uint32_t new_len = 0;
    uint32_t new_va = zh_iid_lookup_va(orig_va, &new_len);
    if (new_va) {
        isaac_w32(cpu->ESP + 4u, new_va);
        isaac_w32(cpu->ESP + 8u, new_len);
    }
}

void isaac_zh_iid_fix_str3(CpuState *restrict cpu) {
    if (!isaac_is_zh_lang()) return;
    uint32_t orig_va = isaac_r32(cpu->ESP + 8u);
    uint32_t new_len = 0;
    uint32_t new_va = zh_iid_lookup_va(orig_va, &new_len);
    if (new_va) {
        isaac_w32(cpu->ESP + 8u, new_va);
        isaac_w32(cpu->ESP + 12u, new_len);
    }
}

void isaac_zh_iid_fix_cstr1(CpuState *restrict cpu) {
    if (!isaac_is_zh_lang()) return;
    uint32_t orig_va = isaac_r32(cpu->ESP + 4u);
    uint32_t new_va = zh_iid_lookup_va(orig_va, NULL);
    if (new_va) {
        isaac_w32(cpu->ESP + 4u, new_va);
    }
}

/* ------------------------------------------------------------------
 * Clean Win32 system/timer/COM/NUMA implementations replacing generic
 * 0-returning stubs that either trigger false failure branches or leave
 * output structs uninitialized.
 * ------------------------------------------------------------------ */

/* EXECUTION_STATE SetThreadExecutionState(EXECUTION_STATE esFlags) */
void imp_kernel32__SetThreadExecutionState(CpuState *restrict cpu) {
    (void)isaac_arg(cpu, 0);
    cpu->EAX = 0x80000000u; /* ES_CONTINUOUS */
}

/* UINT timeGetDevCaps(LPTIMECAPS ptc, UINT cbtc) */
void imp_winmm__timeGetDevCaps(CpuState *restrict cpu) {
    uint32_t ptc = isaac_arg(cpu, 0);
    uint32_t cbtc = isaac_arg(cpu, 1);
    if (!ptc || cbtc < 8u || !isaac_is_guest_va(ptc + 7u)) {
        cpu->EAX = 11u; /* MMSYSERR_INVALPARAM */
        return;
    }
    isaac_w32(ptc + 0u, 1u);       /* wPeriodMin = 1 ms */
    isaac_w32(ptc + 4u, 1000000u); /* wPeriodMax */
    cpu->EAX = 0u;                 /* MMSYSERR_NOERROR */
}

/* MMRESULT timeBeginPeriod(UINT uPeriod) */
void imp_winmm__timeBeginPeriod(CpuState *restrict cpu) {
    (void)isaac_arg(cpu, 0);
    cpu->EAX = 0u; /* TIMERR_NOERROR */
}

/* MMRESULT timeEndPeriod(UINT uPeriod) */
void imp_winmm__timeEndPeriod(CpuState *restrict cpu) {
    (void)isaac_arg(cpu, 0);
    cpu->EAX = 0u; /* TIMERR_NOERROR */
}

/* BOOL GetNumaHighestNodeNumber(PULONG HighestNodeNumber) */
void imp_kernel32__GetNumaHighestNodeNumber(CpuState *restrict cpu) {
    uint32_t out = isaac_arg(cpu, 0);
    if (out && isaac_is_guest_va(out + 3u)) {
        isaac_w32(out, 0u);
        cpu->EAX = 1u;
        return;
    }
    cpu->EAX = 0u;
}

/* BOOL GetNumaProcessorNode(UCHAR Processor, PUCHAR NodeNumber) */
void imp_kernel32__GetNumaProcessorNode(CpuState *restrict cpu) {
    (void)isaac_arg(cpu, 0);
    uint32_t out = isaac_arg(cpu, 1);
    if (out && isaac_is_guest_va(out)) {
        *(uint8_t *)isaac_g(out) = 0u;
        cpu->EAX = 1u;
        return;
    }
    cpu->EAX = 0u;
}

/* SIZE_T GetLargePageMinimum(void) */
void imp_kernel32__GetLargePageMinimum(CpuState *restrict cpu) {
    (void)cpu;
    cpu->EAX = 0u;
}

/* BOOL VirtualUnlock(LPVOID lpAddress, SIZE_T dwSize) */
void imp_kernel32__VirtualUnlock(CpuState *restrict cpu) {
    (void)isaac_arg(cpu, 0);
    (void)isaac_arg(cpu, 1);
    cpu->EAX = 1u;
}

/* HRESULT CoInitialize(LPVOID pvReserved) */
void imp_ole32__CoInitialize(CpuState *restrict cpu) {
    (void)isaac_arg(cpu, 0);
    cpu->EAX = 0u; /* S_OK */
}

/* void CoUninitialize(void) */
void imp_ole32__CoUninitialize(CpuState *restrict cpu) {
    cpu->EAX = 0u;
}

/* ------------------------------------------------------------------
 * iOS Dynamic Island / Safe-Area HUD & Minimap Panel Shifting
 * (shifts ONLY corner HUD & minimap panels inward — zero black bars)
 * ------------------------------------------------------------------ */

extern void isaac_native_get_hud_pad(float *left_r, float *right_r, float *top_r, float *bottom_r,
                                     int *enabled, float *extra_px);
extern int  isaac_native_get_frame_count(void);
extern void isaac_native_pulse_key(int vk);
extern void isaac_native_schedule_steps(int vk, int count);
extern void isaac_native_push_canvas_tap(double nx, double ny);

static inline float hud_u32_to_f32(uint32_t u) {
    float f = 0.0f;
    memcpy(&f, &u, sizeof f);
    return f;
}

static inline uint32_t hud_f32_to_u32(float f) {
    uint32_t u = 0u;
    memcpy(&u, &f, sizeof u);
    return u;
}

static inline void hud_add_guest_f32(uint32_t va, float delta) {
    if (delta == 0.0f || !isaac_is_guest_va(va + 3u)) return;
    float v = hud_u32_to_f32(isaac_r32(va)) + delta;
    isaac_w32(va, hud_f32_to_u32(v));
}

static void isaac_hud_compute_shifts(float *left_dx, float *right_dx,
                                     float *top_dy, float *bottom_dy) {
    float ldx = 0.0f, rdx = 0.0f, tdy = 0.0f, bdy = 0.0f;
    float lr = 0.0f, rr = 0.0f, tr = 0.0f, br = 0.0f, extra = 0.0f;
    int enabled = 1;
    isaac_native_get_hud_pad(&lr, &rr, &tr, &br, &enabled, &extra);
    if (enabled) {
        float sw = 480.0f, sh = 270.0f;
        if (isaac_is_guest_va(0x00c9ee7cu + 3u)) {
            float w = hud_u32_to_f32(isaac_r32(0x00c9ee7cu));
            if (w >= 240.0f && w <= 1600.0f) sw = w;
        }
        if (isaac_is_guest_va(0x00c9f0d0u + 3u)) {
            float h = hud_u32_to_f32(isaac_r32(0x00c9f0d0u));
            if (h >= 160.0f && h <= 1200.0f) sh = h;
        }
        float hud_off = 0.0f;
        uint32_t mgr = isaac_is_guest_va(0x00c9b194u + 3u) ? isaac_r32(0x00c9b194u) : 0u;
        if (mgr && isaac_is_guest_va(mgr + 0x2a658u + 3u)) {
            hud_off = hud_u32_to_f32(isaac_r32(mgr + 0x2a658u));
            if (hud_off < 0.0f) hud_off = 0.0f;
            if (hud_off > 1.0f) hud_off = 1.0f;
        }
        int wide_notch = (lr > 0.005f || rr > 0.005f || (sw / sh) > 1.88f);
        float corner_floor = wide_notch ? 0.036f : 0.0f;
        float eff_l = (lr > corner_floor) ? lr : corner_floor;
        float eff_r = (rr > corner_floor) ? rr : corner_floor;
        float user_pad = (wide_notch || tr > 0.005f || br > 0.005f) ? extra : 0.0f;

        if (wide_notch || tr > 0.005f || br > 0.005f) {
            float native_l = hud_off * 20.0f;
            float native_r = hud_off * 24.0f;
            float target_l = eff_l * sw + user_pad;
            float target_r = eff_r * sw + user_pad;
            ldx = (target_l > native_l) ? (target_l - native_l) : 0.0f;
            rdx = (target_r > native_r) ? (target_r - native_r) : 0.0f;
            if (ldx > 96.0f) ldx = 96.0f;
            if (rdx > 96.0f) rdx = 96.0f;
            if (tr > 0.005f) {
                tdy = tr * sh;
                if (tdy > 36.0f) tdy = 36.0f;
            }
            if (br > 0.005f) {
                bdy = br * sh * 0.45f;
                if (bdy > 18.0f) bdy = 18.0f;
            }
        }
    }
    if (left_dx)   *left_dx   = ldx;
    if (right_dx)  *right_dx  = rdx;
    if (top_dy)    *top_dy    = tdy;
    if (bottom_dy) *bottom_dy = bdy;
}

void isaac_hud_apply_corner_shifts(CpuState *restrict cpu, uint32_t hud_va) {
    (void)cpu;
    if (!hud_va || !isaac_is_guest_va(hud_va + 0x5990u)) return;
    float ldx = 0.0f, rdx = 0.0f, tdy = 0.0f, bdy = 0.0f;
    isaac_hud_compute_shifts(&ldx, &rdx, &tdy, &bdy);
    /* Left-side HUD anchors (+0x5934 TopLeft, +0x5944 BottomLeft, +0x5954/+0x5964 Co-op Left) */
    hud_add_guest_f32(hud_va + 0x5934u,  ldx);
    hud_add_guest_f32(hud_va + 0x5944u,  ldx);
    hud_add_guest_f32(hud_va + 0x5954u,  ldx);
    hud_add_guest_f32(hud_va + 0x5964u,  ldx);
    /* Right-side HUD anchors (+0x593c TopRight, +0x594c BottomRight, +0x595c/+0x596c/+0x5974 Co-op Right) */
    hud_add_guest_f32(hud_va + 0x593cu, -rdx);
    hud_add_guest_f32(hud_va + 0x594cu, -rdx);
    hud_add_guest_f32(hud_va + 0x595cu, -rdx);
    hud_add_guest_f32(hud_va + 0x596cu, -rdx);
    hud_add_guest_f32(hud_va + 0x5974u, -rdx);
    /* Top Y anchors */
    hud_add_guest_f32(hud_va + 0x5938u,  tdy);
    hud_add_guest_f32(hud_va + 0x5940u,  tdy);
    hud_add_guest_f32(hud_va + 0x5958u,  tdy);
    hud_add_guest_f32(hud_va + 0x5960u,  tdy);
    /* Bottom Y anchors */
    hud_add_guest_f32(hud_va + 0x5948u, -bdy);
    hud_add_guest_f32(hud_va + 0x5950u, -bdy);
    hud_add_guest_f32(hud_va + 0x5968u, -bdy);
    hud_add_guest_f32(hud_va + 0x5970u, -bdy);
    hud_add_guest_f32(hud_va + 0x5978u, -bdy);
}

uint32_t isaac_hud_minimap_add_x_bits(uint32_t bits) {
    float rdx = 0.0f;
    isaac_hud_compute_shifts(NULL, &rdx, NULL, NULL);
    return hud_f32_to_u32(hud_u32_to_f32(bits) - rdx);
}

uint32_t isaac_hud_minimap_add_y_bits(uint32_t bits) {
    float tdy = 0.0f;
    isaac_hud_compute_shifts(NULL, NULL, &tdy, NULL);
    return hud_f32_to_u32(hud_u32_to_f32(bits) + tdy);
}

/* ------------------------------------------------------------------
 * Stardew-style Direct Screen Tap & Menu Navigation Support
 * ------------------------------------------------------------------ */

static atomic_int  g_menu_last_frame = -100;
static atomic_uint g_menu_last_id = 0u;
static atomic_int  g_lua_menu_open = 0;

void isaac_note_menu_frame(uint32_t menu_id) {
    int fc = isaac_native_get_frame_count();
    atomic_store_explicit(&g_menu_last_frame, fc, memory_order_relaxed);
    atomic_store_explicit(&g_menu_last_id, menu_id, memory_order_relaxed);
}

void isaac_guest_set_lua_menu_open(int open) {
    atomic_store_explicit(&g_lua_menu_open, open ? 1 : 0, memory_order_relaxed);
}

int isaac_guest_menu_state(void) {
    int state = 0;
    int fc = isaac_native_get_frame_count();
    int mfc = atomic_load_explicit(&g_menu_last_frame, memory_order_relaxed);
    if (mfc >= fc - 2) state |= 1;
    if (isaac_is_guest_va(0x00c9a5f8u + 3u)) {
        uint32_t game = isaac_r32(0x00c9a5f8u);
        if (game && isaac_is_guest_va(game + 0x265f8u)) {
            uint32_t pause_bits = isaac_r32(game + 0x26560u);
            if ((pause_bits & 4u) != 0u) state |= 2;
        }
    }
    if (atomic_load_explicit(&g_lua_menu_open, memory_order_relaxed)) state |= 4;
    return state;
}

void isaac_guest_handle_screen_tap(double nx, double ny, int phase) {
    if (phase == 1) { isaac_native_pulse_key(0x26); return; } /* VK_UP */
    if (phase == 2) { isaac_native_pulse_key(0x28); return; } /* VK_DOWN */
    if (phase == 3) { isaac_native_pulse_key(0x25); return; } /* VK_LEFT */
    if (phase == 4) { isaac_native_pulse_key(0x27); return; } /* VK_RIGHT */
    if (phase == 5) { isaac_native_pulse_key(0x1B); return; } /* VK_ESCAPE */

    if (phase != 0) return;
    isaac_native_push_canvas_tap(nx, ny);

    int state = isaac_guest_menu_state();
    /* ModConfigMenu / DeadSeaScrolls handles pixel taps directly inside touch_menu.lua */
    if ((state & 4) != 0) return;
    if ((state & 3) == 0) return;

    /* Corner Back zone (top-left) on frontend/pause menus */
    if (nx < 0.14 && ny < 0.22) {
        isaac_native_pulse_key(0x1B);
        return;
    }

    uint32_t menu_id = atomic_load_explicit(&g_menu_last_id, memory_order_relaxed);
    uint32_t mgr = ((state & 1) && isaac_is_guest_va(0x00c9b9a4u + 3u)) ? isaac_r32(0x00c9b9a4u) : 0u;

    if ((state & 1) && mgr) {
        if (menu_id == 1u) {
            /* Menu_Title: tap anywhere starts to Save Select */
            isaac_native_pulse_key(0x20);
            return;
        }
        if (menu_id == 2u && isaac_is_guest_va(mgr + 0x2f4u + 7u)) {
            /* Menu_Save: 3 horizontal save slots; tap slot to focus or confirm if already focused */
            uint32_t cur = isaac_r32(mgr + 0x2f4u + 4u);
            int target = (nx < 0.36) ? 0 : ((nx > 0.64) ? 2 : 1);
            if (cur <= 2u && ny >= 0.22 && ny <= 0.85) {
                if ((int)cur == target) {
                    isaac_native_pulse_key(0x0D);
                } else if (target > (int)cur) {
                    isaac_native_schedule_steps(0x27, target - (int)cur);
                } else {
                    isaac_native_schedule_steps(0x25, (int)cur - target);
                }
                return;
            }
        }
        if (menu_id == 3u && isaac_is_guest_va(mgr + 0xb90u + 7u)) {
            /* Menu_Game (Main Menu): vertical menu rows in center column */
            uint32_t cur = isaac_r32(mgr + 0xb90u + 4u);
            if (cur <= 6u && nx >= 0.22 && nx <= 0.78 && ny >= 0.16 && ny <= 0.86) {
                int target = (int)((ny - 0.18) / 0.11);
                if (target < 0) target = 0;
                if (target > 5) target = 5;
                if (target == (int)cur) {
                    isaac_native_pulse_key(0x0D);
                } else if (target > (int)cur) {
                    isaac_native_schedule_steps(0x28, target - (int)cur);
                } else {
                    isaac_native_schedule_steps(0x26, (int)cur - target);
                }
                return;
            }
        }
        if (menu_id == 4u) {
            /* Menu_Character: left/right carousel + center confirm */
            if (nx < 0.35) { isaac_native_pulse_key(0x25); return; }
            if (nx > 0.65) { isaac_native_pulse_key(0x27); return; }
            isaac_native_pulse_key(0x0D);
            return;
        }
    }

    /* Universal fallback for Menu_Options, Menu_Mods, Menu_Challenge, PauseScreen */
    if (nx < 0.30 && ny >= 0.24 && ny <= 0.78) {
        isaac_native_pulse_key(0x25); /* VK_LEFT (adjust option / prev tab) */
    } else if (nx > 0.70 && ny >= 0.24 && ny <= 0.78) {
        isaac_native_pulse_key(0x27); /* VK_RIGHT (adjust option / next tab) */
    } else if (ny < 0.36) {
        isaac_native_pulse_key(0x26); /* VK_UP */
    } else if (ny > 0.68) {
        isaac_native_pulse_key(0x28); /* VK_DOWN */
    } else {
        isaac_native_pulse_key(0x0D); /* VK_RETURN (confirm / toggle mod) */
    }
}
