// SPDX-License-Identifier: MIT
#import "corner-blur.h"
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <simd/simd.h>

static const double kDuration = 0.3;
enum { kLevels = 5, kLargest = 4096 };

// Everything is in pixels of the frame.
typedef struct {
    simd_float2 placeOrigin, placeSize; // of the whole blur
    simd_float2 origin, size;           // of the part of it that is in the frame, which the textures have
    float radius;
} Corner;

// Compiled here, because a build without Metal's compiler has the blur too.
static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct Corner { float2 place_origin, place_size, origin, size; float radius; };\n"
     "vertex float4 corner_all(uint i [[vertex_id]]) {\n"
     "    return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1);\n"
     "}\n"
     // The deviation at a point. It starts and ends without a kink that could be seen.
     "static float deviation(float2 at, constant Corner &c) {\n"
     "    float2 part = (at - c.place_origin) / c.place_size;\n"
     "    float t = saturate((length(float2(1 - part.x, part.y)) - 0.15) / 0.85);\n"
     "    return c.radius * (1 - t * t * t * (t * (6 * t - 15) + 10));\n"
     "}\n"
     // One direction of a Gauss filter. Its samples are apart, and LEVEL has what is between them.
     "static float4 blurred(texture2d<float> from, float2 at, float2 way, float deviation, float level, float2 size) {\n"
     "    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);\n"
     "    float4 sum = 0; float all = 0;\n"
     "    for (int i = -8; i <= 8; ++i) {\n"
     "        float x = i * 0.325, weight = exp(-0.5 * x * x);\n"
     "        sum += weight * from.sample(s, (at + way * x * deviation) / size, metal::level(level)); all += weight;\n"
     "    }\n"
     "    return sum / all;\n"
     "}\n"
     "fragment float4 corner_across(float4 at [[position]], texture2d<float> from [[texture(0)]], constant Corner &c [[buffer(0)]]) {\n"
     "    float d = deviation(at.xy + c.origin, c);\n"
     "    return blurred(from, at.xy, float2(1, 0), d, max(0.0, log2(max(d * 0.325, 0.001))), c.size);\n"
     "}\n"
     "fragment float4 corner_down(float4 at [[position]], texture2d<float> from [[texture(0)]], constant Corner &c [[buffer(0)]]) {\n"
     "    float d = deviation(at.xy, c);\n"
     "    if (d < 0.05) discard_fragment();\n"
     "    return blurred(from, at.xy - c.origin, float2(0, 1), d, 0, c.size);\n"
     "}\n";

static BOOL can_blur(MTLPixelFormat format) {
    switch (format) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatRGBA16Float: return YES;
        default: return NO;
    }
}

@implementation VfmCornerBlur {
    id<MTLDevice> _device;
    id<MTLLibrary> _library;
    id<MTLRenderPipelineState> _across, _down;
    MTLPixelFormat _format, _asked; // of _down
    id<MTLTexture> _copy, _half;
    CGRect _place;
    CGFloat _radius;
    BOOL _on;
    double _changed, _from; // when it was turned on or off, and how much of it there was
}

- (instancetype)initWithDevice:(id<MTLDevice>)device {
    if (!(self = [super init])) return nil;
    _device = device;
    // The first frame with a blur must not wait for the compiler.
    [device newLibraryWithSource:kSource options:nil completionHandler:^(id<MTLLibrary> library, NSError *error) {
        if (!library) { NSLog(@"vfm-window: no blur: %@", error.localizedDescription); return; }
        id<MTLRenderPipelineState> across = [self pipeline:@"corner_across" format:MTLPixelFormatRGBA16Float from:library];
        @synchronized(self) { self->_across = across; self->_library = library; }
        [self prepare:MTLPixelFormatBGRA8Unorm];
    }];
    return self;
}

- (id<MTLRenderPipelineState>)pipeline:(NSString *)name format:(MTLPixelFormat)format from:(id<MTLLibrary>)library {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner_all"];
    d.fragmentFunction = [library newFunctionWithName:name];
    d.colorAttachments[0].pixelFormat = format;
    NSError *error = nil;
    id<MTLRenderPipelineState> state = [_device newRenderPipelineStateWithDescriptor:d error:&error];
    if (!state) NSLog(@"vfm-window: no blur: %@", error.localizedDescription);
    return state;
}

// Once for each format that the frames change to.
- (void)prepare:(MTLPixelFormat)format {
    id<MTLLibrary> library;
    @synchronized(self) {
        if (!_library || _asked == format) return;
        _asked = format;
        library = _library;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        id<MTLRenderPipelineState> down = [self pipeline:@"corner_down" format:format from:library];
        @synchronized(self) { if (self->_asked == format) { self->_down = down; self->_format = format; } }
    });
}

- (double)partAt:(double)now {
    double t = MIN(MAX((now - _changed) / kDuration, 0), 1);
    return _from + ((_on ? 1 : 0) - _from) * t * t * (3 - 2 * t);
}

- (void)setPlace:(CGRect)place radius:(CGFloat)radius {
    @synchronized(self) {
        BOOL on = !CGRectIsEmpty(place);
        if (on != _on) {
            double now = CACurrentMediaTime();
            _from = [self partAt:now];
            _changed = now;
            _on = on;
        }
        if (on) { _place = place; _radius = radius; }
    }
}

- (void)encodeInto:(id<MTLCommandBuffer>)commands frame:(id<MTLTexture>)frame {
    @synchronized(self) {
        double part = [self partAt:CACurrentMediaTime()];
        if (part <= 0) { _copy = _half = nil; return; }
        if (frame.isFramebufferOnly || frame.textureType != MTLTextureType2D || frame.device != _device || !can_blur(frame.pixelFormat)) return;
        if (_format != frame.pixelFormat || !_down) { [self prepare:frame.pixelFormat]; return; }
        if (!_across) return;
        double width = frame.width, height = frame.height;
        CGRect place = CGRectMake(_place.origin.x * width, _place.origin.y * height, _place.size.width * width, _place.size.height * height);
        CGRect pixels = CGRectIntersection(CGRectIntegral(place), CGRectMake(0, 0, width, height));
        if (CGRectIsEmpty(pixels) || pixels.size.width > kLargest || pixels.size.height > kLargest) return;
        NSUInteger w = (NSUInteger)pixels.size.width, h = (NSUInteger)pixels.size.height;
        if (w < 32 || h < 32) return;
        if (_copy.width != w || _copy.height != h || _copy.pixelFormat != frame.pixelFormat) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:frame.pixelFormat width:w height:h mipmapped:YES];
            d.mipmapLevelCount = kLevels;
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            _copy = [_device newTextureWithDescriptor:d];
            d.pixelFormat = MTLPixelFormatRGBA16Float;
            d.mipmapLevelCount = 1;
            _half = [_device newTextureWithDescriptor:d];
        }
        id<MTLTexture> copy = _copy, half = _half;
        id<MTLRenderPipelineState> across = _across, down = _down;
        if (!copy || !half) return;
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:frame sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake((NSUInteger)pixels.origin.x, (NSUInteger)pixels.origin.y, 0) sourceSize:MTLSizeMake(w, h, 1)
                    toTexture:copy destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit generateMipmapsForTexture:copy];
        [blit endEncoding];
        Corner corner = {
            .placeOrigin = simd_make_float2((float)place.origin.x, (float)place.origin.y),
            .placeSize = simd_make_float2((float)place.size.width, (float)place.size.height),
            .origin = simd_make_float2((float)pixels.origin.x, (float)pixels.origin.y),
            .size = simd_make_float2(w, h),
            .radius = (float)(_radius * height * part),
        };
        [self draw:across from:copy to:half load:MTLLoadActionDontCare in:CGRectMake(0, 0, w, h) corner:corner commands:commands];
        [self draw:down from:half to:frame load:MTLLoadActionLoad in:pixels corner:corner commands:commands];
        // The guest's command buffer may not keep what it uses.
        [commands addCompletedHandler:^(id<MTLCommandBuffer> done) { (void)done; (void)copy; (void)half; (void)across; (void)down; }];
    }
}

- (void)draw:(id<MTLRenderPipelineState>)pipeline from:(id<MTLTexture>)from to:(id<MTLTexture>)to load:(MTLLoadAction)load
          in:(CGRect)pixels corner:(Corner)corner commands:(id<MTLCommandBuffer>)commands {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = to;
    pass.colorAttachments[0].loadAction = load;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setViewport:(MTLViewport){pixels.origin.x, pixels.origin.y, pixels.size.width, pixels.size.height, 0, 1}];
    [encoder setScissorRect:(MTLScissorRect){(NSUInteger)pixels.origin.x, (NSUInteger)pixels.origin.y,
                                             (NSUInteger)pixels.size.width, (NSUInteger)pixels.size.height}];
    [encoder setFragmentTexture:from atIndex:0];
    [encoder setFragmentBytes:&corner length:sizeof corner atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
@end
