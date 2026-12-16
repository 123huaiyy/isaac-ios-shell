/* ios_gl_eagl.mm -- Native iOS OpenGL ES 3.0 (EAGL) + CAEAGLLayer + CADisplayLink host.
 *
 * Critical iOS EAGL contracts:
 *   1. On iOS, OpenGL ES has no window-system FBO 0! The CAEAGLLayer color renderbuffer
 *      is attached to a real FBO (`g_default_fbo`). Every guest `glBindFramebuffer(target, 0)`
 *      is transparently redirected to `g_default_fbo` via `isaac_ios_default_fbo()`,
 *      and `glGetIntegerv(GL_FRAMEBUFFER_BINDING)` returns 0 whenever `g_default_fbo` is bound!
 *   2. `[EAGLContext renderbufferStorage:fromDrawable:g_eagl_layer]` MUST be invoked on
 *      the Main Thread (CoreAnimation requirement on iOS 16/17/18) with non-zero layer bounds.
 *      If the layer hasn't completed layout yet, a temporary 1280x720 RGBA8 backing keeps the
 *      FBO complete until layoutSubviews triggers a clean rebuild.
 */
#if defined(__APPLE__)
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE

#define GLES_SILENCE_DEPRECATION 1
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <dispatch/dispatch.h>
#include <atomic>
#include <pthread.h>
#include "isaac_frame_metrics.h"

extern "C" {

static EAGLContext *g_eagl_ctx = nil;
static CAEAGLLayer *g_eagl_layer = nil;
static GLuint g_default_fbo = 0;
static GLuint g_color_rb = 0;
static GLuint g_depth_rb = 0;
static GLint  g_backing_w = 1280;
static GLint  g_backing_h = 720;
static GLint  g_notified_w = 0;
static GLint  g_notified_h = 0;
static int    g_target_fps = 60; /* Main thread. */
static std::atomic<int> g_target_fps_atomic{60};
static CADisplayLink *g_display_link = nil;
static std::atomic<bool> g_surface_dirty{false};
static std::atomic<bool> g_layer_attached{false};
static bool g_has_drawable_backing = false; /* Engine thread. */
static pthread_mutex_t g_vsync_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_vsync_changed = PTHREAD_COND_INITIALIZER;
static uint64_t g_vsync_tick;
static uint64_t g_present_tick; /* Last display tick consumed by the engine. */
static bool g_is_foreground = true;
static IsaacFrameWindow g_frame_window;
static std::atomic<uint64_t> g_presented_frames{0};

extern int  isaac_input_resize(int w, int h);
extern void isaac_gl_invalidate_viewport(void);

@interface IsaacVSyncProxy : NSObject
- (void)onTick:(CADisplayLink *)link;
- (void)onForegroundChanged:(NSNotification *)notification;
@end

@implementation IsaacVSyncProxy
- (void)onTick:(CADisplayLink *)link {
    (void)link;
    pthread_mutex_lock(&g_vsync_lock);
    ++g_vsync_tick;
    pthread_cond_signal(&g_vsync_changed);
    pthread_mutex_unlock(&g_vsync_lock);
}
- (void)onForegroundChanged:(NSNotification *)notification {
    pthread_mutex_lock(&g_vsync_lock);
    g_is_foreground = [notification.name isEqualToString:UIApplicationWillEnterForegroundNotification];
    if (g_is_foreground) g_surface_dirty.store(true);
    pthread_cond_signal(&g_vsync_changed);
    pthread_mutex_unlock(&g_vsync_lock);
}
@end

static IsaacVSyncProxy *g_vsync_proxy = nil;

static int ios_wait_for_display(void) {
    pthread_mutex_lock(&g_vsync_lock);
    int resumed = 0;
    while (!g_is_foreground) {
        resumed = 1;
        pthread_cond_wait(&g_vsync_changed, &g_vsync_lock);
    }
    const uint64_t tick = g_present_tick;
    const double win = (g_target_fps_atomic.load(std::memory_order_relaxed) >= 120) ? 0.011 : 0.020;
    const double deadline = CACurrentMediaTime() + win;
    while (g_vsync_tick == tick && g_is_foreground) {
        const double left = deadline - CACurrentMediaTime();
        if (left <= 0.0) break;
        const struct timespec timeout = {0, (long)(left * NSEC_PER_SEC)};
        if (pthread_cond_timedwait_relative_np(&g_vsync_changed, &g_vsync_lock, &timeout) != 0) break;
    }
    while (!g_is_foreground) {
        resumed = 1;
        pthread_cond_wait(&g_vsync_changed, &g_vsync_lock);
    }
    const int missed_tick = (g_vsync_tick == tick);
    g_present_tick = g_vsync_tick;
    pthread_mutex_unlock(&g_vsync_lock);
    if (resumed) {
        g_frame_window = {};
        return -1;
    }
    return missed_tick;
}

GLuint isaac_ios_default_fbo(void) { return g_default_fbo; }
uint64_t isaac_ios_presented_frame_count(void) { return g_presented_frames.load(std::memory_order_relaxed); }
int    isaac_ios_backing_width(void) { return (int)g_backing_w; }
int    isaac_ios_backing_height(void) { return (int)g_backing_h; }
void   isaac_ios_get_drawable_size(int *w_out, int *h_out) {
    if (w_out) *w_out = (int)g_backing_w;
    if (h_out) *h_out = (int)g_backing_h;
}

static void ios_gl_rebuild_storage(void) {
    if (!g_eagl_ctx) return;
    [EAGLContext setCurrentContext:g_eagl_ctx];

    GLint prev_draw_fbo = 0, prev_read_fbo = 0, prev_rb = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &prev_draw_fbo);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &prev_read_fbo);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &prev_rb);

    if (!g_default_fbo) glGenFramebuffers(1, &g_default_fbo);
    if (!g_color_rb)    glGenRenderbuffers(1, &g_color_rb);
    if (!g_depth_rb)    glGenRenderbuffers(1, &g_depth_rb);

    glBindFramebuffer(GL_FRAMEBUFFER, g_default_fbo);
    glBindRenderbuffer(GL_RENDERBUFFER, g_color_rb);

    __block BOOL attached = NO;
    if (g_layer_attached.load()) {
        void (^attachBlock)(void) = ^{
            CAEAGLLayer *layer = g_eagl_layer;
            CGRect b = layer.bounds;
            if (b.size.width >= 1.0 && b.size.height >= 1.0) {
                EAGLContext *previous = [EAGLContext currentContext];
                [EAGLContext setCurrentContext:g_eagl_ctx];
                glBindRenderbuffer(GL_RENDERBUFFER, g_color_rb);
                attached = [g_eagl_ctx renderbufferStorage:GL_RENDERBUFFER fromDrawable:layer];
                [EAGLContext setCurrentContext:previous];
            }
        };
        if ([NSThread isMainThread]) {
            attachBlock();
        } else {
            [EAGLContext setCurrentContext:nil];
            dispatch_sync(dispatch_get_main_queue(), attachBlock);
            [EAGLContext setCurrentContext:g_eagl_ctx];
            glBindFramebuffer(GL_FRAMEBUFFER, g_default_fbo);
            glBindRenderbuffer(GL_RENDERBUFFER, g_color_rb);
        }
    }

    if (attached) {
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &g_backing_w);
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &g_backing_h);
        g_has_drawable_backing = (g_backing_w > 0 && g_backing_h > 0) ? 1 : 0;
    } else {
        g_has_drawable_backing = 0;
    }

    if (!g_has_drawable_backing) {
        /* Fallback offscreen backing until CAEAGLLayer finishes UIKit layout */
        g_backing_w = 1280;
        g_backing_h = 720;
        glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, g_backing_w, g_backing_h);
    }
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, g_color_rb);

    glBindRenderbuffer(GL_RENDERBUFFER, g_depth_rb);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8, g_backing_w, g_backing_h);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT, GL_RENDERBUFFER, g_depth_rb);

    GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (status != GL_FRAMEBUFFER_COMPLETE) {
        fprintf(stderr, "[isaac][gl] WARNING: default FBO incomplete (0x%x) %dx%d attached=%d\n",
                status, (int)g_backing_w, (int)g_backing_h, (int)attached);
    } else {
        fprintf(stderr, "[isaac][gl] default FBO %u ready (%dx%d, drawable=%d)\n",
                g_default_fbo, (int)g_backing_w, (int)g_backing_h, g_has_drawable_backing);
    }
    glViewport(0, 0, g_backing_w, g_backing_h);
    isaac_gl_invalidate_viewport();
    if (g_backing_w != g_notified_w || g_backing_h != g_notified_h) {
        if (isaac_input_resize((int)g_backing_w, (int)g_backing_h)) {
            g_notified_w = g_backing_w;
            g_notified_h = g_backing_h;
        }
    }

    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, prev_draw_fbo ? (GLuint)prev_draw_fbo : g_default_fbo);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, prev_read_fbo ? (GLuint)prev_read_fbo : g_default_fbo);
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prev_rb);
}

void isaac_ios_attach_layer(void *caeagl_layer_ptr) {
    CAEAGLLayer *layer = (__bridge CAEAGLLayer *)caeagl_layer_ptr;
    g_eagl_layer = layer;
    g_eagl_layer.opaque = YES;
    g_eagl_layer.drawableProperties = @{
        kEAGLDrawablePropertyRetainedBacking: @NO,
        kEAGLDrawablePropertyColorFormat: kEAGLColorFormatRGBA8
    };
    g_layer_attached.store(layer != nil);
    g_surface_dirty.store(true);
    if (!g_display_link) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_display_link) return;
            g_vsync_proxy = [IsaacVSyncProxy new];
            NSNotificationCenter *notifications = [NSNotificationCenter defaultCenter];
            [notifications addObserver:g_vsync_proxy selector:@selector(onForegroundChanged:)
                                  name:UIApplicationDidEnterBackgroundNotification object:nil];
            [notifications addObserver:g_vsync_proxy selector:@selector(onForegroundChanged:)
                                  name:UIApplicationWillEnterForegroundNotification object:nil];
            g_display_link = [CADisplayLink displayLinkWithTarget:g_vsync_proxy selector:@selector(onTick:)];
            if (@available(iOS 15.0, *)) {
                float fps = (float)g_target_fps;
                g_display_link.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, fps, fps);
            } else {
                g_display_link.preferredFramesPerSecond = g_target_fps;
            }
            [g_display_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        });
    }
}

void isaac_ios_mark_surface_dirty(void) {
    g_surface_dirty.store(true);
}

void isaac_ios_set_target_fps(int fps) {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_target_fps = (fps >= 120 && UIScreen.mainScreen.maximumFramesPerSecond >= 120) ? 120 : 60;
        g_target_fps_atomic.store(g_target_fps, std::memory_order_relaxed);
        if (!g_display_link) return;
        if (@available(iOS 15.0, *)) {
            float f = (float)g_target_fps;
            g_display_link.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, f, f);
        } else {
            g_display_link.preferredFramesPerSecond = g_target_fps;
        }
    });
}

int isaac_native_gl_create_context(void) {
    if (!g_eagl_ctx) {
        g_eagl_ctx = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3];
    }
    if (!g_eagl_ctx) {
        fprintf(stderr, "[isaac][gl] FATAL: failed to create EAGLContext\n");
        return 0;
    }
    [EAGLContext setCurrentContext:g_eagl_ctx];
    const bool dirty = g_surface_dirty.exchange(false);
    if (!g_default_fbo || dirty) {
        ios_gl_rebuild_storage();
    }
    return 1;
}

int isaac_native_gl_make_current(int ctx) {
    (void)ctx;
    if (!g_eagl_ctx) return 0;
    BOOL ok = [EAGLContext setCurrentContext:g_eagl_ctx];
    if (ok && g_layer_attached.load() && g_surface_dirty.exchange(false)) {
        ios_gl_rebuild_storage();
    }
    return ok ? 1 : 0;
}

int isaac_ios_gl_init(void) { return isaac_native_gl_create_context(); }

extern void isaac_native_note_frame(void);
extern void isaac_web_present(void);
extern uint32_t isaac_glw_shadow_rb(int *ok_out);
extern void isaac_glw_note_rb(uint32_t rb);
extern uint32_t isaac_glw_shadow_fbo(int *ok_out);
extern void isaac_glw_note_draw_fbo(uint32_t fbo);
void isaac_ios_present_frame(void) {
    isaac_native_note_frame();
    const int missed_tick = ios_wait_for_display();
    if (!g_eagl_ctx || !g_color_rb) return;
    [EAGLContext setCurrentContext:g_eagl_ctx];
    if (g_layer_attached.load() && g_surface_dirty.exchange(false)) {
        ios_gl_rebuild_storage();
    } else if (g_has_drawable_backing && (g_backing_w != g_notified_w || g_backing_h != g_notified_h)) {
        if (isaac_input_resize((int)g_backing_w, (int)g_backing_h)) {
            g_notified_w = g_backing_w;
            g_notified_h = g_backing_h;
        }
    }
    isaac_web_present();
    BOOL presented = NO;
    if (g_has_drawable_backing) {
        int rb_ok = 0;
        uint32_t prev_rb = isaac_glw_shadow_rb(&rb_ok);
        if (!rb_ok) {
            GLint tmp = 0;
            glGetIntegerv(GL_RENDERBUFFER_BINDING, &tmp);
            prev_rb = (uint32_t)tmp;
            isaac_glw_note_rb(prev_rb);
        }
        int fbo_ok = 0;
        uint32_t prev_fbo = isaac_glw_shadow_fbo(&fbo_ok);
        if (!fbo_ok) {
            GLint tmp = 0;
            glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &tmp);
            prev_fbo = ((GLuint)tmp == g_default_fbo) ? 0u : (uint32_t)tmp;
            isaac_glw_note_draw_fbo(prev_fbo);
        }
        if (prev_fbo != 0u) glBindFramebuffer(GL_DRAW_FRAMEBUFFER, g_default_fbo);
        static const GLenum kDiscardAtts[2] = { GL_DEPTH_ATTACHMENT, GL_STENCIL_ATTACHMENT };
        glInvalidateFramebuffer(GL_DRAW_FRAMEBUFFER, 2, kDiscardAtts);
        if (prev_fbo != 0u) glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prev_fbo);
        if ((GLuint)prev_rb != g_color_rb) glBindRenderbuffer(GL_RENDERBUFFER, g_color_rb);
        presented = [g_eagl_ctx presentRenderbuffer:GL_RENDERBUFFER];
        if (presented) g_presented_frames.fetch_add(1, std::memory_order_relaxed);
        if ((GLuint)prev_rb != g_color_rb) glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prev_rb);
    }

    const double present_ms = CACurrentMediaTime() * 1000.0;
    IsaacFrameReport report;
    if (missed_tick >= 0 && isaac_frame_sample(&g_frame_window, present_ms, presented, missed_tick, &report)) {
        fprintf(stderr, "[isaac][fps] %.1f fps p95=%.2f ms p99=%.2f ms max=%.2f ms failed=%u tick_timeouts=%u\n",
                report.fps, report.p95_ms, report.p99_ms, report.max_ms,
                report.failed_presents, report.missed_ticks);
    }
}

void isaac_present_js(const uint8_t *px, int w, int h) {
    (void)px; (void)w; (void)h;
}

int isaac_wants_frame_js(unsigned n) { (void)n; return 0; }

} /* extern "C" */

#endif /* TARGET_OS_IPHONE */
#endif /* __APPLE__ */
