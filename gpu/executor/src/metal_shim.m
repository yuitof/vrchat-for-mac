// Thin C ABI over Metal for the vfm-gpu executor (ADR-0008). Every object
// returned is retained (+1) and released with vfmx_release. Pointers here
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

obj vfmx_queue(obj dev, uint64_t max_cmdbufs) {
    id<MTLDevice> d = (__bridge id<MTLDevice>)dev;
    return (__bridge_retained void *)[d newCommandQueueWithMaxCommandBufferCount:max_cmdbufs ? max_cmdbufs : 64];
}

// Shared storage over caller memory (no copy); `ptr` page aligned, `len` a page multiple.
obj vfmx_buffer_nocopy(obj dev, void *ptr, uint64_t len, uint64_t *gpu_address) {
    id<MTLDevice> d = (__bridge id<MTLDevice>)dev;
    id<MTLBuffer> b = [d newBufferWithBytesNoCopy:ptr length:len options:MTLResourceStorageModeShared deallocator:nil];
    if (b) *gpu_address = b.gpuAddress;
    return (__bridge_retained void *)b;
}

obj vfmx_buffer_private(obj dev, uint64_t len, uint64_t *gpu_address) {
    id<MTLDevice> d = (__bridge id<MTLDevice>)dev;
    id<MTLBuffer> b = [d newBufferWithLength:len options:MTLResourceStorageModePrivate];
    if (b) *gpu_address = b.gpuAddress;
    return (__bridge_retained void *)b;
}

obj vfmx_texture(obj dev, uint32_t format, uint32_t w, uint32_t h, uint32_t usage, uint32_t storage, uint64_t *resource_id) {
    id<MTLDevice> d = (__bridge id<MTLDevice>)dev;
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(MTLPixelFormat)format
                                                                                 width:w height:h mipmapped:NO];
    t.usage = (MTLTextureUsage)usage;
    t.storageMode = (MTLStorageMode)storage;
    id<MTLTexture> tex = [d newTextureWithDescriptor:t];
    if (tex) *resource_id = tex.gpuResourceID._impl;
    return (__bridge_retained void *)tex;
}

static void copy_error(NSError *e, char *err, size_t err_len) {
    if (err && err_len) strlcpy(err, e ? e.localizedDescription.UTF8String : "unknown error", err_len);
}

// kind 0: metallib bytes; kind 1: MSL source (development only).
obj vfmx_library(obj dev, uint32_t kind, const void *bytes, uint64_t len, char *err, size_t err_len) {
    id<MTLDevice> d = (__bridge id<MTLDevice>)dev;
    NSError *e = nil;
    id<MTLLibrary> lib = nil;
    if (kind == 0) {
        dispatch_data_t data = dispatch_data_create(bytes, len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        lib = [d newLibraryWithData:data error:&e];
    } else {
        NSString *src = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
        if (src) lib = [d newLibraryWithSource:src options:nil error:&e];
    }
    if (!lib) copy_error(e, err, err_len);
    return (__bridge_retained void *)lib;
}

obj vfmx_function(obj lib, const char *name, uint32_t name_len) {
    NSString *n = [[NSString alloc] initWithBytes:name length:name_len encoding:NSUTF8StringEncoding];
    return n ? (__bridge_retained void *)[(__bridge id<MTLLibrary>)lib newFunctionWithName:n] : NULL;
}

obj vfmx_render_pipeline(obj dev, obj vfn, obj ffn, const uint32_t *color_formats, uint32_t depth_format,
                         uint32_t samples, char *err, size_t err_len) {
    id<MTLDevice> d = (__bridge id<MTLDevice>)dev;
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = (__bridge id<MTLFunction>)vfn;
    p.fragmentFunction = (__bridge id<MTLFunction>)ffn;
    for (int i = 0; i < 8; i++) p.colorAttachments[i].pixelFormat = (MTLPixelFormat)color_formats[i];
    p.depthAttachmentPixelFormat = (MTLPixelFormat)depth_format;
    p.rasterSampleCount = samples ? samples : 1;
    NSError *e = nil;
    id<MTLRenderPipelineState> s = [d newRenderPipelineStateWithDescriptor:p error:&e];
    if (!s) copy_error(e, err, err_len);
    return (__bridge_retained void *)s;
}

obj vfmx_shared_event(obj dev) {
    return (__bridge_retained void *)[(__bridge id<MTLDevice>)dev newSharedEvent];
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

uint64_t vfmx_event_value(obj event) { return ((__bridge id<MTLSharedEvent>)event).signaledValue; }
// Bytes of GPU memory this process has allocated on the device (statistics).
uint64_t vfmx_device_allocated(void) {
    static id<MTLDevice> d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = MTLCreateSystemDefaultDevice(); });
    return d.currentAllocatedSize;
}

int vfmx_event_wait(obj event, uint64_t value, uint64_t timeout_ms) {
    return [(__bridge id<MTLSharedEvent>)event waitUntilSignaledValue:value timeoutMS:timeout_ms] ? 0 : -1;
}

obj vfmx_command_buffer(obj queue) {
    return (__bridge_retained void *)[(__bridge id<MTLCommandQueue>)queue commandBuffer];
}

struct vfmx_color { obj texture; uint32_t load, store; double clear[4]; };

obj vfmx_render_encoder(obj cmdbuf, const struct vfmx_color *color, int n) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < n; i++) {
        if (!color[i].texture) continue;
        rp.colorAttachments[i].texture = (__bridge id<MTLTexture>)color[i].texture;
        rp.colorAttachments[i].loadAction = (MTLLoadAction)color[i].load;
        rp.colorAttachments[i].storeAction = (MTLStoreAction)color[i].store;
        rp.colorAttachments[i].clearColor = MTLClearColorMake(color[i].clear[0], color[i].clear[1], color[i].clear[2], color[i].clear[3]);
    }
    return (__bridge_retained void *)[(__bridge id<MTLCommandBuffer>)cmdbuf renderCommandEncoderWithDescriptor:rp];
}

void vfmx_enc_pipeline(obj enc, obj pso) {
    [(__bridge id<MTLRenderCommandEncoder>)enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)pso];
}
void vfmx_enc_vertex_buffer(obj enc, obj buf, uint64_t offset, uint32_t index) {
    [(__bridge id<MTLRenderCommandEncoder>)enc setVertexBuffer:(__bridge id<MTLBuffer>)buf offset:offset atIndex:index];
}
void vfmx_enc_vertex_bytes(obj enc, const void *bytes, uint32_t len, uint32_t index) {
    [(__bridge id<MTLRenderCommandEncoder>)enc setVertexBytes:bytes length:len atIndex:index];
}
void vfmx_enc_viewport(obj enc, const double v[6]) {
    [(__bridge id<MTLRenderCommandEncoder>)enc setViewport:(MTLViewport){v[0], v[1], v[2], v[3], v[4], v[5]}];
}
void vfmx_enc_draw(obj enc, uint32_t prim, uint64_t start, uint64_t count, uint32_t instances, uint32_t base_instance) {
    [(__bridge id<MTLRenderCommandEncoder>)enc drawPrimitives:(MTLPrimitiveType)prim vertexStart:start
                                                  vertexCount:count instanceCount:instances baseInstance:base_instance];
}
void vfmx_enc_end(obj enc) { [(__bridge id<MTLCommandEncoder>)enc endEncoding]; }

void vfmx_encode_signal(obj cmdbuf, obj event, uint64_t value) {
    [(__bridge id<MTLCommandBuffer>)cmdbuf encodeSignalEvent:(__bridge id<MTLSharedEvent>)event value:value];
}
void vfmx_commit(obj cmdbuf) { [(__bridge id<MTLCommandBuffer>)cmdbuf commit]; }

void vfmx_texture_read(obj tex, uint32_t x, uint32_t y, uint32_t w, uint32_t h, void *dst, uint32_t bytes_per_row) {
    [(__bridge id<MTLTexture>)tex getBytes:dst bytesPerRow:bytes_per_row fromRegion:MTLRegionMake2D(x, y, w, h) mipmapLevel:0];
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
