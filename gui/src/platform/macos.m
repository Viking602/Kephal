#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <IOKit/IOKitLib.h>
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CAFrameRateRange.h>
#endif
#import <QuartzCore/CALayer.h>
#import <QuartzCore/CATransaction.h>
#import <UserNotifications/UserNotifications.h>
#include <errno.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

static const short KEPHAL_WAKE_SUBTYPE = 0x4B57;
static const short KEPHAL_TIMER_SUBTYPE = 0x4B54;
static const short KEPHAL_VSYNC_SUBTYPE = 0x4B56;

typedef struct KephalMacCallbacks {
    void *ctx;
    void (*on_pointer_move)(void *ctx, int32_t x, int32_t y);
    void (*on_pointer_button)(void *ctx, int32_t x, int32_t y, uint8_t button, bool down);
    void (*on_pointer_leave)(void *ctx);
    void (*on_scroll)(void *ctx, int32_t x, int32_t y, float dx, float dy, bool precise, bool ended);
    void (*on_key)(void *ctx, uint32_t code, uint8_t scan, bool extended, bool repeated, bool shift, bool ctrl, bool alt, bool super_mod, bool down);
    void (*on_text)(void *ctx, const uint8_t *bytes, size_t len);
    void (*on_ime_composition)(void *ctx, const uint8_t *bytes, size_t len, size_t caret);
    void (*on_ime_commit)(void *ctx, const uint8_t *bytes, size_t len);
    void (*on_ime_end)(void *ctx);
    void (*on_resize)(void *ctx, uint32_t w, uint32_t h);
    void (*on_move)(void *ctx);
    void (*on_dpi_change)(void *ctx, uint32_t dpi);
    void (*on_focus_change)(void *ctx, bool focused);
    void (*on_file_drop)(void *ctx, const char *const *paths, size_t count);
    void (*on_close_requested)(void *ctx);
    void (*on_wake)(void *ctx);
    bool (*is_caption_point)(void *ctx, float dip_x, float dip_y);
    bool (*titlebar_control_click)(void *ctx, float dip_x, float dip_y, bool repeated);
} KephalMacCallbacks;

@class KephalNSWindow;
@class KephalVideoWindow;
@class KephalContentView;
@class KephalWindowDelegate;
@class KephalDisplayLinkTarget;

typedef enum {
    TitlebarUncaptured,
    TitlebarControl,
    TitlebarIgnoreRepeat,
} TitlebarCapture;

typedef struct KephalMacWindow {
    KephalNSWindow *window;
    KephalVideoWindow *video_window;
    KephalContentView *view;
    KephalWindowDelegate *delegate;
    CALayer *root_layer;
    CGSize content_pixels;
    KephalMacCallbacks cb;
    NSRect ime_caret_px;
    bool has_ime_caret;
    NSRect normal_frame;
    bool has_normal_frame;
    uint32_t dpi;
    uint32_t notified_dpi;
    uint32_t refresh_hz;
    _Atomic(bool) closed;
    bool close_requested;
    bool ready;
    bool in_live_resize;
    bool in_fullscreen_transition;
    bool in_resize_paint;
    TitlebarCapture titlebar_capture;
    bool in_pump;
    int8_t bg_dark;
    bool timer_fired;
    bool appearance_changed;
    // Workspace notifications are hints. The main thread reconciles them with
    // the current console session and displays after draining AppKit events.
    bool suspended;
    bool screen_change_pending;
    _Atomic(bool) surface_invalidated;
    _Atomic(bool) low_power_mode;
    int64_t next_display_check_ns;
    int64_t timer_deadline_ns;
    dispatch_source_t wake_timer;
    NSInteger window_id;
    id appearance_observer;
    id accessibility_observer;
    id lock_observer;
    id unlock_observer;
    id ws_session_resign_observer;
    id ws_session_active_observer;
    id ws_screens_sleep_observer;
    id ws_screens_wake_observer;
    id ws_will_sleep_observer;
    id ws_did_wake_observer;
    id power_state_observer;
    id visible_activity;
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    CADisplayLink *display_link API_AVAILABLE(macos(14.0));
#endif
    KephalDisplayLinkTarget *display_link_target;
    CGDirectDisplayID display_link_display_id;
    uint32_t dl_min_hz;
    uint32_t dl_max_hz;
    uint32_t dl_pref_hz;
    int64_t vsync_due_ns;
    int64_t vsync_early_tol_ns;
    int64_t last_vsync_ns;
    int64_t skip_until_ns;
    bool vsync_fired;
    bool waiting_for_vsync;
    bool vsync_confirmed;
} KephalMacWindow;

@interface KephalNSWindow : NSWindow
@property (nonatomic, assign) BOOL allowUnconstrainedFrame;
@property (nonatomic, assign) BOOL hasRestoreFrame;
@property (nonatomic, assign) NSRect restoreFrame;
@end

// Keep the movie on its native display clock, independent of the workbench's
// retained layers. There is one player per window and no playback after close.
@interface KephalVideoWindow : NSWindow
@property (nonatomic, strong) AVPlayerView *screenView;
@property (nonatomic, copy) NSString *failureText;
@end

@implementation KephalVideoWindow

- (void)close {
    AVPlayer *player = self.screenView.player;
    [player.currentItem removeObserver:self forKeyPath:@"status"];
    [player pause];
    [player replaceCurrentItemWithPlayerItem:nil];
    self.screenView.player = nil;
    self.screenView = nil;
    [super close];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (![object isKindOfClass:AVPlayerItem.class] || ![keyPath isEqualToString:@"status"]) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    if (((AVPlayerItem *)object).status != AVPlayerItemStatusFailed) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.screenView.player.currentItem != object) return;
        NSTextField *label = [NSTextField wrappingLabelWithString:self.failureText];
        label.textColor = NSColor.whiteColor;
        label.alignment = NSTextAlignmentCenter;
        label.frame = NSInsetRect(self.screenView.bounds, 16, 0);
        [label sizeToFit];
        label.frameOrigin = NSMakePoint(NSMidX(self.screenView.bounds) - label.frame.size.width / 2,
                                        NSMidY(self.screenView.bounds) - label.frame.size.height / 2);
        label.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin;
        [self.screenView addSubview:label];
    });
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if ((event.modifierFlags & NSEventModifierFlagCommand) &&
        [event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"w"]) {
        [self performClose:nil];
        return YES;
    }
    return [super performKeyEquivalent:event];
}

- (void)sendEvent:(NSEvent *)event {
    if (event.type == NSEventTypeKeyDown && event.keyCode == 53 && !(self.styleMask & NSWindowStyleMaskFullScreen)) {
        [self performClose:nil];
        return;
    }
    [super sendEvent:event];
}
@end

static AVURLAsset *localVideoAsset(const uint8_t *bytes, size_t len) {
    NSString *path = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    if (!path.isAbsolutePath) return nil;
    return [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path isDirectory:NO]
                               options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
}

// The image cache calls this on its decoder thread only. Decode one scaled,
// correctly oriented frame without reading the whole movie into memory.
uint8_t *kephal_macos_video_poster(const uint8_t *bytes, size_t len,
                                   uint32_t *width, uint32_t *height, double *duration) {
    @autoreleasepool {
        AVURLAsset *asset = localVideoAsset(bytes, len);
        if (!asset) return NULL;
        AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        generator.appliesPreferredTrackTransform = YES;
        generator.maximumSize = CGSizeMake(640, 400);
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        __block id frame = nil;
        [generator generateCGImagesAsynchronouslyForTimes:@[[NSValue valueWithCMTime:kCMTimeZero]]
            completionHandler:^(CMTime requested, CGImageRef image, CMTime actual,
                                AVAssetImageGeneratorResult result, NSError *error) {
                if (image) frame = (__bridge id)image;
                dispatch_semaphore_signal(ready);
            }];
        if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) {
            [generator cancelAllCGImageGeneration];
            return NULL;
        }
        CGImageRef image = (__bridge CGImageRef)frame;
        if (!image) return NULL;
        size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
        if (!w || !h || w > 640 || h > 400) return NULL;
        uint8_t *rgba = calloc(w * h, 4);
        if (!rgba) return NULL;
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(rgba, w, h, 8, w * 4, space,
                                                  kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(space);
        if (!ctx) { free(rgba); return NULL; }
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
        CGContextRelease(ctx);
        *width = (uint32_t)w;
        *height = (uint32_t)h;
        double seconds = CMTimeGetSeconds(asset.duration);
        *duration = isfinite(seconds) && seconds > 0 ? seconds : 0;
        return rgba;
    }
}

bool kephal_macos_play_video(KephalMacWindow *w, const uint8_t *bytes, size_t len,
                             const uint8_t *title, size_t titleLen, const uint8_t *failure, size_t failureLen) {
    @autoreleasepool {
        if (!w || w->closed || !w->window) return false;
        AVURLAsset *asset = localVideoAsset(bytes, len);
        if (!asset) return false;
        [w->video_window close];
        NSRect parent = w->window.frame;
        CGFloat width = fmin(960, fmin(parent.size.width * 0.85, parent.size.height * 1.35));
        NSRect rect = NSMakeRect(NSMidX(parent) - width / 2, NSMidY(parent) - width * 9 / 32, width, width * 9 / 16);
        KephalVideoWindow *panel = [[KephalVideoWindow alloc] initWithContentRect:rect
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered defer:NO];
        panel.releasedWhenClosed = NO;
        panel.contentMinSize = NSMakeSize(320, 180);
        panel.title = [[NSString alloc] initWithBytes:title length:titleLen encoding:NSUTF8StringEncoding] ?: asset.URL.lastPathComponent;
        panel.backgroundColor = NSColor.blackColor;
        panel.failureText = [[NSString alloc] initWithBytes:failure length:failureLen encoding:NSUTF8StringEncoding];
        AVPlayerView *view = [[AVPlayerView alloc] initWithFrame:panel.contentView.bounds];
        view.controlsStyle = AVPlayerViewControlsStyleFloating;
        view.showsFullScreenToggleButton = YES;
        view.videoGravity = AVLayerVideoGravityResizeAspect;
        AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
        view.player = [AVPlayer playerWithPlayerItem:item];
        panel.screenView = view;
        panel.contentView = view;
        w->video_window = panel;
        [item addObserver:panel forKeyPath:@"status" options:NSKeyValueObservingOptionInitial | NSKeyValueObservingOptionNew context:NULL];
        [panel makeKeyAndOrderFront:nil];
        [panel makeFirstResponder:view];
        [view.player play];
        return true;
    }
}

@implementation KephalNSWindow

- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    if (self.allowUnconstrainedFrame) {
        return frameRect;
    }
    return [super constrainFrameRect:frameRect toScreen:screen];
}

- (void)zoom:(id)sender {
    if (self.isZoomed && self.hasRestoreFrame &&
        self.restoreFrame.size.width >= 740.0 && self.restoreFrame.size.height >= 560.0) {
        NSRect target = self.restoreFrame;
        self.hasRestoreFrame = NO;
        [self setFrame:target display:YES animate:YES];
        return;
    }
    self.hasRestoreFrame = NO;
    [super zoom:sender];
}

@end

static bool isWindowMaximizedOrFullscreen(NSWindow *win) {
    if (!win) return false;
    return win.isZoomed || ((win.styleMask & NSWindowStyleMaskFullScreen) != 0);
}

static bool rectIntersectsScreen(NSRect rect, NSScreen *scr) {
    if (!scr) return false;
    NSRect inter = NSIntersectionRect(rect, scr.frame);
    return !NSIsEmptyRect(inter) && inter.size.width >= 32.0 && inter.size.height >= 32.0;
}

static void recordNormalFrameIfStable(KephalMacWindow *w) {
    if (!w || w->closed || !w->window || !w->ready) return;
    if (w->in_live_resize || w->window.inLiveResize || w->in_fullscreen_transition) return;
    if (w->window.isMiniaturized || isWindowMaximizedOrFullscreen(w->window)) return;
    NSRect f = w->window.frame;
    if (f.size.width >= 200.0 && f.size.height >= 200.0) {
        w->normal_frame = f;
        w->has_normal_frame = true;
    }
}

static NSInteger g_next_window_id = 1;
static KephalMacWindow *g_notify_window = NULL;
void kephal_macos_window_post_wake(KephalMacWindow *w);
bool kephal_macos_window_drawable(const KephalMacWindow *w);
static void syncContentLayer(KephalMacWindow *w);
static void pauseDisplayLink(KephalMacWindow *w);
static void invalidateDisplayLink(KephalMacWindow *w);

@interface KephalDisplayLinkTarget : NSObject
@property (nonatomic, assign) KephalMacWindow *owner;
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
- (void)onDisplayLink:(CADisplayLink *)link API_AVAILABLE(macos(14.0));
#endif
@end

@implementation KephalDisplayLinkTarget
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
- (void)onDisplayLink:(CADisplayLink *)link {
    (void)link;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    w->vsync_confirmed = true;
    int64_t clock = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    // Only capped frame rates have an early-tick filter.
    if (w->vsync_due_ns != 0 && clock + w->vsync_early_tol_ns < w->vsync_due_ns) {
        return;
    }
    w->last_vsync_ns = clock;
    // A callback just after we released a late frame still confirms that
    // the display link is alive. Don't render that same frame twice.
    if (clock < w->skip_until_ns) return;
    w->skip_until_ns = 0;
    w->vsync_fired = true;
    if (w->waiting_for_vsync) {
        w->waiting_for_vsync = false;
        @autoreleasepool {
            NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                             location:NSZeroPoint
                                        modifierFlags:0
                                            timestamp:0
                                         windowNumber:0
                                              context:nil
                                              subtype:KEPHAL_VSYNC_SUBTYPE
                                                data1:w->window_id
                                                data2:0];
            if (ev) [NSApp postEvent:ev atStart:YES];
        }
    }
}
#endif
@end

static CGDirectDisplayID currentDisplayID(const KephalMacWindow *w) {
    NSScreen *scr = (w && w->window && w->window.screen) ? w->window.screen : NSScreen.mainScreen;
    if (!scr) return 0;
    NSNumber *display = scr.deviceDescription[@"NSScreenNumber"];
    return display ? (CGDirectDisplayID)display.unsignedIntValue : 0;
}

static void pauseDisplayLink(KephalMacWindow *w) {
    if (!w) return;
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14.0, *)) {
        if (w->display_link && !w->display_link.paused) {
            w->display_link.paused = YES;
        }
    }
#endif
    w->vsync_due_ns = 0;
    w->vsync_early_tol_ns = 0;
    w->last_vsync_ns = 0;
    w->skip_until_ns = 0;
    w->vsync_fired = false;
    w->waiting_for_vsync = false;
    w->vsync_confirmed = false;
}

static void invalidateDisplayLink(KephalMacWindow *w) {
    if (!w) return;
    if (w->display_link_target) {
        w->display_link_target.owner = NULL;
    }
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14.0, *)) {
        if (w->display_link) {
            [w->display_link invalidate];
            w->display_link = nil;
        }
    }
#endif
    w->display_link_target = nil;
    w->display_link_display_id = 0;
    w->dl_min_hz = 0;
    w->dl_max_hz = 0;
    w->dl_pref_hz = 0;
    w->vsync_due_ns = 0;
    w->vsync_early_tol_ns = 0;
    w->last_vsync_ns = 0;
    w->skip_until_ns = 0;
    w->vsync_fired = false;
    w->waiting_for_vsync = false;
    w->vsync_confirmed = false;
}

#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
static bool syncDisplayLink(KephalMacWindow *w, uint32_t min_hz, uint32_t max_hz, uint32_t preferred_hz) API_AVAILABLE(macos(14.0)) {
    if (!w || w->closed || !w->view || !w->window) return false;
    if (preferred_hz == 0) {
        pauseDisplayLink(w);
        return false;
    }
    if (![(NSView *)w->view respondsToSelector:@selector(displayLinkWithTarget:selector:)]) {
        return false;
    }
    CGDirectDisplayID did = currentDisplayID(w);
    if (w->display_link && did != 0 && w->display_link_display_id != did) {
        invalidateDisplayLink(w);
    }
    if (!w->display_link) {
        KephalDisplayLinkTarget *target = [[KephalDisplayLinkTarget alloc] init];
        target.owner = w;
        CADisplayLink *link = [(NSView *)w->view displayLinkWithTarget:target selector:@selector(onDisplayLink:)];
        if (!link) {
            target.owner = NULL;
            return false;
        }
        link.paused = YES;
        [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        w->display_link_target = target;
        w->display_link = link;
        w->display_link_display_id = did;
        w->dl_min_hz = 0;
        w->dl_max_hz = 0;
        w->dl_pref_hz = 0;
        w->vsync_fired = false;
        w->vsync_confirmed = false;
    }
    if (w->dl_min_hz != min_hz || w->dl_max_hz != max_hz || w->dl_pref_hz != preferred_hz) {
        w->display_link.preferredFrameRateRange = CAFrameRateRangeMake(
            (float)min_hz, (float)max_hz, (float)preferred_hz);
        w->dl_min_hz = min_hz;
        w->dl_max_hz = max_hz;
        w->dl_pref_hz = preferred_hz;
    }
    if (w->display_link.paused) {
        w->vsync_fired = false;
        w->display_link.paused = NO;
    }
    return true;
}
#endif

static bool sessionAllowsDrawing(void) {
    CFDictionaryRef dict = CGSessionCopyCurrentDictionary();
    if (!dict) return false;
    CFTypeRef console = CFDictionaryGetValue(dict, kCGSessionOnConsoleKey);
    bool active = console && [(__bridge NSNumber *)console boolValue];
    bool locked = false;
    CFTypeRef val = CFDictionaryGetValue(dict, CFSTR("CGSSessionScreenIsLocked"));
    if (val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
            locked = CFBooleanGetValue((CFBooleanRef)val);
        } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
            int n = 0;
            if (CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &n)) locked = (n != 0);
        }
    }
    CFRelease(dict);
    return active && !locked;
}

static bool isWindowSuspended(const KephalMacWindow *w) {
    return !w || w->closed || w->suspended;
}

#ifndef KEPHAL_MEMORY_SCROLL
#define KEPHAL_MEMORY_SCROLL 0
#endif

// The optional scroll benchmark stays behind other windows. The normal
// desktop still parks as soon as the render server reports occlusion.
static bool windowExposed(const KephalMacWindow *w) {
    return w->window.isVisible && !w->window.isMiniaturized &&
           (KEPHAL_MEMORY_SCROLL || (w->window.occlusionState & NSWindowOcclusionStateVisible) != 0);
}

static void syncVisibilityActivity(KephalMacWindow *w) {
    if (!w || w->closed || !w->window) return;
    bool visible = !isWindowSuspended(w) && windowExposed(w);
    if (visible && !w->visible_activity) {
        // The bootstrap frame can be submitted before AppKit reports the
        // window visible. It cannot serve as a retained frame on first show.
        if (w->ready) atomic_store(&w->surface_invalidated, true);
        w->visible_activity = [[NSProcessInfo processInfo]
            beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                              reason:@"Render live streaming updates while window is visible"];
    } else if (!visible && w->visible_activity) {
        [[NSProcessInfo processInfo] endActivity:w->visible_activity];
        w->visible_activity = nil;
    }
    if (!visible) pauseDisplayLink(w);
}

static void setSuspended(KephalMacWindow *w, bool suspended) {
    if (w->suspended == suspended) return;
    w->suspended = suspended;
    invalidateDisplayLink(w);
    atomic_store(&w->surface_invalidated, true);
    syncVisibilityActivity(w);
}

static void suspendForSleep(KephalMacWindow *w) {
    if (!w || w->closed) return;
    // A will-sleep/lock notification can precede the corresponding CG state.
    w->next_display_check_ns = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 750000000LL;
    setSuspended(w, true);
    kephal_macos_window_post_wake(w);
}

static void requestDisplayCheck(KephalMacWindow *w) {
    if (!w || w->closed) return;
    w->next_display_check_ns = 0;
    w->screen_change_pending = true;
    atomic_store(&w->surface_invalidated, true);
    invalidateDisplayLink(w);
    kephal_macos_window_post_wake(w);
}

static void resumeIfUnlockedOnInteraction(KephalMacWindow *w) {
    if (w && !w->closed && w->suspended && !w->screen_change_pending) requestDisplayCheck(w);
}

static uint32_t macKeyCodeToVk(unsigned short keyCode, bool *extended_out) {
    if (extended_out) *extended_out = false;
    switch (keyCode) {
        case 0x00: return 'A';
        case 0x0B: return 'B';
        case 0x08: return 'C';
        case 0x02: return 'D';
        case 0x0E: return 'E';
        case 0x03: return 'F';
        case 0x05: return 'G';
        case 0x04: return 'H';
        case 0x22: return 'I';
        case 0x26: return 'J';
        case 0x28: return 'K';
        case 0x25: return 'L';
        case 0x2E: return 'M';
        case 0x2D: return 'N';
        case 0x1F: return 'O';
        case 0x23: return 'P';
        case 0x0C: return 'Q';
        case 0x0F: return 'R';
        case 0x01: return 'S';
        case 0x11: return 'T';
        case 0x20: return 'U';
        case 0x09: return 'V';
        case 0x0D: return 'W';
        case 0x07: return 'X';
        case 0x10: return 'Y';
        case 0x06: return 'Z';
        case 0x1D: return '0';
        case 0x12: return '1';
        case 0x13: return '2';
        case 0x14: return '3';
        case 0x15: return '4';
        case 0x17: return '5';
        case 0x16: return '6';
        case 0x1A: return '7';
        case 0x1C: return '8';
        case 0x19: return '9';
        case 0x24: return 13;  // Return
        case 0x4C: if (extended_out) *extended_out = true; return 13; // Keypad Enter
        case 0x30: return 9;   // Tab
        case 0x31: return 32;  // Space
        case 0x33: return 8;   // Backspace
        case 0x35: return 27;  // Escape
        case 0x75: if (extended_out) *extended_out = true; return 46; // Forward Delete
        case 0x73: if (extended_out) *extended_out = true; return 36; // Home
        case 0x77: if (extended_out) *extended_out = true; return 35; // End
        case 0x74: if (extended_out) *extended_out = true; return 33; // Page Up
        case 0x79: if (extended_out) *extended_out = true; return 34; // Page Down
        case 0x7B: if (extended_out) *extended_out = true; return 37; // Left
        case 0x7E: if (extended_out) *extended_out = true; return 38; // Up
        case 0x7C: if (extended_out) *extended_out = true; return 39; // Right
        case 0x7D: if (extended_out) *extended_out = true; return 40; // Down
        case 0x18: return 0xBB; // Equal
        case 0x1B: return 0xBD; // Minus
        case 0x21: return 0xDB; // Left Bracket
        case 0x1E: return 0xDD; // Right Bracket
        case 0x27: return 0xDE; // Quote
        case 0x29: return 0xBA; // Semicolon
        case 0x2A: return 0xDC; // Backslash
        case 0x2B: return 0xBC; // Comma
        case 0x2C: return 0xBF; // Slash
        case 0x2F: return 0xBE; // Period
        case 0x32: return 0xC0; // Grave
        case 0x7A: return 112; // F1
        case 0x78: return 113; // F2
        case 0x63: return 114; // F3
        case 0x76: return 115; // F4
        case 0x60: return 116; // F5
        case 0x61: return 117; // F6
        case 0x62: return 118; // F7
        case 0x64: return 119; // F8
        case 0x65: return 120; // F9
        case 0x6D: return 121; // F10
        case 0x67: return 122; // F11
        case 0x6F: return 123; // F12
        default: return 0;
    }
}

static CGFloat windowScale(KephalMacWindow *w) {
    if (!w || !w->window) return 1.0;
    CGFloat s = w->window.backingScaleFactor;
    if (s <= 0.0) s = w->window.screen.backingScaleFactor;
    if (s <= 0.0) s = NSScreen.mainScreen.backingScaleFactor;
    return s > 0.0 ? s : 1.0;
}

static uint32_t screenRefreshHz(NSScreen *screen) {
    if (@available(macOS 12.0, *)) {
        NSInteger hz = screen.maximumFramesPerSecond;
        if (hz >= 1 && hz <= 1000) return (uint32_t)hz;
    }
    NSNumber *display = screen.deviceDescription[@"NSScreenNumber"];
    if (display) {
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display.unsignedIntValue);
        if (mode) {
            double hz = CGDisplayModeGetRefreshRate(mode);
            CGDisplayModeRelease(mode);
            if (hz >= 1 && hz <= 1000) return (uint32_t)llround(hz);
        }
    }
    return 60;
}

static void setWindowMinimum(NSWindow *win) {
    // AppKit adds the visible unified toolbar to minSize, even with full-size content.
    const NSSize target = NSMakeSize(740.0, 560.0);
    win.minSize = target;
    CGFloat extra = win.minSize.height - target.height;
    if (extra > 0) win.minSize = NSMakeSize(target.width, target.height - extra);
}

static void positionTrafficLights(KephalMacWindow *w) {
    if (!w || !w->window || !w->view) return;
    NSWindow *win = w->window;
    if ((win.styleMask & NSWindowStyleMaskFullScreen) != 0) return;
    NSButton *closeBtn = [win standardWindowButton:NSWindowCloseButton];
    NSButton *miniBtn = [win standardWindowButton:NSWindowMiniaturizeButton];
    NSButton *zoomBtn = [win standardWindowButton:NSWindowZoomButton];
    if (!closeBtn || !closeBtn.superview) return;

    // Align traffic lights horizontally at x = 24, 44, 64 and vertically centered
    // inside the 40pt floating titlebar capsule (y = 10..50 -> center y = 30pt).
    NSView *sv = closeBtn.superview;
    NSButton *buttons[3] = { closeBtn, miniBtn, zoomBtn };
    const CGFloat xs[3] = { 24.0, 44.0, 64.0 };
    const CGFloat centerY = 30.0;
    for (int i = 0; i < 3; i++) {
        NSButton *btn = buttons[i];
        if (!btn) continue;
        btn.hidden = NO;
        NSSize sz = btn.frame.size;
        if (sz.width <= 0.0 || sz.height <= 0.0) sz = NSMakeSize(14.0, 16.0);
        NSRect inContent = NSMakeRect(xs[i], centerY - sz.height * 0.5, sz.width, sz.height);
        NSRect inSuper = [sv convertRect:inContent fromView:(NSView *)w->view];
        btn.frame = inSuper;
    }
}

static void applyWindowBackground(KephalMacWindow *w, int8_t bg_dark) {
    if (!w || !w->window) return;
    w->bg_dark = bg_dark;
    NSColor *bg = nil;
    if (bg_dark > 0) {
        bg = [NSColor colorWithSRGBRed:0x14 / 255.0 green:0x15 / 255.0 blue:0x17 / 255.0 alpha:1.0];
    } else if (bg_dark == 0) {
        bg = [NSColor colorWithSRGBRed:0xF8 / 255.0 green:0xF6 / 255.0 blue:0xF2 / 255.0 alpha:1.0];
    } else {
        bg = [NSColor windowBackgroundColor];
    }
    w->window.backgroundColor = bg;
    if (w->root_layer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        w->root_layer.backgroundColor = bg.CGColor;
        [CATransaction commit];
    }
}

static void syncContentGeometry(KephalMacWindow *w) {
    if (!w || !w->view || !w->root_layer) return;
    CGFloat scale = windowScale(w);
    NSRect bounds = ((NSView *)w->view).bounds;
    CGFloat pw = round(bounds.size.width * scale);
    CGFloat ph = round(bounds.size.height * scale);
    if (pw < 0) pw = 0;
    if (ph < 0) ph = 0;
    w->content_pixels = CGSizeMake(pw, ph);
    // Keep the existing tiles anchored at the visual top left during a live resize.
    CALayerContentsGravity wantGravity = w->root_layer.geometryFlipped ? kCAGravityBottomLeft : kCAGravityTopLeft;
    if (w->root_layer.contentsScale != scale ||
        ![w->root_layer.contentsGravity isEqualToString:wantGravity]) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        w->root_layer.contentsScale = scale;
        w->root_layer.contentsGravity = wantGravity;
        if (w->window && w->window.backgroundColor) {
            w->root_layer.backgroundColor = w->window.backgroundColor.CGColor;
        }
        [CATransaction commit];
    }
    w->dpi = (uint32_t)llround(scale * 96.0);
}

// Display notifications refresh the cadence. A size read can happen several
// times per frame, including between a display tick and drawing the content.
static void syncContentLayer(KephalMacWindow *w) {
    if (!w || !w->view || !w->root_layer) return;
    syncContentGeometry(w);
    NSScreen *scr = (w->window && w->window.screen) ? w->window.screen : NSScreen.mainScreen;
    if (scr) w->refresh_hz = screenRefreshHz(scr);
}

static bool notifyDpiIfChanged(KephalMacWindow *w) {
    if (!w || w->closed || !w->ready) return false;
    if (w->dpi == w->notified_dpi) return false;
    w->notified_dpi = w->dpi;
    if (w->cb.on_dpi_change) w->cb.on_dpi_change(w->cb.ctx, w->dpi);
    return true;
}

static bool screenIsLive(NSScreen *screen) {
    CGDirectDisplayID did = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    return did && CGDisplayIsOnline(did) && CGDisplayIsActive(did) && !CGDisplayIsAsleep(did);
}

static bool ensureWindowOnLiveScreen(KephalMacWindow *w) {
    NSWindow *win = w->window;
    NSRect frame = win.frame;
    NSScreen *current = win.screen;
    if (screenIsLive(current) && (!w->screen_change_pending || rectIntersectsScreen(frame, current))) return true;
    // AppKit may keep the sleeping screen in NSScreen.screens and win.screen.
    // Leave Spaces, minimized windows and live resize under AppKit's control.
    if (win.isMiniaturized || win.inLiveResize || w->in_fullscreen_transition ||
        (win.styleMask & NSWindowStyleMaskFullScreen) != 0) return false;
    NSScreen *target = nil;
    for (NSScreen *screen in NSScreen.screens) {
        if (!screenIsLive(screen)) continue;
        if (!target) target = screen;
        if (rectIntersectsScreen(frame, screen)) {
            target = screen;
            break;
        }
    }
    if (!target) return false;
    NSRect vis = target.visibleFrame;
    if (vis.size.width <= 0.0 || vis.size.height <= 0.0) vis = target.frame;
    if (vis.size.width <= 0.0 || vis.size.height <= 0.0) return false;
    CGFloat nw = fmin(frame.size.width, vis.size.width);
    CGFloat nh = fmin(frame.size.height, vis.size.height);
    if (nw < 320.0) nw = fmin(740.0, vis.size.width);
    if (nh < 240.0) nh = fmin(560.0, vis.size.height);
    CGFloat nx = floor(vis.origin.x + (vis.size.width - nw) * 0.5);
    CGFloat ny = floor(vis.origin.y + (vis.size.height - nh) * 0.5);
    // setFrame can synchronously emit resize and DPI callbacks for the old layer.
    atomic_store(&w->surface_invalidated, true);
    [win setFrame:NSMakeRect(nx, ny, nw, nh) display:YES animate:NO];
    positionTrafficLights(w);
    return screenIsLive(win.screen);
}

static void reconcileDisplayState(KephalMacWindow *w) {
    int64_t now = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now < w->next_display_check_ns) return;
    // CGSessionCopyCurrentDictionary can block the main thread for most of a
    // frame. A healthy display link already tells us the screen is ticking.
    // A notification, occlusion change or a stalled link forces a check by
    // clearing the deadline. Keep polling suspended windows for lost wakes.
    if (w->next_display_check_ns && !w->suspended && !w->screen_change_pending &&
        w->vsync_confirmed && w->last_vsync_ns && now - w->last_vsync_ns < 250000000LL) {
        return;
    }
    w->next_display_check_ns = now + 250000000LL;
    // Never query the session or relocate a window inside a SkyLight callback.
    // Polling also recovers when a wake notification was lost or out of order.
    bool available = sessionAllowsDrawing() && ensureWindowOnLiveScreen(w);
    if (available && (w->suspended || w->screen_change_pending)) {
        syncContentLayer(w);
        notifyDpiIfChanged(w);
    }
    w->screen_change_pending = false;
    setSuspended(w, !available);
}

static void presentSynchronouslyForResize(KephalMacWindow *w) {
    if (!w || w->closed || !w->view || !w->root_layer) return;
    syncContentLayer(w);
    uint32_t pw = (uint32_t)w->content_pixels.width;
    uint32_t ph = (uint32_t)w->content_pixels.height;
    bool live_drag = w->in_live_resize || (w->window && w->window.inLiveResize);
    if (!w->ready || w->in_resize_paint || pw == 0 || ph == 0 || !kephal_macos_window_drawable(w)) {
        atomic_store(&w->surface_invalidated, true);
        w->cb.on_resize(w->cb.ctx, pw, ph);
        if (!w->in_pump) kephal_macos_window_post_wake(w);
        return;
    }
    // Publish resized tiles in the current AppKit transaction.
    w->in_resize_paint = true;
    w->cb.on_resize(w->cb.ctx, pw, ph);
    w->in_resize_paint = false;
    if (!live_drag && !w->in_pump) kephal_macos_window_post_wake(w);
}

static size_t utf16OffsetToUtf8Bytes(NSString *str, NSUInteger utf16_offset) {
    if (!str || utf16_offset == 0) return 0;
    NSUInteger clamped = utf16_offset > str.length ? str.length : utf16_offset;
    NSString *prefix = [str substringToIndex:clamped];
    return [prefix lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
}

@interface KephalContentView : NSView <NSTextInputClient, NSDraggingDestination>
@property (nonatomic, assign) KephalMacWindow *owner;
@property (nonatomic, strong) NSMutableString *markedText;
@property (nonatomic, assign) NSRange markedSelectedRange;
@property (nonatomic, strong) NSTrackingArea *trackingArea;
@end

@implementation KephalContentView

- (instancetype)initWithFrame:(NSRect)frame owner:(KephalMacWindow *)owner {
    self = [super initWithFrame:frame];
    if (self) {
        _owner = owner;
        _markedText = [[NSMutableString alloc] init];
        _markedSelectedRange = NSMakeRange(NSNotFound, 0);
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        self.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft;
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}

- (CALayer *)makeBackingLayer {
    CALayer *layer = [CALayer layer];
    layer.opaque = YES;
    layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    layer.contentsGravity = kCAGravityTopLeft;
    return layer;
}

- (void)layout {
    [super layout];
    if (self.owner && !self.owner->closed) positionTrafficLights(self.owner);
}

- (BOOL)isFlipped { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.trackingArea) {
        [self removeTrackingArea:self.trackingArea];
        self.trackingArea = nil;
    }
    NSTrackingAreaOptions opts = NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                                 NSTrackingActiveAlways | NSTrackingInVisibleRect;
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

- (void)eventPixelPoint:(NSEvent *)event outX:(int32_t *)ox outY:(int32_t *)oy {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat scale = windowScale(self.owner);
    *ox = (int32_t)llround(p.x * scale);
    *oy = (int32_t)llround(p.y * scale);
}

- (void)mouseMoved:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    resumeIfUnlockedOnInteraction(w);
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    w->cb.on_pointer_move(w->cb.ctx, x, y);
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    w->cb.on_pointer_leave(w->cb.ctx);
}

- (void)mouseDown:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    resumeIfUnlockedOnInteraction(w);
    [self.window makeFirstResponder:self];
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (w->titlebar_capture == TitlebarUncaptured && w->cb.is_caption_point &&
        w->cb.is_caption_point(w->cb.ctx, (float)pt.x, (float)pt.y)) {
        if (event.clickCount == 2) {
            [self.window zoom:nil];
            return;
        }
        [self.window performWindowDragWithEvent:event];
        return;
    }
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    w->cb.on_pointer_button(w->cb.ctx, x, y, 0, true);
}

- (void)mouseDragged:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)mouseUp:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    w->cb.on_pointer_button(w->cb.ctx, x, y, 0, false);
}

- (void)rightMouseDown:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    resumeIfUnlockedOnInteraction(w);
    [self.window makeFirstResponder:self];
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    w->cb.on_pointer_button(w->cb.ctx, x, y, 1, true);
}

- (void)rightMouseDragged:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)rightMouseUp:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    w->cb.on_pointer_button(w->cb.ctx, x, y, 1, false);
}

- (void)otherMouseDown:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    resumeIfUnlockedOnInteraction(w);
    uint8_t btn = event.buttonNumber == 2 ? 2 : (event.buttonNumber == 3 ? 3 : 4);
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    w->cb.on_pointer_button(w->cb.ctx, x, y, btn, true);
}

- (void)otherMouseDragged:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)otherMouseUp:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    uint8_t btn = event.buttonNumber == 2 ? 2 : (event.buttonNumber == 3 ? 3 : 4);
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    w->cb.on_pointer_button(w->cb.ctx, x, y, btn, false);
}

- (void)scrollWheel:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    resumeIfUnlockedOnInteraction(w);
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    float dx = (float)event.scrollingDeltaX;
    float dy = (float)event.scrollingDeltaY;
    bool precise = event.hasPreciseScrollingDeltas ? true : false;
    bool ended = precise && (
        (event.phase == NSEventPhaseEnded && event.momentumPhase == NSEventPhaseNone) ||
        event.momentumPhase == NSEventPhaseEnded ||
        event.phase == NSEventPhaseCancelled ||
        event.momentumPhase == NSEventPhaseCancelled);
    if (precise) {
        dx /= 40.0f;
        dy /= 40.0f;
    }
    // Forward the trackpad's zero-delta preparation phase. The host can
    // retire an idle queue before the first movement without waking a view.
    if (dx == 0.0f && dy == 0.0f && !ended && (!precise || event.phase != NSEventPhaseMayBegin)) return;
    w->cb.on_scroll(w->cb.ctx, x, y, dx, dy, precise, ended);
}

- (void)keyDown:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    resumeIfUnlockedOnInteraction(w);

    NSEventModifierFlags mods = event.modifierFlags;
    bool shift = (mods & NSEventModifierFlagShift) != 0;
    bool raw_ctrl = (mods & NSEventModifierFlagControl) != 0;
    bool cmd = (mods & NSEventModifierFlagCommand) != 0;
    bool alt = (mods & NSEventModifierFlagOption) != 0;
    bool extended = false;
    uint32_t vk = macKeyCodeToVk(event.keyCode, &extended);

    if (cmd && !raw_ctrl && !alt && !shift) {
        // Cmd+W belongs to the focused browser tab when one is open.
        if (vk == 'Q') {
            w->close_requested = true;
            w->cb.on_close_requested(w->cb.ctx);
            kephal_macos_window_post_wake(w);
            return;
        }
        if (vk == 'H') {
            [NSApp hide:nil];
            return;
        }
    }

    if (self.markedText.length > 0 && !cmd && !raw_ctrl) {
        [self interpretKeyEvents:@[event]];
        return;
    }

    w->cb.on_key(w->cb.ctx, vk, (uint8_t)(event.keyCode & 0xFF), extended, event.isARepeat, shift, raw_ctrl, alt, cmd, true);

    if (!cmd && !raw_ctrl) {
        [self interpretKeyEvents:@[event]];
    }
}

- (void)keyUp:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    NSEventModifierFlags mods = event.modifierFlags;
    bool shift = (mods & NSEventModifierFlagShift) != 0;
    bool raw_ctrl = (mods & NSEventModifierFlagControl) != 0;
    bool cmd = (mods & NSEventModifierFlagCommand) != 0;
    bool alt = (mods & NSEventModifierFlagOption) != 0;
    bool extended = false;
    uint32_t vk = macKeyCodeToVk(event.keyCode, &extended);
    w->cb.on_key(w->cb.ctx, vk, (uint8_t)(event.keyCode & 0xFF), extended, false, shift, raw_ctrl, alt, cmd, false);
}

// NSTextInputClient
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    NSString *str = [string isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)string string] : (NSString *)string;
    bool was_marked = self.markedText.length > 0;
    [self.markedText setString:@""];
    self.markedSelectedRange = NSMakeRange(NSNotFound, 0);
    if (!str || str.length == 0) {
        if (was_marked) w->cb.on_ime_end(w->cb.ctx);
        return;
    }
    const char *utf8 = str.UTF8String;
    if (!utf8) return;
    size_t len = strlen(utf8);
    if (len == 1 && ((unsigned char)utf8[0] < 0x20 || (unsigned char)utf8[0] == 0x7F)) {
        if (was_marked) w->cb.on_ime_end(w->cb.ctx);
        return;
    }
    if (was_marked) {
        w->cb.on_ime_commit(w->cb.ctx, (const uint8_t *)utf8, len);
        w->cb.on_ime_end(w->cb.ctx);
    } else {
        w->cb.on_text(w->cb.ctx, (const uint8_t *)utf8, len);
    }
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    NSString *str = [string isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)string string] : (NSString *)string;
    if (!str || str.length == 0) {
        [self.markedText setString:@""];
        self.markedSelectedRange = NSMakeRange(NSNotFound, 0);
        w->cb.on_ime_end(w->cb.ctx);
        return;
    }
    [self.markedText setString:str];
    self.markedSelectedRange = selectedRange;
    const char *utf8 = str.UTF8String;
    size_t len = utf8 ? strlen(utf8) : 0;
    size_t caret = utf16OffsetToUtf8Bytes(str, selectedRange.location);
    w->cb.on_ime_composition(w->cb.ctx, (const uint8_t *)(utf8 ? utf8 : ""), len, caret);
}

- (void)unmarkText {
    KephalMacWindow *w = self.owner;
    bool had = self.markedText.length > 0;
    [self.markedText setString:@""];
    self.markedSelectedRange = NSMakeRange(NSNotFound, 0);
    if (had && w && !w->closed) {
        w->cb.on_ime_end(w->cb.ctx);
    }
}

- (NSRange)selectedRange { return NSMakeRange(0, 0); }
- (NSRange)markedRange {
    return self.markedText.length > 0 ? NSMakeRange(0, self.markedText.length) : NSMakeRange(NSNotFound, 0);
}
- (BOOL)hasMarkedText { return self.markedText.length > 0; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    (void)range;
    if (actualRange) *actualRange = NSMakeRange(NSNotFound, 0);
    return nil;
}
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSUInteger)characterIndexForPoint:(NSPoint)point { (void)point; return 0; }
- (void)doCommandBySelector:(SEL)selector { (void)selector; }

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    (void)range;
    if (actualRange) *actualRange = NSMakeRange(0, 0);
    KephalMacWindow *w = self.owner;
    if (!w || !w->window) return NSZeroRect;
    CGFloat scale = windowScale(w);
    NSRect local = w->has_ime_caret
        ? NSMakeRect(w->ime_caret_px.origin.x / scale, w->ime_caret_px.origin.y / scale, 1.0, w->ime_caret_px.size.height / scale)
        : NSMakeRect(20.0, 40.0, 1.0, 18.0);
    NSRect winRect = [self convertRect:local toView:nil];
    return [w->window convertRectToScreen:winRect];
}

// Drag & Drop
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    if ([pb canReadObjectForClasses:@[[NSURL class]] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]) {
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return NO;
    NSPasteboard *pb = [sender draggingPasteboard];
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (urls.count == 0) return NO;
    const char **paths = (const char **)calloc(urls.count, sizeof(const char *));
    if (!paths) return NO;
    size_t count = 0;
    for (NSURL *url in urls) {
        if (url.isFileURL && url.path.UTF8String) {
            paths[count++] = url.path.UTF8String;
        }
    }
    if (count > 0) w->cb.on_file_drop(w->cb.ctx, paths, count);
    free(paths);
    return count > 0;
}

@end

@interface KephalWindowDelegate : NSObject <NSWindowDelegate, NSApplicationDelegate>
@property (nonatomic, assign) KephalMacWindow *owner;
@end

@implementation KephalWindowDelegate

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        w->close_requested = true;
        w->cb.on_close_requested(w->cb.ctx);
        kephal_macos_window_post_wake(w);
    }
    return NO;
}

- (void)windowWillStartLiveResize:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    if (w->ready && !w->in_live_resize && !w->in_fullscreen_transition &&
        w->window && !w->window.isMiniaturized && !isWindowMaximizedOrFullscreen(w->window)) {
        NSRect f = w->window.frame;
        if (f.size.width >= 200.0 && f.size.height >= 200.0) {
            w->normal_frame = f;
            w->has_normal_frame = true;
        }
    }
    w->in_live_resize = true;
}

- (void)windowDidResize:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    positionTrafficLights(w);
    recordNormalFrameIfStable(w);
    presentSynchronouslyForResize(w);
}

- (void)windowDidEndLiveResize:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    w->in_live_resize = false;
    CGSize previous = w->content_pixels;
    syncContentLayer(w);
    if (!CGSizeEqualToSize(previous, w->content_pixels)) {
        atomic_store(&w->surface_invalidated, true);
    }
    positionTrafficLights(w);
    recordNormalFrameIfStable(w);
    presentSynchronouslyForResize(w);
    w->cb.on_wake(w->cb.ctx);
}

- (void)windowDidMove:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed || !w->ready) return;
    recordNormalFrameIfStable(w);
    if (w->cb.on_move) w->cb.on_move(w->cb.ctx);
    if (!w->in_pump) kephal_macos_window_post_wake(w);
}

- (void)windowWillEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        recordNormalFrameIfStable(w);
        w->in_fullscreen_transition = true;
        syncContentLayer(w);
    }
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        w->in_fullscreen_transition = false;
        positionTrafficLights(w);
        recordNormalFrameIfStable(w);
        presentSynchronouslyForResize(w);
        w->cb.on_wake(w->cb.ctx);
    }
}

- (void)windowWillExitFullScreen:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        w->in_fullscreen_transition = true;
        syncContentLayer(w);
    }
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        w->in_fullscreen_transition = false;
        presentSynchronouslyForResize(w);
        w->cb.on_wake(w->cb.ctx);
    }
}

- (void)windowDidChangeBackingProperties:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    // Rebuild the retained layers on the main loop after the scale change.
    atomic_store(&w->surface_invalidated, true);
    syncContentLayer(w);
    positionTrafficLights(w);
    recordNormalFrameIfStable(w);
    syncVisibilityActivity(w);
    notifyDpiIfChanged(w);
    uint32_t pw = (uint32_t)w->content_pixels.width;
    uint32_t ph = (uint32_t)w->content_pixels.height;
    if (w->ready && w->cb.on_resize) w->cb.on_resize(w->cb.ctx, pw, ph);
    if (!w->in_pump) kephal_macos_window_post_wake(w);
}

- (void)windowDidChangeScreen:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    requestDisplayCheck(w);
    syncContentLayer(w);
    positionTrafficLights(w);
    syncVisibilityActivity(w);
    if (w->ready) {
        recordNormalFrameIfStable(w);
        notifyDpiIfChanged(w);
        if (w->cb.on_move) w->cb.on_move(w->cb.ctx);
    }
}

- (void)windowDidChangeScreenProfile:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    atomic_store(&w->surface_invalidated, true);
    syncContentLayer(w);
    if (!w->in_pump) kephal_macos_window_post_wake(w);
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        resumeIfUnlockedOnInteraction(w);
        positionTrafficLights(w);
        w->cb.on_focus_change(w->cb.ctx, true);
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        w->titlebar_capture = TitlebarUncaptured;
        if (!w->suspended) w->next_display_check_ns = 0;
        positionTrafficLights(w);
        w->cb.on_focus_change(w->cb.ctx, false);
    }
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        resumeIfUnlockedOnInteraction(w);
    }
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        // Avoid calling CGSessionCopyCurrentDictionary() synchronously inside
        // SkyLight's datagram dispatch callback; force a fresh poll on the next
        // main-loop pump instead.
        if (!w->suspended) w->next_display_check_ns = 0;
        syncVisibilityActivity(w);
        kephal_macos_window_post_wake(w);
    }
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        syncVisibilityActivity(w);
        kephal_macos_window_post_wake(w);
    }
}

- (void)applicationDidChangeScreenParameters:(NSNotification *)notification {
    [self windowDidChangeScreen:notification];
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        atomic_store(&w->surface_invalidated, true);
        syncVisibilityActivity(w);
        w->cb.on_wake(w->cb.ctx);
    }
}

- (void)windowDidExpose:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        resumeIfUnlockedOnInteraction(w);
        syncVisibilityActivity(w);
        w->cb.on_wake(w->cb.ctx);
    }
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        w->close_requested = true;
        w->cb.on_close_requested(w->cb.ctx);
        // kAEQuitApplication (Dock Right-Click -> Quit) is delivered via the RunLoop inside
        // nextEventMatchingMask:untilDate:distantFuture:, NOT as an NSEvent. Post an immediate
        // wake event at the front of the queue so the idle wait loop returns right away without
        // requiring the user to click the app window first.
        @autoreleasepool {
            NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                             location:NSZeroPoint
                                        modifierFlags:0
                                            timestamp:0
                                         windowNumber:0
                                              context:nil
                                              subtype:KEPHAL_WAKE_SUBTYPE
                                                data1:0
                                                data2:0];
            if (ev) [NSApp postEvent:ev atStart:YES];
        }
    }
    return NSTerminateCancel;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed && w->window) {
        if (w->window.isMiniaturized) [w->window deminiaturize:nil];
        [w->window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
    }
    return YES;
}

@end

static void kephal_macos_attach_notification_delegate(void);

static void ensureAppInitialized(bool smoke) {
    static bool initialized = false;
    [NSApplication sharedApplication];
    if (!initialized) {
        if (!smoke) kephal_macos_attach_notification_delegate();
        [NSApp setActivationPolicy:smoke ? NSApplicationActivationPolicyAccessory : NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];
        initialized = true;
    } else if (!smoke) {
        kephal_macos_attach_notification_delegate();
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    }
}

void kephal_macos_window_post_wake(KephalMacWindow *w) {
    if (!w || w->closed) return;
    @autoreleasepool {
        NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                         location:NSZeroPoint
                                    modifierFlags:0
                                        timestamp:0
                                     windowNumber:0
                                          context:nil
                                          subtype:KEPHAL_WAKE_SUBTYPE
                                            data1:0
                                            data2:0];
        if (ev) [NSApp postEvent:ev atStart:NO];
    }
}

KephalMacWindow *kephal_macos_window_open_ex(const KephalMacCallbacks *cb, bool smoke,
                                             uint32_t init_w_px, uint32_t init_h_px,
                                             bool has_pos, int32_t init_x_px, int32_t init_y_px,
                                             uint32_t saved_dpi, bool maximized, int8_t bg_dark,
                                             uint32_t *out_dpi, uint32_t *out_hz) {
    @autoreleasepool {
        ensureAppInitialized(smoke || KEPHAL_MEMORY_SCROLL);
        KephalMacWindow *w = (KephalMacWindow *)calloc(1, sizeof(KephalMacWindow));
        if (!w) return NULL;
        w->cb = *cb;
        w->window_id = g_next_window_id++;

        NSScreen *primaryScreen = NSScreen.screens.count > 0 ? NSScreen.screens.firstObject : NSScreen.mainScreen;
        // The smoke window has no saved location. NSScreen.mainScreen can
        // follow the focused app onto a secondary, lower-refresh display.
        NSScreen *targetScreen = smoke ? primaryScreen : (NSScreen.mainScreen ?: primaryScreen);
        CGFloat scale = (targetScreen && targetScreen.backingScaleFactor > 0.0) ? targetScreen.backingScaleFactor : 2.0;
        CGFloat savedScale = saved_dpi >= 48 ? ((CGFloat)saved_dpi / 96.0) : 0.0;
        bool validPos = false;
        NSRect restoredNormalFrame = NSZeroRect;
        bool hasRestoredNormal = false;

        if (has_pos && NSScreen.screens.count > 0) {
            // Find the screen with the largest intersection with the saved window rect.
            // Never inflate screen frames across display boundaries so adjacent displays
            // cannot hijack each other's saved coordinates.
            CGFloat bestScore = 0.0;
            NSScreen *bestScreen = nil;
            NSRect bestRect = NSZeroRect;
            CGFloat bestScale = scale;

            if (savedScale > 0.0) {
                CGFloat cw = init_w_px > 0 ? (smoke ? (CGFloat)init_w_px / savedScale : fmax(740.0, (CGFloat)init_w_px / savedScale)) : (smoke ? 800.0 : 1200.0);
                CGFloat ch = init_h_px > 0 ? (smoke ? (CGFloat)init_h_px / savedScale : fmax(560.0, (CGFloat)init_h_px / savedScale)) : (smoke ? 570.0 : 800.0);
                NSRect cand = NSMakeRect((CGFloat)init_x_px / savedScale, (CGFloat)init_y_px / savedScale, cw, ch);
                for (NSScreen *scr in NSScreen.screens) {
                    NSRect inter = NSIntersectionRect(cand, scr.visibleFrame);
                    if (NSIsEmptyRect(inter)) inter = NSIntersectionRect(cand, scr.frame);
                    CGFloat area = NSIsEmptyRect(inter) ? 0.0 : (inter.size.width * inter.size.height);
                    if (area > bestScore) {
                        bestScore = area;
                        bestScreen = scr;
                        bestRect = cand;
                        bestScale = savedScale;
                    }
                }
            } else {
                for (NSScreen *scr in NSScreen.screens) {
                    CGFloat s = scr.backingScaleFactor > 0.0 ? scr.backingScaleFactor : scale;
                    CGFloat cw = init_w_px > 0 ? (smoke ? (CGFloat)init_w_px / s : fmax(740.0, (CGFloat)init_w_px / s)) : (smoke ? 800.0 : 1200.0);
                    CGFloat ch = init_h_px > 0 ? (smoke ? (CGFloat)init_h_px / s : fmax(560.0, (CGFloat)init_h_px / s)) : (smoke ? 570.0 : 800.0);
                    NSRect cand = NSMakeRect((CGFloat)init_x_px / s, (CGFloat)init_y_px / s, cw, ch);
                    NSRect inter = NSIntersectionRect(cand, scr.visibleFrame);
                    if (NSIsEmptyRect(inter)) inter = NSIntersectionRect(cand, scr.frame);
                    CGFloat area = NSIsEmptyRect(inter) ? 0.0 : (inter.size.width * inter.size.height);
                    if (area > 0.0 && NSPointInRect(cand.origin, scr.frame)) {
                        area *= 1.5;
                    }
                    if (area > bestScore) {
                        bestScore = area;
                        bestScreen = scr;
                        bestRect = cand;
                        bestScale = s;
                    }
                }
            }

            if (bestScreen && bestScore >= 64.0 * 64.0) {
                targetScreen = bestScreen;
                scale = bestScale;
                restoredNormalFrame = bestRect;
                validPos = true;
                hasRestoredNormal = (init_w_px > 0 && init_h_px > 0);
            }
        }

        NSRect normalFrame;
        if (validPos) {
            normalFrame = restoredNormalFrame;
            if (!hasRestoredNormal) {
                CGFloat initW = smoke ? 800.0 : 1600.0;
                CGFloat initH = smoke ? 570.0 : 1020.0;
                if (!smoke && targetScreen) {
                    NSRect vis = targetScreen.visibleFrame;
                    if (vis.size.width > 0 && vis.size.height > 0) {
                        initW = fmax(740.0, fmin(initW, floor(vis.size.width * 0.92)));
                        initH = fmax(560.0, fmin(initH, floor(vis.size.height * 0.90)));
                    }
                }
                normalFrame.size.width = initW;
                normalFrame.size.height = initH;
            }
            if (!smoke && targetScreen) {
                NSRect vis = targetScreen.visibleFrame;
                if (vis.size.width > 0 && vis.size.height > 0) {
                    if (normalFrame.size.width > vis.size.width) normalFrame.size.width = fmax(740.0, vis.size.width);
                    if (normalFrame.size.height > vis.size.height) normalFrame.size.height = fmax(560.0, vis.size.height);
                    CGFloat maxTop = NSMaxY(vis);
                    CGFloat minTop = NSMinY(vis) + 64.0;
                    if (NSMaxY(normalFrame) > maxTop) normalFrame.origin.y -= (NSMaxY(normalFrame) - maxTop);
                    if (NSMaxY(normalFrame) < minTop) normalFrame.origin.y = minTop - normalFrame.size.height;
                    CGFloat minVisW = fmin(normalFrame.size.width, 160.0);
                    if (NSMaxX(normalFrame) < NSMinX(vis) + minVisW) normalFrame.origin.x = NSMinX(vis) + minVisW - normalFrame.size.width;
                    if (NSMinX(normalFrame) > NSMaxX(vis) - minVisW) normalFrame.origin.x = NSMaxX(vis) - minVisW;
                }
            }
        } else {
            CGFloat sizeScale = savedScale > 0.0 ? savedScale : scale;
            CGFloat initW = smoke ? 800.0 : 1600.0;
            CGFloat initH = smoke ? 570.0 : 1020.0;
            if (init_w_px > 0 && init_h_px > 0) {
                initW = smoke ? (CGFloat)init_w_px / sizeScale : fmax(740.0, (CGFloat)init_w_px / sizeScale);
                initH = smoke ? (CGFloat)init_h_px / sizeScale : fmax(560.0, (CGFloat)init_h_px / sizeScale);
                if (!smoke && targetScreen) {
                    NSRect vis = targetScreen.visibleFrame;
                    if (vis.size.width > 0 && vis.size.height > 0) {
                        initW = fmax(740.0, fmin(initW, vis.size.width));
                        initH = fmax(560.0, fmin(initH, vis.size.height));
                    }
                }
                hasRestoredNormal = true;
            } else if (!smoke && targetScreen) {
                NSRect vis = targetScreen.visibleFrame;
                if (vis.size.width > 0 && vis.size.height > 0) {
                    initW = fmax(740.0, fmin(initW, floor(vis.size.width * 0.92)));
                    initH = fmax(560.0, fmin(initH, floor(vis.size.height * 0.90)));
                }
            }
            if (targetScreen && targetScreen.visibleFrame.size.width > 0 && targetScreen.visibleFrame.size.height > 0) {
                NSRect vis = targetScreen.visibleFrame;
                normalFrame = NSMakeRect(
                    floor(vis.origin.x + (vis.size.width - initW) * 0.5),
                    floor(vis.origin.y + (vis.size.height - initH) * 0.5),
                    initW,
                    initH);
            } else {
                normalFrame = NSMakeRect(0, 0, initW, initH);
            }
        }

        NSRect frame;
        bool positioned = false;
        if (maximized && !smoke && targetScreen) {
            // Open directly at the screen's visibleFrame instead of calling [win zoom:nil]
            // after orderFront (which runs a synchronous ~320ms AppKit zoom animation).
            frame = targetScreen.visibleFrame;
            positioned = true;
        } else {
            frame = normalFrame;
            positioned = validPos || (smoke && targetScreen != nil);
        }
        NSWindowStyleMask style = NSWindowStyleMaskTitled |
                                  NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable |
                                  NSWindowStyleMaskResizable |
                                  NSWindowStyleMaskFullSizeContentView;
        KephalNSWindow *win = [[KephalNSWindow alloc] initWithContentRect:frame
                                                                styleMask:style
                                                                  backing:NSBackingStoreBuffered
                                                                    defer:NO];
        if (!win) {
            free(w);
            return NULL;
        }
        win.restorable = NO;
        if (positioned) {
            // Bypass AppKit's automatic Stage Manager / screen-edge constraint during
            // initial placement so restored saved/maximized frames open at the exact
            // persisted coordinates instead of shifting or shrinking on every cold start.
            win.allowUnconstrainedFrame = YES;
        }
        win.title = @"Kephal";
        if (bg_dark > 0) {
            win.backgroundColor = [NSColor colorWithSRGBRed:0x14 / 255.0 green:0x15 / 255.0 blue:0x17 / 255.0 alpha:1.0];
        } else if (bg_dark == 0) {
            win.backgroundColor = [NSColor colorWithSRGBRed:0xF8 / 255.0 green:0xF6 / 255.0 blue:0xF2 / 255.0 alpha:1.0];
        } else {
            win.backgroundColor = [NSColor windowBackgroundColor];
        }
        win.titlebarAppearsTransparent = YES;
        win.titleVisibility = NSWindowTitleHidden;
        win.releasedWhenClosed = NO;
        win.acceptsMouseMovedEvents = YES;
        win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;

        // Attach an empty unified toolbar so AppKit gives NSTitlebarContainerView
        // a 52pt band that cleanly houses traffic lights centered at y=30pt.
        NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"KephalTitlebarToolbar"];
        win.toolbar = toolbar;
        if (@available(macOS 11.0, *)) {
            win.toolbarStyle = NSWindowToolbarStyleUnified;
            win.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
        }

        KephalContentView *view = [[KephalContentView alloc] initWithFrame:win.contentView.bounds owner:w];
        view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        win.contentView = view;

        KephalWindowDelegate *delegate = [[KephalWindowDelegate alloc] init];
        delegate.owner = w;
        win.delegate = delegate;
        NSApp.delegate = delegate;

        w->window = win;
        w->view = view;
        w->delegate = delegate;
        w->root_layer = view.layer;
        w->refresh_hz = screenRefreshHz(win.screen ? win.screen : targetScreen);
        applyWindowBackground(w, bg_dark);
        positionTrafficLights(w);
        syncContentLayer(w);

        __weak KephalWindowDelegate *weakDel = delegate;
        NSDistributedNotificationCenter *distCenter = [NSDistributedNotificationCenter defaultCenter];
        NSNotificationCenter *wsCenter = [[NSWorkspace sharedWorkspace] notificationCenter];
        w->appearance_observer = [distCenter
            addObserverForName:@"AppleInterfaceThemeChangedNotification"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            del.owner->appearance_changed = true;
                            kephal_macos_window_post_wake(del.owner);
                        }
                    }];
        w->accessibility_observer = [wsCenter
            addObserverForName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            del.owner->appearance_changed = true;
                            kephal_macos_window_post_wake(del.owner);
                        }
                    }];
        w->lock_observer = [distCenter
            addObserverForName:@"com.apple.screenIsLocked"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            suspendForSleep(del.owner);
                        }
                    }];
        w->unlock_observer = [distCenter
            addObserverForName:@"com.apple.screenIsUnlocked"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            requestDisplayCheck(del.owner);
                        }
                    }];
        w->ws_session_resign_observer = [wsCenter
            addObserverForName:NSWorkspaceSessionDidResignActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            suspendForSleep(del.owner);
                        }
                    }];
        w->ws_session_active_observer = [wsCenter
            addObserverForName:NSWorkspaceSessionDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            requestDisplayCheck(del.owner);
                        }
                    }];
        w->ws_screens_sleep_observer = [wsCenter
            addObserverForName:NSWorkspaceScreensDidSleepNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            suspendForSleep(del.owner);
                        }
                    }];
        w->ws_screens_wake_observer = [wsCenter
            addObserverForName:NSWorkspaceScreensDidWakeNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            requestDisplayCheck(del.owner);
                        }
                    }];
        w->ws_will_sleep_observer = [wsCenter
            addObserverForName:NSWorkspaceWillSleepNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            suspendForSleep(del.owner);
                        }
                    }];
        w->ws_did_wake_observer = [wsCenter
            addObserverForName:NSWorkspaceDidWakeNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        KephalWindowDelegate *del = weakDel;
                        if (del && del.owner && !del.owner->closed) {
                            requestDisplayCheck(del.owner);
                        }
                    }];
        if (@available(macOS 12.0, *)) {
            atomic_store(&w->low_power_mode, [NSProcessInfo processInfo].lowPowerModeEnabled);
            w->power_state_observer = [[NSNotificationCenter defaultCenter]
                addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                            (void)note;
                            KephalWindowDelegate *del = weakDel;
                            if (del && del.owner && !del.owner->closed) {
                                atomic_store(&del.owner->low_power_mode, [NSProcessInfo processInfo].lowPowerModeEnabled);
                                kephal_macos_window_post_wake(del.owner);
                            }
                        }];
        }

        if (positioned) {
            [win setFrame:frame display:NO animate:NO];
        } else {
            [win center];
        }
        if (smoke || KEPHAL_MEMORY_SCROLL) {
            win.ignoresMouseEvents = YES;
            if (KEPHAL_MEMORY_SCROLL) [win orderBack:nil];
            else [win orderFrontRegardless];
        } else {
            [win makeKeyAndOrderFront:nil];
            [NSApp activateIgnoringOtherApps:YES];
        }
        if (positioned) {
            if (!NSEqualRects(win.frame, frame)) {
                [win setFrame:frame display:YES animate:NO];
            }
            win.allowUnconstrainedFrame = NO;
        }
        if (maximized && !smoke && targetScreen && hasRestoredNormal) {
            NSRect vis = targetScreen.visibleFrame;
            if (fabs(normalFrame.size.width - vis.size.width) > 24.0 ||
                fabs(normalFrame.size.height - vis.size.height) > 24.0) {
                win.restoreFrame = normalFrame;
                win.hasRestoreFrame = YES;
            }
        }
        if (!smoke) setWindowMinimum(win);
        w->normal_frame = (maximized && hasRestoredNormal) ? normalFrame : win.frame;
        w->has_normal_frame = (w->normal_frame.size.width >= 200.0 && w->normal_frame.size.height >= 200.0);
        [win makeFirstResponder:view];
        positionTrafficLights(w);
        syncContentLayer(w);
        w->notified_dpi = w->dpi;
        syncVisibilityActivity(w);
        w->ready = true;

        if (out_dpi) *out_dpi = w->dpi;
        if (out_hz) *out_hz = w->refresh_hz;
        return w;
    }
}

KephalMacWindow *kephal_macos_window_open(const KephalMacCallbacks *cb, bool smoke, uint32_t *out_dpi, uint32_t *out_hz) {
    return kephal_macos_window_open_ex(cb, smoke, 0, 0, false, 0, 0, 0, false, -1, out_dpi, out_hz);
}

void kephal_macos_window_close(KephalMacWindow *w) {
    if (!w) return;
    @autoreleasepool {
        w->closed = true;
        [w->video_window close];
        w->video_window = nil;
        invalidateDisplayLink(w);
        if (g_notify_window == w) g_notify_window = NULL;
        if (w->wake_timer) {
            dispatch_source_cancel(w->wake_timer);
            w->wake_timer = nil;
        }
        w->timer_deadline_ns = 0;
        if (w->visible_activity) {
            [[NSProcessInfo processInfo] endActivity:w->visible_activity];
            w->visible_activity = nil;
        }
        NSDistributedNotificationCenter *distCenter = [NSDistributedNotificationCenter defaultCenter];
        NSNotificationCenter *wsCenter = [[NSWorkspace sharedWorkspace] notificationCenter];
        if (w->accessibility_observer) {
            [wsCenter removeObserver:w->accessibility_observer];
            w->accessibility_observer = nil;
        }
        if (w->appearance_observer) {
            [distCenter removeObserver:w->appearance_observer];
            w->appearance_observer = nil;
        }
        if (w->lock_observer) {
            [distCenter removeObserver:w->lock_observer];
            w->lock_observer = nil;
        }
        if (w->unlock_observer) {
            [distCenter removeObserver:w->unlock_observer];
            w->unlock_observer = nil;
        }
        if (w->ws_session_resign_observer) {
            [wsCenter removeObserver:w->ws_session_resign_observer];
            w->ws_session_resign_observer = nil;
        }
        if (w->ws_session_active_observer) {
            [wsCenter removeObserver:w->ws_session_active_observer];
            w->ws_session_active_observer = nil;
        }
        if (w->ws_screens_sleep_observer) {
            [wsCenter removeObserver:w->ws_screens_sleep_observer];
            w->ws_screens_sleep_observer = nil;
        }
        if (w->ws_screens_wake_observer) {
            [wsCenter removeObserver:w->ws_screens_wake_observer];
            w->ws_screens_wake_observer = nil;
        }
        if (w->ws_will_sleep_observer) {
            [wsCenter removeObserver:w->ws_will_sleep_observer];
            w->ws_will_sleep_observer = nil;
        }
        if (w->ws_did_wake_observer) {
            [wsCenter removeObserver:w->ws_did_wake_observer];
            w->ws_did_wake_observer = nil;
        }
        if (w->power_state_observer) {
            [[NSNotificationCenter defaultCenter] removeObserver:w->power_state_observer];
            w->power_state_observer = nil;
        }
        if (w->window) {
            w->delegate.owner = NULL;
            w->window.delegate = nil;
            if (NSApp.delegate == w->delegate) NSApp.delegate = nil;
            w->view.owner = NULL;
            [w->window orderOut:nil];
            [w->window close];
            w->window = nil;
        }
        w->view = nil;
        w->delegate = nil;
        w->root_layer = nil;
        free(w);
    }
}

void *kephal_macos_window_layer(const KephalMacWindow *w) {
    if (!w || !w->root_layer) return NULL;
    return (__bridge void *)w->root_layer;
}

void kephal_macos_window_size(const KephalMacWindow *w, uint32_t *out_w, uint32_t *out_h) {
    if (!w || !w->view) {
        if (out_w) *out_w = 0;
        if (out_h) *out_h = 0;
        return;
    }
    syncContentGeometry((KephalMacWindow *)w);
    if (w->root_layer) {
        if (out_w) *out_w = (uint32_t)w->content_pixels.width;
        if (out_h) *out_h = (uint32_t)w->content_pixels.height;
        return;
    }
    CGFloat scale = windowScale((KephalMacWindow *)w);
    NSRect b = w->view.bounds;
    if (out_w) *out_w = (uint32_t)llround(fmax(0.0, b.size.width * scale));
    if (out_h) *out_h = (uint32_t)llround(fmax(0.0, b.size.height * scale));
}

bool kephal_macos_window_in_live_resize(const KephalMacWindow *w) {
    return w && (w->in_live_resize || w->in_fullscreen_transition || (w->window && w->window.inLiveResize));
}

void kephal_macos_window_set_background_dark(KephalMacWindow *w, bool dark) {
    if (!w || w->closed) return;
    int8_t want = dark ? 1 : 0;
    if (w->bg_dark == want) return;
    @autoreleasepool {
        applyWindowBackground(w, want);
    }
}

void kephal_macos_window_set_app_icon(KephalMacWindow *w, const uint8_t *rgba, uint32_t width, uint32_t height) {
    if (!w || w->closed || !rgba || width == 0 || height == 0) return;
    @autoreleasepool {
        size_t byte_len = (size_t)width * (size_t)height * 4;
        NSData *copy = [NSData dataWithBytes:rgba length:byte_len];
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)copy);
        if (!provider) return;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!cs) cs = CGColorSpaceCreateDeviceRGB();
        CGImageRef cg = CGImageCreate(
            width,
            height,
            8,
            32,
            (size_t)width * 4,
            cs,
            kCGBitmapByteOrderDefault | kCGImageAlphaPremultipliedLast,
            provider,
            NULL,
            true,
            kCGRenderingIntentDefault);
        CGColorSpaceRelease(cs);
        CGDataProviderRelease(provider);
        if (!cg) return;
        NSImage *img = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize((CGFloat)width, (CGFloat)height)];
        CGImageRelease(cg);
        if (img) [NSApp setApplicationIconImage:img];
    }
}

void kephal_macos_window_resize(KephalMacWindow *w, uint32_t width_px, uint32_t height_px) {
    if (!w || !w->window) return;
    @autoreleasepool {
        CGFloat scale = windowScale(w);
        NSSize content = NSMakeSize((CGFloat)width_px / scale, (CGFloat)height_px / scale);
        [w->window setContentSize:content];
        syncContentLayer(w);
        recordNormalFrameIfStable(w);
    }
}

void kephal_macos_window_caption(KephalMacWindow *w, uint8_t action) {
    if (!w || !w->window) return;
    @autoreleasepool {
        if (action == 0) {
            [w->window miniaturize:nil];
        } else if (action == 1) {
            [w->window zoom:nil];
        } else {
            w->cb.on_close_requested(w->cb.ctx);
        }
    }
}

void kephal_macos_window_bring_to_front(KephalMacWindow *w) {
    if (!w || w->closed || !w->window) return;
    @autoreleasepool {
        resumeIfUnlockedOnInteraction(w);
        [NSApp unhide:nil];
        [NSApp activateIgnoringOtherApps:YES];
        if (w->window.isMiniaturized) [w->window deminiaturize:nil];
        [w->window makeKeyAndOrderFront:nil];
    }
}

bool kephal_macos_window_drawable(const KephalMacWindow *w) {
    if (isWindowSuspended(w) || !w->window || w->screen_change_pending) return false;
    return windowExposed(w);
}

bool kephal_macos_window_has_surface_invalidated(const KephalMacWindow *w) {
    if (!w) return false;
    return atomic_load(&w->surface_invalidated);
}

bool kephal_macos_window_take_surface_invalidated(KephalMacWindow *w) {
    if (!w) return false;
    return atomic_exchange(&w->surface_invalidated, false);
}

void kephal_macos_test_post_workspace_notification(uint8_t kind) {
    @autoreleasepool {
        if (kind == 6) {
            [[NSNotificationCenter defaultCenter] postNotificationName:NSApplicationDidChangeScreenParametersNotification object:NSApp];
            return;
        }
        NSNotificationName name = nil;
        switch (kind) {
            case 0: name = NSWorkspaceSessionDidResignActiveNotification; break;
            case 1: name = NSWorkspaceSessionDidBecomeActiveNotification; break;
            case 2: name = NSWorkspaceScreensDidSleepNotification; break;
            case 3: name = NSWorkspaceScreensDidWakeNotification; break;
            case 4: name = NSWorkspaceWillSleepNotification; break;
            case 5: name = NSWorkspaceDidWakeNotification; break;
            default: return;
        }
        [[[NSWorkspace sharedWorkspace] notificationCenter] postNotificationName:name object:[NSWorkspace sharedWorkspace]];
    }
}

bool kephal_macos_window_focused(const KephalMacWindow *w) {
    return w && w->window.isKeyWindow;
}

uint8_t kephal_macos_accessibility_flags(void) {
    @autoreleasepool {
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        return (ws.accessibilityDisplayShouldReduceMotion ? 1 : 0) |
               (ws.accessibilityDisplayShouldReduceTransparency ? 2 : 0) |
               (ws.accessibilityDisplayShouldIncreaseContrast ? 4 : 0);
    }
}

bool kephal_macos_window_take_appearance_changed(KephalMacWindow *w) {
    if (!w) return false;
    bool changed = w->appearance_changed;
    w->appearance_changed = false;
    return changed;
}

bool kephal_macos_window_is_minimized(const KephalMacWindow *w) {
    if (!w || !w->window) return false;
    return w->window.isMiniaturized;
}

bool kephal_macos_window_is_maximized(const KephalMacWindow *w) {
    if (!w || !w->window) return false;
    return w->window.isZoomed || ((w->window.styleMask & NSWindowStyleMaskFullScreen) != 0);
}

bool kephal_macos_window_is_fullscreen(const KephalMacWindow *w) {
    if (!w || !w->window) return false;
    return (w->window.styleMask & NSWindowStyleMaskFullScreen) != 0;
}

bool kephal_macos_window_bounds(const KephalMacWindow *w, int32_t *ox, int32_t *oy, int32_t *ow, int32_t *oh) {
    if (!w || !w->window) return false;
    NSWindow *win = w->window;
    CGFloat scale = windowScale((KephalMacWindow *)w);
    NSRect frame = win.frame;
    if (isWindowMaximizedOrFullscreen(win)) {
        NSScreen *cur = win.screen ? win.screen : NSScreen.mainScreen;
        if (w->has_normal_frame && w->normal_frame.size.width > 0 && w->normal_frame.size.height > 0 &&
            (!cur || rectIntersectsScreen(w->normal_frame, cur))) {
            frame = w->normal_frame;
        } else if (cur) {
            NSRect vis = cur.visibleFrame;
            CGFloat nw = (w->has_normal_frame && w->normal_frame.size.width >= 740.0)
                ? fmin(w->normal_frame.size.width, vis.size.width)
                : fmax(740.0, fmin(1600.0, floor(vis.size.width * 0.92)));
            CGFloat nh = (w->has_normal_frame && w->normal_frame.size.height >= 560.0)
                ? fmin(w->normal_frame.size.height, vis.size.height)
                : fmax(560.0, fmin(1020.0, floor(vis.size.height * 0.90)));
            CGFloat nx = floor(vis.origin.x + (vis.size.width - nw) * 0.5);
            CGFloat ny = floor(vis.origin.y + (vis.size.height - nh) * 0.5);
            frame = NSMakeRect(nx, ny, nw, nh);
        }
    }
    if (frame.size.width <= 0 || frame.size.height <= 0) return false;
    if (ox) *ox = (int32_t)llround(frame.origin.x * scale);
    if (oy) *oy = (int32_t)llround(frame.origin.y * scale);
    if (ow) *ow = (int32_t)llround(frame.size.width * scale);
    if (oh) *oh = (int32_t)llround(frame.size.height * scale);
    return true;
}

void kephal_macos_window_set_position(KephalMacWindow *w, int32_t x_px, int32_t y_px) {
    if (!w || !w->window) return;
    @autoreleasepool {
        CGFloat scale = windowScale(w);
        NSPoint pt = NSMakePoint((CGFloat)x_px / scale, (CGFloat)y_px / scale);
        NSRect cand = NSMakeRect(pt.x, pt.y, w->window.frame.size.width, w->window.frame.size.height);
        bool on_screen = false;
        for (NSScreen *scr in NSScreen.screens) {
            if (!NSIsEmptyRect(NSIntersectionRect(cand, scr.frame))) {
                on_screen = true;
                break;
            }
        }
        if (on_screen) {
            w->window.allowUnconstrainedFrame = YES;
            [w->window setFrameOrigin:pt];
            w->window.allowUnconstrainedFrame = NO;
            recordNormalFrameIfStable(w);
        }
    }
}

uint32_t kephal_macos_window_refresh_hz(const KephalMacWindow *w) {
    if (!w || !w->window) return 60;
    return w->refresh_hz;
}

uint32_t kephal_macos_window_dpi(const KephalMacWindow *w) {
    return w ? w->dpi : 96;
}

void kephal_macos_window_set_cursor(KephalMacWindow *w, uint8_t shape) {
    (void)w;
    @autoreleasepool {
        NSCursor *cursor = nil;
        switch (shape) {
            case 1: cursor = [NSCursor pointingHandCursor]; break;
            case 2: cursor = [NSCursor IBeamCursor]; break;
            case 3: cursor = [NSCursor resizeUpDownCursor]; break;
            case 4: cursor = [NSCursor resizeLeftRightCursor]; break;
            case 5:
            case 6: cursor = [NSCursor crosshairCursor]; break;
            default: cursor = [NSCursor arrowCursor]; break;
        }
        [cursor set];
    }
}

void kephal_macos_window_set_ime_caret(KephalMacWindow *w, int32_t x, int32_t y, int32_t h) {
    if (!w) return;
    w->ime_caret_px = NSMakeRect((CGFloat)x, (CGFloat)y, 1.0, (CGFloat)(h > 0 ? h : 18));
    w->has_ime_caret = true;
}

// The unified toolbar can start a window drag before mouseDown: reaches
// the content view. Capture controls at the initial press, including drags
// outside their bounds. A repeated click must not activate the control twice.
static bool dispatchTitlebarMouse(KephalMacWindow *w, NSEvent *event) {
    if (!w->cb.titlebar_control_click || event.window != w->window) return false;
    switch (event.type) {
        case NSEventTypeLeftMouseDown: {
            NSPoint p = [w->view convertPoint:event.locationInWindow fromView:nil];
            bool repeated = event.clickCount > 1;
            w->titlebar_capture = TitlebarUncaptured;
            if (!w->cb.titlebar_control_click(w->cb.ctx, p.x, p.y, repeated)) return false;
            w->titlebar_capture = repeated ? TitlebarIgnoreRepeat : TitlebarControl;
            if (!repeated) [w->view mouseDown:event];
            return true;
        }
        case NSEventTypeLeftMouseDragged:
            if (w->titlebar_capture == TitlebarControl) [w->view mouseDragged:event];
            return w->titlebar_capture != TitlebarUncaptured;
        case NSEventTypeLeftMouseUp:
            if (w->titlebar_capture == TitlebarUncaptured) return false;
            if (w->titlebar_capture == TitlebarControl) [w->view mouseUp:event];
            w->titlebar_capture = TitlebarUncaptured;
            return true;
        default:
            return false;
    }
}

void kephal_macos_window_pump(KephalMacWindow *w) {
    if (!w || w->closed) return;
    w->in_pump = true;
    @autoreleasepool {
        // Drain pending main-queue notification blocks (NSWorkspace / Distributed / Low Power Mode)
        // before polling NSEvents so state changes posted via NSOperationQueue.mainQueue take effect promptly.
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);
        if (w->timer_deadline_ns != 0 && (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= w->timer_deadline_ns) {
            w->timer_deadline_ns = 0;
            w->timer_fired = true;
            w->cb.on_wake(w->cb.ctx);
        }
        for (;;) {
            NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                             untilDate:[NSDate distantPast]
                                                inMode:NSDefaultRunLoopMode
                                               dequeue:YES];
            if (!ev) break;
            if (ev.type == NSEventTypeApplicationDefined && ev.subtype == KEPHAL_WAKE_SUBTYPE) {
                w->cb.on_wake(w->cb.ctx);
                continue;
            }
            if (ev.type == NSEventTypeApplicationDefined && ev.subtype == KEPHAL_VSYNC_SUBTYPE) {
                continue;
            }
            if (ev.type == NSEventTypeApplicationDefined && ev.subtype == KEPHAL_TIMER_SUBTYPE) {
                if (ev.data1 == w->window_id) {
                    if (w->timer_deadline_ns != 0 && (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= w->timer_deadline_ns) {
                        w->timer_deadline_ns = 0;
                        w->timer_fired = true;
                        w->cb.on_wake(w->cb.ctx);
                    }
                }
                continue;
            }
            if (!dispatchTitlebarMouse(w, ev)) [NSApp sendEvent:ev];
            if (w->closed || w->close_requested) {
                w->in_pump = false;
                return;
            }
        }
        [NSApp updateWindows];
        if (!w->closed && !w->close_requested) reconcileDisplayState(w);
    }
    w->in_pump = false;
}

bool kephal_macos_window_take_timer_fired(KephalMacWindow *w) {
    if (!w || !w->timer_fired) return false;
    w->timer_fired = false;
    return true;
}

static void armTimer(KephalMacWindow *w, int64_t delay_ns) {
    if (!w->wake_timer) {
        NSInteger wid = w->window_id;
        dispatch_source_t src = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT,
            dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
        if (!src) return;
        dispatch_source_set_event_handler(src, ^{
            @autoreleasepool {
                NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                                 location:NSZeroPoint
                                            modifierFlags:0
                                                timestamp:0
                                             windowNumber:0
                                                  context:nil
                                                  subtype:KEPHAL_TIMER_SUBTYPE
                                                    data1:wid
                                                    data2:0];
                if (ev) [NSApp postEvent:ev atStart:NO];
            }
        });
        dispatch_resume(src);
        w->wake_timer = src;
    }
    dispatch_time_t when = dispatch_time(DISPATCH_TIME_NOW, delay_ns);
    dispatch_source_set_timer(w->wake_timer, when, DISPATCH_TIME_FOREVER, 0);
}

void kephal_macos_window_schedule_wake_ns(KephalMacWindow *w, int64_t delay_ns) {
    if (!w || w->closed) return;
    int64_t clock = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    int64_t deadline = delay_ns > INT64_MAX - clock ? INT64_MAX : clock + delay_ns;
    if (!w->timer_deadline_ns || deadline < w->timer_deadline_ns) w->timer_deadline_ns = deadline;
}

void kephal_macos_window_cancel_wake(KephalMacWindow *w) {
    if (!w) return;
    w->timer_deadline_ns = 0;
    w->timer_fired = false;
    if (w->wake_timer) dispatch_source_set_timer(w->wake_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
}

bool kephal_macos_window_low_power_mode(const KephalMacWindow *w) {
    if (!w || w->closed) return false;
    return atomic_load(&w->low_power_mode);
}

bool kephal_macos_window_display_link_active(const KephalMacWindow *w) {
    if (!w || w->closed) return false;
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14.0, *)) {
        return w->display_link != nil && !w->display_link.paused;
    }
#endif
    return false;
}

bool kephal_macos_window_wait(KephalMacWindow *w, int64_t frame_due) {
    if (!w || w->closed || w->close_requested) return false;
    if (frame_due == 0) pauseDisplayLink(w);
    @autoreleasepool {
        int64_t deadline = frame_due;
        if (w->timer_deadline_ns && (!deadline || w->timer_deadline_ns < deadline))
            deadline = w->timer_deadline_ns;
        int64_t clock = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (deadline && deadline <= clock) return frame_due && clock >= frame_due;
        NSDate *until = [NSDate distantFuture];
        if (deadline) {
            armTimer(w, deadline - clock);
            if (!w->wake_timer) until = [NSDate dateWithTimeIntervalSinceNow:(deadline - clock) / 1e9];
        }
        // An idle, suspended desktop has no frame or application timers. Bound
        // only this wait so a missing wake event cannot strand the event loop.
        if (w->suspended) {
            until = [until earlierDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
        }
        [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:NO];
        if (deadline && w->wake_timer)
            dispatch_source_set_timer(w->wake_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        return frame_due && (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= frame_due;
    }
}

#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
static bool missedHighRateTick(KephalMacWindow *w, int64_t now, int64_t deadline, int64_t period) {
    if (deadline == 0 || now < deadline) return false;
    w->skip_until_ns = now + period / 2;
    return true;
}
#endif

bool kephal_macos_window_wait_range(KephalMacWindow *w, int64_t frame_due,
                                    uint32_t min_hz, uint32_t max_hz, uint32_t preferred_hz) {
    if (!w || w->closed || w->close_requested) return false;
    if (preferred_hz == 0 || frame_due == 0) {
        pauseDisplayLink(w);
        return kephal_macos_window_wait(w, 0);
    }
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14.0, *)) {
        if (syncDisplayLink(w, min_hz, max_hz, preferred_hz)) {
            @autoreleasepool {
                uint32_t display_hz = kephal_macos_window_refresh_hz(w);
                if (display_hz == 0) display_hz = 60;
                int64_t period_ns = 1000000000LL / (int64_t)(preferred_hz > 0 ? preferred_hz : display_hz);
                int64_t native_ns = 1000000000LL / (int64_t)display_hz;
                int64_t clock = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                bool full_rate = preferred_hz >= display_hz;
                const bool high_rate = full_rate && display_hz >= 90 && w->vsync_confirmed && w->last_vsync_ns > 0;
                if (!high_rate) w->skip_until_ns = 0;

                int64_t target_due = frame_due;
                if (full_rate) {
                    // Follow native ticks without filtering against drifting frame starts.
                    w->vsync_due_ns = 0;
                    w->vsync_early_tol_ns = 0;
                } else {
                    int64_t early_tol = native_ns / 2;
                    if (early_tol < 1500000LL) early_tol = 1500000LL;
                    if (early_tol > period_ns / 2) early_tol = period_ns / 2;
                    // Anchor sub-rate cadence to the last accepted hardware VSync edge so
                    // event-pump or render latency never drifts us into dropping alternate beats.
                    target_due = (w->last_vsync_ns > 0) ? (w->last_vsync_ns + period_ns) : frame_due;
                    w->vsync_due_ns = target_due;
                    w->vsync_early_tol_ns = early_tol;
                }

                // The event pump can deliver an accepted tick while draining IPC
                // before we enter this wait. last_vsync_ns then already includes
                // that tick, so target_due names the following one. Check the
                // pending tick against the frame we still owe, exactly once.
                if (w->vsync_fired && (full_rate || clock + w->vsync_early_tol_ns >= frame_due)) {
                    w->vsync_fired = false;
                    return true;
                }
                w->vsync_fired = false;
                if (!w->vsync_confirmed && target_due <= clock) return true;
                // At high refresh rates allow one eighth of a period for jitter.
                // Keep a separate timeout anchored to the last callback so that
                // releasing a frame or processing input can't hide a dead link.
                const int64_t deadline = high_rate ? target_due + native_ns / 8 : 0;
                const int64_t slack_ns = w->vsync_confirmed ? 40000000LL : 2000000LL;
                const int64_t fallback = (high_rate ? w->last_vsync_ns + native_ns : target_due) + slack_ns;
                if (clock >= fallback) {
                    invalidateDisplayLink(w);
                    w->next_display_check_ns = 0;
                    return true;
                }
                if (missedHighRateTick(w, clock, deadline, native_ns)) return true;
                int64_t timer_target = high_rate ? MIN(deadline, fallback) : fallback;
                if (w->timer_deadline_ns && w->timer_deadline_ns < timer_target) {
                    timer_target = w->timer_deadline_ns;
                }
                int64_t wait_ns = timer_target - clock;
                if (wait_ns <= 0) return false;

                if (high_rate) {
                    // Return after a source is handled. Routing a display tick
                    // through an extra AppKit event can add another whole period.
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, (double)wait_ns / 1e9, true);
                } else {
                    w->waiting_for_vsync = true;
                    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:(double)wait_ns / 1e9];
                    bool armed_timer = false;
                    if ((w->timer_deadline_ns && w->timer_deadline_ns <= fallback) || !w->vsync_confirmed) {
                        armTimer(w, wait_ns);
                        armed_timer = (w->wake_timer != nil);
                    }
                    [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:NO];
                    w->waiting_for_vsync = false;
                    if (armed_timer && w->wake_timer) {
                        dispatch_source_set_timer(w->wake_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
                    }
                }
                if (w->closed || w->close_requested) return false;
                if (w->vsync_fired) {
                    w->vsync_fired = false;
                    return true;
                }
                clock = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                if (w->vsync_confirmed && clock >= fallback) {
                    invalidateDisplayLink(w);
                    w->next_display_check_ns = 0;
                    return true;
                }
                if (missedHighRateTick(w, clock, deadline, native_ns)) return true;
                return !w->vsync_confirmed && clock >= target_due;
            }
        }
    }
#endif
    return kephal_macos_window_wait(w, frame_due);
}

bool kephal_macos_clipboard_write(const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
        if (!str) return false;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb setString:str forType:NSPasteboardTypeString];
    }
}

char *kephal_macos_clipboard_read(size_t *out_len) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSString *str = [pb stringForType:NSPasteboardTypeString];
        if (!str) return NULL;
        const char *utf8 = str.UTF8String;
        if (!utf8) return NULL;
        size_t len = strlen(utf8);
        char *copy = (char *)malloc(len + 1);
        if (!copy) return NULL;
        memcpy(copy, utf8, len + 1);
        if (out_len) *out_len = len;
        return copy;
    }
}

char *kephal_macos_select_path(KephalMacWindow *w, uint8_t kind, size_t *out_len) {
    (void)w;
    @autoreleasepool {
        NSURL *picked = nil;
        if (kind == 2) {
            NSSavePanel *panel = [NSSavePanel savePanel];
            panel.title = @"New project folder";
            panel.canCreateDirectories = YES;
            if ([panel runModal] == NSModalResponseOK) picked = panel.URL;
        } else {
            NSOpenPanel *panel = [NSOpenPanel openPanel];
            panel.allowsMultipleSelection = NO;
            panel.canChooseFiles = (kind == 0);
            panel.canChooseDirectories = (kind == 1);
            panel.canCreateDirectories = (kind == 1);
            if ([panel runModal] == NSModalResponseOK) picked = panel.URLs.firstObject;
        }
        if (!picked || !picked.path.UTF8String) return NULL;
        const char *utf8 = picked.path.UTF8String;
        size_t len = strlen(utf8);
        char *copy = (char *)malloc(len + 1);
        if (!copy) return NULL;
        memcpy(copy, utf8, len + 1);
        if (out_len) *out_len = len;
        return copy;
    }
}

bool kephal_macos_open_url(const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
        if (!str) return false;
        NSURL *url = [NSURL URLWithString:str];
        if (!url) return false;
        return [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

char *kephal_macos_select_files(KephalMacWindow *w, size_t *out_len) {
    (void)w;
    @autoreleasepool {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.allowsMultipleSelection = YES;
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        if ([panel runModal] != NSModalResponseOK || panel.URLs.count == 0) return NULL;
        NSMutableString *joined = [NSMutableString string];
        for (NSURL *url in panel.URLs) {
            if (!url.path || url.path.length == 0) continue;
            if (joined.length > 0) [joined appendString:@"\n"];
            [joined appendString:url.path];
        }
        if (joined.length == 0) return NULL;
        const char *utf8 = joined.UTF8String;
        size_t len = strlen(utf8);
        char *copy = (char *)malloc(len + 1);
        if (!copy) return NULL;
        memcpy(copy, utf8, len + 1);
        if (out_len) *out_len = len;
        return copy;
    }
}

bool kephal_macos_reveal_path(const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
        if (!str || str.length == 0) return false;
        NSURL *url = [NSURL fileURLWithPath:str];
        if (!url) return false;
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
        return true;
    }
}

bool kephal_macos_open_path(const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
        if (!str || str.length == 0) return false;
        NSURL *url = [NSURL fileURLWithPath:str];
        if (!url) return false;
        return [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

static BOOL kephal_is_image_extension(NSString *ext) {
    if (!ext || ext.length == 0) return NO;
    NSString *low = ext.lowercaseString;
    return [low isEqualToString:@"png"] ||
           [low isEqualToString:@"jpg"] ||
           [low isEqualToString:@"jpeg"] ||
           [low isEqualToString:@"gif"] ||
           [low isEqualToString:@"webp"] ||
           [low isEqualToString:@"bmp"] ||
           [low isEqualToString:@"tif"] ||
           [low isEqualToString:@"tiff"] ||
           [low isEqualToString:@"heic"] ||
           [low isEqualToString:@"heif"];
}

static NSData *kephal_image_data_to_png(NSData *raw) {
    if (!raw || raw.length == 0) return nil;
    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:raw];
    if (rep) {
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (png && png.length > 0) return png;
    }
    NSImage *img = [[NSImage alloc] initWithData:raw];
    if (!img) return nil;
    NSData *tiff = [img TIFFRepresentation];
    if (!tiff) return nil;
    NSBitmapImageRep *trep = [NSBitmapImageRep imageRepWithData:tiff];
    return trep ? [trep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] : nil;
}

uint8_t *kephal_macos_clipboard_read_image_png(size_t *out_len) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSData *png = [pb dataForType:NSPasteboardTypePNG];
        if (!png || png.length == 0) {
            // If Finder copied file URL(s), read actual image file contents (never paste a generic file icon).
            NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                                       options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
            if (urls.count > 0) {
                for (NSURL *url in urls) {
                    if (!url.isFileURL || !kephal_is_image_extension(url.pathExtension)) continue;
                    NSData *fileData = [NSData dataWithContentsOfURL:url];
                    if (fileData && fileData.length > 0) {
                        if ([url.pathExtension.lowercaseString isEqualToString:@"png"]) {
                            png = fileData;
                        } else {
                            png = kephal_image_data_to_png(fileData);
                        }
                        if (png && png.length > 0) break;
                    }
                }
                if (!png || png.length == 0) return NULL;
            }
        }
        if (!png || png.length == 0) {
            NSArray<NSString *> *types = @[
                @"public.jpeg",
                @"com.compuserve.gif",
                @"org.webmproject.webp",
                @"public.heic",
                NSPasteboardTypeTIFF,
            ];
            for (NSString *t in types) {
                NSData *raw = [pb dataForType:t];
                if (raw && raw.length > 0) {
                    png = kephal_image_data_to_png(raw);
                    if (png && png.length > 0) break;
                }
            }
        }
        if (!png || png.length == 0) return NULL;
        uint8_t *copy = (uint8_t *)malloc(png.length);
        if (!copy) return NULL;
        memcpy(copy, png.bytes, png.length);
        if (out_len) *out_len = png.length;
        return copy;
    }
}

static NSArray<NSString *> *kephal_macos_pasteboard_file_paths(NSPasteboard *pb) {
    if (!pb) return @[];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                               options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    for (NSURL *url in urls) {
        if (!url.isFileURL) continue;
        NSURL *resolved = url.isFileReferenceURL ? url.filePathURL : url;
        if (!resolved || !resolved.isFileURL) continue;
        NSString *path = resolved.path;
        if (!path || path.length == 0) continue;
        if (![fm fileExistsAtPath:path]) continue;
        if (![seen containsObject:path]) {
            [seen addObject:path];
            [paths addObject:path];
        }
    }
    if (paths.count == 0) {
        id plist = [pb propertyListForType:@"NSFilenamesPboardType"];
        if ([plist isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)plist) {
                if (![item isKindOfClass:[NSString class]]) continue;
                NSString *path = (NSString *)item;
                if (path.length == 0) continue;
                if (![fm fileExistsAtPath:path]) continue;
                if (![seen containsObject:path]) {
                    [seen addObject:path];
                    [paths addObject:path];
                }
            }
        }
    }
    return paths;
}

static char *kephal_macos_encode_nul_paths(NSArray<NSString *> *paths, size_t *out_len) {
    if (paths.count == 0) return NULL;
    NSMutableData *buf = [NSMutableData data];
    for (NSString *path in paths) {
        const char *utf8 = path.UTF8String;
        if (!utf8 || utf8[0] == '\0') continue;
        [buf appendBytes:utf8 length:strlen(utf8) + 1];
    }
    if (buf.length == 0) return NULL;
    char *copy = (char *)malloc(buf.length);
    if (!copy) return NULL;
    memcpy(copy, buf.bytes, buf.length);
    if (out_len) *out_len = buf.length;
    return copy;
}

bool kephal_macos_clipboard_has_files(void) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) return false;
        BOOL has_urls = [pb canReadObjectForClasses:@[[NSURL class]]
                                            options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
        BOOL has_legacy = ([pb availableTypeFromArray:@[@"NSFilenamesPboardType"]] != nil);
        if (!has_urls && !has_legacy) return false;
        return kephal_macos_pasteboard_file_paths(pb).count > 0;
    }
}

char *kephal_macos_clipboard_read_files(size_t *out_len) {
    @autoreleasepool {
        NSArray<NSString *> *paths = kephal_macos_pasteboard_file_paths([NSPasteboard generalPasteboard]);
        return kephal_macos_encode_nul_paths(paths, out_len);
    }
}

char *kephal_macos_test_pasteboard_files(const char *const *paths, size_t count, bool use_file_ref, bool use_legacy_plist, size_t *out_len) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
        if (!pb) return NULL;
        [pb clearContents];
        if (use_legacy_plist) {
            NSMutableArray<NSString *> *list = [NSMutableArray arrayWithCapacity:count];
            for (size_t i = 0; i < count; i++) {
                if (!paths[i]) continue;
                NSString *s = [NSString stringWithUTF8String:paths[i]];
                if (s) [list addObject:s];
            }
            [pb declareTypes:@[@"NSFilenamesPboardType", NSPasteboardTypeString] owner:nil];
            [pb setPropertyList:list forType:@"NSFilenamesPboardType"];
            [pb setString:@"bare-filename.txt" forType:NSPasteboardTypeString];
        } else {
            NSMutableArray<id<NSPasteboardWriting>> *objs = [NSMutableArray arrayWithCapacity:count];
            for (size_t i = 0; i < count; i++) {
                if (!paths[i]) continue;
                NSString *s = [NSString stringWithUTF8String:paths[i]];
                if (!s) continue;
                NSURL *url = [NSURL fileURLWithPath:s];
                if (use_file_ref) {
                    NSURL *ref = url.fileReferenceURL;
                    if (ref) url = ref;
                }
                if (url) [objs addObject:url];
            }
            [pb writeObjects:objs];
        }
        NSArray<NSString *> *read_paths = kephal_macos_pasteboard_file_paths(pb);
        char *encoded = kephal_macos_encode_nul_paths(read_paths, out_len);
        [pb releaseGlobally];
        return encoded;
    }
}

typedef void (*KephalNotifyOutcomeCb)(void *ctx, uint64_t tag, uint8_t outcome);
typedef void (*KephalNotifyClickCb)(void *ctx, const uint8_t *id_bytes, size_t id_len);

@interface KephalPendingNotification : NSObject
@property (nonatomic, copy) NSString *ident;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *body;
@property (nonatomic, copy) NSString *group;
@property (nonatomic, assign) BOOL silent;
@property (nonatomic, assign) uint64_t tag;
@end

@implementation KephalPendingNotification
@end

@interface KephalNotificationDelegate : NSObject <UNUserNotificationCenterDelegate>
@end

static KephalNotificationDelegate *g_notify_delegate = nil;
static void *g_notify_ctx = NULL;
static KephalNotifyOutcomeCb g_notify_outcome_cb = NULL;
static KephalNotifyClickCb g_notify_click_cb = NULL;
static NSString *g_pending_click_id = nil;
static NSMutableArray<KephalPendingNotification *> *g_notify_waiting = nil;
static BOOL g_notify_auth_answered = NO;
static BOOL g_notify_auth_in_flight = NO;

static void kephal_notify_report_outcome_main(uint64_t tag, uint8_t outcome) {
    if (g_notify_outcome_cb) {
        g_notify_outcome_cb(g_notify_ctx, tag, outcome);
    }
    if (g_notify_window && !g_notify_window->closed) {
        kephal_macos_window_post_wake(g_notify_window);
    }
}

static void kephal_notify_dispatch_click_main(NSString *ident) {
    if (!ident || ident.length == 0) return;
    if (g_notify_click_cb) {
        NSData *utf8 = [ident dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 && utf8.length > 0) {
            g_notify_click_cb(g_notify_ctx, (const uint8_t *)utf8.bytes, utf8.length);
        }
        if (g_notify_window && !g_notify_window->closed) {
            kephal_macos_window_post_wake(g_notify_window);
        }
    } else {
        g_pending_click_id = [ident copy];
    }
}

@implementation KephalNotificationDelegate

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))completionHandler {
    (void)center;
    // Match MyGo: display native macOS banners even while Kephal is in the foreground.
    UNNotificationPresentationOptions opts = UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList;
    if (notification.request.content.sound != nil) {
        opts |= UNNotificationPresentationOptionSound;
    }
    completionHandler(opts);
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler {
    (void)center;
    NSString *ident = [response.notification.request.identifier copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        kephal_notify_dispatch_click_main(ident);
    });
    completionHandler();
}

@end

static bool kephal_macos_notifications_bundled(void) {
    NSBundle *bundle = [NSBundle mainBundle];
    if (!bundle) return false;
    NSString *path = bundle.bundlePath;
    NSString *bid = bundle.bundleIdentifier;
    if (!path || ![path.lowercaseString hasSuffix:@".app"]) return false;
    if (!bid || bid.length == 0) return false;
    return NSClassFromString(@"UNUserNotificationCenter") != nil;
}

static void kephal_macos_attach_notification_delegate(void) {
    if (g_notify_delegate != nil || !kephal_macos_notifications_bundled()) return;
    @try {
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        if (!center) return;
        g_notify_delegate = [[KephalNotificationDelegate alloc] init];
        center.delegate = g_notify_delegate;
    } @catch (NSException *ex) {
        (void)ex;
        g_notify_delegate = nil;
    }
}

static void kephal_macos_notify_osascript_async(NSString *title, NSString *subtitle, NSString *body, BOOL silent, uint64_t tag) {
    NSString *fullBody = body ?: @"";
    if (subtitle && subtitle.length > 0) {
        fullBody = fullBody.length > 0 ? [NSString stringWithFormat:@"%@ — %@", subtitle, fullBody] : subtitle;
    }
    NSString *safeTitle = (title && title.length > 0) ? title : @"Kephal";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            // Safe argv pass via AppleScript `on run argv` prevents any script injection.
            NSString *script = silent
                ? @"on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run"
                : @"on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv) sound name \"default\"\nend run";
            NSTask *task = [[NSTask alloc] init];
            task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
            task.arguments = @[@"-e", script, @"--", safeTitle, fullBody];
            NSError *err = nil;
            BOOL ok = [task launchAndReturnError:&err];
            if (ok) {
                [task waitUntilExit];
                ok = (task.terminationStatus == 0);
            }
            uint8_t status = ok ? 0 : 2;
            dispatch_async(dispatch_get_main_queue(), ^{
                kephal_notify_report_outcome_main(tag, status);
            });
        }
    });
}

static void kephal_macos_submit_un_notification(KephalPendingNotification *item) {
    @try {
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        if (!center) {
            kephal_macos_notify_osascript_async(item.title, item.subtitle, item.body, item.silent, item.tag);
            return;
        }
        [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
            if (settings.authorizationStatus == UNAuthorizationStatusDenied) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    kephal_notify_report_outcome_main(item.tag, 1);
                });
                return;
            }
            UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
            content.title = (item.title && item.title.length > 0) ? item.title : @"Kephal";
            if (item.subtitle && item.subtitle.length > 0) {
                content.subtitle = item.subtitle;
            }
            content.body = item.body ?: @"";
            if (!item.silent) {
                content.sound = [UNNotificationSound defaultSound];
            }
            if (item.group && item.group.length > 0) {
                content.threadIdentifier = item.group;
            }
            NSString *reqId = (item.ident && item.ident.length > 0) ? item.ident : [NSUUID UUID].UUIDString;
            UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:reqId content:content trigger:nil];
            [center addNotificationRequest:req withCompletionHandler:^(NSError *nsErr) {
                if (nsErr == nil) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        kephal_notify_report_outcome_main(item.tag, 0);
                    });
                    return;
                }
                if ([nsErr.domain isEqualToString:UNErrorDomain] && nsErr.code == UNErrorCodeNotificationsNotAllowed) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        kephal_notify_report_outcome_main(item.tag, 1);
                    });
                    return;
                }
                // Match main branch: fall back to osascript when UNUserNotificationCenter is
                // unavailable in the current environment (e.g. ad-hoc or non-standard launch).
                kephal_macos_notify_osascript_async(item.title, item.subtitle, item.body, item.silent, item.tag);
            }];
        }];
    } @catch (NSException *ex) {
        (void)ex;
        kephal_macos_notify_osascript_async(item.title, item.subtitle, item.body, item.silent, item.tag);
    }
}

void kephal_macos_set_notification_handlers(KephalMacWindow *w, void *ctx,
                                            KephalNotifyOutcomeCb on_outcome,
                                            KephalNotifyClickCb on_click) {
    @autoreleasepool {
        void (^apply)(void) = ^{
            g_notify_window = w;
            g_notify_ctx = ctx;
            g_notify_outcome_cb = on_outcome;
            g_notify_click_cb = on_click;
            if (on_click != NULL) {
                kephal_macos_attach_notification_delegate();
                if (g_pending_click_id != nil) {
                    NSString *saved = g_pending_click_id;
                    g_pending_click_id = nil;
                    kephal_notify_dispatch_click_main(saved);
                }
            }
        };
        if ([NSThread isMainThread]) {
            apply();
        } else {
            dispatch_sync(dispatch_get_main_queue(), apply);
        }
    }
}

void kephal_macos_notify_ex(const uint8_t *id_bytes, size_t id_len,
                            const uint8_t *title_bytes, size_t title_len,
                            const uint8_t *subtitle_bytes, size_t subtitle_len,
                            const uint8_t *body_bytes, size_t body_len,
                            const uint8_t *group_bytes, size_t group_len,
                            bool silent, uint64_t tag) {
    @autoreleasepool {
        NSString *ident = (id_bytes && id_len > 0)
            ? [[NSString alloc] initWithBytes:id_bytes length:id_len encoding:NSUTF8StringEncoding]
            : @"";
        NSString *title = (title_bytes && title_len > 0)
            ? [[NSString alloc] initWithBytes:title_bytes length:title_len encoding:NSUTF8StringEncoding]
            : @"Kephal";
        NSString *subtitle = (subtitle_bytes && subtitle_len > 0)
            ? [[NSString alloc] initWithBytes:subtitle_bytes length:subtitle_len encoding:NSUTF8StringEncoding]
            : @"";
        NSString *body = (body_bytes && body_len > 0)
            ? [[NSString alloc] initWithBytes:body_bytes length:body_len encoding:NSUTF8StringEncoding]
            : @"";
        NSString *group = (group_bytes && group_len > 0)
            ? [[NSString alloc] initWithBytes:group_bytes length:group_len encoding:NSUTF8StringEncoding]
            : @"";

        KephalPendingNotification *item = [[KephalPendingNotification alloc] init];
        item.ident = ident ?: @"";
        item.title = title ?: @"Kephal";
        item.subtitle = subtitle ?: @"";
        item.body = body ?: @"";
        item.group = group ?: @"";
        item.silent = silent;
        item.tag = tag;

        void (^enqueue)(void) = ^{
            if (!kephal_macos_notifications_bundled()) {
                kephal_macos_notify_osascript_async(item.title, item.subtitle, item.body, item.silent, item.tag);
                return;
            }
            kephal_macos_attach_notification_delegate();
            if (g_notify_auth_answered) {
                kephal_macos_submit_un_notification(item);
                return;
            }
            if (!g_notify_waiting) g_notify_waiting = [NSMutableArray array];
            [g_notify_waiting addObject:item];
            if (g_notify_auth_in_flight) return;
            g_notify_auth_in_flight = YES;
            @try {
                UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
                UNAuthorizationOptions opts = UNAuthorizationOptionBadge | UNAuthorizationOptionSound | UNAuthorizationOptionAlert;
                [center requestAuthorizationWithOptions:opts completionHandler:^(BOOL granted, NSError *err) {
                    (void)granted;
                    (void)err;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        g_notify_auth_in_flight = NO;
                        g_notify_auth_answered = YES;
                        NSArray<KephalPendingNotification *> *waiting = [g_notify_waiting copy];
                        [g_notify_waiting removeAllObjects];
                        for (KephalPendingNotification *pending in waiting) {
                            kephal_macos_submit_un_notification(pending);
                        }
                    });
                }];
            } @catch (NSException *ex) {
                (void)ex;
                g_notify_auth_in_flight = NO;
                NSArray<KephalPendingNotification *> *waiting = [g_notify_waiting copy];
                [g_notify_waiting removeAllObjects];
                for (KephalPendingNotification *pending in waiting) {
                    kephal_macos_notify_osascript_async(pending.title, pending.subtitle, pending.body, pending.silent, pending.tag);
                }
            }
        };

        if ([NSThread isMainThread]) {
            enqueue();
        } else {
            dispatch_async(dispatch_get_main_queue(), enqueue);
        }
    }
}

bool kephal_macos_notify(const uint8_t *title_bytes, size_t title_len,
                         const uint8_t *body_bytes, size_t body_len,
                         bool mute_sound) {
    kephal_macos_notify_ex(NULL, 0, title_bytes, title_len, NULL, 0, body_bytes, body_len, NULL, 0, mute_sound, 0);
    return true;
}

bool kephal_macos_system_dark(void) {
    @autoreleasepool {
        if (NSApp) {
            NSAppearance *eff = NSApp.effectiveAppearance;
            if (eff) {
                NSAppearanceName best = [eff bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
                if (best) return [best isEqualToString:NSAppearanceNameDarkAqua];
            }
        }
        NSString *style = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleInterfaceStyle"];
        return style && [style caseInsensitiveCompare:@"Dark"] == NSOrderedSame;
    }
}

void kephal_macos_free(void *ptr) {
    free(ptr);
}

static CGFloat weightToCoreText(uint16_t weight) {
    if (weight <= 350) return -0.4;
    if (weight <= 450) return 0.0;
    if (weight <= 550) return 0.23;
    if (weight <= 650) return 0.30;
    return 0.40;
}

static bool copyFontInfo(CTFontRef font, char *out_path, size_t path_cap, char *out_ps, size_t ps_cap) {
    if (!font) return false;
    NSURL *url = (__bridge_transfer NSURL *)CTFontCopyAttribute(font, kCTFontURLAttribute);
    if (!url || !url.isFileURL || !url.path.UTF8String) return false;
    const char *path = url.path.UTF8String;
    size_t plen = strlen(path);
    if (plen == 0 || plen + 1 > path_cap) return false;
    memcpy(out_path, path, plen + 1);

    if (out_ps && ps_cap > 0) {
        out_ps[0] = '\0';
        NSString *ps = (__bridge_transfer NSString *)CTFontCopyPostScriptName(font);
        if (ps && ps.UTF8String) {
            const char *ps_c = ps.UTF8String;
            size_t pslen = strlen(ps_c);
            if (pslen + 1 <= ps_cap) memcpy(out_ps, ps_c, pslen + 1);
        }
    }
    return true;
}

bool kephal_macos_font_match(const uint8_t *family_bytes, size_t family_len, uint16_t weight, bool italic,
                             char *out_path, size_t path_cap, char *out_ps, size_t ps_cap) {
    @autoreleasepool {
        if (!family_bytes || family_len == 0) return false;
        NSString *family = [[NSString alloc] initWithBytes:family_bytes length:family_len encoding:NSUTF8StringEncoding];
        if (!family) return false;

        CTFontSymbolicTraits symbolic = 0;
        if (weight >= 650) symbolic |= kCTFontTraitBold;
        if (italic) symbolic |= kCTFontTraitItalic;

        NSDictionary *traits = @{
            (__bridge NSString *)kCTFontWeightTrait: @(weightToCoreText(weight)),
            (__bridge NSString *)kCTFontSymbolicTrait: @(symbolic),
        };
        NSDictionary *attrs = @{
            (__bridge NSString *)kCTFontFamilyNameAttribute: family,
            (__bridge NSString *)kCTFontTraitsAttribute: traits,
        };
        CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
        if (!desc) return false;
        CTFontDescriptorRef matched = CTFontDescriptorCreateMatchingFontDescriptor(desc, NULL);
        CFRelease(desc);
        if (!matched) return false;
        CTFontRef font = CTFontCreateWithFontDescriptor(matched, 14.0, NULL);
        CFRelease(matched);
        if (!font) return false;
        bool ok = copyFontInfo(font, out_path, path_cap, out_ps, ps_cap);
        CFRelease(font);
        return ok;
    }
}

bool kephal_macos_font_fallback(uint32_t codepoint, uint16_t weight, bool italic,
                                const uint8_t *family_bytes, size_t family_len,
                                char *out_path, size_t path_cap, char *out_ps, size_t ps_cap) {
    @autoreleasepool {
        UniChar utf16[2];
        CFIndex count = 0;
        if (codepoint <= 0xFFFF) {
            utf16[0] = (UniChar)codepoint;
            count = 1;
        } else if (codepoint <= 0x10FFFF) {
            uint32_t v = codepoint - 0x10000;
            utf16[0] = (UniChar)(0xD800 + (v >> 10));
            utf16[1] = (UniChar)(0xDC00 + (v & 0x3FF));
            count = 2;
        } else {
            return false;
        }
        CFStringRef str = CFStringCreateWithCharacters(kCFAllocatorDefault, utf16, count);
        if (!str) return false;

        CTFontRef base = NULL;
        if (family_bytes && family_len > 0) {
            NSString *family = [[NSString alloc] initWithBytes:family_bytes length:family_len encoding:NSUTF8StringEncoding];
            if (family) {
                NSDictionary *attrs = @{
                    (__bridge NSString *)kCTFontFamilyNameAttribute: family,
                    (__bridge NSString *)kCTFontTraitsAttribute: @{
                        (__bridge NSString *)kCTFontWeightTrait: @(weightToCoreText(weight)),
                        (__bridge NSString *)kCTFontSymbolicTrait: @(italic ? kCTFontTraitItalic : 0),
                    },
                };
                CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
                if (desc) {
                    base = CTFontCreateWithFontDescriptor(desc, 14.0, NULL);
                    CFRelease(desc);
                }
            }
        }
        if (!base) {
            base = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 14.0, NULL);
        }
        if (!base) {
            CFRelease(str);
            return false;
        }
        CTFontRef fallback = CTFontCreateForString(base, str, CFRangeMake(0, count));
        CFRelease(base);
        CFRelease(str);
        if (!fallback) return false;
        bool ok = copyFontInfo(fallback, out_path, path_cap, out_ps, ps_cap);
        CFRelease(fallback);
        return ok;
    }
}

char *kephal_macos_font_families(size_t *out_len) {
    @autoreleasepool {
        NSArray *families = (__bridge_transfer NSArray *)CTFontManagerCopyAvailableFontFamilyNames();
        if (!families || families.count == 0) return NULL;
        NSArray<NSString *> *sorted = [families sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        NSMutableString *joined = [NSMutableString stringWithCapacity:sorted.count * 20];
        for (NSString *name in sorted) {
            if (name.length == 0 || [name hasPrefix:@"."]) continue;
            if (joined.length > 0) [joined appendString:@"\n"];
            [joined appendString:name];
        }
        const char *utf8 = joined.UTF8String;
        if (!utf8) return NULL;
        size_t len = strlen(utf8);
        char *copy = (char *)malloc(len + 1);
        if (!copy) return NULL;
        memcpy(copy, utf8, len + 1);
        if (out_len) *out_len = len;
        return copy;
    }
}

int64_t kephal_macos_now_ns(void) {
    return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

typedef struct KephalMacProcSample {
    uint32_t pid;
    uint32_t ppid;
    uint64_t footprint_bytes;
    uint64_t resident_bytes;
    uint64_t cpu_time_ns;
    uint64_t gpu_time_ns;
    uint8_t has_gpu;
    uint8_t has_usage;
    uint8_t has_identity;
    char comm[64];
    char cmdline[192];
} KephalMacProcSample;

typedef struct KephalMacGpuDeviceInfo {
    char name[96];
    int32_t utilization_pct;
    uint64_t in_use_mem_bytes;
} KephalMacGpuDeviceInfo;

static void kephalCopyStr(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static bool kephalReadProcCmdline(pid_t pid, char *out, size_t cap) {
    if (!out || cap == 0) return false;
    out[0] = '\0';
    int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    size_t argmax = 0;
    if (sysctl(mib, 3, NULL, &argmax, NULL, 0) != 0 || argmax < sizeof(int32_t) || argmax > 4 * 1024 * 1024) {
        return false;
    }
    char *buf = (char *)malloc(argmax);
    if (!buf) return false;
    bool ok = false;
    if (sysctl(mib, 3, buf, &argmax, NULL, 0) == 0 && argmax > sizeof(int32_t)) {
        int32_t argc = 0;
        memcpy(&argc, buf, sizeof(argc));
        if (argc > 0 && argc < 4096) {
            size_t pos = sizeof(argc);
            while (pos < argmax && buf[pos] != '\0') pos++;
            while (pos < argmax && buf[pos] == '\0') pos++;
            size_t w = 0;
            for (int32_t i = 0; i < argc && pos < argmax && w + 1 < cap; i++) {
                size_t start = pos;
                while (pos < argmax && buf[pos] != '\0') pos++;
                size_t len = pos - start;
                pos++;
                if (len == 0) continue;
                const char *arg = buf + start;
                // Keep basename for argv[0] so long /Users/.../.app/Contents/MacOS/ paths stay readable.
                if (i == 0) {
                    const char *slash = strrchr(arg, '/');
                    if (slash && slash[1] != '\0') {
                        arg = slash + 1;
                        len = strlen(arg);
                    }
                }
                if (w > 0 && w + 1 < cap) out[w++] = ' ';
                for (size_t j = 0; j < len && w + 1 < cap; j++) {
                    unsigned char ch = (unsigned char)arg[j];
                    out[w++] = (ch < 0x20 || ch == 0x7f) ? ' ' : (char)ch;
                }
            }
            out[w] = '\0';
            ok = w > 0;
        }
    }
    free(buf);
    return ok;
}

static bool kephalCfDictI64(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    if (!dict || !key || !out) return false;
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (!val || CFGetTypeID(val) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, out);
}

static bool kephalParseCreatorPid(CFStringRef creator, uint32_t *out_pid) {
    if (!creator || !out_pid) return false;
    char tmp[128];
    if (!CFStringGetCString(creator, tmp, sizeof(tmp), kCFStringEncodingUTF8)) return false;
    if (strncmp(tmp, "pid ", 4) != 0) return false;
    char *end = NULL;
    unsigned long v = strtoul(tmp + 4, &end, 10);
    if (end == tmp + 4 || v == 0 || v > UINT32_MAX) return false;
    *out_pid = (uint32_t)v;
    return true;
}

// Keep the traversal queue independent of permissions on the usage counters.
// A known root or child with unreadable metadata can still have visible children.
static void kephalQueueProcess(KephalMacProcSample *rows, size_t *count, size_t cap,
                               pid_t pid, uint32_t parent, bool launcher) {
    if (pid <= 1 || *count >= cap) return;
    for (size_t i = 0; i < *count; i++) {
        if (rows[i].pid == (uint32_t)pid) return;
    }
    KephalMacProcSample *dst = &rows[*count];
    memset(dst, 0, sizeof(*dst));
    // Read argv before the short BSD name. Between fork and exec the child
    // can still have its parent's name.
    bool has_argv = kephalReadProcCmdline(pid, dst->cmdline, sizeof(dst->cmdline));
    struct proc_bsdshortinfo bsd;
    errno = 0;
    if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &bsd, sizeof(bsd)) != (int)sizeof(bsd)) {
        // Never follow an unverified GUI parent into an unrelated process tree.
        if (launcher || errno == ESRCH) return;
        dst->pid = (uint32_t)pid;
        dst->ppid = pid == getpid() ? (uint32_t)getppid() : parent;
        (*count)++;
        return;
    }
    if (parent && bsd.pbsi_ppid != parent) return;
    if (launcher && strcmp(bsd.pbsi_comm, "kephal") && strcmp(bsd.pbsi_comm, "kephal-dev")) return;
    dst->pid = (uint32_t)pid;
    dst->ppid = bsd.pbsi_ppid;
    dst->has_identity = 1;
    (*count)++;
    kephalCopyStr(dst->comm, sizeof(dst->comm), bsd.pbsi_comm);
    if (!has_argv) {
        char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(pid, pathbuf, sizeof(pathbuf)) > 0) {
            const char *slash = strrchr(pathbuf, '/');
            kephalCopyStr(dst->cmdline, sizeof(dst->cmdline), (slash && slash[1] != '\0') ? slash + 1 : pathbuf);
        } else {
            kephalCopyStr(dst->cmdline, sizeof(dst->cmdline), dst->comm);
        }
    }
}

static bool kephalReadUsage(KephalMacProcSample *dst, mach_timebase_info_data_t tb) {
    pid_t pid = (pid_t)dst->pid;
    struct rusage_info_v4 ri = {0};
    uint64_t ticks;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ri) == 0) {
        dst->footprint_bytes = ri.ri_phys_footprint;
        dst->resident_bytes = ri.ri_resident_size;
        ticks = ri.ri_user_time + ri.ri_system_time;
    } else {
        struct proc_taskinfo ti;
        errno = 0;
        if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, sizeof(ti)) != (int)sizeof(ti)) return errno != ESRCH;
        dst->resident_bytes = ti.pti_resident_size;
        ticks = ti.pti_total_user + ti.pti_total_system;
    }
    dst->cpu_time_ns = (uint64_t)(((__uint128_t)ticks * tb.numer) / tb.denom);
    dst->has_usage = 1;
    return true;
}

size_t kephal_macos_sample_processes(
    uint32_t gui_pid,
    uint32_t daemon_pid,
    KephalMacProcSample *out_buf,
    size_t cap,
    KephalMacGpuDeviceInfo *out_gpu
) {
    if (out_gpu) {
        memset(out_gpu, 0, sizeof(*out_gpu));
        out_gpu->utilization_pct = -1;
    }
    if (!out_buf || cap == 0) return 0;

    @autoreleasepool {
        mach_timebase_info_data_t tb = { 1, 1 };
        mach_timebase_info(&tb);
        if (tb.denom == 0) {
            tb.numer = 1;
            tb.denom = 1;
        }

        // Use the output as a breadth-first queue. libproc's convenience
        // functions return PID counts, not byte lengths. Always sample our
        // roots first, even on a busy host or when the result fills up.
        size_t out_count = 0;
        kephalQueueProcess(out_buf, &out_count, cap, (pid_t)gui_pid, 0, false);
        uint32_t gui_ppid = out_count ? out_buf[0].ppid : 0;
        kephalQueueProcess(out_buf, &out_count, cap, (pid_t)daemon_pid, 0, false);
        kephalQueueProcess(out_buf, &out_count, cap, (pid_t)gui_ppid, 0, true);
        if (cap > INT_MAX / sizeof(pid_t)) return SIZE_MAX;
        pid_t local[32];
        pid_t *children = cap <= sizeof(local) / sizeof(*local) ? local : malloc(cap * sizeof(*children));
        if (!children) return SIZE_MAX;
        for (size_t next = 0; next < out_count && out_count < cap; next++) {
            uint32_t parent = out_buf[next].pid;
            int n = proc_listchildpids((pid_t)parent, children, (int)(cap * sizeof(*children)));
            if (n >= (int)cap) {
                out_count = cap; // retry with more room, even if some PIDs overlap
                break;
            }
            for (int i = 0; i < n && out_count < cap; i++) {
                kephalQueueProcess(out_buf, &out_count, cap, children[i], parent, false);
            }
        }
        if (children != local) free(children);
        if (out_count == cap) return cap;

        // Drop traversal-only PIDs after expanding the tree. Retain verified
        // rows even when the kernel won't return their memory counters.
        size_t visible = 0;
        for (size_t i = 0; i < out_count; i++) {
            if (!out_buf[i].has_identity || !kephalReadUsage(&out_buf[i], tb)) continue;
            if (visible != i) out_buf[visible] = out_buf[i];
            visible++;
        }
        out_count = visible;

        // Read device totals and per-process GPU time without opening a graphics device.
        io_iterator_t accel_iter = 0;
        if (IOServiceGetMatchingServices((mach_port_t)0, IOServiceMatching("IOAccelerator"), &accel_iter) == KERN_SUCCESS) {
            io_service_t svc = 0;
            while ((svc = IOIteratorNext(accel_iter)) != 0) {
                if (out_gpu) {
                    CFTypeRef model_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("model"), kCFAllocatorDefault, 0);
                    if (model_ref) {
                        if (CFGetTypeID(model_ref) == CFStringGetTypeID() && out_gpu->name[0] == '\0') {
                            CFStringGetCString((CFStringRef)model_ref, out_gpu->name, sizeof(out_gpu->name), kCFStringEncodingUTF8);
                        }
                        CFRelease(model_ref);
                    }
                    CFTypeRef stats_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
                    if (stats_ref) {
                        if (CFGetTypeID(stats_ref) == CFDictionaryGetTypeID()) {
                            CFDictionaryRef stats = (CFDictionaryRef)stats_ref;
                            int64_t util = -1;
                            if (kephalCfDictI64(stats, CFSTR("Device Utilization %"), &util) && util >= 0) {
                                if (util > out_gpu->utilization_pct) out_gpu->utilization_pct = (int32_t)util;
                            }
                            int64_t in_use = 0;
                            if (kephalCfDictI64(stats, CFSTR("In use system memory"), &in_use) && in_use > 0) {
                                out_gpu->in_use_mem_bytes += (uint64_t)in_use;
                            } else if (kephalCfDictI64(stats, CFSTR("vramUsedBytes"), &in_use) && in_use > 0) {
                                out_gpu->in_use_mem_bytes += (uint64_t)in_use;
                            }
                        }
                        CFRelease(stats_ref);
                    }
                }

                io_iterator_t child_iter = 0;
                if (IORegistryEntryGetChildIterator(svc, kIOServicePlane, &child_iter) == KERN_SUCCESS) {
                    io_registry_entry_t child = 0;
                    while ((child = IOIteratorNext(child_iter)) != 0) {
                        CFTypeRef creator_ref = IORegistryEntryCreateCFProperty(child, CFSTR("IOUserClientCreator"), kCFAllocatorDefault, 0);
                        uint32_t cpid = 0;
                        bool matched = false;
                        if (creator_ref) {
                            if (CFGetTypeID(creator_ref) == CFStringGetTypeID()) {
                                matched = kephalParseCreatorPid((CFStringRef)creator_ref, &cpid);
                            }
                            CFRelease(creator_ref);
                        }
                        if (matched) {
                            KephalMacProcSample *target = NULL;
                            for (size_t k = 0; k < out_count; k++) {
                                if (out_buf[k].pid == cpid) {
                                    target = &out_buf[k];
                                    break;
                                }
                            }
                            if (target) {
                                target->has_gpu = 1;
                                CFTypeRef usage_ref = IORegistryEntryCreateCFProperty(child, CFSTR("AppUsage"), kCFAllocatorDefault, 0);
                                if (usage_ref) {
                                    if (CFGetTypeID(usage_ref) == CFArrayGetTypeID()) {
                                        CFArrayRef arr = (CFArrayRef)usage_ref;
                                        CFIndex cnt = CFArrayGetCount(arr);
                                        for (CFIndex u = 0; u < cnt; u++) {
                                            CFTypeRef item = CFArrayGetValueAtIndex(arr, u);
                                            if (item && CFGetTypeID(item) == CFDictionaryGetTypeID()) {
                                                int64_t gpu_ns = 0;
                                                if (kephalCfDictI64((CFDictionaryRef)item, CFSTR("accumulatedGPUTime"), &gpu_ns) && gpu_ns > 0) {
                                                    target->gpu_time_ns += (uint64_t)gpu_ns;
                                                }
                                            }
                                        }
                                    }
                                    CFRelease(usage_ref);
                                }
                            }
                        }
                        IOObjectRelease(child);
                    }
                    IOObjectRelease(child_iter);
                }
                IOObjectRelease(svc);
            }
            IOObjectRelease(accel_iter);
        }

        return out_count;
    }
}
