#import <Foundation/Foundation.h>
#import "SLMeshProvider.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, TailscalePhase) {
    TailscalePhaseStopped = 0,
    TailscalePhaseStarting,
    TailscalePhaseNeedsLogin,
    TailscalePhaseNeedsMachineAuth,
    TailscalePhaseRunning,
    TailscalePhaseRecovering,
    TailscalePhaseError,
};

typedef NS_ENUM(NSInteger, TailscaleHostRoute) {
    TailscaleHostRouteNone = 0,
    TailscaleHostRouteLAN,
    TailscaleHostRouteTailscaleDirect,
    TailscaleHostRouteTailscaleRelay,
    TailscaleHostRouteWAN,
};

typedef NS_ENUM(NSInteger, TailscaleStatusBadgeKind) {
    TailscaleStatusBadgeOnline = 0,
    TailscaleStatusBadgeOnlineLAN,
    TailscaleStatusBadgeOnlineDirect,
    TailscaleStatusBadgeOptimizingDirect,
    TailscaleStatusBadgeOnlineRelayLimited,
    TailscaleStatusBadgeOnlineRelayDetailed,
    TailscaleStatusBadgeOnlineWAN,
    TailscaleStatusBadgeOffline,
    TailscaleStatusBadgeReconnecting,
    TailscaleStatusBadgeConnecting,
};

FOUNDATION_EXPORT NSTimeInterval const TailscaleDirectGraceDuration;
FOUNDATION_EXPORT NSTimeInterval const TailscaleDirectUpgradeDebounceDuration;
FOUNDATION_EXPORT NSInteger const TailscaleRelaySafeBitrateKbps;
FOUNDATION_EXPORT NSInteger const TailscalePreLaunchDirectWaitTimeoutMs;

typedef SLRelayBitratePlan TailscaleRelayBitratePlan;

typedef void (^TailscaleRelayUpgradeSchedule)(NSTimeInterval delay, void (^operation)(void));
typedef void (^TailscaleRelayUpgradeRestoreHandler)(NSInteger targetBitrateKbps);

@interface TailscaleRelayUpgradeController : NSObject

@property (nonatomic, readonly) BOOL relayBitrateCapped;
@property (nonatomic, readonly) NSInteger savedTargetRemoteBitrateKbps;
@property (nonatomic, readonly) BOOL userManuallyAdjustedBitrate;
@property (nonatomic, readonly) BOOL pendingDirectDebounce;
@property (nonatomic, readonly) BOOL restoreInFlight;
@property (nonatomic, readonly) BOOL restoreAttempted;
@property (nonatomic, readonly) BOOL invalidated;
@property (nonatomic) NSTimeInterval debounceInterval;

- (instancetype)initWithSavedTargetBitrateKbps:(NSInteger)savedTargetBitrateKbps
                                      schedule:(nullable TailscaleRelayUpgradeSchedule)schedule
                                restoreHandler:(TailscaleRelayUpgradeRestoreHandler)restoreHandler;

- (void)handleConnectionMode:(nullable NSString *)connectionMode;
- (void)markManualVideoReady;
- (void)markUserManuallyAdjustedBitrate;
- (void)markRestoreSucceeded;
- (void)markRestoreFailed;
- (void)invalidate;

@end

@interface TailscalePeer : NSObject

@property (nonatomic, copy, readonly) NSString *peerID;
@property (nonatomic, copy, readonly) NSString *hostname;
@property (nonatomic, copy, readonly) NSString *dnsName;
@property (nonatomic, copy, readonly) NSString *ip;
@property (nonatomic, copy, readonly) NSString *os;
@property (nonatomic, readonly) BOOL online;
@property (nonatomic, readonly) BOOL isSideLantern;
@property (nonatomic, readonly) NSInteger basePort;
@property (nonatomic, readonly) BOOL hasDiscoveredBasePort;
@property (nonatomic, copy, readonly) NSString *connectionMode;
@property (nonatomic, copy, readonly) NSString *relay;
@property (nonatomic, copy, readonly) NSString *uniqueId;

- (NSInteger)resolvedBasePortWithFallback:(NSInteger)fallbackPort;

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                       dnsName:(NSString *)dnsName
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                connectionMode:(NSString *)connectionMode
                         relay:(NSString *)relay;

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                       dnsName:(NSString *)dnsName
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                connectionMode:(NSString *)connectionMode
                         relay:(NSString *)relay
                      basePort:(NSInteger)basePort;

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                       dnsName:(NSString *)dnsName
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                connectionMode:(NSString *)connectionMode
                         relay:(NSString *)relay
                      basePort:(NSInteger)basePort
         hasDiscoveredBasePort:(BOOL)hasDiscoveredBasePort;

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                       dnsName:(NSString *)dnsName
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                connectionMode:(NSString *)connectionMode
                         relay:(NSString *)relay
                      basePort:(NSInteger)basePort
         hasDiscoveredBasePort:(BOOL)hasDiscoveredBasePort
                      uniqueId:(nullable NSString *)uniqueId;

- (NSString *)displayName;

@end

@interface TailscaleState : NSObject

@property (nonatomic, readonly) TailscalePhase phase;
@property (nonatomic, copy, readonly) NSString *phaseString;
@property (nonatomic, copy, readonly) NSString *ip;
@property (nonatomic, copy, readonly) NSString *dnsName;
@property (nonatomic, copy, readonly) NSString *hostname;
@property (nonatomic, copy, readonly, nullable) NSString *authUrl;
@property (nonatomic, copy, readonly) NSString *targetIp;
@property (nonatomic, readonly) NSInteger targetBasePort;
@property (nonatomic, copy, readonly) NSString *connectionMode;
@property (nonatomic, copy, readonly) NSString *relay;
@property (nonatomic, copy, readonly, nullable) NSString *errorMessage;
@property (nonatomic, copy, readonly) NSArray<TailscalePeer *> *peers;

+ (instancetype)stoppedState;
+ (instancetype)stateFromJSONString:(nullable NSString *)jsonString;
- (instancetype)stateWithPhase:(TailscalePhase)phase phaseString:(NSString *)phaseString;

@end

BOOL TailscaleIsValidAuthURLString(NSString * _Nullable urlString);
NSURL * _Nullable TailscaleValidatedAuthURL(NSString * _Nullable urlString);
BOOL TailscaleIsLoopbackAddress(NSString * _Nullable addressPortString);
BOOL TailscaleIsCGNATAddress(NSString * _Nullable addressPortString);
BOOL TailscaleIsPrivateLANAddress(NSString * _Nullable addressPortString);
NSString *TailscaleStripPortFromAddress(NSString * _Nullable addressPortString);
NSString *TailscaleFormatHostname(NSString * _Nullable deviceName);
TailscaleStatusBadgeKind TailscaleResolveStatusBadgeKind(BOOL isOnline,
                                                         BOOL isOffline,
                                                         TailscaleHostRoute route,
                                                         BOOL inDirectGraceWindow,
                                                         BOOL detailed,
                                                         BOOL tailscaleReconnecting);
SLHostRoute SLHostRouteFromTailscaleHostRoute(TailscaleHostRoute route);
TailscaleRelayBitratePlan TailscaleResolveRelayBitratePlan(NSInteger userRemoteBitrateKbps,
                                                           NSString * _Nullable connectionMode);

NS_ASSUME_NONNULL_END
