// Thin C ABI over Metal for the vfm-gpu executor (ADR-0008). Pointers here
// never leave the executor process; the guest only ever sees handles.
//
// SPDX-License-Identifier: MIT
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <stdint.h>
#include <string.h>

typedef void *obj;

void vfmx_release(obj o) { if (o) CFRelease(o); }

obj vfmx_device(void) { return (__bridge_retained void *)MTLCreateSystemDefaultDevice(); }

int vfmx_device_info(obj dev, char *name, size_t name_len, uint64_t *registry_id, uint64_t *max_buffer,
                     uint64_t *working_set, uint32_t *unified, uint32_t *ab_tier, uint64_t *families) {
    id<MTLDevice> d = (__bridge id<MTLDevice>)dev;
    strlcpy(name, d.name.UTF8String, name_len);
    *registry_id = d.registryID;
    *max_buffer = d.maxBufferLength;
    *working_set = d.recommendedMaxWorkingSetSize;
    *unified = d.hasUnifiedMemory;
    *ab_tier = d.argumentBuffersSupport == MTLArgumentBuffersTier2 ? 2 : 1;
    struct { MTLGPUFamily f; int bit; } map[] = {
        {MTLGPUFamilyApple7, 0}, {MTLGPUFamilyApple8, 1}, {MTLGPUFamilyApple9, 2}, {(MTLGPUFamily)1010, 3},
        {MTLGPUFamilyMac2, 8}, {MTLGPUFamilyMetal3, 16}, {(MTLGPUFamily)5002, 17},
    };
    uint64_t bits = 0;
    for (size_t i = 0; i < sizeof map / sizeof map[0]; i++)
        if ([d supportsFamily:map[i].f]) bits |= 1ull << map[i].bit;
    *families = bits;
    return 0;
}

// Calls `cb(ctx, value)` from a Metal queue whenever the event's value changes up to `value`.
typedef void (*vfmx_event_cb)(void *ctx, uint64_t value);
void vfmx_event_notify(obj event, uint64_t value, vfmx_event_cb cb, void *ctx) {
    static MTLSharedEventListener *listener;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ listener = [MTLSharedEventListener new]; });
    [(__bridge id<MTLSharedEvent>)event notifyListener:listener atValue:value
                                                  block:^(id<MTLSharedEvent> ev, uint64_t v) { (void)ev; cb(ctx, v); }];
}

// Bytes of GPU memory this process has allocated on the device (statistics).
uint64_t vfmx_device_allocated(void) {
    static id<MTLDevice> d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = MTLCreateSystemDefaultDevice(); });
    return d.currentAllocatedSize;
}

// Run the validated DXMT pipeline thunk on a worker. The Rust work item
// owns everything the thunk needs, including retained Metal objects.
void vfmx_pipeline_compile_async(void (*work)(void *), void *ctx) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool { work(ctx); }
    });
}

// Blocking waits on a helper queue, so the executor thread never blocks
// (protocol v1 deferred replies). The callback runs on that queue.
void vfmx_cmdbuf_wait_async(void *cmdbuf, vfmx_event_cb cb, void *ctx) {
    id<MTLCommandBuffer> b = (__bridge id<MTLCommandBuffer>)cmdbuf;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [b waitUntilCompleted];
        cb(ctx, (uint64_t)b.status);   // the reply carries the final status
    });
}

void vfmx_event_wait_async(void *event, uint64_t value, uint64_t timeout_ms, vfmx_event_cb cb, void *ctx) {
    id<MTLSharedEvent> e = (__bridge id<MTLSharedEvent>)event;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        BOOL reached = [e waitUntilSignaledValue:value timeoutMS:timeout_ms];
        cb(ctx, reached ? 1 : 0);
    });
}

// Calls cb(ctx, 0) when `obj` is deallocated (an associated object released with
// it). Used to learn when Metal has really freed a buffer built on arena memory.
@interface VfmxDeallocHook : NSObject {
@public
    vfmx_event_cb cb;
    void *ctx;
}
@end
@implementation VfmxDeallocHook
- (void)dealloc { cb(ctx, 0); }
@end

void vfmx_on_dealloc(void *obj, vfmx_event_cb cb, void *ctx) {
    VfmxDeallocHook *h = [VfmxDeallocHook new];
    h->cb = cb;
    h->ctx = ctx;
    objc_setAssociatedObject((__bridge id)obj, (__bridge const void *)h, h, OBJC_ASSOCIATION_RETAIN);
}

// Run one of DXMT's unix functions with Objective-C exceptions caught: Metal throws
// NSExceptions on some invalid arguments, and an exception cannot unwind through the
// Rust executor (the process would abort). Returns the function's status, or
// VFMX_EXCEPTION with a description in `what` (found by the F2 fuzzer).
#define VFMX_EXCEPTION ((int)0x7ffffffe)
int vfmx_guarded_call(int (*fn)(void *), void *params, char *what, size_t what_len) {
    @try {
        return fn(params);
    } @catch (NSException *e) {
        snprintf(what, what_len, "%s: %s", e.name.UTF8String ?: "?", e.reason.UTF8String ?: "");
        return VFMX_EXCEPTION;
    } @catch (id e) {
        snprintf(what, what_len, "non-NSException object");
        return VFMX_EXCEPTION;
    }
}

/* A buffer's length, and whether it has CPU-visible contents (private ones do not):
 * DXMT writes through -contents without checking ranges. */
uint64_t vfmx_buffer_cpu_length(obj b) {
    id<MTLBuffer> buf = (__bridge id<MTLBuffer>)b;
    if (![buf conformsToProtocol:@protocol(MTLBuffer)] || buf.storageMode == MTLStorageModePrivate || !buf.contents)
        return 0;
    return buf.length;
}

/* Room -getCString:maxLength:encoding: may write: Foundation writes past maxLength
 * (UTF-8, maxLength 1, non-ASCII: a NUL at the string's UTF-8 length). The caller
 * gives it maxLength + this, then copies only maxLength bytes out. 0: unusable. */
uint64_t vfmx_cstring_slack(obj s, uint64_t enc) {
    NSString *str = (__bridge NSString *)s;
    if (![str isKindOfClass:[NSString class]]) return 0;
    NSUInteger n = [str maximumLengthOfBytesUsingEncoding:(NSStringEncoding)enc];
    if (n == 0 && str.length) return 0;
    return (uint64_t)n + 16;
}

/* A buffer's length (0 if the object is not a buffer). */
uint64_t vfmx_buffer_length(obj b) {
    id<MTLBuffer> buf = (__bridge id<MTLBuffer>)b;
    return [buf conformsToProtocol:@protocol(MTLBuffer)] ? buf.length : 0;
}
