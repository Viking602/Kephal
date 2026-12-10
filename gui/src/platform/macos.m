#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static const short KEPHAL_WAKE_SUBTYPE = 0x4B57;
static const short KEPHAL_TIMER_SUBTYPE = 0x4B54;

typedef struct KephalMacCallbacks {
    void *ctx;
    void (*on_pointer_move)(void *ctx, int32_t x, int32_t y);
    void (*on_pointer_button)(void *ctx, int32_t x, int32_t y, uint8_t button, bool down);
    void (*on_pointer_leave)(void *ctx);
    void (*on_scroll)(void *ctx, int32_t x, int32_t y, float dx, float dy);
    void (*on_key)(void *ctx, uint32_t code, uint8_t scan, bool extended, bool repeated, bool shift, bool ctrl, bool alt, bool super_mod, bool down);
    void (*on_text)(void *ctx, const uint8_t *bytes, size_t len);
    void (*on_ime_composition)(void *ctx, const uint8_t *bytes, size_t len, size_t caret);
    void (*on_ime_commit)(void *ctx, const uint8_t *bytes, size_t len);
    void (*on_ime_end)(void *ctx);
    void (*on_resize)(void *ctx, uint32_t w, uint32_t h);
    void (*on_dpi_change)(void *ctx, uint32_t dpi);
    void (*on_focus_change)(void *ctx, bool focused);
    void (*on_file_drop)(void *ctx, const char *const *paths, size_t count);
    void (*on_close_requested)(void *ctx);
    void (*on_wake)(void *ctx);
    bool (*is_caption_point)(void *ctx, float dip_x, float dip_y);
} KephalMacCallbacks;

@class KephalContentView;
@class KephalWindowDelegate;

typedef struct KephalMacWindow {
    NSWindow *window;
    KephalContentView *view;
    KephalWindowDelegate *delegate;
    CAMetalLayer *metal_layer;
    KephalMacCallbacks cb;
    NSRect ime_caret_px;
    bool has_ime_caret;
    uint32_t dpi;
    uint32_t refresh_hz;
    bool closed;
    bool timer_fired;
    bool appearance_changed;
    int64_t timer_deadline_ns;
    dispatch_source_t wake_timer;
    NSInteger window_id;
    id appearance_observer;
} KephalMacWindow;

static NSInteger g_next_window_id = 1;
void kephal_macos_window_post_wake(KephalMacWindow *w);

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

static void syncMetalLayer(KephalMacWindow *w) {
    if (!w || !w->view || !w->metal_layer) return;
    CGFloat scale = windowScale(w);
    NSRect bounds = ((NSView *)w->view).bounds;
    CGFloat pw = round(bounds.size.width * scale);
    CGFloat ph = round(bounds.size.height * scale);
    if (pw < 0) pw = 0;
    if (ph < 0) ph = 0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    w->metal_layer.contentsScale = scale;
    w->metal_layer.drawableSize = CGSizeMake(pw, ph);
    [CATransaction commit];
    w->dpi = (uint32_t)llround(scale * 96.0);
    if (w->window.screen) w->refresh_hz = screenRefreshHz(w->window.screen);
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
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}

- (CALayer *)makeBackingLayer {
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.opaque = YES;
    layer.framebufferOnly = NO;
    layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    return layer;
}

- (BOOL)isFlipped { return YES; }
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
    [self.window makeFirstResponder:self];
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (w->cb.is_caption_point && w->cb.is_caption_point(w->cb.ctx, (float)pt.x, (float)pt.y)) {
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
    int32_t x = 0, y = 0;
    [self eventPixelPoint:event outX:&x outY:&y];
    float dx = (float)event.scrollingDeltaX;
    float dy = (float)event.scrollingDeltaY;
    if (event.hasPreciseScrollingDeltas) {
        dx /= 40.0f;
        dy /= 40.0f;
    }
    if (dx == 0.0f && dy == 0.0f) return;
    w->cb.on_scroll(w->cb.ctx, x, y, dx, dy);
}

- (void)keyDown:(NSEvent *)event {
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;

    NSEventModifierFlags mods = event.modifierFlags;
    bool shift = (mods & NSEventModifierFlagShift) != 0;
    bool raw_ctrl = (mods & NSEventModifierFlagControl) != 0;
    bool cmd = (mods & NSEventModifierFlagCommand) != 0;
    bool alt = (mods & NSEventModifierFlagOption) != 0;
    bool extended = false;
    uint32_t vk = macKeyCodeToVk(event.keyCode, &extended);

    if (cmd && !raw_ctrl && !alt && !shift) {
        if (vk == 'Q' || vk == 'W') {
            w->cb.on_close_requested(w->cb.ctx);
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
    if (w && !w->closed) w->cb.on_close_requested(w->cb.ctx);
    return NO;
}

- (void)windowDidResize:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    positionTrafficLights(w);
    syncMetalLayer(w);
    w->cb.on_resize(w->cb.ctx, (uint32_t)w->metal_layer.drawableSize.width, (uint32_t)w->metal_layer.drawableSize.height);
}

- (void)windowDidEndLiveResize:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) positionTrafficLights(w);
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        positionTrafficLights(w);
        w->cb.on_wake(w->cb.ctx);
    }
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) w->cb.on_wake(w->cb.ctx);
}

- (void)windowDidChangeBackingProperties:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    uint32_t old_dpi = w->dpi;
    syncMetalLayer(w);
    if (w->dpi != old_dpi) w->cb.on_dpi_change(w->cb.ctx, w->dpi);
    w->cb.on_resize(w->cb.ctx, (uint32_t)w->metal_layer.drawableSize.width, (uint32_t)w->metal_layer.drawableSize.height);
}

- (void)windowDidChangeScreen:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (!w || w->closed) return;
    syncMetalLayer(w);
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        positionTrafficLights(w);
        w->cb.on_focus_change(w->cb.ctx, true);
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) {
        positionTrafficLights(w);
        w->cb.on_focus_change(w->cb.ctx, false);
    }
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
    (void)notification;
    kephal_macos_window_post_wake(self.owner);
}

- (void)applicationDidChangeScreenParameters:(NSNotification *)notification {
    [self windowDidChangeScreen:notification];
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) w->cb.on_wake(w->cb.ctx);
}

- (void)windowDidExpose:(NSNotification *)notification {
    (void)notification;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) w->cb.on_wake(w->cb.ctx);
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    KephalMacWindow *w = self.owner;
    if (w && !w->closed) w->cb.on_close_requested(w->cb.ctx);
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

static void ensureAppInitialized(bool smoke) {
    static bool initialized = false;
    [NSApplication sharedApplication];
    if (!initialized) {
        [NSApp setActivationPolicy:smoke ? NSApplicationActivationPolicyAccessory : NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];
        initialized = true;
    } else if (!smoke) {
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

KephalMacWindow *kephal_macos_window_open(const KephalMacCallbacks *cb, bool smoke, uint32_t *out_dpi, uint32_t *out_hz) {
    @autoreleasepool {
        ensureAppInitialized(smoke);
        KephalMacWindow *w = (KephalMacWindow *)calloc(1, sizeof(KephalMacWindow));
        if (!w) return NULL;
        w->cb = *cb;
        w->window_id = g_next_window_id++;

        CGFloat initW = smoke ? 800.0 : 1600.0;
        CGFloat initH = smoke ? 570.0 : 1020.0;
        if (!smoke && NSScreen.mainScreen) {
            NSRect vis = NSScreen.mainScreen.visibleFrame;
            if (vis.size.width > 0 && vis.size.height > 0) {
                initW = fmax(740.0, fmin(initW, floor(vis.size.width * 0.92)));
                initH = fmax(560.0, fmin(initH, floor(vis.size.height * 0.90)));
            }
        }
        NSRect frame = NSMakeRect(0, 0, initW, initH);
        NSWindowStyleMask style = NSWindowStyleMaskTitled |
                                  NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable |
                                  NSWindowStyleMaskResizable |
                                  NSWindowStyleMaskFullSizeContentView;
        NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                    styleMask:style
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        if (!win) {
            free(w);
            return NULL;
        }
        win.title = @"Kephal";
        win.titlebarAppearsTransparent = YES;
        win.titleVisibility = NSWindowTitleHidden;
        win.releasedWhenClosed = NO;
        win.acceptsMouseMovedEvents = YES;
        win.minSize = NSMakeSize(740.0, 560.0);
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
        w->metal_layer = (CAMetalLayer *)view.layer;
        w->refresh_hz = screenRefreshHz(win.screen ? win.screen : NSScreen.mainScreen);
        positionTrafficLights(w);
        syncMetalLayer(w);

        __weak KephalWindowDelegate *weakDel = delegate;
        w->appearance_observer = [[NSDistributedNotificationCenter defaultCenter]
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

        [win center];
        if (smoke) {
            [win orderFront:nil];
        } else {
            [win makeKeyAndOrderFront:nil];
            [NSApp activateIgnoringOtherApps:YES];
        }
        [win makeFirstResponder:view];
        positionTrafficLights(w);
        syncMetalLayer(w);

        if (out_dpi) *out_dpi = w->dpi;
        if (out_hz) *out_hz = w->refresh_hz;
        return w;
    }
}

void kephal_macos_window_close(KephalMacWindow *w) {
    if (!w) return;
    @autoreleasepool {
        w->closed = true;
        if (w->wake_timer) {
            dispatch_source_cancel(w->wake_timer);
            w->wake_timer = nil;
        }
        w->timer_deadline_ns = 0;
        if (w->appearance_observer) {
            [[NSDistributedNotificationCenter defaultCenter] removeObserver:w->appearance_observer];
            w->appearance_observer = nil;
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
        w->metal_layer = nil;
        free(w);
    }
}

void *kephal_macos_window_layer(const KephalMacWindow *w) {
    if (!w || !w->metal_layer) return NULL;
    return (__bridge void *)w->metal_layer;
}

void kephal_macos_window_size(const KephalMacWindow *w, uint32_t *out_w, uint32_t *out_h) {
    if (!w || !w->view) {
        if (out_w) *out_w = 0;
        if (out_h) *out_h = 0;
        return;
    }
    CGFloat scale = windowScale((KephalMacWindow *)w);
    NSRect b = w->view.bounds;
    if (out_w) *out_w = (uint32_t)llround(fmax(0.0, b.size.width * scale));
    if (out_h) *out_h = (uint32_t)llround(fmax(0.0, b.size.height * scale));
}

void kephal_macos_window_resize(KephalMacWindow *w, uint32_t width_px, uint32_t height_px) {
    if (!w || !w->window) return;
    @autoreleasepool {
        CGFloat scale = windowScale(w);
        NSSize content = NSMakeSize((CGFloat)width_px / scale, (CGFloat)height_px / scale);
        [w->window setContentSize:content];
        syncMetalLayer(w);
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

bool kephal_macos_window_drawable(const KephalMacWindow *w) {
    return w && w->window.isVisible && !w->window.isMiniaturized &&
           (w->window.occlusionState & NSWindowOcclusionStateVisible) != 0;
}

bool kephal_macos_window_focused(const KephalMacWindow *w) {
    return w && w->window.isKeyWindow;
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
    CGFloat scale = windowScale((KephalMacWindow *)w);
    NSRect frame = w->window.frame;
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
        bool on_screen = false;
        for (NSScreen *scr in NSScreen.screens) {
            if (NSPointInRect(pt, NSInsetRect(scr.visibleFrame, -100, -100))) {
                on_screen = true;
                break;
            }
        }
        if (on_screen) [w->window setFrameOrigin:pt];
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

void kephal_macos_window_pump(KephalMacWindow *w) {
    if (!w || w->closed) return;
    @autoreleasepool {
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
            [NSApp sendEvent:ev];
            if (w->closed) return;
        }
        [NSApp updateWindows];
    }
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

bool kephal_macos_window_wait(KephalMacWindow *w, int64_t frame_due) {
    if (!w || w->closed) return false;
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
        [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:NO];
        if (deadline && w->wake_timer)
            dispatch_source_set_timer(w->wake_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        return frame_due && (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= frame_due;
    }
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

uint8_t *kephal_macos_clipboard_read_image_png(size_t *out_len) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSData *png = [pb dataForType:NSPasteboardTypePNG];
        if (!png) {
            NSData *tiff = [pb dataForType:NSPasteboardTypeTIFF];
            if (tiff) {
                NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiff];
                if (rep) png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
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

bool kephal_macos_notify(const uint8_t *title_bytes, size_t title_len,
                         const uint8_t *body_bytes, size_t body_len,
                         bool mute_sound) {
    @autoreleasepool {
        NSString *title = title_bytes && title_len > 0
            ? [[NSString alloc] initWithBytes:title_bytes length:title_len encoding:NSUTF8StringEncoding]
            : @"Kephal";
        NSString *body = body_bytes && body_len > 0
            ? [[NSString alloc] initWithBytes:body_bytes length:body_len encoding:NSUTF8StringEncoding]
            : @"";
        if (!title) title = @"Kephal";
        if (!body) body = @"";
        // Safe argv pass via AppleScript `on run argv` prevents any script injection.
        NSString *script = mute_sound
            ? @"on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run"
            : @"on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv) sound name \"default\"\nend run";
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
        task.arguments = @[@"-e", script, @"--", title, body];
        NSError *err = nil;
        [task launchAndReturnError:&err];
        return err == nil;
    }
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
