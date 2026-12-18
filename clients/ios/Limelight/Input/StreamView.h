//
//  StreamView.h
//  Moonlight
//
//  Created by Cameron Gutman on 10/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "ControllerSupport.h"
#import "OnScreenControls.h"
#import "Moonlight-Swift.h"
#import "StreamConfiguration.h"
#import "TemporarySettings.h"
#if !TARGET_OS_TV
@class KeyboardShortcut;
@class SLComposeInputBar;
#endif

@protocol UserInteractionDelegate <NSObject>

- (void) userInteractionBegan;
- (void) userInteractionEnded;

@end

#if TARGET_OS_TV
@interface StreamView : UIView <X1KitMouseDelegate, UITextFieldDelegate>
#else
@interface StreamView : UIView <X1KitMouseDelegate, UITextFieldDelegate, UIPointerInteractionDelegate>
#endif

- (void) setupStreamView:(ControllerSupport*)controllerSupport
     interactionDelegate:(id<UserInteractionDelegate>)interactionDelegate
                  config:(StreamConfiguration*)streamConfig;
- (void) showOnScreenControls;
- (OnScreenControlsLevel) getCurrentOscState;
- (void)updateVideoWidth:(int)width height:(int)height;
- (CGPoint)adjustCoordinatesForVideoArea:(CGPoint)point;
- (CGSize)getVideoAreaSize;
#if !TARGET_OS_TV
- (UIView *)makeControlsSurface;
- (void)setSeparateControlsMode:(BOOL)separate;
- (void)setSeparateControlsView:(UIView *)view;
- (BOOL)ownsOnScreenControlTouch:(UITouch *)touch;
- (BOOL)shouldOnScreenControlsClaimTouch:(UITouch *)touch;
- (BOOL)isTouchOnInteractiveOnScreenControl:(UITouch *)touch;
- (BOOL)hasActiveOnScreenControlTouches;
- (BOOL)hasActiveInteractiveOnScreenControlTouches;
- (NSSet<UITouch *> *)nonControlTouchesFromSet:(NSSet<UITouch *> *)touches;
- (NSSet<UITouch *> *)nonControlTouchesFromEvent:(UIEvent *)event;
- (void)cancelControlTouches;
- (void)cancelTouchInput;
- (void)applyTouchMode:(TouchMode)touchMode;
@property (nonatomic, readonly) TouchMode touchMode;
- (void)applyAbsoluteTouchMode:(BOOL)absoluteTouchMode;
@property (nonatomic, readonly) BOOL absoluteTouchMode;
- (void)applyOnScreenControlsLevel:(OnScreenControlsLevel)level;
- (VirtualGamepadLayout *)currentVirtualGamepadLayout;
- (void)applyVirtualGamepadLayout:(VirtualGamepadLayout *)layout;
- (void)reloadVirtualGamepadLayout;
@property (nonatomic, copy) void (^videoLayoutChanged)(void);
#endif

- (void)cancelPendingTextInput;

#if !TARGET_OS_TV
- (void)showKeyboard;
- (void)hideKeyboard;
@property (nonatomic, readonly, getter=isKeyboardVisible) BOOL keyboardVisible;
@property (nonatomic, copy) void (^keyboardVisibilityChanged)(BOOL visible);
@property (nonatomic, weak) SLComposeInputBar *composeInputBar;
@property (nonatomic, readonly, getter=isComposeModeEnabled) BOOL composeModeEnabled;
@property (nonatomic, copy) void (^composeModeChanged)(BOOL composeModeEnabled);
- (void)setComposeModeEnabled:(BOOL)composeModeEnabled;
- (void)sendComposedText:(NSString *)text submitEnter:(BOOL)submitEnter;
- (void)sendKeyboardShortcut:(KeyboardShortcut *)shortcut;
- (void) updateCursorLocation:(CGPoint)location isMouse:(BOOL)isMouse;
@property (nonatomic, readonly) BOOL hasLastInteractionPoint;
@property (nonatomic, readonly) CGPoint lastInteractionPoint;
#endif

@end
