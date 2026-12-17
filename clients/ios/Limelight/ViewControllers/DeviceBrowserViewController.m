#import "DeviceBrowserViewController.h"
#import "TailscaleManager.h"
#import "SLEasyTierManager.h"
#import "SLNetworkRouter.h"
#import "SLLanguageManager.h"
#import "FileTransferManager.h"
#import <QuartzCore/QuartzCore.h>

static NSString *DBText(NSString *key) { return NSLocalizedStringFromTable(key, @"Devices", nil); }
static UIColor *DBBackground(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark ? [UIColor colorWithRed:0.055 green:0.065 blue:0.075 alpha:1] :
            [UIColor colorWithRed:0.944 green:0.963 blue:0.969 alpha:1];
    }];
}
static CGFloat DBLandscapeTopInset(UIView *view) {
    UIInterfaceOrientation orientation = view.window.windowScene.interfaceOrientation;
    BOOL landscape = UIInterfaceOrientationIsLandscape(orientation) ||
        (orientation == UIInterfaceOrientationUnknown && view.bounds.size.width > view.bounds.size.height);
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone || !landscape) return 0;
    return MAX(0, 32 - view.safeAreaInsets.top);
}
static NSString *DBQuickKey(TemporaryHost *host) { return [@"SideLantern.QuickLaunch." stringByAppendingString:host.uuid]; }
static NSArray<TemporaryApp *> *DBApps(TemporaryHost *host) { return [[host.appList allObjects] sortedArrayUsingSelector:@selector(compareName:)]; }
static NSArray<NSString *> *DBSelectedApps(TemporaryHost *host) {
    id saved = [NSUserDefaults.standardUserDefaults objectForKey:DBQuickKey(host)];
    if ([saved isKindOfClass:NSArray.class]) {
        NSMutableArray *ids = [NSMutableArray array]; for (id identifier in saved) if ([identifier isKindOfClass:NSString.class]) [ids addObject:identifier]; return ids;
    }
    TemporaryApp *desktop = [DeviceBrowserViewController desktopApplicationForHost:host]; NSMutableArray *ids = [NSMutableArray array];
    for (TemporaryApp *app in DBApps(host)) if (!app.hidden && app != desktop && app.id.length) [ids addObject:app.id]; return ids;
}
static UIImage *DBArtwork(TemporaryHost *host, NSCache *cache) {
    TemporaryApp *desktop = [DeviceBrowserViewController desktopApplicationForHost:host]; UIImage *image = desktop ? [cache objectForKey:desktop] : nil;
    if ((image.size.width == 130 && image.size.height == 180) || (image.size.width == 628 && image.size.height == 888)) return nil;
    return image;
}
static UIButton *DBIconButton(NSString *icon, NSString *label, UIActionHandler handler) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem]; [button setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    button.tintColor = UIColor.labelColor; button.accessibilityLabel = label;
    [button addAction:[UIAction actionWithHandler:handler] forControlEvents:UIControlEventTouchUpInside];
    return button;
}
static UIColor *DBAccent(void) {
    return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traits) {
        if (traits.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithRed:155.0 / 255.0 green:213.0 / 255.0 blue:173.0 / 255.0 alpha:1.0];
        }
        return [UIColor colorWithRed:32.0 / 255.0 green:98.0 / 255.0 blue:71.0 / 255.0 alpha:1.0];
    }];
}
static UIButtonConfiguration *DBActionConfiguration(void) {
    UIButtonConfiguration *configuration = UIButtonConfiguration.tintedButtonConfiguration;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    UIColor *accent = DBAccent();
    configuration.baseForegroundColor = accent;
    configuration.baseBackgroundColor = accent;
    configuration.background.strokeColor = [accent colorWithAlphaComponent:0.3];
    configuration.background.strokeWidth = 1;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(10, 12, 10, 12);
    return configuration;
}

static TailscaleHostRoute DBResolvedRouteForHost(TemporaryHost *host) {
    SLHostRoute routerRoute = [SLNetworkRouter.sharedRouter hostRouteForUUID:host.uuid];
    switch (routerRoute) {
        case SLHostRouteLAN:
            return TailscaleHostRouteLAN;
        case SLHostRouteMeshDirect:
            return TailscaleHostRouteTailscaleDirect;
        case SLHostRouteMeshRelay:
            return TailscaleHostRouteTailscaleRelay;
        case SLHostRouteWAN:
            return TailscaleHostRouteWAN;
        case SLHostRouteNone:
            return [TailscaleManager.sharedManager hostRouteForUUID:host.uuid];
    }
}

static TailscaleStatusBadgeKind DBStatusBadgeKindForHost(TemporaryHost *host, BOOL detailed) {
    TailscaleManager *tsManager = TailscaleManager.sharedManager;
    SLEasyTierManager *etManager = SLEasyTierManager.sharedManager;
    TailscaleHostRoute route = DBResolvedRouteForHost(host);
    NSString *providerId = [SLNetworkRouter.sharedRouter hostProviderIdForUUID:host.uuid];
    BOOL inGrace = [providerId isEqualToString:SLEasyTierProviderId] ? NO : [tsManager isInDirectGraceWindow];
    BOOL tsReconnecting = tsManager.enabled &&
                          (tsManager.isRecovering ||
                           tsManager.needsRecovery ||
                           tsManager.state.phase == TailscalePhaseRecovering ||
                           tsManager.state.phase == TailscalePhaseStarting);
    SLEasyTierState *etState = etManager.state;
    BOOL etReconnecting = etManager.enabled &&
                          (etManager.isRecovering ||
                           etManager.needsRecovery ||
                           (!etState.isConnected &&
                            (etState.phase == SLEasyTierPhaseReconnecting ||
                             etState.phase == SLEasyTierPhaseStarting)));
    BOOL reconnecting = tsReconnecting || etReconnecting;
    return TailscaleResolveStatusBadgeKind(host.state == StateOnline,
                                           host.state == StateOffline,
                                           route,
                                           inGrace,
                                           detailed,
                                           reconnecting);
}

static NSString *DBStatusTextForHost(TemporaryHost *host, BOOL detailed) {
    SLNetworkRouter *router = SLNetworkRouter.sharedRouter;
    TailscaleManager *tsManager = TailscaleManager.sharedManager;
    TailscaleStatusBadgeKind kind = DBStatusBadgeKindForHost(host, detailed);
    switch (kind) {
        case TailscaleStatusBadgeOnlineLAN:
            return DBText(@"status.online_lan");
        case TailscaleStatusBadgeOnlineDirect:
            return DBText(@"status.online_p2p");
        case TailscaleStatusBadgeOptimizingDirect:
            return DBText(@"status.online_optimizing_direct");
        case TailscaleStatusBadgeOnlineRelayLimited:
            return DBText(@"status.online_relay_limited");
        case TailscaleStatusBadgeOnlineRelayDetailed: {
            NSString *providerId = [router hostProviderIdForUUID:host.uuid];
            NSString *relay = [router hostRelayForUUID:host.uuid] ?: [tsManager hostRelayForUUID:host.uuid];
            if ([providerId isEqualToString:SLEasyTierProviderId]) {
                if (relay.length > 0) {
                    return [NSString stringWithFormat:DBText(@"status.online_easytier_relay_node"), relay];
                }
                return DBText(@"status.online_easytier_relay");
            }
            if (relay.length > 0) {
                return [NSString stringWithFormat:DBText(@"status.online_derp_region"), relay];
            }
            return DBText(@"status.online_derp");
        }
        case TailscaleStatusBadgeOnlineWAN:
            return DBText(@"status.online_wan");
        case TailscaleStatusBadgeOnline:
            return DBText(@"online");
        case TailscaleStatusBadgeOffline:
            return DBText(@"offline");
        case TailscaleStatusBadgeReconnecting:
            return DBText(@"reconnecting");
        case TailscaleStatusBadgeConnecting:
            return DBText(@"connecting");
    }
}

@interface DBStatusView : UIView
- (void)update:(TemporaryHost *)host detailed:(BOOL)detailed;
@end
@implementation DBStatusView {
    UILabel *_label; UIView *_dot;
}
- (instancetype)init {
    if ((self = [super init])) {
        self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72]; self.layer.cornerRadius = 12; self.userInteractionEnabled = NO;
        _label = [[UILabel alloc] init]; _label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1]; _label.textColor = UIColor.whiteColor;
        _label.lineBreakMode = NSLineBreakByTruncatingTail; _label.adjustsFontSizeToFitWidth = YES; _label.minimumScaleFactor = 0.78;
        _dot = [[UIView alloc] init]; _dot.layer.cornerRadius = 4; [self addSubview:_dot]; [self addSubview:_label];
    } return self;
}
- (void)update:(TemporaryHost *)host detailed:(BOOL)detailed {
    TailscaleStatusBadgeKind kind = DBStatusBadgeKindForHost(host, detailed);
    _label.text = DBStatusTextForHost(host, detailed);
    if (kind == TailscaleStatusBadgeOffline) {
        _dot.backgroundColor = UIColor.systemGrayColor;
    } else if (kind == TailscaleStatusBadgeOptimizingDirect ||
               kind == TailscaleStatusBadgeOnlineRelayLimited ||
               kind == TailscaleStatusBadgeOnlineRelayDetailed ||
               kind == TailscaleStatusBadgeReconnecting ||
               kind == TailscaleStatusBadgeConnecting) {
        _dot.backgroundColor = UIColor.systemOrangeColor;
    } else {
        _dot.backgroundColor = UIColor.systemGreenColor;
    }
    [self invalidateIntrinsicContentSize]; [self setNeedsLayout];
}
- (CGSize)intrinsicContentSize { return CGSizeMake([_label sizeThatFits:CGSizeMake(CGFLOAT_MAX, 24)].width + 28, 25); }
- (void)layoutSubviews { [super layoutSubviews]; _dot.frame = CGRectMake(8, (self.bounds.size.height - 8) / 2, 8, 8); _label.frame = CGRectMake(21, 0, MAX(0, self.bounds.size.width - 26), self.bounds.size.height); }
@end

@interface DBCoverView : UIView
- (void)showImage:(UIImage *)image;
@end
@implementation DBCoverView {
    UIImageView *_image, *_computer; CAGradientLayer *_gradient;
}
- (instancetype)init {
    if ((self = [super init])) {
        self.clipsToBounds = YES; self.userInteractionEnabled = NO;
        _gradient = [CAGradientLayer layer]; _gradient.colors = @[(id)[UIColor colorWithRed:0.04 green:0.30 blue:0.35 alpha:1].CGColor,
            (id)[UIColor colorWithRed:0.15 green:0.40 blue:0.62 alpha:1].CGColor]; _gradient.startPoint = CGPointZero; _gradient.endPoint = CGPointMake(1, 1); [self.layer addSublayer:_gradient];
        _computer = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"desktopcomputer"]]; _computer.tintColor = [UIColor colorWithWhite:1 alpha:0.75]; _computer.contentMode = UIViewContentModeScaleAspectFit; [self addSubview:_computer];
        _image = [[UIImageView alloc] init]; _image.contentMode = UIViewContentModeScaleAspectFill; _image.clipsToBounds = YES; [self addSubview:_image];
    } return self;
}
- (void)showImage:(UIImage *)image { _image.image = image; _image.hidden = image == nil; _computer.hidden = image != nil; }
- (void)layoutSubviews { [super layoutSubviews]; _gradient.frame = self.bounds; _image.frame = self.bounds;
    CGFloat width = MIN(150, self.bounds.size.width * 0.58), height = MIN(100, self.bounds.size.height * 0.6);
    _computer.frame = CGRectMake((self.bounds.size.width - width) / 2, (self.bounds.size.height - height) / 2, width, height);
}
@end

@interface DBDeviceCard : UIButton <UIContextMenuInteractionDelegate>
- (instancetype)initWithHost:(TemporaryHost *)host cache:(NSCache *)cache delegate:(id<HostCallback>)delegate;
@end
@implementation DBDeviceCard {
    TemporaryHost *_host; DBCoverView *_cover; DBStatusView *_status; UILabel *_name, *_pair;
    UIImageView *_system, *_arrow; __weak id<HostCallback> _delegate;
}
- (instancetype)initWithHost:(TemporaryHost *)host cache:(NSCache *)cache delegate:(id<HostCallback>)delegate {
    if ((self = [super init])) {
        _host = host; _delegate = delegate; self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor; self.layer.cornerRadius = 14; self.clipsToBounds = YES;
        _cover = [[DBCoverView alloc] init]; [_cover showImage:DBArtwork(host, cache)];
        _cover.alpha = host.state == StateOnline ? 1.0 : 0.65;
        [self addSubview:_cover];
        _status = [[DBStatusView alloc] init]; [_status update:host detailed:NO]; [self addSubview:_status];
        _name = [[UILabel alloc] init]; _name.text = host.name; _name.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3]; _name.textColor = UIColor.labelColor;
        _name.lineBreakMode = NSLineBreakByTruncatingTail; _name.userInteractionEnabled = NO; [self addSubview:_name];
        _pair = [[UILabel alloc] init]; _pair.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1]; _pair.textColor = UIColor.secondaryLabelColor;
        _pair.text = DBText(host.pairState == PairStatePaired ? @"paired" : @"pair_device"); _pair.userInteractionEnabled = NO; [self addSubview:_pair];
        _system = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:host.isNvidiaServerSoftware ? @"square.grid.2x2.fill" : @"desktopcomputer"]]; _system.tintColor = DBAccent();
        _arrow = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]]; _arrow.tintColor = UIColor.tertiaryLabelColor;
        [self addSubview:_system]; [self addSubview:_arrow];
        [self addTarget:self action:@selector(activate) forControlEvents:UIControlEventPrimaryActionTriggered];
        [self addInteraction:[[UIContextMenuInteraction alloc] initWithDelegate:self]];
        self.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", host.name, DBStatusTextForHost(host, NO)];
        self.accessibilityIdentifier = [@"device-card-" stringByAppendingString:host.uuid]; self.pointerInteractionEnabled = YES;
    } return self;
}
- (void)layoutSubviews {
    [super layoutSubviews]; CGFloat width = self.bounds.size.width, height = self.bounds.size.height, coverWidth = MIN(180, width * 0.35);
    _cover.frame = CGRectMake(0, 0, coverWidth, height); _status.frame = CGRectMake(7, 7, MAX(0, MIN(coverWidth - 14, _status.intrinsicContentSize.width)), 25);
    CGFloat x = coverWidth + 16, available = MAX(0, width - x - 36);
    _name.frame = CGRectMake(x, MAX(14, height / 2 - 28), available, 27); _system.frame = CGRectMake(x, height / 2 + 7, 20, 20);
    _pair.frame = CGRectMake(x + 28, height / 2 + 7, MAX(0, available - 28), 20); _arrow.frame = CGRectMake(width - 27, (height - 16) / 2, 10, 16);
}
- (void)activate { [_delegate hostClicked:_host view:self]; }
- (void)setHighlighted:(BOOL)highlighted { [super setHighlighted:highlighted]; self.alpha = highlighted ? 0.7 : 1; }
- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(CGPoint)location {
    [self cancelTrackingWithEvent:nil]; [_delegate hostLongClicked:_host view:self]; return nil;
}
@end

@interface DBDeviceListController : UIViewController
@property (nonatomic, weak) DeviceBrowserViewController *owner;
@property (nonatomic, copy) NSArray<TemporaryHost *> *hosts;
@property (nonatomic, strong) NSCache *cache;
- (void)refresh;
@end
@implementation DBDeviceListController {
    UIScrollView *_scroll; UIStackView *_stack; NSLayoutConstraint *_stackTop;
    BOOL _onlineOnly; NSString *_signature; CGFloat _width;
}
- (void)viewDidLoad {
    [super viewDidLoad]; self.view.backgroundColor = DBBackground(); self.view.accessibilityIdentifier = @"device-management-list";
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleTailscaleUpdate) name:TailscaleManagerDidUpdateStateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleTailscaleUpdate) name:SLEasyTierManagerDidUpdateStateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleTailscaleUpdate) name:SLNetworkRouterDidUpdateStateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleLanguageDidChange) name:SLLanguageDidChangeNotification object:nil];
    _scroll = [[UIScrollView alloc] init]; _scroll.translatesAutoresizingMaskIntoConstraints = NO; _scroll.alwaysBounceVertical = YES; _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _stack = [[UIStackView alloc] init]; _stack.axis = UILayoutConstraintAxisVertical; _stack.spacing = 16; _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_scroll]; [_scroll addSubview:_stack];
    _stackTop = [_stack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:18];
    [NSLayoutConstraint activateConstraints:@[[_scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor], [_scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_scroll.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor], [_scroll.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
        _stackTop, [_stack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-32],
        [_stack.leadingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.leadingAnchor constant:18], [_stack.trailingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.trailingAnchor constant:-18],
        [_stack.widthAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.widthAnchor constant:-36]]];
    [self refresh];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat top = MAX(18, DBLandscapeTopInset(self.view));
    if (fabs(_stackTop.constant - top) > 0.5) _stackTop.constant = top;
    if (fabs(_width - self.view.bounds.size.width) > 1) { _width = self.view.bounds.size.width; _signature = nil; [self refresh]; }
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)handleTailscaleUpdate {
    [self refresh];
}
- (void)handleLanguageDidChange {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleLanguageDidChange]; });
        return;
    }
    _signature = nil;
    [self refresh];
}
- (void)refresh {
    if (!self.isViewLoaded) return;
    TailscaleManager *tsManager = TailscaleManager.sharedManager;
    SLEasyTierManager *etManager = SLEasyTierManager.sharedManager;
    TailscalePhase tsPhase = tsManager.state.phase;
    SLEasyTierState *etState = etManager.state;
    BOOL tsRecovering = tsManager.isRecovering || tsManager.needsRecovery;
    BOOL etPending = etManager.enabled &&
                     (etManager.isRecovering ||
                      etManager.needsRecovery ||
                      (!etState.isConnected &&
                       (etState.phase == SLEasyTierPhaseStarting ||
                        etState.phase == SLEasyTierPhaseReconnecting)));
    BOOL tailscaleRunning = (tsPhase == TailscalePhaseRunning && !tsRecovering) ||
                            (etState.isConnected && !etPending);
    BOOL tailscalePending = tsPhase == TailscalePhaseRecovering ||
                            tsPhase == TailscalePhaseStarting ||
                            (tsManager.enabled && tsRecovering) ||
                            etPending;
    NSString *languageCode = SLLanguageManager.sharedManager.selectedLanguageCode ?: SLLanguageCodeSystem;
    NSMutableString *signature = [NSMutableString stringWithFormat:@"%@-%d-%d-%d-%g", languageCode, _onlineOnly, tailscaleRunning, tailscalePending, _width];
    for (TemporaryHost *host in self.hosts) {
        TailscaleStatusBadgeKind badgeKind = DBStatusBadgeKindForHost(host, NO);
        [signature appendFormat:@"|%@:%@:%d:%d:%ld:%p", host.uuid, host.name, host.state, host.pairState, (long)badgeKind, DBArtwork(host, self.cache)];
    }
    if ([_signature isEqualToString:signature]) return; _signature = signature.copy;
    CGPoint offset = _scroll.contentOffset; for (UIView *view in _stack.arrangedSubviews.copy) [view removeFromSuperview];
    BOOL compactWidth = _width > 0 && _width < 380;
    UILabel *title = [[UILabel alloc] init]; title.text = DBText(@"devices.title");
    title.font = [UIFont systemFontOfSize:compactWidth ? 24 : 30 weight:UIFontWeightBold];
    title.textColor = UIColor.labelColor;
    title.adjustsFontSizeToFitWidth = YES; title.minimumScaleFactor = 0.75;
    [title setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    __weak typeof(self) weakSelf = self;

    UIButton *remote = [UIButton buttonWithType:UIButtonTypeSystem]; UIButtonConfiguration *remoteConfig = DBActionConfiguration();
    remoteConfig.title = DBText(@"tailscale.button");
    if (compactWidth) {
        remoteConfig.contentInsets = NSDirectionalEdgeInsetsMake(6, 9, 6, 9);
    }
    UIImageSymbolConfiguration *dotCfg = [UIImageSymbolConfiguration configurationWithPointSize:10 weight:UIImageSymbolWeightBold];
    remoteConfig.image = tailscaleRunning
        ? [[UIImage systemImageNamed:@"circle.fill" withConfiguration:dotCfg] imageWithTintColor:UIColor.systemGreenColor renderingMode:UIImageRenderingModeAlwaysOriginal]
        : (tailscalePending
           ? [[UIImage systemImageNamed:@"circle.fill" withConfiguration:dotCfg] imageWithTintColor:UIColor.systemOrangeColor renderingMode:UIImageRenderingModeAlwaysOriginal]
           : [UIImage systemImageNamed:@"globe"]);
    remoteConfig.imagePadding = compactWidth ? 4 : 5; remote.configuration = remoteConfig;
    remote.accessibilityIdentifier = @"device-remote-access";
    [remote setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [remote addAction:[UIAction actionWithHandler:^(UIAction *action) { if (weakSelf.owner.openRemoteAccess) weakSelf.owner.openRemoteAccess(); }] forControlEvents:UIControlEventTouchUpInside];

    CGFloat iconSide = compactWidth ? 32 : 36;
    UIAction *addAction = [UIAction actionWithTitle:DBText(@"devices.add")
                                              image:[UIImage systemImageNamed:@"plus"]
                                         identifier:nil
                                            handler:^(__kindof UIAction * _Nonnull action) {
        (void)action;
        [weakSelf.owner.hostDelegate addHostClicked];
    }];
    UIAction *settingsAction = [UIAction actionWithTitle:DBText(@"app_settings.title")
                                                   image:[UIImage systemImageNamed:@"gearshape"]
                                              identifier:nil
                                                 handler:^(__kindof UIAction * _Nonnull action) {
        (void)action;
        if (weakSelf.owner.onTapAppSettings) weakSelf.owner.onTapAppSettings();
    }];
    UIButton *moreBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [moreBtn setImage:[UIImage systemImageNamed:@"ellipsis"] forState:UIControlStateNormal];
    moreBtn.tintColor = UIColor.labelColor;
    moreBtn.accessibilityLabel = DBText(@"more");
    moreBtn.accessibilityIdentifier = @"device-more-button";
    moreBtn.menu = [UIMenu menuWithTitle:@"" children:@[addAction, settingsAction]];
    moreBtn.showsMenuAsPrimaryAction = YES;
    [moreBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [moreBtn.widthAnchor constraintEqualToConstant:iconSide].active = YES;
    [moreBtn.heightAnchor constraintEqualToConstant:iconSide].active = YES;

    UIStackView *heading = [[UIStackView alloc] initWithArrangedSubviews:@[title, remote, moreBtn]]; heading.alignment = UIStackViewAlignmentCenter; heading.spacing = compactWidth ? 4 : 6; [_stack addArrangedSubview:heading];

    UISegmentedControl *filterControl = [[UISegmentedControl alloc] initWithItems:@[DBText(@"devices.all"), DBText(@"devices.online_only")]];
    filterControl.selectedSegmentIndex = _onlineOnly ? 1 : 0;
    filterControl.accessibilityIdentifier = @"device-filter";
    [filterControl addTarget:self action:@selector(filterSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [_stack addArrangedSubview:filterControl];
    NSInteger columns = _width >= 680 ? 2 : 1;
    for (NSInteger group = 0; group < 3; group++) {
        if (_onlineOnly && group != 0) continue;
        State state = group == 0 ? StateOnline : group == 1 ? StateUnknown : StateOffline;
        NSMutableArray *hosts = [NSMutableArray array]; for (TemporaryHost *host in self.hosts) if (host.state == state) [hosts addObject:host];
        if (hosts.count == 0 && group != 0) continue;
        UILabel *section = [[UILabel alloc] init];
        NSString *name = DBText(group == 0 ? @"devices.online_count" : group == 1 ? @"devices.connecting_count" : @"devices.offline_count");
        section.text = [NSString stringWithFormat:name, (unsigned long)hosts.count];
        section.textColor = UIColor.secondaryLabelColor;
        section.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        section.adjustsFontForContentSizeCategory = YES;
        [section.heightAnchor constraintGreaterThanOrEqualToConstant:24].active = YES;
        [_stack addArrangedSubview:section];
        for (NSUInteger i = 0; i < hosts.count; i += columns) {
            UIStackView *row = [[UIStackView alloc] init]; row.axis = UILayoutConstraintAxisHorizontal; row.distribution = UIStackViewDistributionFillEqually; row.spacing = 16;
            for (NSInteger column = 0; column < columns; column++) {
                if (i + column < hosts.count) {
                    DBDeviceCard *card = [[DBDeviceCard alloc] initWithHost:hosts[i + column] cache:self.cache delegate:self.owner.hostDelegate];
                    [card.heightAnchor constraintEqualToConstant:columns == 2 ? 128 : (_width >= 600 ? 136 : 106)].active = YES; [row addArrangedSubview:card];
                } else [row addArrangedSubview:[[UIView alloc] init]];
            }
            [_stack addArrangedSubview:row];
        }
    }
    if (self.hosts.count == 0 || (_onlineOnly && ![self.hosts indexesOfObjectsPassingTest:^BOOL(TemporaryHost *host, NSUInteger index, BOOL *stop) { return host.state == StateOnline; }].count)) {
        UILabel *empty = [[UILabel alloc] init]; empty.text = DBText(_onlineOnly ? @"devices.none_online" : @"devices.none"); empty.numberOfLines = 0;
        empty.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody]; empty.textColor = UIColor.secondaryLabelColor; empty.textAlignment = NSTextAlignmentCenter; [_stack addArrangedSubview:empty];
        UIButton *add = [UIButton buttonWithType:UIButtonTypeSystem]; add.configuration = UIButtonConfiguration.tintedButtonConfiguration;
        [add setTitle:DBText(@"devices.add") forState:UIControlStateNormal]; [add addAction:[UIAction actionWithHandler:^(UIAction *action) { [weakSelf.owner.hostDelegate addHostClicked]; }] forControlEvents:UIControlEventTouchUpInside]; [_stack addArrangedSubview:add];
    }
    _scroll.contentOffset = offset;
}
- (void)filterSegmentChanged:(UISegmentedControl *)sender {
    _onlineOnly = sender.selectedSegmentIndex == 1;
    _signature = nil;
    [self refresh];
}
@end

@interface DBQuickAppsController : UITableViewController
- (instancetype)initWithHost:(TemporaryHost *)host completion:(void (^)(void))completion;
@end
@implementation DBQuickAppsController {
    TemporaryHost *_host; NSArray<TemporaryApp *> *_apps; NSMutableSet *_selected; void (^_completion)(void);
}
- (instancetype)initWithHost:(TemporaryHost *)host completion:(void (^)(void))completion {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _host = host; _completion = [completion copy]; NSMutableArray *apps = [NSMutableArray array];
        for (TemporaryApp *app in DBApps(host)) if (!app.hidden && app.id.length) [apps addObject:app]; _apps = apps;
        _selected = [NSMutableSet setWithArray:DBSelectedApps(host)];
    } return self;
}
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = DBText(@"apps.manage"); self.view.accessibilityIdentifier = @"device-quick-launch-manager";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:DBText(@"cancel") style:UIBarButtonItemStylePlain target:self action:@selector(cancel)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:DBText(@"done") style:UIBarButtonItemStyleDone target:self action:@selector(done)];
    if (_apps.count == 0) { UILabel *empty = [[UILabel alloc] init]; empty.text = DBText(@"apps.none_published"); empty.numberOfLines = 0; empty.textAlignment = NSTextAlignmentCenter; empty.textColor = UIColor.secondaryLabelColor; self.tableView.backgroundView = empty; }
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return DBText(@"apps.choose_quick_launch"); }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return _apps.count; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil]; TemporaryApp *app = _apps[indexPath.row];
    cell.textLabel.text = app.name; cell.imageView.image = [UIImage systemImageNamed:@"app"]; cell.imageView.tintColor = UIColor.systemBlueColor;
    cell.accessoryType = [_selected containsObject:app.id] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone; return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *identifier = _apps[indexPath.row].id; if ([_selected containsObject:identifier]) [_selected removeObject:identifier]; else [_selected addObject:identifier];
    [tableView deselectRowAtIndexPath:indexPath animated:YES]; [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}
- (void)cancel { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)done { [NSUserDefaults.standardUserDefaults setObject:_selected.allObjects forKey:DBQuickKey(_host)]; if (_completion) _completion(); [self cancel]; }
@end

@interface DBAppButton : UIButton
- (instancetype)initWithApp:(TemporaryApp *)app cache:(NSCache *)cache delegate:(id<AppCallback>)delegate;
@end
@implementation DBAppButton {
    TemporaryApp *_app; __weak id<AppCallback> _delegate; UIImageView *_image, *_running; UILabel *_name;
}
- (instancetype)initWithApp:(TemporaryApp *)app cache:(NSCache *)cache delegate:(id<AppCallback>)delegate {
    if ((self = [super init])) {
        _app = app; _delegate = delegate; self.layer.cornerRadius = 12; self.clipsToBounds = YES; self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        _image = [[UIImageView alloc] init]; _image.contentMode = UIViewContentModeScaleAspectFit; _image.tintColor = UIColor.systemBlueColor;
        _image.image = [cache objectForKey:app] ?: [UIImage systemImageNamed:@"app"];
        _name = [[UILabel alloc] init]; _name.text = app.name; _name.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        _name.textColor = UIColor.labelColor; _name.numberOfLines = 2; _name.textAlignment = NSTextAlignmentCenter; _name.lineBreakMode = NSLineBreakByTruncatingTail; _name.userInteractionEnabled = NO;
        _running = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.circle.fill"]]; _running.tintColor = UIColor.systemGreenColor;
        _running.hidden = ![app.id isEqualToString:app.host.currentGame];
        [self addSubview:_image]; [self addSubview:_name]; [self addSubview:_running];
        self.alpha = app.hidden ? 0.45 : 1; self.accessibilityLabel = app.name; self.accessibilityIdentifier = [@"device-launch-app-" stringByAppendingString:app.id ?: @""];
        [self addTarget:self action:@selector(activate) forControlEvents:UIControlEventPrimaryActionTriggered];
        UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(showAppMenu:)];
        [self addGestureRecognizer:longPress];
        UITapGestureRecognizer *secondaryClick = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(showAppMenu:)];
        secondaryClick.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
        secondaryClick.buttonMaskRequired = UIEventButtonMaskSecondary;
        [self addGestureRecognizer:secondaryClick];
        self.pointerInteractionEnabled = YES; self.enabled = app.id.length > 0 && app.host.state == StateOnline && app.host.pairState == PairStatePaired;
    } return self;
}
- (void)layoutSubviews { [super layoutSubviews]; CGFloat width = self.bounds.size.width, height = self.bounds.size.height;
    _image.frame = CGRectMake(18, 14, MAX(0, width - 36), MAX(0, height - 72)); _name.frame = CGRectMake(8, height - 52, MAX(0, width - 16), 44); _running.frame = CGRectMake(width - 30, 8, 22, 22);
}
- (void)activate { [_delegate appClicked:_app view:self]; }
- (void)setHighlighted:(BOOL)highlighted { [super setHighlighted:highlighted]; self.alpha = highlighted ? 0.6 : _app.hidden ? 0.45 : 1; }
- (void)showAppMenu:(UIGestureRecognizer *)gesture {
    BOOL triggered = [gesture isKindOfClass:UILongPressGestureRecognizer.class] ? gesture.state == UIGestureRecognizerStateBegan :
        gesture.state == UIGestureRecognizerStateRecognized;
    if (!self.enabled || !triggered) return;
    [self cancelTrackingWithEvent:nil];
    [_delegate appLongClicked:_app view:self];
}
@end

@interface DBDetailHeader : UICollectionReusableView
@property (nonatomic, weak) DeviceBrowserViewController *owner;
@property (nonatomic, copy) void (^manageApps)(void);
- (void)configure:(TemporaryHost *)host cache:(NSCache *)cache allApps:(BOOL)allApps;
@end
@implementation DBDetailHeader {
    TemporaryHost *_host; UILabel *_name, *_quickTitle; DBStatusView *_status; UIView *_card;
    DBCoverView *_cover; UIButton *_back, *_more, *_settings, *_desktop, *_manage;
    NSArray<UIButton *> *_features; NSArray<UIView *> *_separators;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        __weak typeof(self) weakSelf = self;
        _back = DBIconButton(@"chevron.left", DBText(@"devices.title"), ^(UIAction *action) { if (weakSelf.owner.backToHosts) weakSelf.owner.backToHosts(); else [weakSelf.owner showHosts]; });
        _more = DBIconButton(@"ellipsis", DBText(@"more"), ^(UIAction *action) { DBDetailHeader *header = weakSelf; if (header) [header.owner.hostDelegate hostLongClicked:header->_host view:header->_more]; });
        _settings = DBIconButton(@"gearshape", DBText(@"settings"), ^(UIAction *action) { DBDetailHeader *header = weakSelf; if (header && header.owner.openSettings) header.owner.openSettings(header->_host); });
        _settings.accessibilityIdentifier = @"device-stream-settings";
        _back.accessibilityIdentifier = @"device-back-to-list";
        _name = [[UILabel alloc] init]; _name.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBold]; _name.textColor = UIColor.labelColor; _name.lineBreakMode = NSLineBreakByTruncatingTail;
        _status = [[DBStatusView alloc] init]; _card = [[UIView alloc] init]; _card.layer.cornerRadius = 14; _card.clipsToBounds = YES; _card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        _cover = [[DBCoverView alloc] init]; [_card addSubview:_cover];
        _desktop = [UIButton buttonWithType:UIButtonTypeSystem]; _desktop.contentVerticalAlignment = UIControlContentVerticalAlignmentBottom;
        UIButtonConfiguration *desktopConfiguration = UIButtonConfiguration.plainButtonConfiguration;
        desktopConfiguration.baseForegroundColor = UIColor.whiteColor; desktopConfiguration.image = [UIImage systemImageNamed:@"chevron.right"];
        desktopConfiguration.imagePlacement = NSDirectionalRectEdgeTrailing; desktopConfiguration.imagePadding = 8;
        desktopConfiguration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *incoming) {
            NSMutableDictionary *attributes = incoming.mutableCopy; attributes[NSForegroundColorAttributeName] = UIColor.whiteColor;
            attributes[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3]; return attributes;
        };
        desktopConfiguration.imageColorTransformer = ^UIColor *(UIColor *incoming) { return UIColor.whiteColor; };
        desktopConfiguration.contentInsets = NSDirectionalEdgeInsetsMake(0, 0, 18, 0); _desktop.configuration = desktopConfiguration;
        [_desktop setTitleColor:UIColor.whiteColor forState:UIControlStateNormal]; _desktop.tintColor = UIColor.whiteColor; _desktop.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3];
        _desktop.titleLabel.layer.shadowColor = UIColor.blackColor.CGColor; _desktop.titleLabel.layer.shadowRadius = 4; _desktop.titleLabel.layer.shadowOpacity = 0.8;
        [_desktop addAction:[UIAction actionWithHandler:^(UIAction *action) { DBDetailHeader *header = weakSelf; if (header && header.owner.openDesktop) header.owner.openDesktop(header->_host, header->_desktop); }] forControlEvents:UIControlEventTouchUpInside];
        _desktop.accessibilityIdentifier = @"device-enter-desktop"; [_card addSubview:_desktop];
        NSMutableArray *buttons = [NSMutableArray array], *lines = [NSMutableArray array];
        NSArray *icons = @[@"folder.badge.plus", @"display.2", @"square.grid.2x2"], *titles = @[@"files", @"wireless_display", @"apps.all"];
        for (NSUInteger i = 0; i < icons.count; i++) {
            UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem]; UIButtonConfiguration *configuration = UIButtonConfiguration.plainButtonConfiguration;
            configuration.image = [UIImage systemImageNamed:icons[i]]; configuration.imagePlacement = NSDirectionalRectEdgeTop; configuration.imagePadding = 5;
            configuration.contentInsets = NSDirectionalEdgeInsetsMake(8, 4, 8, 4);
            configuration.attributedTitle = [[NSAttributedString alloc] initWithString:DBText(titles[i]) attributes:@{NSFontAttributeName:[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline]}];
            configuration.baseForegroundColor = UIColor.labelColor; button.configuration = configuration;
            button.titleLabel.numberOfLines = 1; button.titleLabel.adjustsFontSizeToFitWidth = YES; button.titleLabel.minimumScaleFactor = 0.8;
            button.accessibilityIdentifier = [@"device-feature-" stringByAppendingString:titles[i]];
            if (i == 0) [button addAction:[UIAction actionWithHandler:^(UIAction *action) { DBDetailHeader *header = weakSelf; if (header && header.owner.openFiles) header.owner.openFiles(header->_host); }] forControlEvents:UIControlEventTouchUpInside];
            else if (i == 1) {
                [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
                    DBDetailHeader *header = weakSelf;
                    if (!header) return;
                    UIView *source = [action.sender isKindOfClass:UIView.class] ? (UIView *)action.sender : header;
                    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:DBText(@"wireless_display") message:nil preferredStyle:UIAlertControllerStyleActionSheet];
                    [sheet addAction:[UIAlertAction actionWithTitle:DBText(@"wireless_display") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                        if (header.owner.openWirelessDisplay) header.owner.openWirelessDisplay(header->_host, source);
                    }]];
                    [sheet addAction:[UIAlertAction actionWithTitle:DBText(@"secondary_display") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                        if (header.owner.openSecondaryDisplay) header.owner.openSecondaryDisplay(header->_host, source);
                    }]];
                    [sheet addAction:[UIAlertAction actionWithTitle:DBText(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
                    UIView *anchor = (source != nil && source.window != nil) ? source : header.owner.view;
                    sheet.popoverPresentationController.sourceView = anchor;
                    sheet.popoverPresentationController.sourceRect = anchor.bounds;
                    [header.owner presentViewController:sheet animated:YES completion:nil];
                }] forControlEvents:UIControlEventTouchUpInside];
            }
            else {
                [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
                    DBDetailHeader *header = weakSelf;
                    if (header && header.owner.openAllApps) header.owner.openAllApps(header->_host);
                }] forControlEvents:UIControlEventTouchUpInside];
            }
            [buttons addObject:button]; [_card addSubview:button];
            if (i > 0) { UIView *line = [[UIView alloc] init]; line.backgroundColor = UIColor.separatorColor; [lines addObject:line]; [_card addSubview:line]; }
        }
        _features = buttons; _separators = lines;
        _quickTitle = [[UILabel alloc] init]; _quickTitle.font = [UIFont systemFontOfSize:21 weight:UIFontWeightSemibold]; _quickTitle.textColor = UIColor.labelColor;
        _manage = [UIButton buttonWithType:UIButtonTypeSystem]; UIButtonConfiguration *configuration = DBActionConfiguration();
        configuration.title = DBText(@"apps.manage"); configuration.image = [UIImage systemImageNamed:@"square.grid.2x2"]; configuration.imagePadding = 5;
        _manage.configuration = configuration; [_manage addAction:[UIAction actionWithHandler:^(UIAction *action) { if (weakSelf.manageApps) weakSelf.manageApps(); }] forControlEvents:UIControlEventTouchUpInside]; _manage.accessibilityIdentifier = @"device-manage-apps";
        for (UIView *view in @[_back, _status, _name, _more, _settings, _card, _quickTitle, _manage]) [self addSubview:view];
    } return self;
}
- (void)configure:(TemporaryHost *)host cache:(NSCache *)cache allApps:(BOOL)allApps {
    _host = host; _name.text = host.name; [_status update:host detailed:YES]; [_cover showImage:DBArtwork(host, cache)];
    _back.accessibilityLabel = DBText(@"devices.title");
    _more.accessibilityLabel = DBText(@"more");
    _settings.accessibilityLabel = DBText(@"settings");
    TemporaryApp *desktop = [DeviceBrowserViewController desktopApplicationForHost:host];
    [_desktop setTitle:DBText(desktop ? @"desktop.enter" : host.appList.count ? @"desktop.choose" : @"desktop.unavailable") forState:UIControlStateNormal];
    _desktop.enabled = host.state == StateOnline && host.pairState == PairStatePaired && host.appList.count > 0;
    _desktop.alpha = _desktop.enabled ? 1 : 0.65;
    NSArray<NSString *> *featureTitleKeys = @[@"files", @"wireless_display", @"apps.all"];
    for (NSUInteger i = 0; i < _features.count && i < featureTitleKeys.count; i++) {
        UIButtonConfiguration *cfg = _features[i].configuration;
        cfg.attributedTitle = [[NSAttributedString alloc] initWithString:DBText(featureTitleKeys[i])
                                                              attributes:@{NSFontAttributeName:[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline]}];
        _features[i].configuration = cfg;
    }
    UIButtonConfiguration *manageCfg = _manage.configuration;
    manageCfg.title = DBText(@"apps.manage");
    _manage.configuration = manageCfg;
    _features[0].enabled = self.owner.supportsFiles && self.owner.supportsFiles(host);
    _features[1].enabled = host.state == StateOnline && host.pairState == PairStatePaired && host.appList.count > 0;
    _features[2].enabled = host.state == StateOnline && host.pairState == PairStatePaired && host.appList.count > 0;
    _quickTitle.text = DBText(allApps ? @"apps.all" : @"apps.quick_launch"); [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews]; CGFloat width = self.bounds.size.width, padding = width < 380 ? 14 : 18, cardWidth = MAX(0, width - padding * 2), photo = MIN(320, cardWidth * 9 / 16);
    _name.font = [UIFont systemFontOfSize:width < 380 ? 21 : 26 weight:UIFontWeightBold];
    _name.adjustsFontSizeToFitWidth = YES; _name.minimumScaleFactor = 0.8;
    _back.frame = CGRectMake(padding - 8, 1, 40, 44);
    CGFloat maxStatusWidth = MAX(96, width * 0.42);
    _status.frame = CGRectMake(padding + 36, 10, MIN(maxStatusWidth, _status.intrinsicContentSize.width), 25);
    CGFloat nameX = CGRectGetMaxX(_status.frame) + 10, settingsX = width - padding - 44;
    CGFloat nameWidth = MIN([_name sizeThatFits:CGSizeMake(CGFLOAT_MAX, 40)].width + 2, MAX(0, settingsX - nameX - 48));
    _name.frame = CGRectMake(nameX, 0, nameWidth, 44); _more.frame = CGRectMake(CGRectGetMaxX(_name.frame) + 4, 0, 40, 44); _settings.frame = CGRectMake(settingsX, 0, 44, 44);
    _card.frame = CGRectMake(padding, 60, cardWidth, photo + 68); _cover.frame = CGRectMake(0, 0, cardWidth, photo); _desktop.frame = _cover.frame;
    CGFloat buttonWidth = cardWidth / _features.count; for (NSUInteger i = 0; i < _features.count; i++) _features[i].frame = CGRectMake(i * buttonWidth, photo, buttonWidth, 68);
    for (NSUInteger i = 0; i < _separators.count; i++) _separators[i].frame = CGRectMake((i + 1) * buttonWidth, photo + 12, 0.5, 44);
    CGFloat y = CGRectGetMaxY(_card.frame) + 24; _quickTitle.frame = CGRectMake(padding, y, MAX(0, cardWidth - 140), 44); _manage.frame = CGRectMake(width - padding - 132, y, 132, 44);
}
@end

@interface DBDeviceDetailController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout>
@property (nonatomic, weak) DeviceBrowserViewController *owner;
@property (nonatomic, strong) TemporaryHost *host;
@property (nonatomic, strong) NSCache *cache;
@property (nonatomic) BOOL allApps;
@property (nonatomic, readonly) UICollectionView *collectionView;
- (void)refresh;
@end
@implementation DBDeviceDetailController {
    UICollectionView *_collectionView;
    NSLayoutConstraint *_collectionTop;
    NSArray<TemporaryApp *> *_apps;
    NSString *_signature;
    CGSize _layoutSize;
}
- (instancetype)init {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _apps = @[];
    }
    return self;
}
- (UICollectionView *)collectionView {
    return _collectionView;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = DBBackground();
    self.view.accessibilityIdentifier = @"device-management-detail";
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumLineSpacing = 16;
    layout.minimumInteritemSpacing = 14;
    layout.sectionInset = UIEdgeInsetsMake(0, 18, 24, 18);
    _collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    _collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    _collectionView.backgroundColor = DBBackground();
    _collectionView.alwaysBounceVertical = YES;
    _collectionView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _collectionView.dataSource = self;
    _collectionView.delegate = self;
    [_collectionView registerClass:UICollectionViewCell.class forCellWithReuseIdentifier:@"app"];
    [_collectionView registerClass:DBDetailHeader.class forSupplementaryViewOfKind:UICollectionElementKindSectionHeader withReuseIdentifier:@"header"];
    [self.view addSubview:_collectionView];
    _collectionTop = [_collectionView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor
                                                               constant:DBLandscapeTopInset(self.view)];
    [NSLayoutConstraint activateConstraints:@[
        _collectionTop,
        [_collectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_collectionView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [_collectionView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
    ]];
    [self updateSafeAreaInsetsIfNeeded];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleTailscaleUpdate) name:TailscaleManagerDidUpdateStateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleTailscaleUpdate) name:SLEasyTierManagerDidUpdateStateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleTailscaleUpdate) name:SLNetworkRouterDidUpdateStateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleLanguageDidChange) name:SLLanguageDidChangeNotification object:nil];
    [self refresh];
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)handleTailscaleUpdate {
    [self refresh];
}
- (void)handleLanguageDidChange {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleLanguageDidChange]; });
        return;
    }
    _signature = nil;
    [self refresh];
}
- (void)updateSafeAreaInsetsIfNeeded {
    if (!_collectionView) return;
    CGFloat top = DBLandscapeTopInset(self.view);
    if (fabs(_collectionTop.constant - top) > 0.5) {
        _collectionTop.constant = top;
    }
    UIEdgeInsets insets = UIEdgeInsetsMake(0, 0, self.view.safeAreaInsets.bottom, 0);
    if (!UIEdgeInsetsEqualToEdgeInsets(_collectionView.contentInset, insets)) {
        _collectionView.contentInset = insets;
        _collectionView.verticalScrollIndicatorInsets = insets;
    }
}
- (void)refresh {
    if (!self.isViewLoaded) return;
    NSArray *selected = DBSelectedApps(self.host); NSMutableArray *apps = [NSMutableArray array];
    SLNetworkRouter *router = SLNetworkRouter.sharedRouter;
    TailscaleManager *tsManager = TailscaleManager.sharedManager;
    TailscaleStatusBadgeKind badgeKind = DBStatusBadgeKindForHost(self.host, YES);
    NSString *providerId = [router hostProviderIdForUUID:self.host.uuid] ?: @"";
    NSString *relay = (badgeKind == TailscaleStatusBadgeOnlineRelayDetailed) ? ([router hostRelayForUUID:self.host.uuid] ?: [tsManager hostRelayForUUID:self.host.uuid] ?: @"") : @"";
    NSString *languageCode = SLLanguageManager.sharedManager.selectedLanguageCode ?: SLLanguageCodeSystem;
    NSMutableString *signature = [NSMutableString stringWithFormat:@"%@:%d:%d:%d:%ld:%@:%@",
                                  languageCode, self.allApps, self.host.state, self.host.pairState,
                                  (long)badgeKind, providerId, relay];
    for (TemporaryApp *app in DBApps(self.host)) if (self.allApps || (!app.hidden && [selected containsObject:app.id])) {
        [apps addObject:app]; [signature appendFormat:@"|%@:%@:%d:%p:%@", app.id, app.name, app.hidden, [self.cache objectForKey:app], self.host.currentGame];
    }
    _apps = apps;
    if (![_signature isEqualToString:signature]) { _signature = signature.copy; [self.collectionView reloadData]; }
    for (DBDetailHeader *header in [self.collectionView visibleSupplementaryViewsOfKind:UICollectionElementKindSectionHeader]) [header configure:self.host cache:self.cache allApps:self.allApps];
}
- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self updateSafeAreaInsetsIfNeeded];
    if (!CGSizeEqualToSize(_layoutSize, _collectionView.bounds.size)) {
        _layoutSize = _collectionView.bounds.size;
        [_collectionView.collectionViewLayout invalidateLayout];
    }
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateSafeAreaInsetsIfNeeded];
    if (!CGSizeEqualToSize(_layoutSize, _collectionView.bounds.size)) {
        _layoutSize = _collectionView.bounds.size;
        [_collectionView.collectionViewLayout invalidateLayout];
    }
}
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section { return _apps.count; }
- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"app" forIndexPath:indexPath]; for (UIView *view in cell.contentView.subviews) [view removeFromSuperview];
    UIButton *button = [[DBAppButton alloc] initWithApp:_apps[indexPath.row] cache:self.cache delegate:self.owner.appDelegate];
    button.frame = cell.contentView.bounds; button.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight; [cell.contentView addSubview:button]; return cell;
}
- (UICollectionReusableView *)collectionView:(UICollectionView *)collectionView viewForSupplementaryElementOfKind:(NSString *)kind atIndexPath:(NSIndexPath *)indexPath {
    DBDetailHeader *header = [collectionView dequeueReusableSupplementaryViewOfKind:kind withReuseIdentifier:@"header" forIndexPath:indexPath]; header.owner = self.owner;
    __weak typeof(self) weakSelf = self; header.manageApps = ^{ [weakSelf manageApps]; }; [header configure:self.host cache:self.cache allApps:self.allApps]; return header;
}
- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)layout referenceSizeForHeaderInSection:(NSInteger)section {
    CGFloat width = collectionView.bounds.size.width; return CGSizeMake(width, 208 + MIN(320, MAX(0, width - 36) * 9 / 16));
}
- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)layout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat width = MAX(1, collectionView.bounds.size.width - 36);
    NSInteger columns = MAX(2, (NSInteger)floor((width + 14) / 154)); CGFloat item = floor((width - (columns - 1) * 14) / columns); return CGSizeMake(item, 178);
}
- (void)manageApps {
    __weak typeof(self) weakSelf = self; DBQuickAppsController *picker = [[DBQuickAppsController alloc] initWithHost:self.host completion:^{
        weakSelf.allApps = NO; if (weakSelf.owner.didManageApps) weakSelf.owner.didManageApps(); [weakSelf refresh];
    }];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:picker]; [self presentViewController:navigation animated:YES completion:nil];
}
@end

@interface DeviceBrowserViewController () <UINavigationControllerDelegate, UIGestureRecognizerDelegate>
@end

@implementation DeviceBrowserViewController {
    UINavigationController *_nav;
    DBDeviceListController *_list;
    DBDeviceDetailController *_detail;
    NSCache *_cache;
    NSArray<TemporaryHost *> *_hosts;
    NSTimer *_timer;
    BOOL _programmaticPopInProgress;
    BOOL _isTransitioning;
    NSUInteger _navigationGeneration;
    NSUInteger _transitionGeneration;
}
- (instancetype)initWithArtworkCache:(NSCache *)cache { if ((self = [super initWithNibName:nil bundle:nil])) { _cache = cache; _hosts = @[]; } return self; }
- (void)cancelPendingBackToHosts {
    _navigationGeneration++;
}
- (void)syncInteractivePopGestureEnabled {
    _nav.interactivePopGestureRecognizer.enabled = (!_isTransitioning && _nav.viewControllers.count > 1);
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = DBBackground();
    _list = [[DBDeviceListController alloc] init];
    _list.owner = self;
    _list.cache = _cache;
    _list.hosts = _hosts;
    _nav = [[UINavigationController alloc] initWithRootViewController:_list];
    _nav.navigationBarHidden = YES;
    _nav.delegate = self;
    [self addChildViewController:_nav];
    _nav.view.frame = self.view.bounds;
    _nav.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _nav.view.backgroundColor = DBBackground();
    [self.view addSubview:_nav.view];
    [_nav didMoveToParentViewController:self];
    _nav.interactivePopGestureRecognizer.delegate = self;
    _nav.interactivePopGestureRecognizer.enabled = NO;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshArtwork) name:FileTransferManagerDidChange object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleLanguageDidChange) name:SLLanguageDidChangeNotification object:nil];
}
- (void)handleLanguageDidChange {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleLanguageDidChange]; });
        return;
    }
    [_list refresh];
    if (_detail && !_programmaticPopInProgress) {
        [_detail refresh];
    }
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_nav.transitionCoordinator == nil) {
        _isTransitioning = NO;
        [self syncInteractivePopGestureEnabled];
    }
    [self refreshArtwork];
    [_timer invalidate];
    __weak typeof(self) weakSelf = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *timer) { [weakSelf refreshArtwork]; }];
}
- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; [_timer invalidate]; _timer = nil; }
- (void)dealloc {
    [_timer invalidate];
    _nav.delegate = nil;
    _nav.interactivePopGestureRecognizer.delegate = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _nav.interactivePopGestureRecognizer) {
        return _nav.viewControllers.count > 1 &&
               !_isTransitioning &&
               _nav.transitionCoordinator == nil &&
               self.view.userInteractionEnabled;
    }
    return YES;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    if (gestureRecognizer == _nav.interactivePopGestureRecognizer &&
        [otherGestureRecognizer.view isKindOfClass:UIScrollView.class] &&
        [otherGestureRecognizer.view isDescendantOfView:_nav.view]) {
        UIScrollView *scrollView = (UIScrollView *)otherGestureRecognizer.view;
        return otherGestureRecognizer == scrollView.panGestureRecognizer;
    }
    return NO;
}
- (void)navigationController:(UINavigationController *)navigationController
      willShowViewController:(UIViewController *)viewController
                    animated:(BOOL)animated {
    if (navigationController != _nav) return;
    id<UIViewControllerTransitionCoordinator> coordinator = navigationController.transitionCoordinator;
    if (animated) {
        _isTransitioning = YES;
        NSUInteger transitionGen = ++_transitionGeneration;
        if (coordinator == nil || !coordinator.isInteractive) {
            _nav.interactivePopGestureRecognizer.enabled = NO;
        }
        if (coordinator != nil) {
            __weak typeof(self) weakSelf = self;
            [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                DeviceBrowserViewController *strongSelf = weakSelf;
                if (!strongSelf || strongSelf->_transitionGeneration != transitionGen) return;
                strongSelf->_isTransitioning = NO;
                if (context.isCancelled) {
                    strongSelf->_programmaticPopInProgress = NO;
                }
                [strongSelf syncInteractivePopGestureEnabled];
            }];
        }
    }
    if (viewController == _list) {
        [_list refresh];
    }
}
- (void)navigationController:(UINavigationController *)navigationController
       didShowViewController:(UIViewController *)viewController
                    animated:(BOOL)animated {
    if (navigationController != _nav) return;
    _isTransitioning = NO;
    if (viewController == _list) {
        BOOL wasProgrammatic = _programmaticPopInProgress;
        BOOL hadDetail = (_detail != nil);
        _programmaticPopInProgress = NO;
        _detail = nil;
        [self syncInteractivePopGestureEnabled];
        [_list refresh];
        if (!wasProgrammatic && hadDetail && self.backToHosts) {
            NSUInteger generation = _navigationGeneration;
            __weak typeof(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                DeviceBrowserViewController *strongSelf = weakSelf;
                if (!strongSelf ||
                    strongSelf->_navigationGeneration != generation ||
                    strongSelf->_detail != nil ||
                    strongSelf->_nav.viewControllers.count != 1) {
                    return;
                }
                if (strongSelf.backToHosts) {
                    strongSelf.backToHosts();
                }
            });
        }
    } else if (viewController == _detail) {
        _programmaticPopInProgress = NO;
        [self syncInteractivePopGestureEnabled];
        [_detail refresh];
    } else {
        _programmaticPopInProgress = NO;
        [self syncInteractivePopGestureEnabled];
    }
}
- (void)updateHosts:(NSArray<TemporaryHost *> *)hosts {
    _hosts = hosts.copy;
    _list.hosts = _hosts;
    [_list refresh];
    if (_detail && !_programmaticPopInProgress) {
        BOOL found = NO;
        for (TemporaryHost *host in hosts) {
            if ([host.uuid isEqualToString:_detail.host.uuid]) {
                _detail.host = host;
                found = YES;
                break;
            }
        }
        if (!found) {
            if (_nav.transitionCoordinator != nil) {
                __weak typeof(self) weakSelf = self;
                [_nav.transitionCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        DeviceBrowserViewController *strongSelf = weakSelf;
                        if (!strongSelf || !strongSelf->_detail || strongSelf->_programmaticPopInProgress) {
                            return;
                        }
                        BOOL stillPresent = NO;
                        for (TemporaryHost *host in strongSelf->_hosts) {
                            if ([host.uuid isEqualToString:strongSelf->_detail.host.uuid]) {
                                stillPresent = YES;
                                break;
                            }
                        }
                        if (!stillPresent) {
                            if (strongSelf.backToHosts) strongSelf.backToHosts();
                            else [strongSelf showHostsAnimated:YES];
                        }
                    });
                }];
            } else if (self.backToHosts) {
                self.backToHosts();
            } else {
                [self showHostsAnimated:YES];
            }
        } else {
            [_detail refresh];
        }
    }
}
- (void)showHosts {
    [self showHostsAnimated:YES];
}
- (void)showHostsAnimated:(BOOL)animated {
    _navigationGeneration++;
    if (!_nav) {
        _detail = nil;
        _programmaticPopInProgress = NO;
        return;
    }
    if (_nav.viewControllers.count > 1) {
        if (_nav.transitionCoordinator != nil) {
            NSUInteger generation = _navigationGeneration;
            __weak typeof(self) weakSelf = self;
            [_nav.transitionCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    DeviceBrowserViewController *strongSelf = weakSelf;
                    if (strongSelf && strongSelf->_navigationGeneration == generation) {
                        [strongSelf showHostsAnimated:animated];
                    }
                });
            }];
            return;
        }
        _programmaticPopInProgress = YES;
        _isTransitioning = animated;
        _nav.interactivePopGestureRecognizer.enabled = NO;
        [_nav popToRootViewControllerAnimated:animated];
        if (_nav.transitionCoordinator == nil) {
            _detail = nil;
            _programmaticPopInProgress = NO;
            _isTransitioning = NO;
            [self syncInteractivePopGestureEnabled];
            [_list refresh];
        }
    } else {
        if (_nav.transitionCoordinator != nil && !_programmaticPopInProgress && _detail != nil) {
            NSUInteger generation = _navigationGeneration;
            __weak typeof(self) weakSelf = self;
            [_nav.transitionCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    DeviceBrowserViewController *strongSelf = weakSelf;
                    if (strongSelf && strongSelf->_navigationGeneration == generation && strongSelf->_nav.viewControllers.count > 1) {
                        [strongSelf showHostsAnimated:animated];
                    }
                });
            }];
        } else if (_nav.transitionCoordinator == nil) {
            _detail = nil;
            _programmaticPopInProgress = NO;
            _isTransitioning = NO;
            [self syncInteractivePopGestureEnabled];
        }
        [_list refresh];
    }
}
- (void)showHost:(TemporaryHost *)host allApps:(BOOL)allApps {
    [self showHost:host allApps:allApps animated:YES];
}
- (void)showHost:(TemporaryHost *)host allApps:(BOOL)allApps animated:(BOOL)animated {
    if (host == nil) return;
    [self loadViewIfNeeded];
    _navigationGeneration++;
    TailscaleManager *tsManager = TailscaleManager.sharedManager;
    if (tsManager.enabled &&
        tsManager.state.phase == TailscalePhaseRunning &&
        [tsManager hostRouteForUUID:host.uuid] != TailscaleHostRouteLAN) {
        NSArray<NSString *> *ips = [tsManager tailscaleIPsForHosts:@[host]];
        if (ips.count > 0) {
            BOOL alreadyDirect = NO;
            for (NSString *ip in ips) {
                if ([[tsManager connectionModeForIP:ip] isEqualToString:@"direct"]) {
                    alreadyDirect = YES;
                    break;
                }
            }
            if (!alreadyDirect) {
                [tsManager warmupPeers:ips];
            }
        }
    }
    if (_detail != nil &&
        !_programmaticPopInProgress &&
        [_detail.host.uuid isEqualToString:host.uuid] &&
        ([_nav.viewControllers containsObject:_detail] || _nav.transitionCoordinator != nil)) {
        _detail.host = host;
        _detail.allApps = allApps;
        [_detail refresh];
        return;
    }
    if (_nav.transitionCoordinator != nil) {
        NSUInteger generation = _navigationGeneration;
        __weak typeof(self) weakSelf = self;
        [_nav.transitionCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
            dispatch_async(dispatch_get_main_queue(), ^{
                DeviceBrowserViewController *strongSelf = weakSelf;
                if (strongSelf && strongSelf->_navigationGeneration == generation) {
                    [strongSelf showHost:host allApps:allApps animated:animated];
                }
            });
        }];
        return;
    }
    DBDeviceDetailController *newDetail = [[DBDeviceDetailController alloc] init];
    newDetail.owner = self;
    newDetail.cache = _cache;
    newDetail.host = host;
    newDetail.allApps = allApps;
    _detail = newDetail;
    _programmaticPopInProgress = NO;
    _isTransitioning = animated;
    _nav.interactivePopGestureRecognizer.enabled = NO;
    if (_nav.viewControllers.count > 1) {
        [_nav setViewControllers:@[_list, newDetail] animated:animated];
    } else {
        [_nav pushViewController:newDetail animated:animated];
    }
    if (_nav.transitionCoordinator == nil) {
        _isTransitioning = NO;
        [self syncInteractivePopGestureEnabled];
    }
}
- (void)refreshArtwork { if (_detail && !_programmaticPopInProgress) [_detail refresh]; else [_list refresh]; }
- (void)setInteractionEnabled:(BOOL)enabled { self.view.userInteractionEnabled = enabled; }
+ (TemporaryApp *)desktopApplicationForHost:(TemporaryHost *)host {
    NSString *selected = [NSUserDefaults.standardUserDefaults stringForKey:[@"SideLantern.DesktopApp." stringByAppendingString:host.uuid]];
    for (TemporaryApp *app in host.appList) if ([app.id isEqualToString:selected]) return app;
    for (TemporaryApp *app in DBApps(host)) if ([@[@"desktop", @"桌面", @"远程桌面", @"entire desktop"] containsObject:app.name.lowercaseString]) return app;
    return nil;
}
+ (void)setDesktopApplication:(TemporaryApp *)app forHost:(TemporaryHost *)host { if (app.id.length) [NSUserDefaults.standardUserDefaults setObject:app.id forKey:[@"SideLantern.DesktopApp." stringByAppendingString:host.uuid]]; }
@end

#if DEBUG && TARGET_OS_SIMULATOR
#import "FileTransferPreview.h"
#import "SettingsViewController.h"
#import "SLAppSettingsViewController.h"
#import "SideLanternNavigationController.h"

@interface DBPreviewController : DeviceBrowserViewController <HostCallback, AppCallback>
@property (nonatomic, strong) TemporaryHost *previewHost;
@property (nonatomic) BOOL showInitialDetail;
@end
@implementation DBPreviewController
- (void)viewDidAppear:(BOOL)animated { [super viewDidAppear:animated]; if (self.showInitialDetail) { self.showInitialDetail = NO; [self showHost:self.previewHost allApps:NO animated:NO]; } }
- (void)hostClicked:(TemporaryHost *)host view:(UIView *)view { [self showHost:host allApps:NO]; }
- (void)hostLongClicked:(TemporaryHost *)host view:(UIView *)view {
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:host.name message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [menu addAction:[UIAlertAction actionWithTitle:DBText(@"apps.all") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { [self showHost:host allApps:YES]; }]];
    [menu addAction:[UIAlertAction actionWithTitle:DBText(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
    menu.popoverPresentationController.sourceView = view ?: self.view; menu.popoverPresentationController.sourceRect = (view ?: self.view).bounds;
    [self presentViewController:menu animated:YES completion:nil];
}
- (void)addHostClicked { }
- (void)appClicked:(TemporaryApp *)app view:(UIView *)view { }
- (void)appLongClicked:(TemporaryApp *)app view:(UIView *)view { }
@end

UIViewController *DeviceBrowserPreview(BOOL detail, BOOL empty) {
    NSCache *cache = [[NSCache alloc] init]; NSMutableArray *hosts = [NSMutableArray array];
    NSArray *names = @[@"DESKTOP-PAN", @"游戏电脑", @"工作电脑 — 长名称设备", @"客厅主机"];
    for (NSUInteger i = 0; i < names.count; i++) {
        TemporaryHost *host = [[TemporaryHost alloc] init]; host.name = names[i]; host.uuid = [NSString stringWithFormat:@"device-preview-%lu%@", (unsigned long)i, empty ? @"-empty" : @""];
        host.state = i < 2 ? StateOnline : i == 2 ? StateUnknown : StateOffline; host.pairState = PairStatePaired; host.appList = [NSSet set];
        if (!empty || i != 0) {
            NSMutableSet *apps = [NSMutableSet set]; NSArray *appNames = @[@"Desktop", @"Steam", @"Playnite", @"Visual Studio Code", @"资源管理器"];
            NSArray *symbols = @[@"desktopcomputer", @"gamecontroller.fill", @"play.rectangle.fill", @"curlybraces", @"folder.fill"];
            for (NSUInteger j = 0; j < appNames.count; j++) {
                TemporaryApp *app = [[TemporaryApp alloc] init]; app.id = @(j + 1).stringValue; app.name = appNames[j]; app.host = host; [apps addObject:app];
                if (j > 0) [cache setObject:[UIImage systemImageNamed:symbols[j]] forKey:app];
            }
            host.appList = apps; host.currentGame = @"2";
        }
        [hosts addObject:host];
    }
    DBPreviewController *browser = [[DBPreviewController alloc] initWithArtworkCache:cache]; browser.hostDelegate = browser; browser.appDelegate = browser;
    browser.previewHost = hosts.firstObject; browser.showInitialDetail = detail;
    __weak typeof(browser) weakBrowser = browser;
    browser.backToHosts = ^{ [weakBrowser showHosts]; };
    browser.supportsFiles = ^BOOL(TemporaryHost *host) { return host.state == StateOnline; };
    browser.openFiles = ^(TemporaryHost *host) { [weakBrowser presentViewController:FileTransferPreview(NO) animated:YES completion:nil]; };
    browser.openSettings = ^(TemporaryHost *host) {
        NSString *name = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"iPad" : @"iPhone";
        SettingsViewController *settings = [[UIStoryboard storyboardWithName:name bundle:nil] instantiateViewControllerWithIdentifier:@"settingsFrame"];
        UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:settings];
        navigation.modalPresentationStyle = UIModalPresentationPageSheet;
        navigation.presentationController.delegate = settings;
        [weakBrowser presentViewController:navigation animated:YES completion:nil];
    };
    browser.onTapAppSettings = ^{
        SLAppSettingsViewController *appSettings = [[SLAppSettingsViewController alloc] init];
        SideLanternNavigationController *navigation = [[SideLanternNavigationController alloc] initWithRootViewController:appSettings];
        navigation.modalPresentationStyle = UIModalPresentationPageSheet;
        [weakBrowser presentViewController:navigation animated:YES completion:nil];
    };
    [browser updateHosts:hosts];
    return [[SideLanternNavigationController alloc] initWithRootViewController:browser];
}
#endif
