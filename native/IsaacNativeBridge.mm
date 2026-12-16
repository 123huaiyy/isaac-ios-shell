/* IsaacNativeBridge.mm -- Objective-C++ bridge connecting SwiftUI / UIKit / GCController /
 * CoreHaptics to dynamically loaded Frameworks/libisaac_host.dylib & libisaac_lifted.dylib.
 *
 * ZERO compile-time LC_LOAD_DYLIB dependency on libisaac_host.dylib so the main Isaac
 * executable launches as a 100% pure Apple UIKit/SwiftUI app on standard iOS, TrollStore,
 * and LiveContainer (single-app + Multitask), and reports any dylib dlopen error on screen.
 */
#import "IsaacNativeBridge.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#include <atomic>
#import <dlfcn.h>
#import <execinfo.h>
#import <fcntl.h>
#include <math.h>
#import <pthread.h>
#import <signal.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

typedef int  (*fn_isaac_place_image_file)(const char *path);
typedef void (*fn_isaac_guard_arm)(void);
typedef void (*fn_isaac_native_mount_dirs)(const char *bundle_game_dir, const char *docs_dir);
typedef int  (*fn_isaac_run_boot)(int verbose);
typedef int  (*fn_isaac_run_main)(void);
typedef void (*fn_isaac_native_request_stop)(void);
typedef int  (*fn_isaac_native_get_frame_count)(void);
typedef uint64_t (*fn_isaac_ios_presented_frame_count)(void);
typedef void (*fn_isaac_native_set_key)(int vk, int down);
typedef void (*fn_isaac_native_set_pad)(int slot, int connected, uint16_t buttons,
                                        uint8_t lt, uint8_t rt,
                                        int16_t lx, int16_t ly, int16_t rx, int16_t ry);
typedef void (*fn_isaac_native_set_rumble_cb)(void (*cb)(int, uint16_t, uint16_t));
typedef void (*fn_isaac_ios_attach_layer)(void *caeagl_layer_ptr);
typedef void (*fn_isaac_ios_mark_surface_dirty)(void);
typedef void (*fn_isaac_ios_set_target_fps)(int fps);
typedef void (*fn_isaac_native_set_safe_insets)(float left_r, float right_r, float top_r, float bottom_r);
typedef void (*fn_isaac_native_set_hud_pad)(int enabled, float extra_px);
typedef void (*fn_isaac_native_pulse_key)(int vk);
typedef void (*fn_isaac_native_mouse_move_norm)(double nx, double ny);
typedef void (*fn_isaac_native_mouse_button)(int button, int down);
typedef int  (*fn_isaac_native_get_menu_state)(void);
typedef void (*fn_isaac_native_screen_tap)(double nx, double ny, int phase);
typedef void (*fn_isaac_coop_set_nickname)(const char *name);
typedef void (*fn_isaac_coop_set_relay)(const char *host, uint16_t port, const char *room_code);
typedef int  (*fn_isaac_coop_get_status)(char *buf, int cap);
typedef void (*isaac_lifted_register_fn)(void);

struct HostAPI {
    fn_isaac_place_image_file       place_image_file;
    fn_isaac_guard_arm              guard_arm;
    fn_isaac_native_mount_dirs      mount_dirs;
    fn_isaac_run_boot               run_boot;
    fn_isaac_run_main               run_main;
    fn_isaac_native_request_stop    request_stop;
    fn_isaac_native_get_frame_count get_frame_count;
    fn_isaac_ios_presented_frame_count presented_frame_count;
    fn_isaac_native_set_key         set_key;
    fn_isaac_native_set_pad         set_pad;
    fn_isaac_native_set_rumble_cb   set_rumble_cb;
    fn_isaac_ios_attach_layer       attach_layer;
    fn_isaac_ios_mark_surface_dirty mark_surface_dirty;
    fn_isaac_ios_set_target_fps     set_target_fps;
    fn_isaac_native_set_safe_insets set_safe_insets;
    fn_isaac_native_set_hud_pad     set_hud_pad;
    fn_isaac_native_pulse_key       pulse_key;
    fn_isaac_native_mouse_move_norm mouse_move_norm;
    fn_isaac_native_mouse_button    mouse_button;
    fn_isaac_native_get_menu_state  get_menu_state;
    fn_isaac_native_screen_tap      screen_tap;
    fn_isaac_coop_set_nickname      coop_set_nickname;
    fn_isaac_coop_set_relay         coop_set_relay;
    fn_isaac_coop_get_status        coop_get_status;
    uint32_t                       *p_recomp_cur_va;
};

static HostAPI g_host = {};
static void *g_host_handle = NULL;
static void *g_lifted_handle = NULL;
static void *g_pending_gl_layer = NULL;
static int   g_pending_target_fps = 60;
static float g_pending_safe_l = 0.0f, g_pending_safe_r = 0.0f, g_pending_safe_t = 0.0f, g_pending_safe_b = 0.0f;
static int   g_pending_hud_pad_enabled = 1;
static float g_pending_hud_extra_px = 8.0f;
static std::atomic<bool> g_engine_running{false};
static pthread_t g_engine_thread;
static bool g_controller_monitor_started = false;
static bool g_logging_inited = false;

static char g_segs_path[1024];
static char g_bundle_dir[1024];
static char g_docs_dir[1024];
static char g_boot_log_path[1024];
static char g_crash_log_path[1024];
static char g_boot_stage[256] = "就绪";

static void set_stage(const char *s) {
    snprintf(g_boot_stage, sizeof(g_boot_stage), "%s", s ? s : "");
    fprintf(stderr, "[IsaacBridge][STAGE] %s\n", g_boot_stage);
    fflush(stderr);
}

static void isaac_crash_signal_handler(int sig, siginfo_t *info, void *uap) {
    (void)uap;
    int fd = -1;
    if (g_crash_log_path[0]) {
        fd = open(g_crash_log_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    }
    if (fd >= 0) {
        uint32_t cur_va = g_host.p_recomp_cur_va ? *g_host.p_recomp_cur_va : 0u;
        int frames = g_host.get_frame_count ? g_host.get_frame_count() : 0;
        char buf[512];
        int n = snprintf(buf, sizeof(buf),
                         "SIGNAL %d (code=%d, addr=%p)\nStage: %s\nGuest VA: 0x%08x\nFrames: %d\n\nBacktrace:\n",
                         sig,
                         info ? info->si_code : 0,
                         info ? info->si_addr : NULL,
                         g_boot_stage,
                         (unsigned)cur_va,
                         frames);
        if (n > 0) (void)write(fd, buf, (size_t)n);
        void *bt[48];
        int nbt = backtrace(bt, 48);
        if (nbt > 0) backtrace_symbols_fd(bt, nbt, fd);
        close(fd);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void isaac_objc_exception_handler(NSException *ex) {
    if (!g_crash_log_path[0]) return;
    NSString *txt = [NSString stringWithFormat:@"NSException: %@\nReason: %@\nStage: %s\n\nCallStack:\n%@\n",
                     ex.name, ex.reason, g_boot_stage,
                     [ex.callStackSymbols componentsJoinedByString:@"\n"]];
    [txt writeToFile:[NSString stringWithUTF8String:g_crash_log_path]
          atomically:YES
            encoding:NSUTF8StringEncoding
               error:nil];
}

/* Physical GCController polling -> XInput slots 0..3 */
static int g_physical_slots; /* Main thread. */

static bool poll_physical_controllers(void) {
    if (!g_host.set_pad) return false;
    NSArray<GCController *> *ctrls = [GCController controllers];
    int slot = 0;
    for (GCController *c in ctrls) {
        if (slot >= 4) break;
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (!gp) continue;
        if (slot == 0 && g_physical_slots == 0)
            g_host.set_pad(0, 0, 0, 0, 0, 0, 0, 0, 0);
        uint16_t btns = 0;
        if (gp.dpad.up.pressed)             btns |= 0x0001;
        if (gp.dpad.down.pressed)           btns |= 0x0002;
        if (gp.dpad.left.pressed)           btns |= 0x0004;
        if (gp.dpad.right.pressed)          btns |= 0x0008;
        if (gp.buttonMenu.pressed)          btns |= 0x0010;
        if (gp.buttonOptions && gp.buttonOptions.pressed) btns |= 0x0020;
        if (gp.leftThumbstickButton && gp.leftThumbstickButton.pressed)   btns |= 0x0040;
        if (gp.rightThumbstickButton && gp.rightThumbstickButton.pressed) btns |= 0x0080;
        if (gp.leftShoulder.pressed)        btns |= 0x0100;
        if (gp.rightShoulder.pressed)       btns |= 0x0200;
        if (gp.buttonA.pressed)             btns |= 0x1000;
        if (gp.buttonB.pressed)             btns |= 0x2000;
        if (gp.buttonX.pressed)             btns |= 0x4000;
        if (gp.buttonY.pressed)             btns |= 0x8000;
        uint8_t lt = (uint8_t)(gp.leftTrigger.value * 255.0f);
        uint8_t rt = (uint8_t)(gp.rightTrigger.value * 255.0f);
        int16_t lx = (int16_t)(gp.leftThumbstick.xAxis.value * 32767.0f);
        int16_t ly = (int16_t)(gp.leftThumbstick.yAxis.value * 32767.0f);
        int16_t rx = (int16_t)(gp.rightThumbstick.xAxis.value * 32767.0f);
        int16_t ry = (int16_t)(gp.rightThumbstick.yAxis.value * 32767.0f);
        g_host.set_pad(slot, 1, btns, lt, rt, lx, ly, rx, ry);
        ++slot;
    }
    for (int removed = slot; removed < g_physical_slots; ++removed)
        g_host.set_pad(removed, 0, 0, 0, 0, 0, 0, 0, 0);
    g_physical_slots = slot;
    return slot > 0;
}

static void ios_rumble_callback(int slot, uint16_t left, uint16_t right) {
    (void)slot;
    if (left == 0 && right == 0) return;
    float intensity = fmaxf((float)left, (float)right) / 65535.0f;
    if (intensity < 0.08f) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIImpactFeedbackStyle style = intensity > 0.6f ? UIImpactFeedbackStyleHeavy : UIImpactFeedbackStyleMedium;
        UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
        [gen impactOccurredWithIntensity:fminf(1.0f, intensity)];
    });
}

static void *engine_thread_entry(void *arg) {
    (void)arg;
    @autoreleasepool {
        g_engine_running = true;
        setenv("ISAAC_LOW_RAM", "1", 0);
        NSString *preferredLanguage = NSLocale.preferredLanguages.firstObject;
        NSString *savedLang = [NSUserDefaults.standardUserDefaults stringForKey:@"isaac.game.language"];
        NSString *gameRoot = [NSString stringWithUTF8String:g_bundle_dir];
        NSString *docsRoot = [NSString stringWithUTF8String:g_docs_dir];
        NSString *chinesePack = [gameRoot stringByAppendingPathComponent:@"resources/packed/repentance_zh.a"];
        NSString *docsChinesePack = [docsRoot stringByAppendingPathComponent:@"resources/packed/repentance_zh.a"];
        BOOL hasChinesePack = [NSFileManager.defaultManager fileExistsAtPath:chinesePack] ||
                              [NSFileManager.defaultManager fileExistsAtPath:docsChinesePack];
        BOOL wantZh = [savedLang isEqualToString:@"zh"] ||
                      (![savedLang isEqualToString:@"en"] && [preferredLanguage hasPrefix:@"zh"]);
        BOOL useChinese = wantZh && hasChinesePack;
        setenv("ISAAC_GAME_LANGUAGE", useChinese ? "zh" : "en", 1);
        fprintf(stderr, "[IsaacBridge] game language=%s (pref=%s)\n",
                useChinese ? "zh" : "en",
                savedLang ? savedLang.UTF8String : "auto");
        if (g_docs_dir[0]) {
            chdir(g_docs_dir);
        }
        if (g_host.set_rumble_cb) g_host.set_rumble_cb(ios_rumble_callback);
        if (g_pending_gl_layer && g_host.attach_layer) {
            g_host.attach_layer(g_pending_gl_layer);
        }
        if (g_host.set_target_fps) {
            g_host.set_target_fps(g_pending_target_fps);
        }
        if (g_host.set_safe_insets) {
            g_host.set_safe_insets(g_pending_safe_l, g_pending_safe_r, g_pending_safe_t, g_pending_safe_b);
        }
        if (g_host.set_hud_pad) {
            g_host.set_hud_pad(g_pending_hud_pad_enabled, g_pending_hud_extra_px);
        }

        set_stage("1/5 映射 512 MiB 内存与 isaac.segs.bin");
        int placed = g_host.place_image_file ? g_host.place_image_file(g_segs_path) : -99;
        if (placed < 0) {
            char msg[256];
            snprintf(msg, sizeof(msg), "失败: isaac_place_image_file(%d)", placed);
            set_stage(msg);
            g_engine_running = false;
            return NULL;
        }

        set_stage("2/5 初始化内存保护页与磁盘 VFS");
        if (g_host.guard_arm) g_host.guard_arm();
        if (g_host.mount_dirs) g_host.mount_dirs(g_bundle_dir, g_docs_dir);

        set_stage("3/5 运行 Win32 CRT / TLS / 静态构造 (v1.9.7.20)");
        int brc = g_host.run_boot ? g_host.run_boot(1) : -99;
        if (brc != 1) {
            char msg[256];
            snprintf(msg, sizeof(msg), "失败: isaac_run_boot 返回 %d", brc);
            set_stage(msg);
            g_engine_running = false;
            return NULL;
        }

        set_stage("4/5 进入 Repentance+ v1.9.7.20 主循环 (OpenGL ES 3.0)");
        int mrc = g_host.run_main ? g_host.run_main() : -99;
        char endmsg[128];
        snprintf(endmsg, sizeof(endmsg), "主循环已退出 (rc=%d)", mrc);
        set_stage(endmsg);
        g_engine_running = false;
    }
    return NULL;
}

static int read_tail_file(const char *path, char *out_buf, int out_cap) {
    if (!path || !path[0] || !out_buf || out_cap <= 1) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    if (sz <= 0) { fclose(f); out_buf[0] = 0; return 0; }
    long maxRead = (long)(out_cap - 1);
    long start = sz > maxRead ? (sz - maxRead) : 0;
    fseek(f, start, SEEK_SET);
    size_t got = fread(out_buf, 1, (size_t)(sz - start), f);
    fclose(f);
    out_buf[got] = 0;
    return (int)got;
}

extern "C" {

void isaac_bridge_setup_logging(const char *docs_isaac_dir) {
    if (g_logging_inited || !docs_isaac_dir || !docs_isaac_dir[0]) return;
    g_logging_inited = true;

    NSString *logsDir = [[NSString stringWithUTF8String:docs_isaac_dir] stringByAppendingPathComponent:@"logs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:logsDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    snprintf(g_boot_log_path, sizeof(g_boot_log_path), "%s/ios_boot.log", logsDir.UTF8String);
    snprintf(g_crash_log_path, sizeof(g_crash_log_path), "%s/last_crash.txt", logsDir.UTF8String);

    freopen(g_boot_log_path, "w", stderr);
    setvbuf(stderr, NULL, _IOLBF, 0);
    fprintf(stderr, "=== Isaac-iOS Repentance+ v1.9.7.20.J514 Boot Log (v12 Live FPS) ===\n");
    fprintf(stderr, "[IsaacBridge] bundle=%s\n", [NSBundle mainBundle].bundlePath.UTF8String);
    fprintf(stderr, "[IsaacBridge] frameworks=%s\n", [NSBundle mainBundle].privateFrameworksPath.UTF8String);
    fflush(stderr);

    NSSetUncaughtExceptionHandler(&isaac_objc_exception_handler);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = isaac_crash_signal_handler;
    sa.sa_flags = SA_SIGINFO;
    const int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP, SIGFPE };
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); ++i) {
        sigaction(sigs[i], &sa, NULL);
    }
}

int isaac_bridge_read_boot_log(char *out_buf, int out_cap) {
    fflush(stderr);
    return read_tail_file(g_boot_log_path, out_buf, out_cap);
}

int isaac_bridge_read_last_crash(char *out_buf, int out_cap) {
    return read_tail_file(g_crash_log_path, out_buf, out_cap);
}

void isaac_bridge_clear_last_crash(void) {
    if (g_crash_log_path[0]) remove(g_crash_log_path);
}

bool isaac_bridge_load_host_dylib(char *err_buf, int err_cap) {
    if (g_host_handle) return true;
    set_stage("0a/5 加载运行时 libisaac_host.dylib");

    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    NSString *fwPath = [NSBundle mainBundle].privateFrameworksPath;
    if (fwPath.length > 0) {
        [cands addObject:[fwPath stringByAppendingPathComponent:@"libisaac_host.dylib"]];
    }
    NSString *bundlePath = [NSBundle mainBundle].bundlePath;
    if (bundlePath.length > 0) {
        [cands addObject:[bundlePath stringByAppendingPathComponent:@"Frameworks/libisaac_host.dylib"]];
    }
    [cands addObject:@"@loader_path/Frameworks/libisaac_host.dylib"];
    [cands addObject:@"@rpath/libisaac_host.dylib"];

    const char *lastErr = "dlopen libisaac_host.dylib failed";
    for (NSString *cand in cands) {
        fprintf(stderr, "[IsaacBridge] dlopen host trying: %s\n", cand.UTF8String);
        fflush(stderr);
        void *h = dlopen(cand.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            g_host.place_image_file   = (fn_isaac_place_image_file)dlsym(h, "isaac_place_image_file");
            g_host.guard_arm          = (fn_isaac_guard_arm)dlsym(h, "isaac_guard_arm");
            g_host.mount_dirs         = (fn_isaac_native_mount_dirs)dlsym(h, "isaac_native_mount_dirs");
            g_host.run_boot           = (fn_isaac_run_boot)dlsym(h, "isaac_run_boot");
            g_host.run_main           = (fn_isaac_run_main)dlsym(h, "isaac_run_main");
            g_host.request_stop       = (fn_isaac_native_request_stop)dlsym(h, "isaac_native_request_stop");
            g_host.get_frame_count    = (fn_isaac_native_get_frame_count)dlsym(h, "isaac_native_get_frame_count");
            g_host.presented_frame_count = (fn_isaac_ios_presented_frame_count)dlsym(h, "isaac_ios_presented_frame_count");
            g_host.set_key            = (fn_isaac_native_set_key)dlsym(h, "isaac_native_set_key");
            g_host.set_pad            = (fn_isaac_native_set_pad)dlsym(h, "isaac_native_set_pad");
            g_host.set_rumble_cb      = (fn_isaac_native_set_rumble_cb)dlsym(h, "isaac_native_set_rumble_cb");
            g_host.attach_layer       = (fn_isaac_ios_attach_layer)dlsym(h, "isaac_ios_attach_layer");
            g_host.mark_surface_dirty = (fn_isaac_ios_mark_surface_dirty)dlsym(h, "isaac_ios_mark_surface_dirty");
            g_host.set_target_fps     = (fn_isaac_ios_set_target_fps)dlsym(h, "isaac_ios_set_target_fps");
            g_host.coop_set_nickname  = (fn_isaac_coop_set_nickname)dlsym(h, "isaac_coop_set_nickname");
            g_host.coop_set_relay     = (fn_isaac_coop_set_relay)dlsym(h, "isaac_coop_set_relay");
            g_host.coop_get_status    = (fn_isaac_coop_get_status)dlsym(h, "isaac_coop_get_status");
            g_host.p_recomp_cur_va    = (uint32_t *)dlsym(h, "recomp_cur_va");

            if (!g_host.place_image_file || !g_host.run_boot || !g_host.run_main) {
                lastErr = "libisaac_host.dylib loaded but required symbols missing";
                fprintf(stderr, "[IsaacBridge] %s\n", lastErr);
                fflush(stderr);
                continue;
            }
            g_host_handle = h;
            if (g_pending_gl_layer && g_host.attach_layer) {
                g_host.attach_layer(g_pending_gl_layer);
            }
            if (g_host.set_target_fps) {
                g_host.set_target_fps(g_pending_target_fps);
            }
            g_host.set_safe_insets = (fn_isaac_native_set_safe_insets)dlsym(h, "isaac_native_set_safe_insets");
            g_host.set_hud_pad     = (fn_isaac_native_set_hud_pad)dlsym(h, "isaac_native_set_hud_pad");
            g_host.pulse_key       = (fn_isaac_native_pulse_key)dlsym(h, "isaac_native_pulse_key");
            g_host.mouse_move_norm = (fn_isaac_native_mouse_move_norm)dlsym(h, "isaac_native_mouse_move_norm");
            g_host.mouse_button    = (fn_isaac_native_mouse_button)dlsym(h, "isaac_native_mouse_button");
            g_host.get_menu_state  = (fn_isaac_native_get_menu_state)dlsym(h, "isaac_native_get_menu_state");
            g_host.screen_tap      = (fn_isaac_native_screen_tap)dlsym(h, "isaac_native_screen_tap");
            if (g_host.set_safe_insets) {
                g_host.set_safe_insets(g_pending_safe_l, g_pending_safe_r, g_pending_safe_t, g_pending_safe_b);
            }
            if (g_host.set_hud_pad) {
                g_host.set_hud_pad(g_pending_hud_pad_enabled, g_pending_hud_extra_px);
            }
            fprintf(stderr, "[IsaacBridge] dlopen host OK: %s\n", cand.UTF8String);
            fflush(stderr);
            return true;
        }
        const char *e = dlerror();
        if (e) {
            lastErr = e;
            fprintf(stderr, "[IsaacBridge] dlopen host failed for %s: %s\n", cand.UTF8String, e);
            fflush(stderr);
        }
    }
    if (err_buf && err_cap > 0) snprintf(err_buf, (size_t)err_cap, "%s", lastErr);
    return false;
}

bool isaac_bridge_load_lifted_dylib(const char *dylib_path, char *err_buf, int err_cap) {
    if (!g_host_handle) {
        if (!isaac_bridge_load_host_dylib(err_buf, err_cap)) return false;
    }
    if (g_lifted_handle) return true;
    set_stage("0b/5 加载 ARM64 libisaac_lifted.dylib");

    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    if (dylib_path && dylib_path[0]) {
        [cands addObject:[NSString stringWithUTF8String:dylib_path]];
    } else {
        NSString *fwPath = [NSBundle mainBundle].privateFrameworksPath;
        if (fwPath.length > 0) {
            [cands addObject:[fwPath stringByAppendingPathComponent:@"libisaac_lifted.dylib"]];
        }
        NSString *bundlePath = [NSBundle mainBundle].bundlePath;
        if (bundlePath.length > 0) {
            [cands addObject:[bundlePath stringByAppendingPathComponent:@"Frameworks/libisaac_lifted.dylib"]];
        }
        [cands addObject:@"@loader_path/Frameworks/libisaac_lifted.dylib"];
        [cands addObject:@"@rpath/libisaac_lifted.dylib"];
    }

    const char *lastErr = "dlopen libisaac_lifted.dylib failed";
    for (NSString *cand in cands) {
        fprintf(stderr, "[IsaacBridge] dlopen lifted trying: %s\n", cand.UTF8String);
        fflush(stderr);
        void *h = dlopen(cand.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            isaac_lifted_register_fn reg = (isaac_lifted_register_fn)dlsym(h, "isaac_lifted_module_register");
            if (reg) reg();
            g_lifted_handle = h;
            fprintf(stderr, "[IsaacBridge] dlopen lifted OK: %s (reg=%p)\n", cand.UTF8String, (void *)reg);
            fflush(stderr);
            return true;
        }
        const char *e = dlerror();
        if (e) {
            lastErr = e;
            fprintf(stderr, "[IsaacBridge] dlopen lifted failed for %s: %s\n", cand.UTF8String, e);
            fflush(stderr);
        }
    }
    if (err_buf && err_cap > 0) snprintf(err_buf, (size_t)err_cap, "%s", lastErr);
    return false;
}

void isaac_bridge_attach_gl_layer(void *caeagl_layer) {
    g_pending_gl_layer = caeagl_layer;
    if (g_host.attach_layer) g_host.attach_layer(caeagl_layer);
}

void isaac_bridge_mark_surface_dirty(void) {
    if (g_host.mark_surface_dirty) g_host.mark_surface_dirty();
}

void isaac_bridge_set_target_fps(int fps) {
    g_pending_target_fps = fps;
    if (g_host.set_target_fps) g_host.set_target_fps(fps);
}

void isaac_bridge_set_safe_insets(float left_ratio, float right_ratio, float top_ratio, float bottom_ratio) {
    g_pending_safe_l = left_ratio;
    g_pending_safe_r = right_ratio;
    g_pending_safe_t = top_ratio;
    g_pending_safe_b = bottom_ratio;
    if (g_host.set_safe_insets) {
        g_host.set_safe_insets(left_ratio, right_ratio, top_ratio, bottom_ratio);
    }
}

void isaac_bridge_set_hud_pad(bool enabled, float extra_px) {
    g_pending_hud_pad_enabled = enabled ? 1 : 0;
    g_pending_hud_extra_px = extra_px;
    if (g_host.set_hud_pad) {
        g_host.set_hud_pad(g_pending_hud_pad_enabled, extra_px);
    }
}

void isaac_bridge_pulse_key(int vk) {
    if (g_host.pulse_key) g_host.pulse_key(vk);
}

void isaac_bridge_mouse_move_norm(double nx, double ny) {
    if (g_host.mouse_move_norm) g_host.mouse_move_norm(nx, ny);
}

void isaac_bridge_mouse_button(int button, bool down) {
    if (g_host.mouse_button) g_host.mouse_button(button, down ? 1 : 0);
}

int isaac_bridge_get_menu_state(void) {
    return g_host.get_menu_state ? g_host.get_menu_state() : 0;
}

void isaac_bridge_screen_tap(double nx, double ny, int phase) {
    if (g_host.screen_tap) g_host.screen_tap(nx, ny, phase);
}

bool isaac_bridge_start_engine(const char *segs_path,
                               const char *bundle_game_dir,
                               const char *docs_isaac_dir,
                               char *err_buf,
                               int err_cap) {
    if (g_engine_running) return true;
    if (docs_isaac_dir && docs_isaac_dir[0]) isaac_bridge_setup_logging(docs_isaac_dir);
    if (!g_host_handle) {
        if (!isaac_bridge_load_host_dylib(err_buf, err_cap)) return false;
    }
    if (!g_lifted_handle) {
        if (!isaac_bridge_load_lifted_dylib(NULL, err_buf, err_cap)) return false;
    }
    snprintf(g_segs_path, sizeof(g_segs_path), "%s", segs_path ? segs_path : "");
    snprintf(g_bundle_dir, sizeof(g_bundle_dir), "%s", bundle_game_dir ? bundle_game_dir : "");
    snprintf(g_docs_dir, sizeof(g_docs_dir), "%s", docs_isaac_dir ? docs_isaac_dir : "");

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8u * 1024u * 1024u);
    int rc = pthread_create(&g_engine_thread, &attr, engine_thread_entry, NULL);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        if (err_buf && err_cap > 0) snprintf(err_buf, (size_t)err_cap, "pthread_create failed (%d)", rc);
        return false;
    }
    pthread_detach(g_engine_thread);
    return true;
}

void isaac_bridge_request_stop(void)  { if (g_host.request_stop) g_host.request_stop(); }
bool isaac_bridge_is_running(void)    { return g_engine_running; }
int  isaac_bridge_frame_count(void)   { return g_host.get_frame_count ? g_host.get_frame_count() : 0; }
uint64_t isaac_bridge_presented_frame_count(void) {
    return g_host.presented_frame_count ? g_host.presented_frame_count() : 0;
}
int  isaac_bridge_get_boot_stage(char *out_buf, int out_cap) {
    if (!out_buf || out_cap <= 1) return 0;
    return snprintf(out_buf, (size_t)out_cap, "%s", g_boot_stage);
}

void isaac_bridge_set_key(int vk, bool down) {
    if (g_host.set_key) g_host.set_key(vk, down ? 1 : 0);
}

void isaac_bridge_tap_key(int vk, int hold_ms) {
    if (!g_host.set_key) return;
    g_host.set_key(vk, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold_ms > 0 ? hold_ms : 60) * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (g_host.set_key) g_host.set_key(vk, 0);
    });
}

void isaac_bridge_set_touch_pad(uint16_t buttons, uint8_t lt, uint8_t rt,
                                int16_t lx, int16_t ly, int16_t rx, int16_t ry) {
    if (!g_host.set_pad) return;
    if (poll_physical_controllers()) return;
    g_host.set_pad(0, 1, buttons, lt, rt, lx, ly, rx, ry);
}

void isaac_bridge_start_controller_monitor(void) {
    if (g_controller_monitor_started) return;
    g_controller_monitor_started = true;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSTimer *timer = [NSTimer timerWithTimeInterval:(1.0 / 60.0) repeats:YES block:^(NSTimer * _Nonnull t) {
            (void)t;
            poll_physical_controllers();
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    });
}

bool isaac_bridge_has_physical_controller(void) {
    for (GCController *controller in [GCController controllers])
        if (controller.extendedGamepad) return true;
    return false;
}

void isaac_bridge_coop_configure(const char *nickname, const char *relay_host, uint16_t relay_port, const char *room_code) {
    if (g_host.coop_set_nickname) g_host.coop_set_nickname(nickname);
    if (g_host.coop_set_relay) g_host.coop_set_relay(relay_host, relay_port, room_code);
}

int isaac_bridge_coop_status_json(char *out_buf, int out_cap) {
    if (!g_host.coop_get_status) {
        if (out_buf && out_cap > 2) {
            return snprintf(out_buf, (size_t)out_cap, "{\"connected\":false,\"peers\":0}");
        }
        return 0;
    }
    return g_host.coop_get_status(out_buf, out_cap);
}

} /* extern "C" */

static CGFloat isaacDrawableScale(CGSize bounds) {
    const CGFloat screenScale = fmin(UIScreen.mainScreen.scale, 2.0);
    const CGFloat viewArea = bounds.width * bounds.height;
    const CGFloat maxDrawablePixels = 800000.0;
    // Limit GPU fill on large displays. UIKit controls still use view points.
    return viewArea > 0.0 ? fmin(screenScale, sqrt(maxDrawablePixels / viewArea)) : screenScale;
}

/* Lazy OpenGLES CAEAGLLayer host view: ZERO compile-time OpenGLES linkage on main Isaac executable */
@implementation IsaacGLHostView

+ (Class)layerClass {
    static Class sLayerClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/OpenGLES.framework/OpenGLES", RTLD_LAZY | RTLD_GLOBAL);
        sLayerClass = NSClassFromString(@"CAEAGLLayer");
        if (!sLayerClass) {
            sLayerClass = [CALayer class];
        }
    });
    return sLayerClass;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self isaacCommonInit];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (self) {
        [self isaacCommonInit];
    }
    return self;
}

- (void)isaacCommonInit {
    self.opaque = YES;
    self.backgroundColor = [UIColor blackColor];
    CGFloat scale = isaacDrawableScale(self.bounds.size);
    self.contentScaleFactor = scale;
    CALayer *glLayer = self.layer;
    glLayer.opaque = YES;
    glLayer.contentsScale = scale;

    Class eaglClass = NSClassFromString(@"CAEAGLLayer");
    if (eaglClass && [glLayer isKindOfClass:eaglClass]) {
        NSString * __unsafe_unretained *pRetained = (NSString * __unsafe_unretained *)dlsym(RTLD_DEFAULT, "kEAGLDrawablePropertyRetainedBacking");
        NSString * __unsafe_unretained *pColorFmt = (NSString * __unsafe_unretained *)dlsym(RTLD_DEFAULT, "kEAGLDrawablePropertyColorFormat");
        NSString * __unsafe_unretained *pRGBA8    = (NSString * __unsafe_unretained *)dlsym(RTLD_DEFAULT, "kEAGLColorFormatRGBA8");
        NSString *kRetained = (pRetained && *pRetained) ? *pRetained : @"EAGLDrawablePropertyRetainedBacking";
        NSString *kColorFmt = (pColorFmt && *pColorFmt) ? *pColorFmt : @"EAGLDrawablePropertyColorFormat";
        NSString *kRGBA8    = (pRGBA8 && *pRGBA8)       ? *pRGBA8    : @"EAGLColorFormatRGBA8";
        NSDictionary *props = @{
            kRetained: @NO,
            kColorFmt: kRGBA8,
        };
        if ([glLayer respondsToSelector:NSSelectorFromString(@"setDrawableProperties:")]) {
            [glLayer setValue:props forKey:@"drawableProperties"];
        }
        isaac_bridge_attach_gl_layer((__bridge void *)glLayer);
    }
}

- (void)isaacPushSafeAreaInsets {
    CGSize sz = self.bounds.size;
    if (sz.width < 100.0 || sz.height < 100.0) return;
    UIEdgeInsets ins = self.safeAreaInsets;
    UIEdgeInsets wIns = self.window ? self.window.safeAreaInsets : UIEdgeInsetsZero;
    CGFloat l = fmax(ins.left, wIns.left);
    CGFloat r = fmax(ins.right, wIns.right);
    CGFloat t = fmax(ins.top, wIns.top);
    CGFloat b = fmax(ins.bottom, wIns.bottom);
    isaac_bridge_set_safe_insets((float)(fmax(0.0, l) / sz.width),
                                 (float)(fmax(0.0, r) / sz.width),
                                 (float)(fmax(0.0, t) / sz.height),
                                 (float)(fmax(0.0, b) / sz.height));
}

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    [self isaacPushSafeAreaInsets];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat scale = isaacDrawableScale(self.bounds.size);
    self.contentScaleFactor = scale;
    self.layer.contentsScale = scale;
    [self isaacPushSafeAreaInsets];
    isaac_bridge_mark_surface_dirty();
}

@end
