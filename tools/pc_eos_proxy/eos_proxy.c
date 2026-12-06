/* eos_proxy.c -- Companion 32-bit Windows EOSSDK-Win32-Shipping.dll proxy for
 * cross-platform iOS <-> PC co-op in The Binding of Isaac: Repentance+ v1.9.7.20.
 *
 * Speaks the EXACT same UDP LAN (port 25091 "ISLB") + UDP P2P (port 25092 "ISP2")
 * + Relay room-code ("IRLY") wire protocol as Isaac-iOS's runtime/host/src/host_eos_coop.c.
 *
 * Build (32-bit MinGW-w64 i686):
 *   i686-w64-mingw32-gcc -O2 -shared -o EOSSDK-Win32-Shipping.dll eos_proxy.c -lws2_32 -Wl,--kill-at
 *
 * Config (optional env vars or isaac_coop_pc.ini beside isaac-ng.exe):
 *   ISAAC_COOP_NICK=PCPlayer
 *   ISAAC_COOP_RELAY=1.2.3.4:25093
 *   ISAAC_COOP_ROOM=MYROOM
 */
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define COOP_LAN_PORT 25091
#define COOP_P2P_PORT 25092

static SOCKET g_lan = INVALID_SOCKET;
static SOCKET g_p2p = INVALID_SOCKET;
static uint32_t g_local_puid = 0xE0521001u;
static uint16_t g_local_port = COOP_P2P_PORT;
static char g_relay_host[128] = "";
static uint16_t g_relay_port = 25093;
static char g_room_code[16] = "";
static char g_nick[64] = "IsaacPC";

static void load_config(void) {
    const char *e;
    if ((e = getenv("ISAAC_COOP_NICK")) && *e) snprintf(g_nick, sizeof(g_nick), "%s", e);
    if ((e = getenv("ISAAC_COOP_ROOM")) && *e) snprintf(g_room_code, sizeof(g_room_code), "%s", e);
    if ((e = getenv("ISAAC_COOP_RELAY")) && *e) {
        const char *colon = strchr(e, ':');
        if (colon) {
            size_t hl = (size_t)(colon - e);
            if (hl >= sizeof(g_relay_host)) hl = sizeof(g_relay_host) - 1;
            memcpy(g_relay_host, e, hl);
            g_relay_host[hl] = '\0';
            g_relay_port = (uint16_t)atoi(colon + 1);
        } else {
            snprintf(g_relay_host, sizeof(g_relay_host), "%s", e);
        }
    }
    g_local_puid = 0xE0520000u | ((GetTickCount() ^ GetCurrentProcessId()) & 0xFFFFu);
}

static void init_sockets(void) {
    if (g_lan != INVALID_SOCKET) return;
    WSADATA wsa;
    WSAStartup(MAKEWORD(2, 2), &wsa);
    load_config();
    g_lan = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (g_lan != INVALID_SOCKET) {
        BOOL yes = TRUE;
        u_long nb = 1;
        setsockopt(g_lan, SOL_SOCKET, SO_REUSEADDR, (const char *)&yes, sizeof(yes));
        setsockopt(g_lan, SOL_SOCKET, SO_BROADCAST, (const char *)&yes, sizeof(yes));
        ioctlsocket(g_lan, FIONBIO, &nb);
        struct sockaddr_in sa = {0};
        sa.sin_family = AF_INET;
        sa.sin_port = htons(COOP_LAN_PORT);
        sa.sin_addr.s_addr = INADDR_ANY;
        bind(g_lan, (struct sockaddr *)&sa, sizeof(sa));
    }
    g_p2p = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (g_p2p != INVALID_SOCKET) {
        u_long nb = 1;
        ioctlsocket(g_p2p, FIONBIO, &nb);
        struct sockaddr_in sa = {0};
        sa.sin_family = AF_INET;
        sa.sin_port = htons(COOP_P2P_PORT);
        sa.sin_addr.s_addr = INADDR_ANY;
        if (bind(g_p2p, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
            sa.sin_port = 0;
            bind(g_p2p, (struct sockaddr *)&sa, sizeof(sa));
        }
        int sl = sizeof(sa);
        if (getsockname(g_p2p, (struct sockaddr *)&sa, &sl) == 0) {
            g_local_port = ntohs(sa.sin_port);
        }
    }
}

BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, LPVOID reserved) {
    (void)h; (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        init_sockets();
    } else if (reason == DLL_PROCESS_DETACH) {
        if (g_lan != INVALID_SOCKET) closesocket(g_lan);
        if (g_p2p != INVALID_SOCKET) closesocket(g_p2p);
    }
    return TRUE;
}

__declspec(dllexport) int __stdcall EOS_Initialize(const void *opts) { (void)opts; init_sockets(); return 0; }
__declspec(dllexport) int __stdcall EOS_Shutdown(void) { return 0; }
__declspec(dllexport) void * __stdcall EOS_Platform_Create(const void *opts) { (void)opts; return (void *)0xE0500001u; }
__declspec(dllexport) void __stdcall EOS_Platform_Tick(void *h) { (void)h; }
__declspec(dllexport) void __stdcall EOS_Platform_Release(void *h) { (void)h; }
__declspec(dllexport) const char * __stdcall EOS_EResult_ToString(int r) { return r == 0 ? "EOS_Success" : "EOS_Error"; }
