/* winemetal.so for the guest: the Wine unix library behind DXMT's winemetal.dll.
 * Every entry of DXMT's unix-call table forwards to the vfm-gpu client, which
 * marshals the call to the host executor over virtio-gpu.
 *
 * Install next to Proton's builtin DLLs: lib/wine/x86_64-unix/winemetal.so.
 * SPDX-License-Identifier: MIT
 */
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>

#include "vfm_gpu_proto.h"
#include "vfm_gpu_v1_tables.h"
#include "vfmg_client.h"

typedef int32_t NTSTATUS;   /* Wine's unix-side NTSTATUS is a 32-bit LONG */
typedef NTSTATUS (*unixlib_entry_t)(void *args);

struct vfmg_transport *vfmg_virtgpu_open(void (*set_event)(void *));

static NTSTATUS (*nt_set_event)(void *handle, int32_t *prev);
static void set_event(void *handle) { if (nt_set_event) nt_set_event(handle, NULL); }

static pthread_once_t once = PTHREAD_ONCE_INIT;
static int ready;
static void init(void) {
    /* Wine's unix ntdll exports the Nt* syscalls to unix libraries */
    nt_set_event = (NTSTATUS (*)(void *, int32_t *))dlsym(RTLD_DEFAULT, "NtSetEvent");
    struct vfmg_transport *t = vfmg_virtgpu_open(set_event);
    ready = t && !vfmg_init(t);
    if (!ready) fprintf(stderr, "vfmg: cannot reach the host GPU executor\n");
}

static NTSTATUS call(unsigned code, void *args) {
    pthread_once(&once, init);
    return ready ? vfmg_unix_call(code, args) : (NTSTATUS)0xC0000001; /* STATUS_UNSUCCESSFUL */
}

#define ENTRY(i) static NTSTATUS call_##i(void *args) { return call(i, args); }
VFMG_V1_FOREACH_CALL(ENTRY)
#undef ENTRY
#define ENTRY(i) call_##i,
__attribute__((visibility("default"))) const unixlib_entry_t __wine_unix_call_funcs[] = { VFMG_V1_FOREACH_CALL(ENTRY) };
