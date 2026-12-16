#ifndef ISAAC_NATIVE_BRIDGE_H
#define ISAAC_NATIVE_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Raw POSIX startup breadcrumb trace ($HOME/Documents/isaac_trace.log)
void isaac_trace_write(const char *tag);

// Logging & crash signal capture (call before launching engine)
void isaac_bridge_setup_logging(const char *docs_isaac_dir);
int  isaac_bridge_read_boot_log(char *out_buf, int out_cap);
int  isaac_bridge_read_last_crash(char *out_buf, int out_cap);
void isaac_bridge_clear_last_crash(void);

// Lifecycle & lazy dlopen loader for Frameworks/libisaac_host.dylib + libisaac_lifted.dylib
bool isaac_bridge_load_host_dylib(char *err_buf, int err_cap);
bool isaac_bridge_load_lifted_dylib(const char *dylib_path, char *err_buf, int err_cap);
void isaac_bridge_attach_gl_layer(void *caeagl_layer);
void isaac_bridge_mark_surface_dirty(void);
void isaac_bridge_set_target_fps(int fps);
void isaac_bridge_set_safe_insets(float left_ratio, float right_ratio, float top_ratio, float bottom_ratio);
void isaac_bridge_set_hud_pad(bool enabled, float extra_px);

// Starts the statically recompiled Repentance+ v1.9.7.20 engine on a dedicated background thread
bool isaac_bridge_start_engine(const char *segs_path,
                               const char *bundle_game_dir,
                               const char *docs_isaac_dir,
                               char *err_buf,
                               int err_cap);
void isaac_bridge_request_stop(void);
bool isaac_bridge_is_running(void);
int  isaac_bridge_frame_count(void);
uint64_t isaac_bridge_presented_frame_count(void);
int  isaac_bridge_get_boot_stage(char *out_buf, int out_cap);

// Input bridge (Virtual touch buttons/sticks + keyboard + mouse/screen-tap + GCController slots 0..3)
void isaac_bridge_set_key(int vk, bool down);
void isaac_bridge_tap_key(int vk, int hold_ms);
void isaac_bridge_pulse_key(int vk);
void isaac_bridge_mouse_move_norm(double nx, double ny);
void isaac_bridge_mouse_button(int button, bool down);
int  isaac_bridge_get_menu_state(void);
void isaac_bridge_screen_tap(double nx, double ny, int phase);
void isaac_bridge_set_touch_pad(uint16_t buttons, uint8_t lt, uint8_t rt,
                                int16_t lx, int16_t ly, int16_t rx, int16_t ry);
void isaac_bridge_start_controller_monitor(void);
bool isaac_bridge_has_physical_controller(void);

// EOS Co-op bridge (LAN Wi-Fi broadcast + optional Relay server room code)
void isaac_bridge_coop_configure(const char *nickname, const char *relay_host, uint16_t relay_port, const char *room_code);
int  isaac_bridge_coop_status_json(char *out_buf, int out_cap);

#ifdef __cplusplus
}
#endif

#ifdef __OBJC__
#import <UIKit/UIKit.h>
@interface IsaacGLHostView : UIView
@end
#endif

#endif /* ISAAC_NATIVE_BRIDGE_H */
