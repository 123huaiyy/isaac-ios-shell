/* Native compatibility shim for <emscripten.h> on iOS arm64 and Windows x64. */
#ifndef ISAAC_COMPAT_EMSCRIPTEN_H
#define ISAAC_COMPAT_EMSCRIPTEN_H

#include <stdint.h>
#include <stdlib.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef EMSCRIPTEN_KEEPALIVE
#if defined(_WIN32)
#define EMSCRIPTEN_KEEPALIVE __declspec(dllexport)
#else
#define EMSCRIPTEN_KEEPALIVE __attribute__((visibility("default")))
#endif
#endif

double isaac_native_now_ms(void);
void   isaac_native_exit(int status);
void   isaac_native_sleep_ms(unsigned ms);

static inline double emscripten_get_now(void) { return isaac_native_now_ms(); }
static inline void emscripten_force_exit(int status) { isaac_native_exit(status); }
static inline void emscripten_sleep(unsigned ms) { isaac_native_sleep_ms(ms); }
static inline int emscripten_num_logical_cores(void) { return 4; }

#if defined(_WIN32)
#include <time.h>
static inline struct tm *gmtime_r(const time_t *t, struct tm *r) { return gmtime_s(r, t) == 0 ? r : NULL; }
static inline struct tm *localtime_r(const time_t *t, struct tm *r) { return localtime_s(r, t) == 0 ? r : NULL; }
static inline time_t timegm(struct tm *tm) { return _mkgmtime(tm); }
#endif

/* In native builds, any remaining EM_ASM(...) logging/hook block is a no-op;
 * real native platform callbacks are provided explicitly in platform_native.c,
 * ios_gl_eagl.mm, and ios_audio_engine.mm. */
#ifndef EM_ASM
#define EM_ASM(...) do { (void)0; } while (0)
#endif
#ifndef EM_ASM_INT
#define EM_ASM_INT(...) (0)
#endif
#ifndef EM_ASM_DOUBLE
#define EM_ASM_DOUBLE(...) (0.0)
#endif

#ifdef __cplusplus
}
#endif

#endif /* ISAAC_COMPAT_EMSCRIPTEN_H */
