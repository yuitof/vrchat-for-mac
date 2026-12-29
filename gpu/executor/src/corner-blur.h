// A blur in the game's frames under the glass of the sidebar, in the top right corner.
// SPDX-License-Identifier: MIT
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

// A piece of glass: a rectangle with round corners. `place` is in the frame, 0 to 1 from its top left. The others are
// parts of the frame's height. `radius` is the standard deviation behind the glass, or 0 for no blur.
typedef struct {
    CGRect place;
    CGFloat corner, radius;
} VfmBlurShape;
enum { kVfmBlurShapes = 3 };

// It is part of the frame. It is even behind the glass, and gets weaker around it until there is none, so it has no edge. A filter of
// Core Animation has the same strength everywhere, takes in what is beside the window, and left dark lines at the
// glass on macOS 26. All methods are for any thread.
@interface VfmCornerBlur : NSObject
- (instancetype)initWithDevice:(id<MTLDevice>)device;
// There are kVfmBlurShapes of them, which can change with each frame. `reach` is from their edges to where the frame is
// sharp again, as a part of its height.
- (void)setShapes:(const VfmBlurShape *)shapes reach:(CGFloat)reach;
// Blurs `frame` as the next thing in `commands`, which must have no open encoder. Without a blur it does nothing.
- (void)encodeInto:(id<MTLCommandBuffer>)commands frame:(id<MTLTexture>)frame;
@end

NS_ASSUME_NONNULL_END
