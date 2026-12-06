/* host_optional_stubs.c -- No-op implementations of Wasm-only speedup hooks
 * and unreachable AVX2 SLEIGH intrinsics (CPUID reports AVX=0 so SSE2 paths run). */
#include "isaac_host.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

void isaac_gl_fast_report(void) {}
void isaac_img_keep_report(void) {}
void isaac_audio_web_report(void) {}
void isaac_snd_lazy_freed(uint32_t p, uint32_t sz) { (void)p; (void)sz; }
void isaac_snd_lazy_release(void) {}
void isaac_snd_lazy_report(void) {}
void isaac_snd_verify_arm(void) {}
uint32_t g_isaac_snd_scan_all = 0;
int  isaac_snd_lazy_enabled(void) { return 0; }
uint32_t isaac_snd_fill_target(void) { return 0u; }
uint32_t isaac_snd_lazy_source(isaac_cpu *cpu, uint32_t va, uint32_t n) {
    (void)cpu; (void)n; return va;
}
int isaac_fast_has_collectible(uint32_t self, int32_t id, uint32_t ignore_mod) {
    (void)self; (void)id; (void)ignore_mod; return -1;
}
int  isaac_fastpath_mode(void) { return 0; }
void isaac_fastpath_report(void) {}

#define DEF_AVX2_UNREACHABLE(name) \
void recomp_otherw_##name(CpuState *restrict s, uint8_t *out, unsigned outsz, \
                          const uint8_t *a0, unsigned a0sz, \
                          const uint8_t *a1, unsigned a1sz) { \
    (void)s; (void)out; (void)outsz; (void)a0; (void)a0sz; (void)a1; (void)a1sz; \
    fprintf(stderr, "[recomp] unexpected AVX2 intrinsic %s reached\n", #name); \
    abort(); \
}

DEF_AVX2_UNREACHABLE(vpackuswb_avx2)
DEF_AVX2_UNREACHABLE(vpaddsw_avx2)
DEF_AVX2_UNREACHABLE(vpcmpeqb_avx2)
DEF_AVX2_UNREACHABLE(vpermq_avx2)
DEF_AVX2_UNREACHABLE(vpmaddubsw_avx2)
DEF_AVX2_UNREACHABLE(vpmulhuw_avx2)
DEF_AVX2_UNREACHABLE(vpsraw_avx2)
DEF_AVX2_UNREACHABLE(vpsubw_avx2)
DEF_AVX2_UNREACHABLE(vpunpckhwd_avx2)
DEF_AVX2_UNREACHABLE(vpunpcklbw_avx2)
DEF_AVX2_UNREACHABLE(vpunpcklwd_avx2)
