//
//  LoadingFrameViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 2/24/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "LoadingFrameViewController.h"

static const NSUInteger kLoadingFrameMaxShowRetries = 10;
static const NSUInteger kLoadingFrameMaxDismissRetries = 10;

@implementation LoadingFrameViewController {
    BOOL presented;
    BOOL presenting;
    BOOL dismissing;
    BOOL showAfterDismiss;
    NSUInteger showGeneration;
    NSMutableArray<void (^)(void)> *activeShowCompletions;
    NSMutableArray<void (^)(void)> *postDismissShowCompletions;
    NSMutableArray<void (^)(void)> *dismissCompletions;
};

- (void)viewDidLoad {
    [super viewDidLoad];
    // center the loading spinner
    self.loadingSpinner.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2);
}

- (UIWindow *)activeWindow {
    if (@available(iOS 13.0, tvOS 13.0, *)) {
        UIWindow *fallback = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) {
                continue;
            }
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                if (window.isKeyWindow && window.rootViewController != nil) {
                    return window;
                }
                if (fallback == nil && !window.isHidden && window.rootViewController != nil) {
                    fallback = window;
                }
            }
        }
        if (fallback != nil) {
            return fallback;
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [UIApplication sharedApplication].keyWindow;
#pragma clang diagnostic pop
}

- (UIViewController*) activeViewController {
    UIViewController *topController = [self activeWindow].rootViewController;

    while (topController.presentedViewController != nil &&
           !topController.presentedViewController.isBeingDismissed) {
        topController = topController.presentedViewController;
    }

    return topController;
}

- (id<UIViewControllerTransitionCoordinator>)activeTransitionCoordinatorForController:(UIViewController *)controller
                                                                      isTransitioning:(BOOL *)isTransitioningOut {
    if (isTransitioningOut != NULL) {
        *isTransitioningOut = NO;
    }
    if (controller == nil) {
        return nil;
    }

    NSMutableArray<UIViewController *> *queue = [NSMutableArray arrayWithObject:controller];
    NSMutableSet<UIViewController *> *visited = [NSMutableSet set];
    NSUInteger hops = 0;
    id<UIViewControllerTransitionCoordinator> foundCoordinator = nil;
    BOOL transitioning = NO;

    while (queue.count > 0 && hops < 32) {
        UIViewController *current = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([visited containsObject:current]) {
            continue;
        }
        [visited addObject:current];
        hops++;

        if (foundCoordinator == nil && current.transitionCoordinator != nil) {
            foundCoordinator = current.transitionCoordinator;
            transitioning = YES;
        }
        if (current.isBeingPresented ||
            current.isBeingDismissed ||
            current.isMovingFromParentViewController ||
            current.isMovingToParentViewController) {
            transitioning = YES;
        }
        UIViewController *modal = current.presentedViewController;
        if (modal != nil && modal != self) {
            if (foundCoordinator == nil && modal.transitionCoordinator != nil) {
                foundCoordinator = modal.transitionCoordinator;
            }
            if (modal.isBeingDismissed || modal.isBeingPresented || modal.transitionCoordinator != nil) {
                transitioning = YES;
            }
            [queue addObject:modal];
        }
        for (UIViewController *child in current.childViewControllers) {
            if (![visited containsObject:child]) {
                [queue addObject:child];
            }
        }
    }

    if (isTransitioningOut != NULL) {
        *isTransitioningOut = transitioning;
    }
    return foundCoordinator;
}

- (void)flushActiveShowCompletions {
    NSArray<void (^)(void)> *callbacks = [self->activeShowCompletions copy];
    [self->activeShowCompletions removeAllObjects];
    for (void (^callback)(void) in callbacks) {
        callback();
    }
}

- (void)flushPostDismissShowCompletions {
    NSArray<void (^)(void)> *callbacks = [self->postDismissShowCompletions copy];
    [self->postDismissShowCompletions removeAllObjects];
    for (void (^callback)(void) in callbacks) {
        callback();
    }
}

- (void)scheduleShowRetryWithGeneration:(NSUInteger)generation retriesRemaining:(NSUInteger)retriesRemaining {
    if (self->showGeneration != generation || !self->presenting) {
        return;
    }
    if (retriesRemaining == 0) {
        Log(LOG_W, @"Loading frame presentation retry limit reached; resetting state and invoking completion");
        self->presented = NO;
        self->presenting = NO;
        [self flushActiveShowCompletions];
        return;
    }
    if (retriesRemaining == kLoadingFrameMaxShowRetries) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self attemptShowWithGeneration:generation retriesRemaining:retriesRemaining - 1];
        });
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self attemptShowWithGeneration:generation retriesRemaining:retriesRemaining - 1];
        });
    }
}

- (void)attemptShowWithGeneration:(NSUInteger)generation retriesRemaining:(NSUInteger)retriesRemaining {
    if (self->showGeneration != generation || !self->presenting) {
        return;
    }
    if (self->dismissing) {
        self->presenting = NO;
        if (self->activeShowCompletions.count > 0) {
            if (self->postDismissShowCompletions == nil) {
                self->postDismissShowCompletions = [NSMutableArray array];
            }
            [self->postDismissShowCompletions addObjectsFromArray:self->activeShowCompletions];
            [self->activeShowCompletions removeAllObjects];
        }
        self->showAfterDismiss = YES;
        return;
    }
    if (self.presentingViewController != nil && !self.isBeingDismissed) {
        self->presented = YES;
        self->presenting = NO;
        [self flushActiveShowCompletions];
        return;
    }

    UIViewController *presenter = [self activeViewController];
    if (presenter == self) {
        self->presented = YES;
        self->presenting = NO;
        [self flushActiveShowCompletions];
        return;
    }
    if (presenter == nil || presenter.viewIfLoaded.window == nil) {
        Log(LOG_W, @"Loading frame has no attached presenter; resetting state and invoking completion");
        self->presented = NO;
        self->presenting = NO;
        [self flushActiveShowCompletions];
        return;
    }

    BOOL isTransitioning = NO;
    id<UIViewControllerTransitionCoordinator> activeCoordinator =
        [self activeTransitionCoordinatorForController:presenter isTransitioning:&isTransitioning];
    if (self.transitionCoordinator != nil) {
        activeCoordinator = activeCoordinator ?: self.transitionCoordinator;
        isTransitioning = YES;
    }
    if (self.isBeingPresented ||
        self.isBeingDismissed ||
        (presenter.presentedViewController != nil && presenter.presentedViewController != self)) {
        isTransitioning = YES;
    }

    if (activeCoordinator != nil || isTransitioning) {
        if (retriesRemaining == 0) {
            Log(LOG_W, @"Loading frame presentation transition wait limit reached; resetting state and invoking completion");
            self->presented = NO;
            self->presenting = NO;
            [self flushActiveShowCompletions];
            return;
        }
        if (activeCoordinator != nil) {
            BOOL scheduled = [activeCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self attemptShowWithGeneration:generation retriesRemaining:retriesRemaining - 1];
                });
            }];
            if (!scheduled) {
                [self scheduleShowRetryWithGeneration:generation retriesRemaining:retriesRemaining];
            }
        } else {
            [self scheduleShowRetryWithGeneration:generation retriesRemaining:retriesRemaining];
        }
        return;
    }

    Log(LOG_I, @"Loading frame presenting start");
    __block BOOL completionInvoked = NO;
    self->presented = YES;
    self->dismissing = NO;
    [presenter presentViewController:self animated:NO completion:^{
        completionInvoked = YES;
        if (self->showGeneration != generation) {
            return;
        }
        Log(LOG_I, @"Loading frame presenting complete");
        self->presenting = NO;
        if (self.presentingViewController == nil && !self.isBeingPresented) {
            self->presented = NO;
        }
        [self flushActiveShowCompletions];
    }];
    if (!completionInvoked &&
        self->showGeneration == generation &&
        self.presentingViewController == nil &&
        !self.isBeingPresented &&
        presenter.presentedViewController != self) {
        Log(LOG_W, @"Loading frame presentation did not attach; resetting state and invoking completion");
        self->presented = NO;
        self->presenting = NO;
        [self flushActiveShowCompletions];
    }
}

- (void)showLoadingFrame:(void (^)(void))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showLoadingFrame:completion];
        });
        return;
    }
    if (activeShowCompletions == nil) {
        activeShowCompletions = [NSMutableArray array];
    }
    if (postDismissShowCompletions == nil) {
        postDismissShowCompletions = [NSMutableArray array];
    }
    if (dismissing) {
        if (completion != nil) {
            [postDismissShowCompletions addObject:[completion copy]];
        }
        showAfterDismiss = YES;
        return;
    }
    if (presenting) {
        if (completion != nil) {
            [activeShowCompletions addObject:[completion copy]];
        }
        return;
    }
    if (presented) {
        if (self.presentingViewController == nil && !self.isBeingPresented) {
            Log(LOG_W, @"Loading frame had orphaned presented state; re-presenting");
            presented = NO;
        } else {
            if (completion != nil) {
                Log(LOG_E, @"Loading frame already shown!");
                completion();
            }
            return;
        }
    }
    if (completion != nil) {
        [activeShowCompletions addObject:[completion copy]];
    }
    presenting = YES;
    NSUInteger generation = ++showGeneration;
    [self attemptShowWithGeneration:generation retriesRemaining:kLoadingFrameMaxShowRetries];
}

- (void)completeDismissal {
    // Since presented is set to NO here rather than
    // immediately in dismissLoadingFrame, we may
    // queue a concurrent showLoadingFrame: request
    // until dismissal completes rather than crashing
    // due to displaying the same VC twice.
    self->presented = NO;
    self->presenting = NO;
    self->dismissing = NO;

    NSArray<void (^)(void)> *callbacks = [self->dismissCompletions copy];
    [self->dismissCompletions removeAllObjects];
    for (void (^callback)(void) in callbacks) {
        callback();
    }

    if (self->showAfterDismiss) {
        self->showAfterDismiss = NO;
        NSArray<void (^)(void)> *queuedShows = [self->postDismissShowCompletions copy];
        [self->postDismissShowCompletions removeAllObjects];

        if (self->dismissing) {
            if (self->postDismissShowCompletions == nil) {
                self->postDismissShowCompletions = [NSMutableArray array];
            }
            [self->postDismissShowCompletions addObjectsFromArray:queuedShows];
            self->showAfterDismiss = YES;
        } else if (self->presenting) {
            if (self->activeShowCompletions == nil) {
                self->activeShowCompletions = [NSMutableArray array];
            }
            [self->activeShowCompletions addObjectsFromArray:queuedShows];
        } else if (self->presented) {
            for (void (^callback)(void) in queuedShows) {
                callback();
            }
        } else {
            if (self->activeShowCompletions == nil) {
                self->activeShowCompletions = [NSMutableArray array];
            }
            [self->activeShowCompletions addObjectsFromArray:queuedShows];
            self->presenting = YES;
            NSUInteger generation = ++self->showGeneration;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self attemptShowWithGeneration:generation retriesRemaining:kLoadingFrameMaxShowRetries];
            });
        }
    }
}

- (void)scheduleDismissRetryWithRemaining:(NSUInteger)retriesRemaining {
    if (retriesRemaining == 0) {
        Log(LOG_W, @"Loading frame dismissal retry limit reached; forcing state reset");
        [self completeDismissal];
        return;
    }
    if (retriesRemaining == kLoadingFrameMaxDismissRetries) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self attemptDismissWithRetriesRemaining:retriesRemaining - 1];
        });
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self attemptDismissWithRetriesRemaining:retriesRemaining - 1];
        });
    }
}

- (void)attemptDismissWithRetriesRemaining:(NSUInteger)retriesRemaining {
    if (!self->presented) {
        [self completeDismissal];
        return;
    }
    if (retriesRemaining == 0) {
        Log(LOG_W, @"Loading frame dismissal retry limit reached; forcing state reset");
        [self completeDismissal];
        return;
    }

    id<UIViewControllerTransitionCoordinator> activeCoordinator =
        self.transitionCoordinator ?: self.presentingViewController.transitionCoordinator;
    if (self.isBeingPresented || self.isBeingDismissed || activeCoordinator != nil) {
        if (activeCoordinator != nil) {
            BOOL scheduled = [activeCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self attemptDismissWithRetriesRemaining:retriesRemaining - 1];
                });
            }];
            if (!scheduled) {
                [self scheduleDismissRetryWithRemaining:retriesRemaining];
            }
        } else {
            [self scheduleDismissRetryWithRemaining:retriesRemaining];
        }
        return;
    }

    UIViewController *childModal = self.presentedViewController;
    if (childModal != nil) {
        id<UIViewControllerTransitionCoordinator> childCoordinator = childModal.transitionCoordinator;
        if (childCoordinator != nil) {
            BOOL scheduled = [childCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self attemptDismissWithRetriesRemaining:retriesRemaining - 1];
                });
            }];
            if (!scheduled) {
                [self scheduleDismissRetryWithRemaining:retriesRemaining];
            }
            return;
        }
        if (childModal.isBeingDismissed || childModal.isBeingPresented) {
            [self scheduleDismissRetryWithRemaining:retriesRemaining];
            return;
        }
        [self dismissViewControllerAnimated:NO completion:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                [self attemptDismissWithRetriesRemaining:retriesRemaining - 1];
            });
        }];
        return;
    }

    UIViewController *presenter = self.presentingViewController;
    if (presenter == nil) {
        Log(LOG_W, @"Loading frame has no presentingViewController; completing dismissal immediately");
        [self completeDismissal];
        return;
    }

    Log(LOG_I, @"Loading frame hiding start");
    [presenter dismissViewControllerAnimated:NO completion:^{
        Log(LOG_I, @"Loading frame hiding complete");
        [self completeDismissal];
    }];
}

- (void)dismissLoadingFrame:(void (^)(void))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self dismissLoadingFrame:completion];
        });
        return;
    }
    if (showAfterDismiss) {
        showAfterDismiss = NO;
        [self flushPostDismissShowCompletions];
    }
    if (presenting && !presented) {
        showGeneration++;
        presenting = NO;
        [self flushActiveShowCompletions];
        if (completion != nil) {
            completion();
        }
        return;
    }
    if (presented) {
        NSArray<void (^)(void)> *cancelledShowCallbacks = nil;
        if (presenting) {
            showGeneration++;
            presenting = NO;
            cancelledShowCallbacks = [activeShowCompletions copy];
            [activeShowCompletions removeAllObjects];
        }
        if (dismissCompletions == nil) {
            dismissCompletions = [NSMutableArray array];
        }
        if (completion != nil) {
            [dismissCompletions addObject:[completion copy]];
        }
        BOOL shouldStartDismiss = !dismissing;
        dismissing = YES;
        for (void (^callback)(void) in cancelledShowCallbacks) {
            callback();
        }
        if (shouldStartDismiss && dismissing && presented) {
            [self attemptDismissWithRetriesRemaining:kLoadingFrameMaxDismissRetries];
        }
    }
    else if (completion) {
        completion();
    }
}

- (BOOL)isShown {
    return presented || presenting;
}

@end
