// Run with zig build test-macos-window. Exercise the real AppKit event pump
// without sleeping a physical display, locking the Mac or taking keyboard focus.
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>

static CGDirectDisplayID sleepingDisplay;
static bool locked;
static bool onConsole = true;

static CFDictionaryRef testSession(void) {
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
static void pointer(void *ctx, int32_t x, int32_t y) {}
static void focus(void *ctx, bool focused) {}
static void button(void *ctx, int32_t x, int32_t y, uint8_t btn, bool down) {}
static void scroll(void *ctx, int32_t x, int32_t y, float dx, float dy, bool precise, bool ended) {}
static void key(void *ctx, uint32_t code, uint8_t scan, bool extended, bool repeated,
                bool shift, bool ctrl, bool alt, bool super_mod, bool down) {}
static void text(void *ctx, const uint8_t *bytes, size_t len) {}
static void compose(void *ctx, const uint8_t *bytes, size_t len, size_t caret) {}
static CGSize zoomBacking;
static void resize(void *ctx, uint32_t width, uint32_t height) {
    KephalMacWindow *w = *(KephalMacWindow **)ctx;
    if (!w || !w->in_live_resize) return;
    CHECK(!w->metal_layer.presentsWithTransaction);
    CHECK(width == round(w->view.bounds.size.width * windowScale(w)));
    CHECK(height == round(w->view.bounds.size.height * windowScale(w)));
    CGSize backing = w->metal_layer.drawableSize;
    CHECK(width <= backing.width && height <= backing.height);
    if (zoomBacking.width == 0) zoomBacking = backing;
    CHECK(CGSizeEqualToSize(backing, zoomBacking));
}

static void notify(KephalMacWindow *w, uint8_t kind) {
    kephal_macos_test_post_workspace_notification(kind);
    kephal_macos_window_pump(w);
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
        const int64_t due = nowNs() + 1000000000LL / hz;
        bool ready = false;
        while (nowNs() < due + 500000000LL) {
            // Unrelated input must not keep pushing the timeout into the future.
            kephal_macos_window_post_wake(w);
            ready = kephal_macos_window_wait_range(w, due, MIN(24, hz), hz, hz);
            if (ready) break;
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
        };
        w = kephal_macos_window_open(&cb, true, NULL, NULL);
        CHECK(w);
        w->window.acceptsMouseMovedEvents = NO;
        kephal_macos_window_pump(w);
        setWindowMinimum(w->window);
        CHECK(NSEqualSizes(w->window.minSize, NSMakeSize(740.0, 560.0)));
        CHECK(!isWindowSuspended(w));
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
        const NSRect original = w->window.frame;
        kephal_macos_window_caption(w, 1);
        CHECK(w->window.isZoomed);
        zoomBacking = CGSizeZero;
        kephal_macos_window_caption(w, 1);
        CHECK(NSEqualRects(w->window.frame, original));
        CHECK(CGSizeEqualToSize(w->content_pixels, w->metal_layer.drawableSize));
        kephal_macos_window_close(w);
        puts("macOS display link, sleep, session, screen change and zoom checks passed");
    }
}
