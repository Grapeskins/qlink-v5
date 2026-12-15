//
//  LoadingFrameViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 2/24/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "LoadingFrameViewController.h"

static const NSUInteger kLoadingFrameMaxDismissRetries = 10;

@implementation LoadingFrameViewController {
    BOOL presented;
    BOOL dismissing;
    NSMutableArray<void (^)(void)> *dismissCompletions;
};

- (void)viewDidLoad {
    [super viewDidLoad];
    // center the loading spinner
    self.loadingSpinner.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2);
}

- (UIViewController*) activeViewController {
    UIViewController *topController = [UIApplication sharedApplication].keyWindow.rootViewController;

    while (topController.presentedViewController) {
        topController = topController.presentedViewController;
    }

    return topController;
}

- (void)showLoadingFrame:(void (^)(void))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showLoadingFrame:completion];
        });
        return;
    }
    if (!presented) {
        UIViewController *presenter = [self activeViewController];
        if (presenter == nil || presenter == self) {
            if (completion) {
                completion();
            }
            return;
        }
        Log(LOG_I, @"Loading frame presenting start");
        presented = YES;
        dismissing = NO;
        [presenter presentViewController:self animated:NO completion:^{
            Log(LOG_I, @"Loading frame presenting complete");
            if (completion) {
                completion();
            }
        }];
    }
    else if (completion) {
        Log(LOG_E, @"Loading frame already shown!");
        completion();
    }
}

- (void)completeDismissal {
    // Since presented is set to NO here rather than
    // immediately in dismissLoadingFrame, we may
    // falsely avoid displaying the loading frame if
    // a dismiss is in progress while attempting to show
    // the frame. That's preferable to crashing due to
    // displaying the same VC twice though.
    //
    // This scenario can happen if the app is suspended
    // while the dismiss is in progress then on resume
    // it attempts to display it again before the dismiss
    // completes. It can be reproduced by rapidly pressing
    // Home and switching back to Moonlight while in the app grid.
    // It reproduces more easily if the VC transitions are animated.
    self->presented = NO;
    self->dismissing = NO;

    NSArray<void (^)(void)> *callbacks = [self->dismissCompletions copy];
    [self->dismissCompletions removeAllObjects];
    for (void (^callback)(void) in callbacks) {
        callback();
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
            [activeCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self attemptDismissWithRetriesRemaining:retriesRemaining - 1];
                });
            }];
        } else {
            [self scheduleDismissRetryWithRemaining:retriesRemaining];
        }
        return;
    }

    UIViewController *childModal = self.presentedViewController;
    if (childModal != nil) {
        id<UIViewControllerTransitionCoordinator> childCoordinator = childModal.transitionCoordinator;
        if (childCoordinator != nil) {
            [childCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self attemptDismissWithRetriesRemaining:retriesRemaining - 1];
                });
            }];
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
    if (presented) {
        if (dismissCompletions == nil) {
            dismissCompletions = [NSMutableArray array];
        }
        if (completion != nil) {
            [dismissCompletions addObject:[completion copy]];
        }
        if (dismissing) {
            return;
        }
        dismissing = YES;
        [self attemptDismissWithRetriesRemaining:kLoadingFrameMaxDismissRetries];
    }
    else if (completion) {
        completion();
    }
}

- (BOOL)isShown {
    return presented;
}

@end
