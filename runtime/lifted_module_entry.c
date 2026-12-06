/* lifted_module_entry.c -- Compiled ONLY into local ARM64 Frameworks/libisaac_lifted.dylib!
 * Registers the lifted dispatch table, guest_call/longjmp runtime, & v1.9.7.20 import table
 * into open-source libisaac_host.dylib cleanly under Apple two-level namespace.
 */
#define ISAAC_LIFTED_MODULE 1
#include "isaac_host.h"
#include <stdint.h>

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

extern void isaac_host_register_lifted_module(const isaac_lifted_module_api *api);

/* Symbols defined inside libisaac_lifted.dylib (dispatch_tbl.c & shim_table.c) */
extern int  isaac_lifted_dispatch(uint32_t va, CpuState *restrict cpu);
extern int  isaac_lifted_dispatch_cached(uint32_t va, CpuState *restrict cpu);
extern int  isaac_lifted_dispatch_ic(uint32_t va, CpuState *restrict cpu,
                                     uint32_t *ic_va, isaac_lifted_fn_t *ic_fn);
extern int  isaac_dispatch_return(uint32_t va, CpuState *restrict cpu);
extern isaac_lifted_fn_t isaac_lifted_lookup(uint32_t va);
extern void isaac_dispatch_report(void);
extern uint32_t isaac_dispatch_calls(void);
extern void isaac_guest_call(uint32_t va, CpuState *restrict cpu);
extern void isaac_guest_call_fn(isaac_lifted_fn_t fn, CpuState *restrict cpu, const void *saved_jmp);
extern void isaac_guest_longjmp(CpuState *restrict cpu);
extern void isaac_guest_jmp_save(void *dst);
extern void isaac_guest_jmp_restore(const void *src);
extern unsigned isaac_guest_jmp_size(void);

extern isaac_import isaac_imports[];
extern const unsigned isaac_import_count;
extern const uint32_t g_dva[];
extern const uint32_t g_ndispatch;
extern uint32_t g_reentry_eip;
extern uint32_t g_guest_call_esp;

__attribute__((visibility("default")))
void isaac_lifted_module_register(void) {
    isaac_lifted_module_api api;
    api.abi_version = 2u;
    api.dispatch = isaac_lifted_dispatch;
    api.dispatch_cached = isaac_lifted_dispatch_cached;
    api.dispatch_ic = isaac_lifted_dispatch_ic;
    api.dispatch_return = isaac_dispatch_return;
    api.lookup = isaac_lifted_lookup;
    api.dispatch_report = isaac_dispatch_report;
    api.dispatch_calls = isaac_dispatch_calls;
    api.guest_call = isaac_guest_call;
    api.guest_call_fn = isaac_guest_call_fn;
    api.guest_longjmp = isaac_guest_longjmp;
    api.guest_jmp_save = isaac_guest_jmp_save;
    api.guest_jmp_restore = isaac_guest_jmp_restore;
    api.guest_jmp_size = isaac_guest_jmp_size;
    api.imports = isaac_imports;
    api.import_count = isaac_import_count;
    api.dva = g_dva;
    api.ndispatch = g_ndispatch;
    api.reentry_eip_ptr = &g_reentry_eip;
    api.guest_call_esp_ptr = &g_guest_call_esp;
    isaac_host_register_lifted_module(&api);
}

__attribute__((constructor))
static void isaac_lifted_auto_register(void) {
    isaac_lifted_module_register();
}
