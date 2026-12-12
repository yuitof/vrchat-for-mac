/* G3: protocol v1 from inside the guest, without Wine.
 *
 * DXMT's own thunk layer (winemetal_thunks.c, compiled in) calls the unix-call
 * table of our guest winemetal.so, exactly as winemetal.dll does under Proton:
 *   1. enumerate Metal devices and print the host GPU's name;
 *   2. create two shared buffers (their memory is substituted with arena memory),
 *      fill one from the guest, blit it into the other on the host GPU, and
 *      check the result from the guest.
 *
 *   guest_v1 /path/to/winemetal.so
 *
 * SPDX-License-Identifier: MIT
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define WINEMETAL_API
#include "winemetal.h"

typedef int32_t (*entry_t)(void *);
static const entry_t *funcs;

/* WINE_UNIX_CALL of the thunk layer (see wineunixlib.h next to this file) */
int32_t vfmg_unix_call(unsigned code, void *params) { return funcs[code](params); }

#define N 65536

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

int main(int argc, char **argv) {
    void *lib = dlopen(argc > 1 ? argv[1] : "./winemetal.so", RTLD_NOW);
    if (!lib || !(funcs = dlsym(lib, "__wine_unix_call_funcs"))) { printf("G3 FAIL: %s\n", dlerror()); return 1; }

    obj_handle_t devices = WMTCopyAllDevices();
    if (!devices || !NSArray_count(devices)) { printf("G3 FAIL: no Metal device\n"); return 1; }
    obj_handle_t device = NSArray_object(devices, 0);
    char name[128] = "";
    NSString_getCString(MTLDevice_name(device), name, sizeof name, WMTUTF8StringEncoding);
    printf("G3: host GPU \"%s\" (%llu device(s))\n", name, (unsigned long long)NSArray_count(devices));

    struct WMTBufferInfo a = { .length = N, .options = WMTResourceStorageModeShared };
    struct WMTBufferInfo b = a;
    obj_handle_t ba = MTLDevice_newBuffer(device, &a), bb = MTLDevice_newBuffer(device, &b);
    if (!ba || !bb || !a.memory.ptr || !b.memory.ptr) { printf("G3 FAIL: buffers\n"); return 1; }
    unsigned char *pa = a.memory.ptr, *pb = b.memory.ptr;
    for (int i = 0; i < N; i++) pa[i] = (unsigned char)(i * 7 + 3);
    memset(pb, 0, N);

    obj_handle_t queue = MTLDevice_newCommandQueue(device, 16);
    double t0 = now();
    obj_handle_t cmdbuf = MTLCommandQueue_commandBuffer(queue);
    obj_handle_t enc = MTLCommandBuffer_blitCommandEncoder(cmdbuf);
    struct wmtcmd_blit_copy_from_buffer_to_buffer copy = {
        .type = WMTBlitCommandCopyFromBufferToBuffer, .src = ba, .dst = bb, .copy_length = N };
    MTLBlitCommandEncoder_encodeCommands(enc, (const struct wmtcmd_base *)&copy);
    MTLCommandEncoder_endEncoding(enc);
    MTLCommandBuffer_commit(cmdbuf);
    MTLCommandBuffer_waitUntilCompleted(cmdbuf);
    double t1 = now();
    int bad = 0;
    for (int i = 0; i < N; i++) bad += pb[i] != (unsigned char)(i * 7 + 3);
    printf("G3: blit %d bytes on the host GPU: %d mismatches, %.0f us round trip\n", N, bad, (t1 - t0) * 1e6);
    NSObject_release(bb);
    NSObject_release(ba);
    NSObject_release(queue);
    NSObject_release(devices);
    printf(bad ? "G3 FAIL\n" : "G3 PASS\n");
    return bad != 0;
}
