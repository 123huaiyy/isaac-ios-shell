/* lifted_module_entry.c -- Compiled ONLY into local ARM64 Frameworks/libisaac_lifted.dylib!
 * Registers the lifted dispatch table & v1.9.7.20 import table into libisaac_host.dylib.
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
    isaac_import *imports;
    unsigned import_count;
    const uint32_t *dva;
    uint32_t ndispatch;
} isaac_lifted_module_api;

extern void isaac_host_register_lifted_module(const isaac_lifted_module_api *api);
extern int  isaac_lifted_dispatch(uint32_t va, CpuState *restrict cpu);
extern int  isaac_lifted_dispatch_cached(uint32_t va, CpuState *restrict cpu);
extern int  isaac_lifted_dispatch_ic(uint32_t va, CpuState *restrict cpu,
                                     uint32_t *ic_va, isaac_lifted_fn_t *ic_fn);
extern isaac_import isaac_imports[];
extern const unsigned isaac_import_count;
extern const uint32_t g_dva[];
extern const uint32_t g_ndispatch;

__attribute__((visibility("default")))
void isaac_lifted_module_register(void) {
    static const isaac_lifted_module_api api = {
        .abi_version = 1u,
        .dispatch = isaac_lifted_dispatch,
        .dispatch_cached = isaac_lifted_dispatch_cached,
        .dispatch_ic = isaac_lifted_dispatch_ic,
        .imports = isaac_imports,
        .import_count = 0, /* filled below */
        .dva = g_dva,
        .ndispatch = 0,    /* filled below */
    };
    isaac_lifted_module_api mut = api;
    mut.import_count = isaac_import_count;
    mut.ndispatch = g_ndispatch;
    isaac_host_register_lifted_module(&mut);
}

__attribute__((constructor))
static void isaac_lifted_auto_register(void) {
    isaac_lifted_module_register();
}
