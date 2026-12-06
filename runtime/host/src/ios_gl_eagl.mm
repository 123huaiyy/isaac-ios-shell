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
static int    g_target_fps = 60;
static dispatch_semaphore_t g_vsync_sem = nil;
static CADisplayLink *g_display_link = nil;
static volatile int g_surface_dirty = 0;
static volatile int g_has_drawable_backing = 0;

extern int  isaac_input_resize(int w, int h);
extern void isaac_gl_invalidate_viewport(void);

@interface IsaacVSyncProxy : NSObject
- (void)onTick:(CADisplayLink *)link;
@end

@implementation IsaacVSyncProxy
- (void)onTick:(CADisplayLink *)link {
    (void)link;
    if (g_vsync_sem) {
        dispatch_semaphore_signal(g_vsync_sem);
    }
}
@end

static IsaacVSyncProxy *g_vsync_proxy = nil;

GLuint isaac_ios_default_fbo(void) { return g_default_fbo; }
int    isaac_ios_backing_width(void) { return (int)g_backing_w; }
int    isaac_ios_backing_height(void) { return (int)g_backing_h; }
void   isaac_ios_get_drawable_size(int *w_out, int *h_out) {
    if (w_out) *w_out = (int)g_backing_w;
    if (h_out) *h_out = (int)g_backing_h;
}

static void ios_gl_rebuild_storage(void) {
    if (!g_eagl_ctx) return;
    [EAGLContext setCurrentContext:g_eagl_ctx];

    GLint prev_fbo = 0, prev_rb = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prev_fbo);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &prev_rb);

    if (!g_default_fbo) glGenFramebuffers(1, &g_default_fbo);
    if (!g_color_rb)    glGenRenderbuffers(1, &g_color_rb);
    if (!g_depth_rb)    glGenRenderbuffers(1, &g_depth_rb);

    glBindFramebuffer(GL_FRAMEBUFFER, g_default_fbo);
    glBindRenderbuffer(GL_RENDERBUFFER, g_color_rb);

    __block BOOL attached = NO;
    CAEAGLLayer *layer = g_eagl_layer;
    if (layer) {
        void (^attachBlock)(void) = ^{
            CGRect b = layer.bounds;
            if (b.size.width >= 1.0 && b.size.height >= 1.0) {
                [EAGLContext setCurrentContext:g_eagl_ctx];
                glBindRenderbuffer(GL_RENDERBUFFER, g_color_rb);
                attached = [g_eagl_ctx renderbufferStorage:GL_RENDERBUFFER fromDrawable:layer];
            }
        };
        if ([NSThread isMainThread]) {
            attachBlock();
        } else {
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

    if (prev_fbo != 0 && (GLuint)prev_fbo != g_default_fbo) {
        glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)prev_fbo);
    }
    if (prev_rb != 0) {
        glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prev_rb);
    }
    g_surface_dirty = g_has_drawable_backing ? 0 : 1;
}

void isaac_ios_attach_layer(void *caeagl_layer_ptr) {
    CAEAGLLayer *layer = (__bridge CAEAGLLayer *)caeagl_layer_ptr;
    g_eagl_layer = layer;
    g_eagl_layer.opaque = YES;
    g_eagl_layer.drawableProperties = @{
        kEAGLDrawablePropertyRetainedBacking: @NO,
        kEAGLDrawablePropertyColorFormat: kEAGLColorFormatRGBA8
    };
    g_surface_dirty = 1;

    if (!g_vsync_sem) {
        g_vsync_sem = dispatch_semaphore_create(0);
    }
    if (!g_display_link) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_display_link) return;
            g_vsync_proxy = [IsaacVSyncProxy new];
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
    g_surface_dirty = 1;
}

void isaac_ios_set_target_fps(int fps) {
    g_target_fps = (fps >= 120) ? 120 : 60;
    dispatch_async(dispatch_get_main_queue(), ^{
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
        if (!g_eagl_ctx) {
            g_eagl_ctx = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
        }
    }
    if (!g_eagl_ctx) {
        fprintf(stderr, "[isaac][gl] FATAL: failed to create EAGLContext\n");
        return 0;
    }
    [EAGLContext setCurrentContext:g_eagl_ctx];
    if (!g_default_fbo || g_surface_dirty) {
        ios_gl_rebuild_storage();
    }
    return 1;
}

int isaac_native_gl_make_current(int ctx) {
    (void)ctx;
    if (!g_eagl_ctx) return 0;
    BOOL ok = [EAGLContext setCurrentContext:g_eagl_ctx];
    if (ok && g_surface_dirty && g_eagl_layer) {
        ios_gl_rebuild_storage();
    }
    return ok ? 1 : 0;
}

int isaac_ios_gl_init(void) { return isaac_native_gl_create_context(); }

extern void isaac_native_note_frame(void);
extern void isaac_web_present(void);
void isaac_ios_present_frame(void) {
    isaac_native_note_frame();
    if (!g_eagl_ctx || !g_color_rb) return;
    [EAGLContext setCurrentContext:g_eagl_ctx];
    if (g_surface_dirty && g_eagl_layer) {
        ios_gl_rebuild_storage();
    } else if (g_has_drawable_backing && (g_backing_w != g_notified_w || g_backing_h != g_notified_h)) {
        if (isaac_input_resize((int)g_backing_w, (int)g_backing_h)) {
            g_notified_w = g_backing_w;
            g_notified_h = g_backing_h;
        }
    }
    isaac_web_present();
    if (g_has_drawable_backing) {
        GLint prev_rb = 0;
        glGetIntegerv(GL_RENDERBUFFER_BINDING, &prev_rb);
        glBindRenderbuffer(GL_RENDERBUFFER, g_color_rb);
        [g_eagl_ctx presentRenderbuffer:GL_RENDERBUFFER];
        if ((GLuint)prev_rb != g_color_rb) {
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)prev_rb);
        }
    }

    /* Wait for next VSync tick (bounded at 20 ms so engine never stalls in background) */
    if (g_vsync_sem) {
        dispatch_semaphore_wait(g_vsync_sem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC));
    }
}

void isaac_present_js(const uint8_t *px, int w, int h) {
    (void)px; (void)w; (void)h;
}

int isaac_wants_frame_js(unsigned n) { (void)n; return 0; }

} /* extern "C" */

#endif /* TARGET_OS_IPHONE */
#endif /* __APPLE__ */
