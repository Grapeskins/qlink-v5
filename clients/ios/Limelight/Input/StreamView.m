//
//  StreamView.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamView.h"
#include <Limelight.h>
#import "DataManager.h"
#import "ControllerSupport.h"
#import "KeyboardSupport.h"
#import "RelativeTouchHandler.h"
#import "AbsoluteTouchHandler.h"
#import "KeyboardInputField.h"
#import "SLTextInputSender.h"
#if !TARGET_OS_TV
#import "KeyboardShortcutBar.h"
#import "NativeTouchHandler.h"
#import "SLComposeInputBar.h"
#endif

static const double X1_MOUSE_SPEED_DIVISOR = 2.5;

#if !TARGET_OS_TV
@interface StreamView ()
- (void)startInteractionTimer;
@end
#endif

@implementation StreamView {
    OnScreenControls* onScreenControls;
    
    KeyboardInputField* keyInputField;
    BOOL isInputingText;
    NSMutableSet* keysDown;
    SLTextInputSender *_textInputSender;
    SLDirectKeyboardInputBuffer *_directInputBuffer;

    float streamAspectRatio;

    // iOS 13.4 mouse support
    NSInteger lastMouseButtonMask;
    float lastMouseX;
    float lastMouseY;
    CGPoint lastScrollTranslation;

    // Citrix X1 mouse support
    X1Mouse* x1mouse;
    double accumulatedMouseDeltaX;
    double accumulatedMouseDeltaY;

    UIResponder* touchHandler;

    id<UserInteractionDelegate> interactionDelegate;
    NSTimer* interactionTimer;
    BOOL hasUserInteracted;

    NSDictionary<NSString *, NSNumber *> *dictCodes;
#if !TARGET_OS_TV
    __weak OnScreenControlsOverlayView *_controlsOverlayView;
    __weak UIView *_separateControlsView;
    ControllerSupport *_controlsSupport;
    KeyboardShortcutBar *_keyboardToolbar;
    BOOL _composeModeEnabled;
    BOOL _isSwitchingKeyboardMode;
    NSString *_hostPlatform;
    NSMutableSet *_activeTouchInput;
    NSMutableSet *_cancelledTouchInput;
    CGRect _lastTouchBounds;
#endif
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_textInputSender cancelPending];
}

- (void) setupStreamView:(ControllerSupport*)controllerSupport
     interactionDelegate:(id<UserInteractionDelegate>)interactionDelegate
                  config:(StreamConfiguration*)streamConfig {
    self->interactionDelegate = interactionDelegate;
    self->streamAspectRatio = (float)streamConfig.width / (float)streamConfig.height;
#if !TARGET_OS_TV
    _hostPlatform = [streamConfig.settingsHost.hostPlatform copy];
#endif
    
    TemporarySettings* settings = [[[DataManager alloc] init] getSettings];
    
    keysDown = [[NSMutableSet alloc] init];
    _textInputSender = [[SLTextInputSender alloc] init];
    _directInputBuffer = [[SLDirectKeyboardInputBuffer alloc] init];
    keyInputField = [[KeyboardInputField alloc] initWithFrame:CGRectZero];
    [keyInputField setKeyboardType:UIKeyboardTypeDefault];
    [keyInputField setAutocorrectionType:UITextAutocorrectionTypeNo];
    [keyInputField setAutocapitalizationType:UITextAutocapitalizationTypeNone];
    [keyInputField setSpellCheckingType:UITextSpellCheckingTypeNo];
    keyInputField.delegate = self;
    [keyInputField addTarget:self action:@selector(onKeyboardPressed:) forControlEvents:UIControlEventEditingChanged];
#if !TARGET_OS_TV
    _composeModeEnabled = [SLTextInputSender isComposeModeEnabled];
    keyInputField.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    keyInputField.inputAssistantItem.leadingBarButtonGroups = @[];
    keyInputField.inputAssistantItem.trailingBarButtonGroups = @[];
    __weak typeof(self) weakSelf = self;
    keyInputField.onDictationRecordingDidEnd = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf flushPendingDirectKeyboardInput];
        });
    };
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(textInputModeDidChange:)
                                               name:UITextInputCurrentInputModeDidChangeNotification
                                             object:nil];
#endif
    [self addSubview:keyInputField];
    
#if TARGET_OS_TV
    // tvOS requires RelativeTouchHandler to manage Apple Remote input
    self->touchHandler = [[RelativeTouchHandler alloc] initWithView:self];
#else
    // iOS uses RelativeTouchHandler, AbsoluteTouchHandler, or NativeTouchHandler depending on user preference
    self.multipleTouchEnabled = YES;
    _activeTouchInput = [NSMutableSet set];
    _cancelledTouchInput = [NSMutableSet set];
    _lastTouchBounds = self.bounds;
    [self applyTouchMode:settings.touchMode];
    
    onScreenControls = [[OnScreenControls alloc] initWithView:self controllerSup:controllerSupport streamConfig:streamConfig];
    _controlsSupport = controllerSupport;
    OnScreenControlsLevel level = (OnScreenControlsLevel)[settings.onscreenControls integerValue];
    if (settings.touchMode != TouchModeRelative) {
        Log(LOG_I, @"On-screen controls disabled in non-relative touch mode (%ld)", (long)settings.touchMode);
        [onScreenControls setLevel:OnScreenControlsLevelOff];
    }
    else if (level == OnScreenControlsLevelAuto) {
        [controllerSupport initAutoOnScreenControlMode:onScreenControls];
    }
    else {
        Log(LOG_I, @"Setting manual on-screen controls level: %d", (int)level);
        [onScreenControls setLevel:level];
    }
    
    // It would be nice to just use GCMouse on iOS 14+ and the older API on iOS 13
    // but unfortunately that isn't possible today. GCMouse doesn't recognize many
    // mice correctly, but UIKit does. We will register for both and ignore UIKit
    // events if a GCMouse is connected.
    if (@available(iOS 13.4, *)) {
        [self addInteraction:[[UIPointerInteraction alloc] initWithDelegate:self]];
        
        UIPanGestureRecognizer *discreteMouseWheelRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(mouseWheelMovedDiscrete:)];
        discreteMouseWheelRecognizer.maximumNumberOfTouches = 0;
        discreteMouseWheelRecognizer.allowedScrollTypesMask = UIScrollTypeMaskDiscrete;
        discreteMouseWheelRecognizer.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
        [self addGestureRecognizer:discreteMouseWheelRecognizer];
        
        UIPanGestureRecognizer *continuousMouseWheelRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(mouseWheelMovedContinuous:)];
        continuousMouseWheelRecognizer.maximumNumberOfTouches = 0;
        continuousMouseWheelRecognizer.allowedScrollTypesMask = UIScrollTypeMaskContinuous;
        continuousMouseWheelRecognizer.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
        [self addGestureRecognizer:continuousMouseWheelRecognizer];
    }
    
#if defined(__IPHONE_16_1) || defined(__TVOS_16_1)
    if (@available(iOS 16.1, *)) {
        UIHoverGestureRecognizer *stylusHoverRecognizer = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(sendStylusHoverEvent:)];
        stylusHoverRecognizer.allowedTouchTypes = @[@(UITouchTypePencil)];
        [self addGestureRecognizer:stylusHoverRecognizer];
    }
#endif
#endif
    
    x1mouse = [[X1Mouse alloc] init];
    x1mouse.delegate = self;
    
    if (settings.btMouseSupport) {
        [x1mouse start];
    }
    
    // This is critical to ensure keyboard events are delivered to this
    // StreamView and not our parent UIView, especially on tvOS.
    [self becomeFirstResponder];
}

- (void)startInteractionTimer {
    // Restart user interaction tracking
    hasUserInteracted = NO;
    
    BOOL timerAlreadyRunning = interactionTimer != nil;
    
    // Start/restart the timer
    [interactionTimer invalidate];
    interactionTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                        target:self
                        selector:@selector(interactionTimerExpired:)
                        userInfo:nil
                        repeats:NO];
    
    // Notify the delegate if this was a new user interaction
    if (!timerAlreadyRunning) {
        [interactionDelegate userInteractionBegan];
    }
}

- (void)updateVideoWidth:(int)width height:(int)height {
    if (width <= 0 || height <= 0) return;
#if !TARGET_OS_TV
    [self cancelTouchInput];
#endif
    streamAspectRatio = (float)width / height;
    [self setNeedsLayout];
}

- (void)interactionTimerExpired:(NSTimer *)timer {
    if (!hasUserInteracted) {
        // User has finished touching the screen
        interactionTimer = nil;
        [interactionDelegate userInteractionEnded];
    }
    else {
        // User is still touching the screen. Restart the timer.
        [self startInteractionTimer];
    }
}

- (void) showOnScreenControls {
#if !TARGET_OS_TV
    [onScreenControls show];
#endif
}

#if !TARGET_OS_TV
- (UIView *)makeControlsSurface {
    OnScreenControlsOverlayView *surface = [[OnScreenControlsOverlayView alloc] initWithFrame:self.bounds];
    surface.controls = onScreenControls;
    __weak typeof(self) weakSelf = self;
    surface.interactionBegan = ^{
        [weakSelf startInteractionTimer];
    };
    [surface setSeparateTitle:NSLocalizedStringFromTable(@"stream.controls", @"StreamTarget", nil)];
    _controlsOverlayView = surface;
    [onScreenControls setView:surface];
    return surface;
}

- (void)setSeparateControlsMode:(BOOL)separate {
    if (_controlsOverlayView.separateMode != separate) {
        [self cancelTouchInput];
    }
    _controlsOverlayView.separateMode = separate;
    _separateControlsView = separate ? _controlsOverlayView : nil;
}

- (void)setSeparateControlsView:(UIView *)view {
    if (view == _controlsOverlayView) {
        [self setSeparateControlsMode:YES];
        return;
    }
    if (view == nil && _controlsOverlayView != nil) {
        [self setSeparateControlsMode:NO];
        return;
    }
    if (_separateControlsView != view) [self cancelTouchInput];
    _separateControlsView = view;
    onScreenControls.separateControlsSurface = (view != nil);
    [onScreenControls setView:view ?: (_controlsOverlayView ?: self)];
}

- (BOOL)ownsOnScreenControlTouch:(UITouch *)touch {
    if (touch == nil) {
        return NO;
    }
    if ([onScreenControls ownsTouch:touch]) {
        return YES;
    }
    UIView *overlay = _controlsOverlayView ?: _separateControlsView;
    if (overlay != nil && [touch respondsToSelector:@selector(view)]) {
        UIView *touchView = touch.view;
        if (touchView != nil && [touchView isDescendantOfView:overlay]) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)shouldOnScreenControlsClaimTouch:(UITouch *)touch {
    return [onScreenControls shouldClaimTouch:touch];
}

- (BOOL)isTouchOnInteractiveOnScreenControl:(UITouch *)touch {
    return [onScreenControls isTouchOnInteractiveControl:touch];
}

- (BOOL)hasActiveOnScreenControlTouches {
    return [onScreenControls hasActiveTouches];
}

- (BOOL)hasActiveInteractiveOnScreenControlTouches {
    return [onScreenControls hasActiveInteractiveTouches];
}

- (NSSet<UITouch *> *)nonControlTouchesFromSet:(NSSet<UITouch *> *)touches {
    if (touches.count == 0) {
        return touches;
    }
    NSMutableSet<UITouch *> *filtered = nil;
    for (UITouch *touch in touches) {
        if ([self ownsOnScreenControlTouch:touch]) {
            if (filtered == nil) {
                filtered = [touches mutableCopy];
            }
            [filtered removeObject:touch];
        }
    }
    return filtered ?: touches;
}

- (NSSet<UITouch *> *)nonControlTouchesFromEvent:(UIEvent *)event {
    return [self nonControlTouchesFromSet:[event allTouches]];
}

- (void)cancelControlTouches { [onScreenControls cancelTouches]; }

- (void)cancelTouchInput {
    [_cancelledTouchInput unionSet:_activeTouchInput];
    [_activeTouchInput removeAllObjects];
    if ([touchHandler isKindOfClass:NativeTouchHandler.class]) [(NativeTouchHandler *)touchHandler cancelTouches];
    else if ([touchHandler isKindOfClass:AbsoluteTouchHandler.class]) [(AbsoluteTouchHandler *)touchHandler cancelTouches];
    else [(RelativeTouchHandler *)touchHandler cancelTouches];
    [self cancelControlTouches];
}

- (BOOL)absoluteTouchMode {
    return _touchMode == TouchModeAbsolute;
}

- (void)applyAbsoluteTouchMode:(BOOL)absoluteTouchMode {
    [self applyTouchMode:absoluteTouchMode ? TouchModeAbsolute : TouchModeRelative];
}

- (void)applyTouchMode:(TouchMode)touchMode {
    if (touchHandler != nil && _touchMode == touchMode) return;
    [self cancelTouchInput];
    _touchMode = touchMode;
    switch (touchMode) {
        case TouchModeNative:
            touchHandler = [[NativeTouchHandler alloc] initWithView:self];
            break;
        case TouchModeAbsolute:
            touchHandler = [[AbsoluteTouchHandler alloc] initWithView:self];
            break;
        case TouchModeRelative:
        default:
            touchHandler = [[RelativeTouchHandler alloc] initWithView:self];
            break;
    }
}

- (BOOL)ignoreCancelledTouchSequence:(NSSet *)touches ending:(BOOL)ending {
    if (_cancelledTouchInput.count == 0) return NO;
    // Wait until every finger from the old gesture has lifted before accepting another gesture.
    if (ending) [_cancelledTouchInput minusSet:touches];
    else [_cancelledTouchInput unionSet:touches];
    return YES;
}

- (void)applyOnScreenControlsLevel:(OnScreenControlsLevel)level {
    if (_touchMode != TouchModeRelative) level = OnScreenControlsLevelOff;
    [_controlsSupport setOnScreenControlsEnabled:level != OnScreenControlsLevelOff];
    if (level == OnScreenControlsLevelAuto) {
        [_controlsSupport initAutoOnScreenControlMode:onScreenControls];
    }
    else {
        [_controlsSupport initAutoOnScreenControlMode:nil];
        [onScreenControls setLevel:level];
    }
}

- (VirtualGamepadLayout *)currentVirtualGamepadLayout {
    if (onScreenControls.layout != nil) {
        return [onScreenControls.layout copy];
    }
    return [[VirtualGamepadLayoutStore sharedStore] loadLayout];
}

- (void)applyVirtualGamepadLayout:(VirtualGamepadLayout *)layout {
    [onScreenControls applyLayout:layout];
}

- (void)reloadVirtualGamepadLayout {
    [onScreenControls reloadLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (!CGRectEqualToRect(_lastTouchBounds, self.bounds)) {
        [self cancelTouchInput];
        _lastTouchBounds = self.bounds;
    }
    if (_controlsOverlayView == nil && _separateControlsView == nil) [onScreenControls layoutControls];
    if (self.videoLayoutChanged) self.videoLayoutChanged();
}
#endif

- (OnScreenControlsLevel) getCurrentOscState {
    if (onScreenControls == nil) {
        return OnScreenControlsLevelOff;
    }
    else {
        return [onScreenControls getLevel];
    }
}

- (CGSize) getVideoAreaSize {
    if (self.bounds.size.width > self.bounds.size.height * streamAspectRatio) {
        return CGSizeMake(self.bounds.size.height * streamAspectRatio, self.bounds.size.height);
    } else {
        return CGSizeMake(self.bounds.size.width, self.bounds.size.width / streamAspectRatio);
    }
}

- (CGPoint) adjustCoordinatesForVideoArea:(CGPoint)point {
    // These are now relative to the StreamView, however we need to scale them
    // further to make them relative to the actual video portion.
    float x = point.x - self.bounds.origin.x;
    float y = point.y - self.bounds.origin.y;
    
    // For some reason, we don't seem to always get to the bounds of the window
    // so we'll subtract 1 pixel if we're to the left/below of the origin and
    // and add 1 pixel if we're to the right/above. It should be imperceptible
    // to the user but it will allow activation of gestures that require contact
    // with the edge of the screen (like Aero Snap).
    if (x < self.bounds.size.width / 2) {
        x--;
    }
    else {
        x++;
    }
    if (y < self.bounds.size.height / 2) {
        y--;
    }
    else {
        y++;
    }
    
    // This logic mimics what iOS does with AVLayerVideoGravityResizeAspect
    CGSize videoSize = [self getVideoAreaSize];
    CGPoint videoOrigin = CGPointMake(self.bounds.size.width / 2 - videoSize.width / 2,
                                      self.bounds.size.height / 2 - videoSize.height / 2);
    
    // Confine the cursor to the video region. We don't just discard events outside
    // the region because we won't always get one exactly when the mouse leaves the region.
    return CGPointMake(MIN(MAX(x, videoOrigin.x), videoOrigin.x + videoSize.width) - videoOrigin.x,
                       MIN(MAX(y, videoOrigin.y), videoOrigin.y + videoSize.height) - videoOrigin.y);
}

#if !TARGET_OS_TV

- (uint16_t)getRotationFromAzimuthAngle:(float)azimuthAngle {
    // iOS reports azimuth of 0 when the stylus is pointing west, but Moonlight expects
    // rotation of 0 to mean the stylus is pointing north. Rotate the azimuth angle
    // clockwise by 90 degrees to convert from iOS to Moonlight rotation conventions.
    int32_t rotationAngle = (azimuthAngle - M_PI_2) * (180.f / M_PI);
    if (rotationAngle < 0) {
        rotationAngle += 360;
    }
    return (uint16_t)rotationAngle;
}

- (uint8_t)getTiltFromAltitudeAngle:(float)altitudeAngle {
    // iOS reports an altitude of 0 when the stylus is parallel to the touch surface,
    // while Moonlight expects a tilt of 0 when the stylus is perpendicular to the surface.
    // Subtract the tilt angle from 90 to convert from iOS to Moonlight tilt conventions.
    uint8_t altitudeDegs = abs((int16_t)(altitudeAngle * (180.f / M_PI)));
    return 90 - MIN(90, altitudeDegs);
}

- (BOOL)sendStylusEvent:(UITouch*)event {
    uint8_t type;
    
    // Don't touch stylus events if the host doesn't support them. We want to pass
    // them as normal touches for legacy hosts that don't understand pen events.
    if (!(LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
        return NO;
    }
    
    switch (event.phase) {
        case UITouchPhaseBegan:
            type = LI_TOUCH_EVENT_DOWN;
            break;
        case UITouchPhaseMoved:
            type = LI_TOUCH_EVENT_MOVE;
            break;
        case UITouchPhaseEnded:
            type = LI_TOUCH_EVENT_UP;
            break;
        case UITouchPhaseCancelled:
            type = LI_TOUCH_EVENT_CANCEL;
            break;
        default:
            return YES;
    }

    CGPoint location = [self adjustCoordinatesForVideoArea:[event locationInView:self]];
    CGSize videoSize = [self getVideoAreaSize];
    
    return LiSendPenEvent(type, LI_TOOL_TYPE_PEN, 0, location.x / videoSize.width, location.y / videoSize.height,
                          (event.force / event.maximumPossibleForce) / sin(event.altitudeAngle),
                          0.0f, 0.0f,
                          [self getRotationFromAzimuthAngle:[event azimuthAngleInView:self]],
                          [self getTiltFromAltitudeAngle:event.altitudeAngle]) != LI_ERR_UNSUPPORTED;
}

- (void)sendStylusHoverEvent:(UIHoverGestureRecognizer*)gesture API_AVAILABLE(ios(13.0)) {
    uint8_t type;
    
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            type = LI_TOUCH_EVENT_HOVER;
            break;

        case UIGestureRecognizerStateEnded:
            type = LI_TOUCH_EVENT_HOVER_LEAVE;
            break;

        default:
            return;
    }

    CGPoint location = [self adjustCoordinatesForVideoArea:[gesture locationInView:self]];
    CGSize videoSize = [self getVideoAreaSize];
    
    float distance = 0.0f;
#if defined(__IPHONE_16_1) || defined(__TVOS_16_1)
    if (@available(iOS 16.1, *)) {
        distance = gesture.zOffset;
    }
#endif
    
    uint16_t rotationAngle = LI_ROT_UNKNOWN;
    uint8_t tiltAngle = LI_TILT_UNKNOWN;
#if defined(__IPHONE_16_4) || defined(__TVOS_16_4)
    if (@available(iOS 16.4, *)) {
        rotationAngle = [self getRotationFromAzimuthAngle:[gesture azimuthAngleInView:self]];
        tiltAngle = [self getTiltFromAltitudeAngle:gesture.altitudeAngle];
    }
#endif
    
    LiSendPenEvent(type, LI_TOOL_TYPE_PEN, 0, location.x / videoSize.width, location.y / videoSize.height,
                   distance, 0.0f, 0.0f, rotationAngle, tiltAngle);
}

#endif

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    if ([self handleMouseButtonEvent:BUTTON_ACTION_PRESS
                          forTouches:touches
                           withEvent:event]) {
        // If it's a mouse event, we're done
        return;
    }
    
    Log(LOG_D, @"Touch down");
    
    // Notify of user interaction and start expiration timer
    [self startInteractionTimer];
    
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypePencil) {
                if ([self sendStylusEvent:touch]) {
                    return;
                }
            }
        }
    }
#endif
    
#if !TARGET_OS_TV
    if ([self ignoreCancelledTouchSequence:touches ending:NO]) return;
    NSSet<UITouch *> *streamTouches = touches;
    if (_controlsOverlayView == nil && _separateControlsView == nil) {
        [onScreenControls handleTouchDownEvent:touches];
    }
    streamTouches = [self nonControlTouchesFromSet:touches];
    if (streamTouches.count > 0) {
        // We still inform the touch handler even if we're going trigger the
        // keyboard activation gesture. This is important to ensure the touch
        // handler has a consistent view of touch events to correctly suppress
        // activation of one or two finger gestures when a three finger gesture
        // is triggered.
        NSSet<UITouch *> *nonControlAllTouches = [self nonControlTouchesFromEvent:event];
        NSUInteger nonControlCount = nonControlAllTouches.count;
        if (_touchMode == TouchModeNative || nonControlCount < 3) {
            UITouch *touch = [streamTouches anyObject];
            if (touch != nil) {
                _lastInteractionPoint = [touch locationInView:self];
                _hasLastInteractionPoint = YES;
            }
        }
        [_activeTouchInput unionSet:streamTouches];
        [touchHandler touchesBegan:streamTouches withEvent:event];

        if (_touchMode != TouchModeNative && nonControlCount == 3) {
            if (self.keyboardVisible) [self hideKeyboard]; else [self showKeyboard];
        }
    }
#else
    if (![onScreenControls handleTouchDownEvent:touches]) {
        [touchHandler touchesBegan:touches withEvent:event];

        if ([[event allTouches] count] == 3) {
            if (isInputingText) {
                [keyInputField resignFirstResponder]; isInputingText = NO;
            } else {
                keyInputField.text = @"0"; [keyInputField becomeFirstResponder]; isInputingText = YES;
            }
        }
    }
#endif
}

- (void)cancelPendingTextInput {
    [_textInputSender cancelPending];
}

#if !TARGET_OS_TV
- (BOOL)isKeyboardVisible {
    return keyInputField.isFirstResponder || _composeInputBar.textView.isFirstResponder;
}

- (BOOL)isComposeModeEnabled {
    return _composeModeEnabled;
}

- (KeyboardShortcutModifiers)heldKeyboardModifiers {
    KeyboardShortcutModifiers modifiers = 0;
    if ([keysDown containsObject:@0xA2]) modifiers |= KeyboardShortcutControl;
    if ([keysDown containsObject:@0xA4]) modifiers |= KeyboardShortcutAlt;
    if ([keysDown containsObject:@0xA0]) modifiers |= KeyboardShortcutShift;
    if ([keysDown containsObject:@0x5B]) modifiers |= KeyboardShortcutWindows;
    return modifiers;
}

- (void)ensureKeyboardToolbar {
    if (!_keyboardToolbar) {
        _keyboardToolbar = [[KeyboardShortcutBar alloc] initWithShortcutStore:[[KeyboardShortcutStore alloc] init] hostPlatform:_hostPlatform];
        __weak typeof(self) weakSelf = self;
        _keyboardToolbar.dismissHandler = ^{ [weakSelf hideKeyboard]; };
        _keyboardToolbar.shortcutHandler = ^(KeyboardShortcut *shortcut) { [weakSelf sendKeyboardShortcut:shortcut]; };
        _keyboardToolbar.composeModeToggleHandler = ^(BOOL composeModeEnabled) {
            [weakSelf setComposeModeEnabled:composeModeEnabled];
        };
        _keyboardToolbar.keyHandler = ^(unsigned short code, BOOL toggleable) {
            StreamView *stream = weakSelf; if (!stream) return;
            if (toggleable) {
                BOOL down = ![stream->keysDown containsObject:@(code)];
                if (down) [stream->keysDown addObject:@(code)]; else [stream->keysDown removeObject:@(code)];
                [KeyboardSupport sendVirtualKey:code down:down modifiers:[stream heldKeyboardModifiers]];
                stream->_keyboardToolbar.activeModifiers = [stream heldKeyboardModifiers];
            } else {
                [KeyboardSupport sendVirtualKey:code modifiers:[stream heldKeyboardModifiers]];
            }
        };
    }
    _keyboardToolbar.composeModeEnabled = _composeModeEnabled;
    keyInputField.inputAccessoryView = _keyboardToolbar;
    if (_composeInputBar != nil) {
        [_composeInputBar attachInputAccessoryView:_keyboardToolbar];
    }
}

- (void)setComposeInputBar:(SLComposeInputBar *)composeInputBar {
    _composeInputBar = composeInputBar;
    if (composeInputBar == nil) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    composeInputBar.sendHandler = ^(NSString *text, BOOL submitEnter) {
        [weakSelf sendComposedText:text submitEnter:submitEnter];
    };
    composeInputBar.editingDidBeginHandler = ^{
        StreamView *stream = weakSelf;
        if (!stream) return;
        stream->isInputingText = YES;
        if (!stream->_isSwitchingKeyboardMode && stream.keyboardVisibilityChanged) {
            stream.keyboardVisibilityChanged(YES);
        }
    };
    composeInputBar.editingDidEndHandler = ^{
        StreamView *stream = weakSelf;
        if (!stream) return;
        if (stream->_isSwitchingKeyboardMode) {
            return;
        }
        for (NSNumber *keyCode in stream->keysDown) {
            [KeyboardSupport sendVirtualKey:keyCode.unsignedShortValue down:NO modifiers:0];
        }
        [stream->keysDown removeAllObjects];
        stream->isInputingText = NO;
        stream->_keyboardToolbar.activeModifiers = 0;
        stream->_composeInputBar.hidden = YES;
        if (stream.keyboardVisibilityChanged) {
            stream.keyboardVisibilityChanged(NO);
        }
    };
    if (_keyboardToolbar != nil) {
        [composeInputBar attachInputAccessoryView:_keyboardToolbar];
    }
}

- (void)setComposeModeEnabled:(BOOL)composeModeEnabled {
    BOOL changed = (_composeModeEnabled != composeModeEnabled);
    _composeModeEnabled = composeModeEnabled;
    [SLTextInputSender setComposeModeEnabled:composeModeEnabled];
    _keyboardToolbar.composeModeEnabled = composeModeEnabled;

    if (!self.keyboardVisible) {
        if (!composeModeEnabled) {
            _composeInputBar.hidden = YES;
        }
        if (changed && self.composeModeChanged) {
            self.composeModeChanged(composeModeEnabled);
        }
        return;
    }

    [self ensureKeyboardToolbar];
    _isSwitchingKeyboardMode = YES;
    if (composeModeEnabled && _composeInputBar != nil) {
        if (keyInputField.isFirstResponder) {
            [self flushPendingDirectKeyboardInput];
        }
        _composeInputBar.hidden = NO;
        if (self.composeModeChanged) {
            self.composeModeChanged(YES);
        }
        [_composeInputBar beginComposing];
    } else {
        [_directInputBuffer reset];
        keyInputField.text = SLDirectKeyboardSentinel;
        [keyInputField becomeFirstResponder];
        if (keyInputField.undoManager.isUndoRegistrationEnabled) {
            [keyInputField.undoManager disableUndoRegistration];
        }
        _composeInputBar.hidden = YES;
        if (self.composeModeChanged) {
            self.composeModeChanged(NO);
        }
    }
    _isSwitchingKeyboardMode = NO;
    if (self.keyboardVisibilityChanged) {
        self.keyboardVisibilityChanged(self.keyboardVisible);
    }
}

- (void)sendComposedText:(NSString *)text submitEnter:(BOOL)submitEnter {
    if (text.length == 0) {
        return;
    }
    // Release sticky toolbar modifiers before dispatching composed text so held
    // modifiers cannot corrupt UTF-8 input or the trailing Shift+Return / Return chord.
    for (NSNumber *code in [keysDown copy]) {
        [KeyboardSupport sendVirtualKey:code.unsignedShortValue down:NO modifiers:0];
    }
    [keysDown removeAllObjects];
    _keyboardToolbar.activeModifiers = 0;
    [_textInputSender sendText:text submitEnter:submitEnter completion:nil];
}

- (void)showKeyboard {
    if (self.keyboardVisible || !keyInputField) return;
    [self ensureKeyboardToolbar];
    if (_composeModeEnabled && _composeInputBar != nil) {
        _composeInputBar.hidden = NO;
        if (self.composeModeChanged) {
            self.composeModeChanged(YES);
        }
        if ([_composeInputBar beginComposing]) {
            return;
        }
        _composeInputBar.hidden = YES;
    }
    [_directInputBuffer reset];
    keyInputField.text = SLDirectKeyboardSentinel;
    [keyInputField becomeFirstResponder];
    if (keyInputField.undoManager.isUndoRegistrationEnabled) [keyInputField.undoManager disableUndoRegistration];
}

- (void)hideKeyboard {
    if (keyInputField.isFirstResponder) {
        [keyInputField resignFirstResponder];
    }
    if (_composeInputBar.textView.isFirstResponder) {
        [_composeInputBar endComposing];
    }
    _composeInputBar.hidden = YES;
    [self becomeFirstResponder];
}

- (void)sendKeyboardShortcut:(KeyboardShortcut *)shortcut {
    // A named shortcut has its own modifier state; release sticky toolbar keys
    // before sending it so a previously held modifier cannot alter the chord.
    for (NSNumber *code in [keysDown copy]) [KeyboardSupport sendVirtualKey:code.unsignedShortValue down:NO modifiers:0];
    [keysDown removeAllObjects]; _keyboardToolbar.activeModifiers = 0;
    [KeyboardSupport sendShortcut:shortcut];
}
#endif

- (BOOL)handleMouseButtonEvent:(int)buttonAction forTouches:(NSSet *)touches withEvent:(UIEvent *)event {
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        UITouch* touch = [touches anyObject];
        if (touch.type == UITouchTypeIndirectPointer) {
            if (@available(iOS 14.0, *)) {
                if ([GCMouse current] != nil) {
                    // We'll handle this with GCMouse. Do nothing here.
                    return YES;
                }
            }
            
            UIEventButtonMask normalizedButtonMask;
            
            // iOS 14 includes the released button in the buttonMask for the release
            // event, while iOS 13 does not. Normalize that behavior here.
            if (@available(iOS 14.0, *)) {
                if (buttonAction == BUTTON_ACTION_RELEASE) {
                    normalizedButtonMask = lastMouseButtonMask & ~event.buttonMask;
                }
                else {
                    normalizedButtonMask = event.buttonMask;
                }
            }
            else {
                normalizedButtonMask = event.buttonMask;
            }
            
            UIEventButtonMask changedButtons = lastMouseButtonMask ^ normalizedButtonMask;
                        
            for (int i = BUTTON_LEFT; i <= BUTTON_X2; i++) {
                UIEventButtonMask buttonFlag;
                
                switch (i) {
                    // Right and Middle are reversed from what iOS uses
                    case BUTTON_RIGHT:
                        buttonFlag = UIEventButtonMaskForButtonNumber(2);
                        break;
                    case BUTTON_MIDDLE:
                        buttonFlag = UIEventButtonMaskForButtonNumber(3);
                        break;
                        
                    default:
                        buttonFlag = UIEventButtonMaskForButtonNumber(i);
                        break;
                }
                
                if (changedButtons & buttonFlag) {
                    LiSendMouseButtonEvent(buttonAction, i);
                }
            }
            
            lastMouseButtonMask = normalizedButtonMask;
            return YES;
        }
    }
#endif
    
    return NO;
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypePencil) {
                if ([self sendStylusEvent:touch]) {
                    return;
                }
            }
        }
        
        UITouch *touch = [touches anyObject];
        if (touch.type == UITouchTypeIndirectPointer) {
            if (@available(iOS 14.0, *)) {
                if ([GCMouse current] != nil) {
                    // We'll handle this with GCMouse. Do nothing here.
                    return;
                }
            }
            
            // We must handle this event to properly support
            // drags while the middle, X1, or X2 mouse buttons are
            // held down. For some reason, left and right buttons
            // don't require this, but we do it anyway for them too.
            // Cursor movement without a button held down is handled
            // in pointerInteraction:regionForRequest:defaultRegion.
            [self updateCursorLocation:[touch locationInView:self] isMouse:YES];
            return;
        }
    }
#endif
    
#if !TARGET_OS_TV
    if ([self ignoreCancelledTouchSequence:touches ending:NO]) return;
#endif
    hasUserInteracted = YES;

#if !TARGET_OS_TV
    if (_controlsOverlayView == nil && _separateControlsView == nil) {
        [onScreenControls handleTouchMovedEvent:touches];
    }
    NSSet<UITouch *> *streamTouches = [self nonControlTouchesFromSet:touches];
    if (streamTouches.count > 0) {
        [touchHandler touchesMoved:streamTouches withEvent:event];
    }
#else
    if (![onScreenControls handleTouchMovedEvent:touches]) {
        [touchHandler touchesMoved:touches withEvent:event];
    }
#endif
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;
    
    if (@available(iOS 13.4, tvOS 13.4, *)) {
        for (UIPress* press in presses) {
            // For now, we'll treated it as handled if we handle at least one of the
            // UIPress events inside the set.
            if ([KeyboardSupport sendKeyEventForPress:press down:YES]) {
                // This will prevent the legacy UITextField from receiving the event
                handled = YES;
            }
        }
    }
    
    if (!handled) {
        [super pressesBegan:presses withEvent:event];
    }
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;
    
    if (@available(iOS 13.4, tvOS 13.4, *)) {
        for (UIPress* press in presses) {
            // For now, we'll treated it as handled if we handle at least one of the
            // UIPress events inside the set.
            if ([KeyboardSupport sendKeyEventForPress:press down:NO]) {
                // This will prevent the legacy UITextField from receiving the event
                handled = YES;
            }
        }
    }
    
    if (!handled) {
        [super pressesEnded:presses withEvent:event];
    }
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    if ([self handleMouseButtonEvent:BUTTON_ACTION_RELEASE
                          forTouches:touches
                           withEvent:event]) {
        // If it's a mouse event, we're done
        return;
    }
#if !TARGET_OS_TV
    [_activeTouchInput minusSet:touches];
    if ([self ignoreCancelledTouchSequence:touches ending:YES]) return;
#endif
    
    Log(LOG_D, @"Touch up");
    
    hasUserInteracted = YES;
    
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypePencil) {
                if ([self sendStylusEvent:touch]) {
                    return;
                }
            }
        }
    }
#endif
    
#if !TARGET_OS_TV
    NSSet<UITouch *> *streamTouches = [self nonControlTouchesFromSet:touches];
    if (streamTouches.count > 0) {
        [touchHandler touchesEnded:streamTouches withEvent:event];
    }
    if (_controlsOverlayView == nil && _separateControlsView == nil) {
        [onScreenControls handleTouchUpEvent:touches];
    }
#else
    if (![onScreenControls handleTouchUpEvent:touches]) {
        [touchHandler touchesEnded:touches withEvent:event];
    }
#endif
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
#if !TARGET_OS_TV
    NSSet<UITouch *> *streamTouches = [self nonControlTouchesFromSet:touches];
    [_activeTouchInput minusSet:touches];
    BOOL ignored = [self ignoreCancelledTouchSequence:touches ending:YES];
    if (!ignored && streamTouches.count > 0) {
        [touchHandler touchesCancelled:streamTouches withEvent:event];
    }
    [onScreenControls handleTouchCancelledEvent:touches];
    if (ignored) return;
#else
    [onScreenControls handleTouchCancelledEvent:touches];
    [touchHandler touchesCancelled:touches withEvent:event];
#endif
    [self handleMouseButtonEvent:BUTTON_ACTION_RELEASE
                      forTouches:touches
                       withEvent:event];
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypePencil) {
                [self sendStylusEvent:touch];
            }
        }
    }
#endif
}

#if !TARGET_OS_TV
- (void) updateCursorLocation:(CGPoint)location isMouse:(BOOL)isMouse {
    _lastInteractionPoint = location;
    _hasLastInteractionPoint = YES;
    CGPoint normalizedLocation = [self adjustCoordinatesForVideoArea:location];
    CGSize videoSize = [self getVideoAreaSize];
    
    // Send the mouse position relative to the video region if it has changed
    // if we're receiving coordinates from a real mouse.
    //
    // NB: It is important for functionality (not just optimization) to only
    // send it if the value has changed. We will receive one of these events
    // any time the user presses a modifier key, which can result in errant
    // mouse motion when using a Citrix X1 mouse.
    if (normalizedLocation.x != lastMouseX || normalizedLocation.y != lastMouseY || !isMouse) {
        if (lastMouseX != 0 || lastMouseY != 0 || !isMouse) {
            LiSendMousePositionEvent(normalizedLocation.x, normalizedLocation.y, videoSize.width, videoSize.height);
        }
        
        if (isMouse) {
            lastMouseX = normalizedLocation.x;
            lastMouseY = normalizedLocation.y;
        }
    }
}

- (UIPointerRegion *)pointerInteraction:(UIPointerInteraction *)interaction
                       regionForRequest:(UIPointerRegionRequest *)request
                          defaultRegion:(UIPointerRegion *)defaultRegion API_AVAILABLE(ios(13.4)) {
    if (@available(iOS 14.0, *)) {
        if ([GCMouse current] != nil) {
            // We'll handle this with GCMouse. Do nothing here.
            return nil;
        }
    }
    
    // This logic mimics what iOS does with AVLayerVideoGravityResizeAspect
    CGSize videoSize;
    CGPoint videoOrigin;
    if (self.bounds.size.width > self.bounds.size.height * streamAspectRatio) {
        videoSize = CGSizeMake(self.bounds.size.height * streamAspectRatio, self.bounds.size.height);
    } else {
        videoSize = CGSizeMake(self.bounds.size.width, self.bounds.size.width / streamAspectRatio);
    }
    videoOrigin = CGPointMake(self.bounds.size.width / 2 - videoSize.width / 2,
                              self.bounds.size.height / 2 - videoSize.height / 2);
    
    // Move the cursor on the host if no buttons are pressed.
    // Motion with buttons pressed in handled in touchesMoved:
    if (lastMouseButtonMask == 0) {
        [self updateCursorLocation:request.location isMouse:YES];
    }
    
    // The pointer interaction should cover the video region only
    return [UIPointerRegion regionWithRect:CGRectMake(videoOrigin.x, videoOrigin.y, videoSize.width, videoSize.height) identifier:nil];
}

- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)interaction styleForRegion:(UIPointerRegion *)region  API_AVAILABLE(ios(13.4)) {
    // Always hide the mouse cursor over our stream view
    return [UIPointerStyle hiddenPointerStyle];
}

- (void)mouseWheelMovedContinuous:(UIPanGestureRecognizer *)gesture {
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            break;
        
        case UIGestureRecognizerStateEnded:
        default:
            // Ignore recognition failure and other states
            lastScrollTranslation = CGPointMake(0, 0);
            return;
    }
    
    CGPoint currentScrollTranslation = [gesture translationInView:self];
    const short translationMultiplier = 120 * 20; // WHEEL_DELTA * 20
    
    {
        short translationDeltaY = ((currentScrollTranslation.y - lastScrollTranslation.y) / self.bounds.size.height) * translationMultiplier;
        if (translationDeltaY != 0) {
            LiSendHighResScrollEvent(translationDeltaY);
            lastScrollTranslation = currentScrollTranslation;
        }
    }

    {
        short translationDeltaX = ((currentScrollTranslation.x - lastScrollTranslation.x) / self.bounds.size.width) * translationMultiplier;
        if (translationDeltaX != 0) {
            // Direction is reversed from vertical scrolling
            LiSendHighResHScrollEvent(-translationDeltaX);
            lastScrollTranslation = currentScrollTranslation;
        }
    }
}

- (void)mouseWheelMovedDiscrete:(UIPanGestureRecognizer *)gesture {
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            break;
        
        case UIGestureRecognizerStateEnded:
        default:
            // Ignore recognition failure and other states
            lastScrollTranslation = CGPointMake(0, 0);
            return;
    }
    
    // Using velocityInView is 0 for discrete scroll events
    // when scrolling very slowly, but translationInView does work.
    CGPoint currentScrollTranslation = [gesture translationInView:self];
    
    {
        short translationDeltaY = currentScrollTranslation.y - lastScrollTranslation.y;
        if (translationDeltaY != 0) {
            LiSendScrollEvent(translationDeltaY > 0 ? 1 : -1);
        }
    }

    {
        short translationDeltaX = currentScrollTranslation.x - lastScrollTranslation.x;
        if (translationDeltaX != 0) {
            // Direction is reversed from vertical scrolling
            LiSendHScrollEvent(translationDeltaX < 0 ? 1 : -1);
        }
    }
    
    lastScrollTranslation = currentScrollTranslation;
}

#endif

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (@available(iOS 13.0, *)) {
        // Disable the 3 finger tap gestures that trigger the copy/paste/undo toolbar on iOS 13+
        return gestureRecognizer.name == nil || ![gestureRecognizer.name hasPrefix:@"kbProductivity."];
    }
    else {
        return YES;
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    // Flush pending direct-mode text before queuing Return on the serial sender
    // so text and Return never reorder and the main thread never blocks.
    if (textField.markedTextRange == nil) {
        BOOL isDictation = [self isDirectFieldInDictationMode];
        SLDirectKeyboardInputAction *action = [_directInputBuffer processEditingChangedWithText:textField.text
                                                                                  hasMarkedText:NO
                                                                                isDictationMode:isDictation];
        [self applyDirectKeyboardInputAction:action toTextField:textField isDictationMode:isDictation];
    }
    [_textInputSender sendReturnWithCompletion:nil];
    return NO;
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
#if !TARGET_OS_TV
    if (_isSwitchingKeyboardMode) {
        return;
    }
#endif
    if (textField.markedTextRange == nil) {
        SLDirectKeyboardInputAction *flushAction = [_directInputBuffer flushPendingWithText:textField.text
                                                                              hasMarkedText:NO
                                                                            isDictationMode:NO];
        if (flushAction.backspaceCount > 0 || flushAction.textToSend.length > 0) {
            [_textInputSender sendBackspaces:flushAction.backspaceCount
                                    thenText:flushAction.textToSend
                                 submitEnter:NO
                                  completion:nil];
        }
    }
    [_directInputBuffer reset];
    for (NSNumber* keyCode in keysDown) {
#if !TARGET_OS_TV
        [KeyboardSupport sendVirtualKey:keyCode.unsignedShortValue down:NO modifiers:0];
#else
        LiSendKeyboardEvent([keyCode shortValue], KEY_ACTION_UP, 0);
#endif
    }
    [keysDown removeAllObjects];
    isInputingText = NO;
#if !TARGET_OS_TV
    _keyboardToolbar.activeModifiers = 0;
    if (self.keyboardVisibilityChanged) self.keyboardVisibilityChanged(NO);
#endif
}

- (void)textFieldDidBeginEditing:(UITextField *)textField {
    (void)textField;
    isInputingText = YES;
#if !TARGET_OS_TV
    if (!_isSwitchingKeyboardMode && self.keyboardVisibilityChanged) self.keyboardVisibilityChanged(YES);
#endif
}

- (BOOL)isDirectFieldInDictationMode {
#if !TARGET_OS_TV
    NSString *primaryLanguage = keyInputField.textInputMode.primaryLanguage;
    return [SLDictationStateTracker isDictationModeActiveWithFieldDictationActive:keyInputField.isDictationActive
                                                                  primaryLanguage:primaryLanguage];
#else
    return NO;
#endif
}

- (void)applyDirectKeyboardInputAction:(SLDirectKeyboardInputAction *)action
                           toTextField:(UITextField *)textField
                       isDictationMode:(BOOL)isDictationMode {
    if (action == nil) {
        return;
    }

    if (action.backspaceCount == 0 && action.textToSend.length == 1 && !isDictationMode) {
        unichar ch = [action.textToSend characterAtIndex:0];
        if (ch != '\n' && ch != '\r') {
            struct KeyEvent event = [KeyboardSupport translateKeyEvent:ch withModifierFlags:0];
            if (event.keycode != 0) {
                [self sendLowLevelEvent:event];
            } else {
                [_textInputSender sendText:action.textToSend submitEnter:NO completion:nil];
            }
        } else {
            [_textInputSender sendText:action.textToSend submitEnter:NO completion:nil];
        }
    } else if (action.backspaceCount == 1 && action.textToSend.length == 0) {
        [_textInputSender sendBackspaceWithCompletion:nil];
    } else if (action.backspaceCount > 0 || action.textToSend.length > 0) {
        [_textInputSender sendBackspaces:action.backspaceCount
                                thenText:action.textToSend
                             submitEnter:NO
                              completion:nil];
    }

    if (action.shouldResetFieldToSentinel) {
        // Reset text field back to known state only when not composing or dictating.
        textField.text = SLDirectKeyboardSentinel;
        UITextRange *textRange = [textField textRangeFromPosition:textField.endOfDocument
                                                       toPosition:textField.endOfDocument];
        [textField setSelectedTextRange:textRange];
    }
}

#if !TARGET_OS_TV
- (void)textInputModeDidChange:(NSNotification *)notification {
    (void)notification;
    if (!keyInputField.isFirstResponder) {
        return;
    }
    if (![self isDirectFieldInDictationMode]) {
        [self flushPendingDirectKeyboardInput];
    }
}

- (void)flushPendingDirectKeyboardInput {
    if (!keyInputField.isFirstResponder) {
        return;
    }
    BOOL hasMarkedText = (keyInputField.markedTextRange != nil);
    BOOL isDictation = [self isDirectFieldInDictationMode];
    SLDirectKeyboardInputAction *action = [_directInputBuffer flushPendingWithText:keyInputField.text
                                                                     hasMarkedText:hasMarkedText
                                                                   isDictationMode:isDictation];
    [self applyDirectKeyboardInputAction:action toTextField:keyInputField isDictationMode:isDictation];
}
#endif

- (void)onKeyboardPressed:(UITextField *)textField {
    BOOL hasMarkedText = (textField.markedTextRange != nil);
    BOOL isDictation = [self isDirectFieldInDictationMode];
    SLDirectKeyboardInputAction *action = [_directInputBuffer processEditingChangedWithText:textField.text
                                                                              hasMarkedText:hasMarkedText
                                                                            isDictationMode:isDictation];
    [self applyDirectKeyboardInputAction:action toTextField:textField isDictationMode:isDictation];
}

- (void)specialCharPressed:(UIKeyCommand *)cmd {
    struct KeyEvent event = [KeyboardSupport translateKeyEvent:0x20 withModifierFlags:[cmd modifierFlags]];
    event.keycode = [[dictCodes valueForKey:[cmd input]] intValue];
    [self sendLowLevelEvent:event];
}

- (void)keyPressed:(UIKeyCommand *)cmd {
    struct KeyEvent event = [KeyboardSupport translateKeyEvent:[[cmd input] characterAtIndex:0] withModifierFlags:[cmd modifierFlags]];
    [self sendLowLevelEvent:event];
}

- (void)sendLowLevelEvent:(struct KeyEvent)event {
    dispatch_block_t sendBlock = ^{
        // When we want to send a modified key (like uppercase letters) we need to send the
        // modifier ("shift") seperately from the key itself.
        if (event.modifier != 0) {
            LiSendKeyboardEvent(event.modifierKeycode, KEY_ACTION_DOWN, event.modifier);
        }
        // Let the host know these are not (necessarily) normalized to US English scancodes
        LiSendKeyboardEvent2(event.keycode, KEY_ACTION_DOWN, event.modifier, SS_KBE_FLAG_NON_NORMALIZED);
        usleep(50 * 1000);
        LiSendKeyboardEvent2(event.keycode, KEY_ACTION_UP, event.modifier, SS_KBE_FLAG_NON_NORMALIZED);
        if (event.modifier != 0) {
            LiSendKeyboardEvent(event.modifierKeycode, KEY_ACTION_UP, event.modifier);
        }
    };
    if (_textInputSender != nil) {
        [_textInputSender sendSerializedBlock:sendBlock completion:nil];
    } else {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), sendBlock);
    }
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (NSArray<UIKeyCommand *> *)keyCommands
{
    NSString *charset = @"qwertyuiopasdfghjklzxcvbnm1234567890\t§[]\\'\"/.,`<>-´ç+`¡'º;ñ= ";
    
    NSMutableArray<UIKeyCommand *> * commands = [NSMutableArray<UIKeyCommand *> array];
    dictCodes = [[NSDictionary alloc] initWithObjectsAndKeys: [NSNumber numberWithInt: 0x0d], @"\r", [NSNumber numberWithInt: 0x08], @"\b", [NSNumber numberWithInt: 0x1b], UIKeyInputEscape, [NSNumber numberWithInt: 0x28], UIKeyInputDownArrow, [NSNumber numberWithInt: 0x26], UIKeyInputUpArrow, [NSNumber numberWithInt: 0x25], UIKeyInputLeftArrow, [NSNumber numberWithInt: 0x27], UIKeyInputRightArrow, nil];
    
    [charset enumerateSubstringsInRange:NSMakeRange(0, charset.length)
                                options:NSStringEnumerationByComposedCharacterSequences
                             usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:0 action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierShift action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierControl action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierAlternate action:@selector(keyPressed:)]];
                             }];
    
    for (NSString *c in [dictCodes keyEnumerator]) {
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:0
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift | UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift | UIKeyModifierControl
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierControl
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierControl | UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
    }
    
    return commands;
}

- (void)connectedStateDidChangeWithIdentifier:(NSUUID * _Nonnull)identifier isConnected:(BOOL)isConnected {
    NSLog(@"Citrix X1 mouse state change: %@ -> %s",
          identifier, isConnected ? "connected" : "disconnected");
}

- (void)mouseDidMoveWithIdentifier:(NSUUID * _Nonnull)identifier deltaX:(int16_t)deltaX deltaY:(int16_t)deltaY {
    accumulatedMouseDeltaX += deltaX / X1_MOUSE_SPEED_DIVISOR;
    accumulatedMouseDeltaY += deltaY / X1_MOUSE_SPEED_DIVISOR;
    
    short shortX = (short)accumulatedMouseDeltaX;
    short shortY = (short)accumulatedMouseDeltaY;
    
    if (shortX == 0 && shortY == 0) {
        return;
    }
    
    LiSendMouseMoveEvent(shortX, shortY);
    
    accumulatedMouseDeltaX -= shortX;
    accumulatedMouseDeltaY -= shortY;
}

- (int) buttonFromX1ButtonCode:(enum X1MouseButton)button {
    switch (button) {
        case X1MouseButtonLeft:
            return BUTTON_LEFT;
        case X1MouseButtonRight:
            return BUTTON_RIGHT;
        case X1MouseButtonMiddle:
            return BUTTON_MIDDLE;
        default:
            return -1;
    }
}

- (void)mouseDownWithIdentifier:(NSUUID * _Nonnull)identifier button:(enum X1MouseButton)button {
    LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, [self buttonFromX1ButtonCode:button]);
}

- (void)mouseUpWithIdentifier:(NSUUID * _Nonnull)identifier button:(enum X1MouseButton)button {
    LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, [self buttonFromX1ButtonCode:button]);
}

- (void)wheelDidScrollWithIdentifier:(NSUUID * _Nonnull)identifier deltaZ:(int8_t)deltaZ {
    LiSendScrollEvent(deltaZ);
}

#if !TARGET_OS_TV
- (BOOL)isMultipleTouchEnabled {
    return YES;
}
#endif

@end
