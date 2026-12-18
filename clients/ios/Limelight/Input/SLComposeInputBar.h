//
//  SLComposeInputBar.h
//  Moonlight
//
//  Native Compose Bar overlay docked above KeyboardShortcutBar and the iOS
//  keyboard via SLKeyboardFrameTracker.
//

#import <UIKit/UIKit.h>

#if !TARGET_OS_TV

NS_ASSUME_NONNULL_BEGIN

@interface SLComposeInputBar : UIView

@property (nonatomic, readonly) UITextView *textView;
@property (nonatomic, copy) NSString *draftText;
@property (nonatomic, readonly) BOOL hasDraftText;
@property (nonatomic) BOOL autoSubmitEnabled;

/// Invoked when the user taps Send (submitEnter follows autoSubmitEnabled) or Cmd+Return (submitEnter=YES).
@property (nonatomic, copy, nullable) void (^sendHandler)(NSString *text, BOOL submitEnter);

/// Invoked whenever the preferred height changes (e.g. text grows from 1 to 4 lines).
@property (nonatomic, copy, nullable) void (^preferredHeightDidChange)(void);

/// Invoked when the compose UITextView begins or finishes editing.
@property (nonatomic, copy, nullable) void (^editingDidBeginHandler)(void);
@property (nonatomic, copy, nullable) void (^editingDidEndHandler)(void);

- (void)attachInputAccessoryView:(nullable UIView *)accessoryView;
- (CGFloat)preferredHeightForWidth:(CGFloat)width;
- (void)clearDraft;
- (BOOL)beginComposing;
- (BOOL)endComposing;

@end

NS_ASSUME_NONNULL_END

#endif
