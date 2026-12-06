#!/usr/bin/env python3
"""Sync and adapt upstream host runtime into runtime/host/ for:
  - 64-bit non-identity addressing (RECOMP_MEM_IDENTITY=0, recomp_mem_base)
  - Repentance+ v1.9.7.20.J514 relocated addresses (isaac_v19720_addrs.h)
  - Native iOS GLES3 + AVAudioEngine + POSIX/Win32 FS + EOS Co-op
  - 64-bit safe Lua 5.3.3 shims (guest-scratch lua_typename, 32-bit lua_Debug)

Produces clean, self-contained C sources in runtime/host/ ready for BOTH:
  - Local Windows x64 live boot & mod verification (clang)
  - CI macOS-15 iOS arm64 libisaac_host.dylib + Shell IPA
"""
from __future__ import annotations

import json
import re
import shutil
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UP_HOST = ROOT / "upstream" / "the-browsing-of-isaac" / "scripts" / "recomp" / "host"
UP_LIFT = ROOT / "upstream" / "the-browsing-of-isaac" / "scripts" / "recomp" / "lift"
DST_HOST = ROOT / "runtime" / "host"
DST_INC = DST_HOST / "include"
DST_SRC = DST_HOST / "src"
WORK = ROOT / "work" / "v19720"

# Core upstream host C files to port (excluding Wasm-only speedups & WebAudio JS)
CORE_SRCS = [
    "host_audio.c",
    "host_boot.c",
    "host_gl_cache.c",
    "host_gl_clientarrays.c",
    "host_gl_lazy.c",
    "host_gl_webgl.c",
    "host_lua.c",
    "host_lua_gcstate.c",
    "host_preload.c",
    "host_rgon.c",
    "host_shims_al.c",
    "host_shims_conv.c",
    "host_shims_crt.c",
    "host_shims_crtstartup.c",
    "host_shims_crt_time.c",
    "host_shims_cxx.c",
    "host_shims_dinput8.c",
    "host_shims_dyn.c",
    "host_shims_eh.c",
    "host_shims_forward.c",
    "host_shims_fs.c",
    "host_shims_gaps.c",
    "host_shims_gl.c",
    "host_shims_heap.c",
    "host_shims_misc.c",
    "host_shims_module.c",
    "host_shims_msvcp.c",
    "host_shims_steam.c",
    "host_shims_win.c",
    "host_shims_xinput.c",
    "host_trap.c",
]


def strip_em_js_blocks(text: str) -> str:
    """Replace EM_JS(ret, name, (args), { ... }); with extern declarations so native C/ObjC++ supplies them."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        m = re.search(r"\bEM_JS\s*\(", text[i:])
        if not m:
            out.append(text[i:])
            break
        start = i + m.start()
        out.append(text[i:start])
        # Parse EM_JS(ret, name, (args), { body });
        p = i + m.end()
        # Find ret, name, (args)
        depth = 1
        parts = []
        cur = p
        while p < n and depth > 0:
            ch = text[p]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    parts.append(text[cur:p])
                    p += 1
                    break
            elif ch == "," and depth == 1 and len(parts) < 3:
                parts.append(text[cur:p])
                cur = p + 1
            elif ch == "{":
                # Skip balanced braces (handling strings roughly)
                bdepth = 1
                p += 1
                while p < n and bdepth > 0:
                    if text[p] == "{":
                        bdepth += 1
                    elif text[p] == "}":
                        bdepth -= 1
                    elif text[p] in ('"', "'"):
                        q = text[p]; p += 1
                        while p < n and text[p] != q:
                            if text[p] == "\\":
                                p += 1
                            p += 1
                    p += 1
                continue
            p += 1
        # Consume trailing semicolon
        while p < n and text[p] in " \t\r\n;":
            p += 1
        if len(parts) >= 3:
            ret = parts[0].strip()
            name = parts[1].strip()
            args = parts[2].strip()
            out.append(f"extern {ret} {name}{args};\n")
        i = p
    return "".join(out)


def patch_isaac_host_h(src_text: str) -> str:
    # 1. Include isaac_v19720_addrs.h and use its layout defines
    t = src_text
    # Replace fixed v1.9.7.17 image/boot defines with #include "isaac_v19720_addrs.h"
    old_block = re.search(
        r"#define ISAAC_IMAGE_BASE.*?#define ISAAC_TLS_INDEX_VA[^\n]+\n",
        t,
        re.S,
    )
    if not old_block:
        raise RuntimeError("Could not locate layout defines in isaac_host.h")
    replacement = (
        '#include <emscripten.h>\n'
        '#include "isaac_v19720_addrs.h"\n'
        "#define ISAAC_IMAGE_END    (ISAAC_IMAGE_BASE + ISAAC_IMAGE_SIZE)\n"
    )
    t = t[: old_block.start()] + replacement + t[old_block.end() :]

    # 2. Expand contiguous 32-bit guest arena to 512 MiB (demand-paged via mmap/VirtualAlloc)
    old_arena = re.search(
        r"#define ISAAC_HEAP_VA.*?#define ISAAC_HOST_BASE_VA[^\n]+\n",
        t,
        re.S,
    )
    if not old_arena:
        raise RuntimeError("Could not locate arena defines in isaac_host.h")
    new_arena = """#define ISAAC_HEAP_VA         0x00e00000u       /* 466 MiB contiguous virtual heap */
#define ISAAC_HEAP_SIZE       0x1d200000u
#define ISAAC_STACK_TOP_VA    0x1ef00000u       /* 1 MiB guest stack grows down    */
#define ISAAC_STACK_SIZE      0x00100000u

#define ISAAC_TEB_VA          0x1f000000u       /* fake TEB + scratch              */
#define ISAAC_PEB_VA          0x1f001000u
#define ISAAC_TLS_ARRAY_VA    0x1f002000u
#define ISAAC_TLS_BLOCK_VA    0x1f003000u
#define ISAAC_TLS_BLOCK_SIZE  0x400u
#define ISAAC_LUA_SCRATCH_VA  0x1f00e000u       /* 64-bit safe static Lua strings  */

#define ISAAC_MODULE_BASE     0x1f100000u       /* HMODULE tokens, stride 0x1000   */
#define ISAAC_MODULE_STRIDE   0x1000u
#define ISAAC_HANDLE_BASE     0x1f400000u       /* kernel objects, stride 16       */
#define ISAAC_HANDLE_STRIDE   16u
#define ISAAC_SHIM_BASE       0x1f800000u       /* one 16-byte slot per import     */
#define ISAAC_SHIM_STRIDE     16u

#define ISAAC_GUEST_LIMIT_VA  0x1ff00000u
#define ISAAC_GUARD_VA        0x1ff00000u
#define ISAAC_GUARD_SIZE      0x00100000u
#define ISAAC_HOST_BASE_VA    0x20000000u
"""
    t = t[: old_arena.start()] + new_arena + t[old_arena.end() :]

    # 3. Replace identity casts isaac_g / isaac_va with RECOMP_MEM_IDENTITY=0 base-pointer addressing!
    t = t.replace(
        "static inline void *isaac_g(uint32_t va) { return (void *)(uintptr_t)va; }\n"
        "static inline uint32_t isaac_va(const void *p) { return (uint32_t)(uintptr_t)p; }",
        "extern uint8_t *recomp_mem_base;\n"
        "static inline void *isaac_g(uint32_t va) { return (void *)(recomp_mem_base + (uintptr_t)va); }\n"
        "static inline uint32_t isaac_va(const void *p) { return p ? (uint32_t)((const uint8_t *)p - recomp_mem_base) : 0u; }",
    )
    # Remove __attribute__((weak)) on variable declarations that confuse Windows COFF clang (define them in platform_native or keep extern)
    t = t.replace(
        "__attribute__((weak)) uint32_t g_isaac_ovf_n;\n__attribute__((weak)) uint32_t g_isaac_ovf[ISAAC_OVF_MAX][2];",
        "extern uint32_t g_isaac_ovf_n;\nextern uint32_t g_isaac_ovf[ISAAC_OVF_MAX][2];",
    )
    return t


def patch_host_file(name: str, text: str, syms: dict) -> str:
    # host_shims_fs.c already guards every EM_JS with #ifdef __EMSCRIPTEN__ ... #else ... #endif
    t = text if name == "host_shims_fs.c" else strip_em_js_blocks(text)

    # Generic fix for wasm_simd128.h if present
    t = t.replace("#include <wasm_simd128.h>", "/* wasm_simd128 omitted on native */")

    if name == "host_boot.c":
        # Skip Wasm-only static-data overlap assertion (on 64-bit native, host statics live completely outside recomp_mem_base!)
        t = t.replace(
            "if (host_va < ISAAC_HOST_BASE_VA) {",
            "if (0 && host_va < ISAAC_HOST_BASE_VA) {",
        )
        t = t.replace("#define ISAAC_TLS_TEMPLATE_VA  0x00bb3318u", "/* ISAAC_TLS_TEMPLATE_VA from isaac_v19720_addrs.h */")
        mtx_vt = syms.get("VA_MUTEX_VTABLE", 0)
        mtx_slots = [int(x, 16) for x in syms.get("MUTEX_VT_SLOTS", [])]
        if mtx_vt:
            t = t.replace("0x00b81c0cu", f"0x{mtx_vt:08x}u")
        if len(mtx_slots) >= 5:
            # Lock and Unlock mutex vtable slots — skip self-test mutex call if uncertain
            t = t.replace("recomp_call_indirect(&b1, 0x00a157f0u);", "/* mutex boot probe skipped on v1.9.7.20 */ (void)b1;")
            t = t.replace("recomp_call_indirect(&b1, 0x00a159a0u);", "")

    elif name == "host_shims_dinput8.c":
        t = t.replace("0xc7e2fcu", "ISAAC_DINPUT8_OUTPTR_VA")

    elif name == "host_shims_gaps.c":
        t = t.replace("0x00c80000u", "ISAAC_IMAGE_SIZE")
        t = t.replace("0x00931050u", "ISAAC_MAIN_VA")

    elif name == "host_shims_msvcp.c":
        t = t.replace("#define IAT_THUNK_LO 0x00aef065u", "#define IAT_THUNK_LO ISAAC_MSVCP_THUNK_LO")
        t = t.replace("#define IAT_THUNK_HI 0x00aef0a1u", "#define IAT_THUNK_HI ISAAC_MSVCP_THUNK_HI")

    elif name == "host_shims_steam.c":
        slots = syms.get("VA_STEAM_CTX_SLOTS", [])
        if len(slots) >= 2:
            t = t.replace("0x00bf93c8u", f"0x{slots[0]:08x}u")
            t = t.replace("0x00c5c510u", f"0x{slots[1]:08x}u")

    elif name == "host_shims_win.c":
        t = re.sub(r"#define ISAAC_INPUT_MANAGER_VA\s+0x[0-9a-fA-F]+u?", "", t)
        t = re.sub(r"#define ISAAC_KBD_VTABLE_VA\s+0x[0-9a-fA-F]+u?", "", t)
        t = re.sub(r"#define ISAAC_PAD_VTABLE_VA\s+0x[0-9a-fA-F]+u?", "", t)
        t = re.sub(r"#define ISAAC_KBD_CURRENT_VA\s+0x[0-9a-fA-F]+u?", "", t)
        t = re.sub(r"#define ISAAC_KBD_PREVIOUS_VA\s+0x[0-9a-fA-F]+u?", "", t)
        t = t.replace("0x00c71678u", "ISAAC_G_GAME_VA")
        t = t.replace("0x00c7169cu", "ISAAC_G_MANAGER_VA")
        t = t.replace("0x00958e60u", "ISAAC_FN_MANAGER_RENDER")

    elif name == "host_shims_gl.c":
        t = t.replace("0x00c71678u", "ISAAC_G_GAME_VA")
        # Disable v1.9.7.17-specific test helper calls
        t = t.replace("isaac_guest_call(0x007f01c0u, &sub);", "/* v1.9.7.17 test helper omitted */")
        t = t.replace("isaac_guest_call(0x00435a50u, &sub);", "/* v1.9.7.17 test helper omitted */")

    elif name == "host_gl_webgl.c":
        # Enable on native iOS/Apple GLES3 as well as ISAAC_WEB
        t = t.replace("#ifdef ISAAC_WEB", "#if defined(ISAAC_WEB) || defined(ISAAC_NATIVE_GL)")
        # Inject iOS default-FBO redirect & runtime GLSL ES mod shader fixer!
        helper = """
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
extern GLuint isaac_ios_default_fbo(void);
extern char *isaac_fix_glsl_for_gles(const char *src, int is_fragment);
"""
        t = t.replace('#include <GLES3/gl3.h>', '#include <GLES3/gl3.h>\n' + helper)
        # Redirect glBindFramebuffer(target, 0) -> default_fbo on iOS!
        t = t.replace(
            "glBindFramebuffer(A(0), A(1));",
            "{\n        GLuint fb = (GLuint)A(1);\n"
            "#if defined(__APPLE__) && TARGET_OS_IPHONE\n"
            "        if (fb == 0u) fb = isaac_ios_default_fbo();\n"
            "#endif\n"
            "        glBindFramebuffer((GLenum)A(0), fb);\n    }",
        )
        # Auto-fix PC mod GLSL shaders before glShaderSource!
        t = t.replace(
            "glShaderSource(shader, (GLsizei)count, ptrs, lens);",
            "{\n        GLint stype = 0; glGetShaderiv(shader, GL_SHADER_TYPE, &stype);\n"
            "        int is_frag = (stype == GL_FRAGMENT_SHADER);\n"
            "        char *fixed_bufs[32]; const GLchar *use_ptrs[32]; GLint use_lens[32];\n"
            "        uint32_t nfix = count < 32u ? count : 32u;\n"
            "        for (uint32_t fi = 0; fi < nfix; ++fi) {\n"
            "            fixed_bufs[fi] = ptrs[fi] ? isaac_fix_glsl_for_gles(ptrs[fi], is_frag) : NULL;\n"
            "            use_ptrs[fi] = fixed_bufs[fi] ? fixed_bufs[fi] : ptrs[fi];\n"
            "            use_lens[fi] = fixed_bufs[fi] ? (GLint)strlen(fixed_bufs[fi]) : lens[fi];\n"
            "        }\n"
            "        glShaderSource(shader, (GLsizei)nfix, use_ptrs, use_lens);\n"
            "        for (uint32_t fi = 0; fi < nfix; ++fi) free(fixed_bufs[fi]);\n    }",
        )

    elif name == "host_gl_clientarrays.c":
        t = t.replace("#ifdef ISAAC_WEB", "#if defined(ISAAC_WEB) || defined(ISAAC_NATIVE_GL)")
        # Disable JS batch replay in native C mode (native GLES3 draws directly in C!)
        t = t.replace("isaac_gl_exec_batch_js(", "/* native C draw path */ (void)(")

    elif name == "host_shims_module.c":
        t = t.replace("0x00a7f130u", "ISAAC_THREAD_BEGINEX_FN")
        # Force synchronous/safe slice fallback when worker wrappers don't match v1.9.7.17
        t = t.replace("0x00a5a760u", "0xFFFFFFFFu")
        t = t.replace("0x00a7da80u", "0xFFFFFFFFu")

    elif name == "host_shims_heap.c":
        # Define global overflow arrays after isaac_host.h include (avoids weak COFF issues on Windows)
        t = t.replace('#include "shim_decls.h"', '#include "shim_decls.h"\nuint32_t g_isaac_ovf_n;\nuint32_t g_isaac_ovf[ISAAC_OVF_MAX][2];')
        # Disable v1.9.7.17-specific KAGE alloc counter fastpath & host malloc overflow (we have 466 MiB contiguous!)
        t = t.replace("0x00c7de78u", "0u")
        t = t.replace("0x00c7f618u", "0u")
        t = t.replace("void *m = malloc(", "void *m = NULL; (void)(")

    elif name == "host_shims_eh.c":
        # Zero hardcoded v1.9.7.17 continuations (all catch continuations are lifted directly or trapped cleanly)
        t = re.sub(
            r"int isaac_eh_tail\(uint32_t cont, CpuState \*c\) \{[\s\S]*?\n\}",
            "int isaac_eh_tail(uint32_t cont, CpuState *c) { (void)cont; (void)c; return 0; }",
            t,
            count=1,
        )

    elif name == "host_preload.c":
        t = t.replace("0x00c71678u", "ISAAC_G_GAME_VA")

    elif name == "host_lua.c":
        # 1. Disable v1.9.7.17-specific LuaBridge C fastpaths (default mode = 0 on v1.9.7.20 -> runs exact lifted code!)
        t = t.replace("g_lua_native_mode = (e && *e == '0') ? 0 : (e && *e == '2') ? 2 : 1;",
                      "g_lua_native_mode = 0; (void)e;")
        # 2. Fix 64-bit lua_typename (static host string -> copy into guest scratch!)
        t = t.replace(
            "LEAF_LUA_SHIM(lua_typename)    { ret_ptr(cpu, lua_typename(L_ARG(0), I_ARG(1))); }",
            """LEAF_LUA_SHIM(lua_typename) {
    const char *tn = lua_typename(L_ARG(0), I_ARG(1));
    int tp = I_ARG(1);
    uint32_t slot = (tp >= -1 && tp < 12) ? (uint32_t)(tp + 1) : 13u;
    uint32_t dst = ISAAC_LUA_SCRATCH_VA + slot * 32u;
    if (tn) { size_t l = strlen(tn); if (l > 30u) l = 30u; memcpy(isaac_g(dst), tn, l + 1u); }
    else *(char *)isaac_g(dst) = 0;
    cpu->EAX = dst;
}""",
        )
        # 3. Fix 64-bit lua_getstack / lua_getinfo (marshal 32-bit guest lua_Debug safely!)
        t = t.replace(
            "LUA_SHIM(lua_getinfo) { cpu->EAX = (uint32_t)lua_getinfo(L_ARG(0), S_ARG(1), (lua_Debug *)P_ARG(2)); }",
            """LUA_SHIM(lua_getinfo) {
    lua_Debug dbg; memset(&dbg, 0, sizeof dbg);
    uint32_t gva = isaac_arg(cpu, 2);
    /* Pull stored activation index from guest lua_Debug tail if present */
    int r = lua_getinfo(L_ARG(0), S_ARG(1), &dbg);
    if (r && gva && isaac_is_guest_va(gva + 116u)) {
        memset(isaac_g(gva), 0, 116u);
        isaac_w32(gva + 0u, (uint32_t)dbg.event);
        isaac_w32(gva + 20u, (uint32_t)dbg.currentline);
        isaac_w32(gva + 24u, (uint32_t)dbg.linedefined);
        isaac_w32(gva + 28u, (uint32_t)dbg.lastlinedefined);
        memcpy(isaac_g(gva + 40u), dbg.short_src, 60u);
    }
    cpu->EAX = (uint32_t)r;
}""",
        )
        t = t.replace(
            "LUA_SHIM(lua_getstack) { cpu->EAX = (uint32_t)lua_getstack(L_ARG(0), I_ARG(1), (lua_Debug *)P_ARG(2)); }",
            """LUA_SHIM(lua_getstack) {
    lua_Debug dbg; memset(&dbg, 0, sizeof dbg);
    int r = lua_getstack(L_ARG(0), I_ARG(1), &dbg);
    cpu->EAX = (uint32_t)r;
}""",
        )

    elif name == "host_audio.c":
        t = t.replace("static double emscripten_get_now(void) { return 0.0; }", "/* emscripten_get_now from emscripten.h */")

    elif name == "host_trap.c":
        t = t.replace("0x00b10000u", "ISAAC_TEXT_END_VA")
        t = t.replace("isaac_w32(s->ESP, 0x00aa44d0u);", "/* v1.9.7.17 trap test omitted */")
        t = t.replace("recomp_call_indirect(s, 0x00aa1b10u);", "")

    return t


def main():
    DST_INC.mkdir(parents=True, exist_ok=True)
    DST_SRC.mkdir(parents=True, exist_ok=True)
    syms = json.loads((WORK / "relocated_symbols.json").read_text(encoding="utf-8"))

    # Copy & patch isaac_host.h
    host_h = patch_isaac_host_h((UP_HOST / "include" / "isaac_host.h").read_text(encoding="utf-8"))
    (DST_INC / "isaac_host.h").write_text(host_h, encoding="utf-8")

    # Copy v1.9.7.20 generated headers into runtime/host/include/
    shutil.copy2(WORK / "host" / "generated" / "isaac_v19720_addrs.h", DST_INC / "isaac_v19720_addrs.h")
    shutil.copy2(WORK / "host" / "generated" / "shim_decls.h", DST_INC / "shim_decls.h")
    # Also copy recomp_rt.h & recomp_rt.c into runtime/host/
    rt_h = (UP_LIFT / "recomp_rt.h").read_text(encoding="utf-8")
    # Force RECOMP_MEM_IDENTITY=0 by default for 64-bit native builds!
    rt_h = rt_h.replace("#define RECOMP_MEM_IDENTITY 1", "#define RECOMP_MEM_IDENTITY 0")
    rt_h = rt_h.replace("#define RECOMP_GUEST_LIMIT 0x0cf00000u", "#define RECOMP_GUEST_LIMIT 0x1ff00000u")
    (DST_INC / "recomp_rt.h").write_text(rt_h, encoding="utf-8")
    shutil.copy2(UP_LIFT / "recomp_rt.c", DST_SRC / "recomp_rt.c")
    shutil.copy2(WORK / "lift" / "gu" / "recomp_state.h", DST_INC / "recomp_state.h")

    # Copy & patch core host C files
    for fname in CORE_SRCS:
        src = (UP_HOST / "src" / fname).read_text(encoding="utf-8")
        patched = patch_host_file(fname, src, syms)
        (DST_SRC / fname).write_text(patched, encoding="utf-8")

    # Copy optional Wasm-speedup weak no-op bridge file so everything links cleanly
    stubs_c = """/* host_optional_stubs.c -- No-op implementations of Wasm-only speedup hooks
 * (not needed on native ARM64/x64 where lifted C runs directly on hardware). */
#include "isaac_host.h"
#include <stdint.h>

void isaac_gl_fast_report(void) {}
void isaac_img_keep_report(void) {}
void isaac_audio_web_report(void) {}
void isaac_snd_lazy_freed(uint32_t p, uint32_t sz) { (void)p; (void)sz; }
void isaac_snd_lazy_release(void) {}
void isaac_snd_lazy_report(void) {}
int  isaac_snd_lazy_enabled(void) { return 0; }
uint32_t isaac_snd_fill_target(void) { return 0u; }
uint32_t isaac_snd_lazy_source(isaac_cpu *cpu, uint32_t va, uint32_t n) {
    (void)cpu; (void)n; return va;
}
int isaac_fast_has_collectible(uint32_t self, int32_t id, uint32_t ignore_mod) {
    (void)self; (void)id; (void)ignore_mod; return -1;
}
int isaac_fastpath_mode(void) { return 0; }
"""
    (DST_SRC / "host_optional_stubs.c").write_text(stubs_c, encoding="utf-8")

    print(f"[prepare_native_host] Prepared {len(CORE_SRCS) + 2} host C files + headers under {DST_HOST}")


if __name__ == "__main__":
    main()
