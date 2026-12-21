#import <UIKit/UIKit.h>
#import <unistd.h>
#import <math.h>

// Loaded into the simulator's Debug app (--sidelantern-stream-preview) to verify
// the fix for the iOS 18 __NSFastEnumerationMutationHandler crash in
// -[UIWindow layoutViewsForTrackedGuides] when opening in-stream SettingsSidebar.

@protocol KeyboardCheckTracker <NSObject>
+ (instancetype)sharedTracker;
@property (nonatomic, readonly) CGRect keyboardFrameInScreen;
@property (nonatomic, readonly, getter=isKeyboardVisible) BOOL keyboardVisible;
- (CGRect)keyboardFrameInView:(UIView *)view;
- (CGFloat)keyboardOverlapInView:(UIView *)view;
- (CGFloat)bottomObstructionInView:(UIView *)view;
- (CGRect)effectiveKeyboardLayoutFrameInView:(UIView *)view;
- (void)reset;
@end

@protocol KeyboardCheckSidebar <NSObject>
@property (nonatomic, readonly, getter=isVisible) BOOL visible;
@property (nonatomic) BOOL bottomSheetMode;
@property (nonatomic) BOOL keyboardVisible;
@property (nonatomic, copy) void (^keyboardToggleHandler)(void);
- (instancetype)initWithParent:(UIViewController *)parent overlayParent:(UIViewController *)overlayParent;
- (void)showForHost:(id)host frame:(CGRect)frame streaming:(BOOL)streaming;
- (void)layoutInFrame:(CGRect)frame;
- (void)close;
- (void)closeImmediately;
@end

@protocol KeyboardCheckContainer <NSObject>
- (void)selectSection:(NSInteger)index;
@end

@protocol KeyboardCheckShortcuts <NSObject>
- (void)showEditor:(id)shortcut;
@end

@protocol KeyboardCheckStreamVC <NSObject>
- (void)toggleStreamSettings;
@end

static void Require(BOOL condition, NSString *message) {
    if (!condition) {
        @throw [NSException exceptionWithName:@"StreamSettingsKeyboardCheckFailed" reason:message userInfo:nil];
    }
}

static void OnMain(void (^block)(void)) {
    if (NSThread.isMainThread) {
        block();
        return;
    }
    dispatch_sync(dispatch_get_main_queue(), block);
}

static BOOL WaitForConditionOnMain(NSTimeInterval timeout, BOOL (^predicate)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while ([deadline timeIntervalSinceNow] > 0) {
        __block BOOL satisfied = NO;
        OnMain(^{
            satisfied = predicate();
        });
        if (satisfied) {
            return YES;
        }
        usleep(20000);
    }
    return NO;
}

static UIWindowScene *ActiveWindowScene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] &&
            scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

static UIWindow *KeyWindowForScene(UIWindowScene *scene) {
    for (UIWindow *window in scene.windows) {
        if (window.isKeyWindow) {
            return window;
        }
    }
    return scene.windows.firstObject;
}

static UIViewController *FindControllerOfClass(UIViewController *root, Class targetClass) {
    if (root == nil) return nil;
    if ([root isKindOfClass:targetClass]) return root;
    if (root.presentedViewController != nil) {
        UIViewController *found = FindControllerOfClass(root.presentedViewController, targetClass);
        if (found != nil) return found;
    }
    for (UIViewController *child in root.childViewControllers) {
        UIViewController *found = FindControllerOfClass(child, targetClass);
        if (found != nil) return found;
    }
    return nil;
}

static UIView *FindViewByAccessibilityIdentifier(UIView *root, NSString *identifier) {
    if (root == nil) return nil;
    if ([root.accessibilityIdentifier isEqualToString:identifier]) return root;
    for (UIView *child in root.subviews) {
        UIView *found = FindViewByAccessibilityIdentifier(child, identifier);
        if (found != nil) return found;
    }
    return nil;
}

static BOOL ViewHasKeyboardLayoutGuide(UIView *view) {
    for (UILayoutGuide *guide in view.layoutGuides) {
        if ([guide isKindOfClass:UIKeyboardLayoutGuide.class]) {
            return YES;
        }
    }
    return NO;
}

static void AssertNoKeyboardLayoutGuideInSubtree(UIView *root, NSString *context) {
    Require(root != nil, [NSString stringWithFormat:@"%@: root view is nil", context]);
    Require(!ViewHasKeyboardLayoutGuide(root),
            [NSString stringWithFormat:@"%@: unexpected UIKeyboardLayoutGuide on %@ (%@)",
             context, NSStringFromClass(root.class), root.accessibilityIdentifier ?: @""]);
    for (UIView *child in root.subviews) {
        AssertNoKeyboardLayoutGuideInSubtree(child, context);
    }
}

static void PostKeyboardNotification(NSNotificationName name, CGRect endFrame) {
    NSDictionary *info = @{
        UIKeyboardFrameEndUserInfoKey: [NSValue valueWithCGRect:endFrame],
        UIKeyboardAnimationDurationUserInfoKey: @0.0,
        UIKeyboardAnimationCurveUserInfoKey: @(UIViewAnimationCurveEaseInOut),
    };
    [NSNotificationCenter.defaultCenter postNotificationName:name object:nil userInfo:info];
}

static void ForceFullLayout(UIWindow *window, UIView *rootView) {
    [window setNeedsLayout];
    [window layoutIfNeeded];
    [rootView setNeedsLayout];
    [rootView layoutIfNeeded];
    // Run a second pass so constraint constant updates made during viewDidLayoutSubviews settle.
    [rootView setNeedsLayout];
    [rootView layoutIfNeeded];
}

static id MakeHost(void) {
    Class hostClass = NSClassFromString(@"TemporaryHost");
    Require(hostClass != nil, @"TemporaryHost class missing");
    id host = [[hostClass alloc] init];
    [host setValue:@"keyboard-check-host" forKey:@"uuid"];
    [host setValue:@"Keyboard Check Mac" forKey:@"name"];
    [host setValue:@"macOS" forKey:@"hostPlatform"];
    return host;
}

static void RunChecks(void) {
    Class trackerClass = NSClassFromString(@"SLKeyboardFrameTracker");
    Class sidebarClass = NSClassFromString(@"SettingsSidebar");
    Class shortcutsClass = NSClassFromString(@"KeyboardShortcutsViewController");
    Class streamVCClass = NSClassFromString(@"StreamFrameViewController");
    Require(trackerClass != nil, @"SLKeyboardFrameTracker class missing");
    Require(sidebarClass != nil, @"SettingsSidebar class missing");
    Require(shortcutsClass != nil, @"KeyboardShortcutsViewController class missing");
    Require(streamVCClass != nil, @"StreamFrameViewController class missing");

    __block UIWindowScene *scene = nil;
    __block UIWindow *appWindow = nil;
    __block UIViewController *liveStreamVC = nil;
    Require(WaitForConditionOnMain(8.0, ^BOOL {
        scene = ActiveWindowScene();
        appWindow = KeyWindowForScene(scene);
        liveStreamVC = FindControllerOfClass(appWindow.rootViewController, streamVCClass);
        return scene != nil && appWindow != nil && liveStreamVC != nil && liveStreamVC.isViewLoaded && liveStreamVC.view.window != nil;
    }), @"Timed out waiting for live StreamFrameViewController");

    id<KeyboardCheckTracker> tracker = [trackerClass sharedTracker];

    // -------------------------------------------------------------------------
    // 1-6: Isolated UIWindow with parentVC.view.keyboardLayoutGuide ACTIVE
    //      (exact pre-condition of the iOS 18 tracked-guides mutation crash)
    // -------------------------------------------------------------------------
    __block UIWindow *testWindow = nil;
    OnMain(^{
        [tracker reset];
        testWindow = [[UIWindow alloc] initWithWindowScene:scene];
        testWindow.frame = CGRectMake(0, 0, 390, 844);

        UIStoryboard *storyboard = liveStreamVC.storyboard ?: [UIStoryboard storyboardWithName:@"iPhone" bundle:nil];
        Require(storyboard != nil, @"Could not load iPhone storyboard");

        // Parent overlay VC with storyboard AND active keyboardLayoutGuide on live UIWindow
        UIViewController *overlayParent = [storyboard instantiateViewControllerWithIdentifier:@"settingsFrame"];
        Require(overlayParent != nil && overlayParent.storyboard != nil, @"Could not instantiate storyboard-backed overlayParent");
        UIViewController *rootHost = [[UIViewController alloc] init];
        rootHost.view.frame = testWindow.bounds;
        testWindow.rootViewController = rootHost;
        [testWindow makeKeyAndVisible];

        // Explicitly register keyboardLayoutGuide on rootHost.view to populate UIWindow's tracked-guides table!
        UILayoutGuide *parentGuide = rootHost.view.keyboardLayoutGuide;
        Require(parentGuide != nil && ViewHasKeyboardLayoutGuide(rootHost.view),
                @"Failed to activate keyboardLayoutGuide on parent VC");

        UIViewController *parentVC = [[UIViewController alloc] init];
        [rootHost addChildViewController:parentVC];
        parentVC.view.frame = rootHost.view.bounds;
        parentVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [rootHost.view addSubview:parentVC.view];
        [parentVC didMoveToParentViewController:rootHost];
        // Also activate keyboardLayoutGuide on parentVC.view itself for maximum stress!
        (void)parentVC.view.keyboardLayoutGuide;
        Require(ViewHasKeyboardLayoutGuide(parentVC.view), @"Failed to activate parentVC keyboardLayoutGuide");

        // Keep overlayParent attached so its storyboard and coordinate conversion work identically to StreamFrameViewController.
        [rootHost addChildViewController:overlayParent];
        overlayParent.view.frame = rootHost.view.bounds;
        overlayParent.view.hidden = YES;
        [rootHost.view insertSubview:overlayParent.view atIndex:0];
        [overlayParent didMoveToParentViewController:rootHost];

        id host = MakeHost();
        id<KeyboardCheckSidebar> sidebar = [[sidebarClass alloc] initWithParent:parentVC overlayParent:overlayParent];
        CGRect portraitSheetFrame = CGRectMake(0, 270, 390, 574);

        // Test 1: Open SettingsSidebar in portrait bottom-sheet mode with active parent keyboardLayoutGuide.
        sidebar.bottomSheetMode = YES;
        [sidebar showForHost:host frame:portraitSheetFrame streaming:YES];
        Require(sidebar.visible, @"SettingsSidebar did not become visible");

        UIViewController *container = [(id)sidebar valueForKey:@"_container"];
        UIView *panel = [container valueForKey:@"_panel"];
        UIViewController *menu = [container valueForKey:@"_menu"];
        Require(container != nil && panel != nil && menu != nil, @"Missing container/panel/menu");
        ForceFullLayout(testWindow, container.view);

        AssertNoKeyboardLayoutGuideInSubtree(container.view, @"Test1-PortraitOpen");
        Require(fabs(panel.frame.origin.y - 270.0) < 1.0 && fabs(panel.frame.size.height - 574.0) < 1.0,
                [NSString stringWithFormat:@"Expected portrait sheet frame (0,270,390,574), got %@", NSStringFromCGRect(panel.frame)]);

        // Test 2: Portrait bottom-sheet keyboard hidden -> shown -> taller -> hidden.
        CGRect portraitKb1 = CGRectMake(0, 508, 390, 336);
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, portraitKb1);
        PostKeyboardNotification(UIKeyboardWillShowNotification, portraitKb1);
        ForceFullLayout(testWindow, container.view);

        Require(CGRectGetMaxY(panel.frame) <= 508.5,
                [NSString stringWithFormat:@"Portrait bottom-sheet did not avoid keyboard (maxY=%.1f)", CGRectGetMaxY(panel.frame)]);
        Require(panel.frame.origin.y < 270.0,
                [NSString stringWithFormat:@"Portrait bottom-sheet should slide up when available < 240 (origin.y=%.1f)", panel.frame.origin.y]);
        AssertNoKeyboardLayoutGuideInSubtree(container.view, @"Test2-PortraitKeyboardShown");

        CGRect portraitKb2 = CGRectMake(0, 444, 390, 400);
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, portraitKb2);
        ForceFullLayout(testWindow, container.view);
        Require(CGRectGetMaxY(panel.frame) <= 444.5,
                [NSString stringWithFormat:@"Portrait bottom-sheet did not adjust to taller keyboard (maxY=%.1f)", CGRectGetMaxY(panel.frame)]);

        PostKeyboardNotification(UIKeyboardWillHideNotification, CGRectMake(0, 844, 390, 336));
        PostKeyboardNotification(UIKeyboardDidHideNotification, CGRectMake(0, 844, 390, 336));
        ForceFullLayout(testWindow, container.view);
        Require(fabs(panel.frame.origin.y - 270.0) < 1.0 && fabs(panel.frame.size.height - 574.0) < 1.0,
                [NSString stringWithFormat:@"Portrait bottom-sheet did not restore after keyboard hide: %@", NSStringFromCGRect(panel.frame)]);

        // Test 3: Landscape sidebar mode + keyboard show/hide.
        testWindow.frame = CGRectMake(0, 0, 844, 390);
        rootHost.view.frame = testWindow.bounds;
        parentVC.view.frame = rootHost.view.bounds;
        overlayParent.view.frame = rootHost.view.bounds;
        sidebar.bottomSheetMode = NO;
        CGRect landscapeSidebarFrame = CGRectMake(424, 0, 420, 390);
        [sidebar layoutInFrame:landscapeSidebarFrame];
        ForceFullLayout(testWindow, container.view);
        Require(fabs(panel.frame.origin.x - 424.0) < 1.0 && fabs(panel.frame.size.height - 390.0) < 1.0,
                [NSString stringWithFormat:@"Expected landscape sidebar (424,0,420,390), got %@", NSStringFromCGRect(panel.frame)]);

        // Verify the in-stream mic A2DP switch and detail fit within card padding without squeezing/clipping.
        UIView *micCard = FindViewByAccessibilityIdentifier(container.view, @"setting-mic-card");
        UIView *clipboardCard = FindViewByAccessibilityIdentifier(container.view, @"setting-clipboard-card");
        UIView *a2dpSwitch = FindViewByAccessibilityIdentifier(micCard, @"setting-mic-keep-a2dp");
        UIView *a2dpDetail = FindViewByAccessibilityIdentifier(micCard, @"setting-mic-keep-a2dp-detail");
        UIView *clipboardSwitch = FindViewByAccessibilityIdentifier(clipboardCard, @"setting-clipboard-sync");
        Require(micCard != nil && clipboardCard != nil, @"Test3: missing mic or clipboard card");
        Require(a2dpSwitch != nil && a2dpDetail != nil && clipboardSwitch != nil, @"Test3: missing mic A2DP or clipboard switch");
        CGRect a2dpSwitchInCard = [a2dpSwitch convertRect:a2dpSwitch.bounds toView:micCard];
        CGRect a2dpDetailInCard = [a2dpDetail convertRect:a2dpDetail.bounds toView:micCard];
        CGRect clipboardSwitchInCard = [clipboardSwitch convertRect:clipboardSwitch.bounds toView:clipboardCard];
        CGRect a2dpSwitchAlign = [a2dpSwitch alignmentRectForFrame:a2dpSwitchInCard];
        CGRect clipboardSwitchAlign = [clipboardSwitch alignmentRectForFrame:clipboardSwitchInCard];
        Require(a2dpSwitchInCard.size.width >= 48.0,
                [NSString stringWithFormat:@"Test3: mic A2DP switch compressed horizontally: %.1f", a2dpSwitchInCard.size.width]);
        Require(CGRectGetMaxX(a2dpSwitchAlign) <= CGRectGetWidth(micCard.bounds) - 13.5 &&
                CGRectGetMaxX(a2dpSwitchInCard) <= CGRectGetWidth(micCard.bounds) - 10.0,
                [NSString stringWithFormat:@"Test3: mic A2DP switch overflowed card edge (frameMaxX=%.1f, alignMaxX=%.1f, cardWidth=%.1f)",
                 CGRectGetMaxX(a2dpSwitchInCard), CGRectGetMaxX(a2dpSwitchAlign), CGRectGetWidth(micCard.bounds)]);
        Require(a2dpDetailInCard.size.height > 0 && CGRectGetMaxX(a2dpDetailInCard) <= CGRectGetWidth(micCard.bounds) - 13.5,
                [NSString stringWithFormat:@"Test3: mic A2DP detail overflowed or collapsed (%@ in %.1f)",
                 NSStringFromCGRect(a2dpDetailInCard), CGRectGetWidth(micCard.bounds)]);
        Require(fabs(CGRectGetMaxX(a2dpSwitchAlign) - CGRectGetMaxX(clipboardSwitchAlign)) < 1.0 &&
                fabs(CGRectGetMaxX(a2dpSwitchInCard) - CGRectGetMaxX(clipboardSwitchInCard)) < 1.0,
                [NSString stringWithFormat:@"Test3: mic A2DP switch right edge (%.1f) misaligned with clipboard switch (%.1f)",
                 CGRectGetMaxX(a2dpSwitchInCard), CGRectGetMaxX(clipboardSwitchInCard)]);

        // Verify portrait -> landscape rotation keeps the right Tab Rail width (76pt) and label widths (>= 56pt, no 6pt 1-char collapse)
        // even with iPhone landscape horizontal safe area insets (59pt).
        container.additionalSafeAreaInsets = UIEdgeInsetsMake(0, 59, 21, 59);
        testWindow.frame = CGRectMake(0, 0, 852, 393);
        rootHost.view.frame = testWindow.bounds;
        parentVC.view.frame = rootHost.view.bounds;
        overlayParent.view.frame = rootHost.view.bounds;
        [sidebar layoutInFrame:CGRectMake(432, 0, 420, 393)];
        ForceFullLayout(testWindow, container.view);
        Require(fabs(menu.view.frame.size.width - 76.0) < 0.5,
                [NSString stringWithFormat:@"Test3: expected Tab Rail width 76 after portrait->landscape rotation, got %.1f",
                 menu.view.frame.size.width]);
        NSArray<UIButton *> *railButtons = [menu valueForKey:@"_buttons"];
        Require(railButtons.count == 4, @"Test3: expected 4 Tab Rail buttons");
        for (UIButton *railButton in railButtons) {
            UILabel *tabLabel = [railButton viewWithTag:102];
            Require(railButton.frame.size.width >= 60.0 && tabLabel != nil && tabLabel.frame.size.width >= 56.0,
                    [NSString stringWithFormat:@"Test3: Tab Rail label collapsed after portrait->landscape rotation (btn=%@, lbl=%@)",
                     NSStringFromCGRect(railButton.frame), NSStringFromCGRect(tabLabel.frame)]);
        }
        // Rotate back landscape -> portrait and verify horizontal bottom tabs restore cleanly, then restore 844x390 landscape for keyboard tests.
        container.additionalSafeAreaInsets = UIEdgeInsetsZero;
        testWindow.frame = CGRectMake(0, 0, 393, 852);
        rootHost.view.frame = testWindow.bounds;
        parentVC.view.frame = rootHost.view.bounds;
        overlayParent.view.frame = rootHost.view.bounds;
        sidebar.bottomSheetMode = YES;
        [sidebar layoutInFrame:CGRectMake(0, 278, 393, 574)];
        ForceFullLayout(testWindow, container.view);
        for (UIButton *railButton in railButtons) {
            UILabel *tabLabel = [railButton viewWithTag:102];
            Require(railButton.frame.size.width >= 70.0 && fabs(railButton.frame.size.height - 44.0) < 1.0 && tabLabel.frame.size.width >= 65.0,
                    [NSString stringWithFormat:@"Test3: horizontal bottom tab broken after landscape->portrait rotation (btn=%@, lbl=%@)",
                     NSStringFromCGRect(railButton.frame), NSStringFromCGRect(tabLabel.frame)]);
        }
        testWindow.frame = CGRectMake(0, 0, 844, 390);
        rootHost.view.frame = testWindow.bounds;
        parentVC.view.frame = rootHost.view.bounds;
        overlayParent.view.frame = rootHost.view.bounds;
        sidebar.bottomSheetMode = NO;
        [sidebar layoutInFrame:landscapeSidebarFrame];
        ForceFullLayout(testWindow, container.view);
        for (UIButton *railButton in railButtons) {
            UILabel *tabLabel = [railButton viewWithTag:102];
            Require(railButton.frame.size.width >= 60.0 && tabLabel.frame.size.width >= 56.0,
                    [NSString stringWithFormat:@"Test3: Tab Rail label collapsed on second portrait->landscape rotation (btn=%@, lbl=%@)",
                     NSStringFromCGRect(railButton.frame), NSStringFromCGRect(tabLabel.frame)]);
        }

        CGRect landscapeKb = CGRectMake(0, 210, 844, 180);
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, landscapeKb);
        ForceFullLayout(testWindow, container.view);
        Require(fabs(panel.frame.size.height - 210.0) < 1.0 && CGRectGetMaxY(panel.frame) <= 210.5,
                [NSString stringWithFormat:@"Landscape sidebar did not shrink above keyboard: %@", NSStringFromCGRect(panel.frame)]);
        AssertNoKeyboardLayoutGuideInSubtree(container.view, @"Test3-LandscapeKeyboardShown");

        PostKeyboardNotification(UIKeyboardWillHideNotification, CGRectMake(0, 390, 844, 180));
        ForceFullLayout(testWindow, container.view);
        Require(fabs(panel.frame.size.height - 390.0) < 1.0,
                [NSString stringWithFormat:@"Landscape sidebar did not restore after keyboard hide: %@", NSStringFromCGRect(panel.frame)]);

        // Test 4: Fold/split workspace cramped portrait mode (available < 160).
        testWindow.frame = CGRectMake(0, 0, 390, 844);
        rootHost.view.frame = testWindow.bounds;
        overlayParent.view.frame = rootHost.view.bounds;
        // Operations region sits in the lower half below fold (y = 440..844 -> height 404).
        parentVC.view.frame = CGRectMake(0, 440, 390, 404);
        sidebar.bottomSheetMode = NO;
        sidebar.keyboardVisible = YES;
        CGRect foldSidebarFrameInOverlay = CGRectMake(0, 440, 390, 404);
        [sidebar layoutInFrame:foldSidebarFrameInOverlay];
        CGRect foldKb = CGRectMake(0, 544, 390, 300); // 104pt free above keyboard inside 404pt region
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, foldKb);
        ForceFullLayout(testWindow, container.view);

        // Panel stays at 404pt (< 160pt fallback), while right menu rail avoids the 300pt keyboard overlap!
        Require(fabs(panel.frame.size.height - 404.0) < 1.0,
                [NSString stringWithFormat:@"Fold cramped panel should retain 404pt frame, got %@", NSStringFromCGRect(panel.frame)]);
        NSLayoutConstraint *menuBottom = [menu valueForKey:@"_bottom"];
        Require(menuBottom != nil && fabs(menuBottom.constant - (-304.0)) < 1.5,
                [NSString stringWithFormat:@"Cramped menu bottom constraint expected ~ -304, got %.1f", menuBottom.constant]);

        // Switching to Shortcuts tab in cramped fold mode should invoke keyboardToggleHandler and still avoid keyboard.
        __block NSInteger toggleCount = 0;
        sidebar.keyboardToggleHandler = ^{ toggleCount++; };
        [(id<KeyboardCheckContainer>)container selectSection:2];
        ForceFullLayout(testWindow, container.view);
        Require(toggleCount == 1, [NSString stringWithFormat:@"Expected keyboardToggleHandler called once in cramped fold mode, got %ld", (long)toggleCount]);
        UIViewController *shortcutsVC = [container valueForKey:@"_contentController"];
        Require([shortcutsVC isKindOfClass:shortcutsClass], @"Expected KeyboardShortcutsViewController selected");
        NSLayoutConstraint *tableBottom = [shortcutsVC valueForKey:@"_tableBottomConstraint"];
        Require(tableBottom != nil && fabs(tableBottom.constant - (-300.0)) < 1.5,
                [NSString stringWithFormat:@"Shortcuts table bottom constraint expected ~ -300 in cramped fold mode, got %.1f", tableBottom.constant]);
        AssertNoKeyboardLayoutGuideInSubtree(container.view, @"Test4-FoldCrampedShortcuts");

        // Close sidebar and clear keyboard.
        [sidebar closeImmediately];
        Require(!sidebar.visible && container.view.superview == nil, @"SettingsSidebar did not close cleanly");
        PostKeyboardNotification(UIKeyboardWillHideNotification, CGRectMake(0, 844, 390, 300));

        // Test 5: Keyboard ALREADY visible BEFORE opening SettingsSidebar -> switch to Shortcuts -> open Editor.
        parentVC.view.frame = rootHost.view.bounds;
        sidebar.bottomSheetMode = YES;
        sidebar.keyboardVisible = YES;
        sidebar.keyboardToggleHandler = nil;
        CGRect preExistingKb = CGRectMake(0, 508, 390, 336);
        PostKeyboardNotification(UIKeyboardWillShowNotification, preExistingKb);
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, preExistingKb);

        [sidebar showForHost:host frame:portraitSheetFrame streaming:YES];
        Require(sidebar.visible, @"SettingsSidebar did not open with pre-existing keyboard");
        UIViewController *container2 = [(id)sidebar valueForKey:@"_container"];
        UIView *panel2 = [container2 valueForKey:@"_panel"];
        ForceFullLayout(testWindow, container2.view);
        Require(CGRectGetMaxY(panel2.frame) <= 508.5,
                [NSString stringWithFormat:@"SettingsSidebar did not avoid pre-existing keyboard (maxY=%.1f)", CGRectGetMaxY(panel2.frame)]);
        AssertNoKeyboardLayoutGuideInSubtree(container2.view, @"Test5-PreExistingKeyboardOpen");

        [(id<KeyboardCheckContainer>)container2 selectSection:2];
        ForceFullLayout(testWindow, container2.view);
        UIViewController *shortcutsVC2 = [container2 valueForKey:@"_contentController"];
        Require([shortcutsVC2 isKindOfClass:shortcutsClass], @"Failed to switch to Shortcuts tab");
        AssertNoKeyboardLayoutGuideInSubtree(container2.view, @"Test5-ShortcutsTab");

        [(id<KeyboardCheckShortcuts>)shortcutsVC2 showEditor:nil];
        ForceFullLayout(testWindow, container2.view);
        UIViewController *editorVC = [shortcutsVC2 valueForKey:@"_editor"];
        Require(editorVC != nil && editorVC.isViewLoaded, @"Shortcut editor did not open");
        AssertNoKeyboardLayoutGuideInSubtree(container2.view, @"Test5-ShortcutEditor");

        // Resize keyboard while editor is open and verify no crash / no keyboardLayoutGuide.
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, CGRectMake(0, 460, 390, 384));
        ForceFullLayout(testWindow, container2.view);
        Require(CGRectGetMaxY(panel2.frame) <= 460.5,
                [NSString stringWithFormat:@"Panel did not adjust with editor open (maxY=%.1f)", CGRectGetMaxY(panel2.frame)]);
        AssertNoKeyboardLayoutGuideInSubtree(container2.view, @"Test5-ShortcutEditorResizedKb");

        // Test 6: Floating/undocked keyboard must be ignored (no false overlap).
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, CGRectMake(40, 200, 310, 220));
        Require(CGRectIsEmpty([tracker keyboardFrameInView:parentVC.view]),
                @"Floating/undocked keyboard should be ignored");
        Require([tracker keyboardOverlapInView:parentVC.view] == 0.0,
                @"Floating/undocked keyboard should report 0 overlap");

        PostKeyboardNotification(UIKeyboardWillHideNotification, CGRectMake(0, 844, 390, 336));
        [sidebar closeImmediately];
        Require(!sidebar.visible, @"Second SettingsSidebar did not close");

        testWindow.hidden = YES;
        testWindow.rootViewController = nil;
        testWindow = nil;
        [appWindow makeKeyAndVisible];
    });

    // -------------------------------------------------------------------------
    // 7: Live StreamFrameViewController integration check
    // -------------------------------------------------------------------------
    OnMain(^{
        [tracker reset];
        AssertNoKeyboardLayoutGuideInSubtree(liveStreamVC.view, @"Test7-LiveStreamBeforeToggle");

        [(id<KeyboardCheckStreamVC>)liveStreamVC toggleStreamSettings];
        id<KeyboardCheckSidebar> liveSidebar = [liveStreamVC valueForKey:@"_settingsSidebar"];
        Require(liveSidebar != nil && liveSidebar.visible, @"Live StreamFrameViewController failed to open SettingsSidebar");

        UIViewController *liveContainer = [(id)liveSidebar valueForKey:@"_container"];
        ForceFullLayout(appWindow, liveStreamVC.view);
        AssertNoKeyboardLayoutGuideInSubtree(liveStreamVC.view, @"Test7-LiveStreamSettingsOpen");

        CGRect windowBounds = appWindow.bounds;
        CGRect liveKb = CGRectMake(0, windowBounds.size.height - 280.0, windowBounds.size.width, 280.0);
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, liveKb);
        ForceFullLayout(appWindow, liveStreamVC.view);
        AssertNoKeyboardLayoutGuideInSubtree(liveStreamVC.view, @"Test7-LiveStreamKeyboardShown");

        [(id<KeyboardCheckContainer>)liveContainer selectSection:2];
        ForceFullLayout(appWindow, liveStreamVC.view);
        AssertNoKeyboardLayoutGuideInSubtree(liveStreamVC.view, @"Test7-LiveStreamShortcutsTab");

        PostKeyboardNotification(UIKeyboardWillHideNotification, CGRectMake(0, windowBounds.size.height, windowBounds.size.width, 280.0));
        [(id<KeyboardCheckStreamVC>)liveStreamVC toggleStreamSettings];
        Require(!liveSidebar.visible, @"Live StreamFrameViewController failed to close SettingsSidebar");
        AssertNoKeyboardLayoutGuideInSubtree(liveStreamVC.view, @"Test7-LiveStreamAfterClose");
    });

    // -------------------------------------------------------------------------
    // 8: Full UIKit hide sequence (WillChangeFrame -> WillHide -> DidChangeFrame -> DidHide)
    //    must leave keyboardVisible == NO with zero phantom overlap.
    // -------------------------------------------------------------------------
    OnMain(^{
        [tracker reset];
        ForceFullLayout(appWindow, liveStreamVC.view);
        CGRect screenBounds = appWindow.screen.bounds;
        CGFloat safeBottom = MAX(0.0, liveStreamVC.view.safeAreaInsets.bottom);

        CGRect shownKb = CGRectMake(0, CGRectGetMaxY(screenBounds) - 300.0, CGRectGetWidth(screenBounds), 300.0);
        PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, shownKb);
        PostKeyboardNotification(UIKeyboardWillShowNotification, shownKb);
        PostKeyboardNotification(UIKeyboardDidChangeFrameNotification, shownKb);
        PostKeyboardNotification(UIKeyboardDidShowNotification, shownKb);
        Require(tracker.keyboardVisible, @"Test8: keyboard should be visible after show sequence");
        Require(fabs([tracker keyboardOverlapInView:liveStreamVC.view] - 300.0) < 1.0,
                [NSString stringWithFormat:@"Test8: expected ~300pt overlap, got %.1f", [tracker keyboardOverlapInView:liveStreamVC.view]]);

        CGRect offscreenKb = CGRectMake(0, CGRectGetMaxY(screenBounds), CGRectGetWidth(screenBounds), 300.0);
        NSArray<NSNotificationName> *hideSequence = @[
            UIKeyboardWillChangeFrameNotification,
            UIKeyboardWillHideNotification,
            UIKeyboardDidChangeFrameNotification,
            UIKeyboardDidHideNotification,
        ];
        for (NSNotificationName name in hideSequence) {
            PostKeyboardNotification(name, offscreenKb);
            Require(!tracker.keyboardVisible,
                    [NSString stringWithFormat:@"Test8: keyboardVisible must be NO after %@", name]);
            Require(CGRectIsEmpty(tracker.keyboardFrameInScreen),
                    [NSString stringWithFormat:@"Test8: keyboardFrameInScreen must be CGRectZero after %@", name]);
            Require([tracker keyboardOverlapInView:liveStreamVC.view] == 0.0,
                    [NSString stringWithFormat:@"Test8: expected 0 overlap after %@, got %.1f",
                     name, [tracker keyboardOverlapInView:liveStreamVC.view]]);
            CGRect effective = [tracker effectiveKeyboardLayoutFrameInView:liveStreamVC.view];
            Require(fabs(effective.size.height - safeBottom) < 0.5,
                    [NSString stringWithFormat:@"Test8: effectiveKeyboardLayoutFrame height expected %.1f (safeAreaBottom) after %@, got %.1f",
                     safeBottom, name, effective.size.height]);
        }

        // Verify effectiveKeyboardLayoutFrameInView: never shrinks below safeAreaInsets.bottom.
        if (safeBottom > 12.0) {
            CGRect tinyKb = CGRectMake(0, CGRectGetMaxY(screenBounds) - 10.0, CGRectGetWidth(screenBounds), 10.0);
            PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, tinyKb);
            CGRect effectiveTiny = [tracker effectiveKeyboardLayoutFrameInView:liveStreamVC.view];
            Require(fabs(effectiveTiny.size.height - safeBottom) < 0.5,
                    [NSString stringWithFormat:@"Test8: effectiveKeyboardLayoutFrame must be at least safeAreaBottom (%.1f), got %.1f",
                     safeBottom, effectiveTiny.size.height]);
            PostKeyboardNotification(UIKeyboardDidChangeFrameNotification, offscreenKb);
            Require(!tracker.keyboardVisible, @"Test8: keyboard should be hidden after tinyKb offscreen DidChangeFrame");
        }
    });

    // -------------------------------------------------------------------------
    // 9: Landscape-to-portrait rotation after an off-screen DidChangeFrame
    //    must produce zero phantom overlap.
    // -------------------------------------------------------------------------
    if (@available(iOS 16.0, *)) {
        OnMain(^{
            [tracker reset];
            UIWindowSceneGeometryPreferencesIOS *landscapePrefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscapeRight];
            [scene requestGeometryUpdateWithPreferences:landscapePrefs errorHandler:nil];
        });
        Require(WaitForConditionOnMain(5.0, ^BOOL {
            CGRect bounds = appWindow.screen.bounds;
            return bounds.size.width > bounds.size.height &&
                appWindow.bounds.size.width > appWindow.bounds.size.height;
        }), @"Test9: timed out rotating simulator scene to landscape");

        OnMain(^{
            ForceFullLayout(appWindow, liveStreamVC.view);
            CGRect landscapeScreen = appWindow.screen.bounds;
            CGRect landscapeShown = CGRectMake(0, CGRectGetMaxY(landscapeScreen) - 180.0, CGRectGetWidth(landscapeScreen), 180.0);
            PostKeyboardNotification(UIKeyboardWillChangeFrameNotification, landscapeShown);
            PostKeyboardNotification(UIKeyboardDidChangeFrameNotification, landscapeShown);
            Require(tracker.keyboardVisible, @"Test9: landscape keyboard should be visible");
            Require(fabs([tracker keyboardOverlapInView:liveStreamVC.view] - 180.0) < 1.0,
                    [NSString stringWithFormat:@"Test9: expected ~180pt landscape overlap, got %.1f",
                     [tracker keyboardOverlapInView:liveStreamVC.view]]);

            // Post an off-screen DidChangeFrame (no DidHide!) whose height would reach
            // the bottom edge of portrait if mistakenly retained across rotation.
            CGFloat tallOffscreenHeight = MAX(500.0, CGRectGetWidth(landscapeScreen) - CGRectGetHeight(landscapeScreen) + 60.0);
            CGRect landscapeOffscreen = CGRectMake(0, CGRectGetMaxY(landscapeScreen), CGRectGetWidth(landscapeScreen), tallOffscreenHeight);
            PostKeyboardNotification(UIKeyboardDidChangeFrameNotification, landscapeOffscreen);
            Require(!tracker.keyboardVisible, @"Test9: off-screen landscape DidChangeFrame must mark keyboard hidden");
            Require(CGRectIsEmpty(tracker.keyboardFrameInScreen), @"Test9: off-screen landscape DidChangeFrame must clear keyboardFrameInScreen");

            UIWindowSceneGeometryPreferencesIOS *portraitPrefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskPortrait];
            [scene requestGeometryUpdateWithPreferences:portraitPrefs errorHandler:nil];
        });
        Require(WaitForConditionOnMain(5.0, ^BOOL {
            CGRect bounds = appWindow.screen.bounds;
            return bounds.size.height > bounds.size.width &&
                appWindow.bounds.size.height > appWindow.bounds.size.width;
        }), @"Test9: timed out rotating simulator scene back to portrait");

        OnMain(^{
            ForceFullLayout(appWindow, liveStreamVC.view);
            CGFloat portraitSafeBottom = MAX(0.0, liveStreamVC.view.safeAreaInsets.bottom);
            Require(!tracker.keyboardVisible, @"Test9: keyboardVisible must remain NO after landscape->portrait rotation");
            Require(CGRectIsEmpty(tracker.keyboardFrameInScreen), @"Test9: keyboardFrameInScreen must remain CGRectZero after rotation");
            Require([tracker keyboardOverlapInView:liveStreamVC.view] == 0.0,
                    [NSString stringWithFormat:@"Test9: phantom overlap %.1f after landscape->portrait rotation",
                     [tracker keyboardOverlapInView:liveStreamVC.view]]);
            CGRect effective = [tracker effectiveKeyboardLayoutFrameInView:liveStreamVC.view];
            Require(fabs(effective.size.height - portraitSafeBottom) < 0.5,
                    [NSString stringWithFormat:@"Test9: effectiveKeyboardLayoutFrame height expected %.1f after rotation, got %.1f",
                     portraitSafeBottom, effective.size.height]);
        });
    }

    puts("Stream settings keyboard checks passed: active-parent keyboardLayoutGuide stress, portrait bottom-sheet, landscape sidebar, fold cramped mode, pre-existing keyboard, shortcuts tab + editor, floating keyboard filter, live StreamFrameViewController toggle, full hide sequence, and landscape-to-portrait rotation.");
}

__attribute__((constructor)) static void StartStreamSettingsKeyboardCheck(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            RunChecks();
            fflush(stdout);
            _exit(0);
        } @catch (NSException *exception) {
            fprintf(stderr, "StreamSettingsKeyboardCheck failed: %s\n", exception.description.UTF8String);
            fflush(stderr);
            _exit(1);
        }
    });
}
