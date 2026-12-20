//  MainFrameViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/17/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

@import ImageIO;

#import "MainFrameViewController.h"
#import "CryptoManager.h"
#import "HttpManager.h"
#import "Connection.h"
#import "StreamManager.h"
#import "Utils.h"
#import "UIComputerView.h"
#import "UIAppView.h"
#import "DataManager.h"
#import "TemporarySettings.h"
#import "WakeOnLanManager.h"
#import "AppListResponse.h"
#import "ServerInfoResponse.h"
#import "StreamFrameViewController.h"
#import "LoadingFrameViewController.h"
#import "ComputerScrollView.h"
#import "TemporaryApp.h"
#import "IdManager.h"
#import "ConnectionHelper.h"

#if !TARGET_OS_TV
#import "SLNetworkRouter.h"
#import "SLTailscaleProvider.h"
#import "SLEasyTierManager.h"
#import "SLEasyTierProvider.h"
#import "SLEasyTierViewController.h"
#import "SLAppSettingsViewController.h"
#import "SLLanguageManager.h"
#import "StreamModesResponse.h"
#import "ManualVideoSettings.h"
#import "SideLanternNavigationController.h"
#import "SettingsViewController.h"
#import "FileTransferViewController.h"
#import "FileTransferClient.h"
#import "FileTransferManager.h"
#import "DeviceBrowserViewController.h"
#import "TailscaleManager.h"
#import "TailscaleViewController.h"
#else
#import <sys/utsname.h>
#endif

#import <VideoToolbox/VideoToolbox.h>

#include <Limelight.h>

@implementation MainFrameViewController {
    NSOperationQueue* _opQueue;
    TemporaryHost* _selectedHost;
    BOOL _showHiddenApps;
    NSString* _uniqueId;
    NSData* _clientCert;
    DiscoveryManager* _discMan;
    AppAssetManager* _appManager;
    StreamConfiguration* _streamConfig;
    UIAlertController* _pairAlert;
    __weak UIAlertController *_appActionMenu;
    LoadingFrameViewController* _loadingFrame;
    UIScrollView* hostScrollView;
    FrontViewPosition currentPosition;
    NSArray* _sortedAppList;
    NSCache* _boxArtCache;
    bool _background;
    BOOL _hostClickOperationInProgress;
    NSUInteger _selectedHostRefreshGeneration;
#if !TARGET_OS_TV
    DeviceBrowserViewController *_deviceBrowser;
    NSUInteger _foregroundRecoveryGeneration;
    TailscalePhase _lastTailscalePhase;
    SLEasyTierPhase _lastEasyTierPhase;
    BOOL _lastEasyTierConnected;
#endif
#if TARGET_OS_TV
    UITapGestureRecognizer* _menuRecognizer;
#endif
}
static NSMutableSet* hostList;

- (void)startPairing:(NSString *)PIN {
    // Needs to be synchronous to ensure the alert is shown before any potential
    // failure callback could be invoked.
    dispatch_sync(dispatch_get_main_queue(), ^{
        self->_pairAlert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"pairing.title", @"Devices", nil)
                                                               message:[NSString stringWithFormat:NSLocalizedStringFromTable(@"pairing.pin_message", @"Devices", nil), PIN]
                                                        preferredStyle:UIAlertControllerStyleAlert];
        [self->_pairAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"cancel", @"Devices", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
            self->_pairAlert = nil;
            [self->_discMan startDiscovery];
            [self hideLoadingFrame: ^{
                [self showHostSelectionView];
            }];
        }]];
        [[self activeViewController] presentViewController:self->_pairAlert animated:YES completion:nil];
    });
}

- (void)displayPairingFailureDialog:(NSString *)message {
    UIAlertController* failedDialog = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"pairing.failed_title", @"Devices", nil)
                                                                          message:message
                                                                   preferredStyle:UIAlertControllerStyleAlert];
    [failedDialog addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
    
    [_discMan startDiscovery];
    
    [self hideLoadingFrame: ^{
        [self showHostSelectionView];
        [[self activeViewController] presentViewController:failedDialog animated:YES completion:nil];
    }];
}

- (void)pairFailed:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *pairAlert = self->_pairAlert;
        self->_pairAlert = nil;
        if (pairAlert != nil) {
            if (pairAlert.presentingViewController != nil) {
                [pairAlert dismissViewControllerAnimated:YES completion:^{
                    [self displayPairingFailureDialog:message];
                }];
            } else {
                [self displayPairingFailureDialog:message];
            }
        }
    });
}

- (void)pairSuccessful:(NSData*)serverCert {
    dispatch_async(dispatch_get_main_queue(), ^{
        // Store the cert from pairing with the host
        self->_selectedHost.serverCert = serverCert;

        UIAlertController *pairAlert = self->_pairAlert;
        self->_pairAlert = nil;
        void (^finishPairing)(void) = ^{
            [self->_discMan startDiscovery];
            [self alreadyPaired];
        };

        if (pairAlert != nil && pairAlert.presentingViewController != nil) {
            [pairAlert dismissViewControllerAnimated:YES completion:finishPairing];
        } else {
            finishPairing();
        }
    });
}

- (void)disableUpButton {
#if !TARGET_OS_TV
    self.navigationItem.rightBarButtonItem = nil;
#endif
}

- (void)enableUpButton {
#if !TARGET_OS_TV
    if (_deviceBrowser) return;
    self->_upButton.title = NSLocalizedStringFromTable(@"hosts.choose", @"StreamTarget", nil);
    self.navigationItem.rightBarButtonItem = self->_upButton;
#endif
}

#if !TARGET_OS_TV
- (void)openStreamSettings {
    [self openStreamSettingsForHost:_selectedHost];
}

- (void)openStreamSettingsForHost:(TemporaryHost *)host {
    UIViewController *presenter = [self activeViewController];
    if (presenter == nil || presenter.presentedViewController != nil) return;
    SettingsViewController *settings = [self.storyboard instantiateViewControllerWithIdentifier:@"settingsFrame"];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:settings];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = navigation.sheetPresentationController;
        if (sheet != nil) {
            sheet.detents = @[UISheetPresentationControllerDetent.largeDetent];
            sheet.prefersGrabberVisible = YES;
        }
    }
    navigation.presentationController.delegate = settings;
    [presenter presentViewController:navigation animated:YES completion:nil];
}

- (void)openFileTransfersForHost:(TemporaryHost *)host {
    FileTransferViewController *files = [[FileTransferViewController alloc] initWithHost:host];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:files];
    navigation.modalPresentationStyle = UIModalPresentationFullScreen;
    [[self activeViewController] presentViewController:navigation animated:YES completion:nil];
}

- (void)openRemoteAccess {
    TailscaleViewController *controller = [[TailscaleViewController alloc] init];
    __weak typeof(self) weakSelf = self;
    controller.onSelectPeer = ^(TailscalePeer *peer, NSString *loopbackAddress) {
        [weakSelf connectToTailscalePeer:peer loopbackAddress:loopbackAddress];
    };
    controller.onSelectEasyTierPeer = ^(SLEasyTierPeer *peer, NSString *loopbackAddress) {
        [weakSelf connectToEasyTierPeer:peer loopbackAddress:loopbackAddress];
    };
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:controller];
    [[self activeViewController] presentViewController:navigation animated:YES completion:nil];
}

- (void)openAppSettings {
    UIViewController *presenter = [self activeViewController];
    if (presenter == nil || presenter.presentedViewController != nil) return;
    SLAppSettingsViewController *controller = [[SLAppSettingsViewController alloc] init];
    SideLanternNavigationController *navigation = [[SideLanternNavigationController alloc] initWithRootViewController:controller];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = navigation.sheetPresentationController;
        if (sheet != nil) {
            sheet.detents = @[UISheetPresentationControllerDetent.largeDetent];
            sheet.prefersGrabberVisible = YES;
        }
    }
    [presenter presentViewController:navigation animated:YES completion:nil];
}

- (void)connectToEasyTierPeer:(SLEasyTierPeer *)peer loopbackAddress:(NSString *)loopbackAddress {
    [self showLoadingFrame:^{
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            HttpManager *http = [[HttpManager alloc] initWithAddress:loopbackAddress httpsPort:0 serverCert:nil];
            ServerInfoResponse *serverInfo = [[ServerInfoResponse alloc] init];
            [http executeRequestSynchronously:[HttpRequest requestForResponse:serverInfo
                                                               withUrlRequest:[http newHttpServerInfoRequest:false]]];
            if (![serverInfo isStatusOk]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self hideLoadingFrame:^{
                        UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"easytier.title", @"Devices", nil)
                                                                                       message:NSLocalizedStringFromTable(@"easytier.connect_failed", @"Devices", nil)
                                                                                preferredStyle:UIAlertControllerStyleAlert];
                        [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                        [[self activeViewController] presentViewController:alert animated:YES completion:nil];
                    }];
                });
                return;
            }

            NSString *uuid = [[serverInfo getStringTag:TAG_UNIQUE_ID] trim];
            if (uuid.length == 0 && peer.uniqueId.length > 0) {
                uuid = peer.uniqueId;
            }
            TemporaryHost *targetHost = nil;
            @synchronized(hostList) {
                for (TemporaryHost *candidate in hostList) {
                    if (uuid.length > 0 && candidate.uuid.length > 0 &&
                        [candidate.uuid caseInsensitiveCompare:uuid] == NSOrderedSame) {
                        targetHost = candidate;
                        break;
                    }
                }
            }

            if (targetHost != nil) {
                // Keep persisted LAN/WAN addresses & pairing cert intact (zero re-pairing across transports).
                NSString *savedAddress = targetHost.address;
                NSString *savedLocal = targetHost.localAddress;
                NSString *savedExternal = targetHost.externalAddress;
                NSString *savedIPv6 = targetHost.ipv6Address;
                targetHost.activeAddress = loopbackAddress;
                [serverInfo populateHost:targetHost];
                if (savedAddress.length > 0) targetHost.address = savedAddress;
                if (savedLocal.length > 0) targetHost.localAddress = savedLocal;
                if (savedExternal.length > 0) targetHost.externalAddress = savedExternal;
                if (savedIPv6.length > 0) targetHost.ipv6Address = savedIPv6;
                if (targetHost.serverCert != nil) {
                    HttpManager *httpsMan = [[HttpManager alloc] initWithAddress:loopbackAddress httpsPort:targetHost.httpsPort serverCert:targetHost.serverCert];
                    ServerInfoResponse *httpsInfo = [[ServerInfoResponse alloc] init];
                    [httpsMan executeRequestSynchronously:[HttpRequest requestForResponse:httpsInfo
                                                                           withUrlRequest:[httpsMan newServerInfoRequest:false]]];
                    if ([httpsInfo isStatusOk]) {
                        [httpsInfo populateHost:targetHost];
                        if (savedAddress.length > 0) targetHost.address = savedAddress;
                        if (savedLocal.length > 0) targetHost.localAddress = savedLocal;
                        if (savedExternal.length > 0) targetHost.externalAddress = savedExternal;
                        if (savedIPv6.length > 0) targetHost.ipv6Address = savedIPv6;
                    }
                }
                targetHost.activeAddress = loopbackAddress;
                targetHost.state = StateOnline;
            } else {
                targetHost = [[TemporaryHost alloc] init];
                targetHost.activeAddress = loopbackAddress;
                targetHost.state = StateOnline;
                [serverInfo populateHost:targetHost];
                targetHost.address = peer.ip;
                targetHost.activeAddress = loopbackAddress;
                @synchronized(hostList) {
                    [hostList addObject:targetHost];
                }
                DataManager *dataMan = [[DataManager alloc] init];
                [dataMan updateHost:targetHost];
            }

            if (targetHost.uuid.length > 0) {
                [SLEasyTierManager.sharedManager bindHostUUID:targetHost.uuid toPeer:peer];
                [SLEasyTierManager.sharedManager setActiveTargetUuid:targetHost.uuid];
                SLHostRoute route = [peer.connectionMode isEqualToString:@"direct"]
                    ? SLHostRouteMeshDirect
                    : SLHostRouteMeshRelay;
                [SLNetworkRouter.sharedRouter setHostRoute:route
                                                providerId:SLEasyTierProviderId
                                                     relay:peer.relay
                                                   forUUID:targetHost.uuid];
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateHosts];
                [self hideLoadingFrame:^{
                    [self hostClicked:targetHost view:self.view];
                }];
            });
        });
    }];
}

- (void)connectToTailscalePeer:(TailscalePeer *)peer loopbackAddress:(NSString *)loopbackAddress {
    [self showLoadingFrame:^{
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            HttpManager *http = [[HttpManager alloc] initWithAddress:loopbackAddress httpsPort:0 serverCert:nil];
            ServerInfoResponse *serverInfo = [[ServerInfoResponse alloc] init];
            [http executeRequestSynchronously:[HttpRequest requestForResponse:serverInfo
                                                               withUrlRequest:[http newHttpServerInfoRequest:false]]];
            if (![serverInfo isStatusOk]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self hideLoadingFrame:^{
                        UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"tailscale.title", @"Devices", nil)
                                                                                       message:NSLocalizedStringFromTable(@"tailscale.connect_failed", @"Devices", nil)
                                                                                preferredStyle:UIAlertControllerStyleAlert];
                        [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                        [[self activeViewController] presentViewController:alert animated:YES completion:nil];
                    }];
                });
                return;
            }

            NSString *uuid = [[serverInfo getStringTag:TAG_UNIQUE_ID] trim];
            TemporaryHost *targetHost = nil;
            @synchronized(hostList) {
                for (TemporaryHost *candidate in hostList) {
                    if (uuid.length > 0 && [candidate.uuid isEqualToString:uuid]) {
                        targetHost = candidate;
                        break;
                    }
                }
            }

            if (targetHost != nil) {
                // Keep persisted LAN/WAN addresses intact; route this session through the active loopback proxy.
                NSString *savedAddress = targetHost.address;
                NSString *savedLocal = targetHost.localAddress;
                NSString *savedExternal = targetHost.externalAddress;
                NSString *savedIPv6 = targetHost.ipv6Address;
                targetHost.activeAddress = loopbackAddress;
                [serverInfo populateHost:targetHost];
                if (savedAddress.length > 0) targetHost.address = savedAddress;
                if (savedLocal.length > 0) targetHost.localAddress = savedLocal;
                if (savedExternal.length > 0) targetHost.externalAddress = savedExternal;
                if (savedIPv6.length > 0) targetHost.ipv6Address = savedIPv6;
                if (targetHost.serverCert != nil) {
                    HttpManager *httpsMan = [[HttpManager alloc] initWithAddress:loopbackAddress httpsPort:targetHost.httpsPort serverCert:targetHost.serverCert];
                    ServerInfoResponse *httpsInfo = [[ServerInfoResponse alloc] init];
                    [httpsMan executeRequestSynchronously:[HttpRequest requestForResponse:httpsInfo
                                                                           withUrlRequest:[httpsMan newServerInfoRequest:false]]];
                    if ([httpsInfo isStatusOk]) {
                        [httpsInfo populateHost:targetHost];
                        if (savedAddress.length > 0) targetHost.address = savedAddress;
                        if (savedLocal.length > 0) targetHost.localAddress = savedLocal;
                        if (savedExternal.length > 0) targetHost.externalAddress = savedExternal;
                        if (savedIPv6.length > 0) targetHost.ipv6Address = savedIPv6;
                    }
                }
                targetHost.activeAddress = loopbackAddress;
                targetHost.state = StateOnline;
            } else {
                targetHost = [[TemporaryHost alloc] init];
                targetHost.activeAddress = loopbackAddress;
                targetHost.state = StateOnline;
                [serverInfo populateHost:targetHost];
                // Store Tailnet IP (not 127.0.0.1) so multiple Tailnet hosts do not collide in DiscoveryWorker.
                targetHost.address = peer.ip;
                targetHost.activeAddress = loopbackAddress;
                @synchronized(hostList) {
                    [hostList addObject:targetHost];
                }
                DataManager *dataMan = [[DataManager alloc] init];
                [dataMan updateHost:targetHost];
            }

            if (targetHost.uuid.length > 0) {
                [TailscaleManager.sharedManager bindHostUUID:targetHost.uuid toPeer:peer];
                [TailscaleManager.sharedManager setActiveTargetUuid:targetHost.uuid];
                TailscaleHostRoute route = [peer.connectionMode isEqualToString:@"direct"]
                    ? TailscaleHostRouteTailscaleDirect
                    : TailscaleHostRouteTailscaleRelay;
                [TailscaleManager.sharedManager setHostRoute:route relay:peer.relay forUUID:targetHost.uuid];
                SLHostRoute routerRoute = [peer.connectionMode isEqualToString:@"direct"]
                    ? SLHostRouteMeshDirect
                    : SLHostRouteMeshRelay;
                [SLNetworkRouter.sharedRouter setHostRoute:routerRoute
                                                providerId:SLTailscaleProviderId
                                                     relay:peer.relay
                                                   forUUID:targetHost.uuid];
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateHosts];
                [self hideLoadingFrame:^{
                    [self hostClicked:targetHost view:self.view];
                }];
            });
        });
    }];
}

- (void)openDesktopForHost:(TemporaryHost *)host source:(UIView *)source {
    [self openDesktopForHost:host source:source target:StreamTargetPrimaryDisplay];
}

- (void)startDesktopApp:(TemporaryApp *)app source:(UIView *)source target:(StreamTarget)target {
    if (target == StreamTargetPrimaryDisplay) { [self appClicked:app view:source]; return; }
    [_appManager stopRetrieving];
    if (currentPosition != FrontViewPositionLeft) [[self revealViewController] revealToggleAnimated:NO];
    [self prepareToStreamApp:app];
    _streamConfig.sideLanternMode = StreamModeIdentifierForTarget(target);
    _streamConfig.appName = NSLocalizedStringFromTable(target == StreamTargetSecondaryDisplay ? @"secondary_display" : @"wireless_display", @"Devices", nil);
    [self launchPreparedStream];
}

- (void)openDesktopForHost:(TemporaryHost *)host source:(UIView *)source target:(StreamTarget)target {
    TemporaryApp *desktop = [DeviceBrowserViewController desktopApplicationForHost:host];
    if (desktop) { [self startDesktopApp:desktop source:source target:target]; return; }
    UIAlertController *picker = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"desktop.choose", @"Devices", nil)
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (TemporaryApp *app in [[host.appList allObjects] sortedArrayUsingSelector:@selector(compareName:)]) {
        [picker addAction:[UIAlertAction actionWithTitle:app.name style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [DeviceBrowserViewController setDesktopApplication:app forHost:host];
            [self->_deviceBrowser refreshArtwork];
            [self startDesktopApp:app source:source target:target];
        }]];
    }
    [picker addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"cancel", @"Devices", nil) style:UIAlertActionStyleCancel handler:nil]];
    picker.popoverPresentationController.sourceView = source ?: self.view;
    picker.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [[self activeViewController] presentViewController:picker animated:YES completion:nil];
}

- (void)configureDeviceBrowser {
    _deviceBrowser = [[DeviceBrowserViewController alloc] initWithArtworkCache:_boxArtCache];
    _deviceBrowser.hostDelegate = self; _deviceBrowser.appDelegate = self;
    __weak typeof(self) weakSelf = self;
    _deviceBrowser.openSettings = ^(TemporaryHost *host) { [weakSelf openStreamSettingsForHost:host]; };
    _deviceBrowser.openDesktop = ^(TemporaryHost *host, UIView *source) { [weakSelf openDesktopForHost:host source:source]; };
    _deviceBrowser.openSecondaryDisplay = ^(TemporaryHost *host, UIView *source) { [weakSelf openDesktopForHost:host source:source target:StreamTargetSecondaryDisplay]; };
    _deviceBrowser.openWirelessDisplay = ^(TemporaryHost *host, UIView *source) { [weakSelf openDesktopForHost:host source:source target:StreamTargetWirelessDisplay]; };
    _deviceBrowser.openFiles = ^(TemporaryHost *host) { [weakSelf openFileTransfersForHost:host]; };
    _deviceBrowser.openAllApps = ^(TemporaryHost *host) {
        MainFrameViewController *controller = weakSelf;
        if (!controller || !host) return;
        controller->_showHiddenApps = YES;
        [controller->_deviceBrowser showHost:host allApps:YES];
    };
    _deviceBrowser.openRemoteAccess = ^{ [weakSelf openRemoteAccess]; };
    _deviceBrowser.onTapAppSettings = ^{ [weakSelf openAppSettings]; };
    _deviceBrowser.backToHosts = ^{ [weakSelf showHostSelectionView]; };
    [SLNetworkRouter.sharedRouter registerProvider:SLTailscaleProvider.sharedProvider];
    [SLNetworkRouter.sharedRouter registerProvider:SLEasyTierProvider.sharedProvider];
    [SLTailscaleProvider.sharedProvider startIfEnabled];
    [SLEasyTierProvider.sharedProvider startIfEnabled];
    _deviceBrowser.didManageApps = ^{ MainFrameViewController *controller = weakSelf; if (controller) controller->_showHiddenApps = NO; };
    _deviceBrowser.supportsFiles = ^BOOL(TemporaryHost *host) {
        if (host.state != StateOnline || host.pairState != PairStatePaired || !host.serverCert || !host.activeAddress) return NO;
        FileTransferManager *manager = FileTransferManagerForHost(host);
        if (!manager.capabilitiesProbed) [manager refreshCapabilities:nil];
        return manager.capabilities != nil;
    };
    [self addChildViewController:_deviceBrowser];
    self.collectionView.backgroundView = _deviceBrowser.view;
    [_deviceBrowser didMoveToParentViewController:self];
    self.collectionView.scrollEnabled = NO;
    self.collectionView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
}
#endif

- (void)updateTitle {
    if (_selectedHost != nil) {
        self.title = _selectedHost.name;
    }
    else if ([hostList count] == 0) {
        self.title = @"SideLantern";
    }
    else {
        self.title = NSLocalizedStringFromTable(@"hosts.choose", @"StreamTarget", nil);
    }
}

- (void)alreadyPaired {
    BOOL usingCachedAppList = false;
    
    // Capture the host here because it can change once we
    // leave the main thread
    TemporaryHost* host = _selectedHost;
    if (host == nil) {
        [self hideLoadingFrame: nil];
        return;
    }
    
    if ([host.appList count] > 0) {
        usingCachedAppList = true;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (host != self->_selectedHost) {
                [self hideLoadingFrame: nil];
                return;
            }

            [self hideLoadingFrame: ^{
                if (host != self->_selectedHost) {
                    return;
                }
                [self updateAppsForHost:host];
            }];
        });
    }
    Log(LOG_I, @"Using cached app list: %d", usingCachedAppList);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // Exempt this host from discovery while handling the applist query
        [self->_discMan pauseDiscoveryForHost:host];
        
        AppListResponse* appListResp = [ConnectionHelper getAppListForHost:host];
        
        [self->_discMan resumeDiscoveryForHost:host];

        if (![appListResp isStatusOk] || [appListResp getAppList] == nil) {
            Log(LOG_W, @"Failed to get applist: %@", appListResp.statusMessage);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (host != self->_selectedHost) {
                    [self hideLoadingFrame: nil];
                    return;
                }
                
                UIAlertController* applistAlert = [UIAlertController alertControllerWithTitle:@"Connection Interrupted"
                                                                                      message:appListResp.statusMessage
                                                                               preferredStyle:UIAlertControllerStyleAlert];
                [Utils addHelpOptionToDialog:applistAlert];
                [applistAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self hideLoadingFrame: ^{
                    [self showHostSelectionView];
                    [[self activeViewController] presentViewController:applistAlert animated:YES completion:nil];
                }];
                host.state = StateOffline;
            });
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateApplist:[appListResp getAppList] forHost:host];

                if (host != self->_selectedHost) {
                    [self hideLoadingFrame: nil];
                    return;
                }

                [self hideLoadingFrame: ^{
                    if (host != self->_selectedHost) {
                        return;
                    }
                    [self updateAppsForHost:host];
                    [self->_appManager stopRetrieving];
                    [self->_appManager retrieveAssetsFromHost:host];
                }];
            });
        }
    });
}

- (void) updateAppEntry:(TemporaryApp*)app forHost:(TemporaryHost*)host {
    DataManager* database = [[DataManager alloc] init];
    NSMutableSet* newHostAppList = [NSMutableSet setWithSet:host.appList];

    for (TemporaryApp* savedApp in newHostAppList) {
        if ([app.id isEqualToString:savedApp.id]) {
            savedApp.name = app.name;
            savedApp.hdrSupported = app.hdrSupported;
            savedApp.hidden = app.hidden;
            
            host.appList = newHostAppList;

            [database updateAppsForExistingHost:host];
            return;
        }
    }
}
    
- (void) updateApplist:(NSSet*) newList forHost:(TemporaryHost*)host {
    DataManager* database = [[DataManager alloc] init];
    NSMutableSet* newHostAppList = [NSMutableSet setWithSet:host.appList];
    
    for (TemporaryApp* app in newList) {
        BOOL appAlreadyInList = NO;
        for (TemporaryApp* savedApp in newHostAppList) {
            if ([app.id isEqualToString:savedApp.id]) {
                savedApp.name = app.name;
                savedApp.hdrSupported = app.hdrSupported;
                // Don't propagate hidden, because we want the local data to prevail
                appAlreadyInList = YES;
                break;
            }
        }
        if (!appAlreadyInList) {
            app.host = host;
            [newHostAppList addObject:app];
        }
    }
    
    BOOL appWasRemoved;
    do {
        appWasRemoved = NO;
        
        for (TemporaryApp* app in newHostAppList) {
            appWasRemoved = YES;
            for (TemporaryApp* mergedApp in newList) {
                if ([mergedApp.id isEqualToString:app.id]) {
                    appWasRemoved = NO;
                    break;
                }
            }
            if (appWasRemoved) {
                // Removing the app mutates the list we're iterating (which isn't legal).
                // We need to jump out of this loop and restart enumeration.
                
                [newHostAppList removeObject:app];
                
                // It's important to remove the app record from the database
                // since we'll have a constraint violation now that appList
                // doesn't have this app in it.
                [database removeApp:app];
                
                break;
            }
        }
        
        // Keep looping until the list is no longer being mutated
    } while (appWasRemoved);
    
    host.appList = newHostAppList;

    [database updateAppsForExistingHost:host];
    
    // This host may be eligible for a shortcut now that the app list
    // has been populated
    [self updateHostShortcuts];
}

- (void)showHostSelectionView {
#if TARGET_OS_TV
    // Remove the menu button intercept to allow the app to exit
    // when at the host selection view.
    [self.navigationController.view removeGestureRecognizer:_menuRecognizer];
#endif
    
    [_appManager stopRetrieving];
    _selectedHostRefreshGeneration++;
    _showHiddenApps = NO;
    _selectedHost = nil;
    _sortedAppList = nil;
    if (![_loadingFrame isShown] && !_hostClickOperationInProgress) {
        [self enableNavigation];
    }
    
    [self updateTitle];
    [self disableUpButton];
    
    [self.collectionView reloadData];
#if !TARGET_OS_TV
    [_deviceBrowser showHosts];
    if (!_background) [_discMan refreshDiscovery];
#else
    [self.view addSubview:hostScrollView];
#endif
}

- (void) receivedAssetForApp:(TemporaryApp*)app {
    // Update the box art cache now so we don't have to do it
    // on the main thread
    [self updateBoxArtCacheForApp:app];
    
    dispatch_async(dispatch_get_main_queue(), ^{
#if !TARGET_OS_TV
        [self->_deviceBrowser refreshArtwork];
#else
        [self.collectionView reloadData];
#endif
    });
}

- (void)displayDnsFailedDialog {
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Network Error"
                                                                   message:@"Failed to resolve host."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [Utils addHelpOptionToDialog:alert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [[self activeViewController] presentViewController:alert animated:YES completion:nil];
}

- (void) hostClicked:(TemporaryHost *)host view:(UIView *)view {
#if !TARGET_OS_TV
    SLNetworkRouter *router = SLNetworkRouter.sharedRouter;
    TailscaleManager *tsManager = [TailscaleManager sharedManager];
    SLEasyTierManager *etManager = [SLEasyTierManager sharedManager];
    SLHostRoute routerRoute = [router hostRouteForUUID:host.uuid];
    NSString *routerProviderId = [router hostProviderIdForUUID:host.uuid];
    BOOL isEasyTierRoute = ((routerRoute == SLHostRouteMeshDirect || routerRoute == SLHostRouteMeshRelay) &&
                            [routerProviderId isEqualToString:SLEasyTierProviderId]);
    TailscaleHostRoute currentRoute = [tsManager hostRouteForUUID:host.uuid];
    BOOL isTailscaleRoute = !isEasyTierRoute &&
                            (currentRoute == TailscaleHostRouteTailscaleDirect ||
                             currentRoute == TailscaleHostRouteTailscaleRelay);
    BOOL isLoopbackActive = TailscaleIsLoopbackAddress(host.activeAddress);
    BOOL hasTailscaleCandidate = tsManager.enabled && (isTailscaleRoute || [tsManager hasTailscaleAssociationForHost:host]);
    BOOL tailscaleRecovering = tsManager.enabled &&
                               (tsManager.isRecovering ||
                                tsManager.needsRecovery ||
                                tsManager.state.phase == TailscalePhaseStarting ||
                                tsManager.state.phase == TailscalePhaseRecovering);
    BOOL hasOnlineTailscalePeer = tsManager.enabled && ([tsManager matchingOnlinePeerForHost:host] != nil);
    BOOL allowUnknownViaTailscale = (host.state == StateUnknown &&
                                     hasTailscaleCandidate &&
                                     (tailscaleRecovering || hasOnlineTailscalePeer));
    BOOL needsTailscaleMount = tsManager.enabled &&
                               !isEasyTierRoute &&
                               ((isTailscaleRoute && (![tsManager isProxyingHostUUID:host.uuid] || !isLoopbackActive || tsManager.needsRecovery || tsManager.isRecovering)) ||
                                (isLoopbackActive && ![etManager isProxyingHostUUID:host.uuid] && (![tsManager isProxyingHostUUID:host.uuid] || tsManager.needsRecovery || tsManager.isRecovering)));

    BOOL hasEasyTierCandidate = etManager.enabled &&
                                (isEasyTierRoute ||
                                 [etManager hasEasyTierAssociationForHostUUID:host.uuid
                                                                     hostName:host.name
                                                                  hostAddress:host.address
                                                                activeAddress:host.activeAddress]);
    BOOL easyTierRecovering = etManager.enabled &&
                              (etManager.isRecovering ||
                               etManager.needsRecovery ||
                               etManager.state.phase == SLEasyTierPhaseStarting ||
                               etManager.state.phase == SLEasyTierPhaseReconnecting);
    BOOL hasOnlineEasyTierPeer = etManager.enabled &&
                                 ([etManager matchingOnlinePeerForHostUUID:host.uuid
                                                                 hostName:host.name
                                                              hostAddress:host.address] != nil);
    BOOL allowUnknownViaEasyTier = (host.state == StateUnknown &&
                                    hasEasyTierCandidate &&
                                    (easyTierRecovering || hasOnlineEasyTierPeer));
    BOOL needsEasyTierMount = etManager.enabled &&
                              ((isEasyTierRoute && (![etManager isProxyingHostUUID:host.uuid] || !isLoopbackActive || etManager.needsRecovery || etManager.isRecovering)) ||
                               (isLoopbackActive && [etManager isProxyingHostUUID:host.uuid] && (etManager.needsRecovery || etManager.isRecovering)));

    BOOL shouldEnsureEasyTier = !isTailscaleRoute && (needsEasyTierMount || (allowUnknownViaEasyTier && !allowUnknownViaTailscale));
    BOOL shouldEnsureTailscale = !shouldEnsureEasyTier && (allowUnknownViaTailscale || needsTailscaleMount);

    // Treat clicks on offline hosts to be long clicks, but do NOT treat
    // StateUnknown hosts with active mesh recovery or online peer as offline.
    if (host.state != StateOnline && view != nil && !allowUnknownViaTailscale && !allowUnknownViaEasyTier) {
        [self hostLongClicked:host view:view];
        return;
    }
#else
    if (host.state != StateOnline && view != nil) {
        [self hostLongClicked:host view:view];
        return;
    }
#endif

    Log(LOG_D, @"Clicked host: %@", host.name);
#if !TARGET_OS_TV
    if (tsManager.enabled &&
        tsManager.state.phase == TailscalePhaseRunning &&
        routerRoute != SLHostRouteLAN &&
        currentRoute != TailscaleHostRouteLAN &&
        currentRoute != TailscaleHostRouteTailscaleDirect) {
        NSArray<NSString *> *hostTSIPs = [tsManager tailscaleIPsForHosts:@[host]];
        NSMutableArray<NSString *> *nonDirectIPs = [NSMutableArray array];
        for (NSString *ip in hostTSIPs) {
            if (![[tsManager connectionModeForIP:ip] isEqualToString:@"direct"]) {
                [nonDirectIPs addObject:ip];
            }
        }
        if (nonDirectIPs.count > 0) {
            [tsManager warmupPeers:nonDirectIPs];
        }
    }
    if (etManager.enabled &&
        etManager.state.isConnected &&
        routerRoute != SLHostRouteLAN &&
        !(isEasyTierRoute && routerRoute == SLHostRouteMeshDirect)) {
        NSArray<NSString *> *hostETIPs = [etManager knownEasyTierIPsForHostUUID:host.uuid
                                                                       hostName:host.name
                                                                    hostAddress:host.address];
        if (hostETIPs.count > 0) {
            [etManager warmupPeers:hostETIPs];
        }
    }
#endif
    _selectedHost = host;
    _selectedHostRefreshGeneration++;
#if !TARGET_OS_TV
    [_deviceBrowser cancelPendingBackToHosts];
#endif
    [self updateTitle];
    [self enableUpButton];

#if TARGET_OS_TV
    // Intercept the menu key to go back to the host page
    [self.navigationController.view addGestureRecognizer:_menuRecognizer];
#endif

    // If we are online, paired, and have a cached app list, skip straight
    // to the app grid without a loading frame. This is the fast path that users
    // should hit most. Check for a valid view because we don't want to hit the fast
    // path after coming back from streaming, since we need to fetch serverinfo too
    // so that our active game data is correct.
    BOOL canUseCachedAppList = (host.state == StateOnline && host.pairState == PairStatePaired && host.appList.count > 0 && view != nil);
#if !TARGET_OS_TV
    if (shouldEnsureTailscale || shouldEnsureEasyTier) {
        canUseCachedAppList = NO;
    }
#endif
    if (canUseCachedAppList) {
        [self alreadyPaired];
        return;
    }

    _hostClickOperationInProgress = YES;
    [self disableNavigation];
    [self showLoadingFrame: ^{
        void (^fetchServerInfoAndEnter)(void) = ^{
#if !TARGET_OS_TV
            BOOL usingLoopback = TailscaleIsLoopbackAddress(host.activeAddress);
            NSString *savedActive = usingLoopback ? [host.activeAddress copy] : nil;
            NSString *savedAddress = usingLoopback ? host.address : nil;
            NSString *savedLocal = usingLoopback ? host.localAddress : nil;
            NSString *savedExternal = usingLoopback ? host.externalAddress : nil;
            NSString *savedIPv6 = usingLoopback ? host.ipv6Address : nil;
#endif
            HttpManager* hMan = [[HttpManager alloc] initWithHost:host];
            ServerInfoResponse* serverInfoResp = [[ServerInfoResponse alloc] init];
            
            // Exempt this host from discovery while handling the serverinfo request
            [self->_discMan pauseDiscoveryForHost:host];
            [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp withUrlRequest:[hMan newServerInfoRequest:false]
                                                                fallbackError:401 fallbackRequest:[hMan newHttpServerInfoRequest]]];
            [self->_discMan resumeDiscoveryForHost:host];
            
            if (![serverInfoResp isStatusOk]) {
                Log(LOG_W, @"Failed to get server info: %@", serverInfoResp.statusMessage);
                dispatch_async(dispatch_get_main_queue(), ^{
#if !TARGET_OS_TV
                    if (TailscaleIsLoopbackAddress(host.activeAddress)) {
                        [TailscaleManager.sharedManager clearHostRouteForUUID:host.uuid];
                        [SLNetworkRouter.sharedRouter clearHostRouteForUUID:host.uuid];
                    }
#endif
                    if (host != self->_selectedHost) {
                        [self hideLoadingFrame:nil];
                        return;
                    }
                    
                    UIAlertController* applistAlert = [UIAlertController alertControllerWithTitle:@"Connection Failed"
                                                                            message:serverInfoResp.statusMessage
                                                                                   preferredStyle:UIAlertControllerStyleAlert];
                    [Utils addHelpOptionToDialog:applistAlert];
                    [applistAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                    
                    // Only display an alert if this was the result of a real
                    // user action, not just passively entering the foreground again
                    host.state = StateOffline;
                    [self updateHosts];
                    [self hideLoadingFrame: ^{
                        [self showHostSelectionView];
                        if (view != nil) {
                            [[self activeViewController] presentViewController:applistAlert animated:YES completion:nil];
                        }
                    }];
                });
            } else {
                // Update the host object with this data
                [serverInfoResp populateHost:host];
#if !TARGET_OS_TV
                if (usingLoopback) {
                    if (savedAddress.length > 0) host.address = savedAddress;
                    if (savedLocal.length > 0) host.localAddress = savedLocal;
                    if (savedExternal.length > 0) host.externalAddress = savedExternal;
                    if (savedIPv6.length > 0) host.ipv6Address = savedIPv6;
                    host.activeAddress = savedActive.length > 0 ? savedActive : @"127.0.0.1";
                }
#endif
                host.state = StateOnline;
                if (host.pairState == PairStatePaired) {
                    Log(LOG_I, @"Already Paired");
                    [self alreadyPaired];
                }
                // Only pair when this was the result of explicit user action
                else if (view != nil) {
                    Log(LOG_I, @"Trying to pair");
                    // Polling the server while pairing causes the server to screw up
                    [self->_discMan stopDiscoveryBlocking];
                    PairManager* pMan = [[PairManager alloc] initWithManager:hMan clientCert:self->_clientCert callback:self];
                    [self->_opQueue addOperation:pMan];
                }
                else {
                    // Not user action, so just return to host screen
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self hideLoadingFrame:^{
                            [self showHostSelectionView];
                        }];
                    });
                }
            }
        };

#if !TARGET_OS_TV
        if (shouldEnsureEasyTier) {
            [etManager recoverIfNeededWithCompletion:^(NSError * _Nullable recoverError) {
                if (host != self->_selectedHost) {
                    [self hideLoadingFrame:nil];
                    return;
                }
                SLEasyTierPeer *peer = [etManager matchingOnlinePeerForHostUUID:host.uuid
                                                                       hostName:host.name
                                                                    hostAddress:host.address];
                if (!etManager.state.isConnected || peer == nil || peer.ip.length == 0) {
                    host.state = StateOffline;
                    [router clearHostRouteForUUID:host.uuid providerId:SLEasyTierProviderId];
                    [self updateHosts];
                    UIAlertController *failedAlert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"easytier.title", @"Devices", nil)
                                                                                         message:recoverError.localizedDescription ?: NSLocalizedStringFromTable(@"easytier.connect_failed", @"Devices", nil)
                                                                                  preferredStyle:UIAlertControllerStyleAlert];
                    [failedAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                    [self hideLoadingFrame:^{
                        [self showHostSelectionView];
                        if (view != nil) {
                            [[self activeViewController] presentViewController:failedAlert animated:YES completion:nil];
                        }
                    }];
                    return;
                }
                SLMeshHostBinding *existing = [router bindingForHostUUID:host.uuid providerId:SLEasyTierProviderId];
                NSInteger basePort = [peer resolvedBasePortWithFallback:existing != nil ? existing.basePort : 0];
                [router selectTargetForHostUUID:host.uuid
                                     providerId:SLEasyTierProviderId
                                       targetIP:peer.ip
                                       basePort:basePort
                                     completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable selectError) {
                    if (host != self->_selectedHost) {
                        [self hideLoadingFrame:nil];
                        return;
                    }
                    if (selectError != nil || loopbackAddress.length == 0) {
                        host.state = StateOffline;
                        [router clearHostRouteForUUID:host.uuid providerId:SLEasyTierProviderId];
                        [self updateHosts];
                        UIAlertController *failedAlert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"easytier.title", @"Devices", nil)
                                                                                             message:selectError.localizedDescription ?: NSLocalizedStringFromTable(@"easytier.connect_failed", @"Devices", nil)
                                                                                      preferredStyle:UIAlertControllerStyleAlert];
                        [failedAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                        [self hideLoadingFrame:^{
                            [self showHostSelectionView];
                            if (view != nil) {
                                [[self activeViewController] presentViewController:failedAlert animated:YES completion:nil];
                            }
                        }];
                        return;
                    }
                    if (host.uuid.length > 0) {
                        [etManager bindHostUUID:host.uuid toPeer:peer];
                        [etManager setActiveTargetUuid:host.uuid];
                        SLHostRoute etRoute = [peer.connectionMode isEqualToString:@"direct"]
                            ? SLHostRouteMeshDirect
                            : SLHostRouteMeshRelay;
                        [router setHostRoute:etRoute providerId:SLEasyTierProviderId relay:peer.relay forUUID:host.uuid];
                    }
                    host.activeAddress = loopbackAddress;
                    host.state = StateOnline;
                    if (![peer.connectionMode isEqualToString:@"direct"]) {
                        [etManager warmupPeers:@[peer.ip]];
                    }
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), fetchServerInfoAndEnter);
                }];
            }];
            return;
        }
        if (shouldEnsureTailscale) {
            void (^handleTailscaleFailure)(NSError * _Nullable) = ^(NSError * _Nullable err) {
                host.state = StateOffline;
                [tsManager clearHostRouteForUUID:host.uuid];
                [router clearHostRouteForUUID:host.uuid providerId:SLTailscaleProviderId];
                [self updateHosts];
                UIAlertController *failedAlert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"tailscale.title", @"Devices", nil)
                                                                                     message:err.localizedDescription ?: NSLocalizedStringFromTable(@"tailscale.connect_failed", @"Devices", nil)
                                                                              preferredStyle:UIAlertControllerStyleAlert];
                [failedAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                [self hideLoadingFrame:^{
                    [self showHostSelectionView];
                    if (view != nil) {
                        [[self activeViewController] presentViewController:failedAlert animated:YES completion:nil];
                    }
                }];
            };
            void (^mountTailscalePeer)(TailscalePeer * _Nullable, NSError * _Nullable) = ^(TailscalePeer * _Nullable peer, NSError * _Nullable resolveErr) {
                if (host != self->_selectedHost) {
                    [self hideLoadingFrame:nil];
                    return;
                }
                if (tsManager.state.phase != TailscalePhaseRunning || peer == nil || peer.ip.length == 0) {
                    handleTailscaleFailure(resolveErr);
                    return;
                }
                NSDictionary<NSString *, id> *binding = [tsManager persistedBindingForHostUUID:host.uuid];
                id portVal = binding[@"basePort"];
                NSInteger persistedPort = [portVal isKindOfClass:NSNumber.class] ? [(NSNumber *)portVal integerValue] : 0;
                NSInteger basePort = [peer resolvedBasePortWithFallback:persistedPort];
                [router selectTargetForHostUUID:host.uuid
                                     providerId:SLTailscaleProviderId
                                       targetIP:peer.ip
                                       basePort:basePort
                                     completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable selectError) {
                    if (host != self->_selectedHost) {
                        [self hideLoadingFrame:nil];
                        return;
                    }
                    if (selectError != nil || loopbackAddress.length == 0) {
                        handleTailscaleFailure(selectError);
                        return;
                    }
                    if (host.uuid.length > 0) {
                        [tsManager bindHostUUID:host.uuid toPeer:peer];
                        [tsManager setActiveTargetUuid:host.uuid];
                        NSString *mode = peer.connectionMode;
                        NSString *relay = peer.relay;
                        if (mode.length == 0 || [mode isEqualToString:@"idle"]) {
                            mode = tsManager.state.connectionMode;
                            if (relay.length == 0) {
                                relay = tsManager.state.relay;
                            }
                        }
                        TailscaleHostRoute tsRoute = [mode isEqualToString:@"direct"]
                            ? TailscaleHostRouteTailscaleDirect
                            : TailscaleHostRouteTailscaleRelay;
                        [tsManager setHostRoute:tsRoute relay:relay forUUID:host.uuid];
                        SLHostRoute routerRoute = [mode isEqualToString:@"direct"]
                            ? SLHostRouteMeshDirect
                            : SLHostRouteMeshRelay;
                        [router setHostRoute:routerRoute providerId:SLTailscaleProviderId relay:relay forUUID:host.uuid];
                    }
                    host.activeAddress = loopbackAddress;
                    host.state = StateOnline;
                    if (peer.ip.length > 0 && ![peer.connectionMode isEqualToString:@"direct"]) {
                        [tsManager warmupPeers:@[peer.ip]];
                    }
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), fetchServerInfoAndEnter);
                }];
            };
            [tsManager recoverIfNeededWithCompletion:^(NSError * _Nullable recoverError) {
                if (host != self->_selectedHost) {
                    [self hideLoadingFrame:nil];
                    return;
                }
                if (tsManager.state.phase != TailscalePhaseRunning) {
                    handleTailscaleFailure(recoverError);
                    return;
                }
                TailscalePeer *peer = [tsManager matchingOnlinePeerForHost:host];
                if (peer != nil) {
                    mountTailscalePeer(peer, recoverError);
                    return;
                }
                [tsManager refreshPeersWithCompletion:^(NSError * _Nullable refreshError) {
                    mountTailscalePeer([tsManager matchingOnlinePeerForHost:host], refreshError ?: recoverError);
                }];
            }];
            return;
        }
#endif

        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            // Wait for the PC's status to be known (bounded so we never hang indefinitely)
            int waitSeconds = 0;
            while (host.state == StateUnknown && waitSeconds < 10) {
                sleep(1);
                waitSeconds++;
            }
            
            // Don't bother polling if the server is already offline or still unresolved
            if (host.state != StateOnline) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self hideLoadingFrame:^{
                        [self showHostSelectionView];
                    }];
                });
                return;
            }
            
            fetchServerInfoAndEnter();
        });
    }];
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

- (void)hostLongClicked:(TemporaryHost *)host view:(UIView *)view {
#if !TARGET_OS_TV
    if (host.state == StateOnline && host.pairState == PairStatePaired && host.serverCert) {
        FileTransferManager *manager = FileTransferManagerForHost(host);
        if (!manager.capabilitiesProbed) {
            __weak typeof(self) weakSelf = self;
            [manager refreshCapabilities:^{
                MainFrameViewController *controller = weakSelf;
                if (controller.view.window && controller.navigationController.topViewController == controller &&
                    !controller.presentedViewController && !controller.view.window.rootViewController.presentedViewController) {
                    [controller presentHostActions:host view:view.window ? view : controller.view];
                }
            }];
            return;
        }
        if (manager.capabilityError) [manager refreshCapabilities:nil];
    }
#endif
    [self presentHostActions:host view:view];
}

- (void)presentHostActions:(TemporaryHost *)host view:(UIView *)view {
    Log(LOG_D, @"Long clicked host: %@", host.name);
    NSString* message;
    
    switch (host.state) {
        case StateOffline:
            message = @"Offline";
            break;
            
        case StateOnline:
            if (host.pairState == PairStatePaired) {
                message = @"Online - Paired";
            }
            else {
                message = @"Online - Not Paired";
            }
            break;
        
        case StateUnknown:
            message = @"Connecting";
            break;
            
        default:
            break;
    }
    
    NSString *sheetMessage = nil;
    if (host.state != StateOnline) {
        sheetMessage = NSLocalizedStringFromTable(@"devices.offline_message", @"Devices", nil);
    }

    UIAlertController* longClickAlert = [UIAlertController alertControllerWithTitle:host.name message:sheetMessage preferredStyle:UIAlertControllerStyleActionSheet];
    if (host.state != StateOnline) {
#if !TARGET_OS_TV
        TailscaleState *tsState = TailscaleManager.sharedManager.state;
        if (tsState.phase == TailscalePhaseRunning) {
            TailscalePeer *matchedPeer = [TailscaleManager.sharedManager matchingOnlinePeerForHost:host];
            if (matchedPeer != nil) {
                [longClickAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"tailscale.connect_remote", @"Devices", nil)
                                                                   style:UIAlertActionStyleDefault
                                                                 handler:^(UIAlertAction *action) {
                    NSDictionary<NSString *, id> *binding = [TailscaleManager.sharedManager persistedBindingForHostUUID:host.uuid];
                    id portVal = binding[@"basePort"];
                    NSInteger persistedPort = [portVal isKindOfClass:NSNumber.class] ? [(NSNumber *)portVal integerValue] : 0;
                    NSInteger basePort = [matchedPeer resolvedBasePortWithFallback:persistedPort];
                    [SLNetworkRouter.sharedRouter selectTargetForHostUUID:host.uuid
                                                               providerId:SLTailscaleProviderId
                                                                 targetIP:matchedPeer.ip
                                                                 basePort:basePort
                                                               completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable error) {
                        if (loopbackAddress.length > 0 && error == nil) {
                            [self connectToTailscalePeer:matchedPeer loopbackAddress:loopbackAddress];
                        } else {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                UIAlertController *failedAlert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"tailscale.title", @"Devices", nil)
                                                                                                     message:error.localizedDescription ?: NSLocalizedStringFromTable(@"tailscale.connect_failed", @"Devices", nil)
                                                                                              preferredStyle:UIAlertControllerStyleAlert];
                                [failedAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                                [[self activeViewController] presentViewController:failedAlert animated:YES completion:nil];
                            });
                        }
                    }];
                }]];
            } else {
                BOOL hasOnlinePeer = NO;
                for (TailscalePeer *peer in tsState.peers) {
                    if (peer.online && peer.isSideLantern) { hasOnlinePeer = YES; break; }
                }
                if (hasOnlinePeer) {
                    [longClickAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"tailscale.connect_remote", @"Devices", nil)
                                                                       style:UIAlertActionStyleDefault
                                                                     handler:^(UIAlertAction *action) {
                        [self openRemoteAccess];
                    }]];
                }
            }
        }
        SLEasyTierManager *etManager = SLEasyTierManager.sharedManager;
        if (etManager.state.isConnected) {
            SLEasyTierPeer *matchedETPeer = [etManager matchingOnlinePeerForHostUUID:host.uuid
                                                                          hostName:host.name
                                                                       hostAddress:host.address];
            if (matchedETPeer != nil) {
                [longClickAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"easytier.connect_remote", @"Devices", nil)
                                                                   style:UIAlertActionStyleDefault
                                                                 handler:^(UIAlertAction *action) {
                    SLMeshHostBinding *existing = [SLNetworkRouter.sharedRouter bindingForHostUUID:host.uuid providerId:SLEasyTierProviderId];
                    NSInteger basePort = [matchedETPeer resolvedBasePortWithFallback:existing != nil ? existing.basePort : 0];
                    [SLNetworkRouter.sharedRouter selectTargetForHostUUID:host.uuid
                                                               providerId:SLEasyTierProviderId
                                                                 targetIP:matchedETPeer.ip
                                                                 basePort:basePort
                                                               completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable error) {
                        if (loopbackAddress.length > 0 && error == nil) {
                            [self connectToEasyTierPeer:matchedETPeer loopbackAddress:loopbackAddress];
                        } else {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                UIAlertController *failedAlert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"easytier.title", @"Devices", nil)
                                                                                                     message:error.localizedDescription ?: NSLocalizedStringFromTable(@"easytier.connect_failed", @"Devices", nil)
                                                                                              preferredStyle:UIAlertControllerStyleAlert];
                                [failedAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                                [[self activeViewController] presentViewController:failedAlert animated:YES completion:nil];
                            });
                        }
                    }];
                }]];
            }
        }
#endif
        [longClickAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"devices.check_again", @"Devices", nil)
                                                           style:UIAlertActionStyleDefault
                                                         handler:^(UIAlertAction *action) {
            [self->_discMan refreshDiscovery];
        }]];
    }

    [longClickAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"devices.remove_host", @"Devices", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
        [self->_discMan removeHostFromDiscovery:host];
#if !TARGET_OS_TV
        [TailscaleManager.sharedManager removeBindingForHostUUID:host.uuid];
        [SLNetworkRouter.sharedRouter removeBindingsForHostUUID:host.uuid];
#endif
        DataManager* dataMan = [[DataManager alloc] init];
        [dataMan removeHost:host];
        @synchronized(hostList) {
            [hostList removeObject:host];
            [self updateAllHosts:[hostList allObjects]];
        }
#if !TARGET_OS_TV
        if (self->_selectedHost == host) [self showHostSelectionView];
        else if (!self->_background) [self->_discMan refreshDiscovery];
#endif
        
    }]];
    [longClickAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"cancel", @"Devices", nil) style:UIAlertActionStyleCancel handler:nil]];
    
    // Safe popover anchor for iPad and unfolded iPhoneDuo (Regular width).
    UIView *anchor = (view != nil && view.window != nil) ? view : self.view;
    longClickAlert.popoverPresentationController.sourceView = anchor;
    longClickAlert.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(anchor.bounds), CGRectGetMidY(anchor.bounds), 1.0, 1.0);
    [[self activeViewController] presentViewController:longClickAlert animated:YES completion:nil];
}

- (void) addHostClicked {
    Log(LOG_D, @"Clicked add host");
#if !TARGET_OS_TV
    UIAlertController* alertController = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"devices.add", @"Devices", nil)
        message:NSLocalizedStringFromTable(@"devices.add_address", @"Devices", nil) preferredStyle:UIAlertControllerStyleAlert];
#else
    UIAlertController* alertController = [UIAlertController alertControllerWithTitle:@"Add Host Manually" message:@"If Moonlight doesn't find your local gaming PC automatically,\nenter the IP address of your PC" preferredStyle:UIAlertControllerStyleAlert];
#endif
    [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"cancel", @"Devices", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"ok", @"Devices", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
        NSString* hostAddress = [((UITextField*)[[alertController textFields] objectAtIndex:0]).text trim];
        [self showLoadingFrame:^{
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                [self->_discMan discoverHost:hostAddress withCallback:^(TemporaryHost* host, NSString* error){
                    if (host != nil) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [self hideLoadingFrame:^{
                                @synchronized(hostList) {
                                    [hostList addObject:host];
                                }
                                [self updateHosts];
                            }];
                        });
                    } else {
                        unsigned int portTestResults = LiTestClientConnectivity(CONN_TEST_SERVER, 443,
                                                                                ML_PORT_FLAG_TCP_47984 | ML_PORT_FLAG_TCP_47989);
                        if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
                            error = [error stringByAppendingString:@"\n\nYour device's network connection is blocking Moonlight. Streaming may not work while connected to this network."];
                        }
                        
                        UIAlertController* hostNotFoundAlert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"devices.add", @"Devices", nil) message:error preferredStyle:UIAlertControllerStyleAlert];
                        [hostNotFoundAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"ok", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [self hideLoadingFrame:^{
                                [[self activeViewController] presentViewController:hostNotFoundAlert animated:YES completion:nil];
                            }];
                        });
                    }
                }];
            });
        }];
    }]];
    [alertController addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.spellCheckingType = UITextSpellCheckingTypeNo;
#if !TARGET_OS_TV
        field.placeholder = NSLocalizedStringFromTable(@"devices.address_placeholder", @"Devices", nil);
        field.keyboardType = UIKeyboardTypeURL;
#endif
    }];
    [[self activeViewController] presentViewController:alertController animated:YES completion:nil];
}

- (void) prepareToStreamApp:(TemporaryApp *)app {
    _streamConfig = [[StreamConfiguration alloc] init];
    _streamConfig.host = app.host.activeAddress;
    _streamConfig.settingsHost = app.host;
    _streamConfig.httpsPort = app.host.httpsPort;
    _streamConfig.appID = app.id;
    _streamConfig.appName = app.name;
    _streamConfig.serverCert = app.host.serverCert;
#if !TARGET_OS_TV
    _streamConfig.sideLanternMode = StreamModeIdentifierForTarget(StreamTargetPrimaryDisplay);
#endif
    
    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* streamSettings = [dataMan getSettings];
    
    _streamConfig.frameRate = [streamSettings.framerate intValue];
#if TARGET_OS_TV
    if (@available(iOS 10.3, *)) {
        // Don't stream more FPS than the display can show
        if (_streamConfig.frameRate > [UIScreen mainScreen].maximumFramesPerSecond) {
            _streamConfig.frameRate = (int)[UIScreen mainScreen].maximumFramesPerSecond;
            Log(LOG_W, @"Clamping FPS to maximum refresh rate: %d", _streamConfig.frameRate);
        }
    }
#endif
    
    _streamConfig.height = [streamSettings.height intValue];
    _streamConfig.width = [streamSettings.width intValue];
#if !TARGET_OS_TV
    NSInteger normalizedLaunchW = 0, normalizedLaunchH = 0;
    NSInteger maxLaunchDim = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? 7680 : 4096;
    if (ManualVideoNormalizeResolution(_streamConfig.width,
                                       _streamConfig.height,
                                       256,
                                       maxLaunchDim,
                                       NO,
                                       &normalizedLaunchW,
                                       &normalizedLaunchH)) {
        _streamConfig.width = (int)normalizedLaunchW;
        _streamConfig.height = (int)normalizedLaunchH;
    }
#endif
#if TARGET_OS_TV
    // Don't allow streaming 4K on the Apple TV HD
    struct utsname systemInfo;
    uname(&systemInfo);
    if (strcmp(systemInfo.machine, "AppleTV5,3") == 0 && _streamConfig.height >= 2160) {
        Log(LOG_W, @"4K streaming not supported on Apple TV HD");
        _streamConfig.width = 1920;
        _streamConfig.height = 1080;
    }
#endif
    
#if !TARGET_OS_TV
    SLNetworkRouter *networkRouter = SLNetworkRouter.sharedRouter;
    BOOL onLinkLAN = [Utils isAddressOnLocalEnInterface:app.host.activeAddress];
    BOOL isRemoteRoute = [networkRouter isRemoteRouteForAddress:app.host.activeAddress
                                                      hostUUID:app.host.uuid
                                                     vpnActive:[Utils isActiveNetworkVPN]
                                                     onLinkLAN:onLinkLAN];
    _streamConfig.remoteRoute = isRemoteRoute;
    _streamConfig.remoteTargetIP = [networkRouter targetIPForStreamAddress:app.host.activeAddress
                                                                 hostUUID:app.host.uuid];
    _streamConfig.bitRate = isRemoteRoute ? [streamSettings.remoteBitrate intValue] : [streamSettings.bitrate intValue];
#else
    // tvOS target intentionally has no embedded mesh provider/router; retain legacy CGNAT/VPN-only
    // remote classification for the TV stream-launch path.
    BOOL onLinkLAN = [Utils isAddressOnLocalEnInterface:app.host.activeAddress];
    BOOL isRemoteRoute = [Utils isTailscaleCGNATAddress:app.host.activeAddress] ||
                         ([Utils isActiveNetworkVPN] && !onLinkLAN);
    _streamConfig.remoteRoute = isRemoteRoute;
    BOOL hasExplicitRemote = [TemporarySettings hasExplicitRemoteBitrateInUserDefaults:[NSUserDefaults standardUserDefaults]];
    _streamConfig.bitRate = (isRemoteRoute && hasExplicitRemote) ? [streamSettings.remoteBitrate intValue] : [streamSettings.bitrate intValue];
#endif
    _streamConfig.optimizeGameSettings = streamSettings.optimizeGames;
    _streamConfig.playAudioOnPC = streamSettings.playAudioOnPC;
    _streamConfig.useFramePacing = streamSettings.useFramePacing;
    _streamConfig.swapABXYButtons = streamSettings.swapABXYButtons;
    
    // multiController must be set before calling getConnectedGamepadMask
    _streamConfig.multiController = streamSettings.multiController;
    _streamConfig.gamepadMask = [ControllerSupport getConnectedGamepadMask:_streamConfig];
    
    // Probe for supported channel configurations
    int physicalOutputChannels = (int)[AVAudioSession sharedInstance].maximumOutputNumberOfChannels;
    Log(LOG_I, @"Audio device supports %d channels", physicalOutputChannels);
    
    int numberOfChannels = MIN([streamSettings.audioConfig intValue], physicalOutputChannels);
    Log(LOG_I, @"Selected number of audio channels %d", numberOfChannels);
    if (numberOfChannels >= 8) {
        _streamConfig.audioConfiguration = AUDIO_CONFIGURATION_71_SURROUND;
    }
    else if (numberOfChannels >= 6) {
        _streamConfig.audioConfiguration = AUDIO_CONFIGURATION_51_SURROUND;
    }
    else {
        _streamConfig.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    }
    
    _streamConfig.serverCodecModeSupport = app.host.serverCodecModeSupport;
    
    switch (streamSettings.preferredCodec) {
        case CODEC_PREF_AV1:
#if defined(__IPHONE_16_0) || defined(__TVOS_16_0)
            if (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) {
                _streamConfig.supportedVideoFormats |= VIDEO_FORMAT_AV1_MAIN8;
            }
#endif
            // Fall-through
            
        case CODEC_PREF_AUTO:
        case CODEC_PREF_HEVC:
            if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
                _streamConfig.supportedVideoFormats |= VIDEO_FORMAT_H265;
            }
            // Fall-through
            
        case CODEC_PREF_H264:
            _streamConfig.supportedVideoFormats |= VIDEO_FORMAT_H264;
            break;
    }
    
    // HEVC is supported if the user wants it (or it's required by the chosen resolution) and the SoC supports it
    if ((_streamConfig.width > 4096 || _streamConfig.height > 4096 || streamSettings.enableHdr) && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
        _streamConfig.supportedVideoFormats |= VIDEO_FORMAT_H265;
        
        // HEVC Main10 is supported if the user wants it and the display supports it
        if (streamSettings.enableHdr && (AVPlayer.availableHDRModes & AVPlayerHDRModeHDR10) != 0) {
            _streamConfig.supportedVideoFormats |= VIDEO_FORMAT_H265_MAIN10;
        }
    }
    
#if defined(__IPHONE_16_0) || defined(__TVOS_16_0)
    // Add the AV1 Main10 format if AV1 and HDR are both enabled and supported
    if ((_streamConfig.supportedVideoFormats & VIDEO_FORMAT_MASK_AV1) && streamSettings.enableHdr &&
        VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) && (AVPlayer.availableHDRModes & AVPlayerHDRModeHDR10) != 0) {
        _streamConfig.supportedVideoFormats |= VIDEO_FORMAT_AV1_MAIN10;
    }
#endif
}

- (void)appLongClicked:(TemporaryApp *)app view:(UIView *)view {
    UIViewController *presenter = [self activeViewController];
    if (presenter == nil || [presenter isKindOfClass:UIAlertController.class] || presenter.isBeingPresented || presenter.isBeingDismissed ||
        _appActionMenu.presentingViewController != nil || _appActionMenu.isBeingPresented || _appActionMenu.isBeingDismissed) return;
    Log(LOG_D, @"Long clicked app: %@", app.name);
    
    [_appManager stopRetrieving];
    
#if !TARGET_OS_TV
    if (currentPosition != FrontViewPositionLeft) {
        // This must not be animated because we need the position
        // to change (and notify our callback to save settings data)
        // before we call prepareToStreamApp.
        [[self revealViewController] revealToggleAnimated:NO];
    }
#endif

    TemporaryApp* currentApp = [self findRunningApp:app.host];
    
    NSString* message = nil;
    if (currentApp != nil && ![app.id isEqualToString:currentApp.id]) {
        message = [NSString stringWithFormat:NSLocalizedStringFromTable(@"app.running_message", @"Devices", nil), currentApp.name];
    }
    
    UIAlertController* alertController = [UIAlertController
                                          alertControllerWithTitle: app.name
                                          message:message
                                          preferredStyle:UIAlertControllerStyleActionSheet];
    
    NSString *launchTitle = currentApp == nil
        ? NSLocalizedStringFromTable(@"app.launch", @"Devices", nil)
        : ([app.id isEqualToString:currentApp.id]
            ? NSLocalizedStringFromTable(@"app.resume", @"Devices", nil)
            : NSLocalizedStringFromTable(@"app.resume_running", @"Devices", nil));
    [alertController addAction:[UIAlertAction
                                actionWithTitle:launchTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
        if (currentApp != nil) {
            Log(LOG_I, @"Resuming application: %@", currentApp.name);
            [self prepareToStreamApp:currentApp];
        }
        else {
            Log(LOG_I, @"Launching application: %@", app.name);
            [self prepareToStreamApp:app];
        }

        [self launchPreparedStream];
    }]];
    
    if (currentApp != nil) {
        NSString *quitTitle = [app.id isEqualToString:currentApp.id]
            ? NSLocalizedStringFromTable(@"app.quit", @"Devices", nil)
            : NSLocalizedStringFromTable(@"app.quit_and_start", @"Devices", nil);
        [alertController addAction:[UIAlertAction actionWithTitle:quitTitle style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action){
                                        Log(LOG_I, @"Quitting application: %@", currentApp.name);
                                        [self showLoadingFrame: ^{
                                            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                                                HttpManager* hMan = [[HttpManager alloc] initWithHost:app.host];
                                                HttpResponse* quitResponse = [[HttpResponse alloc] init];
                                                HttpRequest* quitRequest = [HttpRequest requestForResponse: quitResponse withUrlRequest:[hMan newQuitAppRequest]];
                                                
                                                // Exempt this host from discovery while handling the quit operation
                                                [self->_discMan pauseDiscoveryForHost:app.host];
                                                [hMan executeRequestSynchronously:quitRequest];
                                                if (quitResponse.statusCode == 200) {
                                                    ServerInfoResponse* serverInfoResp = [[ServerInfoResponse alloc] init];
                                                    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp withUrlRequest:[hMan newServerInfoRequest:false]
                                                                                                        fallbackError:401 fallbackRequest:[hMan newHttpServerInfoRequest]]];
                                                    if (![serverInfoResp isStatusOk] || [[serverInfoResp getStringTag:@"state"] hasSuffix:@"_SERVER_BUSY"]) {
                                                        // On newer GFE versions, the quit request succeeds even though the app doesn't
                                                        // really quit if another client tries to kill your app. We'll patch the response
                                                        // to look like the old error in that case, so the UI behaves.
                                                        quitResponse.statusCode = 599;
                                                    }
                                                    else if ([serverInfoResp isStatusOk]) {
                                                        // Update the host object with this info
                                                        [serverInfoResp populateHost:app.host];
                                                    }
                                                }
                                                [self->_discMan resumeDiscoveryForHost:app.host];

                                                // If it fails, display an error and stop the current operation
                                                if (quitResponse.statusCode != 200) {
                                                    UIAlertController* alert = [UIAlertController alertControllerWithTitle:NSLocalizedStringFromTable(@"app.quit_failed_title", @"Devices", nil)
                                                                                                message:NSLocalizedStringFromTable(@"app.quit_failed_message", @"Devices", nil)
                                                                                         preferredStyle:UIAlertControllerStyleAlert];
                                                    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"done", @"Devices", nil) style:UIAlertActionStyleDefault handler:nil]];
                                                    dispatch_async(dispatch_get_main_queue(), ^{
                                                        [self updateAppsForHost:app.host];
                                                        [self hideLoadingFrame: ^{
                                                            [[self activeViewController] presentViewController:alert animated:YES completion:nil];
                                                        }];
                                                    });
                                                }
                                                else {
                                                    app.host.currentGame = @"0";
                                                    dispatch_async(dispatch_get_main_queue(), ^{
                                                        // If it succeeds and we're to start streaming, segue to the stream
                                                        if (![app.id isEqualToString:currentApp.id]) {
                                                            [self prepareToStreamApp:app];
                                                            [self hideLoadingFrame: ^{
                                                                [self launchPreparedStream];
                                                            }];
                                                        }
                                                        else {
                                                            // Otherwise, just hide the loading icon
                                                            [self hideLoadingFrame:nil];
                                                        }
                                                    });
                                                }
                                            });
                                        }];
                                        
                                    }]];
    }

    [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedStringFromTable(@"cancel", @"Devices", nil) style:UIAlertActionStyleCancel handler:nil]];

    // Safe popover anchor for iPad and unfolded iPhoneDuo (Regular width).
    UIView *anchor = (view != nil && view.window != nil) ? view : self.view;
    alertController.popoverPresentationController.sourceView = anchor;
    alertController.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(anchor.bounds), CGRectGetMidY(anchor.bounds), 1.0, 1.0);
    alertController.view.accessibilityIdentifier = @"app-action-menu";
    _appActionMenu = alertController;
    [presenter presentViewController:alertController animated:YES completion:nil];
}

- (void) appClicked:(TemporaryApp *)app view:(UIView *)view {
    Log(LOG_D, @"Clicked app: %@", app.name);
    
    [_appManager stopRetrieving];
    
#if !TARGET_OS_TV
    if (currentPosition != FrontViewPositionLeft) {
        // This must not be animated because we need the position
        // to change (and notify our callback to save settings data)
        // before we call prepareToStreamApp.
        [[self revealViewController] revealToggleAnimated:NO];
    }
#endif
    
    BOOL showRunningAppMenu = [self findRunningApp:app.host] != nil;
#if !TARGET_OS_TV
    // The desktop entry connects immediately. StreamManager queries the host
    // and chooses launch or resume without stopping its running application.
    TemporaryApp *desktop = [DeviceBrowserViewController desktopApplicationForHost:app.host];
    if ([app.id isEqualToString:desktop.id]) showRunningAppMenu = NO;
#endif
    if (showRunningAppMenu) {
        // If there's a running app, display a menu
        [self appLongClicked:app view:view];
    } else {
        [self prepareToStreamApp:app];
        [self launchPreparedStream];
    }
}

- (void)launchPreparedStream {
    [self performSegueWithIdentifier:@"createStreamFrame" sender:nil];
}

- (TemporaryApp*) findRunningApp:(TemporaryHost*)host {
    for (TemporaryApp* app in host.appList) {
        if ([app.id isEqualToString:host.currentGame]) {
            return app;
        }
    }
    return nil;
}

#if !TARGET_OS_TV
- (void)revealController:(SWRevealViewController *)revealController didMoveToPosition:(FrontViewPosition)position {
    currentPosition = position;
}
#endif

#if TARGET_OS_TV
- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [self appClicked:_sortedAppList[indexPath.row] view:nil];
}
#endif

- (void)prepareForSegue:(UIStoryboardSegue *)segue sender:(id)sender {
    if ([segue.destinationViewController isKindOfClass:[StreamFrameViewController class]]) {
        StreamFrameViewController* streamFrame = segue.destinationViewController;
        streamFrame.streamConfig = _streamConfig;
    }
}

- (void) showLoadingFrame:(void (^)(void))completion {
    [_loadingFrame showLoadingFrame:completion];
}

- (void) hideLoadingFrame:(void (^)(void))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideLoadingFrame:completion];
        });
        return;
    }
    _hostClickOperationInProgress = NO;
    [self enableNavigation];
    [_loadingFrame dismissLoadingFrame:completion];
}

- (void)adjustScrollViewForSafeArea:(UIScrollView*)view {
    if (@available(iOS 11.0, *)) {
        view.contentInset = UIEdgeInsetsZero;
#if !TARGET_OS_TV
        view.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
#else
        view.contentInsetAdjustmentBehavior = view == hostScrollView ? UIScrollViewContentInsetAdjustmentNever : UIScrollViewContentInsetAdjustmentAutomatic;
#endif
    }
}

// Adjust the subviews for the safe area on the iPhone X.
- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    
    [self adjustScrollViewForSafeArea:self.collectionView];
    [self adjustScrollViewForSafeArea:self->hostScrollView];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
        
#if !TARGET_OS_TV
    self.edgesForExtendedLayout = UIRectEdgeNone;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleUnspecified;
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.leftBarButtonItem = nil;
    
    // Set the host name button action. When it's tapped, it'll show the host selection view.
    [_upButton setTarget:self];
    [_upButton setAction:@selector(showHostSelectionView)];
    [self disableUpButton];
    
    // Get callbacks associated with the viewController
    [self.revealViewController setDelegate:self];
#else
    // The settings button will direct the user into the Settings app on tvOS
    [_settingsButton setTarget:self];
    [_settingsButton setAction:@selector(openTvSettings:)];
    
    // Restore focus on the selected app on view controller pop navigation
    self.restoresFocusAfterTransition = NO;
    self.collectionView.remembersLastFocusedIndexPath = YES;
    
    _menuRecognizer = [[UITapGestureRecognizer alloc] init];
    [_menuRecognizer addTarget:self action: @selector(showHostSelectionView)];
    _menuRecognizer.allowedPressTypes = [[NSArray alloc] initWithObjects:[NSNumber numberWithLong:UIPressTypeMenu], nil];
    
    self.navigationController.navigationBar.titleTextAttributes = [NSDictionary dictionaryWithObject:[UIColor whiteColor] forKey:NSForegroundColorAttributeName];
#endif
    
    _loadingFrame = [self.storyboard instantiateViewControllerWithIdentifier:@"loadingFrame"];
    
    // Set the current position to the center
    currentPosition = FrontViewPositionLeft;
    
    // Set up crypto
    [CryptoManager generateKeyPairUsingSSL];
    _uniqueId = [IdManager getUniqueId];
    _clientCert = [CryptoManager readCertFromFile];

    _appManager = [[AppAssetManager alloc] initWithCallback:self];
    _opQueue = [[NSOperationQueue alloc] init];
    
    // Only initialize the host picker list once
    if (hostList == nil) {
        hostList = [[NSMutableSet alloc] init];
    }
    
    _boxArtCache = [[NSCache alloc] init];
#if !TARGET_OS_TV
    [self configureDeviceBrowser];
#endif
        
    hostScrollView = [[ComputerScrollView alloc] init];
    hostScrollView.frame = CGRectMake(0, self.navigationController.navigationBar.frame.origin.y + self.navigationController.navigationBar.frame.size.height, self.view.frame.size.width, self.view.frame.size.height / 2);
    [hostScrollView setShowsHorizontalScrollIndicator:NO];
    hostScrollView.delaysContentTouches = NO;
    hostScrollView.directionalLockEnabled = YES;
    
    self.collectionView.delaysContentTouches = NO;
    self.collectionView.allowsMultipleSelection = NO;
#if !TARGET_OS_TV
    self.collectionView.multipleTouchEnabled = NO;
#else
    // This is the only way to get long press events on a UICollectionViewCell :(
    UILongPressGestureRecognizer* cellLongPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleCollectionViewLongPress:)];
    cellLongPress.delaysTouchesBegan = YES;
    [self.collectionView addGestureRecognizer:cellLongPress];
#endif
    
    [self retrieveSavedHosts];
    _discMan = [[DiscoveryManager alloc] initWithHosts:[hostList allObjects] andCallback:self];
        
#if TARGET_OS_TV
    if ([hostList count] == 1) {
        [self hostClicked:[hostList anyObject] view:nil];
    }
    else {
        [self updateTitle];
        [self.view addSubview:hostScrollView];
    }
#else
    [self updateTitle];
    [self updateHosts];
#endif
}

#if TARGET_OS_TV
-(void)handleCollectionViewLongPress:(UILongPressGestureRecognizer *)gestureRecognizer
{
    // FIXME: Something is delaying touches so we only get to the Begin state
    // before we actually want to signal the long press.
    if (gestureRecognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }
    
    CGPoint point = [gestureRecognizer locationInView:self.collectionView];
    NSIndexPath *indexPath = [self.collectionView indexPathForItemAtPoint:point];
    if (indexPath != nil) {
        [self appLongClicked:_sortedAppList[indexPath.row] view:nil];
    }
}

- (void)openTvSettings:(id)sender
{
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:UIApplicationOpenSettingsURLString] options:@{} completionHandler:nil];
}
#endif

- (id<UIViewControllerTransitionCoordinator>)activeAppearanceTransitionCoordinator {
    if (self.navigationController.transitionCoordinator != nil) {
        return self.navigationController.transitionCoordinator;
    }
    if (self.transitionCoordinator != nil) {
        return self.transitionCoordinator;
    }
#if !TARGET_OS_TV
    if (self.revealViewController.transitionCoordinator != nil) {
        return self.revealViewController.transitionCoordinator;
    }
#endif
    return self.viewIfLoaded.window.rootViewController.transitionCoordinator;
}

- (void)refreshSelectedHostIfNeeded {
    if (_background || _selectedHost == nil || _selectedHost.pairState != PairStatePaired) {
        return;
    }
    NSUInteger generation = ++_selectedHostRefreshGeneration;
    id<UIViewControllerTransitionCoordinator> coordinator = [self activeAppearanceTransitionCoordinator];
    if (coordinator != nil) {
        __weak typeof(self) weakSelf = self;
        void (^resumeRefresh)(BOOL) = ^(BOOL cancelled) {
            dispatch_async(dispatch_get_main_queue(), ^{
                MainFrameViewController *strongSelf = weakSelf;
                if (strongSelf == nil ||
                    strongSelf->_background ||
                    strongSelf->_selectedHostRefreshGeneration != generation ||
                    strongSelf->_selectedHost == nil ||
                    strongSelf->_selectedHost.pairState != PairStatePaired) {
                    return;
                }
                if (cancelled) {
                    return;
                }
                if (strongSelf.navigationController != nil &&
                    strongSelf.navigationController.topViewController != strongSelf) {
                    return;
                }
                [strongSelf hostClicked:strongSelf->_selectedHost view:nil];
            });
        };
        BOOL scheduled = [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
            resumeRefresh(context.isCancelled);
        }];
        if (!scheduled) {
            resumeRefresh(NO);
        }
        return;
    }
    [self hostClicked:_selectedHost view:nil];
}

-(void)beginForegroundRefresh
{
    if (!_background) {
#if !TARGET_OS_TV
        TailscaleManager *tsManager = [TailscaleManager sharedManager];
        SLEasyTierManager *etManager = [SLEasyTierManager sharedManager];
        BOOL tsNeedsRecover = tsManager.enabled &&
                              (tsManager.needsRecovery || tsManager.isRecovering || tsManager.state.phase == TailscalePhaseRecovering);
        BOOL etNeedsRecover = etManager.enabled &&
                              (etManager.needsRecovery || etManager.isRecovering || etManager.state.phase == SLEasyTierPhaseReconnecting);
        if (tsNeedsRecover || etNeedsRecover) {
            @synchronized(hostList) {
                for (TemporaryHost *host in hostList) {
                    TailscaleHostRoute route = [tsManager hostRouteForUUID:host.uuid];
                    SLHostRoute routerRoute = [SLNetworkRouter.sharedRouter hostRouteForUUID:host.uuid];
                    BOOL isTailscaleRouted = tsNeedsRecover &&
                                             (route != TailscaleHostRouteLAN) &&
                                             (route == TailscaleHostRouteTailscaleDirect ||
                                              route == TailscaleHostRouteTailscaleRelay ||
                                              [tsManager isProxyingHostUUID:host.uuid] ||
                                              [tsManager isProxiedLoopbackAddress:host.activeAddress] ||
                                              [tsManager hasTailscaleAssociationForHost:host]);
                    BOOL isEasyTierRouted = etNeedsRecover &&
                                            (routerRoute != SLHostRouteLAN) &&
                                            [etManager hasEasyTierAssociationForHostUUID:host.uuid
                                                                                hostName:host.name
                                                                             hostAddress:host.address
                                                                           activeAddress:host.activeAddress];
                    if (isTailscaleRouted || isEasyTierRouted) {
                        host.state = StateUnknown;
                    }
                }
            }
            [self updateHosts];
            [_discMan stopDiscovery];
            NSUInteger generation = ++_foregroundRecoveryGeneration;
            __weak typeof(self) weakSelf = self;
            dispatch_group_t recoveryGroup = dispatch_group_create();
            NSString *activeOwner = SLNetworkRouter.sharedRouter.activeProviderId;
            if (tsNeedsRecover && etNeedsRecover) {
                dispatch_group_enter(recoveryGroup);
                if ([activeOwner isEqualToString:SLEasyTierProviderId]) {
                    [etManager recoverIfNeededWithCompletion:^(NSError * _Nullable etError) {
                        (void)etError;
                        [tsManager recoverIfNeededWithCompletion:^(NSError * _Nullable tsError) {
                            (void)tsError;
                            dispatch_group_leave(recoveryGroup);
                        }];
                    }];
                } else {
                    [tsManager recoverIfNeededWithCompletion:^(NSError * _Nullable tsError) {
                        (void)tsError;
                        [etManager recoverIfNeededWithCompletion:^(NSError * _Nullable etError) {
                            (void)etError;
                            dispatch_group_leave(recoveryGroup);
                        }];
                    }];
                }
            } else if (tsNeedsRecover) {
                dispatch_group_enter(recoveryGroup);
                [tsManager recoverIfNeededWithCompletion:^(NSError * _Nullable error) {
                    (void)error;
                    dispatch_group_leave(recoveryGroup);
                }];
            } else if (etNeedsRecover) {
                dispatch_group_enter(recoveryGroup);
                [etManager recoverIfNeededWithCompletion:^(NSError * _Nullable error) {
                    (void)error;
                    dispatch_group_leave(recoveryGroup);
                }];
            }
            dispatch_group_notify(recoveryGroup, dispatch_get_main_queue(), ^{
                MainFrameViewController *strongSelf = weakSelf;
                if (strongSelf == nil || strongSelf->_background || strongSelf->_foregroundRecoveryGeneration != generation) {
                    return;
                }
                [strongSelf syncEasyTierBindingsForKnownHosts];
                [strongSelf warmupPairedTailscaleHosts];
                [strongSelf warmupPairedEasyTierHosts];
                [strongSelf updateHosts];
                [strongSelf->_discMan resetDiscoveryState];
                [strongSelf->_discMan startDiscovery];
                [strongSelf refreshSelectedHostIfNeeded];
            });
            return;
        }
        [self syncEasyTierBindingsForKnownHosts];
        [self warmupPairedTailscaleHosts];
        [self warmupPairedEasyTierHosts];
#endif
        // This will kick off box art caching
        [self updateHosts];

        // Reset state first so we can rediscover hosts that were deleted before
        [_discMan resetDiscoveryState];
        [_discMan startDiscovery];

        // This will refresh the applist when a paired host is selected
        [self refreshSelectedHostIfNeeded];
    }
}

#if !TARGET_OS_TV
- (void)syncEasyTierBindingsForKnownHosts {
    SLEasyTierManager *etManager = SLEasyTierManager.sharedManager;
    if (!etManager.enabled || !etManager.state.isConnected) {
        return;
    }
    NSMutableArray<NSString *> *knownUUIDs = [NSMutableArray array];
    @synchronized(hostList) {
        for (TemporaryHost *host in hostList) {
            if (host.uuid.length > 0) {
                [knownUUIDs addObject:host.uuid];
            }
        }
    }
    [etManager syncBindingsForKnownHostUUIDs:knownUUIDs];
}

- (void)warmupPairedEasyTierHosts {
    SLEasyTierManager *etManager = SLEasyTierManager.sharedManager;
    if (!etManager.enabled || !etManager.state.isConnected) {
        return;
    }
    NSMutableOrderedSet<NSString *> *ips = [NSMutableOrderedSet orderedSet];
    @synchronized(hostList) {
        for (TemporaryHost *host in hostList) {
            if (host.pairState == PairStatePaired ||
                [SLNetworkRouter.sharedRouter bindingForHostUUID:host.uuid providerId:SLEasyTierProviderId] != nil) {
                NSArray<NSString *> *hostIPs = [etManager knownEasyTierIPsForHostUUID:host.uuid
                                                                             hostName:host.name
                                                                          hostAddress:host.address];
                for (NSString *ip in hostIPs) {
                    if (![[etManager connectionModeForIP:ip] isEqualToString:@"direct"]) {
                        [ips addObject:ip];
                    }
                }
            }
        }
    }
    if (ips.count > 0) {
        [etManager warmupPeers:ips.array];
    }
}

- (void)warmupPairedTailscaleHosts {
    TailscaleManager *tsManager = TailscaleManager.sharedManager;
    if (!tsManager.enabled || tsManager.state.phase != TailscalePhaseRunning) {
        return;
    }
    NSMutableArray<TemporaryHost *> *pairedHosts = [NSMutableArray array];
    @synchronized(hostList) {
        for (TemporaryHost *host in hostList) {
            if (host.pairState == PairStatePaired || [tsManager persistedTailscaleIPForHostUUID:host.uuid].length > 0) {
                [pairedHosts addObject:host];
            }
        }
    }
    NSArray<NSString *> *ips = [tsManager tailscaleIPsForHosts:pairedHosts];
    NSMutableArray<NSString *> *nonDirectIPs = [NSMutableArray array];
    for (NSString *ip in ips) {
        if (![[tsManager connectionModeForIP:ip] isEqualToString:@"direct"]) {
            [nonDirectIPs addObject:ip];
        }
    }
    if (nonDirectIPs.count > 0) {
        [tsManager warmupPeers:nonDirectIPs];
    }
}

- (void)handleTailscaleStateChanged {
    TailscalePhase phase = TailscaleManager.sharedManager.state.phase;
    TailscalePhase previous = _lastTailscalePhase;
    _lastTailscalePhase = phase;
    if (phase != previous) {
        if (!_background && phase == TailscalePhaseRunning) {
            [self warmupPairedTailscaleHosts];
            [_discMan refreshDiscovery];
        }
        [self updateHosts];
    }
}

- (void)handleEasyTierStateChanged {
    SLEasyTierState *state = SLEasyTierManager.sharedManager.state;
    SLEasyTierPhase phase = state.phase;
    BOOL connected = state.isConnected;
    SLEasyTierPhase previousPhase = _lastEasyTierPhase;
    BOOL previousConnected = _lastEasyTierConnected;
    _lastEasyTierPhase = phase;
    _lastEasyTierConnected = connected;

    if (connected) {
        [self syncEasyTierBindingsForKnownHosts];
    }
    if (phase != previousPhase || connected != previousConnected) {
        if (!_background && connected) {
            [self warmupPairedEasyTierHosts];
            [_discMan refreshDiscovery];
        }
        [self updateHosts];
    }
}

- (void)handleLanguageDidChange {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleLanguageDidChange]; });
        return;
    }
    [self updateTitle];
    [self updateHosts];
}
#endif

-(void)handlePendingShortcutAction
{
    // Check if we have a pending shortcut action
    AppDelegate* delegate = (AppDelegate*)[UIApplication sharedApplication].delegate;
    if (delegate.pcUuidToLoad != nil) {
        // Find the host it corresponds to
        TemporaryHost* matchingHost = nil;
        for (TemporaryHost* host in hostList) {
            if ([host.uuid isEqualToString:delegate.pcUuidToLoad]) {
                matchingHost = host;
                break;
            }
        }
        
        // Clear the pending shortcut action
        delegate.pcUuidToLoad = nil;
        
        // Complete the request
        if (delegate.shortcutCompletionHandler != nil) {
            delegate.shortcutCompletionHandler(matchingHost != nil);
            delegate.shortcutCompletionHandler = nil;
        }
        
        if (matchingHost != nil && _selectedHost != matchingHost) {
            // Navigate to the host page
            [self hostClicked:matchingHost view:nil];
        }
    }
}

-(void)handleReturnToForeground
{
    _background = NO;
    
    [self beginForegroundRefresh];
    
    // Check for a pending shortcut action when returning to foreground
    [self handlePendingShortcutAction];
}

-(void)handleEnterBackground
{
    _background = YES;
    _selectedHostRefreshGeneration++;
#if !TARGET_OS_TV
    _foregroundRecoveryGeneration++;
#endif

    [_discMan stopDiscovery];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    if (![_loadingFrame isShown] && !_hostClickOperationInProgress) {
        [self enableNavigation];
    }
    
#if !TARGET_OS_TV
    [[self revealViewController] setPrimaryViewController:self];
    if ([self.navigationController isKindOfClass:SideLanternNavigationController.class]) {
        [(SideLanternNavigationController *)self.navigationController performPendingPortraitRestoreIfActive];
    }
#endif
    
#if TARGET_OS_TV
    [self.navigationController setNavigationBarHidden:NO animated:YES];
    
    // Hide 1px border line
    UIImage* fakeImage = [[UIImage alloc] init];
    [self.navigationController.navigationBar setShadowImage:fakeImage];
    [self.navigationController.navigationBar setBackgroundImage:fakeImage forBarPosition:UIBarPositionAny barMetrics:UIBarMetricsDefault];
#endif
    
    // Check for a pending shortcut action when appearing
    [self handlePendingShortcutAction];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(handleReturnToForeground)
                                                 name: UIApplicationDidBecomeActiveNotification
                                               object: nil];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(handleEnterBackground)
                                                 name: UIApplicationWillResignActiveNotification
                                               object: nil];
#if !TARGET_OS_TV
    _lastTailscalePhase = TailscaleManager.sharedManager.state.phase;
    _lastEasyTierPhase = SLEasyTierManager.sharedManager.state.phase;
    _lastEasyTierConnected = SLEasyTierManager.sharedManager.state.isConnected;
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(handleTailscaleStateChanged)
                                                 name: TailscaleManagerDidUpdateStateNotification
                                               object: nil];
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(handleEasyTierStateChanged)
                                                 name: SLEasyTierManagerDidUpdateStateNotification
                                               object: nil];
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(handleLanguageDidChange)
                                                 name: SLLanguageDidChangeNotification
                                               object: nil];
#endif
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
#if !TARGET_OS_TV
    [self setNeedsStatusBarAppearanceUpdate];
    [self.collectionView.collectionViewLayout invalidateLayout];
    [self.view setNeedsLayout];
    [_deviceBrowser.view setNeedsLayout];
#endif
    
    // We can get here on home press while streaming
    // since the stream view segues to us just before
    // entering the background. We can't check the app
    // state here (since it's in transition), so we have
    // to use this function that will use our internal
    // state here to determine whether we're foreground.
    //
    // Note that this is neccessary here as we may enter
    // this view via an error dialog from the stream
    // view, so we won't get a return to active notification
    // for that which would normally fire beginForegroundRefresh.
    [self beginForegroundRefresh];
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    
    // when discovery stops, we must create a new instance because
    // you cannot restart an NSOperation when it is finished
    [_discMan stopDiscovery];
    
    // Purge the box art cache
    [_boxArtCache removeAllObjects];
    
    // Remove our lifetime observers to avoid triggering them
    // while streaming
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void) retrieveSavedHosts {
    DataManager* dataMan = [[DataManager alloc] init];
    NSArray* hosts = [dataMan getHosts];
    @synchronized(hostList) {
        [hostList addObjectsFromArray:hosts];
        
        // Initialize the non-persistent host state
        for (TemporaryHost* host in hostList) {
            if (host.activeAddress == nil) {
                host.activeAddress = host.localAddress;
            }
            if (host.activeAddress == nil) {
                host.activeAddress = host.externalAddress;
            }
            if (host.activeAddress == nil) {
                host.activeAddress = host.address;
            }
            if (host.activeAddress == nil) {
                host.activeAddress = host.ipv6Address;
            }
        }
    }
}

- (void) updateAllHosts:(NSArray *)hosts {
    // We must copy the array here because it could be modified
    // before our main thread dispatch happens.
    NSArray* hostsCopy = [NSArray arrayWithArray:hosts];
    dispatch_async(dispatch_get_main_queue(), ^{
        Log(LOG_D, @"New host list:");
        for (TemporaryHost* host in hostsCopy) {
            Log(LOG_D, @"Host: \n{\n\t name:%@ \n\t address:%@ \n\t localAddress:%@ \n\t externalAddress:%@ \n\t ipv6Address:%@ \n\t uuid:%@ \n\t mac:%@ \n\t pairState:%d \n\t online:%d \n\t activeAddress:%@ \n}", host.name, host.address, host.localAddress, host.externalAddress, host.ipv6Address, host.uuid, host.mac, host.pairState, host.state, host.activeAddress);
        }
        @synchronized(hostList) {
            [hostList removeAllObjects];
            [hostList addObjectsFromArray:hostsCopy];
        }
        [self updateHosts];
    });
}

- (void)updateHostShortcuts {
#if !TARGET_OS_TV
    NSMutableArray* quickActions = [[NSMutableArray alloc] init];
    
    @synchronized (hostList) {
        for (TemporaryHost* host in hostList) {
            // Pair state may be unknown if we haven't polled it yet, but the app list
            // count will persist from paired PCs
            if ([host.appList count] > 0) {
                UIApplicationShortcutItem* shortcut = [[UIApplicationShortcutItem alloc]
                                                       initWithType:@"PC"
                                                       localizedTitle:host.name
                                                       localizedSubtitle:nil
                                                       icon:[UIApplicationShortcutIcon iconWithType:UIApplicationShortcutIconTypePlay]
                                                       userInfo:[NSDictionary dictionaryWithObject:host.uuid forKey:@"UUID"]];
                [quickActions addObject: shortcut];
            }
        }
    }
    
    [UIApplication sharedApplication].shortcutItems = quickActions;
#endif
}

- (void)updateHosts {
    Log(LOG_I, @"Updating hosts...");
#if !TARGET_OS_TV
    NSArray *sortedHosts;
    @synchronized (hostList) { sortedHosts = [[hostList allObjects] sortedArrayUsingSelector:@selector(compareName:)]; }
    [_deviceBrowser updateHosts:sortedHosts];
    for (TemporaryHost *host in sortedHosts) {
        for (TemporaryApp *app in host.appList) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{ [self updateBoxArtCacheForApp:app]; });
        }
    }
    [self updateHostShortcuts]; [self updateTitle];
#else
    [[hostScrollView subviews] makeObjectsPerformSelector:@selector(removeFromSuperview)];
    UIComputerView* addComp = [[UIComputerView alloc] initForAddWithCallback:self];
    UIComputerView* compView;
    float prevEdge = -1;
    @synchronized (hostList) {
        // Sort the host list in alphabetical order
        NSArray* sortedHostList = [[hostList allObjects] sortedArrayUsingSelector:@selector(compareName:)];
        for (TemporaryHost* comp in sortedHostList) {
            compView = [[UIComputerView alloc] initWithComputer:comp andCallback:self];
            compView.center = CGPointMake([self getCompViewX:compView addComp:addComp prevEdge:prevEdge], hostScrollView.frame.size.height / 2);
            prevEdge = compView.frame.origin.x + compView.frame.size.width;
            [hostScrollView addSubview:compView];
            
            // Start jobs to decode the box art in advance
            for (TemporaryApp* app in comp.appList) {
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                    [self updateBoxArtCacheForApp:app];
                });
            }
        }
    }
    
    // Create or delete host shortcuts as needed
    [self updateHostShortcuts];
    
    // Update the title in case we now have a PC
    [self updateTitle];
    
    prevEdge = [self getCompViewX:addComp addComp:addComp prevEdge:prevEdge];
    addComp.center = CGPointMake(prevEdge, hostScrollView.frame.size.height / 2);
    
    [hostScrollView addSubview:addComp];
    [hostScrollView setContentSize:CGSizeMake(prevEdge + addComp.frame.size.width, hostScrollView.frame.size.height)];
#endif
}

- (float) getCompViewX:(UIComputerView*)comp addComp:(UIComputerView*)addComp prevEdge:(float)prevEdge {
    float padding;
    
#if TARGET_OS_TV
    padding = 100;
#else
    padding = addComp.frame.size.width / 2;
#endif
    
    if (prevEdge == -1) {
        return hostScrollView.frame.origin.x + comp.frame.size.width / 2 + padding;
    } else {
        return prevEdge + comp.frame.size.width / 2 + padding;
    }
}

// This function forces immediate decoding of the UIImage, rather
// than the default lazy decoding that results in janky scrolling.
+ (UIImage*) loadBoxArtForCaching:(TemporaryApp*)app {
    UIImage* boxArt;
    
    NSData* imageData = [NSData dataWithContentsOfFile:[AppAssetManager boxArtPathForApp:app]];
    if (imageData == nil) {
        // No box art on disk
        return nil;
    }
    
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)imageData, NULL);
    CGImageRef cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil);
    
    size_t width = CGImageGetWidth(cgImage);
    size_t height = CGImageGetHeight(cgImage);
    
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef imageContext =  CGBitmapContextCreate(NULL, width, height, 8, width * 4, colorSpace,
                                                       kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(colorSpace);

    CGContextDrawImage(imageContext, CGRectMake(0, 0, width, height), cgImage);
    
    CGImageRef outputImage = CGBitmapContextCreateImage(imageContext);

    boxArt = [UIImage imageWithCGImage:outputImage];
    
    CGImageRelease(outputImage);
    CGContextRelease(imageContext);
    
    CGImageRelease(cgImage);
    CFRelease(source);
    
    return boxArt;
}

- (void) updateBoxArtCacheForApp:(TemporaryApp*)app {
    if ([_boxArtCache objectForKey:app] == nil) {
        UIImage* image = [MainFrameViewController loadBoxArtForCaching:app];
        if (image != nil) {
            // Add the image to our cache if it was present
            [_boxArtCache setObject:image forKey:app];
        }
    }
}

- (void) updateAppsForHost:(TemporaryHost*)host {
    if (host != _selectedHost) {
        Log(LOG_W, @"Mismatched host during app update");
        return;
    }
    
    _sortedAppList = [host.appList allObjects];
    _sortedAppList = [_sortedAppList sortedArrayUsingSelector:@selector(compareName:)];
    
    if (!_showHiddenApps) {
        NSMutableArray* visibleAppList = [NSMutableArray array];
        for (TemporaryApp* app in _sortedAppList) {
            if (!app.hidden) {
                [visibleAppList addObject:app];
            }
        }
        _sortedAppList = visibleAppList;
    }
    
    [hostScrollView removeFromSuperview];
#if !TARGET_OS_TV
    [_deviceBrowser showHost:host allApps:_showHiddenApps];
#else
    [self.collectionView reloadData];
#endif
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell* cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppCell" forIndexPath:indexPath];
    
    TemporaryApp* app = _sortedAppList[indexPath.row];
    UIAppView* appView = [[UIAppView alloc] initWithApp:app cache:_boxArtCache andCallback:self];
    
    if (appView.bounds.size.width > 10.0) {
        CGFloat scale = cell.bounds.size.width / appView.bounds.size.width;
        [appView setCenter:CGPointMake(appView.bounds.size.width / 2 * scale, appView.bounds.size.height / 2 * scale)];
        appView.transform = CGAffineTransformMakeScale(scale, scale);
    }
    
    [cell.subviews.firstObject removeFromSuperview]; // Remove a view that was previously added
    [cell addSubview:appView];
    
    // Shadow opacity is controlled inside UIAppView based on whether the app
    // is hidden or not during the update cycle.
    UIBezierPath *shadowPath = [UIBezierPath bezierPathWithRect:cell.bounds];
    cell.layer.masksToBounds = NO;
    cell.layer.shadowColor = [UIColor blackColor].CGColor;
    cell.layer.shadowOffset = CGSizeMake(1.0f, 5.0f);
    cell.layer.shadowPath = shadowPath.CGPath;
    
#if !TARGET_OS_TV
    cell.layer.borderWidth = 1;
    cell.layer.borderColor = [[UIColor colorWithRed:0 green:0 blue:0 alpha:0.3f] CGColor];
    cell.exclusiveTouch = YES;
#endif

    return cell;
}

- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)collectionView {
    return 1; // App collection only
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
#if !TARGET_OS_TV
    return 0;
#else
    if (_selectedHost != nil && _sortedAppList != nil) {
        return _sortedAppList.count;
    }
    else {
        return 0;
    }
#endif
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    
    // Purge the box art cache on low memory
    [_boxArtCache removeAllObjects];
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    [self.view endEditing:YES];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

#if !TARGET_OS_TV
- (BOOL)shouldAutorotate {
    return YES;
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> _Nonnull context) {
        [self.collectionView.collectionViewLayout invalidateLayout];
        [self.view setNeedsLayout];
        [self->_deviceBrowser.view setNeedsLayout];
        [self.view layoutIfNeeded];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> _Nonnull context) {
        [self.collectionView.collectionViewLayout invalidateLayout];
        [self.view setNeedsLayout];
        [self->_deviceBrowser.view setNeedsLayout];
        [self.view layoutIfNeeded];
    }];
}
#endif

- (void) disableNavigation {
#if !TARGET_OS_TV
    [_deviceBrowser setInteractionEnabled:NO];
#endif
    self.navigationController.navigationBar.topItem.rightBarButtonItem.enabled = NO;
    self.navigationController.navigationBar.topItem.leftBarButtonItem.enabled = NO;
}

- (void) enableNavigation {
#if !TARGET_OS_TV
    [_deviceBrowser setInteractionEnabled:YES];
#endif
    self.navigationController.navigationBar.topItem.rightBarButtonItem.enabled = YES;
    self.navigationController.navigationBar.topItem.leftBarButtonItem.enabled = YES;
}

#if TARGET_OS_TV
- (BOOL)canBecomeFocused {
    return YES;
}
#endif

- (void)didUpdateFocusInContext:(UIFocusUpdateContext *)context withAnimationCoordinator:(UIFocusAnimationCoordinator *)coordinator {
    
#if !TARGET_OS_TV
    if (context.nextFocusedView != nil) {
        [context.nextFocusedView setAlpha:0.8];
    }
    [context.previouslyFocusedView setAlpha:1.0];
#endif
}

@end
