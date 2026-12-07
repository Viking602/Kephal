#import <QuartzCore/CATransaction.h>
#import <QuartzCore/CAMetalLayer.h>

#import <Metal/MTLDrawable.h>
#include <stdio.h>
#include <stdlib.h>

// Opt-in diagnostics use the drawable's actual presentation time. A zero
// timestamp means the compositor discarded it and is not a displayed frame.
@interface KephalMeasuredMetalLayer : CAMetalLayer
@end
@implementation KephalMeasuredMetalLayer
- (id<CAMetalDrawable>)nextDrawable {
    id<CAMetalDrawable> drawable = [super nextDrawable];
    [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
        fprintf(stderr, "zui-presented,%llu,%.9f\n", (unsigned long long)shown.drawableID, shown.presentedTime);
    }];
    return drawable;
}
@end

void *akivli_layer_create(void *backing) {
    CALayer *parent = (__bridge CALayer *)backing;
    if (!parent) return NULL;
    CAMetalLayer *layer = getenv("KEPHAL_ZUI_TRACE_PRESENT") ? [KephalMeasuredMetalLayer layer] : [CAMetalLayer layer];
    layer.contentsScale = parent.contentsScale;
    layer.frame = parent.bounds;
    layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [parent addSublayer:layer];
    return (__bridge_retained void *)layer;
}

void akivli_layer_size(void *handle, unsigned width, unsigned height) {
    CAMetalLayer *layer = (__bridge CAMetalLayer *)handle;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.frame = layer.superlayer.bounds;
    layer.drawableSize = CGSizeMake(width, height);
    [CATransaction commit];
}

void akivli_layer_close(void *handle) {
    CAMetalLayer *layer = (__bridge_transfer CAMetalLayer *)handle;
    [layer removeFromSuperlayer];
}
