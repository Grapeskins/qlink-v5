#import <UIKit/UIKit.h>
#import "KeyboardShortcut.h"

NS_ASSUME_NONNULL_BEGIN

@interface KeyboardShortcutBar : UIView
@property (nonatomic, copy, nullable) void (^keyHandler)(unsigned short keyCode, BOOL toggleable);
@property (nonatomic, copy, nullable) void (^shortcutHandler)(KeyboardShortcut *shortcut);
@property (nonatomic, copy, nullable) void (^dismissHandler)(void);
@property (nonatomic, copy, nullable) void (^composeModeToggleHandler)(BOOL composeModeEnabled);
@property (nonatomic, getter=isComposeModeEnabled) BOOL composeModeEnabled;
@property (nonatomic) KeyboardShortcutModifiers activeModifiers;
@property (nonatomic, copy, nullable) NSString *hostPlatform;
- (instancetype)initWithShortcutStore:(KeyboardShortcutStore *)store;
- (instancetype)initWithShortcutStore:(KeyboardShortcutStore *)store hostPlatform:(nullable NSString *)hostPlatform;
@end

NS_ASSUME_NONNULL_END
