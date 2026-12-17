#import "SLEasyTierViewController.h"
#import "SLEasyTierManager.h"
#import "SLNetworkRouter.h"

static NSString *ETLocalized(NSString *key) {
    return NSLocalizedStringFromTable(key, @"Devices", nil);
}

static NSString * _Nullable EasyTierConnectionModeText(NSString *mode, NSString *directIpFamily, NSString *relay, NSInteger rttMs) {
    NSString *base = nil;
    if ([mode isEqualToString:@"direct"]) {
        if (directIpFamily.length > 0) {
            base = [NSString stringWithFormat:ETLocalized(@"easytier.mode.direct_family"), directIpFamily.uppercaseString];
        } else {
            base = ETLocalized(@"easytier.mode.direct");
        }
    } else if ([mode isEqualToString:@"relay"]) {
        if (relay.length > 0) {
            base = [NSString stringWithFormat:ETLocalized(@"easytier.mode.relay_node"), relay];
        } else {
            base = ETLocalized(@"easytier.mode.relay");
        }
    }
    if (base == nil) {
        return nil;
    }
    if (rttMs > 0) {
        return [NSString stringWithFormat:@"%@ · %ld ms", base, (long)rttMs];
    }
    return base;
}

static UIColor *EasyTierConnectionModeColor(NSString *mode) {
    if ([mode isEqualToString:@"direct"]) {
        return UIColor.systemGreenColor;
    }
    if ([mode isEqualToString:@"relay"]) {
        return UIColor.systemOrangeColor;
    }
    return UIColor.secondaryLabelColor;
}

typedef NS_ENUM(NSInteger, EasyTierSection) {
    EasyTierSectionStatus = 0,
    EasyTierSectionSetup = 1,
    EasyTierSectionPeers = 2,
};

@implementation SLEasyTierViewController {
    SLEasyTierState *_displayState;
    BOOL _selectingPeer;
    NSTimer *_refreshTimer;
}

- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _displayState = [SLEasyTierState stoppedState];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ETLocalized(@"easytier.title");
    self.view.accessibilityIdentifier = @"easytier-remote-access";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                           target:self
                                                                                           action:@selector(closeSheet)];
    _displayState = SLEasyTierManager.sharedManager.state ?: [SLEasyTierState stoppedState];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleStateUpdate)
                                               name:SLEasyTierManagerDidUpdateStateNotification
                                             object:nil];
    SLEasyTierManager *manager = SLEasyTierManager.sharedManager;
    if (manager.enabled && _displayState.isConnected) {
        [manager refreshPeersWithCompletion:nil];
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
        SLEasyTierManager *manager = SLEasyTierManager.sharedManager;
        if (manager.enabled && manager.state.isConnected) {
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
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleStateUpdate];
        });
        return;
    }
    _displayState = SLEasyTierManager.sharedManager.state ?: [SLEasyTierState stoppedState];
    [self.tableView reloadData];
}

- (void)presentAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"done") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentError:(NSString *)message {
    [self presentAlertWithTitle:ETLocalized(@"easytier.title") message:message];
}

#pragma mark - Actions

- (void)toggleEnabled:(UISwitch *)sender {
    BOOL enable = sender.isOn;
    SLEasyTierManager *manager = SLEasyTierManager.sharedManager;
    if (enable && manager.customPeers.count == 0) {
        [sender setOn:NO animated:YES];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:ETLocalized(@"easytier.node_required.title")
                                                                       message:ETLocalized(@"easytier.error.no_peers")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"easytier.paste_invite")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [weakSelf handlePasteInviteAction];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"easytier.edit_nodes")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [weakSelf presentEditNodesDialog];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    __weak typeof(self) weakSelf = self;
    [manager setEnabled:enable completion:^(NSError * _Nullable error) {
        SLEasyTierViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (error != nil) {
            [strongSelf presentError:error.localizedDescription];
        }
        [strongSelf handleStateUpdate];
    }];
}

- (void)handlePasteInviteAction {
    NSString *clipboard = [UIPasteboard.generalPasteboard.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([clipboard hasPrefix:SLEasyTierInviteTokenPrefix]) {
        NSError *decodeErr = nil;
        SLEasyTierInvitePayload *preview = SLEasyTierDecodeInviteToken(clipboard, &decodeErr);
        if (preview != nil) {
            [self importTokenString:clipboard];
            return;
        }
    }
    [self presentPasteInviteDialogWithInitialText:[clipboard hasPrefix:SLEasyTierInviteTokenPrefix] ? clipboard : @""];
}

- (void)presentPasteInviteDialogWithInitialText:(NSString *)initialText {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:ETLocalized(@"easytier.paste_invite")
                                                                   message:ETLocalized(@"easytier.paste_invite.message")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.placeholder = @"sl-et://v1/...";
        textField.text = initialText;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"easytier.import_and_connect")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *token = alert.textFields.firstObject.text ?: @"";
        [weakSelf importTokenString:token];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)importTokenString:(NSString *)token {
    NSError *validationError = nil;
    __weak typeof(self) weakSelf = self;
    BOOL ok = [SLEasyTierManager.sharedManager importInviteToken:token
                                                           error:&validationError
                                                      completion:^(NSError * _Nullable startError) {
        SLEasyTierViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (startError != nil) {
            [strongSelf presentError:startError.localizedDescription];
        }
        [strongSelf handleStateUpdate];
    }];
    if (!ok) {
        [self presentError:validationError.localizedDescription ?: ETLocalized(@"easytier.status.error")];
    } else {
        [self handleStateUpdate];
    }
}

- (void)presentEditNodesDialog {
    NSArray<NSString *> *currentPeers = SLEasyTierManager.sharedManager.customPeers;
    NSString *initial = [currentPeers componentsJoinedByString:@", "];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:ETLocalized(@"easytier.edit_nodes")
                                                                   message:ETLocalized(@"easytier.edit_nodes.message")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.placeholder = @"tcp://node.example.com:11010";
        textField.text = initial;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.keyboardType = UIKeyboardTypeURL;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"ok")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        SLEasyTierViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        NSString *rawText = alert.textFields.firstObject.text ?: @"";
        NSError *parseErr = nil;
        NSArray<NSString *> *parsed = SLEasyTierParsePeersText(rawText, &parseErr);
        if (parsed == nil) {
            [strongSelf presentError:parseErr.localizedDescription ?: ETLocalized(@"easytier.status.error")];
            return;
        }
        NSError *saveErr = nil;
        if (![SLEasyTierManager.sharedManager setCustomPeers:parsed error:&saveErr]) {
            [strongSelf presentError:saveErr.localizedDescription ?: ETLocalized(@"easytier.status.error")];
            return;
        }
        [strongSelf handleStateUpdate];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)handleCopyInviteToken {
    NSError *err = nil;
    NSString *token = [SLEasyTierManager.sharedManager exportInviteTokenWithError:&err];
    if (token.length == 0) {
        [self presentError:err.localizedDescription ?: ETLocalized(@"easytier.error.no_peers_for_invite")];
        return;
    }
    UIPasteboard.generalPasteboard.string = token;
    [self presentAlertWithTitle:ETLocalized(@"easytier.copy_invite")
                        message:ETLocalized(@"easytier.copy_invite.copied")];
}

- (void)handleRegenerateCredentials {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:ETLocalized(@"easytier.regenerate_credentials")
                                                                   message:ETLocalized(@"easytier.regenerate_credentials.confirm")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:ETLocalized(@"easytier.regenerate_credentials")
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [SLEasyTierManager.sharedManager regenerateCredentialsWithCompletion:^(NSError * _Nullable error) {
            SLEasyTierViewController *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (error != nil) {
                [strongSelf presentError:error.localizedDescription];
            }
            [strongSelf handleStateUpdate];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Status Helpers

- (NSString *)statusDisplayTextForState:(SLEasyTierState *)state {
    if (state.isConnected) {
        return [NSString stringWithFormat:ETLocalized(@"easytier.status.connected_ip"), state.ip];
    }
    switch (state.phase) {
        case SLEasyTierPhaseStopped:
            return ETLocalized(@"easytier.status.stopped");
        case SLEasyTierPhaseStarting:
            return ETLocalized(@"easytier.status.starting");
        case SLEasyTierPhaseReconnecting:
            return ETLocalized(@"easytier.status.reconnecting");
        case SLEasyTierPhaseRunning:
            // Strict signaling gate: never display green connected text unless state.isConnected.
            return ETLocalized(@"easytier.status.starting");
        case SLEasyTierPhaseError:
            return ETLocalized(@"easytier.status.error");
    }
}

- (UIColor *)statusDisplayColorForState:(SLEasyTierState *)state {
    if (state.isConnected) {
        return UIColor.systemGreenColor;
    }
    switch (state.phase) {
        case SLEasyTierPhaseStarting:
        case SLEasyTierPhaseReconnecting:
        case SLEasyTierPhaseRunning:
            return UIColor.systemOrangeColor;
        case SLEasyTierPhaseError:
            return UIColor.systemRedColor;
        case SLEasyTierPhaseStopped:
            return UIColor.secondaryLabelColor;
    }
}

- (BOOL)showsConnectionModeRowForState:(SLEasyTierState *)state {
    return state.isConnected &&
           EasyTierConnectionModeText(state.connectionMode, state.directIpFamily, state.relay, 0) != nil;
}

- (BOOL)showsErrorRowForState:(SLEasyTierState *)state {
    return state.error.length > 0;
}

- (NSUInteger)onlinePeerCountForState:(SLEasyTierState *)state {
    NSUInteger count = 0;
    for (SLEasyTierPeer *peer in state.peers) {
        if (peer.online) {
            count++;
        }
    }
    return count;
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    SLEasyTierState *state = _displayState ?: [SLEasyTierState stoppedState];
    return state.isConnected ? 3 : 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == EasyTierSectionStatus) {
        return ETLocalized(@"easytier.section.connection");
    }
    if (section == EasyTierSectionSetup) {
        return ETLocalized(@"easytier.section.setup");
    }
    SLEasyTierState *state = _displayState ?: [SLEasyTierState stoppedState];
    NSUInteger onlineCount = [self onlinePeerCountForState:state];
    return [NSString stringWithFormat:ETLocalized(@"easytier.section.peers_count"), (unsigned long)onlineCount];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == EasyTierSectionStatus) {
        return ETLocalized(@"easytier.footer.description");
    }
    if (section == EasyTierSectionSetup) {
        return ETLocalized(@"easytier.footer.setup");
    }
    SLEasyTierState *state = _displayState ?: [SLEasyTierState stoppedState];
    if (state.peers.count == 0) {
        return ETLocalized(@"easytier.peers.empty");
    }
    return ETLocalized(@"easytier.footer.peers");
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    SLEasyTierManager *manager = SLEasyTierManager.sharedManager;
    SLEasyTierState *state = _displayState ?: [SLEasyTierState stoppedState];
    if (section == EasyTierSectionStatus) {
        if (!manager.isAvailable) {
            return 1;
        }
        NSInteger rows = 2; // Toggle + Status
        if ([self showsConnectionModeRowForState:state]) {
            rows++;
        }
        if ([self showsErrorRowForState:state]) {
            rows++;
        }
        return rows;
    }
    if (section == EasyTierSectionSetup) {
        return 4; // Hero Paste Invite Token, Node Addresses, Copy Invite Token, Regenerate Credentials
    }
    return 1 + (NSInteger)state.peers.count; // Refresh row + peers
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    SLEasyTierManager *manager = SLEasyTierManager.sharedManager;
    SLEasyTierState *state = _displayState ?: [SLEasyTierState stoppedState];

    if (indexPath.section == EasyTierSectionStatus) {
        if (!manager.isAvailable) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.textLabel.text = ETLocalized(@"easytier.unavailable");
            cell.textLabel.numberOfLines = 0;
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = ETLocalized(@"easytier.enable");
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = manager.enabled;
            [toggle addTarget:self action:@selector(toggleEnabled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        if (indexPath.row == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            cell.textLabel.text = ETLocalized(@"tailscale.status");
            cell.detailTextLabel.text = [self statusDisplayTextForState:state];
            cell.detailTextLabel.textColor = [self statusDisplayColorForState:state];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        BOOL hasPathRow = [self showsConnectionModeRowForState:state];
        if (hasPathRow && indexPath.row == 2) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            cell.textLabel.text = ETLocalized(@"tailscale.connection_mode");
            cell.detailTextLabel.text = EasyTierConnectionModeText(state.connectionMode, state.directIpFamily, state.relay, 0);
            cell.detailTextLabel.textColor = EasyTierConnectionModeColor(state.connectionMode);
            cell.detailTextLabel.font = [UIFont systemFontOfSize:cell.detailTextLabel.font.pointSize weight:UIFontWeightSemibold];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.textLabel.text = state.error;
        cell.textLabel.numberOfLines = 0;
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.imageView.image = [UIImage systemImageNamed:@"exclamationmark.triangle.fill"];
        cell.imageView.tintColor = UIColor.systemRedColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    if (indexPath.section == EasyTierSectionSetup) {
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.textLabel.text = ETLocalized(@"easytier.paste_invite");
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.textLabel.font = [UIFont systemFontOfSize:cell.textLabel.font.pointSize weight:UIFontWeightSemibold];
            cell.detailTextLabel.text = ETLocalized(@"easytier.paste_invite.subtitle");
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            cell.imageView.image = [UIImage systemImageNamed:@"doc.on.clipboard.fill"];
            cell.imageView.tintColor = UIColor.systemBlueColor;
            return cell;
        }
        if (indexPath.row == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.textLabel.text = ETLocalized(@"easytier.nodes");
            NSArray<NSString *> *peers = manager.customPeers;
            if (peers.count == 0) {
                cell.detailTextLabel.text = ETLocalized(@"easytier.nodes.none");
                cell.detailTextLabel.textColor = UIColor.systemOrangeColor;
            } else if (peers.count == 1) {
                cell.detailTextLabel.text = peers.firstObject;
                cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            } else {
                cell.detailTextLabel.text = [NSString stringWithFormat:ETLocalized(@"easytier.nodes.multiple"),
                                             peers.firstObject, (unsigned long)(peers.count - 1)];
                cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            }
            cell.imageView.image = [UIImage systemImageNamed:@"server.rack"];
            cell.imageView.tintColor = UIColor.secondaryLabelColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        if (indexPath.row == 2) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = ETLocalized(@"easytier.copy_invite");
            cell.textLabel.textColor = manager.customPeers.count > 0 ? UIColor.systemBlueColor : UIColor.tertiaryLabelColor;
            cell.imageView.image = [UIImage systemImageNamed:@"doc.on.doc"];
            cell.imageView.tintColor = manager.customPeers.count > 0 ? UIColor.systemBlueColor : UIColor.tertiaryLabelColor;
            return cell;
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.textLabel.text = ETLocalized(@"easytier.regenerate_credentials");
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.detailTextLabel.text = manager.networkName;
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.imageView.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
        cell.imageView.tintColor = UIColor.systemRedColor;
        return cell;
    }

    // Section 2: Peers (row 0 = Refresh, rows 1..N = peers)
    if (indexPath.row == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = ETLocalized(@"tailscale.refresh_peers");
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.imageView.image = [UIImage systemImageNamed:@"arrow.clockwise"];
        cell.imageView.tintColor = UIColor.systemBlueColor;
        return cell;
    }

    NSInteger peerIndex = indexPath.row - 1;
    if (peerIndex < 0 || (NSUInteger)peerIndex >= state.peers.count) {
        return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    }
    SLEasyTierPeer *peer = state.peers[(NSUInteger)peerIndex];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = peer.displayName;
    cell.textLabel.textColor = peer.online ? UIColor.labelColor : UIColor.secondaryLabelColor;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (peer.isSideLantern) {
        [parts addObject:ETLocalized(@"tailscale.peer.sidelantern")];
    }
    if (peer.ip.length > 0) {
        [parts addObject:peer.ip];
    }
    [parts addObject:ETLocalized(peer.online ? @"online" : @"offline")];

    UIColor *baseDetailColor = peer.online ? UIColor.secondaryLabelColor : UIColor.tertiaryLabelColor;
    NSString *modeLabel = peer.online ? EasyTierConnectionModeText(peer.connectionMode, peer.directIpFamily, peer.relay, peer.rttMs) : nil;
    if (modeLabel != nil) {
        NSMutableAttributedString *detail = [[NSMutableAttributedString alloc] initWithString:[parts componentsJoinedByString:@" · "]
                                                                                   attributes:@{NSForegroundColorAttributeName: baseDetailColor}];
        [detail appendAttributedString:[[NSAttributedString alloc] initWithString:@" · "
                                                                       attributes:@{NSForegroundColorAttributeName: baseDetailColor}]];
        UIFont *badgeFont = [UIFont systemFontOfSize:cell.detailTextLabel.font.pointSize weight:UIFontWeightSemibold];
        [detail appendAttributedString:[[NSAttributedString alloc] initWithString:modeLabel
                                                                       attributes:@{
            NSForegroundColorAttributeName: EasyTierConnectionModeColor(peer.connectionMode),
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
    if (indexPath.section == EasyTierSectionSetup) {
        if (indexPath.row == 0) {
            [self handlePasteInviteAction];
        } else if (indexPath.row == 1) {
            [self presentEditNodesDialog];
        } else if (indexPath.row == 2) {
            [self handleCopyInviteToken];
        } else if (indexPath.row == 3) {
            [self handleRegenerateCredentials];
        }
        return;
    }

    if (indexPath.section == EasyTierSectionPeers) {
        SLEasyTierManager *manager = SLEasyTierManager.sharedManager;
        if (indexPath.row == 0) {
            [manager refreshPeersWithCompletion:nil];
            return;
        }
        NSArray<SLEasyTierPeer *> *peers = _displayState.peers;
        NSInteger peerIndex = indexPath.row - 1;
        if (peerIndex < 0 || (NSUInteger)peerIndex >= peers.count) {
            return;
        }
        SLEasyTierPeer *peer = peers[(NSUInteger)peerIndex];
        if (!peer.online || peer.ip.length == 0 || _selectingPeer) {
            return;
        }
        _selectingPeer = YES;
        __weak typeof(self) weakSelf = self;
        NSInteger basePort = [peer resolvedBasePortWithFallback:SLEasyTierDefaultBasePort];
        [SLNetworkRouter.sharedRouter selectTargetForHostUUID:peer.uniqueId.length > 0 ? peer.uniqueId : nil
                                                   providerId:SLEasyTierProviderId
                                                     targetIP:peer.ip
                                                     basePort:basePort
                                                   completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable error) {
            SLEasyTierViewController *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf->_selectingPeer = NO;
            if (error != nil || loopbackAddress.length == 0) {
                [strongSelf presentError:error.localizedDescription ?: ETLocalized(@"easytier.status.error")];
                return;
            }
            void (^handler)(SLEasyTierPeer *, NSString *) = strongSelf.onSelectPeer;
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (handler != nil) {
                    handler(peer, loopbackAddress);
                }
            }];
        }];
    }
}

@end
