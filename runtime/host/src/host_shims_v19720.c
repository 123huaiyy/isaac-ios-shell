/* host_shims_v19720.c -- Additional shims required by Repentance+ v1.9.7.20.J514
 * (MSVC C++11 std::mutex _Mtx_* in-situ runtime, towupper, CreateFileA, Steam Init).
 */
#include "isaac_host.h"
#include "shim_decls.h"

#include <ctype.h>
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
