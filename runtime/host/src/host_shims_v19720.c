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
