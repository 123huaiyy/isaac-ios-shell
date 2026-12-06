/* IsaacNativeBridge.mm -- Objective-C++ bridge connecting SwiftUI / UIKit / GCController /
 * CoreHaptics to libisaac_host.dylib and dynamically loaded Frameworks/libisaac_lifted.dylib.
 */
#import "IsaacNativeBridge.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <dlfcn.h>
#import <pthread.h>
#import <string.h>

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

/* Lifted module registration hook inside libisaac_host.dylib */
typedef void (*isaac_lifted_register_fn)(void);
}

static void *g_lifted_handle = NULL;
static volatile bool g_engine_running = false;
static pthread_t g_engine_thread;
static bool g_controller_monitor_started = false;

static char g_segs_path[1024];
static char g_bundle_dir[1024];
static char g_docs_dir[1024];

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
        if (gp.buttonMenu.pressed)          btns |= 0x0010; /* START */
        if (gp.buttonOptions && gp.buttonOptions.pressed) btns |= 0x0020; /* BACK */
        if (gp.leftThumbstickButton && gp.leftThumbstickButton.pressed)   btns |= 0x0040;
        if (gp.rightThumbstickButton && gp.rightThumbstickButton.pressed) btns |= 0x0080;
        if (gp.leftShoulder.pressed)        btns |= 0x0100; /* LB */
        if (gp.rightShoulder.pressed)       btns |= 0x0200; /* RB */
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
        isaac_native_set_rumble_cb(ios_rumble_callback);

        int placed = isaac_place_image_file(g_segs_path);
        if (placed < 0) {
            NSLog(@"[IsaacBridge] FATAL: isaac_place_image_file(%s) failed (%d)", g_segs_path, placed);
            g_engine_running = false;
            return NULL;
        }
        isaac_guard_arm();
        isaac_native_mount_dirs(g_bundle_dir, g_docs_dir);

        int brc = isaac_run_boot(1);
        if (brc != 1) {
            NSLog(@"[IsaacBridge] FATAL: isaac_run_boot failed (%d)", brc);
            g_engine_running = false;
            return NULL;
        }
        NSLog(@"[IsaacBridge] Boot OK! Entering Repentance+ v1.9.7.20 main()...");
        isaac_run_main();
        g_engine_running = false;
    }
    return NULL;
}

extern "C" {

bool isaac_bridge_load_lifted_dylib(const char *dylib_path, char *err_buf, int err_cap) {
    if (g_lifted_handle) return true;
    const char *path = (dylib_path && dylib_path[0]) ? dylib_path : "@rpath/libisaac_lifted.dylib";
    void *h = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        const char *e = dlerror();
        if (err_buf && err_cap > 0) snprintf(err_buf, (size_t)err_cap, "%s", e ? e : "dlopen failed");
        return false;
    }
    isaac_lifted_register_fn reg = (isaac_lifted_register_fn)dlsym(h, "isaac_lifted_module_register");
    if (reg) reg();
    g_lifted_handle = h;
    return true;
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
    if (nickname) isaac_coop_set_nickname(nickname);
    isaac_coop_set_relay(relay_host, relay_port, room_code);
}

int isaac_bridge_coop_status_json(char *out_buf, int out_cap) {
    return isaac_coop_get_status(out_buf, out_cap);
}

} /* extern "C" */
