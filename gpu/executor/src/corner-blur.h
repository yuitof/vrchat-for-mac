// A blur in the top right corner of the game's frames, under the fields of the sidebar.
// SPDX-License-Identifier: MIT
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

// It is part of the frame, and gets weaker from the corner on until there is none, so it has no edge. A filter of
// Core Animation has the same strength everywhere, takes in what is beside the window, and left dark lines at the
// glass on macOS 26. All methods are for any thread.
@interface VfmCornerBlur : NSObject
- (instancetype)initWithDevice:(id<MTLDevice>)device;
// The place in the frame, 0 to 1 from its top left, or empty for no blur, which then goes away slowly. `radius` is the
// standard deviation in the corner, as a part of the frame's height.
- (void)setPlace:(CGRect)place radius:(CGFloat)radius;
// Blurs `frame` as the next thing in `commands`, which must have no open encoder. Without a blur it does nothing.
- (void)encodeInto:(id<MTLCommandBuffer>)commands frame:(id<MTLTexture>)frame;
@end

NS_ASSUME_NONNULL_END
