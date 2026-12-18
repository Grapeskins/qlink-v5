#import "KeyboardShortcutBar.h"

@interface KeyboardShortcutScrollView : UIScrollView
@end
@implementation KeyboardShortcutScrollView
- (BOOL)touchesShouldCancelInContentView:(UIView *)view {
    // A swipe that begins on a key must cancel its press and scroll the toolbar.
    return YES;
}
@end

@implementation KeyboardShortcutBar {
    KeyboardShortcutStore *_store;
    UIButton *_modeToggleButton;
    UIView *_modeDivider;
    UIStackView *_keys;
    NSMutableDictionary<NSNumber *, UIButton *> *_modifierButtons;
}

- (instancetype)initWithShortcutStore:(KeyboardShortcutStore *)store {
    return [self initWithShortcutStore:store hostPlatform:nil];
}

- (instancetype)initWithShortcutStore:(KeyboardShortcutStore *)store hostPlatform:(NSString *)hostPlatform {
    if ((self = [super initWithFrame:CGRectMake(0, 0, 0, 52)])) {
        _store = store; _hostPlatform = [hostPlatform copy]; _composeModeEnabled = YES; self.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        self.accessibilityIdentifier = @"keyboard-shortcut-toolbar";
        self.backgroundColor = UIColor.secondarySystemBackgroundColor;
        __weak typeof(self) weakSelf = self;

        _modeToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _modeToggleButton.translatesAutoresizingMaskIntoConstraints = NO;
        _modeToggleButton.accessibilityIdentifier = @"keyboard-mode-toggle";
        [_modeToggleButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_modeToggleButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_modeToggleButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
            (void)action;
            KeyboardShortcutBar *bar = weakSelf;
            if (!bar) return;
            bar.composeModeEnabled = !bar.composeModeEnabled;
            if (bar.composeModeToggleHandler) {
                bar.composeModeToggleHandler(bar.composeModeEnabled);
            }
        }] forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_modeToggleButton];

        _modeDivider = [[UIView alloc] init];
        _modeDivider.translatesAutoresizingMaskIntoConstraints = NO;
        _modeDivider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        [self addSubview:_modeDivider];

        UIScrollView *scroll = [[KeyboardShortcutScrollView alloc] init];
        scroll.translatesAutoresizingMaskIntoConstraints = NO;
        scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        scroll.alwaysBounceHorizontal = YES; scroll.showsHorizontalScrollIndicator = NO;
        scroll.delaysContentTouches = NO; scroll.directionalLockEnabled = YES;
        scroll.canCancelContentTouches = YES;
        scroll.clipsToBounds = YES;
        scroll.accessibilityIdentifier = @"keyboard-shortcut-scroll";
        _keys = [[UIStackView alloc] init]; _keys.axis = UILayoutConstraintAxisHorizontal; _keys.spacing = 6;
        _keys.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:scroll]; [scroll addSubview:_keys];
        UIButton *dismiss = [UIButton buttonWithType:UIButtonTypeSystem];
        dismiss.translatesAutoresizingMaskIntoConstraints = NO;
        [dismiss setImage:[UIImage systemImageNamed:@"keyboard.chevron.compact.down"] forState:UIControlStateNormal];
        dismiss.tintColor = UIColor.labelColor;
        dismiss.accessibilityIdentifier = @"keyboard-dismiss";
        dismiss.accessibilityLabel = NSLocalizedStringFromTable(@"keyboard.hide", @"KeyboardShortcuts", nil);
        [dismiss addAction:[UIAction actionWithHandler:^(UIAction *action) { if (weakSelf.dismissHandler) weakSelf.dismissHandler(); }] forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:dismiss];
        [NSLayoutConstraint activateConstraints:@[
            [_modeToggleButton.leadingAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.leadingAnchor constant:8],
            [_modeToggleButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_modeToggleButton.heightAnchor constraintEqualToConstant:36],
            [_modeToggleButton.widthAnchor constraintGreaterThanOrEqualToConstant:52],
            [_modeDivider.leadingAnchor constraintEqualToAnchor:_modeToggleButton.trailingAnchor constant:6],
            [_modeDivider.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_modeDivider.widthAnchor constraintEqualToConstant:1],
            [_modeDivider.heightAnchor constraintEqualToConstant:24],
            [dismiss.widthAnchor constraintEqualToConstant:44], [dismiss.heightAnchor constraintEqualToConstant:44],
            [dismiss.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [dismiss.trailingAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.trailingAnchor constant:-4],
            [scroll.topAnchor constraintEqualToAnchor:self.topAnchor constant:4],
            [scroll.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-4],
            [scroll.leadingAnchor constraintEqualToAnchor:_modeDivider.trailingAnchor constant:6],
            [scroll.trailingAnchor constraintEqualToAnchor:dismiss.leadingAnchor constant:-6],
            [_keys.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
            [_keys.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
            [_keys.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
            [_keys.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
            [_keys.heightAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.heightAnchor]]];
        [self updateModeToggleAppearance];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reloadShortcuts) name:KeyboardShortcutsDidChangeNotification object:nil];
        [self reloadShortcuts];
    }
    return self;
}

- (void)setComposeModeEnabled:(BOOL)composeModeEnabled {
    _composeModeEnabled = composeModeEnabled;
    [self updateModeToggleAppearance];
}

- (void)updateModeToggleAppearance {
    UIButtonConfiguration *config = _composeModeEnabled
        ? [UIButtonConfiguration filledButtonConfiguration]
        : [UIButtonConfiguration tintedButtonConfiguration];
    NSString *title = _composeModeEnabled
        ? NSLocalizedStringFromTable(@"keyboard.mode.compose", @"KeyboardShortcuts", nil)
        : NSLocalizedStringFromTable(@"keyboard.mode.direct", @"KeyboardShortcuts", nil);
    UIImageSymbolConfiguration *symbolConfig = [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold];
    config.image = [UIImage systemImageNamed:(_composeModeEnabled ? @"text.bubble.fill" : @"keyboard") withConfiguration:symbolConfig];
    config.imagePadding = 4.0;
    config.title = title;
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.contentInsets = NSDirectionalEdgeInsetsMake(5.0, 9.0, 5.0, 10.0);
    config.baseBackgroundColor = _composeModeEnabled ? UIColor.systemBlueColor : UIColor.tertiarySystemFillColor;
    config.baseForegroundColor = _composeModeEnabled ? UIColor.whiteColor : UIColor.labelColor;
    config.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
        NSMutableDictionary *updated = [attrs mutableCopy];
        updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        return updated;
    };
    _modeToggleButton.configuration = config;
    _modeToggleButton.selected = _composeModeEnabled;
    _modeToggleButton.accessibilityLabel = title;
    _modeToggleButton.accessibilityTraits = UIAccessibilityTraitButton | (_composeModeEnabled ? UIAccessibilityTraitSelected : 0);
}
- (CGSize)intrinsicContentSize { return CGSizeMake(UIViewNoIntrinsicMetric, 52); }
- (CGSize)sizeThatFits:(CGSize)size { return CGSizeMake(size.width, 52); }
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (UIButton *)buttonWithTitle:(NSString *)title {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *configuration = [UIButtonConfiguration tintedButtonConfiguration];
    configuration.title = title;
    configuration.baseForegroundColor = UIColor.labelColor;
    configuration.baseBackgroundColor = UIColor.tertiarySystemFillColor;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(6, 10, 6, 10);
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline]; return updated;
    };
    button.configuration = configuration;
    [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [button setContentHuggingPriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    button.titleLabel.numberOfLines = 1;
    [button.widthAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    return button;
}

- (void)reloadShortcuts {
    for (UIView *view in [_keys.arrangedSubviews copy]) { [_keys removeArrangedSubview:view]; [view removeFromSuperview]; }
    _modifierButtons = [NSMutableDictionary dictionary];
    BOOL macOS = [KeyboardShortcut isMacOSHostPlatform:self.hostPlatform];
    NSArray *keys = macOS
        ? @[@[@"⌘", @0x5B, @(KeyboardShortcutWindows)], @[@"Esc", @0x1B, @0],
            @[@"Tab", @0x09, @0], @[@"⌃", @0xA2, @(KeyboardShortcutControl)],
            @[@"⌥", @0xA4, @(KeyboardShortcutAlt)], @[@"⇧", @0xA0, @(KeyboardShortcutShift)], @[@"Del", @0x2E, @0]]
        : @[@[@"Win", @0x5B, @(KeyboardShortcutWindows)], @[@"Esc", @0x1B, @0],
            @[@"Tab", @0x09, @0], @[@"Ctrl", @0xA2, @(KeyboardShortcutControl)],
            @[@"Alt", @0xA4, @(KeyboardShortcutAlt)], @[@"Shift", @0xA0, @(KeyboardShortcutShift)], @[@"Del", @0x2E, @0]];
    __weak typeof(self) weakSelf = self;
    for (NSArray *key in keys) {
        UIButton *button = [self buttonWithTitle:key[0]];
        unsigned short code = [key[1] unsignedShortValue]; BOOL toggle = [key[2] unsignedIntegerValue] != 0;
        button.accessibilityIdentifier = [NSString stringWithFormat:@"keyboard-key-%u", code];
        [button addAction:[UIAction actionWithHandler:^(UIAction *action) { if (weakSelf.keyHandler) weakSelf.keyHandler(code, toggle); }] forControlEvents:UIControlEventTouchUpInside];
        if (toggle) _modifierButtons[key[2]] = button;
        [_keys addArrangedSubview:button];
    }
    for (KeyboardShortcut *shortcut in [_store allShortcutsForHostPlatform:self.hostPlatform]) {
        UIButton *button = [self buttonWithTitle:shortcut.name];
        button.accessibilityIdentifier = [@"keyboard-shortcut-" stringByAppendingString:shortcut.identifier];
        button.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", shortcut.name, [shortcut combinationForMacOS:macOS]];
        [button addAction:[UIAction actionWithHandler:^(UIAction *action) { if (weakSelf.shortcutHandler) weakSelf.shortcutHandler(shortcut); }] forControlEvents:UIControlEventTouchUpInside];
        [_keys addArrangedSubview:button];
    }
    [self setActiveModifiers:_activeModifiers];
}
- (void)setActiveModifiers:(KeyboardShortcutModifiers)activeModifiers {
    _activeModifiers = activeModifiers;
    [_modifierButtons enumerateKeysAndObjectsUsingBlock:^(NSNumber *flag, UIButton *button, BOOL *stop) {
        BOOL selected = (activeModifiers & flag.unsignedIntegerValue) != 0;
        UIButtonConfiguration *configuration = button.configuration;
        configuration.baseBackgroundColor = selected ? UIColor.systemPurpleColor : UIColor.tertiarySystemFillColor;
        button.configuration = configuration; button.selected = selected;
        button.accessibilityTraits = UIAccessibilityTraitButton | (selected ? UIAccessibilityTraitSelected : 0);
    }];
}
@end
