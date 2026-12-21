//
//  SettingsViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/27/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "SettingsViewController.h"
#import "TemporarySettings.h"
#import "DataManager.h"
#import "SWRevealViewController.h"
#import "SettingsChoiceView.h"
#import "SLClipboardSyncManager.h"

#import <VideoToolbox/VideoToolbox.h>
#import <AVFoundation/AVFoundation.h>
#if !TARGET_OS_TV
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#endif

@implementation SettingsViewController {
    NSInteger _bitrate;
    NSInteger _remoteBitrate;
    NSInteger _confirmedBitrate;
    NSInteger _confirmedRemoteBitrate;
    UILabel *_remoteBitrateLabel;
    UISlider *_remoteBitrateSlider;
    BOOL _activeBitrateDirty;
    NSInteger _lastSelectedResolutionIndex;
    NSMapTable<UIView *, NSNumber *> *_originalSettingsY;
    NSMutableArray<SettingsChoiceView *> *_settingsChoices;
    NSLayoutConstraint *_settingsLeading;
    NSLayoutConstraint *_settingsTrailing;
    NSLayoutConstraint *_settingsWidth;
    NSLayoutConstraint *_settingsTop;
    NSLayoutConstraint *_settingsBottom;
    BOOL _editingCustomResolution;
    BOOL _pendingResolutionCommit;
    BOOL _pendingFrameRateCommit;
    CGSize _resolutionTable[7];
    BOOL _manualVideoAvailable;
    BOOL _manualVideoUpdating;
    BOOL _manualVideoIsError;
    ManualVideoSettings *_manualVideoSettings;
    NSString *_manualVideoMessage;
    UILabel *_manualVideoNotice;
    NSMutableDictionary<NSString *, UILabel *> *_effectLabels;
    UIStackView *_settingRows;
    NSMutableArray<UIStackView *> *_allSettingRows;
    NSMapTable<UIStackView *, UIControl *> *_rowControls;
    NSArray<UIStackView *> *_visibleSettingRows;
    UISwitch *_clipboardSyncSwitch;
    UIButton *_sendClipboardButton;
#if !TARGET_OS_TV
    UIControl *_sendClipboardPasteControl;
#endif
    UILabel *_clipboardStatusLabel;
    NSString *_clipboardStatusMessage;
    BOOL _clipboardStatusIsError;
    NSUInteger _clipboardFeedbackGeneration;
    UISegmentedControl *_micModeSelector;
    UISwitch *_keepBluetoothA2DPSwitch;
    UIButton *_micToggleButton;
    UILabel *_micBadgeLabel;
    UILabel *_micStatusLabel;
    UIView *_micCardView;
}

@dynamic overrideUserInterfaceStyle;

static const int bitrateTable[] = {
    500,
    1000,
    1500,
    2000,
    2500,
    3000,
    4000,
    5000,
    6000,
    7000,
    8000,
    9000,
    10000,
    12000,
    15000,
    18000,
    20000,
    30000,
    40000,
    50000,
    60000,
    70000,
    80000,
    100000,
    120000,
    150000,
};

static const int RESOLUTION_TABLE_SIZE = 7;
static const int RESOLUTION_TABLE_CUSTOM_INDEX = RESOLUTION_TABLE_SIZE - 1;

static NSInteger BitrateForSliderValue(float value) {
    NSInteger count = (NSInteger)(sizeof(bitrateTable) / sizeof(*bitrateTable));
    NSInteger index = MAX(0, MIN(count - 1, lroundf(value)));
    return bitrateTable[index];
}

static UIColor *SettingsPineAccentColor(void) {
    return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traits) {
        if (traits.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithRed:155.0 / 255.0 green:213.0 / 255.0 blue:173.0 / 255.0 alpha:1.0];
        }
        return [UIColor colorWithRed:32.0 / 255.0 green:98.0 / 255.0 blue:71.0 / 255.0 alpha:1.0];
    }];
}

/**
 * @brief Build a horizontal settings header row pairing a wrappable label with a fixed-width UISwitch.
 */
static UIStackView *CreateSettingsSwitchHeader(UILabel *label, UISwitch *toggle) {
    label.numberOfLines = 0;
    [label setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [toggle setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [toggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, toggle]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    return row;
}

/**
 * @brief Build a secondary footnote label beneath a settings row.
 */
static UILabel *CreateSettingsDetailLabel(NSString *text) {
    UILabel *detail = [[UILabel alloc] init];
    detail.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    detail.adjustsFontForContentSizeCategory = YES;
    detail.numberOfLines = 0;
    detail.textColor = UIColor.secondaryLabelColor;
    detail.text = text;
    return detail;
}

-(int)getSliderValueForBitrate:(NSInteger)bitrate {
    int i;

    for (i = 0; i < (sizeof(bitrateTable) / sizeof(*bitrateTable)); i++) {
        if (bitrate <= bitrateTable[i]) {
            return i;
        }
    }

    // Return the last entry in the table
    return i - 1;
}

- (NSInteger)activeBitrate {
    return (self.streaming && self.remoteRoute) ? _remoteBitrate : _bitrate;
}

- (void)setActiveBitrate:(NSInteger)bitrate {
    if (self.streaming && self.remoteRoute) {
        _remoteBitrate = bitrate;
    } else {
        _bitrate = bitrate;
    }
}

- (NSInteger)confirmedActiveBitrate {
    return (self.streaming && self.remoteRoute) ? _confirmedRemoteBitrate : _confirmedBitrate;
}

- (void)setConfirmedActiveBitrate:(NSInteger)bitrate {
    if (self.streaming && self.remoteRoute) {
        _confirmedRemoteBitrate = bitrate;
    } else {
        _confirmedBitrate = bitrate;
    }
}

- (void)setRemoteRoute:(BOOL)remoteRoute {
    if (_remoteRoute == remoteRoute) return;
    _remoteRoute = remoteRoute;
    if (self.isViewLoaded && self.streaming) {
        [self.bitrateSlider setValue:[self getSliderValueForBitrate:[self activeBitrate]] animated:NO];
        [self updateBitrateText];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIEdgeInsets safe = self.view.safeAreaInsets;
    if (self.usesFullBounds) safe = UIEdgeInsetsZero;
    CGFloat left = 16 + safe.left;
    CGFloat right = 16 + safe.right;
    CGFloat availableWidth = MAX(0, self.view.bounds.size.width - left - right);
    CGFloat targetWidth = self.streaming ? availableWidth : MIN(640.0, availableWidth);
    CGFloat extra = MAX(0, (availableWidth - targetWidth) / 2.0);
    _settingsLeading.constant = left + extra;
    _settingsTrailing.constant = -(right + extra);
    _settingsWidth.constant = -(left + right + extra * 2.0);
    _settingsTop.constant = 20 + safe.top;
    _settingsBottom.constant = -(20 + safe.bottom);
    self.scrollView.scrollIndicatorInsets = UIEdgeInsetsMake(safe.top, safe.left, safe.bottom, safe.right);
    [self refreshSettingsChoices];
}

- (void)setUsesFullBounds:(BOOL)usesFullBounds {
    if (_usesFullBounds == usesFullBounds) return;
    _usesFullBounds = usesFullBounds;
    [self.viewIfLoaded setNeedsLayout];
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self.view setNeedsLayout];
}

- (BOOL)isCustomResolution:(CGSize)res {
    if (res.width == 0 && res.height == 0) {
        return NO;
    }

    for (int i = 0; i < RESOLUTION_TABLE_CUSTOM_INDEX; i++) {
        if (res.width == _resolutionTable[i].width && res.height == _resolutionTable[i].height) {
            return NO;
        }
    }

    return YES;
}

- (NSInteger)maxSupportedResolutionDimension {
    if (@available(iOS 11.0, tvOS 11.0, *)) {
        if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
            return 7680;
        }
    }
    return 4096;
}

- (UIWindow *)resolveActiveWindow {
    UIWindow *window = self.viewIfLoaded.window ?: self.parentViewController.viewIfLoaded.window;
    if (window != nil) {
        return window;
    }
    window = ((AppDelegate *)UIApplication.sharedApplication.delegate).window;
    if (window != nil) {
        return window;
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (scene.activationState != UISceneActivationStateForegroundActive) {
            continue;
        }
        for (UIWindow *candidate in windowScene.windows) {
            if (candidate.isKeyWindow) {
                return candidate;
            }
        }
        if (windowScene.windows.firstObject != nil) {
            return windowScene.windows.firstObject;
        }
    }
    return nil;
}

- (void)refreshDynamicResolutionEntries {
    UIWindow *window = [self resolveActiveWindow];
    UIScreen *screen = window.windowScene.screen ?: window.screen ?: UIScreen.mainScreen;
    CGFloat screenScale = screen.scale > 0 ? screen.scale : 1.0;
    CGSize windowSize = (window != nil && window.bounds.size.width > 0 && window.bounds.size.height > 0)
        ? window.bounds.size
        : screen.bounds.size;
    UIEdgeInsets insets = window != nil ? window.safeAreaInsets : UIEdgeInsetsZero;
    NSInteger maxDim = [self maxSupportedResolutionDimension];
    BOOL forceLandscape = !self.streaming || !(_manualVideoSettings && _manualVideoSettings.height > _manualVideoSettings.width);

    NSInteger fullW = 0, fullH = 0;
    if (!ManualVideoNormalizeResolution(windowSize.width * screenScale,
                                        windowSize.height * screenScale,
                                        256,
                                        maxDim,
                                        forceLandscape,
                                        &fullW,
                                        &fullH)) {
        fullW = 1280;
        fullH = 720;
    }

    NSInteger safeW = 0, safeH = 0;
    if (!ManualVideoSafeAreaResolution(windowSize.width,
                                       windowSize.height,
                                       insets.left,
                                       insets.right,
                                       insets.top,
                                       insets.bottom,
                                       screenScale,
                                       maxDim,
                                       forceLandscape,
                                       &safeW,
                                       &safeH)) {
        safeW = fullW;
        safeH = fullH;
    }

    _resolutionTable[0] = CGSizeMake(640, 360);
    _resolutionTable[1] = CGSizeMake(1280, 720);
    _resolutionTable[2] = CGSizeMake(1920, 1080);
    _resolutionTable[3] = CGSizeMake(3840, 2160);
    _resolutionTable[4] = CGSizeMake(safeW, safeH);
    _resolutionTable[5] = CGSizeMake(fullW, fullH);
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = NSLocalizedStringFromTable(@"settings.title", @"StreamTarget", nil);
    if (!self.streaming) {
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                               target:self
                                                                                               action:@selector(closeSettings)];
    }

    // Follow the system Light/Dark appearance so Settings matches the rest of SideLantern.
    if (@available(iOS 13.0, tvOS 13.0, *)) {
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleUnspecified;
    }
    
    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* currentSettings = [dataMan getSettings];

    _originalSettingsY = [NSMapTable strongToStrongObjectsMapTable];
    for (UIView *view in self.scrollView.subviews) {
        if ([view isKindOfClass:[UILabel class]] || [view isKindOfClass:[UISegmentedControl class]] ||
            [view isKindOfClass:[UISlider class]] || view == self.resolutionDisplayView) {
            [_originalSettingsY setObject:@(view.frame.origin.y) forKey:view];
        }
    }
    // Keep the exact saved Moonlight bitrates, including transport overhead.
    _bitrate = currentSettings.bitrate.integerValue;
    _remoteBitrate = currentSettings.remoteBitrate.integerValue;
    _confirmedBitrate = _bitrate;
    _confirmedRemoteBitrate = _remoteBitrate;

    self.resolutionDisplayView.layer.cornerRadius = 10;
    self.resolutionDisplayView.clipsToBounds = YES;
    self.resolutionDisplayView.userInteractionEnabled = !self.streaming;
    if (!self.streaming) {
        UITapGestureRecognizer *resolutionDisplayViewTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(resolutionDisplayViewTapped:)];
        [self.resolutionDisplayView addGestureRecognizer:resolutionDisplayViewTap];
    }

    [self refreshDynamicResolutionEntries];
    NSInteger savedWidth = [currentSettings.width integerValue];
    NSInteger savedHeight = [currentSettings.height integerValue];
    NSInteger normalizedSavedW = 0, normalizedSavedH = 0;
    if (ManualVideoNormalizeResolution(savedWidth,
                                       savedHeight,
                                       256,
                                       [self maxSupportedResolutionDimension],
                                       NO,
                                       &normalizedSavedW,
                                       &normalizedSavedH)) {
        savedWidth = normalizedSavedW;
        savedHeight = normalizedSavedH;
    }
    _resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX] = CGSizeMake(savedWidth, savedHeight);

    // Don't populate the custom entry unless we have a custom resolution
    if (![self isCustomResolution:_resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX]]) {
        _resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX] = CGSizeMake(0, 0);
    }

    NSInteger targetFramerate = [currentSettings.framerate integerValue];
    NSInteger framerate = NSNotFound;
    for (NSInteger index = 0; index < self.framerateSelector.numberOfSegments; index++) {
        if ([[self.framerateSelector titleForSegmentAtIndex:index] integerValue] == targetFramerate) {
            framerate = index;
            break;
        }
    }
    if (framerate == NSNotFound) {
        if (targetFramerate >= 1 && targetFramerate <= 240) {
            framerate = self.framerateSelector.numberOfSegments;
            [self.framerateSelector insertSegmentWithTitle:[NSString stringWithFormat:@"%ld FPS", (long)targetFramerate]
                                                   atIndex:framerate
                                                  animated:NO];
        } else {
            framerate = MIN((NSInteger)1, MAX((NSInteger)0, self.framerateSelector.numberOfSegments - 1));
        }
    }

    NSInteger resolution = 1;
    for (int i = 0; i < RESOLUTION_TABLE_SIZE; i++) {
        if ((NSInteger)_resolutionTable[i].height == savedHeight
            && (NSInteger)_resolutionTable[i].width == savedWidth) {
            resolution = i;
            break;
        }
    }

    // Disable codec selector segments for unsupported codecs
#if defined(__IPHONE_16_0) || defined(__TVOS_16_0)
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1))
#endif
    {
        [self.codecSelector removeSegmentAtIndex:2 animated:NO];
    }
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
        [self.codecSelector removeSegmentAtIndex:1 animated:NO];

        // Only enable the 4K option for "recent" devices. We'll judge that by whether
        // they support HEVC decoding (A9 or later).
        [self.resolutionSelector setEnabled:NO forSegmentAtIndex:3];
    }
    switch (currentSettings.preferredCodec) {
        case CODEC_PREF_AUTO:
            [self.codecSelector setSelectedSegmentIndex:self.codecSelector.numberOfSegments - 1];
            break;
            
        case CODEC_PREF_AV1:
            [self.codecSelector setSelectedSegmentIndex:2];
            break;
            
        case CODEC_PREF_HEVC:
            [self.codecSelector setSelectedSegmentIndex:1];
            break;
            
        case CODEC_PREF_H264:
            [self.codecSelector setSelectedSegmentIndex:0];
            break;
    }
    
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) || !(AVPlayer.availableHDRModes & AVPlayerHDRModeHDR10)) {
        [self.hdrSelector removeAllSegments];
        [self.hdrSelector insertSegmentWithTitle:@"Unsupported on this device" atIndex:0 animated:NO];
        [self.hdrSelector setEnabled:NO];
    }
    else {
        [self.hdrSelector setSelectedSegmentIndex:currentSettings.enableHdr ? 1 : 0];
    }
    
    [self.touchModeSelector setSelectedSegmentIndex:currentSettings.touchMode];
    [self.touchModeSelector addTarget:self action:@selector(touchModeChanged) forControlEvents:UIControlEventValueChanged];
    [self.statsOverlaySelector setSelectedSegmentIndex:currentSettings.statsOverlay ? 1 : 0];
    [self.btMouseSelector setSelectedSegmentIndex:currentSettings.btMouseSupport ? 1 : 0];
    [self.optimizeSettingsSelector setSelectedSegmentIndex:currentSettings.optimizeGames ? 1 : 0];
    [self.framePacingSelector setSelectedSegmentIndex:currentSettings.useFramePacing ? 1 : 0];
    [self.multiControllerSelector setSelectedSegmentIndex:currentSettings.multiController ? 1 : 0];
    [self.swapABXYButtonsSelector setSelectedSegmentIndex:currentSettings.swapABXYButtons ? 1 : 0];
    [self.audioOnPCSelector setSelectedSegmentIndex:currentSettings.playAudioOnPC ? 1 : 0];
    NSInteger onscreenControls = [currentSettings.onscreenControls integerValue];
    _lastSelectedResolutionIndex = resolution;
    [self.resolutionSelector setSelectedSegmentIndex:resolution];
    [self.resolutionSelector addTarget:self action:@selector(newResolutionChosen) forControlEvents:UIControlEventValueChanged];
    [self.framerateSelector setSelectedSegmentIndex:MIN(framerate, self.framerateSelector.numberOfSegments - 1)];
    [self.framerateSelector addTarget:self action:@selector(framerateChoiceChanged) forControlEvents:UIControlEventValueChanged];
    [self.framerateSelector addTarget:self action:@selector(updateBitrate) forControlEvents:UIControlEventValueChanged];
    [self.onscreenControlSelector setSelectedSegmentIndex:onscreenControls];
    [self.onscreenControlSelector setEnabled:self.streaming ? self.onScreenControlsAvailable : (currentSettings.touchMode == TouchModeRelative)];
    [self.bitrateSlider setMinimumValue:0];
    [self.bitrateSlider setMaximumValue:(sizeof(bitrateTable) / sizeof(*bitrateTable)) - 1];
    [self.bitrateSlider setValue:[self getSliderValueForBitrate:[self activeBitrate]] animated:YES];
    [self.bitrateSlider addTarget:self action:@selector(bitrateSliderInteractionStarted:) forControlEvents:UIControlEventTouchDown];
    [self.bitrateSlider addTarget:self action:@selector(bitrateSliderMoved) forControlEvents:UIControlEventValueChanged];
    [self.bitrateSlider addTarget:self action:@selector(settingValueChanged:) forControlEvents:UIControlEventValueChanged];
    [self.bitrateSlider addTarget:self action:@selector(bitrateSliderFinished:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
    [self.bitrateSlider addTarget:self action:@selector(bitrateSliderCancelled:) forControlEvents:UIControlEventTouchCancel];
    if (!self.streaming) {
        _remoteBitrateLabel = [[UILabel alloc] init];
        _remoteBitrateLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        _remoteBitrateLabel.adjustsFontForContentSizeCategory = YES;
        _remoteBitrateLabel.numberOfLines = 0;
        _remoteBitrateLabel.textColor = UIColor.labelColor;
        _remoteBitrateSlider = [[UISlider alloc] init];
        _remoteBitrateSlider.minimumValue = 0;
        _remoteBitrateSlider.maximumValue = (sizeof(bitrateTable) / sizeof(*bitrateTable)) - 1;
        [_remoteBitrateSlider setValue:[self getSliderValueForBitrate:_remoteBitrate] animated:NO];
        UIColor *pineAccent = SettingsPineAccentColor();
        _remoteBitrateSlider.tintColor = pineAccent;
        _remoteBitrateSlider.minimumTrackTintColor = pineAccent;
        _remoteBitrateSlider.thumbTintColor = nil;
        _remoteBitrateSlider.accessibilityIdentifier = @"setting-remote-bitrate";
        [_remoteBitrateSlider addTarget:self action:@selector(remoteBitrateSliderMoved) forControlEvents:UIControlEventValueChanged];
        [_remoteBitrateSlider addTarget:self action:@selector(settingValueChanged:) forControlEvents:UIControlEventValueChanged];
        [_remoteBitrateSlider addTarget:self action:@selector(bitrateSliderFinished:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
        [_remoteBitrateSlider addTarget:self action:@selector(bitrateSliderCancelled:) forControlEvents:UIControlEventTouchCancel];
    }
    [self updateBitrateText];
    [self updateResolutionDisplayViewText];
    _clipboardSyncEnabled = [SLClipboardSyncManager isClipboardSyncEnabled];
    [self buildSettingsLayout];
    if (_manualVideoSettings && !_manualVideoUpdating) [self applyManualVideoControls];
}

- (void)buildSettingsLayout {
    self.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.scrollView.alwaysBounceVertical = YES;
    self.scrollView.alwaysBounceHorizontal = NO;
    self.scrollView.directionalLockEnabled = YES;
    self.scrollView.delaysContentTouches = NO;
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.scrollView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    NSArray<UIView *> *legacyViews = [[_originalSettingsY.keyEnumerator allObjects] sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return [[self->_originalSettingsY objectForKey:a] compare:[self->_originalSettingsY objectForKey:b]];
    }];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    _settingsChoices = [[NSMutableArray alloc] init];
    _effectLabels = [[NSMutableDictionary alloc] init];

    UILabel *title = [[UILabel alloc] init];
    title.text = NSLocalizedStringFromTable(@"settings.title", @"StreamTarget", nil);
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    title.adjustsFontForContentSizeCategory = YES;
    title.textColor = UIColor.labelColor;
    title.accessibilityTraits = UIAccessibilityTraitHeader;
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.accessibilityLabel = NSLocalizedStringFromTable(@"settings.close", @"StreamTarget", nil);
    close.accessibilityIdentifier = @"settings-close";
    [close addTarget:self action:@selector(closeSettings) forControlEvents:UIControlEventTouchUpInside];
    [close.widthAnchor constraintEqualToConstant:44].active = YES;
    [close.heightAnchor constraintEqualToConstant:44].active = YES;
    if (!self.streaming && self.navigationController == nil) {
        UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:self.closeHandler ? @[title] : @[title, close]];
        header.alignment = UIStackViewAlignmentCenter;
        [stack addArrangedSubview:header];
    }
    if (!self.streaming) {
        UILabel *notice = [[UILabel alloc] init];
        notice.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        notice.adjustsFontForContentSizeCategory = YES;
        notice.numberOfLines = 0;
        notice.textColor = UIColor.secondaryLabelColor;
        notice.accessibilityIdentifier = @"settings-effect-notice";
        notice.text = NSLocalizedStringFromTable(@"settings.before_stream_notice", @"StreamTarget", nil);
        [stack addArrangedSubview:notice];
    }
    if (self.streaming) {
        _manualVideoNotice = [[UILabel alloc] init];
        _manualVideoNotice.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _manualVideoNotice.adjustsFontForContentSizeCategory = YES;
        _manualVideoNotice.numberOfLines = 0;
        _manualVideoNotice.textColor = _manualVideoIsError ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
        _manualVideoNotice.accessibilityIdentifier = @"manual-video-status";
        _manualVideoNotice.text = _manualVideoMessage;
        _manualVideoNotice.hidden = _manualVideoMessage.length == 0;
        [stack addArrangedSubview:_manualVideoNotice];
    }
    _settingRows = [[UIStackView alloc] init];
    _settingRows.axis = UILayoutConstraintAxisVertical;
    _settingRows.spacing = 20;
    [stack addArrangedSubview:_settingRows];
    _allSettingRows = [[NSMutableArray alloc] init];
    _rowControls = [NSMapTable strongToStrongObjectsMapTable];

    NSDictionary<NSString *, UIControl *> *controls = @{
        @"setting-resolution":self.resolutionSelector, @"setting-framerate":self.framerateSelector,
        @"setting-touch":self.touchModeSelector, @"setting-controls":self.onscreenControlSelector,
        @"setting-optimize":self.optimizeSettingsSelector, @"setting-controllers":self.multiControllerSelector,
        @"setting-swap":self.swapABXYButtonsSelector, @"setting-audio":self.audioOnPCSelector,
        @"setting-codec":self.codecSelector, @"setting-hdr":self.hdrSelector,
        @"setting-pacing":self.framePacingSelector, @"setting-mouse":self.btMouseSelector,
        @"setting-statistics":self.statsOverlaySelector};

    NSDictionary *labels = @{@"Resolution":@"settings.resolution", @"Frame Rate":@"settings.framerate",
        @"Touch Mode":@"settings.touch", @"On-Screen Controls":@"settings.controls", @"Optimize Game Settings":@"settings.optimize",
        @"Multi-Controller Mode":@"settings.controllers", @"Swap A/B and X/Y Buttons":@"settings.swap",
        @"Play Audio on PC":@"settings.audio", @"Preferred Codec":@"settings.codec", @"HDR (Beta)":@"settings.hdr",
        @"Frame Pacing Preference":@"settings.pacing", @"Citrix X1 Mouse Support":@"settings.mouse", @"Statistics Overlay":@"settings.statistics"};
    NSString *rowLabel = @"";
    UILabel *pendingLabel = nil;
    NSDictionary *segmentTitles = @{@"Off":@"settings.off", @"On":@"settings.on", @"No":@"settings.no", @"Yes":@"settings.yes",
        @"Auto":@"settings.auto", @"Simple":@"settings.simple", @"Full":@"settings.full", @"Safe Area":@"settings.safe_area",
        @"Custom":@"settings.custom", @"Touchpad":@"settings.touchpad", @"Touchscreen":@"settings.touchscreen",
        @"Native Multi-Touch":@"settings.native_touch",
        @"Lowest Latency":@"settings.low_latency", @"Smoothest Video":@"settings.smooth",
        @"Unsupported on this device":@"settings.unsupported"};
    for (UIView *view in legacyViews) {
        [view removeFromSuperview];
        view.translatesAutoresizingMaskIntoConstraints = NO;
        if ([view isKindOfClass:UILabel.class]) {
            UILabel *label = (UILabel *)view;
            NSString *key = labels[label.text];
            if (key != nil) {
                label.text = NSLocalizedStringFromTable(key, @"StreamTarget", nil);
            }
            label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
            label.adjustsFontForContentSizeCategory = YES;
            label.numberOfLines = 0;
            label.textColor = UIColor.labelColor;
            rowLabel = label.text;
            pendingLabel = label;
            continue;
        }
        if (view == self.resolutionDisplayView) {
            self.resolutionDisplayView.backgroundColor = UIColor.clearColor;
            if (_allSettingRows.lastObject != nil &&
                [_rowControls objectForKey:_allSettingRows.lastObject] == self.resolutionSelector) {
                [_allSettingRows.lastObject addArrangedSubview:view];
            }
            continue;
        }
        UIControl *source = [view isKindOfClass:UIControl.class] ? (UIControl *)view : nil;
        if (source == nil) continue;
        // Hide legacy GeForce Experience SOPS and niche Citrix X1 mouse toggles from the UI.
        if (source == self.optimizeSettingsSelector || source == self.btMouseSelector) {
            pendingLabel = nil;
            continue;
        }
        UIView *presented = view;
        NSString *identifier;
        if ([view isKindOfClass:UISegmentedControl.class]) {
            UISegmentedControl *control = (UISegmentedControl *)view;
            control.selectedSegmentTintColor = nil;
            control.tintColor = nil;
            for (NSUInteger index = 0; index < control.numberOfSegments; index++) {
                NSString *oldTitle = [control titleForSegmentAtIndex:index];
                NSString *key = segmentTitles[oldTitle];
                if (control == self.resolutionSelector && [oldTitle isEqualToString:@"Full"]) {
                    key = @"settings.fullscreen";
                }
                if (key != nil) {
                    [control setTitle:NSLocalizedStringFromTable(key, @"StreamTarget", nil) forSegmentAtIndex:index];
                }
            }
            identifier = [[controls allKeysForObject:control] firstObject];
            SettingsChoiceView *choice = [[SettingsChoiceView alloc] initWithControl:control label:rowLabel identifier:identifier];
            choice.translatesAutoresizingMaskIntoConstraints = NO;
            [choice addTarget:self action:@selector(refreshSettingsChoices) forControlEvents:UIControlEventValueChanged];
            [choice addTarget:self action:@selector(settingValueChanged:) forControlEvents:UIControlEventValueChanged];
            [_settingsChoices addObject:choice];
            presented = choice;
        }
        else if (source == self.bitrateSlider) {
            UIColor *pineAccent = SettingsPineAccentColor();
            self.bitrateSlider.tintColor = pineAccent;
            self.bitrateSlider.minimumTrackTintColor = pineAccent;
            self.bitrateSlider.thumbTintColor = nil;
            identifier = @"setting-bitrate";
            source.accessibilityIdentifier = identifier;
        }
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:pendingLabel ? @[pendingLabel, presented] : @[presented]];
        row.axis = UILayoutConstraintAxisVertical;
        row.spacing = 10;
        if (self.streaming && source == self.onscreenControlSelector) {
            UIButton *customizeButton = [UIButton buttonWithType:UIButtonTypeSystem];
            UIButtonConfiguration *btnConfig = [UIButtonConfiguration tintedButtonConfiguration];
            btnConfig.title = NSLocalizedStringFromTable(@"gamepad.layout.customize", @"StreamTarget", nil);
            btnConfig.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
            btnConfig.imagePadding = 6;
            btnConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 12, 10, 12);
            UIColor *pineAccent = SettingsPineAccentColor();
            btnConfig.baseForegroundColor = pineAccent;
            btnConfig.baseBackgroundColor = pineAccent;
            btnConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
                NSMutableDictionary *updated = [attributes mutableCopy];
                updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
                return updated;
            };
            customizeButton.configuration = btnConfig;
            customizeButton.accessibilityIdentifier = @"setting-customize-gamepad-layout";
            customizeButton.accessibilityLabel = btnConfig.title;
            [customizeButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
            [customizeButton addTarget:self action:@selector(customizeGamepadLayoutTapped:) forControlEvents:UIControlEventTouchUpInside];
            [row addArrangedSubview:customizeButton];
        }
        if (!self.streaming) [row addArrangedSubview:[self effectLabelForControl:source identifier:identifier]];
        [_allSettingRows addObject:row];
        [_rowControls setObject:source forKey:row];
        if (!self.streaming && source == self.bitrateSlider && _remoteBitrateSlider != nil && _remoteBitrateLabel != nil) {
            UIStackView *remoteRow = [[UIStackView alloc] initWithArrangedSubviews:@[_remoteBitrateLabel, _remoteBitrateSlider]];
            remoteRow.axis = UILayoutConstraintAxisVertical;
            remoteRow.spacing = 10;
            [remoteRow addArrangedSubview:[self effectLabelForControl:_remoteBitrateSlider identifier:@"setting-remote-bitrate"]];
            [_allSettingRows addObject:remoteRow];
            [_rowControls setObject:_remoteBitrateSlider forKey:remoteRow];
        }
        pendingLabel = nil;
    }
    if (!self.streaming) {
        [self appendPreStreamMicRows];
        [self appendPreStreamClipboardRow];
    }
    [self refreshVisibleSettingRows];
    if (self.streaming) {
        [stack addArrangedSubview:[self buildInStreamMicCard]];
        [stack addArrangedSubview:[self buildInStreamClipboardCard]];
    }
    _originalSettingsY = nil;
    [self.scrollView addSubview:stack];
    _settingsLeading = [stack.leadingAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.leadingAnchor constant:16];
    _settingsTrailing = [stack.trailingAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.trailingAnchor constant:-16];
    _settingsWidth = [stack.widthAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.widthAnchor constant:-32];
    _settingsTop = [stack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:20];
    _settingsBottom = [stack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-20];
    [NSLayoutConstraint activateConstraints:@[_settingsLeading, _settingsTrailing, _settingsWidth, _settingsTop, _settingsBottom]];
}

- (void)refreshVisibleSettingRows {
    if (_settingRows == nil) return;
    NSMutableArray<UIStackView *> *visible = [[NSMutableArray alloc] init];
    for (UIStackView *row in _allSettingRows) {
        UIControl *control = [_rowControls objectForKey:row];
        BOOL video = control == self.resolutionSelector || control == self.framerateSelector || control == self.bitrateSlider;
        if (!self.streaming || control == self.statsOverlaySelector || control == self.touchModeSelector ||
            (control == self.onscreenControlSelector && self.onScreenControlsAvailable) || (video && _manualVideoAvailable)) [visible addObject:row];
    }
    if ([_visibleSettingRows isEqualToArray:visible]) return;
    for (UIView *row in _settingRows.arrangedSubviews.copy) {
        [_settingRows removeArrangedSubview:row];
        [row removeFromSuperview];
    }
    if (self.streaming) {
        if (visible.count > 0) {
            UIView *card = [[UIView alloc] init];
            card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
            card.layer.cornerRadius = 14;
            card.clipsToBounds = YES;
            UIStackView *cardStack = [[UIStackView alloc] init];
            cardStack.translatesAutoresizingMaskIntoConstraints = NO;
            cardStack.axis = UILayoutConstraintAxisVertical;
            cardStack.spacing = 18;
            for (UIView *row in visible) [cardStack addArrangedSubview:row];
            [card addSubview:cardStack];
            [NSLayoutConstraint activateConstraints:@[
                [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
                [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
                [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
                [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
            ]];
            [_settingRows addArrangedSubview:card];
        }
    } else {
        NSArray<NSString *> *sectionKeys = @[
            @"settings.section.video",
            @"settings.section.audio",
            @"settings.section.input",
            @"settings.section.advanced"
        ];
        NSMutableArray<NSMutableArray<UIStackView *> *> *buckets = [NSMutableArray arrayWithCapacity:4];
        for (NSUInteger i = 0; i < 4; i++) [buckets addObject:[NSMutableArray array]];
        for (UIStackView *row in visible) {
            UIControl *control = [_rowControls objectForKey:row];
            if (control == self.resolutionSelector || control == self.framerateSelector ||
                control == self.bitrateSlider || control == _remoteBitrateSlider || control == self.codecSelector || control == self.hdrSelector) {
                [buckets[0] addObject:row];
            } else if (control == self.audioOnPCSelector ||
                       control == _micModeSelector ||
                       control == _keepBluetoothA2DPSwitch) {
                [buckets[1] addObject:row];
            } else if (control == self.touchModeSelector || control == self.onscreenControlSelector ||
                       control == self.multiControllerSelector || control == self.swapABXYButtonsSelector) {
                [buckets[2] addObject:row];
            } else {
                [buckets[3] addObject:row];
            }
        }
        for (NSUInteger i = 0; i < buckets.count; i++) {
            NSArray<UIStackView *> *items = buckets[i];
            if (items.count == 0) continue;
            UIStackView *sectionStack = [[UIStackView alloc] init];
            sectionStack.axis = UILayoutConstraintAxisVertical;
            sectionStack.spacing = 8;

            UILabel *header = [[UILabel alloc] init];
            header.text = NSLocalizedStringFromTable(sectionKeys[i], @"StreamTarget", nil);
            header.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
            header.textColor = UIColor.secondaryLabelColor;
            header.adjustsFontForContentSizeCategory = YES;
            [sectionStack addArrangedSubview:header];

            UIView *card = [[UIView alloc] init];
            card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
            card.layer.cornerRadius = 14;
            card.clipsToBounds = YES;

            UIStackView *cardStack = [[UIStackView alloc] init];
            cardStack.translatesAutoresizingMaskIntoConstraints = NO;
            cardStack.axis = UILayoutConstraintAxisVertical;
            cardStack.spacing = 18;
            for (UIStackView *row in items) {
                [cardStack addArrangedSubview:row];
            }
            [card addSubview:cardStack];
            [NSLayoutConstraint activateConstraints:@[
                [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
                [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
                [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
                [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
            ]];
            [sectionStack addArrangedSubview:card];
            [_settingRows addArrangedSubview:sectionStack];
        }
    }
    _visibleSettingRows = [visible copy];
}

- (void)setOnScreenControlsAvailable:(BOOL)onScreenControlsAvailable {
    _onScreenControlsAvailable = onScreenControlsAvailable;
    self.onscreenControlSelector.enabled = onScreenControlsAvailable;
    [self refreshSettingsChoices];
    [self refreshVisibleSettingRows];
}

- (void)refreshSettingsChoices {
    for (SettingsChoiceView *choice in _settingsChoices) {
        [choice refresh];
    }
}

- (UILabel *)effectLabelForControl:(UIControl *)control identifier:(NSString *)identifier {
    BOOL live = control == self.statsOverlaySelector || control == self.onscreenControlSelector || control == self.touchModeSelector;
    NSString *key = @"settings.effect.restart";
    if (control == self.statsOverlaySelector || control == self.touchModeSelector) key = self.streaming ? @"settings.effect.live" : @"settings.effect.live_available";
    else if (control == self.onscreenControlSelector) key = self.streaming ? @"settings.effect.controls" : @"settings.effect.controls_available";
    else if (control == self.optimizeSettingsSelector) key = @"settings.effect.launch";
    UILabel *label = [[UILabel alloc] init];
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    label.adjustsFontForContentSizeCategory = YES;
    label.numberOfLines = 0;
    label.textColor = live ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
    label.text = NSLocalizedStringFromTable(key, @"StreamTarget", nil);
    label.accessibilityIdentifier = [identifier stringByAppendingString:@"-effect"];
    _effectLabels[identifier] = label;
    if (control == self.resolutionSelector || control == self.framerateSelector || control == self.bitrateSlider || control == _remoteBitrateSlider) {
        label.text = NSLocalizedStringFromTable(!self.streaming ? @"manual.effect.before" : (_manualVideoAvailable ? @"manual.effect.live" : @"settings.effect.restart"), @"StreamTarget", nil);
        label.textColor = _manualVideoAvailable ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
    }
    return label;
}

- (ManualVideoSettings *)chosenVideoSettings {
    return [[ManualVideoSettings alloc] initWithWidth:[self getChosenStreamWidth] height:[self getChosenStreamHeight]
        frameRate:[self getChosenFrameRate] bitrate:[self activeBitrate]];
}

- (void)settingValueChanged:(UIControl *)sender {
    if (_editingCustomResolution) return;
    if ((sender == self.bitrateSlider && self.bitrateSlider.tracking) ||
        (sender == _remoteBitrateSlider && _remoteBitrateSlider.tracking)) {
        return;
    }
    if (sender == self.bitrateSlider) {
        _activeBitrateDirty = NO;
    }
    [self commitSettingChange:sender];
}

- (void)bitrateSliderFinished:(UISlider *)sender {
    if (_editingCustomResolution) return;
    if (sender == _remoteBitrateSlider) {
        [self remoteBitrateSliderMoved];
    } else {
        [self bitrateSliderMoved];
        _activeBitrateDirty = NO;
    }
    // A release event is final even if UIKit still reports tracking during its callbacks.
    [self commitSettingChange:sender];
}

- (void)bitrateSliderCancelled:(UISlider *)sender {
    if (_editingCustomResolution) return;
    if (sender == _remoteBitrateSlider) {
        _remoteBitrate = _confirmedRemoteBitrate;
        [_remoteBitrateSlider setValue:[self getSliderValueForBitrate:_remoteBitrate] animated:NO];
        [self updateBitrateText];
        return;
    }
    _activeBitrateDirty = NO;
    [self setActiveBitrate:[self confirmedActiveBitrate]];
    [self.bitrateSlider setValue:[self getSliderValueForBitrate:[self activeBitrate]] animated:NO];
    [self updateBitrateText];
}

- (void)commitSettingChange:(UIControl *)sender {
    UIControl *source = [sender isKindOfClass:SettingsChoiceView.class] ? ((SettingsChoiceView *)sender).control : sender;
    if (source == self.resolutionSelector) {
        _pendingResolutionCommit = NO;
    } else if (source == self.framerateSelector) {
        _pendingFrameRateCommit = NO;
    }
    ManualVideoFields fields = source == self.resolutionSelector ? ManualVideoResolution :
        source == self.framerateSelector ? ManualVideoFrameRate : source == self.bitrateSlider ? ManualVideoBitrate : 0;
    [self saveSettings];
    if (self.streaming && (fields & ManualVideoBitrate) && !(_manualVideoAvailable && self.videoSettingsChanged != nil)) {
        [self setConfirmedActiveBitrate:[self activeBitrate]];
        [[[DataManager alloc] init] saveVideoBitrate:[self activeBitrate] forRemoteRoute:self.remoteRoute];
    }
    if (self.changeHandler) self.changeHandler();
    if (self.streaming && fields) {
        ManualVideoSettings *settings = [self chosenVideoSettings];
        if (_manualVideoAvailable && self.videoSettingsChanged) self.videoSettingsChanged(settings, fields);
    }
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
    _manualVideoSettings = settings;
    _manualVideoAvailable = available;
    _manualVideoUpdating = updating;
    _manualVideoMessage = [message copy];
    _manualVideoIsError = isError;
    if (confirmedBitrateBudget > 0) {
        [self setConfirmedActiveBitrate:confirmedBitrateBudget];
    }
    if (!self.isViewLoaded) return;
    _manualVideoNotice.text = message;
    _manualVideoNotice.textColor = isError ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    _manualVideoNotice.hidden = message.length == 0;
    [self refreshVisibleSettingRows];
    if (!updating && !_editingCustomResolution && !_pendingResolutionCommit && !_pendingFrameRateCommit && !self.bitrateSlider.tracking) {
        if (confirmedBitrateBudget > 0 && !_activeBitrateDirty) {
            [self setActiveBitrate:confirmedBitrateBudget];
            [self.bitrateSlider setValue:[self getSliderValueForBitrate:[self activeBitrate]] animated:NO];
            [self updateBitrateText];
        }
        if (settings) [self applyManualVideoControls];
    }
}

- (void)applyManualVideoControls {
    ManualVideoSettings *settings = _manualVideoSettings;
    if (!settings.valid) return;
    [self refreshDynamicResolutionEntries];
    _resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX] = CGSizeMake(settings.width, settings.height);
    NSInteger resolution = RESOLUTION_TABLE_CUSTOM_INDEX;
    for (NSInteger index = 0; index < RESOLUTION_TABLE_CUSTOM_INDEX; index++) {
        if (_resolutionTable[index].width == settings.width && _resolutionTable[index].height == settings.height) { resolution = index; break; }
    }
    self.resolutionSelector.selectedSegmentIndex = resolution;
    _lastSelectedResolutionIndex = resolution;
    NSInteger frameIndex = NSNotFound;
    for (NSInteger index = 0; index < self.framerateSelector.numberOfSegments; index++) {
        if ([[self.framerateSelector titleForSegmentAtIndex:index] integerValue] == settings.frameRate) { frameIndex = index; break; }
    }
    if (frameIndex == NSNotFound) {
        frameIndex = self.framerateSelector.numberOfSegments;
        [self.framerateSelector insertSegmentWithTitle:[NSString stringWithFormat:@"%ld FPS", (long)settings.frameRate] atIndex:frameIndex animated:NO];
    }
    self.framerateSelector.selectedSegmentIndex = frameIndex;
    // The server reports encoder-only bitrate. Keep displaying the user's
    // configured bandwidth budget so reopening settings does not change it.
    [self.bitrateSlider setValue:[self getSliderValueForBitrate:[self activeBitrate]] animated:NO];
    [self updateBitrateText];
    [self updateResolutionDisplayViewText];
}

- (void)closeSettings {
    [self saveSettings];
    if (self.closeHandler) {
        self.closeHandler();
        return;
    }
    if (self.navigationController.topViewController == self && self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
    }
    else if (self.presentingViewController != nil) {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
    else {
        [self.revealViewController revealToggleAnimated:YES];
    }
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    [self saveSettings];
}

- (void) touchModeChanged {
    self.onScreenControlsAvailable = (self.touchModeSelector.selectedSegmentIndex == TouchModeRelative);
}

- (void)customizeGamepadLayoutTapped:(UIButton *)sender {
    (void)sender;
    [self saveSettings];
    if (self.customizeGamepadLayoutHandler) {
        self.customizeGamepadLayoutHandler();
    }
}

- (void)appendPreStreamMicRows {
    NSString *modeTitle = NSLocalizedStringFromTable(@"mic.mode.title", @"StreamTarget", nil);
    UILabel *modeLabel = [[UILabel alloc] init];
    modeLabel.text = modeTitle;
    modeLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    modeLabel.adjustsFontForContentSizeCategory = YES;
    modeLabel.numberOfLines = 0;
    modeLabel.textColor = UIColor.labelColor;

    _micModeSelector = [[UISegmentedControl alloc] initWithItems:@[
        NSLocalizedStringFromTable(@"mic.mode.auto", @"StreamTarget", nil),
        NSLocalizedStringFromTable(@"mic.mode.manual", @"StreamTarget", nil),
        NSLocalizedStringFromTable(@"mic.mode.off", @"StreamTarget", nil),
    ]];
    _micModeSelector.selectedSegmentIndex = (NSInteger)SLMicLoadModePreference(nil);
    [_micModeSelector addTarget:self action:@selector(micModeSegmentChanged:) forControlEvents:UIControlEventValueChanged];

    SettingsChoiceView *modeChoice = [[SettingsChoiceView alloc] initWithControl:_micModeSelector
                                                                           label:modeTitle
                                                                      identifier:@"setting-mic-mode"];
    modeChoice.translatesAutoresizingMaskIntoConstraints = NO;
    [modeChoice addTarget:self action:@selector(refreshSettingsChoices) forControlEvents:UIControlEventValueChanged];
    [_settingsChoices addObject:modeChoice];

    UILabel *modeEffect = [[UILabel alloc] init];
    modeEffect.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    modeEffect.adjustsFontForContentSizeCategory = YES;
    modeEffect.numberOfLines = 0;
    modeEffect.textColor = UIColor.systemGreenColor;
    modeEffect.text = NSLocalizedStringFromTable(@"settings.effect.live_available", @"StreamTarget", nil);
    modeEffect.accessibilityIdentifier = @"setting-mic-mode-effect";

    UIStackView *modeRow = [[UIStackView alloc] initWithArrangedSubviews:@[modeLabel, modeChoice, modeEffect]];
    modeRow.axis = UILayoutConstraintAxisVertical;
    modeRow.spacing = 10;
    [_allSettingRows addObject:modeRow];
    [_rowControls setObject:_micModeSelector forKey:modeRow];

    UILabel *a2dpLabel = [[UILabel alloc] init];
    a2dpLabel.text = NSLocalizedStringFromTable(@"mic.keep_a2dp.title", @"StreamTarget", nil);
    a2dpLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    a2dpLabel.adjustsFontForContentSizeCategory = YES;
    a2dpLabel.textColor = UIColor.labelColor;

    _keepBluetoothA2DPSwitch = [[UISwitch alloc] init];
    _keepBluetoothA2DPSwitch.onTintColor = SettingsPineAccentColor();
    _keepBluetoothA2DPSwitch.on = SLMicLoadKeepBluetoothA2DPPreference(nil);
    _keepBluetoothA2DPSwitch.accessibilityIdentifier = @"setting-mic-keep-a2dp";
    _keepBluetoothA2DPSwitch.accessibilityLabel = a2dpLabel.text;
    [_keepBluetoothA2DPSwitch addTarget:self action:@selector(micKeepBluetoothA2DPSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    UIStackView *a2dpHeader = CreateSettingsSwitchHeader(a2dpLabel, _keepBluetoothA2DPSwitch);
    UILabel *a2dpDetail = CreateSettingsDetailLabel(NSLocalizedStringFromTable(@"mic.keep_a2dp.detail", @"StreamTarget", nil));

    UIStackView *a2dpRow = [[UIStackView alloc] initWithArrangedSubviews:@[a2dpHeader, a2dpDetail]];
    a2dpRow.axis = UILayoutConstraintAxisVertical;
    a2dpRow.spacing = 8;
    [_allSettingRows addObject:a2dpRow];
    [_rowControls setObject:_keepBluetoothA2DPSwitch forKey:a2dpRow];
}

- (UIView *)buildInStreamMicCard {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 14;
    card.clipsToBounds = YES;
    card.accessibilityIdentifier = @"setting-mic-card";
    _micCardView = card;

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = NSLocalizedStringFromTable(@"mic.title", @"StreamTarget", nil);
    titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    titleLabel.adjustsFontForContentSizeCategory = YES;
    titleLabel.numberOfLines = 0;
    titleLabel.textColor = UIColor.labelColor;
    [titleLabel setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    _micBadgeLabel = [[UILabel alloc] init];
    _micBadgeLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    _micBadgeLabel.adjustsFontForContentSizeCategory = YES;
    _micBadgeLabel.textAlignment = NSTextAlignmentCenter;
    _micBadgeLabel.layer.cornerRadius = 8;
    _micBadgeLabel.clipsToBounds = YES;
    _micBadgeLabel.accessibilityIdentifier = @"setting-mic-badge";
    [_micBadgeLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_micBadgeLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, _micBadgeLabel]];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;

    _micModeSelector = [[UISegmentedControl alloc] initWithItems:@[
        NSLocalizedStringFromTable(@"mic.mode.auto", @"StreamTarget", nil),
        NSLocalizedStringFromTable(@"mic.mode.manual", @"StreamTarget", nil),
        NSLocalizedStringFromTable(@"mic.mode.off", @"StreamTarget", nil),
    ]];
    _micModeSelector.selectedSegmentIndex = (NSInteger)SLMicLoadModePreference(nil);
    [_micModeSelector addTarget:self action:@selector(micModeSegmentChanged:) forControlEvents:UIControlEventValueChanged];

    SettingsChoiceView *modeChoice = [[SettingsChoiceView alloc] initWithControl:_micModeSelector
                                                                           label:NSLocalizedStringFromTable(@"mic.mode.title", @"StreamTarget", nil)
                                                                      identifier:@"setting-mic-mode"];
    modeChoice.translatesAutoresizingMaskIntoConstraints = NO;
    [modeChoice addTarget:self action:@selector(refreshSettingsChoices) forControlEvents:UIControlEventValueChanged];
    [_settingsChoices addObject:modeChoice];

    _micToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *btnConfig = [UIButtonConfiguration tintedButtonConfiguration];
    btnConfig.title = NSLocalizedStringFromTable(@"mic.action.mute", @"StreamTarget", nil);
    btnConfig.image = [UIImage systemImageNamed:@"mic.fill"];
    btnConfig.imagePadding = 6;
    btnConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 12, 10, 12);
    UIColor *pineAccent = SettingsPineAccentColor();
    btnConfig.baseForegroundColor = pineAccent;
    btnConfig.baseBackgroundColor = pineAccent;
    btnConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        return updated;
    };
    _micToggleButton.configuration = btnConfig;
    _micToggleButton.accessibilityIdentifier = @"setting-mic-toggle";
    [_micToggleButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [_micToggleButton addTarget:self action:@selector(micToggleButtonTapped:) forControlEvents:UIControlEventTouchUpInside];

    UILabel *a2dpLabel = [[UILabel alloc] init];
    a2dpLabel.text = NSLocalizedStringFromTable(@"mic.keep_a2dp.title", @"StreamTarget", nil);
    a2dpLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    a2dpLabel.adjustsFontForContentSizeCategory = YES;
    a2dpLabel.textColor = UIColor.labelColor;

    _keepBluetoothA2DPSwitch = [[UISwitch alloc] init];
    _keepBluetoothA2DPSwitch.onTintColor = pineAccent;
    _keepBluetoothA2DPSwitch.on = SLMicLoadKeepBluetoothA2DPPreference(nil);
    _keepBluetoothA2DPSwitch.accessibilityIdentifier = @"setting-mic-keep-a2dp";
    _keepBluetoothA2DPSwitch.accessibilityLabel = a2dpLabel.text;
    [_keepBluetoothA2DPSwitch addTarget:self action:@selector(micKeepBluetoothA2DPSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    UIStackView *a2dpHeader = CreateSettingsSwitchHeader(a2dpLabel, _keepBluetoothA2DPSwitch);
    UILabel *a2dpDetail = CreateSettingsDetailLabel(NSLocalizedStringFromTable(@"mic.keep_a2dp.detail", @"StreamTarget", nil));
    a2dpDetail.accessibilityIdentifier = @"setting-mic-keep-a2dp-detail";

    UIStackView *a2dpRow = [[UIStackView alloc] initWithArrangedSubviews:@[a2dpHeader, a2dpDetail]];
    a2dpRow.axis = UILayoutConstraintAxisVertical;
    a2dpRow.spacing = 4;

    _micStatusLabel = [[UILabel alloc] init];
    _micStatusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _micStatusLabel.adjustsFontForContentSizeCategory = YES;
    _micStatusLabel.numberOfLines = 0;
    _micStatusLabel.textColor = UIColor.secondaryLabelColor;
    _micStatusLabel.accessibilityIdentifier = @"setting-mic-status";

    UIStackView *cardStack = [[UIStackView alloc] initWithArrangedSubviews:@[header, modeChoice, _micToggleButton, a2dpRow, _micStatusLabel]];
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    cardStack.axis = UILayoutConstraintAxisVertical;
    cardStack.spacing = 12;
    [card addSubview:cardStack];
    [NSLayoutConstraint activateConstraints:@[
        [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
        [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
    ]];

    [self applyMicStatusSnapshotToViews];
    return card;
}

- (void)micModeSegmentChanged:(UISegmentedControl *)sender {
    SLMicMode mode = SLMicModeAuto;
    if (sender.selectedSegmentIndex == 1) {
        mode = SLMicModeManual;
    } else if (sender.selectedSegmentIndex == 2) {
        mode = SLMicModeOff;
    }
    SLMicSaveModePreference(mode, nil);
    if (self.micModeChangedHandler != nil) {
        self.micModeChangedHandler(mode);
    }
}

- (void)micKeepBluetoothA2DPSwitchChanged:(UISwitch *)sender {
    SLMicSaveKeepBluetoothA2DPPreference(sender.isOn, nil);
    if (self.micKeepBluetoothA2DPChangedHandler != nil) {
        self.micKeepBluetoothA2DPChangedHandler(sender.isOn);
    }
}

- (void)micToggleButtonTapped:(UIButton *)sender {
    (void)sender;
    if (self.micToggleMuteOrManualHandler != nil) {
        self.micToggleMuteOrManualHandler();
    }
}

- (void)setMicStatusSnapshot:(SLMicStatusSnapshot *)micStatusSnapshot {
    _micStatusSnapshot = [micStatusSnapshot copy];
    if (self.isViewLoaded && self.streaming) {
        [self applyMicStatusSnapshotToViews];
    }
}

- (void)updateMicStatusSnapshot:(SLMicStatusSnapshot *)snapshot {
    self.micStatusSnapshot = snapshot;
}

- (void)applyMicStatusSnapshotToViews {
    if (_micCardView == nil) {
        return;
    }
    SLMicStatusSnapshot *snap = _micStatusSnapshot;
    SLMicMode activeMode = snap ? snap.mode : SLMicLoadModePreference(nil);
    if (_micModeSelector.selectedSegmentIndex != (NSInteger)activeMode) {
        _micModeSelector.selectedSegmentIndex = (NSInteger)activeMode;
        [self refreshSettingsChoices];
    }
    BOOL keepA2DP = SLMicLoadKeepBluetoothA2DPPreference(nil);
    if (_keepBluetoothA2DPSwitch != nil && _keepBluetoothA2DPSwitch.isOn != keepA2DP) {
        [_keepBluetoothA2DPSwitch setOn:keepA2DP animated:NO];
    }

    NSString *badgeText = NSLocalizedStringFromTable(@"mic.hud.standby", @"StreamTarget", nil);
    UIColor *badgeColor = UIColor.secondaryLabelColor;
    NSString *statusText = NSLocalizedStringFromTable(activeMode == SLMicModeManual ? @"mic.status.standby_manual" : @"mic.status.standby_auto", @"StreamTarget", nil);
    UIColor *statusColor = UIColor.secondaryLabelColor;

    NSString *buttonTitle = NSLocalizedStringFromTable(@"mic.action.mute", @"StreamTarget", nil);
    NSString *buttonSymbol = @"mic.slash";
    UIColor *buttonTint = SettingsPineAccentColor();
    BOOL buttonEnabled = YES;

    if (snap == nil || !snap.supported) {
        badgeText = NSLocalizedStringFromTable(@"mic.mode.off", @"StreamTarget", nil);
        statusText = NSLocalizedStringFromTable(@"mic.status.unavailable", @"StreamTarget", nil);
        buttonEnabled = NO;
    } else if (!snap.hostEnabled) {
        badgeText = NSLocalizedStringFromTable(@"mic.mode.off", @"StreamTarget", nil);
        statusText = NSLocalizedStringFromTable(@"mic.status.host_disabled", @"StreamTarget", nil);
        buttonEnabled = NO;
    } else if (snap.mode == SLMicModeOff) {
        badgeText = NSLocalizedStringFromTable(@"mic.mode.off", @"StreamTarget", nil);
        statusText = NSLocalizedStringFromTable(@"mic.status.off", @"StreamTarget", nil);
        buttonTitle = NSLocalizedStringFromTable(@"mic.action.enable_manual", @"StreamTarget", nil);
        buttonSymbol = @"mic.fill";
    } else if (snap.uiState == SLMicUiStateDriverMissing) {
        badgeText = NSLocalizedStringFromTable(@"mic.hud.driver_missing", @"StreamTarget", nil);
        badgeColor = UIColor.systemOrangeColor;
        statusText = NSLocalizedStringFromTable(@"mic.status.driver_missing", @"StreamTarget", nil);
        statusColor = UIColor.systemOrangeColor;
        buttonEnabled = NO;
    } else if (snap.uiState == SLMicUiStateError) {
        badgeText = NSLocalizedStringFromTable(@"mic.hud.error", @"StreamTarget", nil);
        badgeColor = UIColor.systemRedColor;
        statusText = NSLocalizedStringFromTable(
            snap.errorReason == SLMicErrorReasonPermissionDenied ? @"mic.status.permission_denied" : @"mic.status.capture_failed",
            @"StreamTarget",
            nil);
        statusColor = UIColor.systemRedColor;
        buttonTitle = NSLocalizedStringFromTable(
            snap.mode == SLMicModeManual ? @"mic.action.start" : @"mic.action.unmute",
            @"StreamTarget",
            nil);
        buttonSymbol = @"mic.fill";
    } else if (snap.uiState == SLMicUiStateMuted) {
        badgeText = NSLocalizedStringFromTable(@"mic.hud.muted", @"StreamTarget", nil);
        badgeColor = UIColor.systemOrangeColor;
        statusText = NSLocalizedStringFromTable(@"mic.status.muted", @"StreamTarget", nil);
        statusColor = UIColor.systemOrangeColor;
        buttonTitle = NSLocalizedStringFromTable(@"mic.action.unmute", @"StreamTarget", nil);
        buttonSymbol = @"mic.fill";
        buttonTint = UIColor.systemOrangeColor;
    } else if (snap.capturing) {
        badgeText = NSLocalizedStringFromTable(@"mic.hud.live", @"StreamTarget", nil);
        badgeColor = UIColor.systemGreenColor;
        statusText = NSLocalizedStringFromTable(
            snap.uiState == SLMicUiStateManualActive ? @"mic.status.live_manual" : @"mic.status.live_auto",
            @"StreamTarget",
            nil);
        statusColor = SettingsPineAccentColor();
        buttonTitle = NSLocalizedStringFromTable(
            snap.mode == SLMicModeManual ? @"mic.action.stop" : @"mic.action.mute",
            @"StreamTarget",
            nil);
        buttonSymbol = snap.mode == SLMicModeManual ? @"stop.circle.fill" : @"mic.slash.fill";
        buttonTint = UIColor.systemRedColor;
    } else {
        badgeText = NSLocalizedStringFromTable(@"mic.hud.standby", @"StreamTarget", nil);
        if (snap.mode == SLMicModeManual) {
            buttonTitle = NSLocalizedStringFromTable(@"mic.action.start", @"StreamTarget", nil);
            buttonSymbol = @"mic.fill";
        } else {
            buttonTitle = NSLocalizedStringFromTable(snap.muted ? @"mic.action.unmute" : @"mic.action.mute", @"StreamTarget", nil);
            buttonSymbol = snap.muted ? @"mic.fill" : @"mic.slash";
            if (snap.muted) {
                badgeText = NSLocalizedStringFromTable(@"mic.hud.muted", @"StreamTarget", nil);
                badgeColor = UIColor.systemOrangeColor;
                statusText = NSLocalizedStringFromTable(@"mic.status.muted", @"StreamTarget", nil);
                statusColor = UIColor.systemOrangeColor;
                buttonTint = UIColor.systemOrangeColor;
            }
        }
    }

    _micBadgeLabel.text = [NSString stringWithFormat:@"  %@  ", badgeText];
    _micBadgeLabel.textColor = badgeColor;
    _micBadgeLabel.backgroundColor = [badgeColor colorWithAlphaComponent:0.16];

    _micStatusLabel.text = statusText;
    _micStatusLabel.textColor = statusColor;

    UIButtonConfiguration *updatedConfig = _micToggleButton.configuration;
    updatedConfig.title = buttonTitle;
    updatedConfig.image = [UIImage systemImageNamed:buttonSymbol];
    updatedConfig.baseForegroundColor = buttonTint;
    updatedConfig.baseBackgroundColor = buttonTint;
    _micToggleButton.configuration = updatedConfig;
    _micToggleButton.enabled = buttonEnabled;
}

- (void)appendPreStreamClipboardRow {
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = NSLocalizedStringFromTable(@"clipboard.title", @"StreamTarget", nil);
    titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    titleLabel.adjustsFontForContentSizeCategory = YES;
    titleLabel.textColor = UIColor.labelColor;

    _clipboardSyncSwitch = [[UISwitch alloc] init];
    _clipboardSyncSwitch.onTintColor = SettingsPineAccentColor();
    _clipboardSyncSwitch.on = _clipboardSyncEnabled;
    _clipboardSyncSwitch.accessibilityIdentifier = @"setting-clipboard-sync";
    _clipboardSyncSwitch.accessibilityLabel = titleLabel.text;
    [_clipboardSyncSwitch addTarget:self action:@selector(clipboardSyncSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    UIStackView *header = CreateSettingsSwitchHeader(titleLabel, _clipboardSyncSwitch);

    UILabel *effect = [[UILabel alloc] init];
    effect.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    effect.adjustsFontForContentSizeCategory = YES;
    effect.numberOfLines = 0;
    effect.textColor = UIColor.systemGreenColor;
    effect.text = NSLocalizedStringFromTable(@"settings.effect.live_available", @"StreamTarget", nil);
    effect.accessibilityIdentifier = @"setting-clipboard-sync-effect";

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[header, effect]];
    row.axis = UILayoutConstraintAxisVertical;
    row.spacing = 8;
    [_allSettingRows addObject:row];
    [_rowControls setObject:_clipboardSyncSwitch forKey:row];
}

- (UIView *)buildInStreamClipboardCard {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 14;
    card.clipsToBounds = YES;
    card.accessibilityIdentifier = @"setting-clipboard-card";

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = NSLocalizedStringFromTable(@"clipboard.title", @"StreamTarget", nil);
    titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    titleLabel.adjustsFontForContentSizeCategory = YES;
    titleLabel.textColor = UIColor.labelColor;

    _clipboardSyncSwitch = [[UISwitch alloc] init];
    _clipboardSyncSwitch.onTintColor = SettingsPineAccentColor();
    _clipboardSyncSwitch.on = _clipboardSyncEnabled;
    _clipboardSyncSwitch.accessibilityIdentifier = @"setting-clipboard-sync";
    _clipboardSyncSwitch.accessibilityLabel = titleLabel.text;
    [_clipboardSyncSwitch addTarget:self action:@selector(clipboardSyncSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    UIStackView *header = CreateSettingsSwitchHeader(titleLabel, _clipboardSyncSwitch);

    UILabel *descriptionLabel = [[UILabel alloc] init];
    descriptionLabel.text = NSLocalizedStringFromTable(@"clipboard.description", @"StreamTarget", nil);
    descriptionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    descriptionLabel.adjustsFontForContentSizeCategory = YES;
    descriptionLabel.numberOfLines = 0;
    descriptionLabel.textColor = UIColor.secondaryLabelColor;

    UIView *sendActionView = nil;
#if !TARGET_OS_TV
    if (@available(iOS 16.0, *)) {
        self.pasteConfiguration = [[UIPasteConfiguration alloc] initWithTypeIdentifiersForAcceptingClass:NSString.class];
        UIPasteControlConfiguration *pasteConfig = [[UIPasteControlConfiguration alloc] init];
        pasteConfig.displayMode = UIPasteControlDisplayModeIconAndLabel;
        pasteConfig.cornerStyle = UIButtonConfigurationCornerStyleMedium;
        pasteConfig.baseBackgroundColor = SettingsPineAccentColor();
        pasteConfig.baseForegroundColor = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traits) {
            if (traits.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return [UIColor colorWithRed:10.0 / 255.0 green:36.0 / 255.0 blue:24.0 / 255.0 alpha:1.0];
            }
            return UIColor.whiteColor;
        }];
        UIPasteControl *pasteControl = [[UIPasteControl alloc] initWithConfiguration:pasteConfig];
        pasteControl.target = self;
        pasteControl.accessibilityIdentifier = @"setting-send-clipboard";
        pasteControl.accessibilityLabel = NSLocalizedStringFromTable(@"clipboard.send_to_host", @"StreamTarget", nil);
        [pasteControl.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        _sendClipboardPasteControl = pasteControl;
        _sendClipboardButton = nil;
        sendActionView = pasteControl;
    } else
#endif
    {
        UIButton *sendButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIButtonConfiguration *btnConfig = [UIButtonConfiguration tintedButtonConfiguration];
        btnConfig.title = NSLocalizedStringFromTable(@"clipboard.send_to_host", @"StreamTarget", nil);
        btnConfig.image = [UIImage systemImageNamed:@"doc.on.clipboard"];
        btnConfig.imagePadding = 6;
        btnConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 12, 10, 12);
        UIColor *pineAccent = SettingsPineAccentColor();
        btnConfig.baseForegroundColor = pineAccent;
        btnConfig.baseBackgroundColor = pineAccent;
        btnConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
            NSMutableDictionary *updated = [attributes mutableCopy];
            updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
            return updated;
        };
        sendButton.configuration = btnConfig;
        sendButton.titleLabel.numberOfLines = 1;
        sendButton.titleLabel.adjustsFontSizeToFitWidth = YES;
        sendButton.titleLabel.minimumScaleFactor = 0.8;
        sendButton.accessibilityIdentifier = @"setting-send-clipboard";
        sendButton.accessibilityLabel = btnConfig.title;
        [sendButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        [sendButton addTarget:self action:@selector(sendClipboardToHostTapped:) forControlEvents:UIControlEventTouchUpInside];
        _sendClipboardButton = sendButton;
        sendActionView = sendButton;
    }

    _clipboardStatusLabel = [[UILabel alloc] init];
    _clipboardStatusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _clipboardStatusLabel.adjustsFontForContentSizeCategory = YES;
    _clipboardStatusLabel.numberOfLines = 0;
    _clipboardStatusLabel.accessibilityIdentifier = @"setting-clipboard-status";
    _clipboardStatusLabel.text = _clipboardStatusMessage;
    _clipboardStatusLabel.textColor = _clipboardStatusIsError ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    _clipboardStatusLabel.hidden = (_clipboardStatusMessage.length == 0);

    UIStackView *cardStack = [[UIStackView alloc] initWithArrangedSubviews:@[header, descriptionLabel, sendActionView, _clipboardStatusLabel]];
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    cardStack.axis = UILayoutConstraintAxisVertical;
    cardStack.spacing = 12;
    [card addSubview:cardStack];
    [NSLayoutConstraint activateConstraints:@[
        [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
        [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
    ]];
    return card;
}

- (void)setClipboardSyncEnabled:(BOOL)clipboardSyncEnabled {
    _clipboardSyncEnabled = clipboardSyncEnabled;
    if (_clipboardSyncSwitch != nil && _clipboardSyncSwitch.isOn != clipboardSyncEnabled) {
        [_clipboardSyncSwitch setOn:clipboardSyncEnabled animated:NO];
    }
}

- (void)clipboardSyncSwitchChanged:(UISwitch *)sender {
    _clipboardSyncEnabled = sender.isOn;
    [SLClipboardSyncManager setClipboardSyncEnabled:sender.isOn];
    if (self.clipboardSyncChangedHandler != nil) {
        self.clipboardSyncChangedHandler(sender.isOn);
    }
}

- (void)applyClipboardFeedbackMessage:(NSString *)statusMessage isError:(BOOL)isError generation:(NSUInteger)generation {
    if (_clipboardFeedbackGeneration != generation) {
        return;
    }
    _clipboardStatusMessage = [statusMessage copy];
    _clipboardStatusIsError = isError;
    _clipboardStatusLabel.text = statusMessage;
    _clipboardStatusLabel.textColor = isError ? UIColor.systemRedColor : SettingsPineAccentColor();
    _clipboardStatusLabel.hidden = (statusMessage.length == 0);

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SettingsViewController *delayedSelf = weakSelf;
        if (delayedSelf == nil || delayedSelf->_clipboardFeedbackGeneration != generation) {
            return;
        }
        delayedSelf->_clipboardStatusMessage = nil;
        delayedSelf->_clipboardStatusLabel.text = nil;
        delayedSelf->_clipboardStatusLabel.hidden = YES;
    });
}

#if !TARGET_OS_TV
- (BOOL)canPasteItemProviders:(NSArray<NSItemProvider *> *)itemProviders {
    for (NSItemProvider *provider in itemProviders) {
        if ([provider canLoadObjectOfClass:NSString.class] ||
            [provider hasItemConformingToTypeIdentifier:UTTypeUTF8PlainText.identifier] ||
            [provider hasItemConformingToTypeIdentifier:UTTypePlainText.identifier]) {
            return YES;
        }
    }
    return NO;
}

- (void)pasteItemProviders:(NSArray<NSItemProvider *> *)itemProviders {
    NSItemProvider *textProvider = nil;
    for (NSItemProvider *provider in itemProviders) {
        if ([provider canLoadObjectOfClass:NSString.class] ||
            [provider hasItemConformingToTypeIdentifier:UTTypeUTF8PlainText.identifier] ||
            [provider hasItemConformingToTypeIdentifier:UTTypePlainText.identifier]) {
            textProvider = provider;
            break;
        }
    }
    _clipboardFeedbackGeneration++;
    NSUInteger generation = _clipboardFeedbackGeneration;
    if (textProvider == nil) {
        [self applyClipboardFeedbackMessage:NSLocalizedStringFromTable(@"clipboard.status.empty", @"StreamTarget", nil)
                                    isError:YES
                                 generation:generation];
        return;
    }

    _clipboardStatusLabel.text = NSLocalizedStringFromTable(@"clipboard.sending", @"StreamTarget", nil);
    _clipboardStatusLabel.textColor = UIColor.secondaryLabelColor;
    _clipboardStatusLabel.hidden = NO;

    __weak typeof(self) weakSelf = self;
    void (^deliverText)(NSString *) = ^(NSString *text) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SettingsViewController *strongSelf = weakSelf;
            if (strongSelf == nil || strongSelf->_clipboardFeedbackGeneration != generation) {
                return;
            }
            if (text.length == 0) {
                [strongSelf applyClipboardFeedbackMessage:NSLocalizedStringFromTable(@"clipboard.status.empty", @"StreamTarget", nil)
                                                  isError:YES
                                               generation:generation];
                return;
            }
            if (strongSelf.sendClipboardTextHandler != nil) {
                strongSelf.sendClipboardTextHandler(text, ^(NSString *statusMessage, BOOL isError) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        SettingsViewController *callbackSelf = weakSelf;
                        if (callbackSelf == nil) {
                            return;
                        }
                        [callbackSelf applyClipboardFeedbackMessage:statusMessage
                                                            isError:isError
                                                         generation:generation];
                    });
                });
            } else {
                [strongSelf applyClipboardFeedbackMessage:NSLocalizedStringFromTable(@"clipboard.status.failed", @"StreamTarget", nil)
                                                  isError:YES
                                               generation:generation];
            }
        });
    };

    if ([textProvider canLoadObjectOfClass:NSString.class]) {
        [textProvider loadObjectOfClass:NSString.class completionHandler:^(__kindof id<NSItemProviderReading> _Nullable object, NSError * _Nullable error) {
            (void)error;
            NSString *text = [object isKindOfClass:NSString.class] ? (NSString *)object : nil;
            deliverText(text);
        }];
    } else {
        NSString *typeId = [textProvider hasItemConformingToTypeIdentifier:UTTypeUTF8PlainText.identifier]
            ? UTTypeUTF8PlainText.identifier
            : UTTypePlainText.identifier;
        [textProvider loadDataRepresentationForTypeIdentifier:typeId completionHandler:^(NSData * _Nullable data, NSError * _Nullable error) {
            (void)error;
            NSString *text = nil;
            if (data.length > 0) {
                text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                if (text == nil) {
                    NSString *converted = nil;
                    if ([NSString stringEncodingForData:data
                                        encodingOptions:nil
                                        convertedString:&converted
                                    usedLossyConversion:NULL] != 0) {
                        text = converted;
                    }
                }
            }
            deliverText(text);
        }];
    }
}
#endif

- (void)sendClipboardToHostTapped:(UIButton *)sender {
    if (self.sendClipboardHandler == nil) {
        return;
    }
    _clipboardFeedbackGeneration++;
    NSUInteger generation = _clipboardFeedbackGeneration;
    sender.enabled = NO;
    _clipboardStatusLabel.text = NSLocalizedStringFromTable(@"clipboard.sending", @"StreamTarget", nil);
    _clipboardStatusLabel.textColor = UIColor.secondaryLabelColor;
    _clipboardStatusLabel.hidden = NO;

    __weak typeof(self) weakSelf = self;
    self.sendClipboardHandler(^(NSString *statusMessage, BOOL isError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SettingsViewController *strongSelf = weakSelf;
            if (strongSelf == nil) {
                return;
            }
            strongSelf->_sendClipboardButton.enabled = YES;
            [strongSelf applyClipboardFeedbackMessage:statusMessage isError:isError generation:generation];
        });
    });
}

- (void)updateClipboardSyncEnabled:(BOOL)enabled statusMessage:(NSString *)message isError:(BOOL)isError {
    _clipboardSyncEnabled = enabled;
    _clipboardStatusMessage = [message copy];
    _clipboardStatusIsError = isError;
    if (!self.isViewLoaded) {
        return;
    }
    if (_clipboardSyncSwitch != nil && _clipboardSyncSwitch.isOn != enabled) {
        [_clipboardSyncSwitch setOn:enabled animated:NO];
    }
    if (_clipboardStatusLabel != nil) {
        _clipboardFeedbackGeneration++;
        _clipboardStatusLabel.text = message;
        _clipboardStatusLabel.textColor = isError ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
        _clipboardStatusLabel.hidden = (message.length == 0);
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self saveSettings];
}

- (void) updateBitrate {
    if (self.streaming) return;
    NSInteger fps = [self getChosenFrameRate];
    NSInteger width = [self getChosenStreamWidth];
    NSInteger height = [self getChosenStreamHeight];
    NSInteger defaultBitrate;
    
    // This logic is shamelessly stolen from Moonlight Qt:
    // https://github.com/moonlight-stream/moonlight-qt/blob/master/app/settings/streamingpreferences.cpp
    
    // Don't scale bitrate linearly beyond 60 FPS. It's definitely not a linear
    // bitrate increase for frame rate once we get to values that high.
    float frameRateFactor = (fps <= 60 ? fps : (sqrtf(fps / 60.f) * 60.f)) / 30.f;

    // TODO: Collect some empirical data to see if these defaults make sense.
    // We're just using the values that the Shield used, as we have for years.
    struct {
        NSInteger pixels;
        int factor;
    } resTable[] = {
        { 640 * 360, 1 },
        { 854 * 480, 2 },
        { 1280 * 720, 5 },
        { 1920 * 1080, 10 },
        { 2560 * 1440, 20 },
        { 3840 * 2160, 40 },
        { -1, -1 }
    };

    // Calculate the resolution factor by linear interpolation of the resolution table
    float resolutionFactor;
    NSInteger pixels = width * height;
    for (int i = 0;; i++) {
        if (pixels == resTable[i].pixels) {
            // We can bail immediately for exact matches
            resolutionFactor = resTable[i].factor;
            break;
        }
        else if (pixels < resTable[i].pixels) {
            if (i == 0) {
                // Never go below the lowest resolution entry
                resolutionFactor = resTable[i].factor;
            }
            else {
                // Interpolate between the entry greater than the chosen resolution (i) and the entry less than the chosen resolution (i-1)
                resolutionFactor = ((float)(pixels - resTable[i-1].pixels) / (resTable[i].pixels - resTable[i-1].pixels)) * (resTable[i].factor - resTable[i-1].factor) + resTable[i-1].factor;
            }
            break;
        }
        else if (resTable[i].pixels == -1) {
            // Never go above the highest resolution entry
            resolutionFactor = resTable[i-1].factor;
            break;
        }
    }

    defaultBitrate = round(resolutionFactor * frameRateFactor) * 1000;
    _bitrate = MIN(defaultBitrate, 100000);
    _confirmedBitrate = _bitrate;
    [self.bitrateSlider setValue:[self getSliderValueForBitrate:_bitrate] animated:YES];
    
    [self updateBitrateText];
}

- (void)framerateChoiceChanged {
    if (self.streaming) {
        _pendingFrameRateCommit = YES;
    }
}

- (void) newResolutionChosen {
    BOOL lastSegmentSelected = [self.resolutionSelector selectedSegmentIndex] + 1 == [self.resolutionSelector numberOfSegments];
    if (lastSegmentSelected) {
        _pendingResolutionCommit = NO;
        [self promptCustomResolutionDialog];
    }
    else {
        if (self.streaming) {
            _pendingResolutionCommit = YES;
        }
        [self updateBitrate];
        [self updateResolutionDisplayViewText];
        _lastSelectedResolutionIndex = [self.resolutionSelector selectedSegmentIndex];
    }
}

- (void) promptCustomResolutionDialog {
    _editingCustomResolution = YES;
    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:@"Enter Custom Resolution" message:nil preferredStyle:UIAlertControllerStyleAlert];

    [alertController addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"Video Width";
        textField.clearButtonMode = UITextFieldViewModeAlways;
        textField.borderStyle = UITextBorderStyleRoundedRect;
        textField.keyboardType = UIKeyboardTypeNumberPad;

        if (self->_resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].width == 0) {
            textField.text = @"";
        }
        else {
            textField.text = [NSString stringWithFormat:@"%d", (int) self->_resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].width];
        }
    }];

    [alertController addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"Video Height";
        textField.clearButtonMode = UITextFieldViewModeAlways;
        textField.borderStyle = UITextBorderStyleRoundedRect;
        textField.keyboardType = UIKeyboardTypeNumberPad;

        if (self->_resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].height == 0) {
            textField.text = @"";
        }
        else {
            textField.text = [NSString stringWithFormat:@"%d", (int) self->_resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].height];
        }
    }];

    [alertController addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSArray * textfields = alertController.textFields;
        UITextField *widthField = textfields[0];
        UITextField *heightField = textfields[1];

        NSInteger rawWidth = [widthField.text integerValue];
        NSInteger rawHeight = [heightField.text integerValue];
        self->_editingCustomResolution = NO;
        self->_pendingResolutionCommit = NO;
        NSInteger width = 0;
        NSInteger height = 0;
        if (!ManualVideoNormalizeResolution(rawWidth,
                                            rawHeight,
                                            256,
                                            [self maxSupportedResolutionDimension],
                                            NO,
                                            &width,
                                            &height)) {
            // Restore the previous selection
            [self.resolutionSelector setSelectedSegmentIndex:self->_lastSelectedResolutionIndex];
            [self refreshSettingsChoices];
            [self saveSettings];
            return;
        }

        self->_resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX] = CGSizeMake(width, height);
        [self updateBitrate];
        [self updateResolutionDisplayViewText];
        self->_lastSelectedResolutionIndex = [self.resolutionSelector selectedSegmentIndex];
        [self settingValueChanged:self.resolutionSelector];
        if (self.streaming && self->_manualVideoAvailable) return;

        UIAlertController *alertController = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"settings.custom_res.title", @"StreamTarget", nil) message:NSLocalizedStringFromTable(@"settings.custom_res.message", @"StreamTarget", nil) preferredStyle:UIAlertControllerStyleAlert];
        [alertController addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alertController animated:YES completion:nil];
    }]];

    [alertController addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        self->_editingCustomResolution = NO;
        self->_pendingResolutionCommit = NO;
        // Restore the previous selection
        [self.resolutionSelector setSelectedSegmentIndex:self->_lastSelectedResolutionIndex];
        [self refreshSettingsChoices];
        [self saveSettings];
    }]];

    [self presentViewController:alertController animated:YES completion:nil];
}

- (void)resolutionDisplayViewTapped:(UITapGestureRecognizer *)sender {
    if (self.streaming) {
        return;
    }
    NSURL *url = [NSURL URLWithString:@"https://moonlight-stream.org/custom-resolution"];
    if ([[UIApplication sharedApplication] canOpenURL:url]) {
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    }
}

- (void)updateResolutionDisplayViewText {
    for (UIView *view in self.resolutionDisplayView.subviews) {
        [view removeFromSuperview];
    }
    UILabel *summary = [[UILabel alloc] init];
    summary.translatesAutoresizingMaskIntoConstraints = NO;
    summary.accessibilityIdentifier = @"settings-resolution-summary";
    summary.text = [NSString stringWithFormat:NSLocalizedStringFromTable(@"settings.host_resolution", @"StreamTarget", nil),
        (long)[self getChosenStreamWidth], (long)[self getChosenStreamHeight]];
    summary.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    summary.adjustsFontForContentSizeCategory = YES;
    summary.numberOfLines = 0;
    summary.textColor = UIColor.secondaryLabelColor;
    [self.resolutionDisplayView addSubview:summary];
    [NSLayoutConstraint activateConstraints:@[
        [summary.leadingAnchor constraintEqualToAnchor:self.resolutionDisplayView.leadingAnchor constant:12],
        [summary.trailingAnchor constraintEqualToAnchor:self.resolutionDisplayView.trailingAnchor constant:-12],
        [summary.topAnchor constraintEqualToAnchor:self.resolutionDisplayView.topAnchor constant:10],
        [summary.bottomAnchor constraintEqualToAnchor:self.resolutionDisplayView.bottomAnchor constant:-10],
    ]];
    [self refreshSettingsChoices];
}

- (void)bitrateSliderInteractionStarted:(UISlider *)sender {
    (void)sender;
    if (self.streaming && self.bitrateInteractionStartedHandler) {
        self.bitrateInteractionStartedHandler();
    }
}

- (void) bitrateSliderMoved {
    NSInteger value = BitrateForSliderValue(self.bitrateSlider.value);
    [self setActiveBitrate:value];
    if (self.streaming) {
        _activeBitrateDirty = YES;
        if (self.bitrateInteractionStartedHandler) {
            self.bitrateInteractionStartedHandler();
        }
    }
    [self updateBitrateText];
}

- (void) remoteBitrateSliderMoved {
    _remoteBitrate = BitrateForSliderValue(_remoteBitrateSlider.value);
    [self updateBitrateText];
}

- (void) updateBitrateText {
    // Display bitrate in Mbps
    if (self.streaming) {
        NSString *key = self.remoteRoute ? @"settings.remote_bitrate_format" : @"settings.lan_bitrate_format";
        NSString *text = [NSString stringWithFormat:NSLocalizedStringFromTable(key, @"StreamTarget", nil), [self activeBitrate] / 1000.];
        [self.bitrateLabel setText:text];
        self.bitrateSlider.accessibilityLabel = text;
    } else {
        NSString *lanText = [NSString stringWithFormat:NSLocalizedStringFromTable(@"settings.lan_bitrate_format", @"StreamTarget", nil), _bitrate / 1000.];
        NSString *remoteText = [NSString stringWithFormat:NSLocalizedStringFromTable(@"settings.remote_bitrate_format", @"StreamTarget", nil), _remoteBitrate / 1000.];
        [self.bitrateLabel setText:lanText];
        self.bitrateSlider.accessibilityLabel = lanText;
        [_remoteBitrateLabel setText:remoteText];
        _remoteBitrateSlider.accessibilityLabel = remoteText;
    }
}

- (NSInteger) getChosenFrameRate {
    NSInteger index = self.framerateSelector.selectedSegmentIndex;
    if (index < 0 || index >= self.framerateSelector.numberOfSegments) {
        return 60;
    }
    NSInteger fps = [[self.framerateSelector titleForSegmentAtIndex:index] integerValue];
    return fps > 0 ? fps : 60;
}

- (uint32_t) getChosenCodecPreference {
    // Auto is always the last segment
    if (self.codecSelector.selectedSegmentIndex == self.codecSelector.numberOfSegments - 1) {
        return CODEC_PREF_AUTO;
    }
    else {
        switch (self.codecSelector.selectedSegmentIndex) {
            case 0:
                return CODEC_PREF_H264;
                
            case 1:
                return CODEC_PREF_HEVC;
                
            case 2:
                return CODEC_PREF_AV1;
                
            default:
                abort();
        }
    }
}

- (NSInteger) getChosenStreamHeight {
    NSInteger index = [self.resolutionSelector selectedSegmentIndex];
    // because the 4k resolution can be removed
    if (index + 1 == [self.resolutionSelector numberOfSegments]) {
        return (NSInteger)_resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].height;
    }
    if (index < 0 || index >= RESOLUTION_TABLE_SIZE) {
        return 0;
    }

    return (NSInteger)_resolutionTable[index].height;
}

- (NSInteger) getChosenStreamWidth {
    NSInteger index = [self.resolutionSelector selectedSegmentIndex];
    // because the 4k resolution can be removed
    if (index + 1 == [self.resolutionSelector numberOfSegments]) {
        return (NSInteger)_resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].width;
    }
    if (index < 0 || index >= RESOLUTION_TABLE_SIZE) {
        return 0;
    }

    return (NSInteger)_resolutionTable[index].width;
}

- (void) saveSettings {
    if (_editingCustomResolution) return;
    DataManager* dataMan = [[DataManager alloc] init];
    if (self.streaming) {
        if (_activeBitrateDirty) {
            _activeBitrateDirty = NO;
            [self setActiveBitrate:[self confirmedActiveBitrate]];
            [self.bitrateSlider setValue:[self getSliderValueForBitrate:[self activeBitrate]] animated:NO];
            [self updateBitrateText];
        }
        [dataMan saveTouchMode:(TouchMode)self.touchModeSelector.selectedSegmentIndex];
        [dataMan saveLiveControls:self.onScreenControlsAvailable ? @(self.onscreenControlSelector.selectedSegmentIndex) : nil
            statistics:@(self.statsOverlaySelector.selectedSegmentIndex == 1)];
        return;
    }
    _confirmedBitrate = _bitrate;
    _confirmedRemoteBitrate = _remoteBitrate;
    NSInteger framerate = [self getChosenFrameRate];
    NSInteger height = [self getChosenStreamHeight];
    NSInteger width = [self getChosenStreamWidth];
    NSInteger bitrate = _bitrate;
    NSInteger onscreenControls = [self.onscreenControlSelector selectedSegmentIndex];
    BOOL optimizeGames = [self.optimizeSettingsSelector selectedSegmentIndex] == 1;
    BOOL multiController = [self.multiControllerSelector selectedSegmentIndex] == 1;
    BOOL swapABXYButtons = [self.swapABXYButtonsSelector selectedSegmentIndex] == 1;
    BOOL audioOnPC = [self.audioOnPCSelector selectedSegmentIndex] == 1;
    uint32_t preferredCodec = [self getChosenCodecPreference];
    BOOL btMouseSupport = [self.btMouseSelector selectedSegmentIndex] == 1;
    BOOL useFramePacing = [self.framePacingSelector selectedSegmentIndex] == 1;
    TouchMode touchMode = (TouchMode)[self.touchModeSelector selectedSegmentIndex];
    BOOL absoluteTouchMode = (touchMode == TouchModeAbsolute);
    BOOL statsOverlay = [self.statsOverlaySelector selectedSegmentIndex] == 1;
    BOOL enableHdr = [self.hdrSelector selectedSegmentIndex] == 1;
    [dataMan saveTouchMode:touchMode];
    [dataMan saveRemoteBitrate:_remoteBitrate];
    [dataMan saveSettingsWithBitrate:bitrate
                           framerate:framerate
                              height:height
                               width:width
                         audioConfig:2 // Stereo
                    onscreenControls:onscreenControls
                       optimizeGames:optimizeGames
                     multiController:multiController
                     swapABXYButtons:swapABXYButtons
                           audioOnPC:audioOnPC
                      preferredCodec:preferredCodec
                      useFramePacing:useFramePacing
                           enableHdr:enableHdr
                      btMouseSupport:btMouseSupport
                   absoluteTouchMode:absoluteTouchMode
                        statsOverlay:statsOverlay];
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    // Dispose of any resources that can be recreated.
}


#pragma mark - Navigation

- (void)prepareForSegue:(UIStoryboardSegue *)segue sender:(id)sender {
}


@end
