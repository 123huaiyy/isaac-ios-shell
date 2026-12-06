/* Native compatibility shim for <emscripten/html5.h>. */
#ifndef ISAAC_COMPAT_EMSCRIPTEN_HTML5_H
#define ISAAC_COMPAT_EMSCRIPTEN_HTML5_H

#include "emscripten.h"

typedef int EMSCRIPTEN_WEBGL_CONTEXT_HANDLE;
typedef struct EmscriptenWebGLContextAttributes {
    int alpha;
    int depth;
    int stencil;
    int antialias;
    int premultipliedAlpha;
    int preserveDrawingBuffer;
    int powerPreference;
    int failIfMajorPerformanceCaveat;
    int majorVersion;
    int minorVersion;
    int enableExtensionsByDefault;
    int explicitSwapControl;
    int proxyContextToMainThread;
    int renderViaOffscreenBackBuffer;
} EmscriptenWebGLContextAttributes;

#define EM_FALSE 0
#define EM_TRUE  1
#define EMSCRIPTEN_WEBGL_POWER_PREFERENCE_DEFAULT 0
#define EMSCRIPTEN_WEBGL_POWER_PREFERENCE_LOW_POWER 1
#define EMSCRIPTEN_WEBGL_POWER_PREFERENCE_HIGH_PERFORMANCE 2

static inline void emscripten_webgl_init_context_attributes(EmscriptenWebGLContextAttributes *a) {
    if (!a) return;
    a->alpha = 1; a->depth = 1; a->stencil = 0; a->antialias = 0;
    a->premultipliedAlpha = 1; a->preserveDrawingBuffer = 0;
    a->powerPreference = 2; a->failIfMajorPerformanceCaveat = 0;
    a->majorVersion = 2; a->minorVersion = 0; a->enableExtensionsByDefault = 1;
    a->explicitSwapControl = 0; a->proxyContextToMainThread = 0;
    a->renderViaOffscreenBackBuffer = 0;
}

EMSCRIPTEN_WEBGL_CONTEXT_HANDLE isaac_native_gl_create_context(void);
int isaac_native_gl_make_current(EMSCRIPTEN_WEBGL_CONTEXT_HANDLE ctx);

static inline EMSCRIPTEN_WEBGL_CONTEXT_HANDLE
emscripten_webgl_create_context(const char *target, const EmscriptenWebGLContextAttributes *a) {
    (void)target; (void)a;
    return isaac_native_gl_create_context();
}
static inline int emscripten_webgl_make_context_current(EMSCRIPTEN_WEBGL_CONTEXT_HANDLE ctx) {
    return isaac_native_gl_make_current(ctx);
}

#endif
