#import <UIKit/UIKit.h>
#import <unistd.h>
#import <objc/runtime.h>

// Loaded into the simulator's Debug app to verify native UINavigationController
// push/pop and interactive edge-swipe back between DBDeviceListController and
// DBDeviceDetailController inside DeviceBrowserViewController.

@protocol PushCheckBrowser <NSObject>
@property (nonatomic, copy) void (^backToHosts)(void);
- (instancetype)initWithArtworkCache:(NSCache *)cache;
- (void)updateHosts:(NSArray *)hosts;
- (void)showHosts;
- (void)showHostsAnimated:(BOOL)animated;
- (void)showHost:(id)host allApps:(BOOL)allApps;
- (void)showHost:(id)host allApps:(BOOL)allApps animated:(BOOL)animated;
- (void)setInteractionEnabled:(BOOL)enabled;
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer;
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer;
- (void)navigationController:(UINavigationController *)navigationController
      willShowViewController:(UIViewController *)viewController
                    animated:(BOOL)animated;
- (void)navigationController:(UINavigationController *)navigationController
       didShowViewController:(UIViewController *)viewController
                    animated:(BOOL)animated;
@end

@protocol PushCheckMainFrame <NSObject>
- (void)updateAllHosts:(NSArray *)hosts;
- (void)updateAppsForHost:(id)host;
- (void)showHostSelectionView;
- (void)hostClicked:(id)host view:(UIView *)view;
- (void)beginForegroundRefresh;
@end

@protocol PushCheckLoadingFrame <NSObject>
- (void)showLoadingFrame:(void (^)(void))completion;
- (void)dismissLoadingFrame:(void (^)(void))completion;
- (BOOL)isShown;
@end

@interface PushCheckRefusingPresenter : UIViewController
@property (nonatomic) NSInteger presentAttempts;
@end

@implementation PushCheckRefusingPresenter
- (void)presentViewController:(UIViewController *)viewControllerToPresent
                     animated:(BOOL)flag
                   completion:(void (^)(void))completion {
    self.presentAttempts++;
    // Simulate UIKit silently dropping presentation without attaching or invoking completion.
}
@end

static void Require(BOOL condition, NSString *message) {
    if (!condition) {
        @throw [NSException exceptionWithName:@"DeviceDetailPushCheckFailed" reason:message userInfo:nil];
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
    __block BOOL finalResult = NO;
    OnMain(^{
        finalResult = predicate();
    });
    return finalResult;
}

static UIWindow *ActiveWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *window in windowScene.windows) {
            if (window.isKeyWindow) return window;
        }
        if (windowScene.windows.firstObject != nil) {
            return windowScene.windows.firstObject;
        }
    }
    return nil;
}

static id MakeHost(NSString *uuid, NSString *name) {
    id host = [NSClassFromString(@"TemporaryHost") new];
    [host setValue:uuid forKey:@"uuid"];
    [host setValue:name forKey:@"name"];
    [host setValue:@"127.0.0.1" forKey:@"activeAddress"];
    [host setValue:@47984 forKey:@"httpsPort"];
    [host setValue:@2 forKey:@"state"];     // StateOnline
    [host setValue:@2 forKey:@"pairState"]; // PairStatePaired

    id desktop = [NSClassFromString(@"TemporaryApp") new];
    [desktop setValue:@"Desktop" forKey:@"name"];
    [desktop setValue:@"1" forKey:@"id"];
    [desktop setValue:host forKey:@"host"];

    id steam = [NSClassFromString(@"TemporaryApp") new];
    [steam setValue:@"Steam" forKey:@"name"];
    [steam setValue:@"2" forKey:@"id"];
    [steam setValue:host forKey:@"host"];

    id hiddenApp = [NSClassFromString(@"TemporaryApp") new];
    [hiddenApp setValue:@"Hidden Utility" forKey:@"name"];
    [hiddenApp setValue:@"3" forKey:@"id"];
    [hiddenApp setValue:@YES forKey:@"hidden"];
    [hiddenApp setValue:host forKey:@"host"];

    [host setValue:[NSSet setWithObjects:desktop, steam, hiddenApp, nil] forKey:@"appList"];
    return host;
}

static void CheckDeviceBrowserPushNavigation(void) {
    __block UIWindow *window = nil;
    __block UIViewController *savedRoot = nil;
    __block UIViewController<PushCheckBrowser> *browser = nil;
    __block UINavigationController *embeddedNav = nil;
    __block UIViewController *listVC = nil;
    __block id hostA = nil;
    __block id hostB = nil;
    __block NSInteger backToHostsCount = 0;

    OnMain(^{
        window = ActiveWindow();
        Require(window != nil, @"No active UIWindow in simulator");
        savedRoot = window.rootViewController;

        hostA = MakeHost(@"push-check-host-a", @"Desktop Alpha");
        hostB = MakeHost(@"push-check-host-b", @"Desktop Beta");

        browser = (UIViewController<PushCheckBrowser> *)[(id<PushCheckBrowser>)[NSClassFromString(@"DeviceBrowserViewController") alloc] initWithArtworkCache:[NSCache new]];
        __weak typeof(browser) weakBrowser = browser;
        browser.backToHosts = ^{
            backToHostsCount++;
            [weakBrowser showHosts];
        };
        [browser updateHosts:@[hostA, hostB]];

        window.rootViewController = browser;
        [window makeKeyAndVisible];
        [browser.view layoutIfNeeded];

        embeddedNav = [browser valueForKey:@"_nav"];
        listVC = [browser valueForKey:@"_list"];

        Require([embeddedNav isKindOfClass:UINavigationController.class], @"DeviceBrowserViewController did not embed a UINavigationController");
        Require(embeddedNav.navigationBarHidden, @"Embedded navigation controller should keep its navigationBar hidden");
        Require(embeddedNav.delegate == (id<UINavigationControllerDelegate>)browser, @"DeviceBrowserViewController is not _nav.delegate");
        Require(embeddedNav.viewControllers.count == 1 && embeddedNav.topViewController == listVC, @"Embedded navigation controller root is not DBDeviceListController");
        Require(embeddedNav.interactivePopGestureRecognizer != nil, @"Embedded navigation controller has no interactivePopGestureRecognizer");
        Require(!embeddedNav.interactivePopGestureRecognizer.enabled,
                @"interactivePopGestureRecognizer.enabled must be NO at root DBDeviceListController");
        Require(embeddedNav.interactivePopGestureRecognizer.delegate == (id<UIGestureRecognizerDelegate>)browser, @"DeviceBrowserViewController is not interactivePopGestureRecognizer.delegate");
        Require(![browser gestureRecognizerShouldBegin:embeddedNav.interactivePopGestureRecognizer],
                @"interactivePopGestureRecognizer must NOT begin at root (causes UIKit nav freeze)");
        Require(backToHostsCount == 0, @"backToHosts fired spuriously on initial root presentation");
    });

    @try {
        // 1) Push hostA animated
        OnMain(^{
            [browser showHost:hostA allApps:NO animated:YES];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return embeddedNav.viewControllers.count == 2 &&
                   embeddedNav.transitionCoordinator == nil &&
                   [browser valueForKey:@"_detail"] == embeddedNav.topViewController;
        }), @"showHost:allApps:animated:YES did not push DBDeviceDetailController");

        __block UIViewController *firstDetail = nil;
        OnMain(^{
            firstDetail = embeddedNav.topViewController;
            [firstDetail.view layoutIfNeeded];
            Require([firstDetail isKindOfClass:NSClassFromString(@"DBDeviceDetailController")], @"Top VC after push is not DBDeviceDetailController");
            Require([[[firstDetail valueForKey:@"host"] valueForKey:@"uuid"] isEqualToString:@"push-check-host-a"], @"Pushed detail has wrong host");
            Require(![[firstDetail valueForKey:@"allApps"] boolValue], @"Pushed detail should start with allApps == NO");
            Require(CGRectEqualToRect(firstDetail.view.bounds, embeddedNav.view.bounds),
                    @"Detail view should occupy full embedded nav bounds for seamless edge-shadow transitions");
            UICollectionView *detailCV = [firstDetail valueForKey:@"collectionView"];
            Require(detailCV != nil, @"DBDeviceDetailController did not expose collectionView");
            Require(detailCV.frame.origin.y + 0.5 >= firstDetail.view.safeAreaInsets.top,
                    @"Detail collectionView overlapped top safe area inset");
            Require(embeddedNav.interactivePopGestureRecognizer.enabled,
                    @"interactivePopGestureRecognizer.enabled should be YES after pushing detail");
            Require(![[browser valueForKey:@"_isTransitioning"] boolValue],
                    @"_isTransitioning should be NO after push completes");
            Require([browser gestureRecognizerShouldBegin:embeddedNav.interactivePopGestureRecognizer],
                    @"interactivePopGestureRecognizer should allow beginning when detail is pushed");
            Require([browser gestureRecognizer:embeddedNav.interactivePopGestureRecognizer
        shouldBeRequiredToFailByGestureRecognizer:detailCV.panGestureRecognizer],
                    @"Detail collectionView pan gesture should yield to interactivePopGestureRecognizer");

            [browser setInteractionEnabled:NO];
            Require(![browser gestureRecognizerShouldBegin:embeddedNav.interactivePopGestureRecognizer],
                    @"interactivePopGestureRecognizer must not begin when interaction is disabled");
            [browser setInteractionEnabled:YES];
            Require([browser gestureRecognizerShouldBegin:embeddedNav.interactivePopGestureRecognizer],
                    @"interactivePopGestureRecognizer did not re-enable when interaction was restored");
        });

        // 2) Same-host showHost: updates in-place (no duplicate push)
        OnMain(^{
            [browser showHost:hostA allApps:YES animated:YES];
            Require(embeddedNav.viewControllers.count == 2, @"Same-host showHost: pushed a duplicate VC");
            Require(embeddedNav.topViewController == firstDetail, @"Same-host showHost: replaced the detail VC instead of refreshing in-place");
            Require([[firstDetail valueForKey:@"allApps"] boolValue], @"Same-host showHost: did not update allApps in-place");
            Require(backToHostsCount == 0, @"Same-host showHost: unexpectedly invoked backToHosts");
        });

        // 3) Different-host showHost: replaces top detail cleanly without flashing list or invoking backToHosts
        OnMain(^{
            [browser showHost:hostB allApps:NO animated:YES];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return embeddedNav.viewControllers.count == 2 &&
                   embeddedNav.transitionCoordinator == nil &&
                   embeddedNav.topViewController != firstDetail &&
                   [browser valueForKey:@"_detail"] == embeddedNav.topViewController;
        }), @"Different-host showHost: did not replace top detail controller");

        OnMain(^{
            UIViewController *secondDetail = embeddedNav.topViewController;
            Require([[[secondDetail valueForKey:@"host"] valueForKey:@"uuid"] isEqualToString:@"push-check-host-b"],
                    @"Replaced detail has wrong host UUID");
            Require(backToHostsCount == 0, @"Different-host replacement should not invoke backToHosts");
        });

        // 4) Cancelled interactive swipe-back keeps _detail intact and does NOT invoke backToHosts
        OnMain(^{
            UIViewController *currentDetail = embeddedNav.topViewController;
            [browser navigationController:embeddedNav willShowViewController:listVC animated:YES];
            [browser navigationController:embeddedNav willShowViewController:currentDetail animated:YES];
            [browser navigationController:embeddedNav didShowViewController:currentDetail animated:YES];
            Require([browser valueForKey:@"_detail"] == currentDetail, @"Cancelled swipe cleared _detail");
            Require(embeddedNav.viewControllers.count == 2, @"Cancelled swipe altered nav stack");
            Require(backToHostsCount == 0, @"Cancelled swipe must NOT invoke backToHosts");
            Require(embeddedNav.interactivePopGestureRecognizer.enabled,
                    @"interactivePopGestureRecognizer.enabled must remain YES after cancelled swipe-back");
            Require(![[browser valueForKey:@"_isTransitioning"] boolValue],
                    @"_isTransitioning must reset to NO after cancelled swipe-back");
            Require([browser gestureRecognizerShouldBegin:embeddedNav.interactivePopGestureRecognizer],
                    @"interactivePopGestureRecognizer should allow beginning after cancelled swipe-back");
        });

        // 5) Programmatic pop via showHostsAnimated:YES pops cleanly without invoking backToHosts
        OnMain(^{
            [browser showHostsAnimated:YES];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return embeddedNav.viewControllers.count == 1 &&
                   embeddedNav.transitionCoordinator == nil &&
                   embeddedNav.topViewController == listVC &&
                   [browser valueForKey:@"_detail"] == nil;
        }), @"Programmatic showHostsAnimated:YES did not pop back to list");

        OnMain(^{
            Require(backToHostsCount == 0, @"Programmatic showHosts should not re-trigger backToHosts");
            Require(!embeddedNav.interactivePopGestureRecognizer.enabled,
                    @"interactivePopGestureRecognizer.enabled must return to NO at root after programmatic pop");
            Require(![[browser valueForKey:@"_isTransitioning"] boolValue],
                    @"_isTransitioning must be NO after programmatic pop");
            Require(![browser gestureRecognizerShouldBegin:embeddedNav.interactivePopGestureRecognizer],
                    @"interactivePopGestureRecognizer must return NO again after returning to root");
        });

        // 6) Interactive pop completion invokes backToHosts exactly once without double-pop
        OnMain(^{
            [browser showHost:hostA allApps:NO animated:NO];
            Require(embeddedNav.viewControllers.count == 2, @"Non-animated push failed");
            Require(embeddedNav.interactivePopGestureRecognizer.enabled,
                    @"interactivePopGestureRecognizer.enabled should be YES after non-animated push");
            // Directly pop on _nav (mirroring UIKit's interactivePopGestureRecognizer completion,
            // where _programmaticPopInProgress is NO).
            [embeddedNav popViewControllerAnimated:YES];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return embeddedNav.viewControllers.count == 1 &&
                   embeddedNav.transitionCoordinator == nil &&
                   [browser valueForKey:@"_detail"] == nil &&
                   backToHostsCount == 1;
        }), @"Interactive pop completion did not sync via backToHosts exactly once");

        OnMain(^{
            Require(backToHostsCount == 1, @"Interactive pop completion invoked backToHosts more than once");
            Require(embeddedNav.topViewController == listVC, @"Nav stack did not land cleanly on list after interactive pop");
            Require(!embeddedNav.interactivePopGestureRecognizer.enabled,
                    @"interactivePopGestureRecognizer.enabled must return to NO after completed swipe-back");
            Require(![[browser valueForKey:@"_isTransitioning"] boolValue],
                    @"_isTransitioning must be NO after completed swipe-back");
        });

        // 6b) Rapid push -> swipe cancel -> swipe complete -> immediate re-push keeps controls interactive
        OnMain(^{
            backToHostsCount = 0;
            [browser showHost:hostA allApps:NO animated:YES];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return embeddedNav.viewControllers.count == 2 &&
                   embeddedNav.transitionCoordinator == nil &&
                   embeddedNav.interactivePopGestureRecognizer.enabled;
        }), @"Rapid cycle: initial push failed");

        OnMain(^{
            UIViewController *activeDetail = embeddedNav.topViewController;
            [browser navigationController:embeddedNav willShowViewController:listVC animated:YES];
            [browser navigationController:embeddedNav willShowViewController:activeDetail animated:YES];
            [browser navigationController:embeddedNav didShowViewController:activeDetail animated:YES];
            Require(embeddedNav.interactivePopGestureRecognizer.enabled,
                    @"Rapid cycle: swipe cancel left interactivePopGestureRecognizer disabled");
            Require(browser.view.userInteractionEnabled,
                    @"Rapid cycle: swipe cancel disabled browser interaction");
            [embeddedNav popViewControllerAnimated:YES];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return embeddedNav.viewControllers.count == 1 &&
                   embeddedNav.transitionCoordinator == nil &&
                   [browser valueForKey:@"_detail"] == nil &&
                   !embeddedNav.interactivePopGestureRecognizer.enabled &&
                   backToHostsCount == 1;
        }), @"Rapid cycle: swipe complete did not settle back to root");

        OnMain(^{
            [browser showHost:hostB allApps:NO animated:YES];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return embeddedNav.viewControllers.count == 2 &&
                   embeddedNav.transitionCoordinator == nil &&
                   [browser valueForKey:@"_detail"] == embeddedNav.topViewController &&
                   embeddedNav.interactivePopGestureRecognizer.enabled &&
                   ![[browser valueForKey:@"_isTransitioning"] boolValue] &&
                   browser.view.userInteractionEnabled;
        }), @"Rapid cycle: immediate re-push after swipe-back wedged or lost interactivity");

        OnMain(^{
            Require([[[embeddedNav.topViewController valueForKey:@"host"] valueForKey:@"uuid"] isEqualToString:@"push-check-host-b"],
                    @"Rapid cycle: re-pushed detail has wrong host");
            Require([browser gestureRecognizerShouldBegin:embeddedNav.interactivePopGestureRecognizer],
                    @"Rapid cycle: interactive pop cannot begin after re-push");
            [browser showHostsAnimated:NO];
            Require(embeddedNav.viewControllers.count == 1 && !embeddedNav.interactivePopGestureRecognizer.enabled,
                    @"Rapid cycle: cleanup pop failed");
        });

        // 7) Removing the currently displayed host via updateHosts: pops back cleanly
        OnMain(^{
            backToHostsCount = 0;
            [browser showHost:hostA allApps:NO animated:NO];
            Require(embeddedNav.viewControllers.count == 2, @"Failed to push hostA for removal test");
            [browser updateHosts:@[hostB]];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return embeddedNav.viewControllers.count == 1 &&
                   embeddedNav.transitionCoordinator == nil &&
                   [browser valueForKey:@"_detail"] == nil &&
                   backToHostsCount == 1;
        }), @"Removing active host in updateHosts: did not return cleanly to list");

        // 8) MainFrameViewController interactive-pop state sync
        __block UIViewController<PushCheckMainFrame> *mainVC = nil;
        __block UINavigationController *outerNav = nil;
        __block UIViewController<PushCheckBrowser> *mainBrowser = nil;
        __block UINavigationController *mainEmbeddedNav = nil;
        OnMain(^{
            mainVC = (UIViewController<PushCheckMainFrame> *)[(UICollectionViewController *)[NSClassFromString(@"MainFrameViewController") alloc]
                                                              initWithCollectionViewLayout:[UICollectionViewFlowLayout new]];
            outerNav = [(UINavigationController *)[NSClassFromString(@"SideLanternNavigationController") alloc]
                        initWithRootViewController:mainVC];
            window.rootViewController = outerNav;
            [window makeKeyAndVisible];
            [outerNav.view layoutIfNeeded];

            mainBrowser = [mainVC valueForKey:@"_deviceBrowser"];
            Require(mainBrowser != nil, @"MainFrameViewController did not configure _deviceBrowser");
            mainEmbeddedNav = [mainBrowser valueForKey:@"_nav"];
            Require(mainEmbeddedNav != nil && mainEmbeddedNav.viewControllers.count == 1,
                    @"MainFrameViewController's _deviceBrowser did not initialize embedded _nav at root");

            id discMan = [mainVC valueForKey:@"_discMan"];
            if ([discMan respondsToSelector:NSSelectorFromString(@"stopDiscovery")]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [discMan performSelector:NSSelectorFromString(@"stopDiscovery")];
#pragma clang diagnostic pop
            }
            [mainVC setValue:nil forKey:@"_discMan"];
            [mainVC setValue:@YES forKey:@"_background"];
        });
        // Drain any already-queued mDNS updateAllHosts: main-queue dispatch before pushing hostA.
        usleep(100000);
        OnMain(^{
            [mainBrowser updateHosts:@[hostA]];
            [mainVC setValue:hostA forKey:@"_selectedHost"];
            [mainVC setValue:@YES forKey:@"_showHiddenApps"];
            [mainVC updateAppsForHost:hostA];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return mainEmbeddedNav.viewControllers.count == 2 &&
                   mainEmbeddedNav.transitionCoordinator == nil;
        }), @"MainFrameViewController updateAppsForHost: did not push detail on _deviceBrowser");

        // Trigger an interactive-style pop directly on mainEmbeddedNav and verify MainFrameViewController resets state
        OnMain(^{
            [mainEmbeddedNav popViewControllerAnimated:YES];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return mainEmbeddedNav.viewControllers.count == 1 &&
                   mainEmbeddedNav.transitionCoordinator == nil &&
                   [mainVC valueForKey:@"_selectedHost"] == nil;
        }), @"Interactive pop did not clear MainFrameViewController._selectedHost");

        OnMain(^{
            Require(![[mainVC valueForKey:@"_showHiddenApps"] boolValue],
                    @"Interactive pop did not reset MainFrameViewController._showHiddenApps");
            Require([mainVC valueForKey:@"_sortedAppList"] == nil,
                    @"Interactive pop did not clear MainFrameViewController._sortedAppList");
            Require([mainBrowser valueForKey:@"_detail"] == nil,
                    @"Interactive pop did not clear DeviceBrowserViewController._detail");
            Require(outerNav.viewControllers.count == 1 && outerNav.topViewController == mainVC,
                    @"Outer SideLanternNavigationController stack was unexpectedly modified");
        });

        // 9) LoadingFrameViewController dismissal completion queue (overlapping dismiss calls)
        __block NSInteger loadingCompletions = 0;
        __block UIViewController<PushCheckLoadingFrame> *loadingFrame = nil;
        OnMain(^{
            NSString *storyboardName = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"iPad" : @"iPhone";
            UIStoryboard *storyboard = [UIStoryboard storyboardWithName:storyboardName bundle:nil];
            loadingFrame = (UIViewController<PushCheckLoadingFrame> *)[storyboard instantiateViewControllerWithIdentifier:@"loadingFrame"];
            Require(loadingFrame != nil, @"Failed to instantiate loadingFrame from storyboard");
            // Synchronous when not presented
            [loadingFrame dismissLoadingFrame:^{ loadingCompletions++; }];
            Require(loadingCompletions == 1, @"dismissLoadingFrame: should run completion synchronously when not presented");

            loadingCompletions = 0;
            [loadingFrame showLoadingFrame:^{
                [loadingFrame dismissLoadingFrame:^{ loadingCompletions++; }];
                [loadingFrame dismissLoadingFrame:^{ loadingCompletions++; }];
            }];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return ![loadingFrame isShown] && loadingCompletions == 2;
        }), @"Overlapping dismissLoadingFrame: calls dropped a completion handler");

        // 10) LoadingFrameViewController with presented == YES and presentingViewController == nil
        //     must NOT wedge dismissing = YES or drop completions.
        __block NSInteger orphanCompletions = 0;
        OnMain(^{
            Require(loadingFrame.presentingViewController == nil,
                    @"Expected loadingFrame to be unpresented before orphan-state check");
            [loadingFrame setValue:@YES forKey:@"presented"];
            [loadingFrame dismissLoadingFrame:^{ orphanCompletions++; }];
            Require(orphanCompletions == 1,
                    @"dismissLoadingFrame: with presented == YES and presentingViewController == nil did not complete immediately");
            Require(![loadingFrame isShown],
                    @"Orphan dismissLoadingFrame: left presented == YES");
            Require(![[loadingFrame valueForKey:@"dismissing"] boolValue],
                    @"Orphan dismissLoadingFrame: left dismissing == YES");
            // Subsequent dismiss must still work cleanly
            [loadingFrame dismissLoadingFrame:^{ orphanCompletions++; }];
            Require(orphanCompletions == 2,
                    @"Subsequent dismissLoadingFrame: after orphan recovery failed to run completion");
        });

        // 11) LoadingFrameViewController dismissed while a child UIAlertController is mid-dismiss
        //     (simulating pairSuccessful: race): both must dismiss cleanly and completion must fire.
        __block NSInteger childRaceCompletions = 0;
        __block BOOL childAlertPresented = NO;
        OnMain(^{
            [loadingFrame showLoadingFrame:^{
                UIAlertController *childAlert = [UIAlertController alertControllerWithTitle:@"Pairing"
                                                                                    message:@"Enter PIN"
                                                                             preferredStyle:UIAlertControllerStyleAlert];
                [childAlert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                                               style:UIAlertActionStyleCancel
                                                             handler:nil]];
                [loadingFrame presentViewController:childAlert animated:NO completion:^{
                    childAlertPresented = YES;
                    // Begin animated dismissal of childAlert and immediately request loadingFrame dismissal
                    [childAlert dismissViewControllerAnimated:YES completion:nil];
                    [loadingFrame dismissLoadingFrame:^{
                        childRaceCompletions++;
                    }];
                }];
            }];
        });
        Require(WaitForConditionOnMain(3.0, ^BOOL {
            return childAlertPresented &&
                   ![loadingFrame isShown] &&
                   ![[loadingFrame valueForKey:@"dismissing"] boolValue] &&
                   loadingFrame.presentingViewController == nil &&
                   loadingFrame.presentedViewController == nil &&
                   childRaceCompletions == 1;
        }), @"dismissLoadingFrame: wedged or dropped completion when child alert was mid-dismiss");

        // 12) LoadingFrameViewController dismissLoadingFrame: called off main thread executes completion on main thread
        __block BOOL bgCompletionRanOnMain = NO;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [loadingFrame dismissLoadingFrame:^{
                bgCompletionRanOnMain = NSThread.isMainThread;
            }];
        });
        Require(WaitForConditionOnMain(2.0, ^BOOL {
            return bgCompletionRanOnMain;
        }), @"Background-thread dismissLoadingFrame: did not invoke completion on main thread");

        // 13) LoadingFrameViewController showLoadingFrame: called while outer SideLanternNavigationController
        //     has an active popToRootViewControllerAnimated:YES transition must NOT drop completion or wedge interaction.
        __block BOOL popTransitionShowCompleted = NO;
        __block BOOL popTransitionDismissCompleted = NO;
        __block UIViewController *dummyStreamVC = nil;
        OnMain(^{
            dummyStreamVC = [[UIViewController alloc] init];
            dummyStreamVC.view.backgroundColor = UIColor.blackColor;
            [outerNav pushViewController:dummyStreamVC animated:NO];
            [outerNav.view layoutIfNeeded];
        });
        Require(WaitForConditionOnMain(2.0, ^BOOL {
            return outerNav.viewControllers.count == 2 &&
                   outerNav.topViewController == dummyStreamVC &&
                   dummyStreamVC.view.window != nil &&
                   outerNav.transitionCoordinator == nil;
        }), @"Failed to settle dummy VC push onto outerNav");

        OnMain(^{
            [mainBrowser setInteractionEnabled:NO];
            [outerNav popToRootViewControllerAnimated:YES];
            Require(outerNav.transitionCoordinator != nil,
                    @"Expected outerNav.transitionCoordinator to be active during animated popToRoot");

            [loadingFrame showLoadingFrame:^{
                popTransitionShowCompleted = YES;
                [mainBrowser setInteractionEnabled:YES];
                [loadingFrame dismissLoadingFrame:^{
                    popTransitionDismissCompleted = YES;
                }];
            }];
        });
        Require(WaitForConditionOnMain(3.0, ^BOOL {
            return outerNav.viewControllers.count == 1 &&
                   outerNav.transitionCoordinator == nil &&
                   popTransitionShowCompleted &&
                   popTransitionDismissCompleted &&
                   ![loadingFrame isShown] &&
                   loadingFrame.presentingViewController == nil &&
                   mainBrowser.view.userInteractionEnabled;
        }), @"showLoadingFrame: during active outerNav popToRoot dropped completion or wedged _deviceBrowser interaction");

        // 14) MainFrameViewController fast-path hostClicked: keeps interaction enabled, and
        //     beginForegroundRefresh during outerNav pop transition defers cleanly without wedging interaction.
        __block id popHost = nil;
        __block UIViewController<PushCheckLoadingFrame> *popLoadingFrame = nil;
        OnMain(^{
            NSString *storyboardName = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"iPad" : @"iPhone";
            UIStoryboard *storyboard = [UIStoryboard storyboardWithName:storyboardName bundle:nil];
            popLoadingFrame = (UIViewController<PushCheckLoadingFrame> *)[storyboard instantiateViewControllerWithIdentifier:@"loadingFrame"];
            Require(popLoadingFrame != nil, @"Failed to instantiate dedicated loadingFrame for Test 14");

            popHost = MakeHost(@"push-check-pop-host", @"Desktop Return");
            [popHost setValue:@"127.0.0.1:1" forKey:@"activeAddress"];
            [popHost setValue:@1 forKey:@"httpsPort"];
            [mainVC setValue:popLoadingFrame forKey:@"_loadingFrame"];
            [mainVC setValue:@YES forKey:@"_background"];
            [mainVC updateAllHosts:@[popHost]];
        });
        Require(WaitForConditionOnMain(2.0, ^BOOL {
            NSArray *hosts = [mainBrowser valueForKey:@"_hosts"];
            return hosts.count == 1 && hosts.firstObject == popHost;
        }), @"MainFrameViewController updateAllHosts: did not propagate popHost to _deviceBrowser");
        OnMain(^{
            [mainVC hostClicked:popHost view:mainBrowser.view];
            Require(mainBrowser.view.userInteractionEnabled,
                    @"Fast-path hostClicked: unnecessarily disabled _deviceBrowser interaction");
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return mainEmbeddedNav.viewControllers.count == 2 &&
                   mainEmbeddedNav.transitionCoordinator == nil &&
                   mainBrowser.view.userInteractionEnabled;
        }), @"Fast-path hostClicked: did not present detail with interaction enabled");

        __block UIViewController *dummyStreamVC2 = nil;
        OnMain(^{
            dummyStreamVC2 = [[UIViewController alloc] init];
            dummyStreamVC2.view.backgroundColor = UIColor.blackColor;
            [outerNav pushViewController:dummyStreamVC2 animated:NO];
            [outerNav.view layoutIfNeeded];
        });
        Require(WaitForConditionOnMain(2.0, ^BOOL {
            return outerNav.viewControllers.count == 2 &&
                   outerNav.topViewController == dummyStreamVC2 &&
                   dummyStreamVC2.view.window != nil &&
                   outerNav.transitionCoordinator == nil;
        }), @"Failed to settle dummy VC push for foreground-refresh pop check");

        OnMain(^{
            [mainVC setValue:@NO forKey:@"_background"];
            // Pop back to mainVC; viewWillAppear: -> beginForegroundRefresh runs while outerNav has an active transition.
            [outerNav popToRootViewControllerAnimated:YES];
            Require(outerNav.transitionCoordinator != nil,
                    @"Expected active transitionCoordinator during MainFrame return pop");
            // Because refreshSelectedHostIfNeeded defers until the pop completes, interaction must not be wedged mid-pop.
            Require(mainBrowser.view.userInteractionEnabled,
                    @"beginForegroundRefresh disabled _deviceBrowser interaction before outer pop transition settled");
        });
        Require(WaitForConditionOnMain(4.0, ^BOOL {
            return outerNav.viewControllers.count == 1 &&
                   outerNav.transitionCoordinator == nil &&
                   ![popLoadingFrame isShown] &&
                   ![[mainVC valueForKey:@"_hostClickOperationInProgress"] boolValue] &&
                   [[popHost valueForKey:@"state"] integerValue] == 1 && // StateOffline proves deferred hostClicked: executed
                   mainBrowser.view.userInteractionEnabled &&
                   mainEmbeddedNav.viewControllers.count == 1 &&
                   !mainEmbeddedNav.interactivePopGestureRecognizer.enabled;
        }), @"MainFrameViewController left _loadingFrame or _deviceBrowser wedged after outerNav pop");
        OnMain(^{
            [mainVC setValue:@YES forKey:@"_background"];
        });

        // 15) LoadingFrameViewController showLoadingFrame: when presentViewController: refuses or presenter is detached
        //     must reset isShown == NO and invoke completion.
        __block NSInteger refusedShowCompletions = 0;
        __block NSInteger detachedShowCompletions = 0;
        __block PushCheckRefusingPresenter *refusingPresenter = nil;
        OnMain(^{
            refusingPresenter = [[PushCheckRefusingPresenter alloc] init];
            window.rootViewController = refusingPresenter;
            [window makeKeyAndVisible];
            [refusingPresenter.view layoutIfNeeded];
        });
        Require(WaitForConditionOnMain(1.0, ^BOOL {
            return window.rootViewController == refusingPresenter &&
                   refusingPresenter.viewIfLoaded.window == window;
        }), @"Failed to attach refusingPresenter to window");
        OnMain(^{
            [loadingFrame showLoadingFrame:^{
                refusedShowCompletions++;
            }];
            Require(refusingPresenter.presentAttempts == 1,
                    @"Expected LoadingFrameViewController to attempt presentation on refusing presenter");
            Require(refusedShowCompletions == 1,
                    @"showLoadingFrame: dropped completion when presentViewController: silently refused");
            Require(![loadingFrame isShown],
                    @"showLoadingFrame: left isShown == YES after presentViewController: silently refused");

            // Detached presenter (window.rootViewController == nil)
            window.rootViewController = nil;
            [loadingFrame showLoadingFrame:^{
                detachedShowCompletions++;
            }];
            Require(detachedShowCompletions == 1,
                    @"showLoadingFrame: dropped completion when presenter was detached/nil");
            Require(![loadingFrame isShown],
                    @"showLoadingFrame: left isShown == YES when presenter was detached/nil");

            // Restore outerNav for test 16
            window.rootViewController = outerNav;
            [window makeKeyAndVisible];
            [outerNav.view layoutIfNeeded];
        });
        Require(WaitForConditionOnMain(1.0, ^BOOL {
            return window.rootViewController == outerNav &&
                   outerNav.viewIfLoaded.window == window;
        }), @"Failed to restore outerNav to window before Test 16");

        // 16) LoadingFrameViewController showLoadingFrame: called while dismissing == YES
        //     must queue cleanly and invoke completion after dismissal finishes.
        __block BOOL reShowCompleted = NO;
        __block BOOL reShowChildPresented = NO;
        __block BOOL reShowDismissCompleted = NO;
        OnMain(^{
            [loadingFrame showLoadingFrame:^{
                UIAlertController *childAlert = [UIAlertController alertControllerWithTitle:@"Busy"
                                                                                    message:@"Dismiss race"
                                                                             preferredStyle:UIAlertControllerStyleAlert];
                [childAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
                [loadingFrame presentViewController:childAlert animated:NO completion:^{
                    reShowChildPresented = YES;
                    [childAlert dismissViewControllerAnimated:YES completion:nil];
                    [loadingFrame dismissLoadingFrame:nil];
                    Require([[loadingFrame valueForKey:@"dismissing"] boolValue],
                            @"Expected loadingFrame.dismissing == YES while child alert is mid-dismiss");
                    [loadingFrame showLoadingFrame:^{
                        reShowCompleted = YES;
                        [loadingFrame dismissLoadingFrame:^{
                            reShowDismissCompleted = YES;
                        }];
                    }];
                }];
            }];
        });
        Require(WaitForConditionOnMain(3.5, ^BOOL {
            return reShowChildPresented &&
                   reShowCompleted &&
                   reShowDismissCompleted &&
                   ![loadingFrame isShown] &&
                   ![[loadingFrame valueForKey:@"dismissing"] boolValue] &&
                   loadingFrame.presentingViewController == nil;
        }), @"showLoadingFrame: while dismissing == YES dropped completion or wedged state");

        // 17) LoadingFrameViewController dismissLoadingFrame: called while showLoadingFrame: is mid-presentation,
        //     followed immediately by a new showLoadingFrame: queued during dismissing:
        //     must NOT prematurely fire the queued post-dismiss callback, drop callbacks, or double-invoke them.
        __block NSInteger midPresentShow1Count = 0;
        __block NSInteger midPresentDismiss1Count = 0;
        __block NSInteger midPresentShow2Count = 0;
        __block NSInteger midPresentDismiss2Count = 0;
        __block BOOL midPresentShow2RanWhileDismissing = NO;
        __block BOOL midPresentShow2SawDismiss1Complete = NO;
        OnMain(^{
            [loadingFrame showLoadingFrame:^{
                midPresentShow1Count++;
            }];
            Require([[loadingFrame valueForKey:@"presented"] boolValue] &&
                    [[loadingFrame valueForKey:@"presenting"] boolValue],
                    @"Expected loadingFrame to be mid-presentation (presented && presenting)");
            Require(midPresentShow1Count == 0,
                    @"Expected show1 completion to still be async/in-flight");

            [loadingFrame dismissLoadingFrame:^{
                midPresentDismiss1Count++;
            }];
            Require(midPresentShow1Count == 1,
                    @"Cancelling mid-presentation should drain show1 completion exactly once");
            Require([[loadingFrame valueForKey:@"dismissing"] boolValue],
                    @"Expected loadingFrame.dismissing == YES after dismiss-during-present");

            [loadingFrame showLoadingFrame:^{
                midPresentShow2Count++;
                midPresentShow2RanWhileDismissing = [[loadingFrame valueForKey:@"dismissing"] boolValue];
                midPresentShow2SawDismiss1Complete = (midPresentDismiss1Count == 1);
                [loadingFrame dismissLoadingFrame:^{
                    midPresentDismiss2Count++;
                }];
            }];
            Require(midPresentShow2Count == 0,
                    @"show2 must remain queued until dismissal completes");
        });
        Require(WaitForConditionOnMain(3.5, ^BOOL {
            return midPresentShow1Count == 1 &&
                   midPresentDismiss1Count == 1 &&
                   midPresentShow2Count == 1 &&
                   midPresentDismiss2Count == 1 &&
                   ![loadingFrame isShown] &&
                   ![[loadingFrame valueForKey:@"dismissing"] boolValue] &&
                   loadingFrame.presentingViewController == nil;
        }), @"dismiss-during-present + queued showAfterDismiss dropped callbacks or wedged state");
        OnMain(^{
            Require(midPresentShow1Count == 1, @"show1 callback fired more than once");
            Require(midPresentShow2Count == 1, @"show2 callback fired more than once");
            Require(!midPresentShow2RanWhileDismissing,
                    @"Stale presentViewController: completion prematurely fired post-dismiss show2 while dismissing == YES");
            Require(midPresentShow2SawDismiss1Complete,
                    @"post-dismiss show2 fired before dismiss1 completed");
        });

        // 18) Interactive swipe-back completing (didShowViewController:_list) immediately followed by
        //     synchronous MainFrameViewController.hostClicked: BEFORE the main queue drains deferred backToHosts():
        //     must NOT clobber _selectedHost to nil or swallow the newly tapped host.
        __block id retapHostA = nil;
        __block id retapHostB = nil;
        OnMain(^{
            retapHostA = MakeHost(@"push-check-retap-a", @"Retap Alpha");
            [retapHostA setValue:@"127.0.0.1:1" forKey:@"activeAddress"];
            [retapHostA setValue:@1 forKey:@"httpsPort"];
            retapHostB = MakeHost(@"push-check-retap-b", @"Retap Beta");
            [retapHostB setValue:@"127.0.0.1:1" forKey:@"activeAddress"];
            [retapHostB setValue:@1 forKey:@"httpsPort"];
            [mainVC setValue:@YES forKey:@"_background"];
            [mainVC updateAllHosts:@[retapHostA, retapHostB]];
        });
        Require(WaitForConditionOnMain(2.0, ^BOOL {
            NSArray *hosts = [mainBrowser valueForKey:@"_hosts"];
            return hosts.count == 2;
        }), @"Failed to propagate retap hosts to _deviceBrowser");

        OnMain(^{
            [mainVC hostClicked:retapHostA view:mainBrowser.view];
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return mainEmbeddedNav.viewControllers.count == 2 &&
                   mainEmbeddedNav.transitionCoordinator == nil &&
                   [mainVC valueForKey:@"_selectedHost"] == retapHostA;
        }), @"Failed to push retapHostA before swipe-back + fast re-tap test");

        OnMain(^{
            // Mirror completed interactive swipe-back landing on _list (with _programmaticPopInProgress == NO):
            // pop _nav to root and deliver didShowViewController:_list so deferred backToHosts() is enqueued
            // onto the main queue right before the user's immediate re-tap runs.
            UIViewController *mainListVC = [mainBrowser valueForKey:@"_list"];
            [mainEmbeddedNav popViewControllerAnimated:NO];
            [mainBrowser navigationController:mainEmbeddedNav didShowViewController:mainListVC animated:YES];
            Require(mainEmbeddedNav.viewControllers.count == 1,
                    @"Expected mainEmbeddedNav at root immediately after swipe-back completion");
            Require([mainBrowser valueForKey:@"_detail"] == nil,
                    @"Expected _detail cleared synchronously in didShowViewController:_list");

            // Synchronously tap retapHostB BEFORE the main queue drains the deferred backToHosts() block.
            [mainVC hostClicked:retapHostB view:mainBrowser.view];
            Require([mainVC valueForKey:@"_selectedHost"] == retapHostB,
                    @"hostClicked: did not synchronously select retapHostB");
        });
        Require(WaitForConditionOnMain(2.5, ^BOOL {
            return mainEmbeddedNav.viewControllers.count == 2 &&
                   mainEmbeddedNav.transitionCoordinator == nil &&
                   [mainVC valueForKey:@"_selectedHost"] == retapHostB &&
                   [[[mainEmbeddedNav.topViewController valueForKey:@"host"] valueForKey:@"uuid"] isEqualToString:@"push-check-retap-b"] &&
                   mainBrowser.view.userInteractionEnabled &&
                   mainEmbeddedNav.interactivePopGestureRecognizer.enabled;
        }), @"Deferred backToHosts() clobbered fast re-tap hostClicked: after interactive swipe-back");
    } @finally {
        OnMain(^{
            if (window && savedRoot) {
                window.rootViewController = savedRoot;
            }
        });
    }

    puts("Device detail push runtime checks passed: embedded UINavigationController push/pop, same-host in-place refresh, cross-host replacement, safe-area layout, interactivePopGestureRecognizer root/pushed/disabled/scroll-yield/enabled-state guards, cancelled-swipe rollback, rapid push-cancel-pop-repush cycle, completed-swipe MainFrame sync, fast re-tap after swipe-back, host-removal pop, and LoadingFrame active-transition/refused-presenter/detached-presenter/dismiss-during-present/dismissing-reshow/queueing/orphan/child-modal/main-thread guards.");
}

__attribute__((constructor)) static void StartDeviceDetailPushCheck(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            CheckDeviceBrowserPushNavigation();
            fflush(stdout);
            _exit(0);
        } @catch (NSException *exception) {
            fprintf(stderr, "DeviceDetailPushCheck failed: %s\n", exception.description.UTF8String);
            fflush(stderr);
            _exit(1);
        }
    });
}
