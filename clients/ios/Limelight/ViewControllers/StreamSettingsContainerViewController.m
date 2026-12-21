#import "StreamSettingsContainerViewController.h"
#import "SLClipboardSyncManager.h"
#import "SLKeyboardFrameTracker.h"
#import "SettingsViewController.h"
#import "KeyboardShortcutsViewController.h"
#import "KeyboardShortcut.h"
#import "TemporaryHost.h"

static NSString *SidebarText(NSString *key) {
    return NSLocalizedStringFromTable(key, @"StreamTarget", nil);
}

static UIColor *SidebarAccent(void) {
    return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traits) {
        if (traits.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithRed:155.0 / 255.0 green:213.0 / 255.0 blue:173.0 / 255.0 alpha:1.0];
        }
        return [UIColor colorWithRed:32.0 / 255.0 green:98.0 / 255.0 blue:71.0 / 255.0 alpha:1.0];
    }];
}

@interface StreamSettingsDismissMask : UIButton
@property (nonatomic) CGRect excludedFrame;
@end
@implementation StreamSettingsDismissMask
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return !CGRectContainsPoint(self.excludedFrame, point) && [super pointInside:point withEvent:event];
}
@end

static void PinSidebarView(UIView *view, UIView *parent) {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [view.topAnchor constraintEqualToAnchor:parent.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:parent.bottomAnchor],
        [view.leadingAnchor constraintEqualToAnchor:parent.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:parent.trailingAnchor]]];
}

static void SetPanelFramePreservingTransform(UIView *panel, CGRect frame) {
    panel.bounds = CGRectMake(0, 0, frame.size.width, frame.size.height);
    panel.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
}

@interface StreamSettingsActionsViewController : UIViewController
@property (nonatomic, copy) NSString *sectionTitle;
@property (nonatomic) BOOL bottomSheetMode;
@property (nonatomic, copy) void (^rotateHandler)(void);
@property (nonatomic, copy) void (^exitHandler)(void);
@end

@implementation StreamSettingsActionsViewController {
    UILabel *_titleLabel;
    NSLayoutConstraint *_top;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.accessibilityIdentifier = @"sidebar-session-actions";

    UIButton *rotate = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *rotateConfig = [UIButtonConfiguration tintedButtonConfiguration];
    rotateConfig.title = SidebarText(@"sidebar.rotate_screen");
    rotateConfig.image = [UIImage systemImageNamed:@"rotate.right"];
    rotateConfig.imagePadding = 6;
    rotateConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 10, 10, 10);
    UIColor *accent = SidebarAccent();
    rotateConfig.baseForegroundColor = accent;
    rotateConfig.baseBackgroundColor = accent;
    rotateConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        return updated;
    };
    rotate.configuration = rotateConfig;
    rotate.titleLabel.numberOfLines = 1;
    rotate.titleLabel.adjustsFontSizeToFitWidth = YES;
    rotate.titleLabel.minimumScaleFactor = 0.8;
    rotate.accessibilityIdentifier = @"sidebar-rotate-screen";
    rotate.accessibilityLabel = rotateConfig.title;
    [rotate.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [rotate addTarget:self action:@selector(rotateScreen:) forControlEvents:UIControlEventTouchUpInside];

    UIButton *exit = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *configuration = [UIButtonConfiguration tintedButtonConfiguration];
    configuration.title = SidebarText(@"sidebar.exit_stream");
    configuration.image = [UIImage systemImageNamed:@"rectangle.portrait.and.arrow.right"];
    configuration.imagePadding = 6;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(10, 10, 10, 10);
    configuration.baseForegroundColor = UIColor.systemRedColor;
    configuration.baseBackgroundColor = UIColor.systemRedColor;
    configuration.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        return updated;
    };
    exit.configuration = configuration;
    exit.titleLabel.numberOfLines = 1;
    exit.titleLabel.adjustsFontSizeToFitWidth = YES;
    exit.titleLabel.minimumScaleFactor = 0.8;
    exit.accessibilityIdentifier = @"sidebar-exit-stream";
    exit.accessibilityLabel = configuration.title;
    exit.accessibilityHint = SidebarText(@"sidebar.exit_stream_hint");
    [exit.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [exit addTarget:self action:@selector(exitStream:) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *actionsRow = [[UIStackView alloc] initWithArrangedSubviews:@[rotate, exit]];
    actionsRow.axis = UILayoutConstraintAxisHorizontal;
    actionsRow.distribution = UIStackViewDistributionFillEqually;
    actionsRow.spacing = 10;

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = self.sectionTitle;
    _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3];
    _titleLabel.adjustsFontForContentSizeCategory = YES;
    _titleLabel.numberOfLines = 0;
    _titleLabel.textColor = UIColor.labelColor;
    _titleLabel.accessibilityTraits = UIAccessibilityTraitHeader;

    UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:@[actionsRow, _titleLabel]];
    column.axis = UILayoutConstraintAxisVertical;
    column.spacing = 12;
    column.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:column];
    _top = [column.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:12];
    [NSLayoutConstraint activateConstraints:@[
        _top,
        [column.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [column.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [column.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-8]]];
}

- (void)setSectionTitle:(NSString *)sectionTitle {
    _sectionTitle = [sectionTitle copy];
    _titleLabel.text = sectionTitle;
}

- (void)setBottomSheetMode:(BOOL)bottomSheetMode {
    if (_bottomSheetMode == bottomSheetMode) return;
    _bottomSheetMode = bottomSheetMode;
    [self.viewIfLoaded setNeedsLayout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize windowSize = self.view.window.bounds.size;
    BOOL landscape = (windowSize.width > 0 && windowSize.height > 0)
        ? (windowSize.width >= windowSize.height)
        : UIInterfaceOrientationIsLandscape(self.view.window.windowScene.interfaceOrientation);
    _top.constant = 12 + ((landscape || self.bottomSheetMode) ? 0 : self.view.safeAreaInsets.top);
}

- (void)rotateScreen:(UIButton *)sender {
    if (self.rotateHandler) self.rotateHandler();
}

- (void)exitStream:(UIButton *)sender {
    if (self.exitHandler == nil) return;
    sender.enabled = NO;
    self.exitHandler();
}
@end

@interface StreamSettingsMenuViewController : UIViewController
@property (nonatomic) NSInteger selectedIndex;
@property (nonatomic) BOOL keyboardVisible;
@property (nonatomic) BOOL bottomSheetMode;
@property (nonatomic, copy) void (^selectionChanged)(NSInteger index);
@end

@implementation StreamSettingsMenuViewController {
    NSArray<UIButton *> *_buttons;
    UIScrollView *_scroll;
    CGSize _lastViewportSize;
    NSLayoutConstraint *_top;
    NSLayoutConstraint *_bottom;
    NSLayoutConstraint *_bottomToView;
    UIStackView *_menuStack;
    NSArray<NSLayoutConstraint *> *_verticalConstraints;
    NSArray<NSLayoutConstraint *> *_horizontalConstraints;
    NSMutableArray<NSLayoutConstraint *> *_buttonHeights;
    NSArray<UIStackView *> *_itemStacks;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    _buttonHeights = [[NSMutableArray alloc] init];
    self.view.accessibilityIdentifier = @"sidebar-function-menu";
    NSArray *titles = @[SidebarText(@"sidebar.stream"), SidebarText(@"sidebar.keyboard"), SidebarText(@"sidebar.shortcuts"), SidebarText(@"sidebar.desktop")];
    NSArray *symbols = @[@"play.rectangle", @"keyboard", @"command", @"macwindow"];
    NSArray *identifiers = @[@"sidebar-tab-stream", @"sidebar-tab-keyboard", @"sidebar-tab-shortcuts", @"sidebar-tab-desktop"];
    NSMutableArray *buttons = [[NSMutableArray alloc] init];
    NSMutableArray<UIStackView *> *itemStacks = [[NSMutableArray alloc] init];
    for (NSInteger index = 0; index < titles.count; index++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.tag = index;
        button.layer.cornerRadius = 12;
        button.accessibilityIdentifier = identifiers[index];
        button.accessibilityLabel = titles[index];
        [button addTarget:self action:@selector(selectTab:) forControlEvents:UIControlEventTouchUpInside];
        UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbols[index]]];
        icon.tag = 101;
        icon.tintColor = UIColor.secondaryLabelColor;
        icon.contentMode = UIViewContentModeScaleAspectFit;
        [icon.heightAnchor constraintEqualToConstant:22].active = YES;
        [icon.widthAnchor constraintEqualToConstant:24].active = YES;
        UILabel *label = [[UILabel alloc] init];
        label.tag = 102;
        label.text = titles[index];
        label.textColor = UIColor.secondaryLabelColor;
        label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
        label.adjustsFontForContentSizeCategory = YES;
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 2;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.7;
        label.isAccessibilityElement = NO;
        UIStackView *item = [[UIStackView alloc] initWithArrangedSubviews:@[icon, label]];
        item.axis = UILayoutConstraintAxisVertical;
        item.alignment = UIStackViewAlignmentCenter;
        item.spacing = 6;
        item.userInteractionEnabled = NO;
        item.translatesAutoresizingMaskIntoConstraints = NO;
        [button addSubview:item];
        [NSLayoutConstraint activateConstraints:@[
            [item.centerYAnchor constraintEqualToAnchor:button.centerYAnchor],
            [item.topAnchor constraintGreaterThanOrEqualToAnchor:button.topAnchor constant:2],
            [item.bottomAnchor constraintLessThanOrEqualToAnchor:button.bottomAnchor constant:-2],
            [item.leadingAnchor constraintEqualToAnchor:button.leadingAnchor constant:2],
            [item.trailingAnchor constraintEqualToAnchor:button.trailingAnchor constant:-2],
            [label.widthAnchor constraintEqualToAnchor:item.widthAnchor],
            ]];
        NSLayoutConstraint *minHeight = [button.heightAnchor constraintGreaterThanOrEqualToConstant:72];
        minHeight.active = YES;
        [_buttonHeights addObject:minHeight];
        [buttons addObject:button];
        [itemStacks addObject:item];
    }
    _buttons = buttons;
    _itemStacks = itemStacks;
    UIStackView *menu = [[UIStackView alloc] initWithArrangedSubviews:_buttons];
    _menuStack = menu;
    menu.axis = UILayoutConstraintAxisVertical;
    menu.spacing = 8;
    menu.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [[UIScrollView alloc] init];
    _scroll = scroll;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    scroll.showsVerticalScrollIndicator = NO;
    [self.view addSubview:scroll];
    [scroll addSubview:menu];
    _top = [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:8];
    _bottom = [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-8];
    _bottom.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        _top, _bottom, [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:0],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [menu.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [menu.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:6],
        [menu.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-6],
        [menu.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor]]];
    _bottomToView = [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-8];
    _verticalConstraints = @[[menu.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-12]];
    _horizontalConstraints = @[[menu.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-12],
                               [menu.heightAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.heightAnchor]];
    [SLKeyboardFrameTracker sharedTracker];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(keyboardFrameDidChange:)
                                               name:SLKeyboardFrameDidChangeNotification
                                             object:nil];
    [self applyLayoutMode];
    [self updateSelection];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)keyboardFrameDidChange:(NSNotification *)notification {
    if (!self.isViewLoaded) return;
    [self.view setNeedsLayout];
}

- (void)applyLayoutMode {
    if (_menuStack == nil) return;
    BOOL horizontal = self.bottomSheetMode;
    [NSLayoutConstraint deactivateConstraints:horizontal ? _verticalConstraints : _horizontalConstraints];
    [NSLayoutConstraint activateConstraints:horizontal ? _horizontalConstraints : _verticalConstraints];
    _menuStack.axis = horizontal ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    _menuStack.distribution = horizontal ? UIStackViewDistributionFillEqually : UIStackViewDistributionFill;
    _bottom.active = !horizontal;
    _bottomToView.active = horizontal;
    for (NSLayoutConstraint *height in _buttonHeights) height.constant = horizontal ? 44 : 72;
    for (UIStackView *item in _itemStacks) {
        item.spacing = horizontal ? 2 : 6;
        UILabel *label = [item viewWithTag:102];
        label.numberOfLines = horizontal ? 1 : 2;
        label.preferredMaxLayoutWidth = 0;
        [label invalidateIntrinsicContentSize];
        [item setNeedsLayout];
    }
    _scroll.scrollEnabled = !horizontal;
}

- (void)setBottomSheetMode:(BOOL)bottomSheetMode {
    if (_bottomSheetMode == bottomSheetMode) return;
    _bottomSheetMode = bottomSheetMode;
    [self applyLayoutMode];
    [self.viewIfLoaded setNeedsLayout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.bottomSheetMode) {
        CGFloat bottomTarget = -(8 + self.view.safeAreaInsets.bottom);
        BOOL updated = NO;
        if (fabs(_top.constant - 8) > 0.5) {
            _top.constant = 8;
            updated = YES;
        }
        if (fabs(_bottomToView.constant - bottomTarget) > 0.5) {
            _bottomToView.constant = bottomTarget;
            updated = YES;
        }
        if (updated) {
            [self.view setNeedsLayout];
        }
        _lastViewportSize = _scroll.bounds.size;
        return;
    }
    CGSize windowSize = self.view.window.bounds.size;
    BOOL landscape = (windowSize.width > 0 && windowSize.height > 0)
        ? (windowSize.width >= windowSize.height)
        : UIInterfaceOrientationIsLandscape(self.view.window.windowScene.interfaceOrientation);
    CGFloat bottomObstruction = [SLKeyboardFrameTracker.sharedTracker bottomObstructionInView:self.view];
    CGFloat availableHeight = MAX(0, CGRectGetHeight(self.view.bounds) - bottomObstruction);
    BOOL crampedPortrait = !landscape && self.keyboardVisible && availableHeight > 0 && availableHeight < 160;
    CGFloat topInset = self.bottomSheetMode ? 0 : MAX(self.view.safeAreaInsets.top, landscape ? 24 : 0);
    CGFloat topTarget = crampedPortrait ? 4 : 8 + topInset;
    CGFloat bottomTarget = -((crampedPortrait ? 4 : 8) + bottomObstruction);
    BOOL updated = NO;
    if (fabs(_top.constant - topTarget) > 0.5) {
        _top.constant = topTarget;
        updated = YES;
    }
    if (fabs(_bottom.constant - bottomTarget) > 0.5) {
        _bottom.constant = bottomTarget;
        updated = YES;
    }
    if (updated) {
        [self.view setNeedsLayout];
    }
    CGSize size = _scroll.bounds.size;
    if (self.keyboardVisible && size.height > 0 && size.height < 144 && !CGSizeEqualToSize(size, _lastViewportSize)) {
        UIButton *keyboard = _buttons[1];
        CGRect frame = [keyboard convertRect:keyboard.bounds toView:_scroll];
        CGFloat offset = MAX(0, CGRectGetMidY(frame) - size.height / 2);
        offset = MIN(offset, MAX(0, _scroll.contentSize.height - size.height));
        [_scroll setContentOffset:CGPointMake(0, offset) animated:NO];
    }
    _lastViewportSize = size;
}

- (void)setSelectedIndex:(NSInteger)selectedIndex {
    _selectedIndex = selectedIndex;
    [self updateSelection];
}

- (void)updateSelection {
    UIColor *accent = SidebarAccent();
    for (UIButton *button in _buttons) {
        BOOL selected = button.tag == 1 ? self.keyboardVisible : button.tag == self.selectedIndex;
        button.backgroundColor = selected ? [accent colorWithAlphaComponent:0.18] : UIColor.clearColor;
        UIImageView *icon = (UIImageView *)[button viewWithTag:101];
        UILabel *label = (UILabel *)[button viewWithTag:102];
        UIColor *fg = selected ? accent : UIColor.secondaryLabelColor;
        icon.tintColor = fg;
        label.textColor = fg;
        button.accessibilityTraits = UIAccessibilityTraitButton | (selected ? UIAccessibilityTraitSelected : 0);
    }
}

- (void)setKeyboardVisible:(BOOL)keyboardVisible {
    if (_keyboardVisible != keyboardVisible) _lastViewportSize = CGSizeZero;
    _keyboardVisible = keyboardVisible; [self updateSelection];
    [self.viewIfLoaded setNeedsLayout];
}

- (void)selectTab:(UIButton *)sender {
    if (self.selectionChanged) self.selectionChanged(sender.tag);
}
@end

@interface StreamSettingsContainerViewController () <UIGestureRecognizerDelegate>
@end

@implementation StreamSettingsContainerViewController {
    UIStoryboard *_settingsStoryboard;
    TemporaryHost *_host;
    UIView *_panel;
    UIView *_grabberContainer;
    NSLayoutConstraint *_grabberHeight;
    UIPanGestureRecognizer *_sheetPanRecognizer;
    UIView *_contentHost;
    NSLayoutConstraint *_contentTopAfterActions;
    NSLayoutConstraint *_contentTopWithoutActions;
    CGRect _sidebarFrame;
    StreamSettingsActionsViewController *_actions;
    StreamSettingsMenuViewController *_menu;
    NSDictionary<NSNumber *, UIViewController *> *_pages;
    UIViewController *_contentController;
    StreamSettingsDismissMask *_dismissMask;
    NSArray<NSLayoutConstraint *> *_sideLayoutConstraints;
    NSArray<NSLayoutConstraint *> *_stackedLayoutConstraints;
    NSLayoutConstraint *_menuHeight;
}

- (instancetype)initWithStoryboard:(UIStoryboard *)storyboard host:(TemporaryHost *)host {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _settingsStoryboard = storyboard;
        _host = host;
        _onScreenControlsAvailable = YES;
        _clipboardSyncEnabled = [SLClipboardSyncManager isClipboardSyncEnabled];
    }
    return self;
}

- (void)loadView {
    self.view = [[UIView alloc] init];
    self.view.backgroundColor = UIColor.clearColor;
    self.view.opaque = NO;
    self.view.accessibilityIdentifier = @"stream-settings-container";
    self.view.accessibilityViewIsModal = YES;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleUnspecified;
    StreamSettingsDismissMask *mask = [[StreamSettingsDismissMask alloc] initWithFrame:CGRectZero];
    _dismissMask = mask;
    mask.backgroundColor = UIColor.clearColor;
    mask.accessibilityIdentifier = @"settings-dismiss-mask";
    mask.accessibilityLabel = SidebarText(@"settings.close");
    [mask addTarget:self action:@selector(dismissSettings) forControlEvents:UIControlEventTouchUpInside];

    _panel = [[UIView alloc] init];
    SetPanelFramePreservingTransform(_panel, _sidebarFrame);
    _panel.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _panel.clipsToBounds = YES;
    _panel.accessibilityIdentifier = @"settings-sidebar";
    _panel.layer.borderWidth = 1;
    _panel.layer.borderColor = UIColor.separatorColor.CGColor;
    [self.view addSubview:_panel];

    _grabberContainer = [[UIView alloc] init];
    _grabberContainer.translatesAutoresizingMaskIntoConstraints = NO;
    _grabberContainer.backgroundColor = UIColor.clearColor;
    UIView *grabberPill = [[UIView alloc] init];
    grabberPill.translatesAutoresizingMaskIntoConstraints = NO;
    grabberPill.backgroundColor = UIColor.tertiaryLabelColor;
    grabberPill.layer.cornerRadius = 2.5;
    grabberPill.accessibilityIdentifier = @"settings-sheet-grabber";
    [_grabberContainer addSubview:grabberPill];
    [_panel addSubview:_grabberContainer];
    _grabberHeight = [_grabberContainer.heightAnchor constraintEqualToConstant:0];
    [NSLayoutConstraint activateConstraints:@[
        [_grabberContainer.topAnchor constraintEqualToAnchor:_panel.topAnchor],
        [_grabberContainer.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor],
        [_grabberContainer.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor],
        _grabberHeight,
        [grabberPill.topAnchor constraintEqualToAnchor:_grabberContainer.topAnchor constant:8],
        [grabberPill.centerXAnchor constraintEqualToAnchor:_grabberContainer.centerXAnchor],
        [grabberPill.widthAnchor constraintEqualToConstant:36],
        [grabberPill.heightAnchor constraintEqualToConstant:5]]];

    _sheetPanRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleSheetPan:)];
    _sheetPanRecognizer.delegate = self;
    [_panel addGestureRecognizer:_sheetPanRecognizer];

    _contentHost = [[UIView alloc] init];
    _contentHost.translatesAutoresizingMaskIntoConstraints = NO;
    _contentHost.clipsToBounds = YES;
    [_panel addSubview:_contentHost];

    __weak typeof(self) weakSelf = self;
    _actions = [[StreamSettingsActionsViewController alloc] init];
    _actions.sectionTitle = SidebarText(@"settings.title");
    _actions.rotateHandler = ^{ if (weakSelf.rotateScreenHandler) weakSelf.rotateScreenHandler(); };
    _actions.exitHandler = ^{ if (weakSelf.exitStreamHandler) weakSelf.exitStreamHandler(); };
    _menu = [[StreamSettingsMenuViewController alloc] init];
    _menu.keyboardVisible = self.keyboardVisible;
    _menu.selectionChanged = ^(NSInteger index) { [weakSelf selectSection:index]; };
    [self addChildViewController:_actions];
    [_panel addSubview:_actions.view];
    _actions.view.translatesAutoresizingMaskIntoConstraints = NO;
    [_actions didMoveToParentViewController:self];
    [self addChildViewController:_menu];
    [_panel addSubview:_menu.view];
    _menu.view.translatesAutoresizingMaskIntoConstraints = NO;
    [_menu didMoveToParentViewController:self];
    _contentTopAfterActions = [_contentHost.topAnchor constraintEqualToAnchor:_actions.view.bottomAnchor];
    _contentTopWithoutActions = [_contentHost.topAnchor constraintEqualToAnchor:_grabberContainer.bottomAnchor];
    NSArray<NSLayoutConstraint *> *common = @[
        [_actions.view.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor],
        _contentTopAfterActions,
        [_contentHost.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor]];
    [NSLayoutConstraint activateConstraints:common];
    _sideLayoutConstraints = @[
        [_menu.view.topAnchor constraintEqualToAnchor:_grabberContainer.bottomAnchor],
        [_contentHost.bottomAnchor constraintEqualToAnchor:_panel.bottomAnchor],
        [_menu.view.bottomAnchor constraintEqualToAnchor:_panel.bottomAnchor],
        [_menu.view.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor],
        [_menu.view.widthAnchor constraintEqualToConstant:76],
        [_actions.view.topAnchor constraintEqualToAnchor:_grabberContainer.bottomAnchor],
        [_actions.view.trailingAnchor constraintEqualToAnchor:_menu.view.leadingAnchor],
        [_contentHost.trailingAnchor constraintEqualToAnchor:_menu.view.leadingAnchor]];
    _menuHeight = [_menu.view.heightAnchor constraintEqualToConstant:60];
    _stackedLayoutConstraints = @[
        [_menu.view.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor],
        [_menu.view.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor],
        _menuHeight,
        [_menu.view.bottomAnchor constraintEqualToAnchor:_panel.bottomAnchor],
        [_contentHost.bottomAnchor constraintEqualToAnchor:_menu.view.topAnchor],
        [_actions.view.topAnchor constraintEqualToAnchor:_grabberContainer.bottomAnchor],
        [_actions.view.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor],
        [_contentHost.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor]];
    [NSLayoutConstraint activateConstraints:_bottomSheetMode ? _stackedLayoutConstraints : _sideLayoutConstraints];

    _settings = [_settingsStoryboard instantiateViewControllerWithIdentifier:@"settingsFrame"];
    _settings.streaming = YES;
    _settings.remoteRoute = self.remoteRoute;
    _settings.onScreenControlsAvailable = self.onScreenControlsAvailable;
    _settings.clipboardSyncEnabled = self.clipboardSyncEnabled;
    _settings.micStatusSnapshot = self.micStatusSnapshot;
    _settings.changeHandler = ^{ if (weakSelf.settingsChanged) weakSelf.settingsChanged(); };
    _settings.customizeGamepadLayoutHandler = ^{ if (weakSelf.customizeGamepadLayoutHandler) weakSelf.customizeGamepadLayoutHandler(); };
    _settings.bitrateInteractionStartedHandler = ^{ if (weakSelf.bitrateInteractionStartedHandler) weakSelf.bitrateInteractionStartedHandler(); };
    _settings.videoSettingsChanged = ^(ManualVideoSettings *settings, ManualVideoFields fields) {
        if (weakSelf.videoSettingsChanged) weakSelf.videoSettingsChanged(settings, fields);
    };
    _settings.clipboardSyncChangedHandler = ^(BOOL enabled) {
        if (weakSelf.clipboardSyncChangedHandler) weakSelf.clipboardSyncChangedHandler(enabled);
    };
    _settings.sendClipboardHandler = ^(void (^completion)(NSString *statusMessage, BOOL isError)) {
        if (weakSelf.sendClipboardHandler) weakSelf.sendClipboardHandler(completion);
    };
    _settings.sendClipboardTextHandler = ^(NSString *text, void (^completion)(NSString *statusMessage, BOOL isError)) {
        if (weakSelf.sendClipboardTextHandler) weakSelf.sendClipboardTextHandler(text, completion);
    };
    _settings.micModeChangedHandler = ^(SLMicMode mode) {
        if (weakSelf.micModeChangedHandler) weakSelf.micModeChangedHandler(mode);
    };
    _settings.micToggleMuteOrManualHandler = ^{
        if (weakSelf.micToggleMuteOrManualHandler) weakSelf.micToggleMuteOrManualHandler();
    };
    _settings.micKeepBluetoothA2DPChangedHandler = ^(BOOL keepA2DP) {
        if (weakSelf.micKeepBluetoothA2DPChangedHandler) weakSelf.micKeepBluetoothA2DPChangedHandler(keepA2DP);
    };
    KeyboardShortcutsViewController *shortcuts = [[KeyboardShortcutsViewController alloc] initWithHostPlatform:_host.hostPlatform];
    shortcuts.title = SidebarText(@"sidebar.shortcuts");
    shortcuts.shortcutHandler = ^(KeyboardShortcut *shortcut) { if (weakSelf.keyboardShortcutHandler) weakSelf.keyboardShortcutHandler(shortcut); };
    shortcuts.editingHandler = ^{ if (weakSelf.shortcutEditingHandler) weakSelf.shortcutEditingHandler(); };
    _pages = @{@0:_settings, @2:shortcuts};
    [SLKeyboardFrameTracker sharedTracker];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(keyboardFrameDidChange:)
                                               name:SLKeyboardFrameDidChangeNotification
                                             object:nil];
    [self selectSection:0];
    [self applyBottomSheetAppearance];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)keyboardFrameDidChange:(NSNotification *)notification {
    if (!self.isViewLoaded) return;
    [self.view setNeedsLayout];
    NSTimeInterval duration = [notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    if (duration > 0 && self.view.window != nil) {
        NSInteger curve = [notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
        UIViewAnimationOptions options = ((UIViewAnimationOptions)curve << 16) | UIViewAnimationOptionBeginFromCurrentState;
        [UIView animateWithDuration:duration delay:0 options:options animations:^{
            [self.view layoutIfNeeded];
        } completion:nil];
    }
}

- (void)selectSection:(NSInteger)index {
    if (index == 1) { if (self.keyboardToggleHandler) self.keyboardToggleHandler(); return; }
    if (index == 3) {
        if (self.keyboardShortcutHandler) self.keyboardShortcutHandler([KeyboardShortcut showDesktopShortcutForHostPlatform:_host.hostPlatform]);
        return;
    }
    CGRect keyboard = [SLKeyboardFrameTracker.sharedTracker effectiveKeyboardLayoutFrameInView:self.view];
    if (index == 2 && self.keyboardVisible && CGRectGetMinY(keyboard) - _sidebarFrame.origin.y < 160) {
        if (self.keyboardToggleHandler) self.keyboardToggleHandler();
    }
    UIViewController *page = _pages[@(index)];
    if (page == nil) return;
    if (page == _contentController) return;
    if (_contentController == _settings) {
        [self saveSettings];
        if (self.settingsChanged) self.settingsChanged();
    }
    [_contentController willMoveToParentViewController:nil];
    [_contentController.view removeFromSuperview];
    [_contentController removeFromParentViewController];
    [self addChildViewController:page];
    [_contentHost addSubview:page.view];
    page.view.clipsToBounds = YES;
    page.view.accessibilityIdentifier = index == 0 ? @"sidebar-stream-settings" : @"sidebar-shortcuts";
    PinSidebarView(page.view, _contentHost);
    [page didMoveToParentViewController:self];
    _contentController = page;
    _menu.selectedIndex = index;
    _actions.sectionTitle = index == 0 ? SidebarText(@"settings.title") : page.title;
    [self.view setNeedsLayout];
    UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, page.view);
}

- (void)setKeyboardVisible:(BOOL)keyboardVisible {
    _keyboardVisible = keyboardVisible; _menu.keyboardVisible = keyboardVisible;
    [self.viewIfLoaded setNeedsLayout];
}

- (void)setBottomSheetMode:(BOOL)bottomSheetMode {
    if (_bottomSheetMode == bottomSheetMode) return;
    _bottomSheetMode = bottomSheetMode;
    [self applyBottomSheetAppearance];
}

- (void)applyBottomSheetAppearance {
    if (!self.isViewLoaded) return;
    BOOL sheet = _bottomSheetMode;
    _actions.bottomSheetMode = sheet;
    _menu.bottomSheetMode = sheet;
    _panel.layer.cornerRadius = sheet ? 16 : 0;
    _panel.layer.maskedCorners = sheet
        ? (kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner)
        : (kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner | kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner);
    _grabberContainer.hidden = !sheet;
    _grabberHeight.constant = sheet ? 20 : 0;
    if (_sideLayoutConstraints) {
        [NSLayoutConstraint deactivateConstraints:sheet ? _sideLayoutConstraints : _stackedLayoutConstraints];
        [NSLayoutConstraint activateConstraints:sheet ? _stackedLayoutConstraints : _sideLayoutConstraints];
    }
    // Keep the visible stream preview above the portrait bottom sheet bright and undimmed.
    _dismissMask.backgroundColor = UIColor.clearColor;
    if (!sheet) {
        _panel.transform = CGAffineTransformIdentity;
        _dismissMask.alpha = 1;
    }
    [self.view setNeedsLayout];
}

- (void)layoutSidebarInFrame:(CGRect)frame {
    _sidebarFrame = frame;
    SetPanelFramePreservingTransform(_panel, frame);
    [self.viewIfLoaded setNeedsLayout];
}

- (UIView *)dismissMaskView { return _dismissMask; }

- (void)placeDismissMaskInView:(UIView *)view excludingFrame:(CGRect)frame {
    if (self.bottomSheetMode) {
        if (_dismissMask.superview != self.view) [self.view insertSubview:_dismissMask belowSubview:_panel];
        _dismissMask.frame = self.view.bounds;
        _dismissMask.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _dismissMask.excludedFrame = _sidebarFrame;
        return;
    }
    if (_dismissMask.superview != view) [view addSubview:_dismissMask];
    _dismissMask.frame = view.bounds;
    _dismissMask.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _dismissMask.excludedFrame = frame;
}

- (void)animatePresentation {
    if (!self.isViewLoaded || !self.bottomSheetMode) return;
    CGFloat height = _panel.bounds.size.height > 0 ? _panel.bounds.size.height : _sidebarFrame.size.height;
    _panel.transform = CGAffineTransformMakeTranslation(0, height);
    _dismissMask.alpha = 0;
    [UIView animateWithDuration:0.28
                          delay:0
         usingSpringWithDamping:0.92
          initialSpringVelocity:0.4
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_panel.transform = CGAffineTransformIdentity;
        self->_dismissMask.alpha = 1;
    } completion:nil];
}

- (void)animateDismissalWithCompletion:(void (^)(void))completion {
    if (!self.isViewLoaded) {
        if (completion) completion();
        return;
    }
    CGFloat height = MAX(_panel.bounds.size.height, _sidebarFrame.size.height);
    [UIView animateWithDuration:0.24
                          delay:0
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_panel.transform = CGAffineTransformMakeTranslation(0, height);
        self->_dismissMask.alpha = 0;
    } completion:^(BOOL finished) {
        if (completion) completion();
    }];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != _sheetPanRecognizer || !self.bottomSheetMode) return YES;
    CGPoint location = [_sheetPanRecognizer locationInView:_panel];
    BOOL inHandle = CGRectContainsPoint(_grabberContainer.frame, location) || CGRectContainsPoint(_actions.view.frame, location);
    if (!inHandle) return NO;
    CGPoint velocity = [_sheetPanRecognizer velocityInView:_panel];
    return fabs(velocity.y) >= fabs(velocity.x) && velocity.y >= 0;
}

- (void)handleSheetPan:(UIPanGestureRecognizer *)recognizer {
    if (!self.bottomSheetMode) return;
    CGFloat sheetHeight = MAX(1, _panel.bounds.size.height);
    CGFloat dy = MAX(0, [recognizer translationInView:_panel].y);
    if (recognizer.state == UIGestureRecognizerStateChanged) {
        _panel.transform = CGAffineTransformMakeTranslation(0, dy);
        _dismissMask.alpha = 1 - MIN(1, dy / sheetHeight);
    }
    else if (recognizer.state == UIGestureRecognizerStateEnded || recognizer.state == UIGestureRecognizerStateCancelled) {
        CGFloat vy = [recognizer velocityInView:_panel].y;
        if (recognizer.state == UIGestureRecognizerStateEnded && (dy > sheetHeight * 0.25 || vy > 700)) {
            [self dismissSettings];
        }
        else {
            [UIView animateWithDuration:0.24
                                  delay:0
                 usingSpringWithDamping:0.9
                  initialSpringVelocity:0.2
                                options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                self->_panel.transform = CGAffineTransformIdentity;
                self->_dismissMask.alpha = 1;
            } completion:nil];
        }
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.bottomSheetMode) {
        // The bottom menu bar sits at the panel bottom; extend it by the safe area only while the panel reaches the screen edge.
        CGFloat inset = _menu.view.safeAreaInsets.bottom;
        if (_menuHeight.constant != 60 + inset) {
            _menuHeight.constant = 60 + inset;
            [self.view setNeedsLayout];
        }
    }
    CGRect frame = _sidebarFrame;
    CGRect keyboard = [SLKeyboardFrameTracker.sharedTracker effectiveKeyboardLayoutFrameInView:self.view];
    if (keyboard.size.height > self.view.safeAreaInsets.bottom + 1 && CGRectIntersectsRect(frame, keyboard)) {
        CGFloat available = MAX(0, MIN(CGRectGetMaxY(frame), CGRectGetMinY(keyboard)) - frame.origin.y);
        if (self.bottomSheetMode && available < 240) {
            CGFloat minTop = self.view.safeAreaInsets.top + 16;
            CGFloat desiredTop = MAX(minTop, CGRectGetMinY(keyboard) - frame.size.height);
            frame.origin.y = MIN(frame.origin.y, desiredTop);
            frame.size.height = MAX(0, CGRectGetMinY(keyboard) - frame.origin.y);
        }
        else {
            frame.size.height = available;
        }
    }
    // Keep the video geometry intact; only the settings panel avoids the keyboard.
    // The right menu tracks keyboard overlap independently and can still scroll/toggle
    // the keyboard when the fold's operation region has almost no free space.
    CGRect targetPanelFrame = frame.size.height < 160 ? _sidebarFrame : frame;
    BOOL panelFrameChanged = !CGRectEqualToRect(_panel.bounds, CGRectMake(0, 0, targetPanelFrame.size.width, targetPanelFrame.size.height)) ||
        fabs(_panel.center.x - CGRectGetMidX(targetPanelFrame)) > 0.5 ||
        fabs(_panel.center.y - CGRectGetMidY(targetPanelFrame)) > 0.5;
    SetPanelFramePreservingTransform(_panel, targetPanelFrame);
    BOOL compactShortcuts = [_contentController isKindOfClass:KeyboardShortcutsViewController.class] && self.keyboardVisible && frame.size.height < 160;
    BOOL compactChanged = (_actions.view.hidden != compactShortcuts);
    if (compactChanged) {
        _actions.view.hidden = compactShortcuts;
        [NSLayoutConstraint deactivateConstraints:@[_contentTopAfterActions, _contentTopWithoutActions]];
        [NSLayoutConstraint activateConstraints:compactShortcuts ? @[_contentTopWithoutActions] : @[_contentTopAfterActions]];
    }
    if (panelFrameChanged || compactChanged) {
        [_panel setNeedsLayout];
        [_panel layoutIfNeeded];
        [_menu.viewIfLoaded setNeedsLayout];
        [_contentController.viewIfLoaded setNeedsLayout];
        for (UIViewController *child in _contentController.childViewControllers) {
            [child.viewIfLoaded setNeedsLayout];
        }
    }
    _settings.usesFullBounds = UIInterfaceOrientationIsLandscape(self.view.window.windowScene.interfaceOrientation);
}

- (void)saveSettings {
    if (_settings.isViewLoaded) [_settings saveSettings];
}

- (void)setOnScreenControlsAvailable:(BOOL)onScreenControlsAvailable {
    _onScreenControlsAvailable = onScreenControlsAvailable;
    _settings.onScreenControlsAvailable = onScreenControlsAvailable;
}

- (void)setRemoteRoute:(BOOL)remoteRoute {
    _remoteRoute = remoteRoute;
    _settings.remoteRoute = remoteRoute;
}

- (void)setClipboardSyncEnabled:(BOOL)clipboardSyncEnabled {
    _clipboardSyncEnabled = clipboardSyncEnabled;
    _settings.clipboardSyncEnabled = clipboardSyncEnabled;
}

- (void)updateClipboardSyncEnabled:(BOOL)enabled statusMessage:(NSString *)message isError:(BOOL)isError {
    _clipboardSyncEnabled = enabled;
    [_settings updateClipboardSyncEnabled:enabled statusMessage:message isError:isError];
}

- (void)setMicStatusSnapshot:(SLMicStatusSnapshot *)micStatusSnapshot {
    _micStatusSnapshot = [micStatusSnapshot copy];
    _settings.micStatusSnapshot = _micStatusSnapshot;
}

- (void)updateMicStatusSnapshot:(SLMicStatusSnapshot *)snapshot {
    _micStatusSnapshot = [snapshot copy];
    [_settings updateMicStatusSnapshot:snapshot];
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
    [_settings updateManualVideoSettings:settings
                               available:available
                                updating:updating
                                 message:message
                                 isError:isError
                  confirmedBitrateBudget:confirmedBitrateBudget];
}

- (void)dismissSettings {
    if (self.dismissHandler) self.dismissHandler();
}

- (BOOL)accessibilityPerformEscape {
    [self dismissSettings];
    return YES;
}
@end
