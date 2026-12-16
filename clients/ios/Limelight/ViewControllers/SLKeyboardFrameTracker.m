#import "SLKeyboardFrameTracker.h"

#if !TARGET_OS_TV

NSNotificationName const SLKeyboardFrameDidChangeNotification = @"SLKeyboardFrameDidChangeNotification";

@implementation SLKeyboardFrameTracker {
    CGRect _keyboardFrameInScreen;
    BOOL _keyboardVisible;
}

+ (instancetype)sharedTracker {
    static SLKeyboardFrameTracker *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _keyboardFrameInScreen = CGRectZero;
        _keyboardVisible = NO;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        for (NSNotificationName name in @[
            UIKeyboardWillChangeFrameNotification,
            UIKeyboardWillShowNotification,
            UIKeyboardWillHideNotification,
            UIKeyboardDidChangeFrameNotification,
            UIKeyboardDidShowNotification,
            UIKeyboardDidHideNotification,
        ]) {
            [center addObserver:self selector:@selector(handleKeyboardNotification:) name:name object:nil];
        }
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)reset {
    _keyboardFrameInScreen = CGRectZero;
    _keyboardVisible = NO;
}

+ (CGRect)activeScreenBounds {
    UIWindow *keyWindow = nil;
    UIWindow *fallbackWindow = nil;
    UIWindowScene *activeScene = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        BOOL isForegroundActive = (windowScene.activationState == UISceneActivationStateForegroundActive);
        if (isForegroundActive && activeScene == nil) {
            activeScene = windowScene;
        }
        for (UIWindow *window in windowScene.windows) {
            if (window.hidden) {
                continue;
            }
            if (isForegroundActive && window.isKeyWindow) {
                keyWindow = window;
                break;
            }
            if (fallbackWindow == nil) {
                fallbackWindow = window;
            }
        }
        if (keyWindow != nil) {
            break;
        }
    }
    UIWindow *window = keyWindow ?: fallbackWindow;
    if (window != nil && !CGRectIsEmpty(window.screen.bounds)) {
        return window.screen.bounds;
    }
    if (activeScene != nil && !CGRectIsEmpty(activeScene.screen.bounds)) {
        return activeScene.screen.bounds;
    }
    return UIScreen.mainScreen.bounds;
}

- (void)handleKeyboardNotification:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleKeyboardNotification:notification];
        });
        return;
    }
    NSNotificationName name = notification.name;
    if ([name isEqualToString:UIKeyboardWillHideNotification] ||
        [name isEqualToString:UIKeyboardDidHideNotification]) {
        _keyboardVisible = NO;
        _keyboardFrameInScreen = CGRectZero;
    } else {
        NSValue *frameValue = notification.userInfo[UIKeyboardFrameEndUserInfoKey];
        if (![frameValue isKindOfClass:NSValue.class]) {
            return;
        }
        CGRect endFrame = frameValue.CGRectValue;
        CGRect screenBounds = [self.class activeScreenBounds];
        CGRect overlap = CGRectIntersection(endFrame, screenBounds);
        BOOL hidden = CGRectIsNull(endFrame) ||
            CGRectIsEmpty(endFrame) ||
            CGRectIsNull(overlap) ||
            CGRectIsEmpty(overlap) ||
            overlap.size.height <= 1.0 ||
            CGRectGetMinY(endFrame) >= CGRectGetMaxY(screenBounds) - 1.0;
        if (hidden) {
            _keyboardVisible = NO;
            _keyboardFrameInScreen = CGRectZero;
        } else {
            _keyboardFrameInScreen = endFrame;
            _keyboardVisible = YES;
        }
    }
    [NSNotificationCenter.defaultCenter postNotificationName:SLKeyboardFrameDidChangeNotification
                                                      object:self
                                                    userInfo:notification.userInfo];
}

+ (CGRect)keyboardFrameForScreenFrame:(CGRect)screenFrame inView:(UIView *)view {
    if (view == nil || view.window == nil || CGRectIsNull(screenFrame) || CGRectIsEmpty(screenFrame)) {
        return CGRectZero;
    }
    UIWindow *window = view.window;
    CGRect windowFrame = [window convertRect:screenFrame fromWindow:nil];
    // Ignore floating/undocked keyboards (e.g. iPad floating keyboard), matching
    // UIView.keyboardLayoutGuide's default followsUndockedKeyboard = NO behavior.
    if (CGRectGetMaxY(windowFrame) < CGRectGetMaxY(window.bounds) - 1.0) {
        return CGRectZero;
    }
    CGRect localFrame = [view convertRect:windowFrame fromView:window];
    CGRect intersection = CGRectIntersection(view.bounds, localFrame);
    if (CGRectIsNull(intersection) || CGRectIsEmpty(intersection)) {
        return CGRectZero;
    }
    return intersection;
}

+ (CGFloat)keyboardOverlapForScreenFrame:(CGRect)screenFrame inView:(UIView *)view {
    CGRect keyboardFrame = [self keyboardFrameForScreenFrame:screenFrame inView:view];
    if (CGRectIsEmpty(keyboardFrame)) {
        return 0;
    }
    CGFloat viewHeight = MAX(0, CGRectGetHeight(view.bounds));
    return MIN(viewHeight, MAX(0, CGRectGetHeight(keyboardFrame)));
}

- (CGRect)keyboardFrameInView:(UIView *)view {
    if (!_keyboardVisible) {
        return CGRectZero;
    }
    return [self.class keyboardFrameForScreenFrame:_keyboardFrameInScreen inView:view];
}

- (CGFloat)keyboardOverlapInView:(UIView *)view {
    if (!_keyboardVisible) {
        return 0;
    }
    return [self.class keyboardOverlapForScreenFrame:_keyboardFrameInScreen inView:view];
}

- (CGFloat)bottomObstructionInView:(UIView *)view {
    if (view == nil) {
        return 0;
    }
    CGFloat safeBottom = MAX(0, view.safeAreaInsets.bottom);
    CGFloat keyboardOverlap = [self keyboardOverlapInView:view];
    CGFloat viewHeight = MAX(0, CGRectGetHeight(view.bounds));
    return MIN(viewHeight, MAX(safeBottom, keyboardOverlap));
}

- (CGRect)effectiveKeyboardLayoutFrameInView:(UIView *)view {
    if (view == nil) {
        return CGRectZero;
    }
    CGRect bounds = view.bounds;
    CGFloat height = [self bottomObstructionInView:view];
    return CGRectMake(CGRectGetMinX(bounds),
                      CGRectGetMaxY(bounds) - height,
                      CGRectGetWidth(bounds),
                      height);
}

@end

#endif
