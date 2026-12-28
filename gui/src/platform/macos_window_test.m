// Run with zig build test-macos-window. Exercise the real AppKit event pump
// without sleeping a physical display, locking the Mac or taking keyboard focus.
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>

static CGDirectDisplayID sleepingDisplay;
static bool locked;
static bool onConsole = true;
static unsigned sessionChecks;

static CFDictionaryRef testSession(void) {
    sessionChecks++;
    return (__bridge_retained CFDictionaryRef)@{
        @"CGSSessionScreenIsLocked": @(locked),
        (__bridge NSString *)kCGSessionOnConsoleKey: @(onConsole),
    };
}

// Keep the fakes and access to the private display link in this test binary.
#define CGDisplayIsAsleep(did) (sleepingDisplay == UINT32_MAX || sleepingDisplay == (did))
#define CGSessionCopyCurrentDictionary testSession
#import "macos.m"

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "line %d: %s\n", __LINE__, #expr); exit(1); } } while (0)

static int64_t nowNs(void) { return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void ignore(void *ctx) {}
static int downs, moves, ups;
static void pointer(void *ctx, int32_t x, int32_t y) { moves++; }
static void focus(void *ctx, bool focused) {}
static void button(void *ctx, int32_t x, int32_t y, uint8_t btn, bool down) {
    if (down) downs++; else ups++;
}
static int scrollCalls;
static bool scrollPrecise, scrollEnded;
static float scrollDy;
static void scroll(void *ctx, int32_t x, int32_t y, float dx, float dy, bool precise, bool ended) {
    scrollCalls++;
    scrollPrecise = precise;
    scrollEnded = ended;
    scrollDy = dy;
}

// Send a mock directly to our own view. Nothing is posted to the OS queue.
@interface ScrollInput : NSObject
@property NSPoint locationInWindow;
@property CGFloat scrollingDeltaX, scrollingDeltaY;
@property BOOL hasPreciseScrollingDeltas;
@property NSEventPhase phase, momentumPhase;
@end
@implementation ScrollInput
@end

@interface TitlebarInput : NSObject
@property (nonatomic, weak) NSWindow *window;
@property NSEventType type;
@property NSInteger clickCount;
@property NSPoint locationInWindow;
@end
@implementation TitlebarInput
@end

static bool onControl(void *ctx, float x, float y, bool repeated) {
    return x >= 220 && x < 324 && y >= 16 && y < 44;
}

static void titlebarDrag(KephalMacWindow *w) {
    TitlebarInput *event = [TitlebarInput new];
    event.window = w->window;
    NSRect original = w->window.frame;
    downs = moves = ups = 0;
    // Drag off the track in both directions. The second down in a double
    // click is consumed, including the drag and release that follow it.
    const struct { CGFloat start, end; NSInteger clicks; int delivered; } gestures[] = {
        {246, 360, 1, 1},
        {246, 360, 2, 1},
        {298, 180, 1, 2},
    };
    for (size_t i = 0; i < sizeof(gestures) / sizeof(gestures[0]); i++) {
        event.clickCount = gestures[i].clicks;
        event.type = NSEventTypeLeftMouseDown;
        event.locationInWindow = [w->view convertPoint:NSMakePoint(gestures[i].start, 30) toView:nil];
        CHECK(dispatchTitlebarMouse(w, (id)event));
        event.type = NSEventTypeLeftMouseDragged;
        event.locationInWindow = [w->view convertPoint:NSMakePoint(gestures[i].end, 30) toView:nil];
        CHECK(dispatchTitlebarMouse(w, (id)event));
        event.type = NSEventTypeLeftMouseUp;
        CHECK(dispatchTitlebarMouse(w, (id)event));
        CHECK(downs == gestures[i].delivered && moves == downs && ups == downs);
        CHECK(w->titlebar_capture == TitlebarUncaptured);
        CHECK(NSEqualRects(w->window.frame, original));
    }
    // A fresh gesture in empty caption space goes through AppKit as usual.
    event.clickCount = 1;
    event.type = NSEventTypeLeftMouseDown;
    CHECK(!dispatchTitlebarMouse(w, (id)event));
    event.type = NSEventTypeLeftMouseDragged;
    CHECK(!dispatchTitlebarMouse(w, (id)event));
    event.type = NSEventTypeLeftMouseUp;
    CHECK(!dispatchTitlebarMouse(w, (id)event));
}

static void scrollPreparation(KephalMacWindow *w) {
    ScrollInput *event = [ScrollInput new];
    scrollCalls = 0;
    event.phase = NSEventPhaseMayBegin;
    [w->view scrollWheel:(id)event];
    CHECK(scrollCalls == 0);
    event.hasPreciseScrollingDeltas = YES;
    [w->view scrollWheel:(id)event];
    CHECK(scrollCalls == 1 && scrollPrecise && !scrollEnded && scrollDy == 0);
    event.phase = NSEventPhaseChanged;
    [w->view scrollWheel:(id)event];
    CHECK(scrollCalls == 1);
    event.scrollingDeltaY = -20;
    [w->view scrollWheel:(id)event];
    CHECK(scrollCalls == 2 && !scrollEnded && scrollDy == -0.5f);
    event.scrollingDeltaY = 0;
    event.phase = NSEventPhaseCancelled;
    [w->view scrollWheel:(id)event];
    CHECK(scrollCalls == 3 && scrollEnded && scrollDy == 0);
}
static void key(void *ctx, uint32_t code, uint8_t scan, bool extended, bool repeated,
                bool shift, bool ctrl, bool alt, bool super_mod, bool down) {}
static void text(void *ctx, const uint8_t *bytes, size_t len) {}
static void compose(void *ctx, const uint8_t *bytes, size_t len, size_t caret) {}
static void resize(void *ctx, uint32_t width, uint32_t height) {
    KephalMacWindow *w = *(KephalMacWindow **)ctx;
    if (!w || !w->in_live_resize) return;
    CHECK(w->root_layer == w->view.layer);
    CHECK(w->root_layer.contentsScale == windowScale(w));
    CHECK(width == round(w->view.bounds.size.width * windowScale(w)));
    CHECK(height == round(w->view.bounds.size.height * windowScale(w)));
    CHECK(CGSizeEqualToSize(w->content_pixels, CGSizeMake(width, height)));
}

static void notify(KephalMacWindow *w, uint8_t kind) {
    kephal_macos_test_post_workspace_notification(kind);
    kephal_macos_window_pump(w);
}

static IOSurfaceRef testSurface(NSUInteger width, NSUInteger height) {
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (__bridge NSString *)kIOSurfaceWidth: @(width),
        (__bridge NSString *)kIOSurfaceHeight: @(height),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @4,
        (__bridge NSString *)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
    });
    CHECK(surface);
    return surface;
}

static void zoomWithRetainedContent(KephalMacWindow *w) {
    CALayer *root = w->view.layer;
    CHECK(root && root == w->root_layer && root.opaque);
    CHECK(kephal_macos_window_layer(w) == (__bridge void *)root);
    const NSRect original = w->window.frame;
    const CGSize originalPixels = w->content_pixels;
    IOSurfaceRef surface = testSurface(32, 32);
    CALayer *tile = [CALayer layer];
    tile.contents = (__bridge id)surface;
    tile.contentsScale = windowScale(w);
    tile.frame = CGRectMake(0, 0, 32 / tile.contentsScale, 32 / tile.contentsScale);
    CALayer *overlay = [CALayer layer];
    overlay.zPosition = 30;
    [root addSublayer:tile];
    [root addSublayer:overlay];
    for (unsigned i = 0; i < 2; i++) {
        kephal_macos_window_caption(w, 1);
        if (i == 0) CHECK(w->window.isZoomed);
        uint32_t width, height;
        kephal_macos_window_size(w, &width, &height);
        CHECK(width == round(w->view.bounds.size.width * windowScale(w)));
        CHECK(height == round(w->view.bounds.size.height * windowScale(w)));
        CHECK(root == w->view.layer && root == w->root_layer);
        CHECK(root.contentsScale == windowScale(w));
        CHECK(tile.superlayer == root && overlay.superlayer == root);
        CHECK(tile.contents == (__bridge id)surface);
    }
    CHECK(NSEqualRects(w->window.frame, original));
    CHECK(CGSizeEqualToSize(w->content_pixels, originalPixels));
    [tile removeFromSuperlayer];
    [overlay removeFromSuperlayer];
    CFRelease(surface);
}

static void lostWake(KephalMacWindow *w, uint8_t sleepKind) {
    sleepingDisplay = UINT32_MAX;
    notify(w, sleepKind);
    CHECK(isWindowSuspended(w) && !kephal_macos_window_drawable(w));
    kephal_macos_window_take_surface_invalidated(w);
    // No explicit wake, no click and no application work. A late timer only
    // bounds the test if the suspended wait regresses to sleeping forever.
    sleepingDisplay = 0;
    const int64_t start = nowNs();
    kephal_macos_window_schedule_wake_ns(w, 3000000000LL);
    while (isWindowSuspended(w) && nowNs() - start < 2500000000LL) {
        kephal_macos_window_wait(w, 0);
        kephal_macos_window_pump(w);
    }
    CHECK(!isWindowSuspended(w) && !kephal_macos_window_take_timer_fired(w));
    CHECK(kephal_macos_window_take_surface_invalidated(w));
    kephal_macos_window_cancel_wake(w);
}

static void displayChecksDuringScrolling(KephalMacWindow *w) {
    const uint32_t hz = w->refresh_hz;
    w->refresh_hz = 0;
    uint32_t width, height;
    kephal_macos_window_size(w, &width, &height);
    CHECK(width && height && w->refresh_hz == 0);
    syncContentLayer(w);
    CHECK(w->refresh_hz == hz);
    w->vsync_confirmed = true;
    w->last_vsync_ns = nowNs();
    w->next_display_check_ns = 1;
    unsigned before = sessionChecks;
    reconcileDisplayState(w);
    CHECK(sessionChecks == before);
    // Explicit changes always bypass the fast path, even in the same frame.
    w->next_display_check_ns = 0;
    reconcileDisplayState(w);
    CHECK(sessionChecks == before + 1);
    w->next_display_check_ns = 1;
    w->last_vsync_ns = nowNs() - 500000000LL;
    reconcileDisplayState(w);
    CHECK(sessionChecks == before + 2);
    w->vsync_confirmed = false;
    w->last_vsync_ns = 0;
}

static void queuedVsync(KephalMacWindow *w) {
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14.0, *)) {
        const uint32_t hz = w->refresh_hz;
        if (hz < 2) return;
        const uint32_t rate = MIN(30, hz / 2);
        const int64_t period = 1000000000LL / rate;
        CHECK(syncDisplayLink(w, MIN(24, rate), hz, rate));
        // Deliver a tick during an ordinary event pump at a capped frame rate.
        // Prevent a second hardware callback from masking a dropped tick.
        const int64_t due = nowNs();
        [w->display_link_target onDisplayLink:w->display_link];
        w->display_link_target.owner = NULL;
        CHECK(w->vsync_fired);
        kephal_macos_window_post_wake(w);
        CHECK(kephal_macos_window_wait_range(w, due, MIN(24, rate), hz, rate));
        CHECK(!w->vsync_fired && w->vsync_due_ns == w->last_vsync_ns + period);
        CHECK(!kephal_macos_window_wait_range(w, nowNs() + period, MIN(24, rate), hz, rate));
        invalidateDisplayLink(w);
        kephal_macos_window_pump(w);
    }
#endif
}

static void highRateVsync(KephalMacWindow *w) {
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14.0, *)) {
        const uint32_t saved_hz = w->refresh_hz;
        const uint32_t hz = 120;
        const int64_t period = 1000000000LL / hz;
        CHECK(syncDisplayLink(w, 80, hz, hz));
        w->display_link_target.owner = NULL;
        w->refresh_hz = hz;
        w->vsync_confirmed = true;
        w->last_vsync_ns = nowNs();
        w->vsync_fired = false;
        // A pending application wake must still win over the next frame.
        kephal_macos_window_schedule_wake_ns(w, 1000000LL);
        const int64_t guard = nowNs() + 500000000LL;
        while (!w->timer_fired && nowNs() < guard) {
            CHECK(!kephal_macos_window_wait_range(w, guard, 80, hz, hz));
            kephal_macos_window_pump(w);
        }
        CHECK(kephal_macos_window_take_timer_fired(w));
        CHECK(kephal_macos_window_display_link_active(w));

        // Model a late callback. The frame can be released before the link
        // times out, and the callback cannot release it again.
        w->refresh_hz = hz;
        const int64_t due = nowNs() - period / 4;
        w->last_vsync_ns = due - period;
        CHECK(kephal_macos_window_wait_range(w, due, 80, hz, hz));
        CHECK(w->skip_until_ns >= due + period / 2);
        CHECK(kephal_macos_window_display_link_active(w));
        w->display_link_target.owner = w;
        w->skip_until_ns = nowNs() + 1000000000LL;
        [w->display_link_target onDisplayLink:w->display_link];
        CHECK(!w->vsync_fired && w->last_vsync_ns >= due);
        w->skip_until_ns = nowNs();
        [w->display_link_target onDisplayLink:w->display_link];
        CHECK(w->vsync_fired && w->skip_until_ns == 0);
        w->skip_until_ns = nowNs() + period;
        pauseDisplayLink(w);
        CHECK(!w->vsync_fired && !w->skip_until_ns);
        invalidateDisplayLink(w);
        w->refresh_hz = saved_hz;
    }
#endif
}

static void stalledVsync(KephalMacWindow *w) {
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14.0, *)) {
        const uint32_t hz = w->refresh_hz;
        CHECK(syncDisplayLink(w, MIN(24, hz), hz, hz));
        // Simulate a once-working link that silently stopped delivering ticks.
        w->display_link_target.owner = NULL;
        w->vsync_confirmed = true;
        w->vsync_fired = false;
        w->last_vsync_ns = nowNs();
        const int64_t period = 1000000000LL / hz;
        const int64_t due = nowNs() + period;
        int64_t frame_due = due;
        bool ready = false;
        while (nowNs() < due + 500000000LL) {
            // Unrelated input must not keep pushing the timeout into the future.
            kephal_macos_window_post_wake(w);
            ready = kephal_macos_window_wait_range(w, frame_due, MIN(24, hz), hz, hz);
            if (ready && !kephal_macos_window_display_link_active(w)) break;
            if (ready) frame_due = nowNs() + period;
            kephal_macos_window_pump(w);
            [NSThread sleepForTimeInterval:0.002];
        }
        CHECK(ready && nowNs() >= due && !kephal_macos_window_display_link_active(w));
        CHECK(syncDisplayLink(w, MIN(24, hz), hz, hz) && w->display_link_target.owner == w);
        invalidateDisplayLink(w);
    }
#endif
}

int main(void) {
    @autoreleasepool {
        KephalMacWindow *w = NULL;
        KephalMacCallbacks cb = {
            .ctx = &w, .on_wake = ignore, .on_close_requested = ignore, .on_resize = resize,
            .on_focus_change = focus, .on_pointer_move = pointer, .on_pointer_leave = ignore,
            .on_pointer_button = button, .on_scroll = scroll, .on_key = key, .on_text = text,
            .on_ime_end = ignore, .on_ime_commit = text, .on_ime_composition = compose,
            .titlebar_control_click = onControl,
        };
        w = kephal_macos_window_open(&cb, true, NULL, NULL);
        CHECK(w);
        w->window.acceptsMouseMovedEvents = NO;
        kephal_macos_window_pump(w);
        setWindowMinimum(w->window);
        CHECK(NSEqualSizes(w->window.minSize, NSMakeSize(740.0, 560.0)));
        CHECK(!isWindowSuspended(w));
        titlebarDrag(w);
        scrollPreparation(w);
        displayChecksDuringScrolling(w);
        queuedVsync(w);
        highRateVsync(w);
        stalledVsync(w);
        lostWake(w, 2);
        lostWake(w, 4);

        locked = true;
        notify(w, 3);
        CHECK(isWindowSuspended(w));
        locked = false;
        onConsole = false;
        notify(w, 5);
        CHECK(isWindowSuspended(w));
        onConsole = true;
        notify(w, 1);
        CHECK(!isWindowSuspended(w));

        if (NSScreen.screens.count > 1) {
            sleepingDisplay = currentDisplayID(w);
            notify(w, 6);
            CHECK(currentDisplayID(w) != sleepingDisplay && !isWindowSuspended(w));
            sleepingDisplay = 0;
            notify(w, 6);
        }
        zoomWithRetainedContent(w);
        kephal_macos_window_close(w);
        puts("macOS display link, high refresh, sleep, session, screen change and retained tile zoom checks passed");
    }
}
