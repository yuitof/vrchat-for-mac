// Capture a Mac camera with AVFoundation for the guest (camera.rs, docs/camera.md).
//
// The capture queue keeps only the newest picture. The bridge's thread takes it with
// vfm_camera_wait, and scales the ones it sends with vfm_camera_copy.
// SPDX-License-Identifier: MIT
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>

@interface VFMCamera : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@end

@implementation VFMCamera {
@public
    AVCaptureSession *_session;
    AVCaptureVideoDataOutput *_output;
    dispatch_queue_t _queue;
    NSCondition *_arrival;
    CVPixelBufferRef _newest;   // guarded by _arrival
    int64_t _newestTime;
    CVPixelBufferRef _current;  // used by the bridge's thread only, like the members below
    CVPixelBufferRef _scaled;
    VTPixelTransferSessionRef _transfer;
}

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sample
           fromConnection:(AVCaptureConnection *)connection {
    (void)output;
    (void)connection;
    CVPixelBufferRef picture = CMSampleBufferGetImageBuffer(sample);
    CMTime time = CMSampleBufferGetPresentationTimeStamp(sample);
    if (!picture || !CMTIME_IS_NUMERIC(time)) return;
    [_arrival lock];
    CVPixelBufferRelease(_newest);
    _newest = CVPixelBufferRetain(picture);
    _newestTime = CMTimeConvertScale(time, 1000000000, kCMTimeRoundingMethod_Default).value;
    [_arrival signal];
    [_arrival unlock];
}

- (void)dealloc {
    CVPixelBufferRelease(_newest);
    CVPixelBufferRelease(_current);
    CVPixelBufferRelease(_scaled);
    if (_transfer) {
        VTPixelTransferSessionInvalidate(_transfer);
        CFRelease(_transfer);
    }
}
@end

static void *refuse(char *error, size_t capacity, NSString *reason) {
    strlcpy(error, reason.UTF8String ?: "unknown error", capacity);
    return NULL;
}

static AVCaptureDevice *find_device(NSString *source) {
    if ([source hasPrefix:@"uid:"]) return [AVCaptureDevice deviceWithUniqueID:[source substringFromIndex:4]];
    if ([source isEqualToString:@"default"]) return [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    NSArray<AVCaptureDevice *> *devices = [AVCaptureDeviceDiscoverySession
        discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal,
                                          AVCaptureDeviceTypeContinuityCamera, AVCaptureDeviceTypeDeskViewCamera]
                              mediaType:AVMediaTypeVideo
                               position:AVCaptureDevicePositionUnspecified].devices;
    NSUInteger index = (NSUInteger)source.integerValue;
    return index < devices.count ? devices[index] : nil;
}

/// The fastest of the frame rates that a format has.
static AVFrameRateRange *fastest(AVCaptureDeviceFormat *format) {
    AVFrameRateRange *best = nil;
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges)
        if (!best || range.maxFrameRate > best.maxFrameRate) best = range;
    return best;
}

/// The camera's smallest format that covers a size and a rate. One with the 4:3 shape of the guest's pictures goes before
/// the others, which leave wide black bars. Of formats with the same size, the slowest one that is fast enough.
static AVCaptureDeviceFormat *covering_format(AVCaptureDevice *device, uint16_t width, uint16_t height, uint8_t fps) {
    AVCaptureDeviceFormat *best = nil;
    double least = 0;
    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        double rate = fastest(format).maxFrameRate;
        bool same_shape = fabs(size.width * 3.0 / (size.height * 4.0) - 1) < 0.02;
        double cost = (double)size.width * size.height + rate / 1000 + (same_shape ? 0 : 1e9);
        if (size.width < width || size.height < height || round(rate) < fps || (best && cost >= least)) continue;
        best = format;
        least = cost;
    }
    return best;
}

/// Start a camera for pictures of a size and rate. Returns NULL and a reason when it cannot be used.
void *vfm_camera_open(const char *source, uint16_t width, uint16_t height, uint8_t fps, char *error, size_t capacity) {
    @autoreleasepool {
        AVCaptureDevice *device = find_device(@(source));
        if (!device) return refuse(error, capacity, @"the camera is not connected");
        NSError *problem = nil;
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&problem];
        if (!input) return refuse(error, capacity, problem.localizedDescription);

        VFMCamera *camera = [VFMCamera new];
        camera->_arrival = [NSCondition new];
        camera->_queue = dispatch_queue_create("vfm-camera", DISPATCH_QUEUE_SERIAL);
        camera->_session = [AVCaptureSession new];
        camera->_output = [AVCaptureVideoDataOutput new];
        if (VTPixelTransferSessionCreate(NULL, &camera->_transfer) != noErr ||
            VTSessionSetProperty(camera->_transfer, kVTPixelTransferPropertyKey_ScalingMode,
                                 kVTScalingMode_Letterbox) != noErr)
            return refuse(error, capacity, @"could not prepare picture scaling");
        [camera->_session beginConfiguration];
        if (![camera->_session canAddInput:input] || ![camera->_session canAddOutput:camera->_output]) {
            [camera->_session commitConfiguration];
            return refuse(error, capacity, @"the camera cannot be captured");
        }
        [camera->_session addInput:input];
        [camera->_session addOutput:camera->_output];
        camera->_output.alwaysDiscardsLateVideoFrames = YES;
        camera->_output.videoSettings = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        };
        [camera->_output setSampleBufferDelegate:camera queue:camera->_queue];
        [camera->_session commitConfiguration];
        // The format counts for every app that uses the camera, so leave it when another one does.
        // The lock keeps the session from choosing its own format as it starts.
        AVCaptureDeviceFormat *format =
            device.inUseByAnotherApplication ? nil : covering_format(device, width, height, fps);
        BOOL locked = format && [device lockForConfiguration:NULL];
        if (locked) {
            device.activeFormat = format;
            // Some cameras start at half of the rate that the format allows.
            device.activeVideoMinFrameDuration = fastest(format).minFrameDuration;
        }
        [camera->_session startRunning];
        if (locked) [device unlockForConfiguration];
        if (!camera->_session.running) return refuse(error, capacity, @"the camera did not start");
        return (void *)CFBridgingRetain(camera);
    }
}

/// Take the newest picture. Returns its time in nanoseconds, or -1 when none came in time.
int64_t vfm_camera_wait(void *handle, uint32_t timeout_ms) {
    @autoreleasepool {
        VFMCamera *camera = (__bridge VFMCamera *)handle;
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout_ms / 1000.0];
        [camera->_arrival lock];
        while (!camera->_newest && [camera->_arrival waitUntilDate:deadline]) {}
        CVPixelBufferRef picture = camera->_newest;
        int64_t time = picture ? camera->_newestTime : -1;
        camera->_newest = NULL;
        [camera->_arrival unlock];
        if (picture) {
            CVPixelBufferRelease(camera->_current);
            camera->_current = picture;
        }
        return time;
    }
}

/// Scale the taken picture to packed BGR, with black bars when its shape differs.
/// `pixels` holds width * height * 3 bytes.
bool vfm_camera_copy(void *handle, uint16_t width, uint16_t height, uint8_t *pixels) {
    @autoreleasepool {
        VFMCamera *camera = (__bridge VFMCamera *)handle;
        if (!camera->_current) return false;
        if (!camera->_scaled || CVPixelBufferGetWidth(camera->_scaled) != width ||
            CVPixelBufferGetHeight(camera->_scaled) != height) {
            CVPixelBufferRelease(camera->_scaled);
            camera->_scaled = NULL;
            NSDictionary *attributes = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
            if (CVPixelBufferCreate(NULL, width, height, kCVPixelFormatType_32BGRA,
                                    (__bridge CFDictionaryRef)attributes, &camera->_scaled) != kCVReturnSuccess)
                return false;
        }
        if (VTPixelTransferSessionTransferImage(camera->_transfer, camera->_current, camera->_scaled) != noErr)
            return false;
        if (CVPixelBufferLockBaseAddress(camera->_scaled, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
            return false;
        const uint8_t *base = CVPixelBufferGetBaseAddress(camera->_scaled);
        size_t stride = CVPixelBufferGetBytesPerRow(camera->_scaled);
        for (size_t y = 0; y < height; y++) {
            const uint8_t *from = base + y * stride;
            for (size_t x = 0; x < width; x++, from += 4, pixels += 3) {
                pixels[0] = from[0];
                pixels[1] = from[1];
                pixels[2] = from[2];
            }
        }
        CVPixelBufferUnlockBaseAddress(camera->_scaled, kCVPixelBufferLock_ReadOnly);
        return true;
    }
}

/// Stop the camera and wait until its last callback has returned.
void vfm_camera_close(void *handle) {
    @autoreleasepool {
        VFMCamera *camera = CFBridgingRelease(handle);
        [camera->_session stopRunning];
        [camera->_output setSampleBufferDelegate:nil queue:NULL];
        dispatch_sync(camera->_queue, ^{});
    }
}
