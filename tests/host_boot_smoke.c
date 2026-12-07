/* host_boot_smoke.c -- Local native x64 live boot, mod loading & EOS Co-op verifier
 * for statically recompiled The Binding of Isaac: Repentance+ v1.9.7.20.J514.
 */
#include "isaac_host.h"
#include <GLES3/gl3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
extern struct CpuState *recomp_last_cpu;
extern void isaac_dump_regs(const struct CpuState *s, const char *tag);
extern uint32_t recomp_cur_va;
static LONG WINAPI smoke_veh(EXCEPTION_POINTERS *ep) {
    if (ep->ExceptionRecord->ExceptionCode == EXCEPTION_ACCESS_VIOLATION) {
        uintptr_t fault = (uintptr_t)ep->ExceptionRecord->ExceptionInformation[1];
        uintptr_t base = (uintptr_t)recomp_mem_base;
        uintptr_t mod = (uintptr_t)GetModuleHandleA(NULL);
        uintptr_t rip = (uintptr_t)ep->ExceptionRecord->ExceptionAddress;
        fprintf(stderr, "\n[VEH] ACCESS_VIOLATION at RIP=%p (RVA=0x%llx) fault=%p (base=%p delta=0x%llx) cur_va=0x%08x\n",
                (void*)rip, (unsigned long long)(rip - mod), (void*)fault, (void*)base,
                (unsigned long long)(fault - base), recomp_cur_va);
        if (recomp_last_cpu) {
            isaac_dump_regs(recomp_last_cpu, "last_cpu");
        }
        fflush(stderr);
        ExitProcess(99);
    }
    return EXCEPTION_CONTINUE_SEARCH;
}
#endif

/* Headless OpenGL ES 3.0 stub implementations for Windows CLI boot verification
 * (on iOS, real OpenGLES.framework + EAGLContext provides all gl* symbols). */
static GLuint s_headless_gl_id = 100;
void glGenBuffers(GLsizei n, GLuint *b) { for (GLsizei i = 0; i < n; ++i) b[i] = ++s_headless_gl_id; }
void glBindBuffer(GLenum t, GLuint b) { (void)t; (void)b; }
void glBufferData(GLenum t, GLsizeiptr s, const void *d, GLenum u) { (void)t; (void)s; (void)d; (void)u; }
void glEnableVertexAttribArray(GLuint i) { (void)i; }
void glDisableVertexAttribArray(GLuint i) { (void)i; }
void glVertexAttribPointer(GLuint i, GLint s, GLenum t, GLboolean n, GLsizei st, const void *p) { (void)i;(void)s;(void)t;(void)n;(void)st;(void)p; }
void glDrawArrays(GLenum m, GLint f, GLsizei c) { (void)m; (void)f; (void)c; }
void glDrawElements(GLenum m, GLsizei c, GLenum t, const void *i) { (void)m; (void)c; (void)t; (void)i; }

extern int  isaac_place_image_file(const char *path);
extern void isaac_guard_arm(void);
extern uint32_t isaac_guard_check(void);
extern void isaac_native_mount_dirs(const char *bundle_game_dir, const char *docs_dir);
extern void isaac_native_set_max_frames(int n);
extern int  isaac_native_get_frame_count(void);
extern void isaac_native_note_frame(void);
extern void isaac_native_set_key(int vk, int down);
extern void isaac_native_exit(int status);
extern int  isaac_run_boot(int verbose);
extern int  isaac_run_main(void);
extern void isaac_coop_set_nickname(const char *name);
extern int  isaac_coop_get_status(char *buf, int cap);

static int smoke_frame_limit;
static int smoke_enter_menus;

void isaac_present_js(const uint8_t *pixels, int width, int height) {
    (void)pixels; (void)width; (void)height;
    isaac_native_note_frame();
    const int frame = isaac_native_get_frame_count();
    if (smoke_frame_limit > 0 && frame >= smoke_frame_limit) {
        fprintf(stderr, "[smoke] reached %d frames\n", frame);
        isaac_native_exit(0);
    }
    if (smoke_enter_menus) {
        if (frame % 75 == 1) isaac_native_set_key(0x0d, 1);
        else if (frame % 75 == 12) isaac_native_set_key(0x0d, 0);
#ifdef _WIN32
        Sleep(16);
#endif
    }
}

int main(int argc, char **argv) {
#ifdef _WIN32
    AddVectoredExceptionHandler(1, smoke_veh);
#endif
    const char *segs = argc > 1 ? argv[1] : "E:\\IsaacIOS\\work\\v19720\\host\\isaac.segs.bin";
    const char *game_dir = argc > 2 ? argv[2] : "E:\\移植3\\The Binding of Isaac Rebirth\\The-Binding-Of-Isaac-Rebirth\\The Binding of Isaac Rebirth";
    const char *docs_dir = argc > 3 ? argv[3] : "E:\\IsaacIOS\\work\\v19720\\test_docs";
    int max_frames = argc > 4 ? atoi(argv[4]) : 5;
    smoke_frame_limit = max_frames;
    smoke_enter_menus = getenv("ISAAC_SMOKE_ENTER_MENUS") != NULL;

    fprintf(stderr, "=== Isaac-iOS Native 64-bit Live Boot Verifier (v1.9.7.20.J514) ===\n");
    fprintf(stderr, "segs     : %s\n", segs);
    fprintf(stderr, "game_dir : %s\n", game_dir);
    fprintf(stderr, "docs_dir : %s\n", docs_dir);
    fprintf(stderr, "frames   : %d\n", max_frames);

    isaac_coop_set_nickname("IsaacTester");
    isaac_native_set_max_frames(max_frames);

    int rc = isaac_place_image_file(segs);
    if (rc < 0) {
        fprintf(stderr, "[FAIL] isaac_place_image_file returned %d\n", rc);
        return 1;
    }
    fprintf(stderr, "[OK] Placed PE image (%d segments)\n", rc);

    isaac_guard_arm();
    isaac_native_mount_dirs(game_dir, docs_dir);

    fprintf(stderr, "[STEP] Running CRT/TLS/initterm boot...\n");
    int brc = isaac_run_boot(1);
    fprintf(stderr, "[BOOT] isaac_run_boot returned %d (guard corrupt=%u)\n", brc, isaac_guard_check());
    if (brc != 1) {
        fprintf(stderr, "[FAIL] Boot failed with %d\n", brc);
        return 2;
    }

    fprintf(stderr, "[STEP] Entering Repentance+ main() @ 0x%08x...\n", ISAAC_MAIN_VA);
    int mrc = isaac_run_main();
    char coop_buf[512];
    isaac_coop_get_status(coop_buf, sizeof(coop_buf));
    fprintf(stderr, "[DONE] main() returned %d, frames=%d, guard=%u, coop=%s\n",
            mrc, isaac_native_get_frame_count(), isaac_guard_check(), coop_buf);
    return 0;
}
