#import "TailscaleViewController.h"
#import "TailscaleManager.h"
#import "SLEasyTierManager.h"
#import "SLEasyTierViewController.h"
#import "SLNetworkRouter.h"

static NSString *TSLocalized(NSString *key) {
    return NSLocalizedStringFromTable(key, @"Devices", nil);
}

static NSString * _Nullable TailscaleConnectionModeText(NSString *mode, NSString *relay) {
    if ([mode isEqualToString:@"direct"]) {
        return TSLocalized(@"tailscale.mode.direct");
    }
    if ([mode isEqualToString:@"relay"]) {
        if (relay.length > 0) {
            return [NSString stringWithFormat:TSLocalized(@"tailscale.mode.relay_region"), relay];
        }
        return TSLocalized(@"tailscale.mode.relay");
    }
    return nil;
}

static UIColor *TailscaleConnectionModeColor(NSString *mode) {
    if ([mode isEqualToString:@"direct"]) {
        return UIColor.systemGreenColor;
    }
    if ([mode isEqualToString:@"relay"]) {
        return UIColor.systemOrangeColor;
    }
    return UIColor.secondaryLabelColor;
}

typedef NS_ENUM(NSInteger, TailscaleSection) {
    TailscaleSectionStatus = 0,
    TailscaleSectionPeers = 1,
    TailscaleSectionOtherRemote = 2,
};

@implementation TailscaleViewController {
    BOOL _pendingAutoOpenAuth;
    BOOL _selectingPeer;
    NSTimer *_refreshTimer;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = TSLocalized(@"tailscale.title");
    self.view.accessibilityIdentifier = @"tailscale-remote-access";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                           target:self
                                                                                           action:@selector(closeSheet)];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleStateUpdate)
                                               name:TailscaleManagerDidUpdateStateNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleEasyTierUpdate)
                                               name:SLEasyTierManagerDidUpdateStateNotification
                                             object:nil];
    if (TailscaleManager.sharedManager.enabled && TailscaleManager.sharedManager.state.phase == TailscalePhaseRunning) {
        [TailscaleManager.sharedManager refreshPeersWithCompletion:nil];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self startRefreshTimer];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopRefreshTimer];
}

- (void)dealloc {
    [self stopRefreshTimer];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)startRefreshTimer {
    [self stopRefreshTimer];
    __weak typeof(self) weakSelf = self;
    _refreshTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        if (weakSelf == nil) {
            [timer invalidate];
            return;
        }
        TailscaleManager *manager = TailscaleManager.sharedManager;
        if (manager.enabled && manager.state.phase == TailscalePhaseRunning) {
            [manager refreshPeersWithCompletion:nil];
        }
    }];
}

- (void)stopRefreshTimer {
    [_refreshTimer invalidate];
    _refreshTimer = nil;
}

- (void)closeSheet {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)handleStateUpdate {
    TailscaleState *state = TailscaleManager.sharedManager.state;
    if (_pendingAutoOpenAuth && state.authUrl.length > 0) {
        _pendingAutoOpenAuth = NO;
        [TailscaleManager.sharedManager openAuthURLIfAvailable];
    }
    [self.tableView reloadData];
}

- (void)handleEasyTierUpdate {
    [self.tableView reloadData];
}

- (BOOL)showsPeersSection {
    return TailscaleManager.sharedManager.state.phase == TailscalePhaseRunning;
}

- (TailscaleSection)sectionKindForIndex:(NSInteger)section {
    if (section == 0) {
        return TailscaleSectionStatus;
    }
    if ([self showsPeersSection] && section == 1) {
        return TailscaleSectionPeers;
    }
    return TailscaleSectionOtherRemote;
}

- (NSString *)easyTierSummaryBadgeText {
    SLEasyTierManager *et = SLEasyTierManager.sharedManager;
    SLEasyTierState *state = et.state;
    if (!et.enabled && state.phase == SLEasyTierPhaseStopped) {
        return TSLocalized(@"easytier.badge.disabled");
    }
    if (state.isConnected) {
        if ([state.connectionMode isEqualToString:@"direct"]) {
            return [NSString stringWithFormat:TSLocalized(@"easytier.badge.direct_ip"), state.ip];
        }
        return [NSString stringWithFormat:TSLocalized(@"easytier.badge.connected_ip"), state.ip];
    }
    if (state.phase == SLEasyTierPhaseError) {
        return TSLocalized(@"easytier.badge.error");
    }
    return TSLocalized(@"easytier.badge.connecting");
}

- (UIColor *)easyTierSummaryBadgeColor {
    SLEasyTierManager *et = SLEasyTierManager.sharedManager;
    SLEasyTierState *state = et.state;
    if (!et.enabled && state.phase == SLEasyTierPhaseStopped) {
        return UIColor.secondaryLabelColor;
    }
    if (state.isConnected) {
        return UIColor.systemGreenColor;
    }
    if (state.phase == SLEasyTierPhaseError) {
        return UIColor.systemRedColor;
    }
    return UIColor.systemOrangeColor;
}

- (void)toggleEnabled:(UISwitch *)sender {
    BOOL enable = sender.isOn;
    __weak typeof(self) weakSelf = self;
    [TailscaleManager.sharedManager setEnabled:enable completion:^(NSError * _Nullable error) {
        TailscaleViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (error != nil) {
            [strongSelf presentError:error.localizedDescription];
        }
        [strongSelf.tableView reloadData];
    }];
}

- (void)presentError:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:TSLocalized(@"tailscale.title")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:TSLocalized(@"done") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)statusDisplayTextForState:(TailscaleState *)state {
    switch (state.phase) {
        case TailscalePhaseStopped:
            return TSLocalized(@"tailscale.status.stopped");
        case TailscalePhaseStarting:
            return TSLocalized(@"tailscale.status.starting");
        case TailscalePhaseNeedsLogin:
            return TSLocalized(@"tailscale.status.needs_login");
        case TailscalePhaseNeedsMachineAuth:
            return TSLocalized(@"tailscale.status.needs_machine_auth");
        case TailscalePhaseRunning:
            if (state.ip.length > 0) {
                return [NSString stringWithFormat:TSLocalized(@"tailscale.status.connected_ip"), state.ip];
            }
            return TSLocalized(@"tailscale.status.connected");
        case TailscalePhaseRecovering:
            return TSLocalized(@"tailscale.status.recovering");
        case TailscalePhaseError:
            return state.errorMessage.length > 0 ? state.errorMessage : TSLocalized(@"tailscale.status.error");
    }
}

- (BOOL)showsConnectionModeRowForState:(TailscaleState *)state {
    return state.phase == TailscalePhaseRunning &&
           TailscaleConnectionModeText(state.connectionMode, state.relay) != nil;
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self showsPeersSection] ? 3 : 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch ([self sectionKindForIndex:section]) {
        case TailscaleSectionStatus:
            return TSLocalized(@"tailscale.section.connection");
        case TailscaleSectionPeers:
            return TSLocalized(@"tailscale.section.peers");
        case TailscaleSectionOtherRemote:
            return TSLocalized(@"remote.section.other_options");
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch ([self sectionKindForIndex:section]) {
        case TailscaleSectionStatus:
            return TSLocalized(@"tailscale.footer.description");
        case TailscaleSectionPeers: {
            TailscaleState *state = TailscaleManager.sharedManager.state;
            if (state.peers.count == 0) {
                return TSLocalized(@"tailscale.peers.empty");
            }
            return TSLocalized(@"tailscale.footer.peers");
        }
        case TailscaleSectionOtherRemote:
            return TSLocalized(@"easytier.entry.footer");
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    TailscaleManager *manager = TailscaleManager.sharedManager;
    TailscaleState *state = manager.state;
    switch ([self sectionKindForIndex:section]) {
        case TailscaleSectionStatus:
            if (!manager.isAvailable) {
                return 1;
            }
            if (state.phase == TailscalePhaseNeedsLogin || state.authUrl.length > 0) {
                return 3; // Toggle, Status, Sign In
            }
            if (state.phase == TailscalePhaseRunning) {
                return [self showsConnectionModeRowForState:state] ? 5 : 4; // Toggle, Status, [Path], Refresh, Sign Out
            }
            return 2; // Toggle, Status
        case TailscaleSectionPeers:
            return (NSInteger)state.peers.count;
        case TailscaleSectionOtherRemote:
            return 1;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    TailscaleManager *manager = TailscaleManager.sharedManager;
    TailscaleState *state = manager.state;
    TailscaleSection sectionKind = [self sectionKindForIndex:indexPath.section];

    if (sectionKind == TailscaleSectionOtherRemote) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        cell.textLabel.text = TSLocalized(@"easytier.entry.title");
        cell.detailTextLabel.text = [self easyTierSummaryBadgeText];
        cell.detailTextLabel.textColor = [self easyTierSummaryBadgeColor];
        cell.imageView.image = [UIImage systemImageNamed:@"point.3.connected.trianglepath.dotted"];
        cell.imageView.tintColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.accessibilityIdentifier = @"easytier-entry-row";
        return cell;
    }

    if (sectionKind == TailscaleSectionStatus) {
        if (!manager.isAvailable) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.textLabel.text = TSLocalized(@"tailscale.unavailable");
            cell.textLabel.numberOfLines = 0;
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = TSLocalized(@"tailscale.enable");
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = manager.enabled;
            [toggle addTarget:self action:@selector(toggleEnabled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        if (indexPath.row == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            cell.textLabel.text = TSLocalized(@"tailscale.status");
            cell.detailTextLabel.text = [self statusDisplayTextForState:state];
            cell.detailTextLabel.textColor = state.phase == TailscalePhaseRunning ? UIColor.systemGreenColor
                : (state.phase == TailscalePhaseRecovering ? UIColor.systemOrangeColor
                   : (state.phase == TailscalePhaseError ? UIColor.systemRedColor : UIColor.secondaryLabelColor));
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        if (state.phase == TailscalePhaseNeedsLogin || state.authUrl.length > 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = TSLocalized(@"tailscale.sign_in");
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.imageView.image = [UIImage systemImageNamed:@"person.crop.circle.badge.checkmark"];
            cell.imageView.tintColor = UIColor.systemBlueColor;
            return cell;
        }
        BOOL hasPathRow = [self showsConnectionModeRowForState:state];
        if (hasPathRow && indexPath.row == 2) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            cell.textLabel.text = TSLocalized(@"tailscale.connection_mode");
            cell.detailTextLabel.text = TailscaleConnectionModeText(state.connectionMode, state.relay);
            cell.detailTextLabel.textColor = TailscaleConnectionModeColor(state.connectionMode);
            cell.detailTextLabel.font = [UIFont systemFontOfSize:cell.detailTextLabel.font.pointSize weight:UIFontWeightSemibold];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        NSInteger refreshRow = hasPathRow ? 3 : 2;
        if (indexPath.row == refreshRow) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = TSLocalized(@"tailscale.refresh_peers");
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.clockwise"];
            cell.imageView.tintColor = UIColor.systemBlueColor;
            return cell;
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = TSLocalized(@"tailscale.sign_out");
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.imageView.image = [UIImage systemImageNamed:@"rectangle.portrait.and.arrow.right"];
        cell.imageView.tintColor = UIColor.systemRedColor;
        return cell;
    }

    TailscalePeer *peer = state.peers[indexPath.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = peer.displayName;
    cell.textLabel.textColor = peer.online ? UIColor.labelColor : UIColor.secondaryLabelColor;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (peer.isSideLantern) {
        [parts addObject:TSLocalized(@"tailscale.peer.sidelantern")];
    }
    if (peer.ip.length > 0) {
        [parts addObject:peer.ip];
    }
    [parts addObject:TSLocalized(peer.online ? @"online" : @"offline")];

    UIColor *baseDetailColor = peer.online ? UIColor.secondaryLabelColor : UIColor.tertiaryLabelColor;
    NSString *modeLabel = peer.online ? TailscaleConnectionModeText(peer.connectionMode, peer.relay) : nil;
    if (modeLabel != nil) {
        NSMutableAttributedString *detail = [[NSMutableAttributedString alloc] initWithString:[parts componentsJoinedByString:@" · "]
                                                                                   attributes:@{NSForegroundColorAttributeName: baseDetailColor}];
        [detail appendAttributedString:[[NSAttributedString alloc] initWithString:@" · "
                                                                       attributes:@{NSForegroundColorAttributeName: baseDetailColor}]];
        UIFont *badgeFont = [UIFont systemFontOfSize:cell.detailTextLabel.font.pointSize weight:UIFontWeightSemibold];
        [detail appendAttributedString:[[NSAttributedString alloc] initWithString:modeLabel
                                                                       attributes:@{
            NSForegroundColorAttributeName: TailscaleConnectionModeColor(peer.connectionMode),
            NSFontAttributeName: badgeFont,
        }]];
        cell.detailTextLabel.attributedText = detail;
    } else {
        cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
        cell.detailTextLabel.textColor = baseDetailColor;
    }

    cell.imageView.image = [UIImage systemImageNamed:peer.isSideLantern ? @"desktopcomputer" : @"network"];
    cell.imageView.tintColor = peer.online ? (peer.isSideLantern ? UIColor.systemGreenColor : UIColor.systemBlueColor) : UIColor.tertiaryLabelColor;

    if (peer.ip.length > 0 && [peer.ip isEqualToString:manager.activeTargetIP]) {
        cell.accessoryType = UITableViewCellAccessoryCheckmark;
    } else if (peer.online) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    cell.selectionStyle = peer.online ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    return cell;
}

#pragma mark - UITableViewDelegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    TailscaleManager *manager = TailscaleManager.sharedManager;
    TailscaleState *state = manager.state;
    TailscaleSection sectionKind = [self sectionKindForIndex:indexPath.section];

    if (sectionKind == TailscaleSectionOtherRemote) {
        SLEasyTierViewController *easyTierVC = [[SLEasyTierViewController alloc] init];
        easyTierVC.onSelectPeer = self.onSelectEasyTierPeer;
        [self.navigationController pushViewController:easyTierVC animated:YES];
        return;
    }

    if (sectionKind == TailscaleSectionStatus) {
        if (!manager.isAvailable) return;
        if ((state.phase == TailscalePhaseNeedsLogin || state.authUrl.length > 0) && indexPath.row == 2) {
            if (![manager openAuthURLIfAvailable]) {
                _pendingAutoOpenAuth = YES;
                __weak typeof(self) weakSelf = self;
                [manager loginWithCompletion:^(NSError * _Nullable error) {
                    TailscaleViewController *strongSelf = weakSelf;
                    if (strongSelf == nil) return;
                    if (error != nil) {
                        strongSelf->_pendingAutoOpenAuth = NO;
                        [strongSelf presentError:error.localizedDescription];
                    }
                }];
            }
            return;
        }
        BOOL hasPathRow = [self showsConnectionModeRowForState:state];
        NSInteger refreshRow = hasPathRow ? 3 : 2;
        NSInteger signOutRow = hasPathRow ? 4 : 3;
        if (state.phase == TailscalePhaseRunning && indexPath.row == refreshRow) {
            [manager refreshPeersWithCompletion:nil];
            return;
        }
        if (state.phase == TailscalePhaseRunning && indexPath.row == signOutRow) {
            __weak typeof(self) weakSelf = self;
            [manager logoutWithCompletion:^(NSError * _Nullable error) {
                if (error != nil) {
                    [weakSelf presentError:error.localizedDescription];
                }
            }];
            return;
        }
        return;
    }

    TailscalePeer *peer = state.peers[indexPath.row];
    if (!peer.online || peer.ip.length == 0 || _selectingPeer) {
        return;
    }
    _selectingPeer = YES;
    __weak typeof(self) weakSelf = self;
    NSInteger basePort = [peer resolvedBasePortWithFallback:TailscaleDefaultBasePort];
    [SLNetworkRouter.sharedRouter selectTargetForHostUUID:peer.uniqueId.length > 0 ? peer.uniqueId : nil
                                               providerId:@"tailscale"
                                                 targetIP:peer.ip
                                                 basePort:basePort
                                               completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable error) {
        TailscaleViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        strongSelf->_selectingPeer = NO;
        if (error != nil || loopbackAddress.length == 0) {
            [strongSelf presentError:error.localizedDescription ?: TSLocalized(@"tailscale.status.error")];
            return;
        }
        void (^handler)(TailscalePeer *, NSString *) = strongSelf.onSelectPeer;
        [strongSelf dismissViewControllerAnimated:YES completion:^{
            if (handler != nil) {
                handler(peer, loopbackAddress);
            }
        }];
    }];
}

@end
