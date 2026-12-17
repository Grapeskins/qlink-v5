#import "SLAppSettingsViewController.h"
#import "SLDiagnosticsLog.h"
#import "SLLanguageManager.h"

static NSString *ASLocalized(NSString *key) {
    return NSLocalizedStringFromTable(key, @"Devices", nil);
}

typedef NS_ENUM(NSInteger, SLAppSettingsSection) {
    SLAppSettingsSectionLanguage = 0,
    SLAppSettingsSectionDiagnostics = 1,
    SLAppSettingsSectionAbout = 2,
};

typedef NS_ENUM(NSInteger, SLAppSettingsDiagnosticsRow) {
    SLAppSettingsDiagnosticsRowExportLogs = 0,
};

typedef NS_ENUM(NSInteger, SLAppSettingsAboutRow) {
    SLAppSettingsAboutRowApp = 0,
    SLAppSettingsAboutRowVersion = 1,
    SLAppSettingsAboutRowCommit = 2,
};

@implementation SLAppSettingsViewController {
    NSString *_copiedFeedbackText;
    NSUInteger _copiedFeedbackGeneration;
    BOOL _isExportingLogs;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.accessibilityIdentifier = @"app-settings";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:ASLocalized(@"done")
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(closeSheet)];
    self.navigationItem.rightBarButtonItem.accessibilityIdentifier = @"app-settings-done";
    [self updateLocalizedChrome];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleLanguageDidChange)
                                               name:SLLanguageDidChangeNotification
                                             object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)closeSheet {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)updateLocalizedChrome {
    self.title = ASLocalized(@"app_settings.title");
    self.navigationItem.rightBarButtonItem.title = ASLocalized(@"done");
}

- (void)handleLanguageDidChange {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleLanguageDidChange];
        });
        return;
    }
    _copiedFeedbackText = nil;
    _copiedFeedbackGeneration++;
    [self updateLocalizedChrome];
    [self.tableView reloadData];
}

- (void)copyBuildInfo {
    NSString *summary = [SLLanguageManager copyableBuildSummary];
    UIPasteboard.generalPasteboard.string = summary;

    UINotificationFeedbackGenerator *haptic = [[UINotificationFeedbackGenerator alloc] init];
    [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];

    _copiedFeedbackGeneration++;
    NSUInteger generation = _copiedFeedbackGeneration;
    _copiedFeedbackText = [NSString stringWithFormat:ASLocalized(@"app_settings.about.copied"), summary];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:SLAppSettingsSectionAbout]
                  withRowAnimation:UITableViewRowAnimationFade];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SLAppSettingsViewController *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_copiedFeedbackGeneration != generation) {
            return;
        }
        strongSelf->_copiedFeedbackText = nil;
        [strongSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:SLAppSettingsSectionAbout]
                            withRowAnimation:UITableViewRowAnimationFade];
    });
}

- (void)exportDiagnosticLogsFromIndexPath:(NSIndexPath *)indexPath {
    if (_isExportingLogs) {
        return;
    }
    _isExportingLogs = YES;
    [self.tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];

    __weak typeof(self) weakSelf = self;
    [SLDiagnosticsLog exportRedactedLogFileWithCompletion:^(NSURL * _Nullable fileURL, NSError * _Nullable error) {
        SLAppSettingsViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        strongSelf->_isExportingLogs = NO;
        if (strongSelf.isViewLoaded &&
            indexPath.section < strongSelf.tableView.numberOfSections &&
            indexPath.row < [strongSelf.tableView numberOfRowsInSection:indexPath.section]) {
            [strongSelf.tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        }

        if (strongSelf.viewIfLoaded.window == nil ||
            strongSelf.isBeingDismissed ||
            strongSelf.navigationController.isBeingDismissed ||
            strongSelf.presentedViewController != nil) {
            return;
        }

        if (error != nil || fileURL == nil) {
            NSString *message = error.localizedDescription.length > 0
                ? error.localizedDescription
                : ASLocalized(@"app_settings.diagnostics.export_failed.message");
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:ASLocalized(@"app_settings.diagnostics.export_failed.title")
                                                                           message:message
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:ASLocalized(@"ok")
                                                      style:UIAlertActionStyleDefault
                                                    handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }

        UIActivityViewController *activityVC = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL]
                                                                                 applicationActivities:nil];
        UIPopoverPresentationController *popover = activityVC.popoverPresentationController;
        if (popover != nil) {
            UITableViewCell *anchorCell = [strongSelf.tableView cellForRowAtIndexPath:indexPath];
            if (anchorCell != nil && anchorCell.window != nil) {
                popover.sourceView = anchorCell;
                popover.sourceRect = anchorCell.bounds;
            } else {
                popover.sourceView = strongSelf.view;
                popover.sourceRect = CGRectMake(CGRectGetMidX(strongSelf.view.bounds),
                                                CGRectGetMidY(strongSelf.view.bounds),
                                                1.0,
                                                1.0);
            }
            popover.permittedArrowDirections = UIPopoverArrowDirectionAny;
        }
        [strongSelf presentViewController:activityVC animated:YES completion:nil];
    }];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch ((SLAppSettingsSection)section) {
        case SLAppSettingsSectionLanguage:
            return ASLocalized(@"app_settings.section.language");
        case SLAppSettingsSectionDiagnostics:
            return ASLocalized(@"app_settings.section.diagnostics");
        case SLAppSettingsSectionAbout:
            return ASLocalized(@"app_settings.section.about");
    }
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch ((SLAppSettingsSection)section) {
        case SLAppSettingsSectionLanguage:
            return ASLocalized(@"app_settings.language.footer");
        case SLAppSettingsSectionDiagnostics:
            return ASLocalized(@"app_settings.diagnostics.footer");
        case SLAppSettingsSectionAbout:
            return _copiedFeedbackText ?: ASLocalized(@"app_settings.about.footer");
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch ((SLAppSettingsSection)section) {
        case SLAppSettingsSectionLanguage:
            return 3;
        case SLAppSettingsSectionDiagnostics:
            return 1;
        case SLAppSettingsSectionAbout:
            return 3;
    }
    return 0;
}

- (SLLanguageOption)languageOptionForRow:(NSInteger)row {
    switch (row) {
        case 1:
            return SLLanguageOptionZhHans;
        case 2:
            return SLLanguageOptionEnglish;
        case 0:
        default:
            return SLLanguageOptionSystem;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == SLAppSettingsSectionLanguage) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        SLLanguageOption rowOption = [self languageOptionForRow:indexPath.row];
        SLLanguageOption activeOption = SLLanguageManager.sharedManager.selectedLanguageOption;
        switch (rowOption) {
            case SLLanguageOptionSystem:
                cell.textLabel.text = ASLocalized(@"app_settings.language.system");
                cell.accessibilityIdentifier = @"app-settings-lang-system";
                break;
            case SLLanguageOptionZhHans:
                cell.textLabel.text = ASLocalized(@"app_settings.language.zh_hans");
                cell.accessibilityIdentifier = @"app-settings-lang-zh-Hans";
                break;
            case SLLanguageOptionEnglish:
                cell.textLabel.text = ASLocalized(@"app_settings.language.en");
                cell.accessibilityIdentifier = @"app-settings-lang-en";
                break;
        }
        cell.accessoryType = (rowOption == activeOption) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        return cell;
    }

    if (indexPath.section == SLAppSettingsSectionDiagnostics) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.imageView.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
        cell.textLabel.text = ASLocalized(@"app_settings.diagnostics.export_logs");
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.numberOfLines = 0;
        cell.accessibilityIdentifier = @"app-settings-export-logs";

        if (_isExportingLogs) {
            cell.detailTextLabel.text = ASLocalized(@"app_settings.diagnostics.export_logs.exporting");
            UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            [spinner startAnimating];
            cell.accessoryView = spinner;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else {
            cell.detailTextLabel.text = ASLocalized(@"app_settings.diagnostics.export_logs.subtitle");
            cell.accessoryView = nil;
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
        return cell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    switch ((SLAppSettingsAboutRow)indexPath.row) {
        case SLAppSettingsAboutRowApp:
            cell.textLabel.text = ASLocalized(@"app_settings.about.app");
            cell.detailTextLabel.text = @"SideLantern";
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.accessibilityIdentifier = @"app-settings-about-app";
            break;
        case SLAppSettingsAboutRowVersion:
            cell.textLabel.text = ASLocalized(@"app_settings.about.version");
            cell.detailTextLabel.text = [SLLanguageManager appVersionDisplayString];
            cell.accessibilityIdentifier = @"app-settings-about-version";
            break;
        case SLAppSettingsAboutRowCommit: {
            cell.textLabel.text = ASLocalized(@"app_settings.about.commit");
            cell.detailTextLabel.text = [SLLanguageManager gitCommitDisplayString];
            UIFont *baseMono = [UIFont monospacedSystemFontOfSize:15.0 weight:UIFontWeightRegular];
            cell.detailTextLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:baseMono];
            cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
            cell.accessibilityIdentifier = @"app-settings-about-commit";
            break;
        }
    }
    return cell;
}

#pragma mark - UITableViewDelegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == SLAppSettingsSectionLanguage) {
        SLLanguageOption chosen = [self languageOptionForRow:indexPath.row];
        [SLLanguageManager.sharedManager setSelectedLanguageOption:chosen];
        [self updateLocalizedChrome];
        [self.tableView reloadData];
        return;
    }

    if (indexPath.section == SLAppSettingsSectionDiagnostics) {
        if (indexPath.row == SLAppSettingsDiagnosticsRowExportLogs) {
            [self exportDiagnosticLogsFromIndexPath:indexPath];
        }
        return;
    }

    if (indexPath.section == SLAppSettingsSectionAbout) {
        if (indexPath.row == SLAppSettingsAboutRowVersion || indexPath.row == SLAppSettingsAboutRowCommit) {
            [self copyBuildInfo];
        }
    }
}

@end
