#import <Foundation/Foundation.h>
#import "SLMeshProvider.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const SLNetworkHostBindingsV2DefaultsKey;
FOUNDATION_EXPORT NSString *const SLLegacyTailscaleHostBindingsDefaultsKey;
FOUNDATION_EXPORT NSNotificationName const SLNetworkRouterDidUpdateStateNotification;

@interface SLNetworkRouter : NSObject

@property (nonatomic, copy, readonly, nullable) NSString *activeProviderId;
@property (nonatomic, copy, readonly, nullable) NSString *activeTargetUUID;
@property (nonatomic, copy, readonly, nullable) NSString *activeTargetIP;

+ (instancetype)sharedRouter;
- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults;

- (void)registerProvider:(id<SLMeshProvider>)provider;
- (nullable id<SLMeshProvider>)providerForId:(nullable NSString *)providerId;
- (NSArray<id<SLMeshProvider>> *)registeredProviders;

+ (SLMeshRouteDecision *)arbitrateRouteWithLANReachable:(BOOL)lanReachable
                                             candidates:(NSArray<SLMeshRouteCandidate *> *)candidates
                                           wanReachable:(BOOL)wanReachable
                                         lastProviderId:(nullable NSString *)lastProviderId;

- (void)bindHostUUID:(NSString *)uuid binding:(SLMeshHostBinding *)binding;
- (nullable SLMeshHostBinding *)bindingForHostUUID:(nullable NSString *)uuid providerId:(NSString *)providerId;
- (NSDictionary<NSString *, SLMeshHostBinding *> *)allBindingsForHostUUID:(nullable NSString *)uuid;
- (void)removeBindingsForHostUUID:(nullable NSString *)uuid;
- (void)removeBindingForHostUUID:(nullable NSString *)uuid providerId:(NSString *)providerId;

- (SLHostRoute)hostRouteForUUID:(nullable NSString *)uuid;
- (nullable NSString *)hostProviderIdForUUID:(nullable NSString *)uuid;
- (nullable NSString *)hostRelayForUUID:(nullable NSString *)uuid;
- (void)setHostRoute:(SLHostRoute)route
          providerId:(nullable NSString *)providerId
               relay:(nullable NSString *)relay
             forUUID:(nullable NSString *)uuid;
- (BOOL)setHostRoute:(SLHostRoute)route
          providerId:(nullable NSString *)providerId
               relay:(nullable NSString *)relay
             forUUID:(nullable NSString *)uuid
preservingProviderId:(nullable NSString *)providerIdToPreserve;
- (void)clearHostRouteForUUID:(nullable NSString *)uuid;
- (void)clearHostRouteForUUID:(nullable NSString *)uuid providerId:(nullable NSString *)providerId;
- (void)clearHostRoutesForProviderId:(NSString *)providerId;
- (void)notifyProviderStateChangedForProviderId:(nullable NSString *)providerId;

- (BOOL)isOverlayRouteForUUID:(nullable NSString *)uuid;
- (BOOL)isRemoteRouteForAddress:(nullable NSString *)addressPortString
                       hostUUID:(nullable NSString *)hostUUID
                      vpnActive:(BOOL)vpnActive
                      onLinkLAN:(BOOL)onLinkLAN;
- (nullable NSString *)providerIdForHostUUID:(nullable NSString *)uuid;
- (nullable id<SLMeshProvider>)providerForHostUUID:(nullable NSString *)uuid targetIP:(nullable NSString *)targetIP;
- (BOOL)isOverlayTargetReadyForHostUUID:(nullable NSString *)uuid targetIP:(nullable NSString *)targetIP;
- (nullable NSString *)connectionModeForHostUUID:(nullable NSString *)uuid targetIP:(nullable NSString *)targetIP;
- (nullable NSString *)waitForDirectForHostUUID:(nullable NSString *)uuid
                                       targetIP:(nullable NSString *)targetIP
                                      timeoutMs:(NSInteger)timeoutMs;
- (void)warmupPeers:(NSArray<NSString *> *)ips forHostUUID:(nullable NSString *)uuid;
- (BOOL)isOverlayAddress:(nullable NSString *)addressPortString forHostUUID:(nullable NSString *)uuid;
- (BOOL)isLoopbackTargetForUUID:(nullable NSString *)uuid;
- (BOOL)isActiveLoopbackAddress:(nullable NSString *)addressPortString;
- (nullable NSString *)targetIPForStreamAddress:(nullable NSString *)addressPortString
                                       hostUUID:(nullable NSString *)hostUUID;

- (void)noteActiveTargetForHostUUID:(nullable NSString *)hostUUID
                        providerId:(nullable NSString *)providerId
                           targetIP:(nullable NSString *)targetIP;
- (void)clearActiveTargetForProviderId:(nullable NSString *)providerId;

- (void)selectTargetForHostUUID:(nullable NSString *)hostUUID
                     providerId:(nullable NSString *)providerId
                       targetIP:(NSString *)targetIP
                       basePort:(NSInteger)basePort
                     completion:(nullable void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion;
- (void)clearActiveTarget;
- (BOOL)isAnyProviderProxyingLoopbackAddress:(nullable NSString *)addressPortString;

@end

NS_ASSUME_NONNULL_END
