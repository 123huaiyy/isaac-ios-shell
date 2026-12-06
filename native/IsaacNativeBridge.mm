/* IsaacNativeBridge.mm -- Objective-C++ bridge connecting SwiftUI / UIKit / GCController /
 * CoreHaptics to libisaac_host.dylib and dynamically loaded Frameworks/libisaac_lifted.dylib.
 * Includes full boot-log capture + POSIX signal & ObjC exception crash reporter on iOS.
 */
#import "IsaacNativeBridge.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <dlfcn.h>
#import <execinfo.h>
#import <fcntl.h>
#import <pthread.h>
#import <signal.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

extern "C" {
/* Host runtime exports (from libisaac_host.dylib) */
extern int  isaac_place_image_file(const char *path);
extern void isaac_guard_arm(void);
extern void isaac_native_mount_dirs(const char *bundle_game_dir, const char *docs_dir);
extern int  isaac_run_boot(int verbose);
extern int  isaac_run_main(void);
extern void isaac_native_request_stop(void);
extern int  isaac_native_get_frame_count(void);
extern void isaac_native_set_key(int vk, int down);
extern void isaac_native_set_pad(int slot, int connected, uint16_t buttons,
                                 uint8_t lt, uint8_t rt,
                                 int16_t lx, int16_t ly, int16_t rx, int16_t ry);
extern void isaac_native_set_rumble_cb(void (*cb)(int, uint16_t, uint16_t));
extern void isaac_ios_attach_layer(void *caeagl_layer_ptr);
extern void isaac_ios_mark_surface_dirty(void);
extern void isaac_ios_set_target_fps(int fps);
extern void isaac_coop_set_nickname(const char *name);
extern void isaac_coop_set_relay(const char *host, uint16_t port, const char *room_code);
extern int  isaac_coop_get_status(char *buf, int cap);
extern uint32_t recomp_cur_va;

typedef void (*isaac_lifted_register_fn)(void);
}

static void *g_lifted_handle = NULL;
static volatile bool g_engine_running = false;
static pthread_t g_engine_thread;
static bool g_controller_monitor_started = false;
static bool g_logging_inited = false;

static char g_segs_path[1024];
static char g_bundle_dir[1024];
static char g_docs_dir[1024];
static char g_boot_log_path[1024];
static char g_crash_log_path[1024];
static char g_boot_stage[256] = "就绪";

__attribute__((constructor))
static void isaac_bridge_ctor_probe(void) {
    @autoreleasepool {
        NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        if (docs.count > 0) {
            NSString *logDir = [docs.firstObject stringByAppendingPathComponent:@"Isaac/logs"];
            [[NSFileManager defaultManager] createDirectoryAtPath:logDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *p = [logDir stringByAppendingPathComponent:@"ios_ctor.log"];
            NSString *msg = [NSString stringWithFormat:@"Loaded OK! bundle=%@\n", [NSBundle mainBundle].bundlePath];
            [msg writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
}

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
        char buf[512];
        int n = snprintf(buf, sizeof(buf),
                         "SIGNAL %d (code=%d, addr=%p)\nStage: %s\nGuest VA: 0x%08x\nFrames: %d\n\nBacktrace:\n",
                         sig,
                         info ? info->si_code : 0,
                         info ? info->si_addr : NULL,
                         g_boot_stage,
                         (unsigned)recomp_cur_va,
                         isaac_native_get_frame_count());
        if (n > 0) (void)write(fd, buf, (size_t)n);
        void *bt[48];
        int nbt = backtrace(bt, 48);
        if (nbt > 0) backtrace_symbols_fd(bt, nbt, fd);
        close(fd);
    }
    /* Re-raise default handler so iOS generates standard .ips report too */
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
static void poll_physical_controllers(void) {
    NSArray<GCController *> *ctrls = [GCController controllers];
    if (ctrls.count == 0) return;
    int slot = 0;
    for (GCController *c in ctrls) {
        if (slot >= 4) break;
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (!gp) continue;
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
        isaac_native_set_pad(slot, 1, btns, lt, rt, lx, ly, rx, ry);
        ++slot;
    }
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
        if (g_docs_dir[0]) {
            chdir(g_docs_dir);
        }
        isaac_native_set_rumble_cb(ios_rumble_callback);

        set_stage("1/5 映射 512 MiB 内存与 isaac.segs.bin");
        int placed = isaac_place_image_file(g_segs_path);
        if (placed < 0) {
            char msg[256];
            snprintf(msg, sizeof(msg), "失败: isaac_place_image_file(%d)", placed);
            set_stage(msg);
            g_engine_running = false;
            return NULL;
        }

        set_stage("2/5 初始化内存保护页与磁盘 VFS");
        isaac_guard_arm();
        isaac_native_mount_dirs(g_bundle_dir, g_docs_dir);

        set_stage("3/5 运行 Win32 CRT / TLS / 静态构造 (v1.9.7.20)");
        int brc = isaac_run_boot(1);
        if (brc != 1) {
            char msg[256];
            snprintf(msg, sizeof(msg), "失败: isaac_run_boot 返回 %d", brc);
            set_stage(msg);
            g_engine_running = false;
            return NULL;
        }

        set_stage("4/5 进入 Repentance+ v1.9.7.20 主循环 (OpenGL ES 3.0)");
        int mrc = isaac_run_main();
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

    /* Redirect stderr to persistent ios_boot.log so all C/GL/Lua logs are readable on-device */
    freopen(g_boot_log_path, "w", stderr);
    setvbuf(stderr, NULL, _IOLBF, 0);
    fprintf(stderr, "=== Isaac-iOS Repentance+ v1.9.7.20.J514 Boot Log ===\n");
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

bool isaac_bridge_load_lifted_dylib(const char *dylib_path, char *err_buf, int err_cap) {
    if (g_lifted_handle) return true;
    set_stage("0/5 加载 ARM64 libisaac_lifted.dylib");

    /* Build candidate search order supporting Standard iOS, TrollStore, AND LiveContainer! */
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
        [cands addObject:@"@rpath/libisaac_lifted.dylib"];
    }

    const char *lastErr = "dlopen failed";
    for (NSString *cand in cands) {
        fprintf(stderr, "[IsaacBridge] dlopen trying: %s\n", cand.UTF8String);
        fflush(stderr);
        void *h = dlopen(cand.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            isaac_lifted_register_fn reg = (isaac_lifted_register_fn)dlsym(h, "isaac_lifted_module_register");
            if (reg) reg();
            g_lifted_handle = h;
            fprintf(stderr, "[IsaacBridge] dlopen OK: %s (reg=%p)\n", cand.UTF8String, (void *)reg);
            fflush(stderr);
            return true;
        }
        const char *e = dlerror();
        if (e) {
            lastErr = e;
            fprintf(stderr, "[IsaacBridge] dlopen failed for %s: %s\n", cand.UTF8String, e);
            fflush(stderr);
        }
    }
    if (err_buf && err_cap > 0) snprintf(err_buf, (size_t)err_cap, "%s", lastErr);
    return false;
}

void isaac_bridge_attach_gl_layer(void *caeagl_layer) { isaac_ios_attach_layer(caeagl_layer); }
void isaac_bridge_mark_surface_dirty(void)            { isaac_ios_mark_surface_dirty(); }
void isaac_bridge_set_target_fps(int fps)             { isaac_ios_set_target_fps(fps); }

bool isaac_bridge_start_engine(const char *segs_path,
                               const char *bundle_game_dir,
                               const char *docs_isaac_dir,
                               char *err_buf,
                               int err_cap) {
    if (g_engine_running) return true;
    if (docs_isaac_dir && docs_isaac_dir[0]) isaac_bridge_setup_logging(docs_isaac_dir);
    if (!g_lifted_handle) {
        if (!isaac_bridge_load_lifted_dylib(NULL, err_buf, err_cap)) return false;
    }
    snprintf(g_segs_path, sizeof(g_segs_path), "%s", segs_path ? segs_path : "");
    snprintf(g_bundle_dir, sizeof(g_bundle_dir), "%s", bundle_game_dir ? bundle_game_dir : "");
    snprintf(g_docs_dir, sizeof(g_docs_dir), "%s", docs_isaac_dir ? docs_isaac_dir : "");

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    /* Give lifted C execution a generous 8 MiB native stack (deep Lua/re-entry recursion) */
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

void isaac_bridge_request_stop(void)  { isaac_native_request_stop(); }
bool isaac_bridge_is_running(void)    { return g_engine_running; }
int  isaac_bridge_frame_count(void)   { return isaac_native_get_frame_count(); }
int  isaac_bridge_get_boot_stage(char *out_buf, int out_cap) {
    if (!out_buf || out_cap <= 1) return 0;
    return snprintf(out_buf, (size_t)out_cap, "%s", g_boot_stage);
}

void isaac_bridge_set_key(int vk, bool down) { isaac_native_set_key(vk, down ? 1 : 0); }

void isaac_bridge_tap_key(int vk, int hold_ms) {
    isaac_native_set_key(vk, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold_ms > 0 ? hold_ms : 60) * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        isaac_native_set_key(vk, 0);
    });
}

void isaac_bridge_set_touch_pad(uint16_t buttons, uint8_t lt, uint8_t rt,
                                int16_t lx, int16_t ly, int16_t rx, int16_t ry) {
    if ([GCController controllers].count > 0) {
        poll_physical_controllers();
        return;
    }
    isaac_native_set_pad(0, 1, buttons, lt, rt, lx, ly, rx, ry);
}

void isaac_bridge_start_controller_monitor(void) {
    if (g_controller_monitor_started) return;
    g_controller_monitor_started = true;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0) repeats:YES block:^(NSTimer * _Nonnull t) {
            (void)t;
            if ([GCController controllers].count > 0) poll_physical_controllers();
        }];
    });
}

bool isaac_bridge_has_physical_controller(void) {
    return [GCController controllers].count > 0;
}

void isaac_bridge_coop_configure(const char *nickname, const char *relay_host, uint16_t relay_port, const char *room_code) {
    isaac_coop_set_nickname(nickname);
    isaac_coop_set_relay(relay_host, relay_port, room_code);
}

int isaac_bridge_coop_status_json(char *out_buf, int out_cap) {
    return isaac_coop_get_status(out_buf, out_cap);
}

} /* extern "C" */
