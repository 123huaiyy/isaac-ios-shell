/* lifted_loader.c -- Dynamic bridge between open-source libisaac_host.dylib
 * and locally cross-compiled Frameworks/libisaac_lifted.dylib.
 *
 * On iOS (ISAAC_DUAL_DYLIB=1), libisaac_host.dylib owns ALL Win32/CRT/GL/AL/Lua/EOS
 * shims and defines strong forwarding wrappers for EVERY dispatch_tbl.c symbol.
 * When IsaacApp dlopen()s Frameworks/libisaac_lifted.dylib, its constructor calls
 * isaac_host_register_lifted_module(&tbl), wiring all dispatchers, longjmp replay,
 * import tables, and shared globals cleanly under strict Apple two-level namespace!
 */
#include "isaac_host.h"
#include <stdio.h>
#include <stdint.h>

#ifdef ISAAC_DUAL_DYLIB
#undef isaac_imports
#undef isaac_import_count
#undef g_dva
#undef g_ndispatch
#undef g_reentry_eip
#undef g_guest_call_esp
#endif

typedef void (*isaac_lifted_fn_t)(CpuState *restrict);

typedef struct isaac_lifted_module_api {
    uint32_t abi_version;
    int (*dispatch)(uint32_t va, CpuState *restrict cpu);
    int (*dispatch_cached)(uint32_t va, CpuState *restrict cpu);
    int (*dispatch_ic)(uint32_t va, CpuState *restrict cpu, uint32_t *ic_va, isaac_lifted_fn_t *ic_fn);
    int (*dispatch_return)(uint32_t va, CpuState *restrict cpu);
    isaac_lifted_fn_t (*lookup)(uint32_t va);
    void (*dispatch_report)(void);
    uint32_t (*dispatch_calls)(void);
    void (*guest_call)(uint32_t va, CpuState *restrict cpu);
    void (*guest_call_fn)(isaac_lifted_fn_t fn, CpuState *restrict cpu, const void *saved_jmp);
    void (*guest_longjmp)(CpuState *restrict cpu);
    void (*guest_jmp_save)(void *dst);
    void (*guest_jmp_restore)(const void *src);
    unsigned (*guest_jmp_size)(void);
    isaac_import *imports;
    unsigned import_count;
    const uint32_t *dva;
    uint32_t ndispatch;
    uint32_t *reentry_eip_ptr;
    uint32_t *guest_call_esp_ptr;
} isaac_lifted_module_api;

#ifdef ISAAC_DUAL_DYLIB

static isaac_lifted_module_api g_lifted = {0};

/* Safe fallback storage before dlopen() completes */
static isaac_import g_empty_imports[1] = {{0}};
static const uint32_t g_empty_dva[1] = {0};
static uint32_t g_fallback_reentry_eip = 0u;
static uint32_t g_fallback_guest_call_esp = 0xFFFFFFFFu;

isaac_import *isaac_imports_ptr = g_empty_imports;
unsigned isaac_import_count_val = 0u;
const uint32_t *g_dva_ptr = g_empty_dva;
uint32_t g_ndispatch_val = 0u;
uint32_t *g_reentry_eip_ptr = &g_fallback_reentry_eip;
uint32_t *g_guest_call_esp_ptr = &g_fallback_guest_call_esp;

void isaac_host_register_lifted_module(const isaac_lifted_module_api *api) {
    if (!api || api->abi_version != 2u) {
        fprintf(stderr, "[isaac][loader] invalid lifted module ABI version (%u)\n",
                api ? api->abi_version : 0u);
        return;
    }
    g_lifted = *api;
    if (api->imports && api->import_count > 0) {
        isaac_imports_ptr = api->imports;
        isaac_import_count_val = api->import_count;
    }
    if (api->dva && api->ndispatch > 0) {
        g_dva_ptr = api->dva;
        g_ndispatch_val = api->ndispatch;
    }
    if (api->reentry_eip_ptr)    g_reentry_eip_ptr = api->reentry_eip_ptr;
    if (api->guest_call_esp_ptr) g_guest_call_esp_ptr = api->guest_call_esp_ptr;
    fprintf(stderr, "[isaac][loader] registered libisaac_lifted.dylib (%u lifted fns, %u imports)\n",
            api->ndispatch, api->import_count);
}

int isaac_lifted_dispatch(uint32_t va, CpuState *restrict cpu) {
    return g_lifted.dispatch ? g_lifted.dispatch(va, cpu) : 0;
}

int isaac_lifted_dispatch_cached(uint32_t va, CpuState *restrict cpu) {
    return g_lifted.dispatch_cached ? g_lifted.dispatch_cached(va, cpu) : 0;
}

int isaac_lifted_dispatch_ic(uint32_t va, CpuState *restrict cpu,
                             uint32_t *ic_va, isaac_lifted_fn_t *ic_fn) {
    return g_lifted.dispatch_ic ? g_lifted.dispatch_ic(va, cpu, ic_va, ic_fn) : 0;
}

int isaac_dispatch_return(uint32_t va, CpuState *restrict cpu) {
    return g_lifted.dispatch_return ? g_lifted.dispatch_return(va, cpu) : 0;
}

isaac_lifted_fn_t isaac_lifted_lookup(uint32_t va) {
    return g_lifted.lookup ? g_lifted.lookup(va) : NULL;
}

void isaac_dispatch_report(void) {
    if (g_lifted.dispatch_report) g_lifted.dispatch_report();
}

uint32_t isaac_dispatch_calls(void) {
    return g_lifted.dispatch_calls ? g_lifted.dispatch_calls() : 0u;
}

void isaac_guest_call(uint32_t va, CpuState *restrict cpu) {
    if (g_lifted.guest_call) g_lifted.guest_call(va, cpu);
}

void isaac_guest_call_fn(isaac_lifted_fn_t fn, CpuState *restrict cpu, const void *saved_jmp) {
    if (g_lifted.guest_call_fn) g_lifted.guest_call_fn(fn, cpu, saved_jmp);
}

void isaac_guest_longjmp(CpuState *restrict cpu) {
    if (g_lifted.guest_longjmp) g_lifted.guest_longjmp(cpu);
}

void isaac_guest_jmp_save(void *dst) {
    if (g_lifted.guest_jmp_save) g_lifted.guest_jmp_save(dst);
}

void isaac_guest_jmp_restore(const void *src) {
    if (g_lifted.guest_jmp_restore) g_lifted.guest_jmp_restore(src);
}

unsigned isaac_guest_jmp_size(void) {
    return g_lifted.guest_jmp_size ? g_lifted.guest_jmp_size() : 192u;
}

#endif /* ISAAC_DUAL_DYLIB */
