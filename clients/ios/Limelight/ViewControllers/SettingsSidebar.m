#import "SettingsSidebar.h"
#import "SLClipboardSyncManager.h"
#import "SLKeyboardFrameTracker.h"
#import "StreamSettingsContainerViewController.h"

// Coordinates presentation; all region layout and containment belongs to the container VC.
@implementation SettingsSidebar {
    __weak UIViewController *_parent;
    __weak UIViewController *_overlayParent;
    StreamSettingsContainerViewController *_container;
}

- (instancetype)initWithParent:(UIViewController *)parent {
    return [self initWithParent:parent overlayParent:parent];
}

- (instancetype)initWithParent:(UIViewController *)parent overlayParent:(UIViewController *)overlayParent {
    if ((self = [super init])) {
        [SLKeyboardFrameTracker sharedTracker];
        _parent = parent;
        _overlayParent = overlayParent;
        _onScreenControlsAvailable = YES;
        _clipboardSyncEnabled = [SLClipboardSyncManager isClipboardSyncEnabled];
    }
    return self;
}

- (SettingsViewController *)settings { return _container.settings; }
- (UIView *)view { return _container.dismissMaskView; }
- (BOOL)isVisible { return _container != nil; }

- (void)showForHost:(TemporaryHost *)host frame:(CGRect)frame streaming:(BOOL)streaming {
    if (self.visible) { [self close]; return; }
    if (_parent == nil || !streaming) return;
    _container = [[StreamSettingsContainerViewController alloc] initWithStoryboard:_overlayParent.storyboard host:host];
    _container.onScreenControlsAvailable = self.onScreenControlsAvailable;
    _container.remoteRoute = self.remoteRoute;
    _container.keyboardVisible = self.keyboardVisible;
    _container.bottomSheetMode = self.bottomSheetMode;
    _container.clipboardSyncEnabled = self.clipboardSyncEnabled;
    _container.micStatusSnapshot = self.micStatusSnapshot;
    __weak typeof(self) weakSelf = self;
    _container.settingsChanged = ^{ if (weakSelf.settingsChanged) weakSelf.settingsChanged(); };
    _container.dismissHandler = ^{ [weakSelf close]; };
    _container.rotateScreenHandler = ^{ if (weakSelf.rotateScreenHandler) weakSelf.rotateScreenHandler(); };
    _container.exitStreamHandler = ^{ if (weakSelf.exitStreamHandler) weakSelf.exitStreamHandler(); };
    _container.keyboardToggleHandler = ^{ if (weakSelf.keyboardToggleHandler) weakSelf.keyboardToggleHandler(); };
    _container.keyboardShortcutHandler = ^(KeyboardShortcut *shortcut) { if (weakSelf.keyboardShortcutHandler) weakSelf.keyboardShortcutHandler(shortcut); };
    _container.shortcutEditingHandler = ^{ if (weakSelf.shortcutEditingHandler) weakSelf.shortcutEditingHandler(); };
    _container.customizeGamepadLayoutHandler = ^{ if (weakSelf.customizeGamepadLayoutHandler) weakSelf.customizeGamepadLayoutHandler(); };
    _container.bitrateInteractionStartedHandler = ^{ if (weakSelf.bitrateInteractionStartedHandler) weakSelf.bitrateInteractionStartedHandler(); };
    _container.videoSettingsChanged = ^(ManualVideoSettings *settings, ManualVideoFields fields) {
        if (weakSelf.videoSettingsChanged) weakSelf.videoSettingsChanged(settings, fields);
    };
    _container.clipboardSyncChangedHandler = ^(BOOL enabled) {
        if (weakSelf.clipboardSyncChangedHandler) weakSelf.clipboardSyncChangedHandler(enabled);
    };
    _container.sendClipboardHandler = ^(void (^completion)(NSString *statusMessage, BOOL isError)) {
        if (weakSelf.sendClipboardHandler) weakSelf.sendClipboardHandler(completion);
    };
    _container.sendClipboardTextHandler = ^(NSString *text, void (^completion)(NSString *statusMessage, BOOL isError)) {
        if (weakSelf.sendClipboardTextHandler) weakSelf.sendClipboardTextHandler(text, completion);
    };
    _container.micModeChangedHandler = ^(SLMicMode mode) {
        if (weakSelf.micModeChangedHandler) weakSelf.micModeChangedHandler(mode);
    };
    _container.micToggleMuteOrManualHandler = ^{
        if (weakSelf.micToggleMuteOrManualHandler) weakSelf.micToggleMuteOrManualHandler();
    };
    _container.micKeepBluetoothA2DPChangedHandler = ^(BOOL keepA2DP) {
        if (weakSelf.micKeepBluetoothA2DPChangedHandler) weakSelf.micKeepBluetoothA2DPChangedHandler(keepA2DP);
    };
    [_parent addChildViewController:_container];
    _container.view.frame = _parent.view.bounds;
    _container.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_parent.view addSubview:_container.view];
    [self layoutInFrame:frame];
    [_container didMoveToParentViewController:_parent];
    if (self.bottomSheetMode && _container.view.window != nil) {
        [_container animatePresentation];
    }
    if (self.visibilityChanged) self.visibilityChanged(YES);
    UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, _container.view);
}

- (void)layoutInFrame:(CGRect)frame {
    if (_container == nil) return;
    _container.view.frame = _parent.view.bounds;
    CGRect localFrame = [_overlayParent.view convertRect:frame toView:_parent.view];
    [_container layoutSidebarInFrame:localFrame];
    [_container placeDismissMaskInView:_overlayParent.view excludingFrame:frame];
}

- (void)close {
    [self closeAnimated:self.bottomSheetMode];
}

- (void)closeImmediately {
    [self closeAnimated:NO];
}

- (void)closeAnimated:(BOOL)animated {
    if (_container == nil) return;
    StreamSettingsContainerViewController *container = _container;
    [container.view endEditing:YES];
    [container saveSettings];
    if (self.settingsChanged) self.settingsChanged();
    [container willMoveToParentViewController:nil];
    [container removeFromParentViewController];
    _container = nil;
    if (self.visibilityChanged) self.visibilityChanged(NO);
    UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, nil);
    if (animated && container.bottomSheetMode && container.view.window != nil) {
        container.view.userInteractionEnabled = NO;
        [container animateDismissalWithCompletion:^{
            [container.dismissMaskView removeFromSuperview];
            [container.view removeFromSuperview];
        }];
    }
    else {
        [container.dismissMaskView removeFromSuperview];
        [container.view removeFromSuperview];
    }
}

- (void)setBottomSheetMode:(BOOL)bottomSheetMode {
    _bottomSheetMode = bottomSheetMode;
    _container.bottomSheetMode = bottomSheetMode;
}

- (void)setKeyboardVisible:(BOOL)keyboardVisible {
    _keyboardVisible = keyboardVisible;
    _container.keyboardVisible = keyboardVisible;
}

- (void)setOnScreenControlsAvailable:(BOOL)onScreenControlsAvailable {
    _onScreenControlsAvailable = onScreenControlsAvailable;
    _container.onScreenControlsAvailable = onScreenControlsAvailable;
}

- (void)setRemoteRoute:(BOOL)remoteRoute {
    _remoteRoute = remoteRoute;
    _container.remoteRoute = remoteRoute;
}

- (void)setClipboardSyncEnabled:(BOOL)clipboardSyncEnabled {
    _clipboardSyncEnabled = clipboardSyncEnabled;
    _container.clipboardSyncEnabled = clipboardSyncEnabled;
}

- (void)updateClipboardSyncEnabled:(BOOL)enabled statusMessage:(NSString *)message isError:(BOOL)isError {
    _clipboardSyncEnabled = enabled;
    [_container updateClipboardSyncEnabled:enabled statusMessage:message isError:isError];
}

- (void)setMicStatusSnapshot:(SLMicStatusSnapshot *)micStatusSnapshot {
    _micStatusSnapshot = [micStatusSnapshot copy];
    _container.micStatusSnapshot = _micStatusSnapshot;
}

- (void)updateMicStatusSnapshot:(SLMicStatusSnapshot *)snapshot {
    _micStatusSnapshot = [snapshot copy];
    [_container updateMicStatusSnapshot:snapshot];
}

- (void)updateManualVideoSettings:(ManualVideoSettings *)settings available:(BOOL)available updating:(BOOL)updating message:(NSString *)message {
    [self updateManualVideoSettings:settings available:available updating:updating message:message isError:NO confirmedBitrateBudget:0];
}

- (void)updateManualVideoSettings:(ManualVideoSettings *)settings
                        available:(BOOL)available
                         updating:(BOOL)updating
                          message:(NSString *)message
                          isError:(BOOL)isError
           confirmedBitrateBudget:(NSInteger)confirmedBitrateBudget {
    [_container updateManualVideoSettings:settings
                                available:available
                                 updating:updating
                                  message:message
                                  isError:isError
                   confirmedBitrateBudget:confirmedBitrateBudget];
}
@end
