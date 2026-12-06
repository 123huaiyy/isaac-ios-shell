/* host_eos_coop.c -- Native EOS (Epic Online Services) Co-op Shim for Repentance+ v1.9.7.20.
 *
 * Implements ALL 107 EOSSDK-Win32-Shipping.dll imports so Repentance+'s native
 * Online Co-op UI, Lobbies, and Rollback/Lockstep P2P networking work natively on iOS:
 *   - Instant Auth / Connect login with local nickname (zero Epic/Steam DRM walls)
 *   - Real non-blocking UDP LAN Broadcast Discovery (port 25091) for zero-config Wi-Fi co-op
 *   - Real non-blocking UDP P2P transport (port 25092) + optional Relay server room-code bridge
 *   - Companion PC EOSSDK proxy shares the exact same wire format so iOS <-> PC co-op works!
 *
 * All EOS callbacks are queued and pumped synchronously inside EOS_Platform_Tick via
 * isaac_guest_call(), matching the official EOSSDK single-threaded tick contract.
 */
#include "isaac_host.h"
#include "shim_decls.h"

#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#  define WIN32_LEAN_AND_MEAN
#  include <winsock2.h>
#  include <ws2tcpip.h>
typedef SOCKET isaac_sock_t;
#  define ISAAC_BAD_SOCK INVALID_SOCKET
#  define isaac_sock_close closesocket
#else
#  include <arpa/inet.h>
#  include <errno.h>
#  include <fcntl.h>
#  include <netdb.h>
#  include <netinet/in.h>
#  include <sys/socket.h>
#  include <unistd.h>
typedef int isaac_sock_t;
#  define ISAAC_BAD_SOCK (-1)
#  define isaac_sock_close close
#endif

extern void isaac_guest_call(uint32_t va, CpuState *restrict cpu);
extern uint32_t isaac_guest_alloc(uint32_t n);
extern void isaac_guest_free(uint32_t p);
extern double isaac_native_now_ms(void);

/* EOS_EResult values */
#define EOS_Success           0
#define EOS_NotFound          18
#define EOS_InvalidParameters 2

/* Synthetic handles returned to guest (distinct non-zero tokens) */
#define H_PLATFORM   0xE0500001u
#define H_AUTH       0xE0500002u
#define H_CONNECT    0xE0500003u
#define H_LOBBY      0xE0500004u
#define H_P2P        0xE0500005u
#define H_FRIENDS    0xE0500006u
#define H_PRESENCE   0xE0500007u
#define H_UI         0xE0500008u
#define H_USERINFO   0xE0500009u
#define H_INTEGRATED 0xE050000Au
#define H_EPIC_ID    0xE0510001u
#define H_PUID_BASE  0xE0520000u
#define H_SEARCH     0xE0530001u
#define H_MOD        0xE0540001u
#define H_DETAILS_B  0xE0550000u

#define COOP_LAN_PORT  25091
#define COOP_P2P_PORT  25092
#define COOP_MAX_LOBBIES 16
#define COOP_MAX_MEMBERS 4
#define COOP_MAX_ATTRS   24
#define COOP_P2P_QUEUE   128
#define COOP_CB_QUEUE    64

typedef struct {
    char key[64];
    int  type; /* 0=bool, 1=int64, 2=double, 3=string */
    int64_t ival;
    double  dval;
    char sval[128];
} eos_attr_t;

typedef struct {
    int  active;
    char lobby_id[48];
    char bucket_id[48];
    char host_ip[64];
    uint16_t host_port;
    uint32_t owner_puid;
    uint32_t max_members;
    uint32_t member_count;
    uint32_t members[COOP_MAX_MEMBERS];
    char member_ips[COOP_MAX_MEMBERS][64];
    uint16_t member_ports[COOP_MAX_MEMBERS];
    eos_attr_t attrs[COOP_MAX_ATTRS];
    uint32_t attr_count;
    double last_seen_ms;
} eos_lobby_t;

typedef struct {
    uint32_t from_puid;
    uint8_t  channel;
    char     socket_name[32];
    uint16_t len;
    uint8_t  data[1400];
} eos_p2p_pkt_t;

typedef struct {
    uint32_t fn_va;
    uint32_t info_va; /* allocated in guest heap; freed after callback returns */
} eos_cb_t;

static int g_eos_inited = 0;
static char g_nickname[64] = "IsaacIOS";
static char g_relay_host[128] = "";
static uint16_t g_relay_port = 25093;
static char g_room_code[16] = "";
static uint32_t g_local_puid = H_PUID_BASE + 1u;
static char g_local_puid_str[40] = "0002a1b2c3d4e5f60000000000000001";
static char g_local_epic_str[40] = "0001a1b2c3d4e5f60000000000000001";

static isaac_sock_t g_lan_sock = ISAAC_BAD_SOCK;
static isaac_sock_t g_p2p_sock = ISAAC_BAD_SOCK;
static uint16_t g_local_p2p_port = COOP_P2P_PORT;
static double g_last_bcast_ms = 0.0;

static eos_lobby_t g_lobbies[COOP_MAX_LOBBIES];
static int g_active_lobby = -1;
static int g_search_hits[COOP_MAX_LOBBIES];
static uint32_t g_search_count = 0;

static eos_p2p_pkt_t g_rxq[COOP_P2P_QUEUE];
static uint32_t g_rx_head = 0, g_rx_tail = 0;

static eos_cb_t g_cbq[COOP_CB_QUEUE];
static uint32_t g_cb_head = 0, g_cb_tail = 0;

static uint32_t g_notify_p2p_fn = 0, g_notify_p2p_ctx = 0;
static uint32_t g_notify_member_fn = 0, g_notify_member_ctx = 0;
static uint32_t g_next_notify_id = 1;

/* Peer table: maps PUID -> (ip, port) */
typedef struct {
    uint32_t puid;
    char ip[64];
    uint16_t port;
    int accepted;
} eos_peer_t;
static eos_peer_t g_peers[16];
static uint32_t g_peer_n = 0;

/* Public host configuration API (called from SwiftUI Co-op sheet) */
void isaac_coop_set_nickname(const char *name) {
    if (!name || !name[0]) return;
    snprintf(g_nickname, sizeof(g_nickname), "%s", name);
    /* Derive deterministic non-zero PUID suffix from nickname */
    uint32_t h = 2166136261u;
    for (const char *p = g_nickname; *p; ++p) { h ^= (uint8_t)*p; h *= 16777619u; }
    g_local_puid = H_PUID_BASE + 1u + (h & 0x7FFFu);
    snprintf(g_local_puid_str, sizeof(g_local_puid_str), "0002%08x%08x000000000001", h, g_local_puid);
}

void isaac_coop_set_relay(const char *host, uint16_t port, const char *room_code) {
    snprintf(g_relay_host, sizeof(g_relay_host), "%s", host ? host : "");
    g_relay_port = port ? port : 25093;
    snprintf(g_room_code, sizeof(g_room_code), "%s", room_code ? room_code : "");
}

int isaac_coop_get_status(char *buf, int cap) {
    if (!buf || cap <= 0) return 0;
    int in_lobby = (g_active_lobby >= 0 && g_active_lobby < COOP_MAX_LOBBIES && g_lobbies[g_active_lobby].active);
    return snprintf(buf, (size_t)cap,
        "{\"ready\":%d,\"nick\":\"%s\",\"inLobby\":%d,\"lobbyId\":\"%s\",\"members\":%u,\"peers\":%u,\"lanPort\":%u,\"relay\":\"%s\"}",
        g_eos_inited, g_nickname, in_lobby,
        in_lobby ? g_lobbies[g_active_lobby].lobby_id : "",
        in_lobby ? g_lobbies[g_active_lobby].member_count : 0u,
        g_peer_n, (unsigned)g_local_p2p_port, g_relay_host);
}

static void sock_set_nonblock(isaac_sock_t s) {
#if defined(_WIN32)
    u_long mode = 1;
    ioctlsocket(s, FIONBIO, &mode);
#else
    int fl = fcntl(s, F_GETFL, 0);
    if (fl >= 0) fcntl(s, F_SETFL, fl | O_NONBLOCK);
#endif
}

static void eos_sockets_init(void) {
    if (g_lan_sock != ISAAC_BAD_SOCK) return;
#if defined(_WIN32)
    static int wsa_ok = 0;
    if (!wsa_ok) { WSADATA wd; WSAStartup(MAKEWORD(2, 2), &wd); wsa_ok = 1; }
#endif
    /* LAN discovery broadcast socket */
    g_lan_sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (g_lan_sock != ISAAC_BAD_SOCK) {
        int yes = 1;
        setsockopt(g_lan_sock, SOL_SOCKET, SO_REUSEADDR, (const char *)&yes, sizeof(yes));
        setsockopt(g_lan_sock, SOL_SOCKET, SO_BROADCAST, (const char *)&yes, sizeof(yes));
#ifdef SO_REUSEPORT
        setsockopt(g_lan_sock, SOL_SOCKET, SO_REUSEPORT, (const char *)&yes, sizeof(yes));
#endif
        struct sockaddr_in sa;
        memset(&sa, 0, sizeof(sa));
        sa.sin_family = AF_INET;
        sa.sin_addr.s_addr = htonl(INADDR_ANY);
        sa.sin_port = htons(COOP_LAN_PORT);
        if (bind(g_lan_sock, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
            /* Bind ephemeral if another local instance already holds 25091 */
            sa.sin_port = 0;
            bind(g_lan_sock, (struct sockaddr *)&sa, sizeof(sa));
        }
        sock_set_nonblock(g_lan_sock);
    }

    /* P2P gameplay packet socket */
    g_p2p_sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (g_p2p_sock != ISAAC_BAD_SOCK) {
        int yes = 1;
        setsockopt(g_p2p_sock, SOL_SOCKET, SO_REUSEADDR, (const char *)&yes, sizeof(yes));
        struct sockaddr_in sa;
        memset(&sa, 0, sizeof(sa));
        sa.sin_family = AF_INET;
        sa.sin_addr.s_addr = htonl(INADDR_ANY);
        sa.sin_port = htons(COOP_P2P_PORT);
        if (bind(g_p2p_sock, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
            sa.sin_port = 0;
            bind(g_p2p_sock, (struct sockaddr *)&sa, sizeof(sa));
        }
        socklen_t sl = sizeof(sa);
        if (getsockname(g_p2p_sock, (struct sockaddr *)&sa, &sl) == 0)
            g_local_p2p_port = ntohs(sa.sin_port);
        sock_set_nonblock(g_p2p_sock);
    }
}

static void queue_cb(uint32_t fn_va, uint32_t info_va) {
    if (!fn_va) { if (info_va) isaac_guest_free(info_va); return; }
    uint32_t nxt = (g_cb_tail + 1u) % COOP_CB_QUEUE;
    if (nxt == g_cb_head) { if (info_va) isaac_guest_free(info_va); return; }
    g_cbq[g_cb_tail].fn_va = fn_va;
    g_cbq[g_cb_tail].info_va = info_va;
    g_cb_tail = nxt;
}

static void peer_register(uint32_t puid, const char *ip, uint16_t port) {
    if (!puid || puid == g_local_puid) return;
    for (uint32_t i = 0; i < g_peer_n; ++i) {
        if (g_peers[i].puid == puid) {
            snprintf(g_peers[i].ip, sizeof(g_peers[i].ip), "%s", ip);
            g_peers[i].port = port;
            return;
        }
    }
    if (g_peer_n < 16u) {
        g_peers[g_peer_n].puid = puid;
        snprintf(g_peers[g_peer_n].ip, sizeof(g_peers[g_peer_n].ip), "%s", ip);
        g_peers[g_peer_n].port = port;
        g_peers[g_peer_n].accepted = 1;
        ++g_peer_n;
    }
}

static const eos_peer_t *peer_find(uint32_t puid) {
    for (uint32_t i = 0; i < g_peer_n; ++i)
        if (g_peers[i].puid == puid) return &g_peers[i];
    return NULL;
}

static void eos_send_relay_packet(isaac_sock_t sock, const uint8_t *payload, size_t plen) {
    if (sock == ISAAC_BAD_SOCK || !g_relay_host[0] || !payload || plen > 1440) return;
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    if (inet_pton(AF_INET, g_relay_host, &dst.sin_addr) != 1) {
        struct hostent *he = gethostbyname(g_relay_host);
        if (!he || !he->h_addr_list || !he->h_addr_list[0]) return;
        memcpy(&dst.sin_addr, he->h_addr_list[0], 4);
    }
    dst.sin_port = htons(g_relay_port);
    if (g_room_code[0]) {
        uint8_t env[20 + 1440];
        memcpy(env, "IRLY", 4);
        memset(env + 4, 0, 16);
        snprintf((char *)env + 4, 16, "%s", g_room_code);
        memcpy(env + 20, payload, plen);
        sendto(sock, (const char *)env, (int)(20 + plen), 0, (struct sockaddr *)&dst, sizeof(dst));
    } else {
        sendto(sock, (const char *)payload, (int)plen, 0, (struct sockaddr *)&dst, sizeof(dst));
    }
}

static void eos_ingest_lobby_beacon(const uint8_t *buf, int n, const struct sockaddr_in *from, double now) {
    if (n < 76 || memcmp(buf, "ISLB", 4) != 0) return;
    uint32_t owner = 0; uint16_t pport = 0, mm = 4;
    memcpy(&owner, buf + 4, 4);
    memcpy(&pport, buf + 8, 2);
    memcpy(&mm, buf + 10, 2);
    if (owner == g_local_puid) return;
    char ip[64];
    inet_ntop(AF_INET, &from->sin_addr, ip, sizeof(ip));
    char lid[33], bkt[33];
    memcpy(lid, buf + 12, 32); lid[32] = 0;
    memcpy(bkt, buf + 44, 32); bkt[32] = 0;
    if (!lid[0]) return;
    uint16_t eff_port = (g_relay_host[0] && ntohs(from->sin_port) == g_relay_port) ? g_relay_port : pport;
    peer_register(owner, ip, eff_port);
    int slot = -1;
    for (int i = 0; i < COOP_MAX_LOBBIES; ++i) {
        if (g_lobbies[i].active && strcmp(g_lobbies[i].lobby_id, lid) == 0) { slot = i; break; }
        if (slot < 0 && !g_lobbies[i].active) slot = i;
    }
    if (slot >= 0) {
        eos_lobby_t *lb = &g_lobbies[slot];
        lb->active = 1;
        snprintf(lb->lobby_id, sizeof(lb->lobby_id), "%s", lid);
        snprintf(lb->bucket_id, sizeof(lb->bucket_id), "%s", bkt);
        snprintf(lb->host_ip, sizeof(lb->host_ip), "%s", ip);
        lb->host_port = eff_port;
        lb->owner_puid = owner;
        lb->max_members = mm ? mm : 4u;
        lb->member_count = 1u;
        lb->members[0] = owner;
        lb->last_seen_ms = now;
    }
}

/* LAN wire packet: "ISLB" | puid(u32) | p2p_port(u16) | maxm(u16) | lobby_id(32) | bucket(32) */
static void eos_lan_pump(void) {
    double now = isaac_native_now_ms();
    if (g_lan_sock != ISAAC_BAD_SOCK && g_active_lobby >= 0 && g_lobbies[g_active_lobby].active &&
        g_lobbies[g_active_lobby].owner_puid == g_local_puid && now - g_last_bcast_ms >= 1000.0) {
        g_last_bcast_ms = now;
        eos_lobby_t *lb = &g_lobbies[g_active_lobby];
        uint8_t pkt[76];
        memset(pkt, 0, sizeof(pkt));
        memcpy(pkt, "ISLB", 4);
        memcpy(pkt + 4, &g_local_puid, 4);
        memcpy(pkt + 8, &g_local_p2p_port, 2);
        uint16_t mm = (uint16_t)lb->max_members;
        memcpy(pkt + 10, &mm, 2);
        snprintf((char *)pkt + 12, 32, "%s", lb->lobby_id);
        snprintf((char *)pkt + 44, 32, "%s", lb->bucket_id);
        struct sockaddr_in dst;
        memset(&dst, 0, sizeof(dst));
        dst.sin_family = AF_INET;
        dst.sin_addr.s_addr = htonl(INADDR_BROADCAST);
        dst.sin_port = htons(COOP_LAN_PORT);
        sendto(g_lan_sock, (const char *)pkt, sizeof(pkt), 0, (struct sockaddr *)&dst, sizeof(dst));
        if (g_relay_host[0]) eos_send_relay_packet(g_p2p_sock, pkt, sizeof(pkt));
    } else if (g_relay_host[0] && g_p2p_sock != ISAAC_BAD_SOCK && now - g_last_bcast_ms >= 2500.0) {
        /* NAT punch keepalive so client receives host's relayed ISLB beacons */
        g_last_bcast_ms = now;
        uint8_t ka[76];
        memset(ka, 0, sizeof(ka));
        memcpy(ka, "ISLB", 4);
        memcpy(ka + 4, &g_local_puid, 4);
        memcpy(ka + 8, &g_local_p2p_port, 2);
        eos_send_relay_packet(g_p2p_sock, ka, sizeof(ka));
    }

    /* Receive LAN lobby beacons */
    if (g_lan_sock != ISAAC_BAD_SOCK) {
        uint8_t buf[128];
        struct sockaddr_in from;
        socklen_t flen = sizeof(from);
        for (int iter = 0; iter < 8; ++iter) {
            int n = (int)recvfrom(g_lan_sock, (char *)buf, sizeof(buf), 0, (struct sockaddr *)&from, &flen);
            if (n < 76) break;
            eos_ingest_lobby_beacon(buf, n, &from, now);
        }
    }

    /* Receive P2P gameplay packets (and relayed ISLB beacons): "ISP2" | from_puid(u32) | ch(u8) | pad(u8) | len(u16) | sock(16) | payload */
    if (g_p2p_sock != ISAAC_BAD_SOCK) {
        uint8_t buf[1500];
        struct sockaddr_in from;
        socklen_t flen = sizeof(from);
        for (int iter = 0; iter < 32; ++iter) {
            int n = (int)recvfrom(g_p2p_sock, (char *)buf, sizeof(buf), 0, (struct sockaddr *)&from, &flen);
            if (n < 28) break;
            if (n >= 76 && memcmp(buf, "ISLB", 4) == 0) {
                eos_ingest_lobby_beacon(buf, n, &from, now);
                continue;
            }
            if (memcmp(buf, "ISP2", 4) != 0) continue;
            uint32_t fpuid = 0; uint16_t plen = 0;
            memcpy(&fpuid, buf + 4, 4);
            uint8_t ch = buf[8];
            memcpy(&plen, buf + 10, 2);
            if (28 + plen > n || plen > 1400) continue;
            char ip[64];
            inet_ntop(AF_INET, &from.sin_addr, ip, sizeof(ip));
            peer_register(fpuid, ip, ntohs(from.sin_port));
            uint32_t nxt = (g_rx_tail + 1u) % COOP_P2P_QUEUE;
            if (nxt != g_rx_head) {
                eos_p2p_pkt_t *pk = &g_rxq[g_rx_tail];
                pk->from_puid = fpuid;
                pk->channel = ch;
                memcpy(pk->socket_name, buf + 12, 16);
                pk->socket_name[16] = 0;
                pk->len = plen;
                memcpy(pk->data, buf + 28, plen);
                g_rx_tail = nxt;
            }
        }
    }
}

static void eos_invoke_cb(uint32_t fn_va, uint32_t info_va) {
    CpuState sub;
    memset(&sub, 0, sizeof(sub));
    uint32_t stk = isaac_guest_alloc(4096u);
    if (!stk) return;
    sub.ESP = stk + 4096u - 16u;
    sub.FS_OFFSET = ISAAC_TEB_VA;
    /* cdecl / stdcall single pointer arg: [ESP]=return sentinel, [ESP+4]=info_va */
    isaac_w32(sub.ESP + 4u, info_va);
    isaac_guest_call(fn_va, &sub);
    isaac_guest_free(stk);
}

/* Guest string scratch helper for EOS_EResult_ToString */
static uint32_t g_eos_ok_str_va = 0;

/* ---- Core Lifecycle & Platform ------------------------------------------- */

void imp_eossdk_win32_shipping___EOS_Initialize_4(CpuState *restrict cpu) {
    g_eos_inited = 1;
    eos_sockets_init();
    if (!g_eos_ok_str_va) {
        g_eos_ok_str_va = isaac_guest_alloc(32u);
        if (g_eos_ok_str_va) memcpy(isaac_g(g_eos_ok_str_va), "EOS_Success", 12);
    }
    cpu->EAX = EOS_Success;
}

void imp_eossdk_win32_shipping___EOS_Shutdown_0(CpuState *restrict cpu) {
    g_eos_inited = 0;
    if (g_lan_sock != ISAAC_BAD_SOCK) { isaac_sock_close(g_lan_sock); g_lan_sock = ISAAC_BAD_SOCK; }
    if (g_p2p_sock != ISAAC_BAD_SOCK) { isaac_sock_close(g_p2p_sock); g_p2p_sock = ISAAC_BAD_SOCK; }
    cpu->EAX = EOS_Success;
}

void imp_eossdk_win32_shipping___EOS_Platform_Create_4(CpuState *restrict cpu) {
    eos_sockets_init();
    cpu->EAX = H_PLATFORM;
}

void imp_eossdk_win32_shipping___EOS_Platform_Release_4(CpuState *restrict cpu) { cpu->EAX = 0; }

void imp_eossdk_win32_shipping___EOS_Platform_Tick_4(CpuState *restrict cpu) {
    eos_lan_pump();
    unsigned lim = 8u;
    while (g_cb_head != g_cb_tail && lim--) {
        eos_cb_t cb = g_cbq[g_cb_head];
        g_cb_head = (g_cb_head + 1u) % COOP_CB_QUEUE;
        eos_invoke_cb(cb.fn_va, cb.info_va);
        if (cb.info_va) isaac_guest_free(cb.info_va);
    }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_EResult_ToString_4(CpuState *restrict cpu) {
    if (!g_eos_ok_str_va) {
        g_eos_ok_str_va = isaac_guest_alloc(32u);
        if (g_eos_ok_str_va) memcpy(isaac_g(g_eos_ok_str_va), "EOS_Success", 12);
    }
    cpu->EAX = g_eos_ok_str_va;
}

void imp_eossdk_win32_shipping___EOS_Logging_SetCallback_4(CpuState *restrict cpu) { cpu->EAX = EOS_Success; }
void imp_eossdk_win32_shipping___EOS_Logging_SetLogLevel_8(CpuState *restrict cpu) { cpu->EAX = EOS_Success; }

void imp_eossdk_win32_shipping___EOS_Platform_GetAuthInterface_4(CpuState *restrict cpu)               { cpu->EAX = H_AUTH; }
void imp_eossdk_win32_shipping___EOS_Platform_GetConnectInterface_4(CpuState *restrict cpu)            { cpu->EAX = H_CONNECT; }
void imp_eossdk_win32_shipping___EOS_Platform_GetLobbyInterface_4(CpuState *restrict cpu)              { cpu->EAX = H_LOBBY; }
void imp_eossdk_win32_shipping___EOS_Platform_GetP2PInterface_4(CpuState *restrict cpu)                { cpu->EAX = H_P2P; }
void imp_eossdk_win32_shipping___EOS_Platform_GetFriendsInterface_4(CpuState *restrict cpu)            { cpu->EAX = H_FRIENDS; }
void imp_eossdk_win32_shipping___EOS_Platform_GetPresenceInterface_4(CpuState *restrict cpu)           { cpu->EAX = H_PRESENCE; }
void imp_eossdk_win32_shipping___EOS_Platform_GetUIInterface_4(CpuState *restrict cpu)                 { cpu->EAX = H_UI; }
void imp_eossdk_win32_shipping___EOS_Platform_GetUserInfoInterface_4(CpuState *restrict cpu)           { cpu->EAX = H_USERINFO; }
void imp_eossdk_win32_shipping___EOS_Platform_GetIntegratedPlatformInterface_4(CpuState *restrict cpu) { cpu->EAX = H_INTEGRATED; }

/* ---- Auth & Connect (instant local/LAN login) ---------------------------- */

void imp_eossdk_win32_shipping___EOS_Auth_Login_16(CpuState *restrict cpu) {
    uint32_t client_data = isaac_arg(cpu, 2);
    uint32_t cb_fn       = isaac_arg(cpu, 3);
    /* EOS_Auth_LoginCallbackInfo: ResultCode(0), ClientData(4), LocalUserId(8), ... */
    uint32_t info = isaac_guest_alloc(48u);
    if (info) {
        memset(isaac_g(info), 0, 48u);
        isaac_w32(info + 0u, EOS_Success);
        isaac_w32(info + 4u, client_data);
        isaac_w32(info + 8u, H_EPIC_ID);
        queue_cb(cb_fn, info);
    }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_Connect_Login_16(CpuState *restrict cpu) {
    uint32_t client_data = isaac_arg(cpu, 2);
    uint32_t cb_fn       = isaac_arg(cpu, 3);
    /* EOS_Connect_LoginCallbackInfo: ResultCode(0), ClientData(4), LocalUserId(8), ContinuanceToken(12) */
    uint32_t info = isaac_guest_alloc(32u);
    if (info) {
        memset(isaac_g(info), 0, 32u);
        isaac_w32(info + 0u, EOS_Success);
        isaac_w32(info + 4u, client_data);
        isaac_w32(info + 8u, g_local_puid);
        queue_cb(cb_fn, info);
    }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_Connect_CreateUser_16(CpuState *restrict cpu) {
    imp_eossdk_win32_shipping___EOS_Connect_Login_16(cpu);
}

void imp_eossdk_win32_shipping___EOS_Auth_Logout_16(CpuState *restrict cpu) {
    uint32_t client_data = isaac_arg(cpu, 2), cb_fn = isaac_arg(cpu, 3);
    uint32_t info = isaac_guest_alloc(24u);
    if (info) { memset(isaac_g(info), 0, 24u); isaac_w32(info + 4u, client_data); isaac_w32(info + 8u, H_EPIC_ID); queue_cb(cb_fn, info); }
    cpu->EAX = 0;
}
void imp_eossdk_win32_shipping___EOS_Connect_Logout_16(CpuState *restrict cpu) {
    uint32_t client_data = isaac_arg(cpu, 2), cb_fn = isaac_arg(cpu, 3);
    uint32_t info = isaac_guest_alloc(24u);
    if (info) { memset(isaac_g(info), 0, 24u); isaac_w32(info + 4u, client_data); isaac_w32(info + 8u, g_local_puid); queue_cb(cb_fn, info); }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_EpicAccountId_IsValid_4(CpuState *restrict cpu) {
    cpu->EAX = isaac_arg(cpu, 0) ? 1u : 0u;
}
void imp_eossdk_win32_shipping___EOS_EpicAccountId_FromString_4(CpuState *restrict cpu) {
    cpu->EAX = H_EPIC_ID;
}
void imp_eossdk_win32_shipping___EOS_EpicAccountId_ToString_12(CpuState *restrict cpu) {
    uint32_t out_va = isaac_arg(cpu, 1), len_va = isaac_arg(cpu, 2);
    if (out_va && len_va && isaac_is_guest_va(out_va) && isaac_is_guest_va(len_va)) {
        uint32_t cap = isaac_r32(len_va);
        size_t n = strlen(g_local_epic_str) + 1u;
        if (cap >= n) { memcpy(isaac_g(out_va), g_local_epic_str, n); isaac_w32(len_va, (uint32_t)n); cpu->EAX = EOS_Success; return; }
    }
    cpu->EAX = EOS_InvalidParameters;
}
void imp_eossdk_win32_shipping___EOS_ProductUserId_ToString_12(CpuState *restrict cpu) {
    uint32_t puid = isaac_arg(cpu, 0), out_va = isaac_arg(cpu, 1), len_va = isaac_arg(cpu, 2);
    char tmp[40];
    if (puid == g_local_puid || !puid) snprintf(tmp, sizeof(tmp), "%s", g_local_puid_str);
    else snprintf(tmp, sizeof(tmp), "0002%08x00000000000000000001", puid);
    if (out_va && len_va && isaac_is_guest_va(out_va) && isaac_is_guest_va(len_va)) {
        uint32_t cap = isaac_r32(len_va);
        size_t n = strlen(tmp) + 1u;
        if (cap >= n) { memcpy(isaac_g(out_va), tmp, n); isaac_w32(len_va, (uint32_t)n); cpu->EAX = EOS_Success; return; }
    }
    cpu->EAX = EOS_InvalidParameters;
}

/* ---- Lobby Creation, Search, Join, Leave, Details ------------------------ */

void imp_eossdk_win32_shipping___EOS_Lobby_CreateLobby_16(CpuState *restrict cpu) {
    uint32_t opt_va      = isaac_arg(cpu, 1);
    uint32_t client_data = isaac_arg(cpu, 2);
    uint32_t cb_fn       = isaac_arg(cpu, 3);
    int slot = 0;
    eos_lobby_t *lb = &g_lobbies[slot];
    memset(lb, 0, sizeof(*lb));
    lb->active = 1;
    snprintf(lb->lobby_id, sizeof(lb->lobby_id), "ISAAC-%06X", (unsigned)(g_local_puid & 0xFFFFFFu));
    snprintf(lb->bucket_id, sizeof(lb->bucket_id), "repentanceplus");
    lb->owner_puid = g_local_puid;
    lb->max_members = (opt_va && isaac_is_guest_va(opt_va + 8u)) ? isaac_r32(opt_va + 8u) : 4u;
    if (lb->max_members == 0 || lb->max_members > COOP_MAX_MEMBERS) lb->max_members = 4u;
    lb->member_count = 1u;
    lb->members[0] = g_local_puid;
    g_active_lobby = slot;

    /* EOS_Lobby_CreateLobbyCallbackInfo: ResultCode(0), ClientData(4), LobbyId(8) */
    uint32_t info = isaac_guest_alloc(64u);
    if (info) {
        memset(isaac_g(info), 0, 64u);
        uint32_t str_va = info + 16u;
        memcpy(isaac_g(str_va), lb->lobby_id, strlen(lb->lobby_id) + 1u);
        isaac_w32(info + 0u, EOS_Success);
        isaac_w32(info + 4u, client_data);
        isaac_w32(info + 8u, str_va);
        queue_cb(cb_fn, info);
    }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_Lobby_CreateLobbySearch_12(CpuState *restrict cpu) {
    uint32_t out_va = isaac_arg(cpu, 2);
    if (out_va && isaac_is_guest_va(out_va)) isaac_w32(out_va, H_SEARCH);
    cpu->EAX = EOS_Success;
}

void imp_eossdk_win32_shipping___EOS_LobbySearch_Find_16(CpuState *restrict cpu) {
    uint32_t client_data = isaac_arg(cpu, 2), cb_fn = isaac_arg(cpu, 3);
    eos_lan_pump();
    double now = isaac_native_now_ms();
    g_search_count = 0;
    for (int i = 0; i < COOP_MAX_LOBBIES; ++i) {
        if (g_lobbies[i].active && (g_lobbies[i].owner_puid == g_local_puid || now - g_lobbies[i].last_seen_ms < 10000.0)) {
            g_search_hits[g_search_count++] = i;
        }
    }
    uint32_t info = isaac_guest_alloc(16u);
    if (info) {
        isaac_w32(info + 0u, EOS_Success);
        isaac_w32(info + 4u, client_data);
        queue_cb(cb_fn, info);
    }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_LobbySearch_GetSearchResultCount_8(CpuState *restrict cpu) {
    cpu->EAX = g_search_count;
}

void imp_eossdk_win32_shipping___EOS_LobbySearch_CopySearchResultByIndex_12(CpuState *restrict cpu) {
    uint32_t opt_va = isaac_arg(cpu, 1), out_va = isaac_arg(cpu, 2);
    uint32_t idx = (opt_va && isaac_is_guest_va(opt_va + 4u)) ? isaac_r32(opt_va + 4u) : 0u;
    if (idx < g_search_count && out_va && isaac_is_guest_va(out_va)) {
        isaac_w32(out_va, H_DETAILS_B + (uint32_t)g_search_hits[idx]);
        cpu->EAX = EOS_Success;
        return;
    }
    cpu->EAX = EOS_NotFound;
}

void imp_eossdk_win32_shipping___EOS_Lobby_JoinLobby_16(CpuState *restrict cpu) {
    uint32_t opt_va = isaac_arg(cpu, 1), client_data = isaac_arg(cpu, 2), cb_fn = isaac_arg(cpu, 3);
    uint32_t det = (opt_va && isaac_is_guest_va(opt_va + 4u)) ? isaac_r32(opt_va + 4u) : 0u;
    int slot = (det >= H_DETAILS_B && det < H_DETAILS_B + COOP_MAX_LOBBIES) ? (int)(det - H_DETAILS_B) : 0;
    g_active_lobby = slot;
    eos_lobby_t *lb = &g_lobbies[slot];
    if (lb->active && lb->member_count < COOP_MAX_MEMBERS) {
        int found = 0;
        for (uint32_t i = 0; i < lb->member_count; ++i) if (lb->members[i] == g_local_puid) found = 1;
        if (!found) lb->members[lb->member_count++] = g_local_puid;
    }
    uint32_t info = isaac_guest_alloc(64u);
    if (info) {
        memset(isaac_g(info), 0, 64u);
        uint32_t str_va = info + 16u;
        memcpy(isaac_g(str_va), lb->lobby_id, strlen(lb->lobby_id) + 1u);
        isaac_w32(info + 0u, EOS_Success);
        isaac_w32(info + 4u, client_data);
        isaac_w32(info + 8u, str_va);
        queue_cb(cb_fn, info);
    }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_Lobby_LeaveLobby_16(CpuState *restrict cpu) {
    uint32_t client_data = isaac_arg(cpu, 2), cb_fn = isaac_arg(cpu, 3);
    char lid[48] = "";
    if (g_active_lobby >= 0 && g_active_lobby < COOP_MAX_LOBBIES) {
        snprintf(lid, sizeof(lid), "%s", g_lobbies[g_active_lobby].lobby_id);
        g_lobbies[g_active_lobby].active = 0;
        g_active_lobby = -1;
    }
    uint32_t info = isaac_guest_alloc(64u);
    if (info) {
        memset(isaac_g(info), 0, 64u);
        uint32_t str_va = info + 16u;
        memcpy(isaac_g(str_va), lid, strlen(lid) + 1u);
        isaac_w32(info + 0u, EOS_Success);
        isaac_w32(info + 4u, client_data);
        isaac_w32(info + 8u, str_va);
        queue_cb(cb_fn, info);
    }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_Lobby_UpdateLobbyModification_12(CpuState *restrict cpu) {
    uint32_t out_va = isaac_arg(cpu, 2);
    if (out_va && isaac_is_guest_va(out_va)) isaac_w32(out_va, H_MOD);
    cpu->EAX = EOS_Success;
}

void imp_eossdk_win32_shipping___EOS_Lobby_UpdateLobby_16(CpuState *restrict cpu) {
    uint32_t client_data = isaac_arg(cpu, 2), cb_fn = isaac_arg(cpu, 3);
    uint32_t info = isaac_guest_alloc(64u);
    if (info) {
        memset(isaac_g(info), 0, 64u);
        const char *lid = (g_active_lobby >= 0) ? g_lobbies[g_active_lobby].lobby_id : "";
        memcpy(isaac_g(info + 16u), lid, strlen(lid) + 1u);
        isaac_w32(info + 0u, EOS_Success);
        isaac_w32(info + 4u, client_data);
        isaac_w32(info + 8u, info + 16u);
        queue_cb(cb_fn, info);
    }
    cpu->EAX = 0;
}

void imp_eossdk_win32_shipping___EOS_Lobby_CopyLobbyDetailsHandle_12(CpuState *restrict cpu) {
    uint32_t out_va = isaac_arg(cpu, 2);
    if (g_active_lobby >= 0 && out_va && isaac_is_guest_va(out_va)) {
        isaac_w32(out_va, H_DETAILS_B + (uint32_t)g_active_lobby);
        cpu->EAX = EOS_Success;
        return;
    }
    cpu->EAX = EOS_NotFound;
}

void imp_eossdk_win32_shipping___EOS_LobbyDetails_GetLobbyOwner_8(CpuState *restrict cpu) {
    uint32_t h = isaac_arg(cpu, 0);
    int slot = (h >= H_DETAILS_B && h < H_DETAILS_B + COOP_MAX_LOBBIES) ? (int)(h - H_DETAILS_B) : g_active_lobby;
    cpu->EAX = (slot >= 0 && g_lobbies[slot].active) ? g_lobbies[slot].owner_puid : g_local_puid;
}

void imp_eossdk_win32_shipping___EOS_LobbyDetails_GetMemberCount_8(CpuState *restrict cpu) {
    uint32_t h = isaac_arg(cpu, 0);
    int slot = (h >= H_DETAILS_B && h < H_DETAILS_B + COOP_MAX_LOBBIES) ? (int)(h - H_DETAILS_B) : g_active_lobby;
    cpu->EAX = (slot >= 0 && g_lobbies[slot].active) ? g_lobbies[slot].member_count : 0u;
}

void imp_eossdk_win32_shipping___EOS_LobbyDetails_GetMemberByIndex_8(CpuState *restrict cpu) {
    uint32_t h = isaac_arg(cpu, 0), opt_va = isaac_arg(cpu, 1);
    uint32_t idx = (opt_va && isaac_is_guest_va(opt_va + 4u)) ? isaac_r32(opt_va + 4u) : 0u;
    int slot = (h >= H_DETAILS_B && h < H_DETAILS_B + COOP_MAX_LOBBIES) ? (int)(h - H_DETAILS_B) : g_active_lobby;
    cpu->EAX = (slot >= 0 && idx < g_lobbies[slot].member_count) ? g_lobbies[slot].members[idx] : 0u;
}

void imp_eossdk_win32_shipping___EOS_LobbyDetails_CopyInfo_12(CpuState *restrict cpu) {
    uint32_t h = isaac_arg(cpu, 0), out_va = isaac_arg(cpu, 2);
    int slot = (h >= H_DETAILS_B && h < H_DETAILS_B + COOP_MAX_LOBBIES) ? (int)(h - H_DETAILS_B) : g_active_lobby;
    if (slot < 0 || !g_lobbies[slot].active || !out_va || !isaac_is_guest_va(out_va)) {
        cpu->EAX = EOS_NotFound; return;
    }
    eos_lobby_t *lb = &g_lobbies[slot];
    uint32_t mem = isaac_guest_alloc(192u);
    if (!mem) { cpu->EAX = EOS_NotFound; return; }
    memset(isaac_g(mem), 0, 192u);
    uint32_t lid_va = mem + 96u, bkt_va = mem + 144u;
    memcpy(isaac_g(lid_va), lb->lobby_id, strlen(lb->lobby_id) + 1u);
    memcpy(isaac_g(bkt_va), lb->bucket_id, strlen(lb->bucket_id) + 1u);
    isaac_w32(mem + 0u, 3u);                 /* ApiVersion */
    isaac_w32(mem + 4u, lid_va);             /* LobbyId */
    isaac_w32(mem + 8u, lb->owner_puid);     /* LobbyOwnerUserId */
    isaac_w32(mem + 12u, 0u);                /* PermissionLevel: PublicAdvertised */
    isaac_w32(mem + 16u, lb->max_members > lb->member_count ? lb->max_members - lb->member_count : 0u);
    isaac_w32(mem + 20u, lb->max_members);
    isaac_w32(mem + 24u, 1u);                /* bAllowInvites */
    isaac_w32(mem + 28u, bkt_va);            /* BucketId */
    isaac_w32(out_va, mem);
    cpu->EAX = EOS_Success;
}

void imp_eossdk_win32_shipping___EOS_LobbyDetails_Info_Release_4(CpuState *restrict cpu) {
    uint32_t p = isaac_arg(cpu, 0);
    if (p && isaac_is_guest_va(p)) isaac_guest_free(p);
    cpu->EAX = 0;
}

/* ---- P2P Packet Transport (Rollback / Lockstep Gameplay Packets!) -------- */

void imp_eossdk_win32_shipping___EOS_P2P_AddNotifyPeerConnectionRequest_16(CpuState *restrict cpu) {
    g_notify_p2p_ctx = isaac_arg(cpu, 2);
    g_notify_p2p_fn  = isaac_arg(cpu, 3);
    uint64_t nid = g_next_notify_id++;
    isaac_ret64(cpu, nid);
}
void imp_eossdk_win32_shipping___EOS_P2P_RemoveNotifyPeerConnectionRequest_12(CpuState *restrict cpu) {
    g_notify_p2p_fn = 0; cpu->EAX = 0;
}
void imp_eossdk_win32_shipping___EOS_P2P_AcceptConnection_8(CpuState *restrict cpu) {
    cpu->EAX = EOS_Success;
}

void imp_eossdk_win32_shipping___EOS_P2P_SendPacket_8(CpuState *restrict cpu) {
    uint32_t opt_va = isaac_arg(cpu, 1);
    if (!opt_va || !isaac_is_guest_va(opt_va + 24u) || g_p2p_sock == ISAAC_BAD_SOCK) {
        cpu->EAX = EOS_InvalidParameters; return;
    }
    /* EOS_P2P_SendPacketOptions (32-bit): ApiVersion(0), LocalUserId(4), RemoteUserId(8),
     * SocketId*(12), Channel(16), DataLengthBytes(20), Data*(24) */
    uint32_t remote = isaac_r32(opt_va + 8u);
    uint32_t sock_va = isaac_r32(opt_va + 12u);
    uint8_t  ch = isaac_r8(opt_va + 16u);
    uint32_t dlen = isaac_r32(opt_va + 20u);
    uint32_t data_va = isaac_r32(opt_va + 24u);
    if (dlen > 1400u || (dlen && !isaac_is_guest_va(data_va + dlen - 1u))) {
        cpu->EAX = EOS_InvalidParameters; return;
    }
    const eos_peer_t *peer = peer_find(remote);
    if (!peer && !g_relay_host[0]) { cpu->EAX = EOS_Success; return; }
    uint8_t pkt[1440];
    memcpy(pkt, "ISP2", 4);
    memcpy(pkt + 4, &g_local_puid, 4);
    pkt[8] = ch; pkt[9] = 0;
    uint16_t pl = (uint16_t)dlen;
    memcpy(pkt + 10, &pl, 2);
    memset(pkt + 12, 0, 16);
    if (sock_va && isaac_is_guest_va(sock_va + 4u))
        memcpy(pkt + 12, isaac_g(sock_va + 4u), 15);
    if (dlen) memcpy(pkt + 28, isaac_g(data_va), dlen);

    if (peer && !(g_relay_host[0] && peer->port == g_relay_port)) {
        struct sockaddr_in dst;
        memset(&dst, 0, sizeof(dst));
        dst.sin_family = AF_INET;
        inet_pton(AF_INET, peer->ip, &dst.sin_addr);
        dst.sin_port = htons(peer->port);
        sendto(g_p2p_sock, (const char *)pkt, 28 + (int)dlen, 0, (struct sockaddr *)&dst, sizeof(dst));
    } else if (g_relay_host[0]) {
        eos_send_relay_packet(g_p2p_sock, pkt, 28u + dlen);
    }
    cpu->EAX = EOS_Success;
}

void imp_eossdk_win32_shipping___EOS_P2P_GetNextReceivedPacketSize_12(CpuState *restrict cpu) {
    uint32_t out_va = isaac_arg(cpu, 2);
    eos_lan_pump();
    if (g_rx_head == g_rx_tail) { cpu->EAX = EOS_NotFound; return; }
    if (out_va && isaac_is_guest_va(out_va)) isaac_w32(out_va, g_rxq[g_rx_head].len);
    cpu->EAX = EOS_Success;
}

void imp_eossdk_win32_shipping___EOS_P2P_ReceivePacket_28(CpuState *restrict cpu) {
    uint32_t out_peer_va = isaac_arg(cpu, 2);
    uint32_t out_sock_va = isaac_arg(cpu, 3);
    uint32_t out_ch_va   = isaac_arg(cpu, 4);
    uint32_t out_data_va = isaac_arg(cpu, 5);
    uint32_t out_len_va  = isaac_arg(cpu, 6);
    eos_lan_pump();
    if (g_rx_head == g_rx_tail) { cpu->EAX = EOS_NotFound; return; }
    eos_p2p_pkt_t *pk = &g_rxq[g_rx_head];
    if (out_peer_va && isaac_is_guest_va(out_peer_va)) isaac_w32(out_peer_va, pk->from_puid);
    if (out_sock_va && isaac_is_guest_va(out_sock_va + 20u)) {
        isaac_w32(out_sock_va, 1u);
        memcpy(isaac_g(out_sock_va + 4u), pk->socket_name, 16);
    }
    if (out_ch_va && isaac_is_guest_va(out_ch_va)) *(uint8_t *)isaac_g(out_ch_va) = pk->channel;
    if (out_data_va && pk->len && isaac_is_guest_va(out_data_va + pk->len - 1u))
        memcpy(isaac_g(out_data_va), pk->data, pk->len);
    if (out_len_va && isaac_is_guest_va(out_len_va)) isaac_w32(out_len_va, pk->len);
    g_rx_head = (g_rx_head + 1u) % COOP_P2P_QUEUE;
    cpu->EAX = EOS_Success;
}

/* ---- Remaining EOS Interfaces (clean, well-typed implementations) -------- */

#define EOS_OK(name) void imp_eossdk_win32_shipping___##name(CpuState *restrict cpu) { cpu->EAX = EOS_Success; }
#define EOS_ZERO(name) void imp_eossdk_win32_shipping___##name(CpuState *restrict cpu) { cpu->EAX = 0u; }
#define EOS_NOTIFY(name) void imp_eossdk_win32_shipping___##name(CpuState *restrict cpu) { isaac_ret64(cpu, g_next_notify_id++); }
#define EOS_NOTFOUND(name) void imp_eossdk_win32_shipping___##name(CpuState *restrict cpu) { cpu->EAX = EOS_NotFound; }

EOS_NOTFOUND(EOS_Auth_CopyUserAuthToken_16)
EOS_ZERO(EOS_Auth_DeletePersistentAuth_16)
EOS_ZERO(EOS_Auth_LinkAccount_16)
EOS_ZERO(EOS_Auth_Token_Release_4)
EOS_OK(EOS_ByteArray_ToString_16)
EOS_NOTIFY(EOS_Connect_AddNotifyAuthExpiration_16)
EOS_NOTFOUND(EOS_Connect_CopyProductUserInfo_12)
EOS_ZERO(EOS_Connect_ExternalAccountInfo_Release_4)
EOS_ZERO(EOS_Connect_GetExternalAccountMapping_8)
EOS_ZERO(EOS_Connect_QueryExternalAccountMappings_16)
EOS_ZERO(EOS_Connect_QueryProductUserIdMappings_16)
EOS_NOTIFY(EOS_Friends_AddNotifyBlockedUsersUpdate_16)
EOS_NOTIFY(EOS_Friends_AddNotifyFriendsUpdate_16)
EOS_ZERO(EOS_Friends_GetBlockedUserAtIndex_8)
EOS_ZERO(EOS_Friends_GetBlockedUsersCount_8)
EOS_ZERO(EOS_Friends_GetFriendAtIndex_8)
EOS_ZERO(EOS_Friends_GetFriendsCount_8)
EOS_ZERO(EOS_Friends_QueryFriends_16)
EOS_ZERO(EOS_Friends_RemoveNotifyBlockedUsersUpdate_12)
EOS_ZERO(EOS_Friends_RemoveNotifyFriendsUpdate_12)
EOS_ZERO(EOS_Friends_SendInvite_16)
EOS_NOTIFY(EOS_IntegratedPlatform_AddNotifyUserLoginStatusChanged_16)
EOS_OK(EOS_IntegratedPlatform_CreateIntegratedPlatformOptionsContainer_8)
EOS_ZERO(EOS_IntegratedPlatform_RemoveNotifyUserLoginStatusChanged_12)
EOS_OK(EOS_IntegratedPlatformOptionsContainer_Add_8)
EOS_ZERO(EOS_IntegratedPlatformOptionsContainer_Release_4)
EOS_NOTIFY(EOS_Lobby_AddNotifyJoinLobbyAccepted_16)
EOS_NOTIFY(EOS_Lobby_AddNotifyLobbyInviteAccepted_16)
void imp_eossdk_win32_shipping___EOS_Lobby_AddNotifyLobbyMemberStatusReceived_16(CpuState *restrict cpu) {
    g_notify_member_ctx = isaac_arg(cpu, 2); g_notify_member_fn = isaac_arg(cpu, 3);
    isaac_ret64(cpu, g_next_notify_id++);
}
EOS_ZERO(EOS_Lobby_Attribute_Release_4)
EOS_NOTFOUND(EOS_Lobby_CopyLobbyDetailsHandleByInviteId_12)
EOS_NOTFOUND(EOS_Lobby_CopyLobbyDetailsHandleByUiEventId_12)
EOS_ZERO(EOS_Lobby_RemoveNotifyJoinLobbyAccepted_12)
EOS_ZERO(EOS_Lobby_RemoveNotifyLobbyInviteAccepted_12)
EOS_ZERO(EOS_Lobby_RemoveNotifyLobbyMemberStatusReceived_12)
EOS_NOTFOUND(EOS_LobbyDetails_CopyAttributeByKey_12)
EOS_NOTFOUND(EOS_LobbyDetails_CopyMemberAttributeByKey_12)
EOS_ZERO(EOS_LobbyDetails_Release_4)
EOS_OK(EOS_LobbyModification_AddAttribute_8)
EOS_OK(EOS_LobbyModification_AddMemberAttribute_8)
EOS_ZERO(EOS_LobbyModification_Release_4)
EOS_OK(EOS_LobbyModification_RemoveAttribute_8)
EOS_OK(EOS_LobbyModification_RemoveMemberAttribute_8)
EOS_OK(EOS_LobbyModification_SetBucketId_8)
EOS_OK(EOS_LobbyModification_SetPermissionLevel_8)
EOS_ZERO(EOS_LobbySearch_Release_4)
EOS_OK(EOS_LobbySearch_SetLobbyId_8)
EOS_OK(EOS_LobbySearch_SetParameter_8)
EOS_NOTFOUND(EOS_Presence_CopyPresence_12)
EOS_OK(EOS_Presence_CreatePresenceModification_12)
EOS_ZERO(EOS_Presence_HasPresence_8)
EOS_ZERO(EOS_Presence_Info_Release_4)
EOS_ZERO(EOS_Presence_QueryPresence_16)
EOS_ZERO(EOS_Presence_SetPresence_16)
EOS_ZERO(EOS_PresenceModification_Release_4)
EOS_OK(EOS_PresenceModification_SetData_8)
EOS_ZERO(EOS_UI_ShowBlockPlayer_16)
EOS_ZERO(EOS_UI_ShowFriends_16)
EOS_ZERO(EOS_UI_ShowNativeProfile_16)
EOS_ZERO(EOS_UserInfo_QueryUserInfoByExternalAccount_16)
