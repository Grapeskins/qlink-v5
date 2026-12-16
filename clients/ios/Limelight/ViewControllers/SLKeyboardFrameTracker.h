#import <UIKit/UIKit.h>

#if !TARGET_OS_TV

NS_ASSUME_NONNULL_BEGIN

/// Posted on the main thread after SLKeyboardFrameTracker updates its tracked
/// keyboard frame from a UIKit keyboard notification.
extern NSNotificationName const SLKeyboardFrameDidChangeNotification;

/// Tracks the latest docked keyboard frame via UIKeyboard notifications so
/// in-stream overlays can avoid the keyboard without touching
/// UIView.keyboardLayoutGuide (which can mutate UIWindow's tracked-guides table
/// mid-enumeration on iOS when subviews move into a window).
@interface SLKeyboardFrameTracker : NSObject

+ (instancetype)sharedTracker;

/// Latest known keyboard end frame in screen coordinates (CGRectZero when hidden).
@property (nonatomic, readonly) CGRect keyboardFrameInScreen;

/// YES when a non-empty keyboard frame has been reported and not yet hidden.
@property (nonatomic, readonly, getter=isKeyboardVisible) BOOL keyboardVisible;

/// Returns the docked keyboard frame intersected with `view.bounds` in `view`'s
/// coordinate space, or CGRectZero if the keyboard is hidden, undocked/floating,
/// or does not intersect `view`.
- (CGRect)keyboardFrameInView:(nullable UIView *)view;

/// Returns the vertical bottom overlap (in points, clamped to [0, view height])
/// caused by a docked keyboard inside `view`, or 0 when hidden or non-overlapping.
- (CGFloat)keyboardOverlapInView:(nullable UIView *)view;

/// Returns MAX(view.safeAreaInsets.bottom, [self keyboardOverlapInView:view]),
/// clamped to [0, view height].
- (CGFloat)bottomObstructionInView:(nullable UIView *)view;

/// Returns a rect at the bottom of `view.bounds` representing the docked keyboard
/// or bottom safe area obstruction, matching keyboardLayoutGuide.layoutFrame
/// geometry without registering a UIKeyboardLayoutGuide on `view`.
- (CGRect)effectiveKeyboardLayoutFrameInView:(nullable UIView *)view;

/// Computes bottom keyboard overlap for an explicit screen-space frame in `view`.
+ (CGFloat)keyboardOverlapForScreenFrame:(CGRect)screenFrame inView:(nullable UIView *)view;

/// Resets tracked keyboard state (for deterministic tests).
- (void)reset;

@end

NS_ASSUME_NONNULL_END

#endif
