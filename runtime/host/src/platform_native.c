/* platform_native.c -- Native 64-bit host platform layer (iOS arm64 + Windows x64).
 *
 * Replaces all Emscripten/JS runtime bridges with direct native implementations:
 *   1. 512 MiB contiguous 32-bit guest arena (recomp_mem_base) with hardware null guard.
 *   2. Disk-backed case-insensitive VFS + pread windowing + persistent saves/mod data.
 *   3. Native keyboard, touch virtual controller, and 4-slot XInput / GCController state.
 *   4. Runtime GLSL Desktop -> GLES 3.0 / GLSL ES 1.00 shader auto-fixer for PC mods.
 *   5. High-precision monotonic clock, frame pacing, and clean host/lifted module binding.
 */
#include "isaac_host.h"
#include "isaac_mod_path.h"
#include "isaac_v19720_addrs.h"

#include <ctype.h>
#include <errno.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>

#if defined(_WIN32)
#  define WIN32_LEAN_AND_MEAN
#  include <windows.h>
#  include <direct.h>
#  include <io.h>
#else
#  include <dirent.h>
#  include <fcntl.h>
#  include <mach/mach_time.h>
#  include <pthread.h>
#  include <sys/mman.h>
#  include <unistd.h>
#  if defined(__APPLE__)
#    include <sys/sysctl.h>
#  endif
#endif

/* ---- 1. 512 MiB contiguous guest memory arena ---------------------------- */

#define ISAAC_ARENA_TOTAL_BYTES  (512u * 1024u * 1024u) /* 0x20000000 */
#define ISAAC_NULL_GUARD_BYTES   (4u * 1024u * 1024u)   /* [0x00000000, 0x00400000) */

uint8_t *recomp_mem_base = NULL;
static int g_arena_ready = 0;
static int g_image_loaded = 0;
static volatile int g_stop_requested = 0;

int isaac_image_is_loaded(void) { return g_image_loaded; }

int isaac_native_arena_init(void) {
    if (g_arena_ready && recomp_mem_base) return 1;
#if defined(_WIN32)
    /* Reserve 512 MiB, commit [0x00400000 .. 0x1FF00000) lazily/upfront; leave [0..4 MiB) reserved (faults on NULL). */
    uint8_t *base = (uint8_t *)VirtualAlloc(NULL, ISAAC_ARENA_TOTAL_BYTES, MEM_RESERVE, PAGE_NOACCESS);
    if (!base) {
        fprintf(stderr, "[isaac][arena] FATAL: VirtualAlloc reserve 512 MiB failed (%lu)\n", GetLastError());
        return 0;
    }
    size_t commit_len = (size_t)ISAAC_GUARD_VA - ISAAC_NULL_GUARD_BYTES;
    if (!VirtualAlloc(base + ISAAC_NULL_GUARD_BYTES, commit_len, MEM_COMMIT, PAGE_READWRITE)) {
        fprintf(stderr, "[isaac][arena] FATAL: VirtualAlloc commit failed (%lu)\n", GetLastError());
        VirtualFree(base, 0, MEM_RELEASE);
        return 0;
    }
    /* Commit guard page as RW initially so guard pattern can be armed, or leave NOACCESS */
    VirtualAlloc(base + ISAAC_GUARD_VA, ISAAC_GUARD_SIZE, MEM_COMMIT, PAGE_READWRITE);
    recomp_mem_base = base;
#else
    /* iOS/macOS arm64: mmap 512 MiB anonymous (demand-paged, zero physical RAM until touched!) */
    void *base = mmap(NULL, ISAAC_ARENA_TOTAL_BYTES, PROT_READ | PROT_WRITE,
                      MAP_PRIVATE | MAP_ANON, -1, 0);
    if (base == MAP_FAILED) {
        fprintf(stderr, "[isaac][arena] FATAL: mmap 512 MiB failed (errno=%d)\n", errno);
        return 0;
    }
    /* Hardware null-pointer guard on [0x00000000, 0x00400000) */
    mprotect(base, ISAAC_NULL_GUARD_BYTES, PROT_NONE);
    recomp_mem_base = (uint8_t *)base;
#endif
    g_arena_ready = 1;
    fprintf(stderr, "[isaac][arena] 512 MiB guest arena ready @ %p (heap 0x%08x..0x%08x, %u MiB)\n",
            (void *)recomp_mem_base, ISAAC_HEAP_VA, ISAAC_HEAP_VA + ISAAC_HEAP_SIZE,
            ISAAC_HEAP_SIZE >> 20);
    return 1;
}

int isaac_place_image(const uint8_t *blob, uint32_t len) {
    if (!isaac_native_arena_init()) return -10;
    if (len < 16 || memcmp(blob, "ISMG", 4) != 0) return -1;
    uint32_t ver = 0, count = 0, base = 0;
    memcpy(&ver, blob + 4, 4);
    memcpy(&count, blob + 8, 4);
    memcpy(&base, blob + 12, 4);
    if (ver != 1) return -2;
    const uint8_t *idx = blob + 16;
    const uint8_t *body = idx + (size_t)count * 8;
    /* Zero entire PE image virtual span first (BSS tail) */
    memset(isaac_g(ISAAC_IMAGE_BASE), 0, ISAAC_IMAGE_SIZE);
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t va = 0, n = 0;
        memcpy(&va, idx + 8 * i, 4);
        memcpy(&n, idx + 8 * i + 4, 4);
        if (va < ISAAC_IMAGE_BASE || (uint64_t)va + n > ISAAC_IMAGE_END) return -3;
        if (body + n > blob + len) return -4;
        memcpy(isaac_g(va), body, n);
        body += n;
    }
    g_image_loaded = 1;
    return (int)count;
}

int isaac_place_image_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "[isaac][arena] cannot open image file: %s\n", path);
        return -1;
    }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0 || sz > 64 * 1024 * 1024) { fclose(f); return -2; }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    if (!buf) { fclose(f); return -3; }
    size_t got = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    int rc = (got == (size_t)sz) ? isaac_place_image(buf, (uint32_t)sz) : -4;
    free(buf);
    return rc;
}

#define GUARD_PAT 0xA5C3D200u
void isaac_guard_arm(void) {
    if (!recomp_mem_base) return;
    uint32_t *p = (uint32_t *)isaac_g(ISAAC_GUARD_VA);
    uint32_t n = ISAAC_GUARD_SIZE / 4u;
    for (uint32_t i = 0; i < n; ++i) p[i] = GUARD_PAT ^ i;
}
uint32_t isaac_guard_check(void) {
    if (!recomp_mem_base) return 0;
    const uint32_t *p = (const uint32_t *)isaac_g(ISAAC_GUARD_VA);
    uint32_t n = ISAAC_GUARD_SIZE / 4u, bad = 0;
    for (uint32_t i = 0; i < n; ++i) if (p[i] != (GUARD_PAT ^ i)) ++bad;
    return bad;
}

/* ---- 2. Timing, exit, sleep ---------------------------------------------- */

double isaac_native_now_ms(void) {
#if defined(_WIN32)
    static LARGE_INTEGER freq;
    LARGE_INTEGER now;
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&now);
    return (double)now.QuadPart * 1000.0 / (double)freq.QuadPart;
#elif defined(__APPLE__)
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    uint64_t t = mach_absolute_time();
    return (double)t * ((double)tb.numer / (double)tb.denom) / 1e6;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
#endif
}

void isaac_native_sleep_ms(unsigned ms) {
#if defined(_WIN32)
    Sleep(ms);
#else
    usleep((useconds_t)ms * 1000u);
#endif
}

static void (*g_exit_cb)(int status) = NULL;
void isaac_native_set_exit_cb(void (*cb)(int)) { g_exit_cb = cb; }
void isaac_native_request_stop(void) { g_stop_requested = 1; }
int  isaac_native_stop_requested(void) { return g_stop_requested; }

void isaac_native_exit(int status) {
    fprintf(stderr, "[isaac][native] exit(%d) requested\n", status);
    if (g_exit_cb) { g_exit_cb(status); return; }
    exit(status);
}

/* ---- 3. Disk-backed VFS hooks (lazy read, windowed pread, persist) ------- */

extern int isaac_fs_seed_lazy(const char *path, uint32_t len);
extern int isaac_fs_seed_lazy_ranged(const char *path, uint32_t len);
typedef int (*isaac_fs_lazy_reader)(const char *src, uint8_t *dst, uint32_t len);
typedef int (*isaac_fs_lazy_preader)(const char *src, uint8_t *dst, uint32_t off, uint32_t len);
typedef int (*isaac_fs_persist_fn)(const char *key, const char *src, const uint8_t *data, uint32_t len);
typedef int (*isaac_fs_unlink_fn)(const char *key, const char *src);
extern void isaac_fs_set_lazy_reader(isaac_fs_lazy_reader fn);
extern void isaac_fs_set_lazy_preader(isaac_fs_lazy_preader fn);
extern void isaac_fs_set_persist_hooks(isaac_fs_persist_fn p, isaac_fs_unlink_fn u);

/* Map virtual seed keys ("resources/packed/repentance.a", "mods/foo/main.lua", etc.)
 * to real host filesystem paths for zero-RAM pread streaming. */
typedef struct {
    char *vpath;
    char *hpath;
    uint32_t size;
} native_vmap_t;

static native_vmap_t *g_vmap = NULL;
static uint32_t g_vmap_n = 0, g_vmap_cap = 0;
static char g_docs_root[1024];
static char g_bundle_root[1024];

static int normalize_game_path(const char *path, char *out, size_t cap) {
    const size_t root_length = sizeof("c:/isaac/") - 1;
    while (isaac_path_separator(*path)) ++path;
    size_t n = 0;
    while (*path) {
        if ((n == 0 || out[n - 1] == '/') && path[0] == '.' && isaac_path_separator(path[1])) {
            path += 2;
            continue;
        }
        char c = *path++;
        if (isaac_path_separator(c)) {
            if (!n || out[n - 1] == '/') continue;
            c = '/';
        }
        if (n + 1 >= cap) return 0;
        out[n++] = c;
    }
    out[n] = '\0';
    if (n >= root_length && !strncasecmp(out, "c:/isaac/", root_length))
        memmove(out, out + root_length, n + 1 - root_length);
    return 1;
}

typedef struct {
    uint32_t hash;
    uint32_t idx1; /* 1-based index into g_vmap; 0 = empty */
} vmap_ht_slot_t;

static vmap_ht_slot_t *g_vmap_ht = NULL;
static uint32_t g_vmap_ht_cap = 0;

static uint32_t vmap_hash_ci(const char *s) {
    uint32_t h = 2166136261u;
    for (; *s; ++s) {
        h ^= (uint32_t)(unsigned char)tolower((unsigned char)*s);
        h *= 16777619u;
    }
    return h;
}

static int vmap_eq_ci(const char *a, const char *b) {
    while (*a && *b && tolower((unsigned char)*a) == tolower((unsigned char)*b)) { ++a; ++b; }
    return *a == 0 && *b == 0;
}

static void vmap_ht_insert(uint32_t h, uint32_t idx1, const char *norm) {
    uint32_t mask = g_vmap_ht_cap - 1u;
    uint32_t pos = h & mask;
    for (;;) {
        vmap_ht_slot_t *s = &g_vmap_ht[pos];
        if (!s->idx1 || (s->hash == h && vmap_eq_ci(g_vmap[s->idx1 - 1u].vpath, norm))) {
            s->hash = h;
            s->idx1 = idx1;
            return;
        }
        pos = (pos + 1u) & mask;
    }
}

static int vmap_ht_ensure(void) {
    if (g_vmap_ht && (g_vmap_n + 1u) * 2u < g_vmap_ht_cap) return 1;
    uint32_t ncap = g_vmap_ht_cap ? g_vmap_ht_cap * 2u : 2048u;
    while ((g_vmap_n + 1u) * 2u >= ncap) ncap *= 2u;
    vmap_ht_slot_t *nht = (vmap_ht_slot_t *)calloc(ncap, sizeof(*nht));
    if (!nht) return 0;
    free(g_vmap_ht);
    g_vmap_ht = nht;
    g_vmap_ht_cap = ncap;
    for (uint32_t i = 0; i < g_vmap_n; ++i) {
        const char *vp = g_vmap[i].vpath;
        vmap_ht_insert(vmap_hash_ci(vp), i + 1u, vp);
    }
    return 1;
}

static void vmap_add(const char *vpath, const char *hpath, uint32_t size) {
    char norm[1024];
    if (!normalize_game_path(vpath, norm, sizeof norm)) return;
    char *vkey = strdup(norm), *host = strdup(hpath);
    if (!vkey || !host) { free(vkey); free(host); return; }
    if (g_vmap_n == g_vmap_cap) {
        uint32_t ncap = g_vmap_cap ? g_vmap_cap * 2u : 1024u;
        native_vmap_t *nv = (native_vmap_t *)realloc(g_vmap, (size_t)ncap * sizeof(*nv));
        if (!nv) { free(vkey); free(host); return; }
        g_vmap = nv; g_vmap_cap = ncap;
    }
    if (!vmap_ht_ensure()) { free(vkey); free(host); return; }
    g_vmap[g_vmap_n].vpath = vkey;
    g_vmap[g_vmap_n].hpath = host;
    g_vmap[g_vmap_n].size = size;
    uint32_t idx1 = ++g_vmap_n;
    vmap_ht_insert(vmap_hash_ci(norm), idx1, norm);
}

static const char *vmap_find(const char *vpath) {
    if (!vpath || !g_vmap_ht || !g_vmap_ht_cap) return NULL;
    char norm[1024];
    if (!normalize_game_path(vpath, norm, sizeof norm)) return NULL;
    uint32_t h = vmap_hash_ci(norm);
    uint32_t mask = g_vmap_ht_cap - 1u;
    uint32_t pos = h & mask;
    for (;;) {
        vmap_ht_slot_t *s = &g_vmap_ht[pos];
        if (!s->idx1) return NULL;
        if (s->hash == h && vmap_eq_ci(g_vmap[s->idx1 - 1u].vpath, norm)) return g_vmap[s->idx1 - 1u].hpath;
        pos = (pos + 1u) & mask;
    }
}

const char *isaac_native_resolve_host_path(const char *path, char *out, size_t cap) {
    if (!path || !*path) return path;
    /* 1. Try our mounted case-insensitive virtual map (covers resources/, mods/, data/, saves/) */
    const char *hp = vmap_find(path);
    if (hp) {
        snprintf(out, cap, "%s", hp);
        return out;
    }
    /* 2. Try direct host path if already exists */
    FILE *f = fopen(path, "rb");
    if (f) { fclose(f); return path; }
    /* 3. Try relative to docs_root then bundle_root */
    char norm[1024];
    if (!normalize_game_path(path, norm, sizeof norm)) return path;
    if (g_docs_root[0]) {
        snprintf(out, cap, "%s/%s", g_docs_root, norm);
        f = fopen(out, "rb");
        if (f) { fclose(f); return out; }
    }
    if (g_bundle_root[0]) {
        snprintf(out, cap, "%s/%s", g_bundle_root, norm);
        f = fopen(out, "rb");
        if (f) { fclose(f); return out; }
    }
    return path;
}

static int native_disk_read(const char *src, uint8_t *dst, uint32_t len) {
    const char *hp = vmap_find(src);
    if (!hp) hp = src;
    FILE *f = fopen(hp, "rb");
    if (!f) return 0;
    size_t got = fread(dst, 1, len, f);
    fclose(f);
    return got == len ? 1 : 0;
}

static int native_disk_pread(const char *src, uint8_t *dst, uint32_t off, uint32_t len) {
    const char *hp = vmap_find(src);
    if (!hp) hp = src;
#define ISAAC_PREAD_CACHE_CAP 16u
#define ISAAC_PREAD_BLK_SHIFT 17u                     /* 128 KiB aligned blocks */
#define ISAAC_PREAD_BLK_SIZE  (1u << ISAAC_PREAD_BLK_SHIFT)
#define ISAAC_PREAD_BLK_SLOTS 64u                     /* 8 MiB shared archive read-ahead LRU */
    if (len == 0u) return 0;

    static struct {
        const char *hp_ptr;
        char hp[1024];
#if defined(_WIN32)
        HANDLE handle;
#else
        int fd;
#endif
        uint64_t stamp;
    } s_fd_cache[ISAAC_PREAD_CACHE_CAP];
    static struct {
        uint8_t *data;
        const char *hp_ptr;
        uint32_t blk_idx;
        uint32_t valid;
        uint64_t stamp;
        char hp[256];
    } s_blk[ISAAC_PREAD_BLK_SLOTS];
    static uint64_t s_fd_clock = 0;
    static uint64_t s_blk_clock = 0;
    static int s_fd_inited = 0;
#if !defined(_WIN32)
    static pthread_mutex_t s_fd_mtx = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&s_fd_mtx);
#endif
    if (!s_fd_inited) {
        for (unsigned i = 0; i < ISAAC_PREAD_CACHE_CAP; ++i) {
#if defined(_WIN32)
            s_fd_cache[i].handle = INVALID_HANDLE_VALUE;
#else
            s_fd_cache[i].fd = -1;
#endif
        }
        s_fd_inited = 1;
    }

    /* Fast path: serve <= 128 KiB reads out of shared 8 MiB LRU block cache */
    if (len <= ISAAC_PREAD_BLK_SIZE && strlen(hp) < sizeof(s_blk[0].hp)) {
        uint32_t done = 0u;
        int cache_ok = 1;
        while (done < len) {
            uint32_t cur_off = off + done;
            uint32_t bidx = cur_off >> ISAAC_PREAD_BLK_SHIFT;
            uint32_t bin  = cur_off & (ISAAC_PREAD_BLK_SIZE - 1u);
            uint32_t want = ISAAC_PREAD_BLK_SIZE - bin;
            if (want > len - done) want = len - done;

            int hit = -1;
            int free_slot = -1;
            int lru_slot = 0;
            uint64_t lru_st = UINT64_MAX;
            for (unsigned i = 0; i < ISAAC_PREAD_BLK_SLOTS; ++i) {
                if (s_blk[i].data && s_blk[i].blk_idx == bidx && s_blk[i].valid > 0u &&
                    (s_blk[i].hp_ptr == hp || strcmp(s_blk[i].hp, hp) == 0)) {
                    hit = (int)i;
                    break;
                }
                if (!s_blk[i].data || s_blk[i].valid == 0u) {
                    if (free_slot < 0) free_slot = (int)i;
                } else if (s_blk[i].stamp < lru_st) {
                    lru_st = s_blk[i].stamp;
                    lru_slot = (int)i;
                }
            }
            if (hit < 0) {
                int slot = (free_slot >= 0) ? free_slot : lru_slot;
                if (!s_blk[slot].data) {
                    s_blk[slot].data = (uint8_t *)malloc(ISAAC_PREAD_BLK_SIZE);
                }
                if (!s_blk[slot].data) { cache_ok = 0; break; }

                /* Ensure open handle in FD cache */
                unsigned f_lru = 0;
                uint64_t f_st = UINT64_MAX;
                int found_fd = -1;
                for (unsigned i = 0; i < ISAAC_PREAD_CACHE_CAP; ++i) {
#if defined(_WIN32)
                    int open_ok = (s_fd_cache[i].handle != INVALID_HANDLE_VALUE);
#else
                    int open_ok = (s_fd_cache[i].fd >= 0);
#endif
                    if (open_ok && (s_fd_cache[i].hp_ptr == hp || strcmp(s_fd_cache[i].hp, hp) == 0)) {
                        found_fd = (int)i;
                        break;
                    }
                    if (!open_ok) { f_lru = i; f_st = 0; }
                    else if (s_fd_cache[i].stamp < f_st) { f_st = s_fd_cache[i].stamp; f_lru = i; }
                }
                if (found_fd < 0) {
#if defined(_WIN32)
                    HANDLE nfh = CreateFileA(hp, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                             NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_RANDOM_ACCESS, NULL);
                    if (nfh == INVALID_HANDLE_VALUE) { cache_ok = 0; break; }
                    if (s_fd_cache[f_lru].handle != INVALID_HANDLE_VALUE) CloseHandle(s_fd_cache[f_lru].handle);
                    s_fd_cache[f_lru].handle = nfh;
#else
                    int nfd = open(hp, O_RDONLY);
                    if (nfd < 0) { cache_ok = 0; break; }
                    if (s_fd_cache[f_lru].fd >= 0) close(s_fd_cache[f_lru].fd);
                    s_fd_cache[f_lru].fd = nfd;
#endif
                    s_fd_cache[f_lru].hp_ptr = hp;
                    snprintf(s_fd_cache[f_lru].hp, sizeof s_fd_cache[f_lru].hp, "%s", hp);
                    found_fd = (int)f_lru;
                }
                s_fd_cache[found_fd].stamp = ++s_fd_clock;
                uint32_t blk_off = bidx << ISAAC_PREAD_BLK_SHIFT;
                uint32_t bgot = 0u;
#if defined(_WIN32)
                DWORD dgot = 0;
                OVERLAPPED ov;
                memset(&ov, 0, sizeof ov);
                ov.Offset = blk_off;
                if (!ReadFile(s_fd_cache[found_fd].handle, s_blk[slot].data, ISAAC_PREAD_BLK_SIZE, &dgot, &ov)) {
                    if (GetLastError() != ERROR_HANDLE_EOF) { cache_ok = 0; break; }
                }
                bgot = (uint32_t)dgot;
#else
                ssize_t pgot = pread(s_fd_cache[found_fd].fd, s_blk[slot].data, ISAAC_PREAD_BLK_SIZE, (off_t)blk_off);
                if (pgot < 0) { cache_ok = 0; break; }
                bgot = (uint32_t)pgot;
#endif
                s_blk[slot].hp_ptr = hp;
                snprintf(s_blk[slot].hp, sizeof s_blk[slot].hp, "%s", hp);
                s_blk[slot].blk_idx = bidx;
                s_blk[slot].valid = bgot;
                hit = slot;
                if (bgot == 0u) break;
            }
            s_blk[hit].stamp = ++s_blk_clock;
            if (bin >= s_blk[hit].valid) break;
            uint32_t avail = s_blk[hit].valid - bin;
            uint32_t take = (avail < want) ? avail : want;
            memcpy(dst + done, s_blk[hit].data + bin, take);
            done += take;
            if (take < want) break;
        }
        if (cache_ok) {
#if !defined(_WIN32)
            pthread_mutex_unlock(&s_fd_mtx);
#endif
            return done > 0u ? (int)done : -1;
        }
    }

    /* Direct uncached read path for large (> 128 KiB) requests */
#if defined(_WIN32)
    HANDLE fh = INVALID_HANDLE_VALUE;
    unsigned lru_idx = 0;
    uint64_t lru_stamp = UINT64_MAX;
    for (unsigned i = 0; i < ISAAC_PREAD_CACHE_CAP; ++i) {
        if (s_fd_cache[i].handle != INVALID_HANDLE_VALUE &&
            (s_fd_cache[i].hp_ptr == hp || strcmp(s_fd_cache[i].hp, hp) == 0)) {
            fh = s_fd_cache[i].handle;
            s_fd_cache[i].stamp = ++s_fd_clock;
            break;
        }
        if (s_fd_cache[i].handle == INVALID_HANDLE_VALUE) {
            lru_idx = i;
            lru_stamp = 0;
        } else if (s_fd_cache[i].stamp < lru_stamp) {
            lru_stamp = s_fd_cache[i].stamp;
            lru_idx = i;
        }
    }
    if (fh == INVALID_HANDLE_VALUE) {
        fh = CreateFileA(hp, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                         NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_RANDOM_ACCESS, NULL);
        if (fh == INVALID_HANDLE_VALUE) return -1;
        if (s_fd_cache[lru_idx].handle != INVALID_HANDLE_VALUE) CloseHandle(s_fd_cache[lru_idx].handle);
        s_fd_cache[lru_idx].handle = fh;
        s_fd_cache[lru_idx].hp_ptr = hp;
        snprintf(s_fd_cache[lru_idx].hp, sizeof s_fd_cache[lru_idx].hp, "%s", hp);
        s_fd_cache[lru_idx].stamp = ++s_fd_clock;
    }
    DWORD got = 0;
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    ov.Offset = off;
    if (!ReadFile(fh, dst, len, &got, &ov)) {
        DWORD err = GetLastError();
        if (err == ERROR_HANDLE_EOF) return (int)got;
        return -1;
    }
    return (int)got;
#else
    int fd = -1;
    unsigned lru_idx = 0;
    uint64_t lru_stamp = UINT64_MAX;
    for (unsigned i = 0; i < ISAAC_PREAD_CACHE_CAP; ++i) {
        if (s_fd_cache[i].fd >= 0 &&
            (s_fd_cache[i].hp_ptr == hp || strcmp(s_fd_cache[i].hp, hp) == 0)) {
            fd = s_fd_cache[i].fd;
            s_fd_cache[i].stamp = ++s_fd_clock;
            break;
        }
        if (s_fd_cache[i].fd < 0) {
            lru_idx = i;
            lru_stamp = 0;
        } else if (s_fd_cache[i].stamp < lru_stamp) {
            lru_stamp = s_fd_cache[i].stamp;
            lru_idx = i;
        }
    }
    if (fd < 0) {
        fd = open(hp, O_RDONLY);
        if (fd < 0) { pthread_mutex_unlock(&s_fd_mtx); return -1; }
        if (s_fd_cache[lru_idx].fd >= 0) close(s_fd_cache[lru_idx].fd);
        s_fd_cache[lru_idx].fd = fd;
        s_fd_cache[lru_idx].hp_ptr = hp;
        snprintf(s_fd_cache[lru_idx].hp, sizeof s_fd_cache[lru_idx].hp, "%s", hp);
        s_fd_cache[lru_idx].stamp = ++s_fd_clock;
    }
    ssize_t got = pread(fd, dst, len, (off_t)off);
    pthread_mutex_unlock(&s_fd_mtx);
    return got >= 0 ? (int)got : -1;
#endif
}

static void mkdirs_for_file(const char *fullpath) {
    char tmp[1024];
    snprintf(tmp, sizeof(tmp), "%s", fullpath);
    for (char *p = tmp + 1; *p; ++p) {
        if (*p == '/' || *p == '\\') {
            char c = *p; *p = 0;
#if defined(_WIN32)
            _mkdir(tmp);
#else
            mkdir(tmp, 0755);
#endif
            *p = c;
        }
    }
}

static int build_persist_path(const char *key, const char *src, char *out, size_t cap) {
    const char *rel = (src && src[0]) ? src : key;
    const char *known = vmap_find(rel);
    if (known && g_docs_root[0]) {
        size_t i = 0;
        while (g_docs_root[i] && known[i] && (known[i] == g_docs_root[i] ||
               (isaac_path_separator(known[i]) && isaac_path_separator(g_docs_root[i])))) ++i;
        if (!g_docs_root[i] && isaac_path_separator(known[i])) {
            const int length = snprintf(out, cap, "%s", known);
            return length >= 0 && (size_t)length < cap;
        }
    }
    char normalized[1024];
    if (!normalize_game_path(rel, normalized, sizeof normalized) || !normalized[0]) return 0;
    rel = normalized;
    if (!strncasecmp(rel, "c:/", 3)) rel += 3;
    if (!*rel || strchr(rel, ':') || !strcmp(rel, "..") || !strncmp(rel, "../", 3) ||
        strstr(rel, "/../")) return 0;
    const size_t len = strlen(rel);
    if (len >= 3 && strcmp(rel + len - 3, "/..") == 0) return 0;
    const int length = snprintf(out, cap, "%s/%s", g_docs_root[0] ? g_docs_root : ".", rel);
    return length >= 0 && (size_t)length < cap;
}

static int native_disk_persist(const char *key, const char *src, const uint8_t *data, uint32_t len) {
    char full[1024];
    if (!build_persist_path(key, src, full, sizeof full)) return 0;
    mkdirs_for_file(full);
    char pending[sizeof full + sizeof ".isaac-tmp"];
    snprintf(pending, sizeof pending, "%s.isaac-tmp", full);
    FILE *f = fopen(pending, "wb");
    if (!f) return 0;
    const size_t written = len ? fwrite(data, 1, len, f) : 0;
    const int closed = fclose(f);
    int replaced = 0;
    if (!closed && written == len) {
#if defined(_WIN32)
        replaced = MoveFileExA(pending, full, MOVEFILE_REPLACE_EXISTING) != 0;
#else
        replaced = rename(pending, full) == 0;
#endif
    }
    if (replaced) {
        const char *rel = (src && src[0]) ? src : key;
        const char *previous = vmap_find(rel);
        if (!previous || strcmp(previous, full) != 0) vmap_add(rel, full, len);
        return 1;
    }
    remove(pending);
    return 0;
}

static int native_disk_unlink(const char *key, const char *src) {
    char full[1024];
    return build_persist_path(key, src, full, sizeof full) && remove(full) == 0;
}

static void seed_tree_recursive(const char *host_dir, const char *vprefix) {
#if defined(_WIN32)
    char pat[1024];
    snprintf(pat, sizeof(pat), "%s\\*", host_dir);
    WIN32_FIND_DATAA fd;
    HANDLE h = FindFirstFileA(pat, &fd);
    if (h == INVALID_HANDLE_VALUE) return;
    do {
        if (strcmp(fd.cFileName, ".") == 0 || strcmp(fd.cFileName, "..") == 0) continue;
        char hchild[1024], vchild[1024];
        snprintf(hchild, sizeof(hchild), "%s\\%s", host_dir, fd.cFileName);
        if (vprefix && vprefix[0])
            snprintf(vchild, sizeof(vchild), "%s/%s", vprefix, fd.cFileName);
        else
            snprintf(vchild, sizeof(vchild), "%s", fd.cFileName);
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            seed_tree_recursive(hchild, vchild);
        } else {
            uint32_t sz = fd.nFileSizeLow;
            if (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) {
                HANDLE fh = CreateFileA(hchild, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                        NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
                if (fh != INVALID_HANDLE_VALUE) {
                    LARGE_INTEGER li;
                    if (GetFileSizeEx(fh, &li)) sz = (uint32_t)li.QuadPart;
                    CloseHandle(fh);
                }
            }
            vmap_add(vchild, hchild, sz);
            if (sz >= (4u << 20))
                isaac_fs_seed_lazy_ranged(vchild, sz);
            else
                isaac_fs_seed_lazy(vchild, sz);
        }
    } while (FindNextFileA(h, &fd));
    FindClose(h);
#else
    DIR *d = opendir(host_dir);
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        char hchild[1024], vchild[1024];
        snprintf(hchild, sizeof(hchild), "%s/%s", host_dir, de->d_name);
        if (vprefix && vprefix[0])
            snprintf(vchild, sizeof(vchild), "%s/%s", vprefix, de->d_name);
        else
            snprintf(vchild, sizeof(vchild), "%s", de->d_name);
        struct stat st;
        if (stat(hchild, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            seed_tree_recursive(hchild, vchild);
        } else if (S_ISREG(st.st_mode)) {
            uint32_t sz = (uint32_t)st.st_size;
            vmap_add(vchild, hchild, sz);
            if (sz >= (4u << 20))
                isaac_fs_seed_lazy_ranged(vchild, sz);
            else
                isaac_fs_seed_lazy(vchild, sz);
        }
    }
    closedir(d);
#endif
}

void isaac_native_mount_dirs(const char *bundle_game_dir, const char *docs_dir) {
    if (bundle_game_dir) snprintf(g_bundle_root, sizeof(g_bundle_root), "%s", bundle_game_dir);
    if (docs_dir) snprintf(g_docs_root, sizeof(g_docs_root), "%s", docs_dir);
    isaac_fs_set_lazy_reader(native_disk_read);
    isaac_fs_set_lazy_preader(native_disk_pread);
    isaac_fs_set_persist_hooks(native_disk_persist, native_disk_unlink);

    if (bundle_game_dir && bundle_game_dir[0]) {
        char sub[1024];
        snprintf(sub, sizeof(sub), "%s/resources", bundle_game_dir);
        seed_tree_recursive(sub, "resources");
    }
    if (docs_dir && docs_dir[0]) {
        char sub[1024];
        /* Older builds wrote virtual C:/Isaac/Documents beneath isaac/.
         * Both layouts can already exist, so a direct copy takes precedence. */
        snprintf(sub, sizeof(sub), "%s/isaac/documents", docs_dir);
        seed_tree_recursive(sub, "documents");
        snprintf(sub, sizeof(sub), "%s/documents", docs_dir);
        seed_tree_recursive(sub, "documents");
        snprintf(sub, sizeof(sub), "%s/mods", docs_dir);
        seed_tree_recursive(sub, "mods");
        snprintf(sub, sizeof(sub), "%s/isaac/data", docs_dir);
        seed_tree_recursive(sub, "data");
        snprintf(sub, sizeof(sub), "%s/data", docs_dir);
        seed_tree_recursive(sub, "data");
        snprintf(sub, sizeof(sub), "%s/saves", docs_dir);
        seed_tree_recursive(sub, "saves");
        /* Seed top-level files in docs_dir (options.ini / persistentgamedata*.dat) without re-recursing mods/data/saves */
#if defined(_WIN32)
        snprintf(sub, sizeof(sub), "%s\\*", docs_dir);
        WIN32_FIND_DATAA fd;
        HANDLE h = FindFirstFileA(sub, &fd);
        if (h != INVALID_HANDLE_VALUE) {
            do {
                if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
                    char hchild[1024];
                    snprintf(hchild, sizeof(hchild), "%s\\%s", docs_dir, fd.cFileName);
                    vmap_add(fd.cFileName, hchild, fd.nFileSizeLow);
                    isaac_fs_seed_lazy(fd.cFileName, fd.nFileSizeLow);
                }
            } while (FindNextFileA(h, &fd));
            FindClose(h);
        }
#else
        DIR *d = opendir(docs_dir);
        if (d) {
            struct dirent *de;
            while ((de = readdir(d)) != NULL) {
                if (de->d_name[0] == '.') continue;
                char hchild[1024];
                snprintf(hchild, sizeof(hchild), "%s/%s", docs_dir, de->d_name);
                struct stat st;
                if (stat(hchild, &st) == 0 && S_ISREG(st.st_mode)) {
                    uint32_t sz = (uint32_t)st.st_size;
                    vmap_add(de->d_name, hchild, sz);
                    isaac_fs_seed_lazy(de->d_name, sz);
                }
            }
            closedir(d);
        }
#endif
    }
    fprintf(stderr, "[isaac][vfs] mounted %u native files (bundle=%s, docs=%s)\n",
            g_vmap_n, g_bundle_root, g_docs_root);
}

/* ---- 4. Native Input / Touch / XInput 4-slot State ----------------------- */

typedef struct {
    uint16_t buttons;
    uint8_t  lt, rt;
    int16_t  lx, ly, rx, ry;
    int      connected;
} isaac_pad_state_t;

#define ISAAC_TAP_LATCH_FRAMES 3
#define ISAAC_TAP_LATCH_MS     65.0

extern double emscripten_get_now(void);
static double input_now_ms(void) {
    return emscripten_get_now();
}

static isaac_pad_state_t g_pads[4];
static uint8_t  g_keys[512];
static uint8_t  g_key_hold[512];
static double   g_key_hold_until[512];
static uint8_t  g_pad_btn_hold[4][16];
static double   g_pad_btn_hold_until[4][16];
static uint8_t  g_pad_lt_hold[4];
static double   g_pad_lt_hold_until[4];
static uint8_t  g_pad_rt_hold[4];
static double   g_pad_rt_hold_until[4];
static uint16_t g_pad_prev_btns[4];
static uint8_t  g_pad_prev_lt[4];
static uint8_t  g_pad_prev_rt[4];

/* Safe-area HUD insets (ratios of drawable w/h) + user extra inward pad */
static float  g_safe_left_ratio   = 0.0f;
static float  g_safe_right_ratio  = 0.0f;
static float  g_safe_top_ratio    = 0.0f;
static float  g_safe_bottom_ratio = 0.0f;
static int    g_hud_safe_enabled  = 1;
static float  g_hud_extra_px      = 8.0f;

/* Pending discrete events drained on the engine thread inside isaac_input_poll_js */
#define ISAAC_EVQ_CAP 128u
typedef struct {
    int32_t kind; /* 1=key, 2=mouse_move, 3=mouse_btn */
    int32_t a, b, c;
} isaac_input_ev_t;
static isaac_input_ev_t g_evq[ISAAC_EVQ_CAP];
static unsigned g_evq_head = 0u, g_evq_count = 0u;

/* Pending canvas tap for Stardew-style Lua ModConfigMenu / DSS hit-testing */
static double   g_canvas_tap_nx = 0.5;
static double   g_canvas_tap_ny = 0.5;
static int      g_canvas_tap_pending = 0;

/* Queued multi-step menu navigation pulses (spaced cleanly across ticks) */
static int      g_step_vk = 0;
static int      g_step_remaining = 0;
static int      g_step_wait_frames = 0;
#if !defined(_WIN32)
static pthread_mutex_t g_input_mtx = PTHREAD_MUTEX_INITIALIZER;
#  define INPUT_LOCK()   pthread_mutex_lock(&g_input_mtx)
#  define INPUT_UNLOCK() pthread_mutex_unlock(&g_input_mtx)
#else
#  define INPUT_LOCK()   ((void)0)
#  define INPUT_UNLOCK() ((void)0)
#endif

static void (*g_rumble_cb)(int slot, uint16_t left, uint16_t right) = NULL;
static int g_max_frames = 0; /* >0 for headless smoke test frame limit */
static atomic_int g_frame_count;

void isaac_native_set_max_frames(int n) { g_max_frames = n; }
int  isaac_native_get_frame_count(void) { return atomic_load_explicit(&g_frame_count, memory_order_relaxed); }
void isaac_native_note_frame(void) { atomic_fetch_add_explicit(&g_frame_count, 1, memory_order_relaxed); }
void isaac_native_set_rumble_cb(void (*cb)(int, uint16_t, uint16_t)) { g_rumble_cb = cb; }

void isaac_native_set_key(int vk, int down) {
    if (vk < 0 || vk >= 512) return;
    double now = input_now_ms();
    INPUT_LOCK();
    uint8_t d = down ? 1u : 0u;
    if (d && !g_keys[vk]) {
        /* Guarantee quick taps remain pressed for at least ISAAC_TAP_LATCH_FRAMES
         * frames AND ISAAC_TAP_LATCH_MS wall-clock ms (2 full 30Hz Isaac ticks even
         * at 120 FPS!) so fast taps are never missed. */
        g_key_hold[vk] = ISAAC_TAP_LATCH_FRAMES;
        g_key_hold_until[vk] = now + ISAAC_TAP_LATCH_MS;
    }
    g_keys[vk] = d;
    INPUT_UNLOCK();
}

void isaac_native_set_pad(int slot, int connected, uint16_t buttons,
                          uint8_t lt, uint8_t rt,
                          int16_t lx, int16_t ly, int16_t rx, int16_t ry) {
    if (slot < 0 || slot >= 4) return;
    double now = input_now_ms();
    INPUT_LOCK();
    if (!connected) {
        memset(g_pad_btn_hold[slot], 0, sizeof g_pad_btn_hold[slot]);
        memset(g_pad_btn_hold_until[slot], 0, sizeof g_pad_btn_hold_until[slot]);
        g_pad_lt_hold[slot] = g_pad_rt_hold[slot] = 0;
        g_pad_lt_hold_until[slot] = g_pad_rt_hold_until[slot] = 0;
        buttons = 0;
        lt = rt = 0;
        lx = ly = rx = ry = 0;
    }
    uint16_t rising = (uint16_t)(buttons & ~g_pad_prev_btns[slot]);
    if (rising) {
        for (int b = 0; b < 16; ++b) {
            if (rising & (1u << b)) {
                g_pad_btn_hold[slot][b] = ISAAC_TAP_LATCH_FRAMES;
                g_pad_btn_hold_until[slot][b] = now + ISAAC_TAP_LATCH_MS;
            }
        }
    }
    if (lt > 64 && g_pad_prev_lt[slot] <= 64) {
        g_pad_lt_hold[slot] = ISAAC_TAP_LATCH_FRAMES;
        g_pad_lt_hold_until[slot] = now + ISAAC_TAP_LATCH_MS;
    }
    if (rt > 64 && g_pad_prev_rt[slot] <= 64) {
        g_pad_rt_hold[slot] = ISAAC_TAP_LATCH_FRAMES;
        g_pad_rt_hold_until[slot] = now + ISAAC_TAP_LATCH_MS;
    }
    g_pad_prev_btns[slot] = buttons;
    g_pad_prev_lt[slot] = lt;
    g_pad_prev_rt[slot] = rt;

    g_pads[slot].connected = connected;
    g_pads[slot].buttons = buttons;
    g_pads[slot].lt = lt;
    g_pads[slot].rt = rt;
    g_pads[slot].lx = lx;
    g_pads[slot].ly = ly;
    g_pads[slot].rx = rx;
    g_pads[slot].ry = ry;
    INPUT_UNLOCK();
}

static uint32_t g_xi_pkt = 1;
static uint32_t vk_to_scancode(int vk, int *ext) {
    *ext = 0;
    switch (vk) {
        case 0x1B: return 0x01; /* ESC */
        case 0x09: return 0x0F; /* TAB */
        case 0x0D: return 0x1C; /* RETURN */
        case 0x20: return 0x39; /* SPACE */
        case 0x57: return 0x11; /* W */
        case 0x41: return 0x1E; /* A */
        case 0x53: return 0x1F; /* S */
        case 0x44: return 0x20; /* D */
        case 0x45: return 0x12; /* E */
        case 0x51: return 0x10; /* Q */
        case 0x52: return 0x13; /* R */
        case 0x4C: return 0x26; /* L (MCM) */
        case 0x71: return 0x3C; /* F2 (EID) */
        case 0xC0: return 0x29; /* OEM_3 (~ Console) */
        case 0xA2: return 0x1D; /* LCONTROL */
        case 0x26: *ext = 1; return 0x48; /* UP */
        case 0x28: *ext = 1; return 0x50; /* DOWN */
        case 0x25: *ext = 1; return 0x4B; /* LEFT */
        case 0x27: *ext = 1; return 0x4D; /* RIGHT */
        default:   return 0x39;
    }
}

extern void isaac_input_key(uint32_t vk, uint32_t scancode, int extended, int down);
void isaac_native_pump_keys(void) {
    static uint8_t prev[512];
    static int last_tick_frame = -1;
    const int frame = isaac_native_get_frame_count();
    int tick = (frame != last_tick_frame);
    if (tick) last_tick_frame = frame;
    double now = input_now_ms();

    uint8_t cur[256];
    INPUT_LOCK();
    for (int vk = 1; vk < 256; ++vk) {
        int latched = (g_key_hold[vk] > 0) || (g_key_hold_until[vk] > now);
        uint8_t want = (g_keys[vk] || latched) ? 1u : 0u;
        cur[vk] = want;
        if (tick && g_key_hold[vk] > 0 && prev[vk]) {
            --g_key_hold[vk];
        }
        if (g_key_hold_until[vk] > 0.0 && now >= g_key_hold_until[vk]) {
            g_key_hold_until[vk] = 0.0;
        }
    }
    INPUT_UNLOCK();

    for (int vk = 1; vk < 256; ++vk) {
        if (cur[vk] != prev[vk]) {
            int ext = 0;
            uint32_t sc = vk_to_scancode(vk, &ext);
            isaac_input_key((uint32_t)vk, sc, ext, cur[vk] ? 1 : 0);
            prev[vk] = cur[vk];
        }
    }
}

__attribute__((weak)) void isaac_ios_get_drawable_size(int *dw, int *dh) {
    if (dw) *dw = 0;
    if (dh) *dh = 0;
}

__attribute__((weak)) int isaac_guest_menu_state(void) { return 0; }
__attribute__((weak)) void isaac_guest_handle_screen_tap(double nx, double ny, int phase) {
    (void)nx; (void)ny; (void)phase;
}

static void evq_push_locked(int32_t kind, int32_t a, int32_t b, int32_t c) {
    if (g_evq_count >= ISAAC_EVQ_CAP) {
        g_evq_head = (g_evq_head + 1u) % ISAAC_EVQ_CAP;
        --g_evq_count;
    }
    isaac_input_ev_t *e = &g_evq[(g_evq_head + g_evq_count) % ISAAC_EVQ_CAP];
    e->kind = kind;
    e->a = a;
    e->b = b;
    e->c = c;
    ++g_evq_count;
}

void isaac_native_set_safe_insets(float left_r, float right_r, float top_r, float bottom_r) {
    INPUT_LOCK();
    g_safe_left_ratio   = left_r   < 0.0f ? 0.0f : (left_r   > 0.25f ? 0.25f : left_r);
    g_safe_right_ratio  = right_r  < 0.0f ? 0.0f : (right_r  > 0.25f ? 0.25f : right_r);
    g_safe_top_ratio    = top_r    < 0.0f ? 0.0f : (top_r    > 0.25f ? 0.25f : top_r);
    g_safe_bottom_ratio = bottom_r < 0.0f ? 0.0f : (bottom_r > 0.25f ? 0.25f : bottom_r);
    INPUT_UNLOCK();
}

void isaac_native_set_hud_pad(int enabled, float extra_px) {
    INPUT_LOCK();
    g_hud_safe_enabled = enabled ? 1 : 0;
    g_hud_extra_px     = extra_px < 0.0f ? 0.0f : (extra_px > 60.0f ? 60.0f : extra_px);
    INPUT_UNLOCK();
}

void isaac_native_get_hud_pad(float *left_r, float *right_r, float *top_r, float *bottom_r,
                              int *enabled, float *extra_px) {
    INPUT_LOCK();
    if (left_r)   *left_r   = g_safe_left_ratio;
    if (right_r)  *right_r  = g_safe_right_ratio;
    if (top_r)    *top_r    = g_safe_top_ratio;
    if (bottom_r) *bottom_r = g_safe_bottom_ratio;
    if (enabled)  *enabled  = g_hud_safe_enabled;
    if (extra_px) *extra_px = g_hud_extra_px;
    INPUT_UNLOCK();
}

void isaac_native_pulse_key(int vk) {
    if (vk <= 0 || vk >= 512) return;
    double now = input_now_ms();
    INPUT_LOCK();
    if (g_keys[vk]) {
        evq_push_locked(1, (int32_t)vk, 0, 0);
    }
    g_key_hold[vk] = ISAAC_TAP_LATCH_FRAMES;
    g_key_hold_until[vk] = now + ISAAC_TAP_LATCH_MS;
    g_keys[vk] = 0u;
    INPUT_UNLOCK();
}

void isaac_native_schedule_steps(int vk, int count) {
    if (vk <= 0 || vk >= 512 || count <= 0) return;
    if (count > 12) count = 12;
    INPUT_LOCK();
    g_step_vk = vk;
    g_step_remaining = count;
    g_step_wait_frames = 0;
    INPUT_UNLOCK();
}

void isaac_native_mouse_move_norm(double nx, double ny) {
    if (nx < 0.0) nx = 0.0; else if (nx > 1.0) nx = 1.0;
    if (ny < 0.0) ny = 0.0; else if (ny > 1.0) ny = 1.0;
    int dw = 0, dh = 0;
    isaac_ios_get_drawable_size(&dw, &dh);
    if (dw <= 0 || dh <= 0) { dw = 1280; dh = 720; }
    int32_t mx = (int32_t)(nx * (double)dw + 0.5);
    int32_t my = (int32_t)(ny * (double)dh + 0.5);
    INPUT_LOCK();
    evq_push_locked(2, mx, my, 0);
    INPUT_UNLOCK();
}

void isaac_native_mouse_button(int button, int down) {
    INPUT_LOCK();
    evq_push_locked(3, button ? 1 : 0, down ? 1 : 0, 0);
    INPUT_UNLOCK();
}

void isaac_native_push_canvas_tap(double nx, double ny) {
    if (nx < 0.0) nx = 0.0; else if (nx > 1.0) nx = 1.0;
    if (ny < 0.0) ny = 0.0; else if (ny > 1.0) ny = 1.0;
    INPUT_LOCK();
    g_canvas_tap_nx = nx;
    g_canvas_tap_ny = ny;
    g_canvas_tap_pending = 1;
    INPUT_UNLOCK();
}

int isaac_native_pop_canvas_tap(double *nx_out, double *ny_out) {
    int ok = 0;
    INPUT_LOCK();
    if (g_canvas_tap_pending) {
        if (nx_out) *nx_out = g_canvas_tap_nx;
        if (ny_out) *ny_out = g_canvas_tap_ny;
        g_canvas_tap_pending = 0;
        ok = 1;
    }
    INPUT_UNLOCK();
    return ok;
}

int isaac_native_get_menu_state(void) {
    return isaac_guest_menu_state();
}

void isaac_native_screen_tap(double nx, double ny, int phase) {
    isaac_guest_handle_screen_tap(nx, ny, phase);
}

/* Hooks called by host_shims_win.c and host_shims_xinput.c */
int isaac_input_poll_js(int frame, int32_t *out) {
    static int last_pump_frame = -1;
    if (frame != last_pump_frame) {
        last_pump_frame = frame;
        int fire_step_vk = 0;
        double now = input_now_ms();
        INPUT_LOCK();
        if (g_step_remaining > 0 && g_step_vk > 0 && g_step_vk < 512) {
            if (g_step_wait_frames <= 0) {
                fire_step_vk = g_step_vk;
                --g_step_remaining;
                g_step_wait_frames = 4; /* ~2 game ticks apart so every menu edge registers */
                g_key_hold[fire_step_vk] = ISAAC_TAP_LATCH_FRAMES;
                g_key_hold_until[fire_step_vk] = now + ISAAC_TAP_LATCH_MS;
                g_keys[fire_step_vk] = 0u;
            } else {
                --g_step_wait_frames;
            }
        }
        INPUT_UNLOCK();
        isaac_native_pump_keys();
    }
    int has_ev = 0;
    if (out) {
        INPUT_LOCK();
        if (g_evq_count > 0u) {
            isaac_input_ev_t ev = g_evq[g_evq_head];
            g_evq_head = (g_evq_head + 1u) % ISAAC_EVQ_CAP;
            --g_evq_count;
            out[0] = ev.kind;
            out[1] = ev.a;
            out[2] = ev.b;
            out[3] = ev.c;
            has_ev = 1;
        }
        INPUT_UNLOCK();
    }
    return has_ev;
}

int isaac_xinput_state_js(int slot, uint8_t *out) {
    if (slot < 0 || slot >= 4 || !out) return 0;
    static int last_pad_frame[4] = { -1, -1, -1, -1 };
    const int frame = isaac_native_get_frame_count();
    int tick = (frame != last_pad_frame[slot]);
    if (tick) last_pad_frame[slot] = frame;
    double now = input_now_ms();

    isaac_pad_state_t st;
    INPUT_LOCK();
    st = g_pads[slot];
    if (st.connected) {
        for (int b = 0; b < 16; ++b) {
            int latched = (g_pad_btn_hold[slot][b] > 0) || (g_pad_btn_hold_until[slot][b] > now);
            if (latched) {
                st.buttons |= (uint16_t)(1u << b);
                if (tick && g_pad_btn_hold[slot][b] > 0) --g_pad_btn_hold[slot][b];
            }
            if (g_pad_btn_hold_until[slot][b] > 0.0 && now >= g_pad_btn_hold_until[slot][b]) {
                g_pad_btn_hold_until[slot][b] = 0.0;
            }
        }
        if (g_pad_lt_hold[slot] > 0 || g_pad_lt_hold_until[slot] > now) {
            if (st.lt < 255) st.lt = 255;
            if (tick && g_pad_lt_hold[slot] > 0) --g_pad_lt_hold[slot];
        }
        if (g_pad_lt_hold_until[slot] > 0.0 && now >= g_pad_lt_hold_until[slot]) {
            g_pad_lt_hold_until[slot] = 0.0;
        }
        if (g_pad_rt_hold[slot] > 0 || g_pad_rt_hold_until[slot] > now) {
            if (st.rt < 255) st.rt = 255;
            if (tick && g_pad_rt_hold[slot] > 0) --g_pad_rt_hold[slot];
        }
        if (g_pad_rt_hold_until[slot] > 0.0 && now >= g_pad_rt_hold_until[slot]) {
            g_pad_rt_hold_until[slot] = 0.0;
        }
    }
    INPUT_UNLOCK();

    if (!st.connected) return 0;
    memset(out, 0, 16);
    uint32_t pkt = ++g_xi_pkt;
    memcpy(out + 0, &pkt, 4);        /* dwPacketNumber */
    memcpy(out + 4, &st.buttons, 2); /* wButtons */
    out[6] = st.lt;                  /* bLeftTrigger */
    out[7] = st.rt;                  /* bRightTrigger */
    memcpy(out + 8,  &st.lx, 2);     /* sThumbLX */
    memcpy(out + 10, &st.ly, 2);     /* sThumbLY */
    memcpy(out + 12, &st.rx, 2);     /* sThumbRX */
    memcpy(out + 14, &st.ry, 2);     /* sThumbRY */
    return 1;
}

void isaac_xinput_rumble_js(int slot, int left, int right) {
    if (g_rumble_cb) g_rumble_cb(slot, (uint16_t)left, (uint16_t)right);
}

int isaac_editfile_js(int slot) { (void)slot; return 0; }
void isaac_preload_emit_js(const char *json) { (void)json; }
int  isaac_preload_sync_drip_js(int a, int b) { (void)a; (void)b; return 0; }

/* Frame present / yield hooks (overridden weakly by ios_gl_eagl.mm on iOS) */
__attribute__((weak)) void isaac_present_js(const uint8_t *px, int w, int h) {
    (void)px; (void)w; (void)h;
    isaac_native_note_frame();
    if (g_max_frames > 0 && isaac_native_get_frame_count() >= g_max_frames) {
        fprintf(stderr, "[isaac][native] reached max_frames=%d, stopping cleanly\n", g_max_frames);
        isaac_native_exit(0);
    }
}

__attribute__((weak)) int isaac_wants_frame_js(unsigned n) { (void)n; return 0; }

__attribute__((weak)) double isaac_device_memory_gb_js(void) {
#if defined(__APPLE__)
    uint64_t mem = 0;
    size_t sz = sizeof(mem);
    if (sysctlbyname("hw.memsize", &mem, &sz, NULL, 0) == 0 && mem > 0)
        return (double)mem / (1024.0 * 1024.0 * 1024.0);
#endif
    return 6.0;
}

__attribute__((weak)) void isaac_readpixels_stack_js(int x, int y, int w, int h) {
    (void)x; (void)y; (void)w; (void)h;
}

__attribute__((weak)) int isaac_native_gl_create_context(void) { return 1; }
__attribute__((weak)) int isaac_native_gl_make_current(int ctx) { (void)ctx; return 1; }

/* Weak audio backend hooks (strongly overridden by ios_audio_engine.mm on iOS) */
__attribute__((weak)) void isaac_audio_js_init(int trace, double max_lead) { (void)trace; (void)max_lead; }
__attribute__((weak)) void isaac_audio_js_buffer(uint32_t id, const uint8_t *pcm, uint32_t bytes, int ch, int bits, int rate) { (void)id;(void)pcm;(void)bytes;(void)ch;(void)bits;(void)rate; }
__attribute__((weak)) void isaac_audio_js_buffer_f32(uint32_t id, const float *c0, const float *c1, uint32_t frames, int rate) { (void)id;(void)c0;(void)c1;(void)frames;(void)rate; }
__attribute__((weak)) void isaac_audio_js_queue(uint32_t src, uint32_t buf) { (void)src;(void)buf; }
__attribute__((weak)) void isaac_audio_js_unqueue(uint32_t src, uint32_t n) { (void)src;(void)n; }
__attribute__((weak)) void isaac_audio_js_play(uint32_t src, uint32_t buf, float g, float p, int loop, float off) { (void)src;(void)buf;(void)g;(void)p;(void)loop;(void)off; }
__attribute__((weak)) void isaac_audio_js_stop(uint32_t src) { (void)src; }
__attribute__((weak)) void isaac_audio_js_clear(uint32_t src) { (void)src; }
__attribute__((weak)) void isaac_audio_js_delete(uint32_t src) { (void)src; }
__attribute__((weak)) void isaac_audio_js_gain(uint32_t src, float g) { (void)src;(void)g; }
__attribute__((weak)) void isaac_audio_js_pitch(uint32_t src, float p) { (void)src;(void)p; }
__attribute__((weak)) void isaac_audio_js_drop(uint32_t id) { (void)id; }
__attribute__((weak)) int  isaac_audio_js_state(void) { return 1; }
__attribute__((weak)) int  isaac_audio_js_stat(int w) { (void)w; return 0; }

/* ---- 5. Runtime GLSL Desktop -> GLES 3.0 / GLSL ES 1.00 Mod Shader Fixer -- */

char *isaac_fix_glsl_for_gles(const char *src, int is_fragment) {
    if (!src) return NULL;
    size_t len = strlen(src);
    /* Quick check: strip desktop `#version 110/120/130/330` and ensure precision in fragment shaders */
    size_t cap = len + 256;
    char *out = (char *)malloc(cap);
    if (!out) return NULL;
    size_t pos = 0;

    int has_precision = (strstr(src, "precision ") != NULL);
    if (is_fragment && !has_precision) {
        const char *hdr = "precision highp float;\nprecision highp int;\n";
        size_t hl = strlen(hdr);
        memcpy(out + pos, hdr, hl);
        pos += hl;
    }

    const char *p = src;
    while (*p) {
        const char *nl = strchr(p, '\n');
        size_t llen = nl ? (size_t)(nl - p + 1) : strlen(p);
        /* Skip `#version 110` / `#version 120` / `#version 130` / `#version 330 compatibility` */
        const char *trim = p;
        while (trim < p + llen && (*trim == ' ' || *trim == '\t')) ++trim;
        if (strncmp(trim, "#version", 8) == 0 && strstr(trim, "es") == NULL) {
            /* Comment out incompatible desktop version line so GLES compiles as GLSL ES 1.00 */
            if (pos + 4 >= cap) { cap *= 2; out = (char *)realloc(out, cap); }
            out[pos++] = '/'; out[pos++] = '/';
        }
        if (pos + llen + 16 >= cap) { cap = (pos + llen + 256) * 2; out = (char *)realloc(out, cap); }
        memcpy(out + pos, p, llen);
        pos += llen;
        p += llen;
    }
    out[pos] = '\0';
    return out;
}

/* ---- 6. Boot entrypoints ------------------------------------------------- */

int isaac_run_boot(int verbose) {
    isaac_boot_opts o;
    memset(&o, 0, sizeof(o));
    o.apply_relocations = 0;
    o.run_tls_callbacks = 1;
    o.run_initterms = 1;
    o.verbose = verbose;
    return isaac_boot_init(&o);
}

int isaac_run_main(void) {
    return isaac_boot_call_main(0, 0);
}
