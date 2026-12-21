//
//  SettingsViewController.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/27/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import <UIKit/UIKit.h>
#import "AppDelegate.h"
#import "ManualVideoSettings.h"
#import "SLMicProtocol.h"
@class TemporaryHost;

@interface SettingsViewController : UIViewController <UIAdaptivePresentationControllerDelegate>
@property (strong, nonatomic) IBOutlet UILabel *bitrateLabel;
@property (strong, nonatomic) IBOutlet UISlider *bitrateSlider;
@property (strong, nonatomic) IBOutlet UISegmentedControl *framerateSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *resolutionSelector;
@property (strong, nonatomic) IBOutlet UIView *resolutionDisplayView;
@property (strong, nonatomic) IBOutlet UISegmentedControl *touchModeSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *onscreenControlSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *optimizeSettingsSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *multiControllerSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *swapABXYButtonsSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *audioOnPCSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *codecSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *hdrSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *framePacingSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *btMouseSelector;
@property (strong, nonatomic) IBOutlet UISegmentedControl *statsOverlaySelector;
@property (strong, nonatomic) IBOutlet UIScrollView *scrollView;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability"

// This is okay because it's just an enum and access uses @available checks
@property(nonatomic) UIUserInterfaceStyle overrideUserInterfaceStyle;

#pragma clang diagnostic pop

- (void) saveSettings;
@property (nonatomic) BOOL streaming;
@property (nonatomic) BOOL remoteRoute;
@property (nonatomic) BOOL onScreenControlsAvailable;
@property (nonatomic) BOOL usesFullBounds;
@property (nonatomic) BOOL clipboardSyncEnabled;
@property (nonatomic, copy) void (^closeHandler)(void);
@property (nonatomic, copy) void (^changeHandler)(void);
@property (nonatomic, copy) void (^customizeGamepadLayoutHandler)(void);
@property (nonatomic, copy) void (^bitrateInteractionStartedHandler)(void);
@property (nonatomic, copy) void (^videoSettingsChanged)(ManualVideoSettings *settings, ManualVideoFields fields);
@property (nonatomic, copy) void (^clipboardSyncChangedHandler)(BOOL enabled);
@property (nonatomic, copy) void (^sendClipboardHandler)(void (^completion)(NSString *statusMessage, BOOL isError));
@property (nonatomic, copy) void (^sendClipboardTextHandler)(NSString *text, void (^completion)(NSString *statusMessage, BOOL isError));
@property (nonatomic, strong) SLMicStatusSnapshot *micStatusSnapshot;
@property (nonatomic, copy) void (^micModeChangedHandler)(SLMicMode mode);
@property (nonatomic, copy) void (^micToggleMuteOrManualHandler)(void);
@property (nonatomic, copy) void (^micKeepBluetoothA2DPChangedHandler)(BOOL keepA2DP);
- (void)updateManualVideoSettings:(ManualVideoSettings *)settings available:(BOOL)available updating:(BOOL)updating message:(NSString *)message;
- (void)updateManualVideoSettings:(ManualVideoSettings *)settings
                        available:(BOOL)available
                         updating:(BOOL)updating
                          message:(NSString *)message
                          isError:(BOOL)isError
           confirmedBitrateBudget:(NSInteger)confirmedBitrateBudget;
- (void)updateClipboardSyncEnabled:(BOOL)enabled statusMessage:(NSString *)message isError:(BOOL)isError;
- (void)updateMicStatusSnapshot:(SLMicStatusSnapshot *)snapshot;

@end
