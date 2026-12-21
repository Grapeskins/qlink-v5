#import <UIKit/UIKit.h>
#import "ManualVideoSettings.h"
#import "SLMicProtocol.h"

@class TemporaryHost, SettingsViewController, KeyboardShortcut;

// Owns the stream-only settings workspace and its region controllers.
@interface StreamSettingsContainerViewController : UIViewController
@property (nonatomic, readonly) SettingsViewController *settings;
@property (nonatomic, readonly) UIView *dismissMaskView;
@property (nonatomic, copy) void (^settingsChanged)(void);
@property (nonatomic, copy) void (^dismissHandler)(void);
@property (nonatomic, copy) void (^rotateScreenHandler)(void);
@property (nonatomic, copy) void (^exitStreamHandler)(void);
@property (nonatomic, copy) void (^bitrateInteractionStartedHandler)(void);
@property (nonatomic, copy) void (^videoSettingsChanged)(ManualVideoSettings *settings, ManualVideoFields fields);
@property (nonatomic) BOOL onScreenControlsAvailable;
@property (nonatomic) BOOL remoteRoute;
@property (nonatomic) BOOL keyboardVisible;
@property (nonatomic) BOOL bottomSheetMode;
@property (nonatomic) BOOL clipboardSyncEnabled;
@property (nonatomic, copy) void (^keyboardToggleHandler)(void);
@property (nonatomic, copy) void (^keyboardShortcutHandler)(KeyboardShortcut *shortcut);
@property (nonatomic, copy) void (^shortcutEditingHandler)(void);
@property (nonatomic, copy) void (^customizeGamepadLayoutHandler)(void);
@property (nonatomic, copy) void (^clipboardSyncChangedHandler)(BOOL enabled);
@property (nonatomic, copy) void (^sendClipboardHandler)(void (^completion)(NSString *statusMessage, BOOL isError));
@property (nonatomic, copy) void (^sendClipboardTextHandler)(NSString *text, void (^completion)(NSString *statusMessage, BOOL isError));
@property (nonatomic, strong) SLMicStatusSnapshot *micStatusSnapshot;
@property (nonatomic, copy) void (^micModeChangedHandler)(SLMicMode mode);
@property (nonatomic, copy) void (^micToggleMuteOrManualHandler)(void);
@property (nonatomic, copy) void (^micKeepBluetoothA2DPChangedHandler)(BOOL keepA2DP);
- (instancetype)initWithStoryboard:(UIStoryboard *)storyboard host:(TemporaryHost *)host;
- (void)layoutSidebarInFrame:(CGRect)frame;
- (void)placeDismissMaskInView:(UIView *)view excludingFrame:(CGRect)frame;
- (void)animatePresentation;
- (void)animateDismissalWithCompletion:(void (^)(void))completion;
- (void)saveSettings;
- (void)updateManualVideoSettings:(ManualVideoSettings *)settings available:(BOOL)available updating:(BOOL)updating message:(NSString *)message;
- (void)updateManualVideoSettings:(ManualVideoSettings *)settings
                        available:(BOOL)available
                         updating:(BOOL)updating
                          message:(NSString *)message
                          isError:(BOOL)isError
           confirmedBitrateBudget:(NSInteger)confirmedBitrateBudget;
- (void)updateClipboardSyncEnabled:(BOOL)enabled statusMessage:(NSString *)message isError:(BOOL)isError;
- (void)updateMicStatusSnapshot:(SLMicStatusSnapshot *)snapshot;
@end
