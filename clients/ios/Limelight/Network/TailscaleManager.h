#import <Foundation/Foundation.h>
#import "TailscaleState.h"

@class TemporaryHost;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const TailscaleManagerDidUpdateStateNotification;
FOUNDATION_EXPORT NSInteger const TailscaleDefaultBasePort;

@interface TailscaleManager : NSObject

@property (nonatomic, readonly) TailscaleState *state;
@property (nonatomic, readonly) BOOL enabled;
@property (nonatomic, readonly) BOOL isAvailable;
@property (nonatomic, readonly) BOOL isRecovering;
@property (nonatomic, readonly) BOOL needsRecovery;
@property (nonatomic, readonly, getter=isStreamBackgroundGraceActive) BOOL streamBackgroundGraceActive;
@property (nonatomic, copy, readonly, nullable) NSString *activeTargetIP;
@property (nonatomic, copy, readonly, nullable) NSString *activeTargetName;
@property (nonatomic, copy, readonly, nullable) NSString *activeTargetUuid;
@property (nonatomic, copy, readonly, nullable) NSString *lastActiveTargetUuid;
@property (nonatomic, copy, readonly, nullable) NSString *lastActiveTargetIP;
@property (nonatomic, readonly, nullable) NSDate *directGraceUntil;

+ (instancetype)sharedManager;
- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults enableSystemObservers:(BOOL)enableSystemObservers;

- (void)startIfEnabled;
- (void)setEnabled:(BOOL)enabled completion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)loginWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)logoutWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)refreshPeersWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)warmupPeers:(NSArray<NSString *> *)ips;
- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs;
- (void)beginDirectGraceWindow;
- (void)beginDirectGraceWindowWithDuration:(NSTimeInterval)duration;
- (BOOL)isInDirectGraceWindow;
- (BOOL)isInDirectGraceWindowAtDate:(NSDate *)date;
- (NSArray<NSString *> *)tailscaleIPsForHosts:(nullable NSArray<TemporaryHost *> *)hosts;
- (nullable NSString *)connectionModeForIP:(nullable NSString *)targetIP;
// Phase 1.5 legacy compatibility surface: production streaming launch uses
// SLNetworkRouter targetIPForStreamAddress:hostUUID:. Retained only for routing checks.
- (nullable NSString *)tailscaleTargetIPForStreamAddress:(nullable NSString *)address host:(nullable TemporaryHost *)host;
- (void)selectPeer:(TailscalePeer *)peer completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion;
- (void)recoverIfNeededWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)markNeedsRecovery;
- (void)beginStreamBackgroundGrace;
- (void)endStreamBackgroundGraceWithStillInBackground:(BOOL)stillInBackground;
- (BOOL)probeHostIP:(NSString *)targetIP basePort:(NSInteger)basePort timeoutMs:(NSInteger)timeoutMs error:(NSError * _Nullable * _Nullable)error;
- (void)ensureRouteForHost:(TemporaryHost *)host completion:(void (^)(NSString * _Nullable loopbackAddress, TailscalePeer * _Nullable peer, NSError * _Nullable error))completion;

- (void)bindHostUUID:(NSString *)uuid toPeer:(TailscalePeer *)peer;
- (void)bindHostUUID:(NSString *)uuid toTailscaleIP:(NSString *)ip peerID:(nullable NSString *)peerID hostname:(nullable NSString *)hostname basePort:(NSInteger)basePort;
- (nullable NSString *)persistedTailscaleIPForHostUUID:(nullable NSString *)uuid;
- (nullable NSDictionary<NSString *, id> *)persistedBindingForHostUUID:(nullable NSString *)uuid;
- (void)removeBindingForHostUUID:(nullable NSString *)uuid;
- (nullable TailscalePeer *)matchingOnlinePeerForHost:(nullable TemporaryHost *)host;
- (BOOL)hasTailscaleAssociationForHost:(nullable TemporaryHost *)host;

- (TailscaleHostRoute)hostRouteForUUID:(nullable NSString *)uuid;
- (nullable NSString *)hostRelayForUUID:(nullable NSString *)uuid;
- (void)setHostRoute:(TailscaleHostRoute)route relay:(nullable NSString *)relay forUUID:(nullable NSString *)uuid;
- (void)clearHostRouteForUUID:(nullable NSString *)uuid;

- (void)setActiveTargetUuid:(nullable NSString *)uuid;
- (BOOL)isProxyingHostUUID:(nullable NSString *)uuid;
- (BOOL)isLoopbackTargetForUUID:(nullable NSString *)uuid;
- (void)clearTarget;
- (void)clearTargetWithCompletion:(nullable dispatch_block_t)completion;
- (BOOL)openAuthURLIfAvailable;
- (BOOL)isProxiedLoopbackAddress:(nullable NSString *)addressPortString;
// Phase 1.5 legacy compatibility surface: production classification uses
// SLNetworkRouter isRemoteRouteForAddress:hostUUID:vpnActive:onLinkLAN:.
// Retained only for routing regression checks.
- (BOOL)isRemoteRouteForAddress:(nullable NSString *)addressPortString
                       hostUUID:(nullable NSString *)hostUUID
                      vpnActive:(BOOL)vpnActive;
- (BOOL)isRemoteRouteForAddress:(nullable NSString *)addressPortString
                       hostUUID:(nullable NSString *)hostUUID
                      vpnActive:(BOOL)vpnActive
                      onLinkLAN:(BOOL)onLinkLAN;

@end

NS_ASSUME_NONNULL_END
