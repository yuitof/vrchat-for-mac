// R-TECH-3 spike: can one shared-memory object be (a) mapped into a guest with
// hv_vm_map and (b) wrapped as a no-copy MTLBuffer that the GPU writes, with the
// writes visible through an independent mapping of the same object (as the VMM
// and the executor process would each hold)?
//
//   clang -fobjc-arc -framework Metal -framework Foundation -framework Hypervisor \
//         -o build/bin/shm-spike gpu/tests/shm-spike/spike.m
//   codesign -s - --entitlements vmm/vfm-vmm.entitlements -f build/bin/shm-spike
//
// SPDX-License-Identifier: MIT
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <Hypervisor/Hypervisor.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define SIZE (4u << 20)

static int fail(const char *what) { printf("FAIL %s\n", what); return 1; }

int main(void) {
    char name[64];
    snprintf(name, sizeof name, "/vfm-spike-%d", getpid());
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return fail("shm_open");
    shm_unlink(name);
    if (ftruncate(fd, SIZE) != 0) return fail("ftruncate");

    // Two independent mappings of the same object ("VMM" and "executor").
    uint8_t *vmm = mmap(NULL, SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    uint8_t *exe = mmap(NULL, SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (vmm == MAP_FAILED || exe == MAP_FAILED) return fail("mmap");
    printf("mappings: vmm=%p exe=%p (16K aligned: %d %d)\n", vmm, exe,
           ((uintptr_t)vmm & 16383) == 0, ((uintptr_t)exe & 16383) == 0);

    // (a) map the "VMM" view into a VM's guest-physical space.
    hv_return_t r = hv_vm_create(NULL);
    if (r != HV_SUCCESS) { printf("hv_vm_create: 0x%x\n", r); return fail("hv_vm_create"); }
    r = hv_vm_map(vmm, 0x80000000ull, SIZE, HV_MEMORY_READ | HV_MEMORY_WRITE);
    printf("hv_vm_map(shm mapping) -> 0x%x\n", r);
    if (r != HV_SUCCESS) return fail("hv_vm_map on shared memory");

    // (b) wrap the "executor" view as a no-copy MTLBuffer and let the GPU fill it.
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLBuffer> buf = [dev newBufferWithBytesNoCopy:exe length:SIZE options:MTLResourceStorageModeShared deallocator:nil];
    if (!buf) return fail("newBufferWithBytesNoCopy on shared memory");
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit fillBuffer:buf range:NSMakeRange(0, SIZE) value:0xA5];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) return fail("GPU fill");

    // GPU writes must be visible through the other mapping (what the guest sees).
    size_t bad = 0;
    for (size_t i = 0; i < SIZE; i++) bad += vmm[i] != 0xA5;
    printf("GPU writes visible through the VMM mapping: %s (%zu mismatching bytes)\n", bad ? "no" : "yes", bad);

    // CPU writes through the VMM view must be visible to the GPU (copy back out).
    memset(vmm, 0x3C, 4096);
    id<MTLBuffer> out = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    cb = [q commandBuffer];
    blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:buf sourceOffset:0 toBuffer:out destinationOffset:0 size:4096];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    size_t bad2 = 0;
    for (size_t i = 0; i < 4096; i++) bad2 += ((uint8_t *)out.contents)[i] != 0x3C;
    printf("CPU writes via the VMM mapping visible to the GPU: %s\n", bad2 ? "no" : "yes");

    hv_vm_unmap(0x80000000ull, SIZE);
    hv_vm_destroy();
    if (bad || bad2) return fail("coherency");
    printf("PASS\n");
    return 0;
}
