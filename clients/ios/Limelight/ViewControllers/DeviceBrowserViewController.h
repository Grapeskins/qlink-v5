#import <UIKit/UIKit.h>
#import "UIComputerView.h"
#import "UIAppView.h"

@interface DeviceBrowserViewController : UIViewController
@property (nonatomic, weak) id<HostCallback> hostDelegate;
@property (nonatomic, weak) id<AppCallback> appDelegate;
@property (nonatomic, copy) void (^openSettings)(TemporaryHost *host);
@property (nonatomic, copy) void (^openDesktop)(TemporaryHost *host, UIView *source);
@property (nonatomic, copy) void (^openSecondaryDisplay)(TemporaryHost *host, UIView *source);
@property (nonatomic, copy) void (^openWirelessDisplay)(TemporaryHost *host, UIView *source);
@property (nonatomic, copy) void (^openFiles)(TemporaryHost *host);
@property (nonatomic, copy) void (^openAllApps)(TemporaryHost *host);
@property (nonatomic, copy) void (^openRemoteAccess)(void);
@property (nonatomic, copy) void (^onTapAppSettings)(void);
@property (nonatomic, copy) BOOL (^supportsFiles)(TemporaryHost *host);
@property (nonatomic, copy) void (^backToHosts)(void);
@property (nonatomic, copy) void (^didManageApps)(void);
- (instancetype)initWithArtworkCache:(NSCache *)cache;
- (void)updateHosts:(NSArray<TemporaryHost *> *)hosts;
- (void)showHosts;
- (void)showHostsAnimated:(BOOL)animated;
- (void)showHost:(TemporaryHost *)host allApps:(BOOL)allApps;
- (void)showHost:(TemporaryHost *)host allApps:(BOOL)allApps animated:(BOOL)animated;
- (void)refreshArtwork;
- (void)setInteractionEnabled:(BOOL)enabled;
- (void)cancelPendingBackToHosts;
+ (TemporaryApp *)desktopApplicationForHost:(TemporaryHost *)host;
+ (void)setDesktopApplication:(TemporaryApp *)app forHost:(TemporaryHost *)host;
@end

#if DEBUG && TARGET_OS_SIMULATOR
UIViewController *DeviceBrowserPreview(BOOL detail, BOOL empty);
#endif
