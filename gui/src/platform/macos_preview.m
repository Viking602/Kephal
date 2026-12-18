// Included by macos.m. The overlay lives in the workbench's Metal-backed content view.
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/CATransaction.h>

// The daemon supplies only owned IDs. Never follow a recycled ID onto a physical
// screen or a mirror. These are the CGVirtualDisplay identifiers set by cua-driver.
static BOOL isAgentScreen(CGDirectDisplayID did) {
    return did && CGDisplayIsOnline(did) && !CGDisplayIsMain(did) &&
           !CGDisplayIsInMirrorSet(did) && CGDisplayVendorNumber(did) == 0x0505 &&
           CGDisplayModelNumber(did) == 0x5678;
}

API_AVAILABLE(macos(12.3))
@interface KephalAgentPreview : NSView <SCStreamOutput, SCStreamDelegate>
@property(nonatomic) CGDirectDisplayID displayID;
@property(nonatomic) BOOL zh, dismissed, expanded;
@property(nonatomic) CGFloat aspect;
@property(nonatomic) NSPoint inset, dragOrigin, dragInset;
@property(nonatomic, strong) CALayer *picture;
@property(nonatomic, strong) SCStream *stream;
@property(nonatomic, strong) NSButton *pauseButton, *zoomButton, *retryButton;
@property(nonatomic, strong) NSTextField *message;
@property(nonatomic, strong) NSStackView *status;
@property(nonatomic, strong) NSTextField *title;
@end

@implementation KephalAgentPreview
- (NSButton *)button:(NSString *)symbol name:(NSString *)name action:(SEL)action offset:(CGFloat)offset {
    NSButton *button = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:name]
                                         target:self action:action];
    button.frame = NSMakeRect(self.bounds.size.width - offset, self.bounds.size.height - 32, 28, 28);
    button.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    button.bordered = NO;
    button.refusesFirstResponder = YES;
    button.contentTintColor = NSColor.secondaryLabelColor;
    button.toolTip = name;
    button.accessibilityLabel = name;
    [self addSubview:button];
    return button;
}

- (instancetype)initWithDisplay:(CGDirectDisplayID)did index:(NSUInteger)index zh:(BOOL)zh {
    self = [super initWithFrame:NSMakeRect(0, 0, 420, 300)];
    if (!self) return nil;
    self.displayID = did;
    self.zh = zh;
    CGSize size = CGDisplayBounds(did).size;
    self.aspect = MAX(0.8, MIN(2.4, size.width / MAX(1, size.height)));
    self.inset = NSMakePoint(0, (index % 5) * 40);
    self.wantsLayer = YES;
    self.layer.cornerRadius = 14;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 1;
    self.layer.shadowOpacity = 0.16;
    self.layer.shadowRadius = 14;
    self.layer.shadowOffset = CGSizeMake(0, -4);

    self.picture = [CALayer layer];
    self.picture.contentsGravity = kCAGravityResizeAspect;
    self.picture.cornerRadius = 9;
    self.picture.masksToBounds = YES;
    [self.layer addSublayer:self.picture];

    NSString *name = [NSString stringWithFormat:zh ? @"智能体桌面 · %u" : @"Agent Desktop · %u", did];
    [self setAccessibilityElement:YES];
    [self setAccessibilityRole:NSAccessibilityGroupRole];
    self.accessibilityLabel = name;
    NSImageView *icon = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"display" accessibilityDescription:nil]];
    icon.contentTintColor = [NSColor colorWithSRGBRed:0.04 green:0.59 blue:0.52 alpha:1];
    icon.frame = NSMakeRect(13, 274, 17, 16);
    icon.autoresizingMask = NSViewMinYMargin;
    [self addSubview:icon];
    self.title = [NSTextField labelWithString:name];
    self.title.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    self.title.frame = NSMakeRect(35, 274, 285, 16);
    self.title.lineBreakMode = NSLineBreakByTruncatingTail;
    self.title.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [self addSubview:self.title];

    self.message = [NSTextField wrappingLabelWithString:@""];
    self.message.textColor = NSColor.secondaryLabelColor;
    self.message.alignment = NSTextAlignmentCenter;
    self.message.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    self.retryButton = [NSButton buttonWithTitle:@"" target:self action:@selector(retry:)];
    self.retryButton.bezelStyle = NSBezelStyleRounded;
    self.retryButton.refusesFirstResponder = YES;
    self.status = [NSStackView stackViewWithViews:@[self.message, self.retryButton]];
    self.status.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.status.alignment = NSLayoutAttributeCenterX;
    self.status.spacing = 12;
    self.status.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.status];
    [NSLayoutConstraint activateConstraints:@[
        [self.status.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [self.status.centerYAnchor constraintEqualToAnchor:self.centerYAnchor constant:-15],
        [self.message.widthAnchor constraintEqualToAnchor:self.widthAnchor constant:-32],
    ]];

    self.pauseButton = [self button:@"pause.fill" name:@"" action:@selector(togglePause:) offset:94];
    [self setPausedIcon:NO];
    self.zoomButton = [self button:@"arrow.up.left.and.arrow.down.right" name:zh ? @"放大预览" : @"Enlarge preview"
                            action:@selector(toggleZoom:) offset:65];
    [self button:@"xmark" name:zh ? @"关闭预览" : @"Close preview" action:@selector(close) offset:36];
    return self;
}

// The workbench uses top-left logical points. Keep the card in the conversation,
// using the right margin when possible and the space above the composer otherwise.
- (void)place {
    KephalContentView *host = (KephalContentView *)self.superview;
    NSRect area = NSInsetRect(NSIntersectionRect(host.previewArea, host.bounds), 16, 16);
    NSRect dock = host.previewDock;
    if (!NSIsEmptyRect(dock)) dock = NSInsetRect(dock, -12, -12);
    CGFloat width = MIN(self.expanded ? 660 : 420, area.size.width);
    CGFloat side = NSMaxX(area) - NSMaxX(dock);
    if (!self.expanded && !NSIsEmptyRect(dock) && side >= 270) width = MIN(width, side);
    CGFloat height = MIN(ceil((width - 12) / self.aspect) + 42, area.size.height);
    CGFloat x = MAX(NSMinX(area), NSMaxX(area) - width - self.inset.x);
    CGFloat y = MAX(NSMinY(area), NSMaxY(area) - height - self.inset.y);
    if (NSIntersectsRect(NSMakeRect(x, y, width, height), dock)) {
        height = MIN(height, NSMinY(dock) - NSMinY(area));
        y = MIN(y, NSMinY(dock) - height);
    }
    self.hidden = width < 220 || height < 128;
    if (self.hidden) return;
    self.frame = NSMakeRect(floor(x), floor(y), floor(width), floor(height));
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.picture.frame = NSMakeRect(6, 6, self.bounds.size.width - 12, self.bounds.size.height - 42);
    BOOL dark = host.previewDark > 0;
    self.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    self.layer.backgroundColor = [NSColor colorWithWhite:dark ? 0.15 : 1 alpha:1].CGColor;
    self.layer.borderColor = [NSColor colorWithWhite:dark ? 1 : 0 alpha:dark ? 0.18 : 0.1].CGColor;
    [CATransaction commit];
}

- (void)toggleZoom:(id)sender {
    self.expanded = !self.expanded;
    NSString *name = self.expanded ? (self.zh ? @"缩小预览" : @"Shrink preview") : (self.zh ? @"放大预览" : @"Enlarge preview");
    self.zoomButton.image = [NSImage imageWithSystemSymbolName:self.expanded ? @"arrow.down.right.and.arrow.up.left" : @"arrow.up.left.and.arrow.down.right"
                                     accessibilityDescription:name];
    self.zoomButton.accessibilityLabel = self.zoomButton.toolTip = name;
    [self place];
}

- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];
    return !hit || [hit isKindOfClass:NSButton.class] ? hit : self;
}

- (void)mouseDown:(NSEvent *)event {
    if (event.clickCount == 2) [self toggleZoom:nil];
    self.dragOrigin = event.locationInWindow;
    // Auto-placement may have lifted the card above the input area.
    NSRect area = NSInsetRect(((KephalContentView *)self.superview).previewArea, 16, 16);
    self.dragInset = NSMakePoint(NSMaxX(area) - NSMaxX(self.frame), NSMaxY(area) - NSMaxY(self.frame));
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint p = event.locationInWindow;
    NSSize area = ((KephalContentView *)self.superview).previewArea.size;
    self.inset = NSMakePoint(MAX(0, MIN(area.width - 32 - self.frame.size.width, self.dragInset.x + self.dragOrigin.x - p.x)),
                             MAX(0, MIN(area.height - 32 - self.frame.size.height, self.dragInset.y + p.y - self.dragOrigin.y)));
    [self place];
}

- (void)mouseUp:(NSEvent *)event {}
- (void)scrollWheel:(NSEvent *)event {}
- (void)rightMouseDown:(NSEvent *)event {}
- (void)rightMouseUp:(NSEvent *)event {}

- (void)setPausedIcon:(BOOL)paused {
    NSString *name = paused ? (self.zh ? @"继续预览" : @"Resume preview") : (self.zh ? @"暂停预览" : @"Pause preview");
    self.pauseButton.image = [NSImage imageWithSystemSymbolName:paused ? @"play.fill" : @"pause.fill"
                                      accessibilityDescription:name];
    self.pauseButton.toolTip = name;
    self.pauseButton.accessibilityLabel = name;
}

- (void)stop {
    SCStream *stream = self.stream;
    self.stream = nil;
    [stream stopCaptureWithCompletionHandler:nil];
}

- (void)close {
    self.dismissed = YES;
    [self stop];
    self.picture.contents = nil;
    [self removeFromSuperview];
}

- (void)togglePause:(id)sender {
    if (self.stream) {
        [self stop];
        [self setPausedIcon:YES];
    } else {
        [self start];
    }
}

- (void)retry:(id)sender {
    // Only an explicit user gesture may bring up the system permission UI.
    if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) {
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
        return;
    }
    [self start];
}

- (void)showError {
    if (self.dismissed) return;
    [self stop];
    self.picture.contents = nil;
    self.picture.backgroundColor = nil;
    self.pauseButton.hidden = YES;
    BOOL permitted = CGPreflightScreenCaptureAccess();
    self.message.stringValue = permitted
        ? (self.zh ? @"无法预览虚拟显示器" : @"Virtual display preview unavailable")
        : (self.zh ? @"允许 Kephal 录制屏幕以预览智能体桌面" : @"Allow screen recording for Kephal to preview the agent desktop.");
    self.retryButton.title = permitted ? (self.zh ? @"重试" : @"Retry") : (self.zh ? @"允许屏幕录制…" : @"Allow Screen Recording…");
    self.retryButton.hidden = NO;
    self.message.hidden = NO;
}

- (void)start {
    if (self.dismissed || self.stream || !isAgentScreen(self.displayID)) return;
    if (!CGPreflightScreenCaptureAccess()) {
        [self showError];
        return;
    }
    self.retryButton.hidden = YES;
    self.pauseButton.hidden = NO;
    self.pauseButton.enabled = NO;
    self.message.stringValue = self.zh ? @"正在连接…" : @"Connecting…";
    self.message.hidden = self.picture.contents != nil;
    __weak KephalAgentPreview *weakSelf = self;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                KephalAgentPreview *panel = weakSelf;
                if (!panel || panel.dismissed || !isAgentScreen(panel.displayID)) return;
                for (SCDisplay *display in content.displays) {
                    if (display.displayID == panel.displayID) {
                        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
                        [panel capture:filter size:CGSizeMake(display.width, display.height)];
                        return;
                    }
                }
                [panel showError];
            });
        }];
}

- (void)capture:(SCContentFilter *)filter size:(CGSize)size {
    SCStreamConfiguration *config = [SCStreamConfiguration new];
    CGFloat scale = MIN(1, 1280.0 / MAX(size.width, size.height));
    config.width = round(size.width * scale);
    config.height = round(size.height * scale);
    config.pixelFormat = kCVPixelFormatType_32BGRA;
    config.minimumFrameInterval = CMTimeMake(1, 15);
    config.queueDepth = 3;
    config.showsCursor = YES;
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
    if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_get_main_queue() error:nil]) {
        [self showError];
        return;
    }
    self.stream = stream;
    __weak KephalAgentPreview *weakSelf = self;
    [stream startCaptureWithCompletionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            KephalAgentPreview *panel = weakSelf;
            if (panel.stream != stream) {
                if (!error) [stream stopCaptureWithCompletionHandler:nil];
            } else if (error) {
                [panel showError];
            } else {
                [panel setPausedIcon:NO];
                panel.pauseButton.enabled = YES;
            }
        });
    }];
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.stream == stream) [self showError];
    });
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (stream != self.stream || type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    NSNumber *status = attachments.firstObject[SCStreamFrameInfoStatus];
    if (!status || status.integerValue != SCFrameStatusComplete) return;
    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    IOSurfaceRef surface = buffer ? CVPixelBufferGetIOSurface(buffer) : NULL;
    if (!surface) return;
    if (!self.message.hidden) self.message.hidden = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!self.picture.backgroundColor) self.picture.backgroundColor = NSColor.blackColor.CGColor;
    self.picture.contents = (__bridge id)surface;
    [CATransaction commit];
}
@end

// Window bounds are available before the user grants screen recording access.
// An empty virtual desktop should never show a permission card.
static BOOL hasAgentWindow(NSArray<NSDictionary *> *windows, CGRect bounds, NSInteger hostID) {
    for (NSDictionary *window in windows) {
        // Stage Manager leaves layer-zero thumbnails even on an empty desktop.
        if (![window[(__bridge NSString *)kCGWindowIsOnscreen] boolValue] ||
            [window[(__bridge NSString *)kCGWindowLayer] integerValue] != 0 ||
            [window[(__bridge NSString *)kCGWindowOwnerName] isEqualToString:@"WindowManager"] ||
            [window[(__bridge NSString *)kCGWindowNumber] integerValue] == hostID ||
            [window[(__bridge NSString *)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect frame;
        NSDictionary *rect = window[(__bridge NSString *)kCGWindowBounds];
        if (rect && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)rect, &frame) &&
            !CGRectIsEmpty(frame) && CGRectContainsPoint(bounds, CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame)))) return YES;
    }
    return NO;
}

// Display enumeration, window placement and the daemon event can arrive in any order.
static void reconcileAgentScreens(KephalContentView *host) {
    if (@available(macOS 12.3, *)) {
        for (NSNumber *did in host.agentPreviews.allKeys) {
            if (![host.agentScreens containsObject:did] || !isAgentScreen(did.unsignedIntValue)) {
                [(KephalAgentPreview *)host.agentPreviews[did] close];
                [host.agentPreviews removeObjectForKey:did];
            }
        }
        if (!host.agentScreens.count) return;
        host.nextAgentWindowCheck = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + NSEC_PER_SEC;
        NSArray *windows = nil;
        for (NSNumber *did in host.agentScreens) {
            KephalAgentPreview *card = (KephalAgentPreview *)host.agentPreviews[did];
            if (card.dismissed || !isAgentScreen(did.unsignedIntValue)) continue;
            if (!windows) windows = CFBridgingRelease(CGWindowListCreateDescriptionFromArray(
                (__bridge CFArrayRef)host.agentWindowIDs));
            if (!hasAgentWindow(windows, CGDisplayBounds(did.unsignedIntValue), host.window.windowNumber)) {
                [card close];
                [host.agentPreviews removeObjectForKey:did];
                continue;
            }
            if (card) continue;
            card = [[KephalAgentPreview alloc] initWithDisplay:did.unsignedIntValue
                index:host.agentPreviews.count zh:host.previewZH];
            if (!card) continue;
            host.agentPreviews[did] = card;
            [host addSubview:card];
            [card place];
            [card start];
        }
    }
}

void kephal_macos_sync_agent_previews(KephalMacWindow *w, const uint32_t *ids, size_t count,
                                     const uint32_t *windows, size_t windowCount, bool zh) {
    if (!windowCount) count = 0;
    if (!w || (!w->view.agentPreviews && !count)) return;
    @autoreleasepool {
        KephalContentView *host = w->view;
        if (!host.agentPreviews) host.agentPreviews = [NSMutableDictionary dictionary];
        NSMutableSet *screens = [NSMutableSet setWithCapacity:count];
        for (size_t i = 0; i < count; i++) [screens addObject:@(ids[i])];
        host.agentScreens = screens;
        // Core Graphics expects raw CGWindowIDs. Query only windows targeted by this run.
        CFMutableArrayRef targets = CFArrayCreateMutable(NULL, 0, NULL);
        if (count) for (size_t i = 0; i < windowCount; i++) CFArrayAppendValue(targets, (const void *)(uintptr_t)windows[i]);
        host.agentWindowIDs = CFBridgingRelease(targets);
        host.previewZH = zh;
        reconcileAgentScreens(host);
    }
}

void kephal_macos_layout_agent_previews(KephalMacWindow *w, float x, float y, float width, float height,
                                       float dx, float dy, float dw, float dh) {
    if (!w) return;
    KephalContentView *host = w->view;
    NSRect area = NSMakeRect(x, y, width, height), dock = NSMakeRect(dx, dy, dw, dh);
    // Reuse the workbench's active-run heartbeat. No idle timer or window scans.
    if (host.agentScreens.count && !NSIsEmptyRect(area) && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= host.nextAgentWindowCheck) {
        @autoreleasepool { reconcileAgentScreens(host); }
    }
    if (NSEqualRects(host.previewArea, area) && NSEqualRects(host.previewDock, dock) && host.previewDark == w->bg_dark) return;
    host.previewArea = area;
    host.previewDock = dock;
    host.previewDark = w->bg_dark;
    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            for (KephalAgentPreview *card in host.agentPreviews.objectEnumerator) {
                if (!card.dismissed) [card place];
            }
        }
    }
}
