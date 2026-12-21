//
//  StreamFrameViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/18/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "StreamFrameViewController.h"
#import "MainFrameViewController.h"
#import "VideoDecoderRenderer.h"
#import "StreamManager.h"
#import "ControllerSupport.h"
#import "DataManager.h"
#import "SLStreamBackgroundStateMachine.h"
#if !TARGET_OS_TV
#import "SettingsSidebar.h"
#import "SLComposeInputBar.h"
#import "SLKeyboardFrameTracker.h"
#import "SLTextInputSender.h"
#import "SideLanternNavigationController.h"
#import "StreamSettingsButton.h"
#import "StreamWorkspaceViewController.h"
#import "ManualVideoController.h"
#import "HttpManager.h"
#import "SLClipboardSyncManager.h"
#import "SLMicForwarder.h"
#import "OnScreenControlsEditorView.h"
#import "SLNetworkRouter.h"
#import "TailscaleState.h"
#import "TailscaleManager.h"
#import "SLEasyTierManager.h"

static BOOL StreamHasTextResponder(UIView *view) {
    if (view.isFirstResponder && [view conformsToProtocol:@protocol(UITextInput)]) return YES;
    for (UIView *child in view.subviews) if (StreamHasTextResponder(child)) return YES;
    return NO;
}

@interface SLMicHudButton : UIButton
@end

@implementation SLMicHudButton {
    UIView *_dotView;
    UIImageView *_iconView;
    UILabel *_titleLabel;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.80];
        self.layer.cornerRadius = 16.0;
        self.layer.borderWidth = 0.75;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        self.accessibilityIdentifier = @"stream-mic-hud-button";

        _dotView = [[UIView alloc] init];
        _dotView.layer.cornerRadius = 3.5;
        _dotView.userInteractionEnabled = NO;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.userInteractionEnabled = NO;

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        _titleLabel.textColor = UIColor.whiteColor;
        _titleLabel.userInteractionEnabled = NO;

        [self addSubview:_dotView];
        [self addSubview:_iconView];
        [self addSubview:_titleLabel];
    }
    return self;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    CGRect expanded = CGRectInset(self.bounds, -6.0, -8.0);
    return CGRectContainsPoint(expanded, point) || [super pointInside:point withEvent:event];
}

- (void)applySnapshot:(SLMicStatusSnapshot *)snap {
    NSString *text = NSLocalizedStringFromTable(@"mic.hud.standby", @"StreamTarget", nil);
    NSString *symbol = @"mic.fill";
    UIColor *dotColor = [UIColor colorWithWhite:0.65 alpha:1.0];
    UIColor *tint = UIColor.whiteColor;
    CGFloat alpha = 0.58;
    UIColor *borderColor = [UIColor colorWithWhite:1.0 alpha:0.18];

    if (snap.uiState == SLMicUiStateDriverMissing) {
        text = NSLocalizedStringFromTable(@"mic.hud.driver_missing", @"StreamTarget", nil);
        symbol = @"exclamationmark.triangle.fill";
        dotColor = UIColor.systemOrangeColor;
        tint = UIColor.systemOrangeColor;
        alpha = 0.88;
        borderColor = [UIColor.systemOrangeColor colorWithAlphaComponent:0.55];
    } else if (snap.uiState == SLMicUiStateError) {
        text = NSLocalizedStringFromTable(@"mic.hud.error", @"StreamTarget", nil);
        symbol = @"exclamationmark.triangle.fill";
        dotColor = UIColor.systemRedColor;
        tint = UIColor.systemRedColor;
        alpha = 0.90;
        borderColor = [UIColor.systemRedColor colorWithAlphaComponent:0.60];
    } else if (snap.uiState == SLMicUiStateMuted || snap.muted) {
        text = NSLocalizedStringFromTable(@"mic.hud.muted", @"StreamTarget", nil);
        symbol = @"mic.slash.fill";
        dotColor = UIColor.systemOrangeColor;
        tint = UIColor.systemOrangeColor;
        alpha = 0.85;
        borderColor = [UIColor.systemOrangeColor colorWithAlphaComponent:0.50];
    } else if (snap.capturing) {
        text = NSLocalizedStringFromTable(@"mic.hud.live", @"StreamTarget", nil);
        symbol = @"mic.fill";
        dotColor = UIColor.systemGreenColor;
        tint = [UIColor colorWithRed:155.0 / 255.0 green:213.0 / 255.0 blue:173.0 / 255.0 alpha:1.0];
        alpha = 0.92;
        borderColor = [UIColor.systemGreenColor colorWithAlphaComponent:0.65];
    }

    _dotView.backgroundColor = dotColor;
    _iconView.image = [UIImage systemImageNamed:symbol];
    _iconView.tintColor = tint;
    _titleLabel.text = text;
    _titleLabel.textColor = tint;
    self.alpha = alpha;
    self.layer.borderColor = borderColor.CGColor;
    self.accessibilityLabel = [NSString stringWithFormat:@"%@: %@",
        NSLocalizedStringFromTable(@"mic.title", @"StreamTarget", nil), text];
    [self sizeToFit];
}

- (CGSize)sizeThatFits:(CGSize)size {
    (void)size;
    CGSize textSize = [_titleLabel sizeThatFits:CGSizeMake(160.0, 20.0)];
    CGFloat width = ceil(10.0 + 7.0 + 5.0 + 15.0 + 5.0 + textSize.width + 12.0);
    return CGSizeMake(MAX(76.0, width), 32.0);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat h = self.bounds.size.height;
    _dotView.frame = CGRectMake(10.0, floor((h - 7.0) * 0.5), 7.0, 7.0);
    _iconView.frame = CGRectMake(CGRectGetMaxX(_dotView.frame) + 5.0, floor((h - 15.0) * 0.5), 15.0, 15.0);
    CGFloat labelX = CGRectGetMaxX(_iconView.frame) + 5.0;
    _titleLabel.frame = CGRectMake(labelX, 0.0, MAX(0.0, self.bounds.size.width - labelX - 10.0), h);
}

@end

@interface UIScrollView (StreamScrollViewGestureDelegate)
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch;
@end

@interface StreamScrollView : UIScrollView
@property (nonatomic, copy) BOOL (^shouldReceiveTouchHandler)(UIGestureRecognizer *gestureRecognizer, UITouch *touch);
@property (nonatomic, copy) BOOL (^gestureShouldBeginHandler)(UIGestureRecognizer *gestureRecognizer);
@end

@implementation StreamScrollView

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if ((gestureRecognizer == self.panGestureRecognizer || gestureRecognizer == self.pinchGestureRecognizer) &&
        self.shouldReceiveTouchHandler && !self.shouldReceiveTouchHandler(gestureRecognizer, touch)) {
        return NO;
    }
    if ([UIScrollView instancesRespondToSelector:@selector(gestureRecognizer:shouldReceiveTouch:)]) {
        return [super gestureRecognizer:gestureRecognizer shouldReceiveTouch:touch];
    }
    return YES;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if ((gestureRecognizer == self.panGestureRecognizer || gestureRecognizer == self.pinchGestureRecognizer) &&
        self.gestureShouldBeginHandler && !self.gestureShouldBeginHandler(gestureRecognizer)) {
        return NO;
    }
    return [super gestureRecognizerShouldBegin:gestureRecognizer];
}

@end
#endif

#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <stdatomic.h>
#include <Limelight.h>

#if TARGET_OS_TV
#import <AVFoundation/AVDisplayCriteria.h>
#import <AVKit/AVDisplayManager.h>
#import <AVKit/UIWindow.h>
#endif

@interface AVDisplayCriteria()
@property(readonly) int videoDynamicRange;
@property(readonly, nonatomic) float refreshRate;
- (id)initWithRefreshRate:(float)arg1 videoDynamicRange:(int)arg2;
@end

@interface StreamFrameViewController () <SLStreamAttemptCallbackReceiver>
@end

@implementation StreamFrameViewController {
    ControllerSupport *_controllerSupport;
    StreamManager *_streamMan;
    TemporarySettings *_settings;
    NSTimer *_inactivityTimer;
    NSTimer *_statsUpdateTimer;
    UITapGestureRecognizer *_menuTapGestureRecognizer;
    UITapGestureRecognizer *_menuDoubleTapGestureRecognizer;
    UITapGestureRecognizer *_playPauseTapGestureRecognizer;
    UITextView *_overlayView;
    UILabel *_stageLabel;
    UILabel *_tipLabel;
    UIActivityIndicatorView *_spinner;
    StreamView *_streamView;
    UIScrollView *_scrollView;
    BOOL _userIsInteracting;
    BOOL _isReturningToMainFrame;
    CGSize _keyboardSize;
    _Atomic NSUInteger _streamAttemptGeneration;
    
#if !TARGET_OS_TV
    UIScreenEdgePanGestureRecognizer *_exitSwipeRecognizer;
    StreamSettingsButton *_settingsFloatButton;
    SLComposeInputBar *_composeInputBar;
    UIView *_controlsSurface;
    SettingsSidebar *_settingsSidebar;
    StreamWorkspaceViewController *_workspace;
    ManualVideoController *_manualVideoController;
    SLClipboardSyncManager *_clipboardSyncManager;
    SLMicForwarder *_micForwarder;
    SLMicHudButton *_micHudButton;
    SLMicStatusSnapshot *_lastMicSnapshot;
    BOOL _shownFirstAutoMicBanner;
    TailscaleRelayUpgradeController *_relayUpgradeController;
    BOOL _observingNetworkRouteForUpgrade;
    UIView *_streamNoticeBanner;
    UILabel *_streamNoticeLabel;
    dispatch_block_t _streamNoticeDismissBlock;
    OnScreenControlsEditorView *_layoutEditorView;
    BOOL _isEditingGamepadLayout;
    BOOL _shouldPromoteOscToFullOnSave;
    BOOL _streamViewWasUserInteractionEnabled;
    BOOL _scrollViewWasUserInteractionEnabled;
    BOOL _streamViewWasFirstResponder;
    BOOL _separateControls;
    BOOL _connectionStarted;
    BOOL _keyboardPanActive;
    BOOL _userAdjustedKeyboardOffset;
    CGFloat _keyboardOverlap;
    UIInterfaceOrientationMask _lockedOrientationMask;
    UIInterfaceOrientation _entryOrientation;
    BOOL _entryWasPortrait;
    BOOL _hasCapturedEntryOrientation;
    BOOL _didForceOrientation;
    BOOL _didRestoreOrientationOnExit;
    SLStreamBackgroundStateMachine *_backgroundStateMachine;
    UIBackgroundTaskIdentifier _backgroundGraceTask;
    dispatch_source_t _backgroundGraceTimer;
    BOOL _overlayGraceArmed;
    BOOL _stopInFlight;
    NSMutableArray<dispatch_block_t> *_pendingStopCompletions;
    UIView *_resumeOverlayView;
    UIActivityIndicatorView *_resumeOverlaySpinner;
    UILabel *_resumeOverlayTitleLabel;
    UILabel *_resumeOverlayDetailLabel;
    UIButton *_resumeRetryButton;
    UIButton *_resumeExitButton;
#if DEBUG && TARGET_OS_SIMULATOR
    UIView *_previewCanvas;
    NSString *_lastPreviewGeometry;
#endif
#endif
}

#if !TARGET_OS_TV
+ (BOOL)shouldRestorePortraitOnExitWithDidForceOrientation:(BOOL)didForceOrientation
                                          entryOrientation:(UIInterfaceOrientation)entryOrientation
                                        currentOrientation:(UIInterfaceOrientation)currentOrientation
                                                     idiom:(UIUserInterfaceIdiom)idiom {
    (void)idiom;
    if (!didForceOrientation || UIInterfaceOrientationIsPortrait(currentOrientation)) {
        return NO;
    }
    return UIInterfaceOrientationIsPortrait(entryOrientation) || entryOrientation == UIInterfaceOrientationUnknown;
}

- (UIWindowScene *)activeWindowScene {
    UIWindowScene *scene = self.view.window.windowScene ?: self.navigationController.view.window.windowScene;
    if (scene != nil) {
        return scene;
    }
    for (UIScene *connectedScene in UIApplication.sharedApplication.connectedScenes) {
        if ([connectedScene isKindOfClass:UIWindowScene.class] &&
            connectedScene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)connectedScene;
        }
    }
    for (UIScene *connectedScene in UIApplication.sharedApplication.connectedScenes) {
        if ([connectedScene isKindOfClass:UIWindowScene.class]) {
            return (UIWindowScene *)connectedScene;
        }
    }
    return nil;
}

- (UIInterfaceOrientation)currentInterfaceOrientation {
    UIWindowScene *scene = [self activeWindowScene];
    if (scene != nil && scene.interfaceOrientation != UIInterfaceOrientationUnknown) {
        return scene.interfaceOrientation;
    }
    CGSize size = self.view.bounds.size;
    if (size.width > 0 && size.height > 0) {
        return size.width < size.height ? UIInterfaceOrientationPortrait : UIInterfaceOrientationLandscapeRight;
    }
    return UIInterfaceOrientationUnknown;
}

- (void)captureEntryOrientationIfNeeded {
    if (_hasCapturedEntryOrientation) {
        return;
    }
    UIInterfaceOrientation orientation = [self currentInterfaceOrientation];
    if (orientation != UIInterfaceOrientationUnknown) {
        _entryOrientation = orientation;
        _entryWasPortrait = UIInterfaceOrientationIsPortrait(orientation);
        _hasCapturedEntryOrientation = YES;
    }
}

#endif

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    _isReturningToMainFrame = NO;
#if !TARGET_OS_TV
    [self captureEntryOrientationIfNeeded];
#endif
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];

#if !TARGET_OS_TV
    [self captureEntryOrientationIfNeeded];
    [[self revealViewController] setPrimaryViewController:self];
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
        [self.navigationController setNeedsUpdateOfSupportedInterfaceOrientations];
        [self.revealViewController setNeedsUpdateOfSupportedInterfaceOrientations];
    }
#endif
}

#if !TARGET_OS_TV
- (BOOL)prefersStatusBarHidden { return YES; }
#endif

#if TARGET_OS_TV
- (void)controllerPauseButtonPressed:(id)sender { }
- (void)controllerPauseButtonDoublePressed:(id)sender {
    Log(LOG_I, @"Menu double-pressed -- backing out of stream");
    [self returnToMainFrame];
}
- (void)controllerPlayPauseButtonPressed:(id)sender {
    Log(LOG_I, @"Play/Pause button pressed -- backing out of stream");
    [self returnToMainFrame];
}
#endif


- (void)viewDidLoad
{
    [super viewDidLoad];

#if TARGET_OS_TV
    [self.navigationController setNavigationBarHidden:YES animated:YES];
#else
    [self captureEntryOrientationIfNeeded];
#endif
    
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    
    _settings = [[[DataManager alloc] init] getSettings];
    
    _stageLabel = [[UILabel alloc] init];
    [_stageLabel setUserInteractionEnabled:NO];
    [_stageLabel setText:[NSString stringWithFormat:@"Starting %@...", self.streamConfig.appName]];
    [_stageLabel sizeToFit];
    _stageLabel.textAlignment = NSTextAlignmentCenter;
    _stageLabel.textColor = [UIColor whiteColor];
    _stageLabel.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2);
    
    _spinner = [[UIActivityIndicatorView alloc] init];
    [_spinner setUserInteractionEnabled:NO];
#if TARGET_OS_TV
    [_spinner setActivityIndicatorViewStyle:UIActivityIndicatorViewStyleWhiteLarge];
#else
    [_spinner setActivityIndicatorViewStyle:UIActivityIndicatorViewStyleWhite];
#endif
    [_spinner sizeToFit];
    [_spinner startAnimating];
    _spinner.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2 - _stageLabel.frame.size.height - _spinner.frame.size.height);
    
    _controllerSupport = [[ControllerSupport alloc] initWithConfig:self.streamConfig delegate:self];
    _inactivityTimer = nil;
    
    _streamView = [[StreamView alloc] initWithFrame:self.view.frame];
    _streamView.accessibilityIdentifier = @"stream-video-area";
    [_streamView setupStreamView:_controllerSupport interactionDelegate:self config:self.streamConfig];
    
#if TARGET_OS_TV
    if (!_menuTapGestureRecognizer || !_menuDoubleTapGestureRecognizer || !_playPauseTapGestureRecognizer) {
        _menuTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPauseButtonPressed:)];
        _menuTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];

        _playPauseTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPlayPauseButtonPressed:)];
        _playPauseTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypePlayPause)];
        
        _menuDoubleTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPauseButtonDoublePressed:)];
        _menuDoubleTapGestureRecognizer.numberOfTapsRequired = 2;
        [_menuTapGestureRecognizer requireGestureRecognizerToFail:_menuDoubleTapGestureRecognizer];
        _menuDoubleTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];
    }
    
    [self.view addGestureRecognizer:_menuTapGestureRecognizer];
    [self.view addGestureRecognizer:_menuDoubleTapGestureRecognizer];
    [self.view addGestureRecognizer:_playPauseTapGestureRecognizer];

#else
    _exitSwipeRecognizer = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(edgeSwiped:)];
    _exitSwipeRecognizer.edges = UIRectEdgeLeft;
    _exitSwipeRecognizer.delaysTouchesBegan = NO;
    _exitSwipeRecognizer.delaysTouchesEnded = NO;
    _exitSwipeRecognizer.delegate = self;
    
    [self.view addGestureRecognizer:_exitSwipeRecognizer];
#endif
    
    _tipLabel = [[UILabel alloc] init];
    [_tipLabel setUserInteractionEnabled:NO];
    
#if TARGET_OS_TV
    [_tipLabel setText:@"Tip: Tap the Play/Pause button on the Apple TV Remote to disconnect from your PC"];
#else
    [_tipLabel setText:NSLocalizedStringFromTable(@"stream.exit_tip", @"StreamTarget", nil)];
#endif
    
    [_tipLabel sizeToFit];
    _tipLabel.textColor = [UIColor whiteColor];
    _tipLabel.textAlignment = NSTextAlignmentCenter;
    _tipLabel.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height * 0.9);
    
#if !TARGET_OS_TV
    _backgroundStateMachine = [[SLStreamBackgroundStateMachine alloc] init];
    _backgroundGraceTask = UIBackgroundTaskInvalid;
    _pendingStopCompletions = [NSMutableArray array];
#endif
    atomic_init(&_streamAttemptGeneration, 1);

    _streamMan = [[StreamManager alloc] initWithConfig:self.streamConfig
                                            renderView:_streamView
                                   connectionCallbacks:[self makeCallbackProxyForGeneration:1]];
#if DEBUG && TARGET_OS_SIMULATOR
    BOOL layoutPreview = [NSProcessInfo.processInfo.arguments containsObject:@"--sidelantern-stream-preview"];
    if (!layoutPreview) {
#endif
        NSOperationQueue* opQueue = [[NSOperationQueue alloc] init];
        [opQueue addOperation:_streamMan];
#if DEBUG && TARGET_OS_SIMULATOR
    }
#endif

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationWillResignActive:)
                                                 name:UIApplicationWillResignActiveNotification
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(applicationDidBecomeActive:)
                                                 name: UIApplicationDidBecomeActiveNotification
                                               object: nil];

    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(applicationDidEnterBackground:)
                                                 name: UIApplicationDidEnterBackgroundNotification
                                               object: nil];
#if !TARGET_OS_TV
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationWillEnterForeground:)
                                                 name:UIApplicationWillEnterForegroundNotification
                                               object:nil];
#endif

#if 0
    // FIXME: This doesn't work reliably on iPad for some reason. Showing and hiding the keyboard
    // several times in a row will not correctly restore the state of the UIScrollView.
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(keyboardWillShow:)
                                                 name: UIKeyboardWillShowNotification
                                               object: nil];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(keyboardWillHide:)
                                                 name: UIKeyboardWillHideNotification
                                               object: nil];
#endif
    
    // Keep the same video surface when changing touch modes during a stream.
#if TARGET_OS_TV
    if (_settings.absoluteTouchMode) {
        _scrollView = [[UIScrollView alloc] initWithFrame:self.view.frame];
#else
    {
        StreamScrollView *streamScrollView = [[StreamScrollView alloc] initWithFrame:self.view.frame];
        __weak typeof(self) weakScrollSelf = self;
        streamScrollView.shouldReceiveTouchHandler = ^BOOL(UIGestureRecognizer *gestureRecognizer, UITouch *touch) {
            StreamFrameViewController *controller = weakScrollSelf;
            if (!controller) return YES;
            return [controller shouldAllowGestureRecognizer:gestureRecognizer forTouch:touch];
        };
        streamScrollView.gestureShouldBeginHandler = ^BOOL(UIGestureRecognizer *gestureRecognizer) {
            StreamFrameViewController *controller = weakScrollSelf;
            if (!controller) return YES;
            return !controller->_isEditingGamepadLayout && ![controller->_streamView hasActiveOnScreenControlTouches];
        };
        _scrollView = streamScrollView;
#endif
#if !TARGET_OS_TV
        [_scrollView.panGestureRecognizer setMinimumNumberOfTouches:2];
        _scrollView.delaysContentTouches = NO;
        _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
#endif
        [_scrollView setShowsHorizontalScrollIndicator:NO];
        [_scrollView setShowsVerticalScrollIndicator:NO];
        [_scrollView setDelegate:self];
        [_scrollView setMaximumZoomScale:10.0f];
#if !TARGET_OS_TV
        [self updateScrollViewGestureState];
#endif

        // Add StreamView inside a UIScrollView for absolute mode
        [_scrollView addSubview:_streamView];
#if TARGET_OS_TV
        [self.view addSubview:_scrollView];
#endif
    }
#if TARGET_OS_TV
    else {
        // Add StreamView directly in relative mode
        [self.view addSubview:_streamView];
    }
#endif

#if !TARGET_OS_TV
    _controlsSurface = [_streamView makeControlsSurface];
    _workspace = [[StreamWorkspaceViewController alloc] initWithVideoSurface:_scrollView ?: _streamView
        renderView:_streamView controlsSurface:_controlsSurface];
    [self addChildViewController:_workspace];
    _workspace.view.frame = self.view.bounds;
    _workspace.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_workspace.view];
    [_workspace didMoveToParentViewController:self];
#endif
    
    [self.view addSubview:_stageLabel];
    [self.view addSubview:_spinner];
    [self.view addSubview:_tipLabel];
#if !TARGET_OS_TV
    _settingsSidebar = [[SettingsSidebar alloc] initWithParent:_workspace.operationsController overlayParent:self];
    _settingsSidebar.onScreenControlsAvailable = (_settings.touchMode == TouchModeRelative);
    _settingsSidebar.remoteRoute = self.streamConfig.remoteRoute;
    __weak typeof(self) weakSelf = self;
    _workspace.layoutChanged = ^{
        StreamFrameViewController *controller = weakSelf;
        if (!controller) return;
        [controller->_streamView cancelTouchInput];
        [controller.view setNeedsLayout];
    };
    _settingsSidebar.settingsChanged = ^{ [weakSelf applyLiveSettings]; };
    _settingsSidebar.rotateScreenHandler = ^{ [weakSelf toggleStreamOrientation]; };
    _settingsSidebar.exitStreamHandler = ^{ [weakSelf returnToMainFrame]; };
    _settingsSidebar.keyboardToggleHandler = ^{ [weakSelf toggleStreamKeyboard]; };
    _settingsSidebar.keyboardShortcutHandler = ^(KeyboardShortcut *shortcut) {
        StreamFrameViewController *controller = weakSelf;
        if (controller) [controller->_streamView sendKeyboardShortcut:shortcut];
    };
    _settingsSidebar.shortcutEditingHandler = ^{
        StreamFrameViewController *controller = weakSelf;
        if (controller) { [controller.view endEditing:YES]; [controller->_streamView hideKeyboard]; }
    };
    _settingsSidebar.customizeGamepadLayoutHandler = ^{ [weakSelf beginEditingGamepadLayout]; };
    [SLKeyboardFrameTracker sharedTracker];
    _composeInputBar = [[SLComposeInputBar alloc] initWithFrame:CGRectZero];
    _composeInputBar.hidden = YES;
    _composeInputBar.preferredHeightDidChange = ^{
        StreamFrameViewController *controller = weakSelf;
        if (!controller) return;
        [controller layoutComposeInputBarAnimated:NO duration:0 options:0];
        [controller updateKeyboardPanAnimated:NO duration:0];
        [controller.view setNeedsLayout];
    };
    [self.view addSubview:_composeInputBar];
    _streamView.composeInputBar = _composeInputBar;
    _streamView.composeModeChanged = ^(BOOL composeModeEnabled) {
        StreamFrameViewController *controller = weakSelf;
        if (!controller) return;
        (void)composeModeEnabled;
        [controller layoutComposeInputBarAnimated:NO duration:0 options:0];
        [controller updateKeyboardPanAnimated:NO duration:0];
        [controller.view setNeedsLayout];
    };
    _streamView.keyboardVisibilityChanged = ^(BOOL visible) {
        StreamFrameViewController *controller = weakSelf;
        if (!controller) return;
        if (visible) [controller->_settingsSidebar close];
        [controller refreshKeyboardState];
        [controller layoutComposeInputBarAnimated:NO duration:0 options:0];
        [controller.view setNeedsLayout];
    };
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(keyboardFrameDidChange:)
                                               name:SLKeyboardFrameDidChangeNotification
                                             object:nil];
    _settingsSidebar.bitrateInteractionStartedHandler = ^{
        StreamFrameViewController *controller = weakSelf;
        if (!controller) return;
        [controller->_relayUpgradeController markUserManuallyAdjustedBitrate];
    };
    _settingsSidebar.videoSettingsChanged = ^(ManualVideoSettings *settings, ManualVideoFields fields) {
        StreamFrameViewController *controller = weakSelf;
        if (!controller) return;
        if (fields & ManualVideoBitrate) {
            [controller->_relayUpgradeController markUserManuallyAdjustedBitrate];
        }
        [controller->_manualVideoController requestSettings:settings fields:fields bitrateBudget:settings.bitrate];
    };
    _settingsSidebar.clipboardSyncEnabled = [SLClipboardSyncManager isClipboardSyncEnabled];
    _settingsSidebar.clipboardSyncChangedHandler = ^(BOOL enabled) {
        [weakSelf handleClipboardSyncToggled:enabled];
    };
    _settingsSidebar.sendClipboardHandler = ^(void (^completion)(NSString *statusMessage, BOOL isError)) {
        [weakSelf handleSendClipboardToHostWithCompletion:completion];
    };
    _settingsSidebar.sendClipboardTextHandler = ^(NSString *text, void (^completion)(NSString *statusMessage, BOOL isError)) {
        [weakSelf handleSendClipboardTextToHost:text completion:completion];
    };
    _settingsSidebar.micModeChangedHandler = ^(SLMicMode mode) {
        [weakSelf handleMicModeChanged:mode];
    };
    _settingsSidebar.micToggleMuteOrManualHandler = ^{
        [weakSelf handleMicToggleMuteOrManual];
    };
    _settingsSidebar.micKeepBluetoothA2DPChangedHandler = ^(BOOL keepA2DP) {
        [weakSelf handleMicKeepBluetoothA2DPChanged:keepA2DP];
    };
    _settingsSidebar.visibilityChanged = ^(BOOL visible) {
        StreamFrameViewController *controller = weakSelf;
        if (controller) {
            [controller->_streamView cancelTouchInput];
            controller->_settingsFloatButton.interactionActive = visible || controller->_userIsInteracting;
            [controller.view setNeedsLayout];
        }
    };
    _settingsFloatButton = [[StreamSettingsButton alloc] initWithFrame:CGRectZero];
    [_settingsFloatButton addTarget:self action:@selector(toggleStreamSettings) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_settingsFloatButton];
    _micHudButton = [[SLMicHudButton alloc] initWithFrame:CGRectZero];
    _micHudButton.hidden = YES;
    [_micHudButton addTarget:self action:@selector(handleMicToggleMuteOrManual) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_micHudButton];
    if (@available(iOS 27.1, *)) {
        // Hinge updates invalidate the custom layout; the geometry itself still
        // comes from the system's division reserved region.
        [self.view addInteraction:[[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction *interaction,
            UIHingeInteractionUpdate *update) {
            [weakSelf.view setNeedsLayout];
#if DEBUG && TARGET_OS_SIMULATOR
            NSLog(@"SideLantern hinge: %@", update.hinge);
#endif
        }]];
    }
#if DEBUG && TARGET_OS_SIMULATOR
    if (layoutPreview) {
        self.view.backgroundColor = UIColor.blackColor;
        _previewCanvas = [[UIView alloc] init];
        _previewCanvas.backgroundColor = [UIColor colorWithRed:0.07 green:0.25 blue:0.29 alpha:1];
        _previewCanvas.accessibilityIdentifier = @"stream-layout-preview";
        [_streamView insertSubview:_previewCanvas atIndex:0];
        UILabel *caption = [[UILabel alloc] init];
        caption.text = NSLocalizedStringFromTable(@"stream.preview", @"StreamTarget", nil);
        caption.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle1];
        caption.textColor = UIColor.whiteColor;
        caption.textAlignment = NSTextAlignmentCenter;
        caption.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_previewCanvas addSubview:caption];
        _stageLabel.hidden = _tipLabel.hidden = YES;
        [_spinner stopAnimating];
        [_streamView applyOnScreenControlsLevel:OnScreenControlsLevelFull];
        [_streamView showOnScreenControls];
    }
#endif
#endif
}

#if !TARGET_OS_TV
- (CGRect)portraitFoldRegion {
    if (@available(iOS 27.1, *)) {
        UIInterfaceOrientation orientation = self.view.window.windowScene.interfaceOrientation;
        if (!UIInterfaceOrientationIsPortrait(orientation)) return CGRectNull;
        for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind
            options:UIViewReservedRegionQueryOptionsIncludeInactive]) {
            CGRect frame = region.frame;
            // A horizontal fold divides the portrait inner display. Include the
            // inactive region so opening the hinge retains the two-area layout.
            if (CGRectGetWidth(frame) > self.view.bounds.size.width * 0.6 &&
                CGRectGetMidY(frame) > self.view.bounds.size.height * 0.2 &&
                CGRectGetMidY(frame) < self.view.bounds.size.height * 0.8) return frame;
        }
    }
    return CGRectNull;
}

- (BOOL)usesBottomSheetSettings {
    if (_workspace) return _workspace.usesBottomSheetSettings;
    if (!CGRectIsNull([self portraitFoldRegion])) return NO;
    CGSize size = self.view.bounds.size;
    if (size.width > 0 && size.height > 0) {
        return size.width < size.height;
    }
    CGSize windowSize = self.view.window.bounds.size;
    if (windowSize.width > 0 && windowSize.height > 0) {
        return windowSize.width < windowSize.height;
    }
    return UIInterfaceOrientationIsPortrait(self.view.window.windowScene.interfaceOrientation);
}

- (CGRect)streamSidebarFrame {
    CGRect fold = [self portraitFoldRegion];
    if (!CGRectIsNull(fold)) {
        if (_workspace) return _workspace.sidebarFrame;
        CGFloat top = CGRectGetMaxY(fold);
        return CGRectMake(0, top, self.view.bounds.size.width, MAX(0, self.view.bounds.size.height - top));
    }
    CGRect bounds = self.view.bounds;
    if ([self usesBottomSheetSettings]) {
        CGFloat maxHeight = MAX(320, bounds.size.height - self.view.safeAreaInsets.top - 48);
        CGFloat sheetHeight = MIN(maxHeight, MAX(480, round(bounds.size.height * 0.68)));
        if (bounds.size.height > 0) sheetHeight = MIN(sheetHeight, bounds.size.height);
        return CGRectMake(CGRectGetMinX(bounds), CGRectGetMaxY(bounds) - sheetHeight, bounds.size.width, sheetHeight);
    }
    if (_workspace) return _workspace.sidebarFrame;
    CGFloat width = MIN(420, bounds.size.width);
    return CGRectMake(bounds.size.width - width, 0, width, bounds.size.height);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect fold = [self portraitFoldRegion];
#if DEBUG && TARGET_OS_SIMULATOR
    if (_previewCanvas) {
        NSString *geometry = [NSString stringWithFormat:@"%ld %@ fold=%@", (long)self.view.window.windowScene.interfaceOrientation,
            NSStringFromCGRect(self.view.bounds), NSStringFromCGRect(fold)];
        if (![_lastPreviewGeometry isEqualToString:geometry]) {
            _lastPreviewGeometry = geometry;
            NSLog(@"SideLantern preview geometry: %@", geometry);
            if (@available(iOS 27.1, *)) {
                for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind
                    options:UIViewReservedRegionQueryOptionsIncludeInactive]) NSLog(@"SideLantern division: %@ active=%d", NSStringFromCGRect(region.frame), region.active);
            }
        }
    }
#endif
    BOOL separate = !CGRectIsNull(fold);
    CGRect workspaceFrame = self.view.bounds;
    _workspace.view.frame = workspaceFrame;
    [_workspace updateLayoutForFoldRegion:fold settingsVisible:_settingsSidebar.visible];
    [self layoutComposeInputBarAnimated:NO duration:0 options:0];
    [self updateKeyboardPanAnimated:NO duration:0];
    CGRect videoFrame = _workspace.videoFrame;
    if (separate != _separateControls) {
        _separateControls = separate;
        [_streamView setSeparateControlsMode:separate];
    }
    BOOL bottomSheet = [self usesBottomSheetSettings];
    _settingsSidebar.bottomSheetMode = bottomSheet;
    [_settingsSidebar layoutInFrame:[self streamSidebarFrame]];
    CGRect buttonArea = separate ? _workspace.operationsFrame : workspaceFrame;
    if (_settingsSidebar.visible && !separate && !bottomSheet) {
        buttonArea.size.width = MAX(0, CGRectGetMinX([self streamSidebarFrame]));
    }
    buttonArea = CGRectIntersection(buttonArea, self.view.safeAreaLayoutGuide.layoutFrame);
    CGRect keyboard = [SLKeyboardFrameTracker.sharedTracker effectiveKeyboardLayoutFrameInView:self.view];
    CGFloat composeHeight = [self visibleComposeInputBarHeight];
    if (_streamView.keyboardVisible && (keyboard.size.height + composeHeight) > self.view.safeAreaInsets.bottom + 1) {
        CGFloat keyboardTop = CGRectGetMinY(keyboard) - composeHeight;
        if (CGRectGetMaxY(buttonArea) > keyboardTop) {
            buttonArea.size.height = MAX(0, keyboardTop - CGRectGetMinY(buttonArea));
            if (buttonArea.size.height < 76) {
                buttonArea = self.view.safeAreaLayoutGuide.layoutFrame;
                buttonArea.size.height = MAX(0, keyboardTop - CGRectGetMinY(buttonArea));
            }
        }
    }
    BOOL resumeOverlayVisible = (_resumeOverlayView != nil && !_resumeOverlayView.hidden);
    _settingsFloatButton.hidden = resumeOverlayVisible || _isEditingGamepadLayout || (_settingsSidebar.visible && (separate || bottomSheet || buttonArea.size.width < 76));
    if (!CGRectIsEmpty(buttonArea)) _settingsFloatButton.movementBounds = buttonArea;
    [self layoutMicHudButtonInButtonArea:buttonArea
                      resumeOverlayVisible:resumeOverlayVisible];
    if (_composeInputBar != nil && !_composeInputBar.hidden) {
        [self.view bringSubviewToFront:_composeInputBar];
    }
    if (_settingsSidebar.view && !bottomSheet) [self.view bringSubviewToFront:_settingsSidebar.view];
    [self layoutStreamNoticeBannerInVideoFrame:videoFrame];
    if (!_micHudButton.hidden) {
        [self.view bringSubviewToFront:_micHudButton];
    }
    [self.view bringSubviewToFront:_settingsFloatButton];
    if (_layoutEditorView != nil) {
        _controlsSurface.hidden = YES;
        _layoutEditorView.separateControlsSurface = separate;
        _layoutEditorView.frame = separate ? _workspace.operationsFrame : workspaceFrame;
        [self.view bringSubviewToFront:_layoutEditorView];
    }
    if (_resumeOverlayView != nil) {
        _resumeOverlayView.frame = self.view.bounds;
        if (!_resumeOverlayView.hidden) {
            [self.view bringSubviewToFront:_resumeOverlayView];
        }
    }
    _stageLabel.center = CGPointMake(CGRectGetMidX(videoFrame), CGRectGetMidY(videoFrame));
    _spinner.center = CGPointMake(CGRectGetMidX(videoFrame), CGRectGetMidY(videoFrame) - 50);
    _tipLabel.center = CGPointMake(CGRectGetMidX(videoFrame), CGRectGetMaxY(videoFrame) - 40);
#if DEBUG && TARGET_OS_SIMULATOR
    if (_previewCanvas) {
        CGFloat aspect = (CGFloat)self.streamConfig.width / MAX(1, self.streamConfig.height);
        CGSize size = _streamView.bounds.size;
        if (size.width > size.height * aspect) size.width = size.height * aspect;
        else size.height = size.width / aspect;
        _previewCanvas.frame = CGRectMake((_streamView.bounds.size.width - size.width) / 2,
            (_streamView.bounds.size.height - size.height) / 2, size.width, size.height);
        _previewCanvas.subviews.firstObject.frame = _previewCanvas.bounds;
    }
#endif
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> _Nonnull context) {
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    } completion:nil];
}

- (void)toggleStreamSettings {
    if (_isEditingGamepadLayout) return;
    if (!_settingsSidebar.visible && _streamView.keyboardVisible) [_streamView hideKeyboard];
    [_streamView cancelTouchInput];
    _settingsSidebar.bottomSheetMode = [self usesBottomSheetSettings];
    _settingsSidebar.remoteRoute = self.streamConfig.remoteRoute;
    [_settingsSidebar showForHost:self.streamConfig.settingsHost frame:[self streamSidebarFrame] streaming:YES];
    [self updateManualVideoUI];
    [self updateClipboardUI];
    [self updateMicUI];
    if (_settingsSidebar.visible) [_manualVideoController refresh];
    [self.view setNeedsLayout];
}

- (BOOL)isEditingGamepadLayout {
    return _isEditingGamepadLayout;
}

- (void)beginEditingGamepadLayout {
    if (_isEditingGamepadLayout) return;
    [_settingsSidebar closeImmediately];
    [_streamView hideKeyboard];
    [_streamView cancelTouchInput];

    OnScreenControlsLevel currentLevel = [_streamView getCurrentOscState];
    OnScreenControlsLevel configuredLevel = (OnScreenControlsLevel)[[[[DataManager alloc] init] getSettings].onscreenControls integerValue];
    _shouldPromoteOscToFullOnSave = (currentLevel != OnScreenControlsLevelFull || configuredLevel < OnScreenControlsLevelFull);

    _streamViewWasUserInteractionEnabled = _streamView.userInteractionEnabled;
    _scrollViewWasUserInteractionEnabled = _scrollView.userInteractionEnabled;
    _streamViewWasFirstResponder = _streamView.isFirstResponder;
    [_streamView resignFirstResponder];
    _streamView.userInteractionEnabled = NO;
    _scrollView.userInteractionEnabled = NO;

    _isEditingGamepadLayout = YES;
    _controlsSurface.hidden = YES;
    _settingsFloatButton.hidden = YES;
    [self updateScrollViewGestureState];

    VirtualGamepadLayout *currentLayout = [_streamView currentVirtualGamepadLayout];
    OnScreenControlsEditorView *editor = [[OnScreenControlsEditorView alloc] initWithLayout:currentLayout
                                                                                   swapABXY:self.streamConfig.swapABXYButtons
                                                                    separateControlsSurface:_separateControls];
    editor.frame = _separateControls ? _workspace.operationsFrame : self.view.bounds;
    editor.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak typeof(self) weakSelf = self;
    editor.onSave = ^(VirtualGamepadLayout *savedLayout) {
        [weakSelf finishEditingGamepadLayoutWithSavedLayout:savedLayout];
    };
    editor.onCancel = ^{
        [weakSelf finishEditingGamepadLayoutWithSavedLayout:nil];
    };
    _layoutEditorView = editor;
    [self.view addSubview:editor];
    [self.view bringSubviewToFront:editor];
    [self.view setNeedsLayout];
}

- (void)cancelEditingGamepadLayout {
    [self finishEditingGamepadLayoutWithSavedLayout:nil];
}

- (void)finishEditingGamepadLayoutWithSavedLayout:(VirtualGamepadLayout *)savedLayout {
    if (!_isEditingGamepadLayout) return;
    _isEditingGamepadLayout = NO;
    [_layoutEditorView removeFromSuperview];
    _layoutEditorView = nil;
    _controlsSurface.hidden = NO;

    _streamView.userInteractionEnabled = _streamViewWasUserInteractionEnabled;
    _scrollView.userInteractionEnabled = _scrollViewWasUserInteractionEnabled;
    BOOL restoreFirstResponder = _streamViewWasFirstResponder;
    _streamViewWasUserInteractionEnabled = NO;
    _scrollViewWasUserInteractionEnabled = NO;
    _streamViewWasFirstResponder = NO;

    if (savedLayout != nil) {
        [[VirtualGamepadLayoutStore sharedStore] saveLayout:savedLayout];
        if (_shouldPromoteOscToFullOnSave && _streamView.touchMode == TouchModeRelative) {
            [[[DataManager alloc] init] saveLiveControls:@(OnScreenControlsLevelFull) statistics:nil];
            [_streamView applyOnScreenControlsLevel:OnScreenControlsLevelFull];
        }
    }
    _shouldPromoteOscToFullOnSave = NO;
    [self updateScrollViewGestureState];
    if (restoreFirstResponder && _streamView.window != nil && !_streamView.isFirstResponder) {
        [_streamView becomeFirstResponder];
    }
    [self.view setNeedsLayout];
}

- (CGFloat)visibleComposeInputBarHeight {
    if (_composeInputBar == nil || _composeInputBar.hidden) {
        return 0;
    }
    CGFloat height = CGRectGetHeight(_composeInputBar.bounds);
    if (height <= 0) {
        height = [_composeInputBar preferredHeightForWidth:CGRectGetWidth(self.view.bounds)];
    }
    return height;
}

- (void)layoutComposeInputBarAnimated:(BOOL)animated duration:(NSTimeInterval)duration options:(UIViewAnimationOptions)options {
    if (_composeInputBar == nil) {
        return;
    }
    BOOL shouldShow = _streamView.composeModeEnabled && (!_composeInputBar.hidden || _composeInputBar.textView.isFirstResponder);
    if (!shouldShow) {
        _composeInputBar.hidden = YES;
        return;
    }
    CGRect bounds = self.view.bounds;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat preferredHeight = [_composeInputBar preferredHeightForWidth:width];
    CGFloat keyboardOverlap = [SLKeyboardFrameTracker.sharedTracker keyboardOverlapInView:self.view];
    SLComposeBarVerticalLayout layout = [SLComposeBarLayoutHelper verticalLayoutForBoundsMaxY:CGRectGetMaxY(bounds)
                                                                                  safeAreaTop:self.view.safeAreaInsets.top
                                                                               safeAreaBottom:self.view.safeAreaInsets.bottom
                                                                              keyboardOverlap:keyboardOverlap
                                                                              preferredHeight:preferredHeight];
    CGRect targetFrame = CGRectMake(CGRectGetMinX(bounds), (CGFloat)layout.originY, width, (CGFloat)layout.height);
    if (animated && duration > 0) {
        [UIView animateWithDuration:duration
                              delay:0
                            options:(options | UIViewAnimationOptionBeginFromCurrentState)
                         animations:^{
            self->_composeInputBar.frame = targetFrame;
            [self->_composeInputBar layoutIfNeeded];
        } completion:nil];
    } else {
        _composeInputBar.frame = targetFrame;
    }
}

- (void)refreshKeyboardState { _settingsSidebar.keyboardVisible = StreamHasTextResponder(self.view); }
- (void)keyboardFrameDidChange:(NSNotification *)notification {
    _keyboardOverlap = [SLKeyboardFrameTracker.sharedTracker keyboardOverlapInView:self.view];
    NSTimeInterval duration = [notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    NSInteger curve = [notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    UIViewAnimationOptions curveOptions = (UIViewAnimationOptions)(curve << 16);
    [self refreshKeyboardState];
    [self layoutComposeInputBarAnimated:(duration > 0) duration:duration options:curveOptions];
    [self updateKeyboardPanAnimated:YES duration:duration];
    [self.view setNeedsLayout];
}
- (void)updateScrollViewGestureState {
    if (_scrollView == nil) return;
    if (_isEditingGamepadLayout) {
        _scrollView.scrollEnabled = NO;
        _scrollView.panGestureRecognizer.enabled = NO;
        _scrollView.pinchGestureRecognizer.enabled = NO;
        return;
    }
    BOOL absoluteMode = (_streamView.touchMode == TouchModeAbsolute);
    BOOL oscVisible = ([_streamView getCurrentOscState] != OnScreenControlsLevelOff);
    BOOL allowKeyboardPan = _keyboardPanActive && !oscVisible && (_streamView.touchMode != TouchModeNative);
    BOOL enablePan = absoluteMode || allowKeyboardPan;
    BOOL enablePinch = absoluteMode;
    _scrollView.scrollEnabled = enablePan;
    _scrollView.panGestureRecognizer.enabled = enablePan;
    _scrollView.pinchGestureRecognizer.enabled = enablePinch;
}

- (void)updateKeyboardPanAnimated:(BOOL)animated duration:(NSTimeInterval)duration {
    if (_scrollView == nil) return;
    BOOL separate = !CGRectIsNull([self portraitFoldRegion]);
    CGFloat overlap = 0;
    if (_streamView.keyboardVisible && !separate) {
        overlap = _keyboardOverlap;
        if (overlap <= 0) {
            overlap = [SLKeyboardFrameTracker.sharedTracker keyboardOverlapInView:self.view];
        }
        CGFloat composeHeight = [self visibleComposeInputBarHeight];
        overlap = (CGFloat)[SLComposeBarLayoutHelper keyboardPanOverlapForKeyboardOverlap:overlap
                                                                           safeAreaBottom:self.view.safeAreaInsets.bottom
                                                                            composeHeight:composeHeight];
    }
    BOOL active = _streamView.keyboardVisible && !separate && overlap > self.view.safeAreaInsets.bottom + 1;
    if (active) {
        _keyboardPanActive = YES;
        [self updateScrollViewGestureState];
        UIEdgeInsets targetInset = UIEdgeInsetsMake(0, 0, overlap, 0);
        BOOL shouldAutoPan = !_userAdjustedKeyboardOffset && _scrollView.zoomScale == 1;
        CGFloat targetOffsetY = _scrollView.contentOffset.y;
        if (shouldAutoPan) {
            CGFloat keyboardTop = CGRectGetMaxY(self.view.bounds) - overlap;
            CGFloat safeTop = self.view.safeAreaInsets.top;
            CGSize videoSize = [_streamView getVideoAreaSize];
            CGFloat videoTopInView = _scrollView.frame.origin.y + (_streamView.bounds.size.height - videoSize.height) * 0.5;
            if (videoTopInView > safeTop + 12) {
                CGFloat availableHeight = MAX(0, keyboardTop - safeTop);
                CGFloat desiredVideoTop = videoSize.height < availableHeight
                    ? safeTop + round((availableHeight - videoSize.height) * 0.5)
                    : safeTop;
                targetOffsetY = MAX(0, MIN(overlap, videoTopInView - desiredVideoTop));
            }
            else if (_streamView.hasLastInteractionPoint) {
                CGFloat focusY = _scrollView.frame.origin.y + _streamView.lastInteractionPoint.y;
                CGFloat targetScreenY = MAX(safeTop + 24, keyboardTop - 56);
                targetOffsetY = focusY > targetScreenY ? MIN(overlap, focusY - targetScreenY) : 0;
            }
            else {
                targetOffsetY = 0;
            }
        }
        void (^applyPan)(void) = ^{
            self->_scrollView.contentInset = targetInset;
            if (shouldAutoPan) {
                self->_scrollView.contentOffset = CGPointMake(self->_scrollView.contentOffset.x, targetOffsetY);
            }
        };
        if (animated && duration > 0) {
            [UIView animateWithDuration:duration delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:applyPan completion:nil];
        }
        else {
            applyPan();
        }
    }
    else if (_keyboardPanActive) {
        _keyboardPanActive = NO;
        _userAdjustedKeyboardOffset = NO;
        _keyboardOverlap = 0;
        [self updateScrollViewGestureState];
        void (^resetPan)(void) = ^{
            self->_scrollView.contentInset = UIEdgeInsetsZero;
            if (self->_scrollView.zoomScale == 1) {
                self->_scrollView.contentOffset = CGPointZero;
            }
        };
        if (animated) {
            NSTimeInterval resetDuration = duration > 0 ? duration : 0.25;
            [UIView animateWithDuration:resetDuration delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:resetPan completion:nil];
        }
        else {
            resetPan();
        }
    }
    else {
        [self updateScrollViewGestureState];
    }
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView == _scrollView && _keyboardPanActive) {
        _userAdjustedKeyboardOffset = YES;
    }
}
- (void)toggleStreamKeyboard {
    if (StreamHasTextResponder(self.view)) { [self.view endEditing:YES]; [_streamView hideKeyboard]; }
    else [_streamView showKeyboard];
    [self refreshKeyboardState];
}

- (BOOL)shouldAllowGestureRecognizer:(UIGestureRecognizer *)gestureRecognizer forTouch:(UITouch *)touch {
    if (_isEditingGamepadLayout || (_resumeOverlayView != nil && !_resumeOverlayView.hidden)) {
        return NO;
    }
    if ([_streamView shouldOnScreenControlsClaimTouch:touch] || [_streamView hasActiveOnScreenControlTouches]) {
        return NO;
    }
    if (_controlsSurface != nil && !_controlsSurface.hidden &&
        [touch respondsToSelector:@selector(view)] && [touch.view isDescendantOfView:_controlsSurface]) {
        return NO;
    }
    if (_composeInputBar != nil && !_composeInputBar.hidden &&
        [touch respondsToSelector:@selector(view)] && [touch.view isDescendantOfView:_composeInputBar]) {
        return NO;
    }
    if (_micHudButton != nil && !_micHudButton.hidden &&
        [touch respondsToSelector:@selector(view)] && [touch.view isDescendantOfView:_micHudButton]) {
        return NO;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (_isEditingGamepadLayout || (_resumeOverlayView != nil && !_resumeOverlayView.hidden)) return NO;
    // A drag starting on the docked button, mic badge, compose bar, or an interactive virtual gamepad control must not trigger exit.
    if (gestureRecognizer == _exitSwipeRecognizer) {
        if ([touch respondsToSelector:@selector(view)] && [touch.view isDescendantOfView:_settingsFloatButton]) return NO;
        if (_micHudButton != nil && !_micHudButton.hidden &&
            [touch respondsToSelector:@selector(view)] && [touch.view isDescendantOfView:_micHudButton]) return NO;
        if (_composeInputBar != nil && !_composeInputBar.hidden &&
            [touch respondsToSelector:@selector(view)] && [touch.view isDescendantOfView:_composeInputBar]) return NO;
        if (_settingsSidebar.visible) return NO;
        if ([_streamView hasActiveInteractiveOnScreenControlTouches] || [_streamView isTouchOnInteractiveOnScreenControl:touch]) return NO;
    }
    return YES;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (_isEditingGamepadLayout || (_resumeOverlayView != nil && !_resumeOverlayView.hidden)) return NO;
    if (gestureRecognizer == _exitSwipeRecognizer) {
        if ([_streamView hasActiveInteractiveOnScreenControlTouches]) return NO;
    }
    return YES;
}

- (void)applyLiveSettings {
    TemporarySettings *settings = [[[DataManager alloc] init] getSettings];
    if (_streamView.touchMode != settings.touchMode) {
        [_streamView applyTouchMode:settings.touchMode];
        [_scrollView setZoomScale:1 animated:NO];
        _scrollView.contentOffset = CGPointZero;
        [self.view setNeedsLayout];
    }
    _settings.touchMode = settings.touchMode;
    _settings.absoluteTouchMode = settings.absoluteTouchMode;
    _settingsSidebar.onScreenControlsAvailable = (settings.touchMode == TouchModeRelative);
    [_streamView applyOnScreenControlsLevel:(settings.touchMode != TouchModeRelative) ? OnScreenControlsLevelOff :
        (OnScreenControlsLevel)settings.onscreenControls.integerValue];
    [self updateScrollViewGestureState];
    if (_connectionStarted && settings.statsOverlay && _statsUpdateTimer == nil) {
        _statsUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1 target:self
            selector:@selector(updateStatsOverlay) userInfo:nil repeats:YES];
    }
    else if (!settings.statsOverlay && _statsUpdateTimer != nil) {
        [_statsUpdateTimer invalidate];
        _statsUpdateTimer = nil;
        [self updateOverlayText:nil];
    }
}

- (void)startManualVideo {
    if (!self.streamConfig.manualVideoEnabled) {
        [self updateManualVideoUI];
        return;
    }
    HttpManager *manager = [[HttpManager alloc] initWithAddress:self.streamConfig.host httpsPort:self.streamConfig.httpsPort serverCert:self.streamConfig.serverCert];
    manager.remoteRoute = self.streamConfig.remoteRoute;
    _manualVideoController = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^completion)(ManualVideoResponse *)) {
        if (settings != nil) {
            Log(LOG_I, @"Manual video POST: session=%@ %ldx%ld@%ld %ld kbps",
                identifier, (long)settings.width, (long)settings.height, (long)settings.frameRate, (long)settings.bitrate);
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            ManualVideoResponse *response = [[ManualVideoResponse alloc] init];
            [manager executeRequestSynchronously:[HttpRequest requestForResponse:response
                withUrlRequest:[manager newManualVideoRequestForSession:identifier settings:settings]]];
            if (settings != nil || response.statusCode != 200 || ![response.state isEqualToString:@"idle"]) {
                Log(LOG_I, @"Manual video reply: method=%@ http=%ld status=%ld state=%@ reason=%@ %ldx%ld@%ld %ld kbps",
                    settings ? @"POST" : @"GET",
                    (long)response.httpStatusCode,
                    (long)response.statusCode,
                    response.state ?: @"",
                    response.reason ?: @"",
                    (long)response.settings.width,
                    (long)response.settings.height,
                    (long)response.settings.frameRate,
                    (long)response.settings.bitrate);
            }
            dispatch_async(dispatch_get_main_queue(), ^{ completion(response); });
        });
    } schedule:nil];
    _manualVideoController.operationTimeout = self.streamConfig.remoteRoute ? 35 : 20;
    __weak typeof(self) weakSelf = self;
    _manualVideoController.stateChanged = ^(ManualVideoController *controller) {
        StreamFrameViewController *stream = weakSelf;
        if (stream == nil) return;
        if (controller.available) {
            [stream->_relayUpgradeController markManualVideoReady];
        }
        ManualVideoSettings *settings = controller.response.settings;
        if (controller.response.validSession) {
            if ((controller.appliedFields & ManualVideoBitrate) && controller.appliedBitrateBudget > 0) {
                BOOL wasAutoRestore = stream->_relayUpgradeController.restoreInFlight &&
                                      !stream->_relayUpgradeController.userManuallyAdjustedBitrate &&
                                      controller.appliedBitrateBudget == stream->_relayUpgradeController.savedTargetRemoteBitrateKbps;
                stream.streamConfig.bitRate = (int)controller.appliedBitrateBudget;
                if (wasAutoRestore) {
                    stream.streamConfig.relayBitrateCapped = NO;
                    [stream->_relayUpgradeController markRestoreSucceeded];
                    [stream showStreamNoticeToast:NSLocalizedStringFromTable(@"stream.direct_quality_restored", @"StreamTarget", nil)];
                } else {
                    [[[DataManager alloc] init] saveVideoBitrate:controller.appliedBitrateBudget
                                                  forRemoteRoute:stream.streamConfig.remoteRoute];
                }
            }
            if (controller.appliedFields & ManualVideoResolution) {
                stream.streamConfig.width = (int)settings.width;
                stream.streamConfig.height = (int)settings.height;
                [stream->_streamMan updateVideoWidth:(int)settings.width height:(int)settings.height];
            }
            stream.streamConfig.frameRate = (int)settings.frameRate;
            [stream->_streamMan updateVideoFrameRate:(int)settings.frameRate bitrate:stream.streamConfig.bitRate];
            ManualVideoFields fields = controller.appliedFields & ~ManualVideoBitrate;
            if (fields) [[[DataManager alloc] init] saveVideoWidth:fields & ManualVideoResolution ? @(settings.width) : nil
                height:fields & ManualVideoResolution ? @(settings.height) : nil
                framerate:fields & ManualVideoFrameRate ? @(settings.frameRate) : nil
                bitrate:nil];
        }
        if ((controller.state == ManualVideoFailed ||
             controller.state == ManualVideoUnavailable ||
             (controller.state == ManualVideoReady && !(controller.appliedFields & ManualVideoBitrate))) &&
            stream->_relayUpgradeController.restoreInFlight) {
            [stream->_relayUpgradeController markRestoreFailed];
        }
        [stream updateManualVideoUI];
    };
    [_manualVideoController refreshWithBitrateBudget:MAX(500, self.streamConfig.bitRate)
        audioChannels:CHANNEL_COUNT_FROM_AUDIO_CONFIGURATION(self.streamConfig.audioConfiguration)];
}

- (SLClipboardSyncManager *)ensureClipboardSyncManager {
    if (_clipboardSyncManager != nil) {
        return _clipboardSyncManager;
    }
    if (self.streamConfig.host.length == 0 || self.streamConfig.serverCert.length == 0) {
        return nil;
    }
    HttpManager *http = [[HttpManager alloc] initWithAddress:self.streamConfig.host
                                                   httpsPort:self.streamConfig.httpsPort
                                                  serverCert:self.streamConfig.serverCert];
    http.remoteRoute = self.streamConfig.remoteRoute;
    NSURLSession *session = [http newClipboardSession];
    SLClipboardSyncManager *manager = [[SLClipboardSyncManager alloc] initWithTransport:^SLClipboardCancelBlock _Nullable(
        NSString *method,
        uint64_t sinceRevision,
        BOOL metaOnly,
        NSString * _Nullable text,
        void (^completion)(SLClipboardResponse *response)) {
        NSURLRequest *request = nil;
        if ([method isEqualToString:@"PUT"]) {
            SLClipboardPayloadValidationResult validation = SLClipboardPayloadValid;
            request = [http newClipboardPutRequestWithText:text validationResult:&validation];
        } else {
            request = [http newClipboardGetRequestSince:sinceRevision metaOnly:metaOnly];
        }
        NSURLSessionDataTask *task = [http performClipboardRequest:request session:session completion:completion];
        if (task == nil) {
            return nil;
        }
        __weak NSURLSessionDataTask *weakTask = task;
        return ^{
            [weakTask cancel];
        };
    }];
    manager.cleanupHandler = ^{
        [session invalidateAndCancel];
    };
    __weak typeof(self) weakSelf = self;
    manager.stateChangedHandler = ^(SLClipboardSyncState state) {
        (void)state;
        [weakSelf updateClipboardUI];
    };
    _clipboardSyncManager = manager;
    return manager;
}

- (void)startClipboardSync {
    SLClipboardSyncManager *manager = [self ensureClipboardSyncManager];
    if (manager != nil && [SLClipboardSyncManager isClipboardSyncEnabled]) {
        [manager start];
    }
    [self updateClipboardUI];
}

- (void)stopClipboardSync {
    [_clipboardSyncManager invalidate];
    _clipboardSyncManager = nil;
}

- (void)handleClipboardSyncToggled:(BOOL)enabled {
    [SLClipboardSyncManager setClipboardSyncEnabled:enabled];
    if (enabled) {
        if (_connectionStarted) {
            [[self ensureClipboardSyncManager] start];
        }
    } else {
        [_clipboardSyncManager stop];
    }
    [self updateClipboardUI];
}

- (void)completeClipboardSendWithResult:(SLClipboardSendResult)result
                             completion:(void (^)(NSString *statusMessage, BOOL isError))completion {
    NSString *key = @"clipboard.status.failed";
    BOOL isError = YES;
    switch (result) {
        case SLClipboardSendResultSent:
            key = @"clipboard.status.sent";
            isError = NO;
            break;
        case SLClipboardSendResultUnchanged:
            key = @"clipboard.status.unchanged";
            isError = NO;
            break;
        case SLClipboardSendResultEmpty:
            key = @"clipboard.status.empty";
            break;
        case SLClipboardSendResultTooLarge:
            key = @"clipboard.status.too_large";
            break;
        case SLClipboardSendResultInvalidPayload:
            key = @"clipboard.status.invalid";
            break;
        case SLClipboardSendResultHostDisabled:
            key = @"clipboard.status.host_disabled";
            break;
        case SLClipboardSendResultUnsupported:
            key = @"clipboard.status.unsupported";
            break;
        case SLClipboardSendResultNoActiveStream:
            key = @"clipboard.status.no_active_stream";
            break;
        case SLClipboardSendResultFailed:
            key = @"clipboard.status.failed";
            break;
    }
    completion(NSLocalizedStringFromTable(key, @"StreamTarget", nil), isError);
}

- (void)handleSendClipboardToHostWithCompletion:(void (^)(NSString *statusMessage, BOOL isError))completion {
    if (completion == nil) {
        return;
    }
    if (!_connectionStarted) {
        completion(NSLocalizedStringFromTable(@"clipboard.status.no_active_stream", @"StreamTarget", nil), YES);
        return;
    }
    SLClipboardSyncManager *manager = [self ensureClipboardSyncManager];
    if (manager == nil) {
        completion(NSLocalizedStringFromTable(@"clipboard.status.failed", @"StreamTarget", nil), YES);
        return;
    }
    __weak typeof(self) weakSelf = self;
    [manager sendCurrentPasteboardToHostWithCompletion:^(SLClipboardSendResult result) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf != nil) {
            [strongSelf completeClipboardSendWithResult:result completion:completion];
        }
    }];
}

- (void)handleSendClipboardTextToHost:(NSString *)text
                           completion:(void (^)(NSString *statusMessage, BOOL isError))completion {
    if (completion == nil) {
        return;
    }
    if (!_connectionStarted) {
        completion(NSLocalizedStringFromTable(@"clipboard.status.no_active_stream", @"StreamTarget", nil), YES);
        return;
    }
    SLClipboardSyncManager *manager = [self ensureClipboardSyncManager];
    if (manager == nil) {
        completion(NSLocalizedStringFromTable(@"clipboard.status.failed", @"StreamTarget", nil), YES);
        return;
    }
    __weak typeof(self) weakSelf = self;
    [manager sendTextToHost:text completion:^(SLClipboardSendResult result) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf != nil) {
            [strongSelf completeClipboardSendWithResult:result completion:completion];
        }
    }];
}

- (void)updateClipboardUI {
    BOOL enabled = [SLClipboardSyncManager isClipboardSyncEnabled];
    NSString *statusMessage = nil;
    BOOL isError = NO;
    SLClipboardSyncState state = _clipboardSyncManager ? _clipboardSyncManager.state : SLClipboardSyncStateStopped;
    if (state == SLClipboardSyncStateHostDisabled) {
        statusMessage = NSLocalizedStringFromTable(@"clipboard.status.host_disabled", @"StreamTarget", nil);
        isError = YES;
    } else if (state == SLClipboardSyncStateUnsupported) {
        statusMessage = NSLocalizedStringFromTable(@"clipboard.status.unsupported", @"StreamTarget", nil);
        isError = YES;
    }
    [_settingsSidebar updateClipboardSyncEnabled:enabled statusMessage:statusMessage isError:isError];
}

- (void)startMicForwarding {
    if (_micForwarder != nil || self.streamConfig.host.length == 0 || self.streamConfig.serverCert.length == 0) {
        return;
    }
    _shownFirstAutoMicBanner = NO;
    SLMicForwarder *forwarder = [[SLMicForwarder alloc] initWithHostAddress:self.streamConfig.host
                                                                  httpsPort:self.streamConfig.httpsPort
                                                                 serverCert:self.streamConfig.serverCert
                                                                remoteRoute:self.streamConfig.remoteRoute];
    __weak typeof(self) weakSelf = self;
    forwarder.statusChangedHandler = ^(SLMicStatusSnapshot *snapshot) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (snapshot.firstAutoBanner && !strongSelf->_shownFirstAutoMicBanner) {
            strongSelf->_shownFirstAutoMicBanner = YES;
            [strongSelf showStreamNoticeToast:NSLocalizedStringFromTable(@"mic.toast.first_auto", @"StreamTarget", nil)];
        }
        [strongSelf updateMicUIWithSnapshot:snapshot];
    };
    _micForwarder = forwarder;
    [forwarder start];
    [self updateMicUI];
}

- (void)stopMicForwarding {
    [_micForwarder stop];
    _micForwarder = nil;
    _shownFirstAutoMicBanner = NO;
    [self updateMicUIWithSnapshot:nil];
}

- (void)handleMicModeChanged:(SLMicMode)mode {
    [_micForwarder setMode:mode];
    [self updateMicUI];
}

- (void)handleMicToggleMuteOrManual {
    [_micForwarder toggleMuteOrManual];
    [self updateMicUI];
}

- (void)handleMicKeepBluetoothA2DPChanged:(BOOL)keepA2DP {
    [_micForwarder setKeepBluetoothA2DP:keepA2DP];
}

- (void)updateMicUI {
    [self updateMicUIWithSnapshot:_micForwarder ? _micForwarder.statusSnapshot : nil];
}

- (void)updateMicUIWithSnapshot:(SLMicStatusSnapshot *)snapshot {
    SLMicStatusSnapshot *previous = _lastMicSnapshot;
    BOOL visualChanged = (previous == nil && snapshot != nil) ||
                         (previous != nil && snapshot == nil) ||
                         (previous != nil && snapshot != nil &&
                          (previous.supported != snapshot.supported ||
                           previous.hostEnabled != snapshot.hostEnabled ||
                           previous.mode != snapshot.mode ||
                           previous.uiState != snapshot.uiState ||
                           previous.capturing != snapshot.capturing ||
                           previous.muted != snapshot.muted ||
                           previous.driverReady != snapshot.driverReady ||
                           previous.errorReason != snapshot.errorReason));
    _lastMicSnapshot = [snapshot copy];
    [_settingsSidebar updateMicStatusSnapshot:snapshot];
    if (visualChanged) {
        if (_micHudButton != nil && snapshot != nil) {
            [_micHudButton applySnapshot:snapshot];
        }
        [self.view setNeedsLayout];
    }
}

- (void)layoutMicHudButtonInButtonArea:(CGRect)buttonArea resumeOverlayVisible:(BOOL)resumeOverlayVisible {
    if (_micHudButton == nil) {
        return;
    }
    SLMicStatusSnapshot *snap = _lastMicSnapshot ?: (_micForwarder ? _micForwarder.statusSnapshot : nil);
    BOOL shouldShow = !resumeOverlayVisible &&
                      !_isEditingGamepadLayout &&
                      !_settingsSidebar.visible &&
                      snap != nil &&
                      snap.supported &&
                      snap.hostEnabled &&
                      snap.mode != SLMicModeOff &&
                      !CGRectIsEmpty(buttonArea);
    _micHudButton.hidden = !shouldShow;
    if (!shouldShow) {
        return;
    }
    CGSize micSize = [_micHudButton sizeThatFits:buttonArea.size];
    BOOL settingsOnLeft = !_settingsFloatButton.hidden && (_settingsFloatButton.center.x < CGRectGetMidX(buttonArea));
    CGFloat micX = settingsOnLeft
        ? (CGRectGetMaxX(buttonArea) - micSize.width - 12.0)
        : (CGRectGetMinX(buttonArea) + 12.0);
    CGFloat micY = CGRectGetMinY(buttonArea) + 12.0;
    CGRect candidate = CGRectMake(floor(micX), floor(micY), micSize.width, micSize.height);
    if (_overlayView != nil && !_overlayView.hidden && CGRectIntersectsRect(candidate, _overlayView.frame)) {
        candidate.origin.y = floor(CGRectGetMaxY(_overlayView.frame) + 8.0);
    }
    _micHudButton.frame = candidate;
}

- (void)relayBitrateCappedFromBitrate:(int)originalBitrateKbps toBitrate:(int)cappedBitrateKbps {
    [self relayBitrateCappedFromBitrate:originalBitrateKbps
                              toBitrate:cappedBitrateKbps
                          forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)relayBitrateCappedFromBitrate:(int)originalBitrateKbps
                            toBitrate:(int)cappedBitrateKbps
                        forGeneration:(NSUInteger)generation {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isStreamAttemptGenerationCurrent:generation]) {
            return;
        }
        self.streamConfig.relayBitrateCapped = YES;
        self.streamConfig.savedTargetRemoteBitrateKbps = originalBitrateKbps;
        self.streamConfig.bitRate = cappedBitrateKbps;
        [self showStreamNoticeToast:NSLocalizedStringFromTable(@"stream.relay_bitrate_capped", @"StreamTarget", nil)];
    });
}

- (void)showStreamNoticeToast:(NSString *)message {
    if (message.length == 0) return;
    if (_streamNoticeBanner == nil) {
        _streamNoticeBanner = [[UIView alloc] init];
        _streamNoticeBanner.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.84];
        _streamNoticeBanner.layer.cornerRadius = 16.0;
        _streamNoticeBanner.layer.borderWidth = 0.5;
        _streamNoticeBanner.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        _streamNoticeBanner.userInteractionEnabled = NO;
        _streamNoticeBanner.alpha = 0.0;
        _streamNoticeBanner.hidden = YES;
        _streamNoticeBanner.accessibilityIdentifier = @"stream-network-toast";

        _streamNoticeLabel = [[UILabel alloc] init];
        _streamNoticeLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        _streamNoticeLabel.textColor = UIColor.whiteColor;
        _streamNoticeLabel.numberOfLines = 0;
        _streamNoticeLabel.textAlignment = NSTextAlignmentCenter;
        _streamNoticeLabel.userInteractionEnabled = NO;
        [_streamNoticeBanner addSubview:_streamNoticeLabel];
        [self.view addSubview:_streamNoticeBanner];
    }
    if (_streamNoticeDismissBlock != nil) {
        dispatch_block_cancel(_streamNoticeDismissBlock);
        _streamNoticeDismissBlock = nil;
    }
    _streamNoticeLabel.text = message;
    _streamNoticeBanner.hidden = NO;
    CGRect videoFrame = _workspace ? _workspace.videoFrame : self.view.bounds;
    [self layoutStreamNoticeBannerInVideoFrame:videoFrame];
    [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self->_streamNoticeBanner.alpha = 1.0;
    } completion:nil];

    __weak typeof(self) weakSelf = self;
    dispatch_block_t dismiss = dispatch_block_create(0, ^{
        [weakSelf hideStreamNoticeToastAnimated:YES];
    });
    _streamNoticeDismissBlock = dismiss;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), dismiss);
}

- (void)hideStreamNoticeToastAnimated:(BOOL)animated {
    if (_streamNoticeDismissBlock != nil) {
        dispatch_block_cancel(_streamNoticeDismissBlock);
        _streamNoticeDismissBlock = nil;
    }
    if (_streamNoticeBanner == nil || _streamNoticeBanner.hidden) return;
    if (!animated) {
        _streamNoticeBanner.alpha = 0.0;
        _streamNoticeBanner.hidden = YES;
        return;
    }
    [UIView animateWithDuration:0.28 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self->_streamNoticeBanner.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (finished && self->_streamNoticeBanner.alpha <= 0.01) {
            self->_streamNoticeBanner.hidden = YES;
        }
    }];
}

- (void)layoutStreamNoticeBannerInVideoFrame:(CGRect)videoFrame {
    if (_streamNoticeBanner == nil || _streamNoticeBanner.hidden) return;
    CGRect container = CGRectIsEmpty(videoFrame) ? self.view.bounds : videoFrame;
    CGFloat maxWidth = MAX(120.0, MIN(420.0, container.size.width - 32.0));
    CGSize textSize = [_streamNoticeLabel sizeThatFits:CGSizeMake(maxWidth - 28.0, 120.0)];
    CGFloat bannerWidth = MIN(maxWidth, ceil(textSize.width) + 28.0);
    CGFloat bannerHeight = MAX(32.0, ceil(textSize.height) + 16.0);
    CGFloat topY = MAX(CGRectGetMinY(container) + 14.0, self.view.safeAreaInsets.top + 12.0);
    if (_overlayView != nil && !_overlayView.hidden) {
        topY = MAX(topY, CGRectGetMaxY(_overlayView.frame) + 8.0);
    }
    _streamNoticeBanner.frame = CGRectMake(floor(CGRectGetMidX(container) - bannerWidth * 0.5),
                                           floor(topY),
                                           bannerWidth,
                                           bannerHeight);
    _streamNoticeLabel.frame = CGRectInset(_streamNoticeBanner.bounds, 14.0, 8.0);
    if (_settingsSidebar.view != nil && _settingsSidebar.view.superview == self.view) {
        [self.view insertSubview:_streamNoticeBanner belowSubview:_settingsSidebar.view];
    } else {
        [self.view bringSubviewToFront:_streamNoticeBanner];
    }
}

- (void)setupRelayUpgradeObserverIfNeeded {
    if (!self.streamConfig.relayBitrateCapped ||
        self.streamConfig.savedTargetRemoteBitrateKbps <= self.streamConfig.bitRate ||
        self.streamConfig.remoteTargetIP.length == 0) {
        return;
    }
    [self showStreamNoticeToast:NSLocalizedStringFromTable(@"stream.relay_bitrate_capped", @"StreamTarget", nil)];
    [_relayUpgradeController invalidate];
    __weak typeof(self) weakSelf = self;
    _relayUpgradeController = [[TailscaleRelayUpgradeController alloc]
        initWithSavedTargetBitrateKbps:self.streamConfig.savedTargetRemoteBitrateKbps
                              schedule:nil
                        restoreHandler:^(NSInteger targetBitrateKbps) {
        StreamFrameViewController *controller = weakSelf;
        if (controller == nil) {
            return;
        }
        if (controller->_isReturningToMainFrame ||
            controller->_manualVideoController == nil ||
            !controller->_manualVideoController.available) {
            [controller->_relayUpgradeController markRestoreFailed];
            return;
        }
        ManualVideoSettings *current = controller->_manualVideoController.response.settings;
        if (current == nil || !current.valid) {
            [controller->_relayUpgradeController markRestoreFailed];
            return;
        }
        ManualVideoSettings *restored = [[ManualVideoSettings alloc] initWithWidth:current.width
                                                                            height:current.height
                                                                         frameRate:current.frameRate
                                                                           bitrate:targetBitrateKbps];
        Log(LOG_I, @"Overlay route upgraded to direct P2P; restoring remote bitrate to %ld kbps", (long)targetBitrateKbps);
        [controller->_manualVideoController requestSettings:restored
                                                     fields:ManualVideoBitrate
                                              bitrateBudget:targetBitrateKbps];
        if (controller->_manualVideoController.state != ManualVideoApplying &&
            controller->_relayUpgradeController.restoreInFlight) {
            [controller->_relayUpgradeController markRestoreFailed];
        }
    }];
    if (_manualVideoController.available) {
        [_relayUpgradeController markManualVideoReady];
    }
    if (!_observingNetworkRouteForUpgrade) {
        _observingNetworkRouteForUpgrade = YES;
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(handleNetworkRouteUpdatedForUpgrade)
                                                   name:SLNetworkRouterDidUpdateStateNotification
                                                 object:nil];
    }
    [self handleNetworkRouteUpdatedForUpgrade];
}

- (void)handleNetworkRouteUpdatedForUpgrade {
    if (_relayUpgradeController == nil || _isReturningToMainFrame) return;
    NSString *mode = [SLNetworkRouter.sharedRouter connectionModeForHostUUID:self.streamConfig.settingsHost.uuid
                                                                    targetIP:self.streamConfig.remoteTargetIP];
    [_relayUpgradeController handleConnectionMode:mode];
}

- (void)teardownRelayUpgradeObserver {
    [_relayUpgradeController invalidate];
    _relayUpgradeController = nil;
    if (_observingNetworkRouteForUpgrade) {
        _observingNetworkRouteForUpgrade = NO;
        [NSNotificationCenter.defaultCenter removeObserver:self
                                                      name:SLNetworkRouterDidUpdateStateNotification
                                                    object:nil];
    }
    [self hideStreamNoticeToastAnimated:NO];
}

- (void)updateManualVideoUI {
    NSString *message = nil;
    BOOL isError = NO;
    if (_manualVideoController == nil) {
        if (_connectionStarted && !self.streamConfig.manualVideoEnabled) {
            message = ManualVideoErrorText(@"unavailable");
        }
    }
    else if (_manualVideoController.state == ManualVideoLoading || _manualVideoController.state == ManualVideoApplying) {
        message = _manualVideoController.statusText;
    }
    else if (_manualVideoController.state == ManualVideoFailed) {
        message = _manualVideoController.statusText;
        isError = YES;
    }
    else if (_manualVideoController.state == ManualVideoUnavailable) {
        message = _manualVideoController.statusText;
        isError = _manualVideoController.response.validSession;
    }
    [_settingsSidebar updateManualVideoSettings:_manualVideoController.response.settings
                                      available:_manualVideoController.available
                                       updating:_manualVideoController.state == ManualVideoApplying
                                        message:message
                                        isError:isError
                         confirmedBitrateBudget:self.streamConfig.bitRate];
}
#endif

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return _streamView;
}

- (void)willMoveToParentViewController:(UIViewController *)parent {
    // Only cleanup when we're being destroyed
    if (parent == nil) {
#if !TARGET_OS_TV
        [_backgroundStateMachine onUserExit];
        [self cancelBackgroundGraceTimer];
        [self endBackgroundGraceTask];
        [self hideResumeOverlay];
        BOOL inBackground = (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
        [self disarmOverlayBackgroundGraceWithStillInBackground:inBackground];
        if (!_didRestoreOrientationOnExit) {
            [self restoreOrientationOnExit];
        } else {
            _lockedOrientationMask = 0;
        }
        [_manualVideoController cancel];
        [self stopClipboardSync];
        [self teardownRelayUpgradeObserver];
        [self cancelEditingGamepadLayout];
        [_settingsSidebar closeImmediately];
        [_streamView cancelTouchInput];
#endif
        [_controllerSupport cleanup];
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        [_streamMan stopStream];
        _streamMan = nil;
        if (_inactivityTimer != nil) {
            [_inactivityTimer invalidate];
            _inactivityTimer = nil;
        }
        [[NSNotificationCenter defaultCenter] removeObserver:self];
    }
}

#if !TARGET_OS_TV
- (void)dealloc {
    [self cancelBackgroundGraceTimer];
    [self endBackgroundGraceTask];
    [self disarmOverlayBackgroundGraceWithStillInBackground:NO];
}
#endif

#if 0
- (void)keyboardWillShow:(NSNotification *)notification {
    _keyboardSize = [[[notification userInfo] objectForKey:UIKeyboardFrameBeginUserInfoKey] CGRectValue].size;

    [UIView animateWithDuration:0.3 animations:^{
        CGRect frame = self->_scrollView.frame;
        frame.size.height -= self->_keyboardSize.height;
        self->_scrollView.frame = frame;
    }];
}

-(void)keyboardWillHide:(NSNotification *)notification {
    // NOTE: UIKeyboardFrameEndUserInfoKey returns a different keyboard size
    // than UIKeyboardFrameBeginUserInfoKey, so it's unsuitable for use here
    // to undo the changes made by keyboardWillShow.
    
    [UIView animateWithDuration:0.3 animations:^{
        CGRect frame = self->_scrollView.frame;
        frame.size.height += self->_keyboardSize.height;
        self->_scrollView.frame = frame;
    }];
}
#endif

- (void)updateStatsOverlay {
    NSString* overlayText = [self->_streamMan getStatsOverlayText];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateOverlayText:overlayText];
    });
}

- (void)updateOverlayText:(NSString*)text {
    if (_overlayView == nil) {
        _overlayView = [[UITextView alloc] init];
#if !TARGET_OS_TV
        [_overlayView setEditable:NO];
#endif
        [_overlayView setUserInteractionEnabled:NO];
        [_overlayView setSelectable:NO];
        [_overlayView setScrollEnabled:NO];
        
        // HACK: If not using stats overlay, center the text
        if (_statsUpdateTimer == nil) {
            [_overlayView setTextAlignment:NSTextAlignmentCenter];
        }
        
        [_overlayView setTextColor:[UIColor lightGrayColor]];
        [_overlayView setBackgroundColor:[UIColor blackColor]];
#if TARGET_OS_TV
        [_overlayView setFont:[UIFont systemFontOfSize:24]];
#else
        [_overlayView setFont:[UIFont systemFontOfSize:12]];
#endif
        [_overlayView setAlpha:0.5];
        [self.view addSubview:_overlayView];
    }
    
    if (text != nil) {
        // We set our bounds to the maximum width in order to work around a bug where
        // sizeToFit interacts badly with the UITextView's line breaks, causing the
        // width to get smaller and smaller each time as more line breaks are inserted.
        [_overlayView setBounds:CGRectMake(self.view.frame.origin.x,
                                           _overlayView.frame.origin.y,
                                           self.view.frame.size.width,
                                           _overlayView.frame.size.height)];
        [_overlayView setText:text];
        [_overlayView sizeToFit];
        [_overlayView setCenter:CGPointMake(self.view.frame.size.width / 2, _overlayView.frame.size.height / 2)];
        [_overlayView setHidden:NO];
    }
    else {
        [_overlayView setHidden:YES];
    }
#if !TARGET_OS_TV
    if (_streamNoticeBanner != nil && !_streamNoticeBanner.hidden) {
        [self layoutStreamNoticeBannerInVideoFrame:_workspace ? _workspace.videoFrame : self.view.bounds];
    }
#endif
}

#if !TARGET_OS_TV
- (void)notifyOrientationHierarchyChanged {
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
        [self.navigationController setNeedsUpdateOfSupportedInterfaceOrientations];
        [self.revealViewController setNeedsUpdateOfSupportedInterfaceOrientations];
        UIViewController *root = self.view.window.rootViewController;
        if (root != nil && root != self && root != self.navigationController && root != self.revealViewController) {
            [root setNeedsUpdateOfSupportedInterfaceOrientations];
        }
    }
}

- (void)toggleStreamOrientation {
    [self captureEntryOrientationIfNeeded];
    UIWindowScene *scene = [self activeWindowScene];
    UIInterfaceOrientation current = [self currentInterfaceOrientation];
    BOOL isLandscape = UIInterfaceOrientationIsLandscape(current) ||
        (current == UIInterfaceOrientationUnknown && self.view.bounds.size.width > self.view.bounds.size.height);
    _didForceOrientation = YES;
    _lockedOrientationMask = isLandscape ? UIInterfaceOrientationMaskPortrait : UIInterfaceOrientationMaskLandscape;
    if (@available(iOS 16.0, *)) {
        [self notifyOrientationHierarchyChanged];
        if (scene != nil) {
            UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:_lockedOrientationMask];
            [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError * _Nonnull error) {
                Log(LOG_W, @"Rotate stream screen failed: %@", error);
            }];
        }
    } else {
        UIInterfaceOrientation target = isLandscape ? UIInterfaceOrientationPortrait : UIInterfaceOrientationLandscapeRight;
        [UIDevice.currentDevice setValue:@(target) forKey:@"orientation"];
        [UIViewController attemptRotationToDeviceOrientation];
    }
}

- (void)restoreOrientationOnExit {
    if (_didRestoreOrientationOnExit) {
        _lockedOrientationMask = 0;
        return;
    }
    _didRestoreOrientationOnExit = YES;
    _lockedOrientationMask = 0;
    [self notifyOrientationHierarchyChanged];

    UIInterfaceOrientation current = [self currentInterfaceOrientation];
    UIInterfaceOrientation entry = _hasCapturedEntryOrientation ? _entryOrientation : UIInterfaceOrientationUnknown;
    BOOL shouldRestorePortrait = [StreamFrameViewController shouldRestorePortraitOnExitWithDidForceOrientation:_didForceOrientation
                                                                                              entryOrientation:entry
                                                                                            currentOrientation:current
                                                                                                         idiom:UIDevice.currentDevice.userInterfaceIdiom];
    if (!shouldRestorePortrait) {
        return;
    }

    BOOL deferredToNavigationController = NO;
    if ([self.navigationController isKindOfClass:SideLanternNavigationController.class] &&
        [self.navigationController.viewControllers.firstObject isKindOfClass:MainFrameViewController.class] &&
        self.navigationController.viewControllers.firstObject != self) {
        [(SideLanternNavigationController *)self.navigationController schedulePortraitRestoreOnMainFrameReturn];
        deferredToNavigationController = YES;
    }

    // Avoid firing duplicate overlapping geometry updates while popping to MainFrameViewController,
    // or requesting geometry updates while backgrounded (SideLanternNavigationController restores on active).
    if (deferredToNavigationController || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        return;
    }

    if (@available(iOS 16.0, *)) {
        UIWindowScene *scene = [self activeWindowScene];
        if (scene != nil) {
            UIWindowSceneGeometryPreferencesIOS *prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskPortrait];
            [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError * _Nonnull error) {
                Log(LOG_W, @"Restore portrait orientation failed: %@", error);
            }];
        }
    } else {
        [UIDevice.currentDevice setValue:@(UIInterfaceOrientationPortrait) forKey:@"orientation"];
        [UIViewController attemptRotationToDeviceOrientation];
    }
}
#pragma mark - Two-Tier Background Continuity & Auto-Resume

- (void)armOverlayBackgroundGrace {
    if (_overlayGraceArmed) {
        return;
    }
    _overlayGraceArmed = YES;
    [[TailscaleManager sharedManager] beginStreamBackgroundGrace];
    [[SLEasyTierManager sharedManager] beginStreamBackgroundGrace];
}

- (void)disarmOverlayBackgroundGraceWithStillInBackground:(BOOL)stillInBackground {
    if (!_overlayGraceArmed) {
        return;
    }
    _overlayGraceArmed = NO;
    [[TailscaleManager sharedManager] endStreamBackgroundGraceWithStillInBackground:stillInBackground];
    [[SLEasyTierManager sharedManager] endStreamBackgroundGraceWithStillInBackground:stillInBackground];
}

- (void)startBackgroundGraceTimerAndTask {
    [self cancelBackgroundGraceTimer];
    if (_backgroundGraceTask == UIBackgroundTaskInvalid) {
        __weak typeof(self) weakSelf = self;
        _backgroundGraceTask = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"SideLanternStreamGrace"
                                                                            expirationHandler:^{
            void (^expireBlock)(void) = ^{
                StreamFrameViewController *strongSelf = weakSelf;
                if (strongSelf == nil) {
                    return;
                }
                Log(LOG_I, @"iOS background task expired early during stream grace");
                [strongSelf handleBackgroundTaskExpired];
                // Always end the background task promptly inside expirationHandler so iOS never terminates us.
                [strongSelf endBackgroundGraceTask];
            };
            if ([NSThread isMainThread]) {
                expireBlock();
            } else {
                dispatch_sync(dispatch_get_main_queue(), expireBlock);
            }
        }];
    }

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    uint64_t delayNs = (uint64_t)(_backgroundStateMachine.graceTimeoutSeconds * (double)NSEC_PER_SEC);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs),
                              DISPATCH_TIME_FOREVER,
                              200 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        [strongSelf cancelBackgroundGraceTimer];
        [strongSelf handleBackgroundGraceTimeout];
    });
    _backgroundGraceTimer = timer;
    dispatch_resume(timer);
}

- (void)cancelBackgroundGraceTimer {
    if (_backgroundGraceTimer != nil) {
        dispatch_source_cancel(_backgroundGraceTimer);
        _backgroundGraceTimer = nil;
    }
}

- (void)endBackgroundGraceTask {
    if (_backgroundGraceTask != UIBackgroundTaskInvalid) {
        UIBackgroundTaskIdentifier taskId = _backgroundGraceTask;
        _backgroundGraceTask = UIBackgroundTaskInvalid;
        [[UIApplication sharedApplication] endBackgroundTask:taskId];
    }
}

- (void)stopCurrentStreamSerializedWithCompletion:(void (^)(void))completion {
    if (completion != nil) {
        [_pendingStopCompletions addObject:[completion copy]];
    }
    StreamManager *stoppingMan = _streamMan;
    _streamMan = nil;
    if (stoppingMan == nil) {
        if (!_stopInFlight) {
            NSArray<dispatch_block_t> *callbacks = [_pendingStopCompletions copy];
            [_pendingStopCompletions removeAllObjects];
            for (dispatch_block_t block in callbacks) {
                block();
            }
        }
        return;
    }

    _stopInFlight = YES;
    __weak typeof(self) weakSelf = self;
    [stoppingMan stopStreamWithCompletion:^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        strongSelf->_stopInFlight = NO;
        NSArray<dispatch_block_t> *callbacks = [strongSelf->_pendingStopCompletions copy];
        [strongSelf->_pendingStopCompletions removeAllObjects];
        for (dispatch_block_t block in callbacks) {
            block();
        }
    }];
}

- (void)teardownLiveStreamHelpers {
    _connectionStarted = NO;
    [_streamView cancelPendingTextInput];
    [_manualVideoController cancel];
    _manualVideoController = nil;
    [self stopClipboardSync];
    [self stopMicForwarding];
    [self teardownRelayUpgradeObserver];
    [_statsUpdateTimer invalidate];
    _statsUpdateTimer = nil;
    [self updateOverlayText:nil];
}

- (void)beginSerializedBackgroundTeardown {
    [self advanceStreamAttemptGeneration];
    [self teardownLiveStreamHelpers];
    [UIApplication sharedApplication].idleTimerDisabled = NO;

    __weak typeof(self) weakSelf = self;
    [self stopCurrentStreamSerializedWithCompletion:^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        SLStreamBackgroundTransition *transition = [strongSelf->_backgroundStateMachine onStopComplete];
        [strongSelf applyBackgroundTransition:transition];
        if (strongSelf->_backgroundStateMachine.state == SLStreamBackgroundStateBackgroundSuspended ||
            strongSelf->_backgroundStateMachine.state == SLStreamBackgroundStateExiting) {
            [strongSelf endBackgroundGraceTask];
        }
    }];
}

- (void)handleBackgroundGraceTimeout {
    Log(LOG_I, @"Background grace timer expired; tearing down stream cleanly");
    SLStreamBackgroundTransition *transition = [_backgroundStateMachine onGraceTimeout];
    [self applyBackgroundTransition:transition];
}

- (void)handleBackgroundTaskExpired {
    SLStreamBackgroundTransition *transition = [_backgroundStateMachine onBackgroundTaskExpired];
    [self applyBackgroundTransition:transition];
}

- (void)handleForegroundReturn {
    if (_isReturningToMainFrame) {
        return;
    }
    SLStreamBackgroundTransition *transition = [_backgroundStateMachine onDidEnterForeground];
    [self applyBackgroundTransition:transition];
}

- (void)applyBackgroundTransition:(SLStreamBackgroundTransition *)transition {
    SLStreamBackgroundAction actions = transition.actions;
    if (actions == SLStreamBackgroundActionNone) {
        return;
    }

    if (actions & SLStreamBackgroundActionCancelGraceTimer) {
        [self cancelBackgroundGraceTimer];
        if (!(actions & SLStreamBackgroundActionBeginTeardown)) {
            [self endBackgroundGraceTask];
        }
    }

    if (actions & SLStreamBackgroundActionPauseMedia) {
        [_statsUpdateTimer invalidate];
        _statsUpdateTimer = nil;
        [_clipboardSyncManager pause];
        [_micForwarder pauseForBackground];
        [_streamMan pauseMediaForBackground];
    }

    if (actions & SLStreamBackgroundActionStartGraceTimer) {
        [self startBackgroundGraceTimerAndTask];
    }

    if (actions & SLStreamBackgroundActionResumeMedia) {
        [UIApplication sharedApplication].idleTimerDisabled = YES;
        [_streamMan resumeMediaFromBackground];
        if (_connectionStarted && [SLClipboardSyncManager isClipboardSyncEnabled]) {
            [_clipboardSyncManager resume];
        }
        if (_connectionStarted) {
            [_micForwarder resumeFromBackground];
        }
        [self applyLiveSettings];
        [self hideResumeOverlay];
    }

    if (actions & SLStreamBackgroundActionHideResumeOverlay) {
        [self hideResumeOverlay];
    }

    if (actions & SLStreamBackgroundActionShowResumeOverlay) {
        [self showResumeOverlayLoading];
    }

    if (actions & SLStreamBackgroundActionReleaseOverlayGrace) {
        BOOL stillInBackground = (transition.state == SLStreamBackgroundStateBackgroundStopping) ||
                                 (transition.state == SLStreamBackgroundStateBackgroundSuspended) ||
                                 (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
        [self disarmOverlayBackgroundGraceWithStillInBackground:stillInBackground];
    }

    if (actions & SLStreamBackgroundActionBeginTeardown) {
        [self beginSerializedBackgroundTeardown];
    }

    if (actions & SLStreamBackgroundActionStartResume) {
        [self endBackgroundGraceTask];
        [self disarmOverlayBackgroundGraceWithStillInBackground:NO];
        [self startAutoResumeAttempt];
    }

    if (actions & SLStreamBackgroundActionShowErrorOverlay) {
        [self showResumeOverlayErrorWithMessage:nil];
    }

    if (actions & SLStreamBackgroundActionExitStream) {
        [self endBackgroundGraceTask];
        [self returnToMainFrame];
    }
}

- (void)startAutoResumeAttempt {
    if (_isReturningToMainFrame || _backgroundStateMachine.state != SLStreamBackgroundStateResuming) {
        return;
    }

    NSUInteger attemptGeneration = [self advanceStreamAttemptGeneration];

    [self showResumeOverlayLoading];
    _stageLabel.hidden = YES;
    _tipLabel.hidden = YES;
    [_spinner stopAnimating];
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    __weak typeof(self) weakSelf = self;
    void (^launchFreshStream)(void) = ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil ||
            strongSelf->_isReturningToMainFrame ||
            ![strongSelf isStreamAttemptGenerationCurrent:attemptGeneration] ||
            strongSelf->_backgroundStateMachine.state != SLStreamBackgroundStateResuming) {
            return;
        }

        if (strongSelf.streamConfig.relayBitrateCapped && strongSelf.streamConfig.savedTargetRemoteBitrateKbps > 0) {
            strongSelf.streamConfig.bitRate = strongSelf.streamConfig.savedTargetRemoteBitrateKbps;
            strongSelf.streamConfig.relayBitrateCapped = NO;
        }
        strongSelf.streamConfig.rtspSessionUrl = nil;

        StreamManager *freshManager = [[StreamManager alloc] initWithConfig:strongSelf.streamConfig
                                                                 renderView:strongSelf->_streamView
                                                        connectionCallbacks:[strongSelf makeCallbackProxyForGeneration:attemptGeneration]];
        strongSelf->_streamMan = freshManager;
        NSOperationQueue *opQueue = [[NSOperationQueue alloc] init];
        [opQueue addOperation:freshManager];
    };

    void (^ensureOverlayAndLaunch)(void) = ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil ||
            strongSelf->_isReturningToMainFrame ||
            ![strongSelf isStreamAttemptGenerationCurrent:attemptGeneration] ||
            strongSelf->_backgroundStateMachine.state != SLStreamBackgroundStateResuming) {
            return;
        }

        SLNetworkRouter *router = SLNetworkRouter.sharedRouter;
        NSString *hostUUID = strongSelf.streamConfig.settingsHost.uuid;
        NSString *targetIP = strongSelf.streamConfig.remoteTargetIP;
        if (targetIP.length == 0) {
            targetIP = [router targetIPForStreamAddress:strongSelf.streamConfig.host hostUUID:hostUUID];
        }
        BOOL isRemoteOverlay = strongSelf.streamConfig.remoteRoute ||
                               [router isAnyProviderProxyingLoopbackAddress:strongSelf.streamConfig.host] ||
                               [router isActiveLoopbackAddress:strongSelf.streamConfig.host];
        id<SLMeshProvider> provider = isRemoteOverlay
            ? [router providerForHostUUID:hostUUID targetIP:targetIP]
            : nil;

        if (provider != nil && provider.enabled) {
            [provider recoverIfNeededWithCompletion:^(NSError * _Nullable error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    StreamFrameViewController *recoveredSelf = weakSelf;
                    if (recoveredSelf == nil ||
                        recoveredSelf->_isReturningToMainFrame ||
                        ![recoveredSelf isStreamAttemptGenerationCurrent:attemptGeneration] ||
                        recoveredSelf->_backgroundStateMachine.state != SLStreamBackgroundStateResuming) {
                        return;
                    }
                    if (error != nil) {
                        Log(LOG_W, @"Overlay route recovery failed during auto-resume: %@", error.localizedDescription);
                        [recoveredSelf handleAutoResumeFailureWithMessage:error.localizedDescription];
                        return;
                    }
                    launchFreshStream();
                });
            }];
            return;
        }

        launchFreshStream();
    };

    if (_stopInFlight) {
        [_pendingStopCompletions addObject:[ensureOverlayAndLaunch copy]];
    } else {
        ensureOverlayAndLaunch();
    }
}

- (void)handleAutoResumeFailureWithMessage:(NSString *)message {
    SLStreamBackgroundTransition *transition = [_backgroundStateMachine onResumeFailed];
    if (transition.errorSuppressed) {
        [self applyBackgroundTransition:transition];
        return;
    }
    if (transition.actions & SLStreamBackgroundActionShowErrorOverlay) {
        [self advanceStreamAttemptGeneration];
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        [self teardownLiveStreamHelpers];
        [self stopCurrentStreamSerializedWithCompletion:nil];
        [self showResumeOverlayErrorWithMessage:message];
    }
}

- (void)ensureResumeOverlayView {
    if (_resumeOverlayView != nil) {
        return;
    }

    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.hidden = YES;
    overlay.accessibilityIdentifier = @"stream-resume-overlay";

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.94];
    card.layer.cornerRadius = 18.0;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    [overlay addSubview:card];

    _resumeOverlaySpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _resumeOverlaySpinner.color = UIColor.whiteColor;
    _resumeOverlaySpinner.hidesWhenStopped = YES;

    _resumeOverlayTitleLabel = [[UILabel alloc] init];
    _resumeOverlayTitleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    _resumeOverlayTitleLabel.adjustsFontForContentSizeCategory = YES;
    _resumeOverlayTitleLabel.textColor = UIColor.whiteColor;
    _resumeOverlayTitleLabel.textAlignment = NSTextAlignmentCenter;
    _resumeOverlayTitleLabel.numberOfLines = 0;

    _resumeOverlayDetailLabel = [[UILabel alloc] init];
    _resumeOverlayDetailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _resumeOverlayDetailLabel.adjustsFontForContentSizeCategory = YES;
    _resumeOverlayDetailLabel.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    _resumeOverlayDetailLabel.textAlignment = NSTextAlignmentCenter;
    _resumeOverlayDetailLabel.numberOfLines = 0;
    _resumeOverlayDetailLabel.hidden = YES;

    UIButton *retryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *retryConfig = [UIButtonConfiguration filledButtonConfiguration];
    retryConfig.title = NSLocalizedStringFromTable(@"stream.resume.retry", @"StreamTarget", nil);
    retryConfig.baseBackgroundColor = [UIColor colorWithRed:42.0 / 255.0 green:128.0 / 255.0 blue:92.0 / 255.0 alpha:1.0];
    retryConfig.baseForegroundColor = UIColor.whiteColor;
    retryConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 18, 10, 18);
    retryButton.configuration = retryConfig;
    retryButton.accessibilityIdentifier = @"stream-resume-retry-button";
    [retryButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [retryButton addTarget:self action:@selector(resumeOverlayRetryTapped) forControlEvents:UIControlEventTouchUpInside];
    retryButton.hidden = YES;
    _resumeRetryButton = retryButton;

    UIButton *exitButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *exitConfig = [UIButtonConfiguration tintedButtonConfiguration];
    exitConfig.title = NSLocalizedStringFromTable(@"stream.resume.exit", @"StreamTarget", nil);
    exitConfig.baseBackgroundColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    exitConfig.baseForegroundColor = UIColor.whiteColor;
    exitConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 18, 10, 18);
    exitButton.configuration = exitConfig;
    exitButton.accessibilityIdentifier = @"stream-resume-exit-button";
    [exitButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [exitButton addTarget:self action:@selector(resumeOverlayExitTapped) forControlEvents:UIControlEventTouchUpInside];
    _resumeExitButton = exitButton;

    UIStackView *buttonStack = [[UIStackView alloc] initWithArrangedSubviews:@[retryButton, exitButton]];
    buttonStack.axis = UILayoutConstraintAxisHorizontal;
    buttonStack.spacing = 12;
    buttonStack.distribution = UIStackViewDistributionFillEqually;

    UIStackView *cardStack = [[UIStackView alloc] initWithArrangedSubviews:@[
        _resumeOverlaySpinner,
        _resumeOverlayTitleLabel,
        _resumeOverlayDetailLabel,
        buttonStack,
    ]];
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    cardStack.axis = UILayoutConstraintAxisVertical;
    cardStack.alignment = UIStackViewAlignmentFill;
    cardStack.spacing = 14;
    [card addSubview:cardStack];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:overlay.safeAreaLayoutGuide.leadingAnchor constant:24],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:overlay.safeAreaLayoutGuide.trailingAnchor constant:-24],
        [card.widthAnchor constraintLessThanOrEqualToConstant:340],
        [card.widthAnchor constraintGreaterThanOrEqualToConstant:240],

        [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:22],
        [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20],
        [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
    ]];

    _resumeOverlayView = overlay;
    [self.view addSubview:overlay];
}

- (void)showResumeOverlayLoading {
    [self ensureResumeOverlayView];
    [_settingsSidebar closeImmediately];
    _resumeOverlayTitleLabel.text = NSLocalizedStringFromTable(@"stream.resume.reconnecting", @"StreamTarget", nil);
    _resumeOverlayDetailLabel.text = nil;
    _resumeOverlayDetailLabel.hidden = YES;
    _resumeRetryButton.hidden = YES;
    [_resumeOverlaySpinner startAnimating];
    _resumeOverlayView.frame = self.view.bounds;
    _resumeOverlayView.hidden = NO;
    [self.view bringSubviewToFront:_resumeOverlayView];
    [self.view setNeedsLayout];
}

- (void)showResumeOverlayErrorWithMessage:(NSString *)message {
    [self ensureResumeOverlayView];
    [_settingsSidebar closeImmediately];
    [_resumeOverlaySpinner stopAnimating];
    _resumeOverlayTitleLabel.text = NSLocalizedStringFromTable(@"stream.resume.failed_title", @"StreamTarget", nil);
    NSString *detail = message.length > 0
        ? message
        : NSLocalizedStringFromTable(@"stream.resume.failed_detail", @"StreamTarget", nil);
    _resumeOverlayDetailLabel.text = detail;
    _resumeOverlayDetailLabel.hidden = NO;
    _resumeRetryButton.hidden = NO;
    _resumeOverlayView.frame = self.view.bounds;
    _resumeOverlayView.hidden = NO;
    [self.view bringSubviewToFront:_resumeOverlayView];
    [self.view setNeedsLayout];
}

- (void)hideResumeOverlay {
    if (_resumeOverlayView == nil) {
        return;
    }
    [_resumeOverlaySpinner stopAnimating];
    _resumeOverlayView.hidden = YES;
    [self.view setNeedsLayout];
}

- (void)resumeOverlayRetryTapped {
    SLStreamBackgroundTransition *transition = [_backgroundStateMachine onRetryRequested];
    [self applyBackgroundTransition:transition];
}

- (void)resumeOverlayExitTapped {
    [self returnToMainFrame];
}
#endif

- (NSUInteger)currentStreamAttemptGeneration {
    return atomic_load(&_streamAttemptGeneration);
}

- (NSUInteger)advanceStreamAttemptGeneration {
    return atomic_fetch_add(&_streamAttemptGeneration, 1) + 1;
}

- (BOOL)isStreamAttemptGenerationCurrent:(NSUInteger)generation {
    return atomic_load(&_streamAttemptGeneration) == generation;
}

- (id<ConnectionCallbacks>)makeCallbackProxyForGeneration:(NSUInteger)generation {
    return [[SLStreamAttemptCallbackProxy alloc] initWithReceiver:self attemptGeneration:generation];
}

- (void)syncActiveStreamConfigFromManager {
    StreamConfiguration *snapshot = [_streamMan copyConfigSnapshot];
    if (snapshot == nil) {
        return;
    }
    self.streamConfig.appVersion = snapshot.appVersion;
    self.streamConfig.gfeVersion = snapshot.gfeVersion;
    self.streamConfig.sideLanternMode = snapshot.sideLanternMode;
    self.streamConfig.manualVideoEnabled = snapshot.manualVideoEnabled;
    self.streamConfig.remoteTargetIP = snapshot.remoteTargetIP;
    self.streamConfig.relayBitrateCapped = snapshot.relayBitrateCapped;
    self.streamConfig.savedTargetRemoteBitrateKbps = snapshot.savedTargetRemoteBitrateKbps;
    self.streamConfig.bitRate = snapshot.bitRate;
    self.streamConfig.rtspSessionUrl = snapshot.rtspSessionUrl;
}

- (void) returnToMainFrame {
    if (_isReturningToMainFrame) {
        return;
    }
    _isReturningToMainFrame = YES;
    [self advanceStreamAttemptGeneration];
#if !TARGET_OS_TV
    [_backgroundStateMachine onUserExit];
    [self cancelBackgroundGraceTimer];
    [self endBackgroundGraceTask];
    [self hideResumeOverlay];
    BOOL inBackground = (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
    [self disarmOverlayBackgroundGraceWithStillInBackground:inBackground];
    [self restoreOrientationOnExit];
    [self cancelEditingGamepadLayout];
    [_streamView cancelTouchInput];
    [_streamView cancelPendingTextInput];
    [_composeInputBar clearDraft];
    [_manualVideoController cancel];
    [self stopClipboardSync];
    [self stopMicForwarding];
    [self teardownRelayUpgradeObserver];
    [_settingsSidebar close];
    [_streamMan stopStream];
    _streamMan = nil;
#endif
    // Reset display mode back to default
    [self updatePreferredDisplayMode:NO];

    [_statsUpdateTimer invalidate];
    _statsUpdateTimer = nil;

    NSArray<UIViewController *> *popped = [self.navigationController popToRootViewControllerAnimated:YES];
    if (self.navigationController != nil && self.navigationController.topViewController == self && popped == nil) {
        _isReturningToMainFrame = NO;
    }
}

// This will fire if the user opens control center or gets a low battery message
- (void)applicationWillResignActive:(NSNotification *)notification {
#if !TARGET_OS_TV
    [_streamView cancelTouchInput];
    [_clipboardSyncManager pause];
    if (_backgroundStateMachine.state == SLStreamBackgroundStateActive) {
        // Ensure overlay managers have grace armed before DidEnterBackground can reach them.
        [self armOverlayBackgroundGrace];
    }
#endif
    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }

#if !TARGET_OS_TV
    if (_backgroundStateMachine.state == SLStreamBackgroundStateConnecting ||
        _backgroundStateMachine.state == SLStreamBackgroundStateActive ||
        _backgroundStateMachine.state == SLStreamBackgroundStateResuming) {
        // Terminate the stream if the app remains inactive in foreground (e.g. Control Center) for 60 seconds
        Log(LOG_I, @"Starting inactivity termination timer");
        _inactivityTimer = [NSTimer scheduledTimerWithTimeInterval:60
                                                          target:self
                                                        selector:@selector(inactiveTimerExpired:)
                                                        userInfo:nil
                                                         repeats:NO];
    }
#endif
}

- (void)inactiveTimerExpired:(NSTimer*)timer {
    Log(LOG_I, @"Terminating stream after inactivity");

    [self returnToMainFrame];

    _inactivityTimer = nil;
}

#if !TARGET_OS_TV
- (void)applicationWillEnterForeground:(NSNotification *)notification {
    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }
    [self handleForegroundReturn];
}
#endif

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    // Stop the background timer, since we're foregrounded again
    if (_inactivityTimer != nil) {
        Log(LOG_I, @"Stopping inactivity timer after becoming active again");
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }
#if !TARGET_OS_TV
    [self handleForegroundReturn];
    if (_backgroundStateMachine.state == SLStreamBackgroundStateActive &&
        _connectionStarted &&
        [SLClipboardSyncManager isClipboardSyncEnabled]) {
        [_clipboardSyncManager resume];
    }
    if (_backgroundStateMachine.state == SLStreamBackgroundStateActive && _connectionStarted) {
        [_micForwarder resumeFromBackground];
    }
#endif
}

// This fires when the home button is pressed
- (void)applicationDidEnterBackground:(NSNotification *)notification {
    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }

#if TARGET_OS_TV
    Log(LOG_I, @"Terminating stream immediately for backgrounding");
    [self returnToMainFrame];
#else
    Log(LOG_I, @"Entering two-tier background handling (state=%ld)", (long)_backgroundStateMachine.state);
    [_streamView cancelTouchInput];
    [_streamView cancelPendingTextInput];
    [self.view endEditing:YES];
    [_streamView hideKeyboard];

    SLStreamBackgroundTransition *transition = [_backgroundStateMachine onDidEnterBackground];
    [self applyBackgroundTransition:transition];
#endif
}

#if !TARGET_OS_TV
- (void)edgeSwiped:(UIScreenEdgePanGestureRecognizer *)recognizer {
    if (recognizer != nil && recognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }
    Log(LOG_I, @"User swiped to end stream");

    [self returnToMainFrame];
}
#endif

- (void)connectionStarted {
    [self connectionStartedForGeneration:[self currentStreamAttemptGeneration]];
}

- (void)connectionStartedForGeneration:(NSUInteger)generation {
    Log(LOG_I, @"Connection started");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isStreamAttemptGenerationCurrent:generation] || self->_isReturningToMainFrame) {
            return;
        }
#if !TARGET_OS_TV
        SLStreamBackgroundTransition *transition = [self->_backgroundStateMachine onConnected];
        if (!transition.didTransition) {
            return;
        }
        [self syncActiveStreamConfigFromManager];
        [self applyBackgroundTransition:transition];
        [self armOverlayBackgroundGrace];
        self->_connectionStarted = YES;
        [self startManualVideo];
        [self startClipboardSync];
        [self startMicForwarding];
        [self setupRelayUpgradeObserverIfNeeded];
#endif
        // Leave the spinner spinning until it's obscured by
        // the first frame of video.
        self->_stageLabel.hidden = YES;
        self->_tipLabel.hidden = YES;

        [self->_streamView showOnScreenControls];

        [self->_controllerSupport connectionEstablished];

#if !TARGET_OS_TV
        [self applyLiveSettings];
#else
        if (self->_settings.statsOverlay) {
            self->_statsUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0f
                                                                       target:self
                                                                     selector:@selector(updateStatsOverlay)
                                                                     userInfo:nil
                                                                      repeats:YES];
        }
#endif
    });
}

- (void)connectionTerminated:(int)errorCode {
    [self connectionTerminated:errorCode forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)connectionTerminated:(int)errorCode forGeneration:(NSUInteger)generation {
    if (![self isStreamAttemptGenerationCurrent:generation]) {
        return;
    }
    Log(LOG_I, @"Connection terminated: %d", errorCode);

#if !TARGET_OS_TV
    BOOL suppressPortTest = _backgroundStateMachine.shouldSuppressDisconnectError;
    unsigned int portFlags = suppressPortTest ? 0 : LiGetPortFlagsFromTerminationErrorCode(errorCode);
    unsigned int portTestResults = suppressPortTest
        ? ML_TEST_RESULT_INCONCLUSIVE
        : LiTestClientConnectivity(CONN_TEST_SERVER, 443, portFlags);
#else
    unsigned int portFlags = LiGetPortFlagsFromTerminationErrorCode(errorCode);
    unsigned int portTestResults = LiTestClientConnectivity(CONN_TEST_SERVER, 443, portFlags);
#endif

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isStreamAttemptGenerationCurrent:generation]) {
            return;
        }
#if !TARGET_OS_TV
        SLStreamBackgroundTransition *bgTransition = [self->_backgroundStateMachine onConnectionTerminated];
        if (bgTransition.errorSuppressed) {
            [self teardownLiveStreamHelpers];
            [self applyBackgroundTransition:bgTransition];
            return;
        }
        [self teardownLiveStreamHelpers];
#endif
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;

        NSString* title;
        NSString* message;

        if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
            title = @"Connection Error";
            message = @"Your device's network connection is blocking Moonlight. Streaming may not work while connected to this network.";
        }
        else {
            switch (errorCode) {
                case ML_ERROR_GRACEFUL_TERMINATION:
#if !TARGET_OS_TV
                    if (bgTransition.actions & SLStreamBackgroundActionShowErrorOverlay) {
                        [self advanceStreamAttemptGeneration];
                        [self stopCurrentStreamSerializedWithCompletion:nil];
                        [self showResumeOverlayErrorWithMessage:nil];
                        return;
                    }
#endif
                    [self returnToMainFrame];
                    return;

                case ML_ERROR_NO_VIDEO_TRAFFIC:
                    title = @"Connection Error";
                    message = @"No video received from host.";
                    if (portFlags != 0) {
                        char failingPorts[256];
                        LiStringifyPortFlags(portFlags, "\n", failingPorts, sizeof(failingPorts));
                        message = [message stringByAppendingString:[NSString stringWithFormat:@"\n\nCheck your firewall and port forwarding rules for port(s):\n%s", failingPorts]];
                    }
                    break;

                case ML_ERROR_NO_VIDEO_FRAME:
                    title = @"Connection Error";
                    message = @"Your network connection isn't performing well. Reduce your video bitrate setting or try a faster connection.";
                    break;

                case ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
                case ML_ERROR_PROTECTED_CONTENT:
                    title = @"Connection Error";
                    message = @"Something went wrong on your host PC when starting the stream.\n\nMake sure you don't have any DRM-protected content open on your host PC. You can also try restarting your host PC.\n\nIf the issue persists, try reinstalling your GPU drivers and GeForce Experience.";
                    break;

                case ML_ERROR_FRAME_CONVERSION:
                    title = @"Connection Error";
                    message = @"The host PC reported a fatal video encoding error.\n\nTry disabling HDR mode, changing the streaming resolution, or changing your host PC's display resolution.";
                    break;

                default:
                {
                    NSString* errorString;
                    if (abs(errorCode) > 1000) {
                        // We'll assume large errors are hex values
                        errorString = [NSString stringWithFormat:@"%08X", (uint32_t)errorCode];
                    }
                    else {
                        // Smaller values will just be printed as decimal (probably errno.h values)
                        errorString = [NSString stringWithFormat:@"%d", errorCode];
                    }

                    title = @"Connection Terminated";
                    message = [NSString stringWithFormat: @"The connection was terminated\n\nError code: %@", errorString];
                    break;
                }
            }
        }

#if !TARGET_OS_TV
        if (bgTransition.actions & SLStreamBackgroundActionShowErrorOverlay) {
            [self advanceStreamAttemptGeneration];
            [self stopCurrentStreamSerializedWithCompletion:nil];
            [self showResumeOverlayErrorWithMessage:message];
            return;
        }
        [self advanceStreamAttemptGeneration];
        [self disarmOverlayBackgroundGraceWithStillInBackground:NO];
        [self stopCurrentStreamSerializedWithCompletion:nil];
#else
        [self advanceStreamAttemptGeneration];
        [self->_streamMan stopStream];
#endif

        UIAlertController* conTermAlert = [UIAlertController alertControllerWithTitle:title
                                                                              message:message
                                                                       preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:conTermAlert];
        [conTermAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [self returnToMainFrame];
        }]];
        [self presentViewController:conTermAlert animated:YES completion:nil];
    });
}

- (void)stageStarting:(const char*)stageName {
    [self stageStarting:stageName forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)stageStarting:(const char*)stageName forGeneration:(NSUInteger)generation {
    Log(LOG_I, @"Starting %s", stageName);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isStreamAttemptGenerationCurrent:generation]) {
            return;
        }
#if !TARGET_OS_TV
        if (self->_resumeOverlayView != nil && !self->_resumeOverlayView.hidden) {
            self->_stageLabel.hidden = YES;
            return;
        }
#endif
        NSString* lowerCase = [NSString stringWithFormat:@"%s in progress...", stageName];
        NSString* titleCase = [[[lowerCase substringToIndex:1] uppercaseString] stringByAppendingString:[lowerCase substringFromIndex:1]];
        [self->_stageLabel setText:titleCase];
        [self->_stageLabel sizeToFit];
        self->_stageLabel.center = CGPointMake(self.view.frame.size.width / 2, self->_stageLabel.center.y);
    });
}

- (void)stageComplete:(const char*)stageName {
    [self stageComplete:stageName forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)stageComplete:(const char*)stageName forGeneration:(NSUInteger)generation {
    (void)stageName;
    (void)generation;
}

- (void)stageFailed:(const char*)stageName withError:(int)errorCode portTestFlags:(int)portTestFlags {
    [self stageFailed:stageName
            withError:errorCode
        portTestFlags:portTestFlags
        forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)stageFailed:(const char*)stageName
          withError:(int)errorCode
      portTestFlags:(int)portTestFlags
      forGeneration:(NSUInteger)generation {
    if (![self isStreamAttemptGenerationCurrent:generation]) {
        return;
    }
    Log(LOG_I, @"Stage %s failed: %d", stageName, errorCode);

#if !TARGET_OS_TV
    BOOL suppressPortTest = _backgroundStateMachine.shouldSuppressDisconnectError;
    unsigned int portTestResults = suppressPortTest
        ? ML_TEST_RESULT_INCONCLUSIVE
        : LiTestClientConnectivity(CONN_TEST_SERVER, 443, portTestFlags);
#else
    unsigned int portTestResults = LiTestClientConnectivity(CONN_TEST_SERVER, 443, portTestFlags);
#endif

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isStreamAttemptGenerationCurrent:generation]) {
            return;
        }
        NSString* message = [NSString stringWithFormat:@"%s failed with error %d", stageName, errorCode];
        if (portTestFlags != 0) {
            char failingPorts[256];
            LiStringifyPortFlags(portTestFlags, "\n", failingPorts, sizeof(failingPorts));
            message = [message stringByAppendingString:[NSString stringWithFormat:@"\n\nCheck your firewall and port forwarding rules for port(s):\n%s", failingPorts]];
        }
        if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
            message = [message stringByAppendingString:@"\n\nYour device's network connection is blocking Moonlight. Streaming may not work while connected to this network."];
        }

#if !TARGET_OS_TV
        SLStreamBackgroundTransition *bgTransition = [self->_backgroundStateMachine onResumeFailed];
        if (bgTransition.errorSuppressed) {
            [self applyBackgroundTransition:bgTransition];
            return;
        }
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        if (bgTransition.actions & SLStreamBackgroundActionShowErrorOverlay) {
            [self advanceStreamAttemptGeneration];
            [self teardownLiveStreamHelpers];
            [self stopCurrentStreamSerializedWithCompletion:nil];
            [self showResumeOverlayErrorWithMessage:message];
            return;
        }
        [self advanceStreamAttemptGeneration];
        [self disarmOverlayBackgroundGraceWithStillInBackground:NO];
        [self stopCurrentStreamSerializedWithCompletion:nil];
#else
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        [self advanceStreamAttemptGeneration];
        [self->_streamMan stopStream];
#endif

        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Connection Failed"
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:alert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [self returnToMainFrame];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)launchFailed:(NSString*)message {
    [self launchFailed:message forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)launchFailed:(NSString*)message forGeneration:(NSUInteger)generation {
    Log(LOG_I, @"Launch failed: %@", message);

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isStreamAttemptGenerationCurrent:generation]) {
            return;
        }
#if !TARGET_OS_TV
        SLStreamBackgroundTransition *bgTransition = [self->_backgroundStateMachine onResumeFailed];
        if (bgTransition.errorSuppressed) {
            [self applyBackgroundTransition:bgTransition];
            return;
        }
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        if (bgTransition.actions & SLStreamBackgroundActionShowErrorOverlay) {
            [self advanceStreamAttemptGeneration];
            [self teardownLiveStreamHelpers];
            [self stopCurrentStreamSerializedWithCompletion:nil];
            [self showResumeOverlayErrorWithMessage:message];
            return;
        }
        [self advanceStreamAttemptGeneration];
        [self disarmOverlayBackgroundGraceWithStillInBackground:NO];
#else
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        [self advanceStreamAttemptGeneration];
#endif

        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Connection Error"
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:alert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [self returnToMainFrame];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor {
    [self rumble:controllerNumber
    lowFreqMotor:lowFreqMotor
   highFreqMotor:highFreqMotor
   forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)rumble:(unsigned short)controllerNumber
  lowFreqMotor:(unsigned short)lowFreqMotor
 highFreqMotor:(unsigned short)highFreqMotor
 forGeneration:(NSUInteger)generation {
    if (![self isStreamAttemptGenerationCurrent:generation]) {
        return;
    }
    Log(LOG_I, @"Rumble on gamepad %d: %04x %04x", controllerNumber, lowFreqMotor, highFreqMotor);

    [_controllerSupport rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
}

- (void)rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger {
    [self rumbleTriggers:controllerNumber
             leftTrigger:leftTrigger
            rightTrigger:rightTrigger
           forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)rumbleTriggers:(uint16_t)controllerNumber
           leftTrigger:(uint16_t)leftTrigger
          rightTrigger:(uint16_t)rightTrigger
         forGeneration:(NSUInteger)generation {
    if (![self isStreamAttemptGenerationCurrent:generation]) {
        return;
    }
    Log(LOG_I, @"Trigger rumble on gamepad %d: %04x %04x", controllerNumber, leftTrigger, rightTrigger);

    [_controllerSupport rumbleTriggers:controllerNumber leftTrigger:leftTrigger rightTrigger:rightTrigger];
}

- (void)setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz {
    [self setMotionEventState:controllerNumber
                   motionType:motionType
                 reportRateHz:reportRateHz
                forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)setMotionEventState:(uint16_t)controllerNumber
                 motionType:(uint8_t)motionType
               reportRateHz:(uint16_t)reportRateHz
              forGeneration:(NSUInteger)generation {
    if (![self isStreamAttemptGenerationCurrent:generation]) {
        return;
    }
    Log(LOG_I, @"Set motion state on gamepad %d: %02x %u Hz", controllerNumber, motionType, reportRateHz);

    [_controllerSupport setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
}

- (void)setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b {
    [self setControllerLed:controllerNumber r:r g:g b:b forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b forGeneration:(NSUInteger)generation {
    if (![self isStreamAttemptGenerationCurrent:generation]) {
        return;
    }
    Log(LOG_I, @"Set controller LED on gamepad %d: l%02x%02x%02x", controllerNumber, r, g, b);

    [_controllerSupport setControllerLed:controllerNumber r:r g:g b:b];
}

- (void)connectionStatusUpdate:(int)status {
    [self connectionStatusUpdate:status forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)connectionStatusUpdate:(int)status forGeneration:(NSUInteger)generation {
    Log(LOG_W, @"Connection status update: %d", status);

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isStreamAttemptGenerationCurrent:generation]) {
            return;
        }
        // The stats overlay takes precedence over these warnings
        if (self->_statsUpdateTimer != nil) {
            return;
        }
        switch (status) {
            case CONN_STATUS_OKAY:
                [self updateOverlayText:nil];
                break;

            case CONN_STATUS_POOR:
                if (self->_streamConfig.bitRate > 5000) {
                    [self updateOverlayText:@"Slow connection to PC\nReduce your bitrate"];
                }
                else {
                    [self updateOverlayText:@"Poor connection to PC"];
                }
                break;
        }
    });
}

- (void) updatePreferredDisplayMode:(BOOL)streamActive {
#if TARGET_OS_TV
    if (@available(tvOS 11.2, *)) {
        UIWindow* window = [[[UIApplication sharedApplication] delegate] window];
        AVDisplayManager* displayManager = [window avDisplayManager];

        // This logic comes from Kodi and MrMC
        if (streamActive) {
            int dynamicRange;

            if (LiGetCurrentHostDisplayHdrMode()) {
                dynamicRange = 2; // HDR10
            }
            else {
                dynamicRange = 0; // SDR
            }

            float refreshRate = self.streamConfig.frameRate > 0 ? (float)self.streamConfig.frameRate : [_settings.framerate floatValue];
            AVDisplayCriteria* displayCriteria = [[AVDisplayCriteria alloc] initWithRefreshRate:refreshRate
                                                                              videoDynamicRange:dynamicRange];
            displayManager.preferredDisplayCriteria = displayCriteria;
        }
        else {
            // Switch back to the default display mode
            displayManager.preferredDisplayCriteria = nil;
        }
    }
#endif
}

- (void)setHdrMode:(bool)enabled {
    [self setHdrMode:enabled forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)setHdrMode:(bool)enabled forGeneration:(NSUInteger)generation {
    Log(LOG_I, @"HDR is now: %s", enabled ? "active" : "inactive");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isStreamAttemptGenerationCurrent:generation]) {
            return;
        }
        [self updatePreferredDisplayMode:YES];
    });
}

- (void)videoContentShown {
    [self videoContentShownForGeneration:[self currentStreamAttemptGeneration]];
}

- (void)videoContentShownForGeneration:(NSUInteger)generation {
    if (![self isStreamAttemptGenerationCurrent:generation]) {
        return;
    }
    [_spinner stopAnimating];
    [self.view setBackgroundColor:[UIColor blackColor]];
#if !TARGET_OS_TV
    SLStreamBackgroundState state = _backgroundStateMachine.state;
    if (state == SLStreamBackgroundStateActive ||
        state == SLStreamBackgroundStateConnecting ||
        state == SLStreamBackgroundStateResuming) {
        [self hideResumeOverlay];
    }
#endif
}

- (void)videoSizeChangedWithWidth:(int)width height:(int)height {
    [self videoSizeChangedWithWidth:width height:height forGeneration:[self currentStreamAttemptGeneration]];
}

- (void)videoSizeChangedWithWidth:(int)width height:(int)height forGeneration:(NSUInteger)generation {
    if (![self isStreamAttemptGenerationCurrent:generation]) {
        return;
    }
    Log(LOG_I, @"Video size changed to %dx%d", width, height);
    self.streamConfig.width = width;
    self.streamConfig.height = height;
    [_streamMan updateVideoWidth:width height:height];
    [_streamView updateVideoWidth:width height:height];
#if !TARGET_OS_TV
    [_streamView cancelControlTouches];
#endif
    if (_scrollView.zoomScale != 1) [_scrollView setZoomScale:1 animated:NO];
    [self.view setNeedsLayout];
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    // Dispose of any resources that can be recreated.
}

- (void)gamepadPresenceChanged {
#if !TARGET_OS_TV
    [self updateScrollViewGestureState];
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)mousePresenceChanged {
#if !TARGET_OS_TV
    if (@available(iOS 14.0, *)) {
        [self setNeedsUpdateOfPrefersPointerLocked];
    }
#endif
}

- (void) streamExitRequested {
    Log(LOG_I, @"Gamepad combo requested stream exit");
    
    [self returnToMainFrame];
}

- (void)userInteractionBegan {
    // Disable hiding home bar when user is interacting.
    // iOS will force it to be shown anyway, but it will
    // also discard our edges deferring system gestures unless
    // we willingly give up home bar hiding preference.
    _userIsInteracting = YES;
#if !TARGET_OS_TV
    _settingsFloatButton.interactionActive = YES;
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)userInteractionEnded {
    // Enable home bar hiding again if conditions allow
    _userIsInteracting = NO;
#if !TARGET_OS_TV
    _settingsFloatButton.interactionActive = _settingsSidebar.visible;
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

#if !TARGET_OS_TV
// Require a confirmation when streaming to activate a system gesture
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    return UIRectEdgeAll;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    if ([_controllerSupport getConnectedGamepadCount] > 0 &&
        [_streamView getCurrentOscState] == OnScreenControlsLevelOff &&
        _userIsInteracting == NO) {
        // Autohide the home bar when a gamepad is connected
        // and the on-screen controls are disabled. We can't
        // do this all the time because any touch on the display
        // will cause the home indicator to reappear, and our
        // preferredScreenEdgesDeferringSystemGestures will also
        // be suppressed (leading to possible errant exits of the
        // stream).
        return YES;
    }
    
    return NO;
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
#if !TARGET_OS_TV
    if (_lockedOrientationMask != 0) {
        return _lockedOrientationMask;
    }
#endif
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (BOOL)prefersPointerLocked {
    // Pointer lock breaks the UIKit mouse APIs, which is a problem because
    // GCMouse is horribly broken on iOS 14.0 for certain mice. Only lock
    // the cursor if there is a GCMouse present.
    return [GCMouse mice].count > 0;
}
#endif

@end
