#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SLMeshAuthType) {
    SLMeshAuthTypeNone = 0,
    SLMeshAuthTypeOAuth,
    SLMeshAuthTypeLANEnroll,
    SLMeshAuthTypeSharedSecret,
};

typedef NS_ENUM(NSInteger, SLMeshPhase) {
    SLMeshPhaseStopped = 0,
    SLMeshPhaseStarting,
    SLMeshPhaseRecovering,
    SLMeshPhaseNeedsAuth,
    SLMeshPhaseRunning,
    SLMeshPhaseError,
};

typedef NS_ENUM(NSInteger, SLHostRoute) {
    SLHostRouteNone = 0,
    SLHostRouteLAN,
    SLHostRouteMeshDirect,
    SLHostRouteMeshRelay,
    SLHostRouteWAN,
};

FOUNDATION_EXPORT NSInteger const SLMeshDefaultBasePort;
FOUNDATION_EXPORT NSInteger const SLMeshDefaultMtuPacketCap;
FOUNDATION_EXPORT NSInteger const SLRelaySafeBitrateKbps;
FOUNDATION_EXPORT NSInteger const SLPreLaunchDirectWaitTimeoutMs;

typedef struct {
    NSInteger effectiveBitrateKbps;
    NSInteger savedTargetRemoteBitrateKbps;
    BOOL relayBitrateCapped;
} SLRelayBitratePlan;

SLRelayBitratePlan SLResolveRelayBitratePlan(NSInteger userRemoteBitrateKbps,
                                             NSString * _Nullable connectionMode);

NSString *SLStripPortFromAddress(NSString * _Nullable addressPortString);
BOOL SLIsLoopbackAddressString(NSString * _Nullable addressPortString);
BOOL SLIsCGNATAddressString(NSString * _Nullable addressPortString);
BOOL SLIsPrivateLANAddressString(NSString * _Nullable addressPortString);
BOOL SLIsTailscaleULAAddressString(NSString * _Nullable address);

@interface SLMeshPeer : NSObject

@property (nonatomic, copy, readonly) NSString *providerId;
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
@property (nonatomic, readonly) NSInteger rttMs;
@property (nonatomic, copy, readonly) NSString *uniqueId;

- (instancetype)initWithProviderId:(NSString *)providerId
                            peerID:(NSString *)peerID
                          hostname:(NSString *)hostname
                           dnsName:(NSString *)dnsName
                                ip:(NSString *)ip
                                os:(NSString *)os
                            online:(BOOL)online
                     isSideLantern:(BOOL)isSideLantern
                          basePort:(NSInteger)basePort
             hasDiscoveredBasePort:(BOOL)hasDiscoveredBasePort
                    connectionMode:(NSString *)connectionMode
                             relay:(NSString *)relay
                             rttMs:(NSInteger)rttMs
                          uniqueId:(nullable NSString *)uniqueId NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithProviderId:(NSString *)providerId
                            peerID:(NSString *)peerID
                          hostname:(NSString *)hostname
                           dnsName:(NSString *)dnsName
                                ip:(NSString *)ip
                                os:(NSString *)os
                            online:(BOOL)online
                     isSideLantern:(BOOL)isSideLantern
                          basePort:(NSInteger)basePort
             hasDiscoveredBasePort:(BOOL)hasDiscoveredBasePort
                    connectionMode:(NSString *)connectionMode
                             relay:(NSString *)relay
                             rttMs:(NSInteger)rttMs;

- (instancetype)init NS_UNAVAILABLE;

- (NSInteger)resolvedBasePortWithFallback:(NSInteger)fallbackPort;

@end

@interface SLMeshHostBinding : NSObject

@property (nonatomic, copy, readonly) NSString *providerId;
@property (nonatomic, copy, readonly) NSString *peerIP;
@property (nonatomic, copy, readonly) NSString *peerID;
@property (nonatomic, copy, readonly) NSString *hostname;
@property (nonatomic, readonly) NSInteger basePort;

- (instancetype)initWithProviderId:(NSString *)providerId
                            peerIP:(NSString *)peerIP
                            peerID:(nullable NSString *)peerID
                          hostname:(nullable NSString *)hostname
                          basePort:(NSInteger)basePort;

- (NSDictionary<NSString *, id> *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary<NSString *, id> *)dict providerId:(NSString *)providerId;

@end

@interface SLMeshRouteCandidate : NSObject

@property (nonatomic, copy, readonly) NSString *providerId;
@property (nonatomic, strong, readonly, nullable) SLMeshPeer *peer;
@property (nonatomic, readonly) BOOL online;
@property (nonatomic, copy, readonly) NSString *connectionMode;
@property (nonatomic, copy, readonly) NSString *relay;
@property (nonatomic, readonly) NSInteger rttMs;
@property (nonatomic, readonly) NSInteger relayPreferenceRank;

- (instancetype)initWithProviderId:(NSString *)providerId
                              peer:(nullable SLMeshPeer *)peer
                            online:(BOOL)online
                    connectionMode:(nullable NSString *)connectionMode
                             relay:(nullable NSString *)relay
                             rttMs:(NSInteger)rttMs
               relayPreferenceRank:(NSInteger)relayPreferenceRank;

@end

@interface SLMeshRouteDecision : NSObject

@property (nonatomic, readonly) SLHostRoute route;
@property (nonatomic, copy, readonly, nullable) NSString *providerId;
@property (nonatomic, copy, readonly) NSString *connectionMode;
@property (nonatomic, copy, readonly, nullable) NSString *relay;
@property (nonatomic, strong, readonly, nullable) SLMeshPeer *peer;

- (instancetype)initWithRoute:(SLHostRoute)route
                   providerId:(nullable NSString *)providerId
               connectionMode:(nullable NSString *)connectionMode
                        relay:(nullable NSString *)relay
                         peer:(nullable SLMeshPeer *)peer;

@end

@protocol SLMeshProvider <NSObject>

@property (nonatomic, copy, readonly) NSString *providerId;
@property (nonatomic, copy, readonly) NSString *displayName;
@property (nonatomic, readonly) SLMeshAuthType authType;
@property (nonatomic, readonly) BOOL supportsRelay;
@property (nonatomic, readonly) BOOL supportsPeerDiscovery;
@property (nonatomic, readonly) NSInteger mtuPacketCap;
@property (nonatomic, readonly) NSInteger relayPreferenceRank;

@property (nonatomic, readonly) BOOL isAvailable;
@property (nonatomic, readonly) BOOL enabled;
@property (nonatomic, readonly) SLMeshPhase phase;
@property (nonatomic, copy, readonly) NSString *selfIP;
@property (nonatomic, copy, readonly) NSArray<SLMeshPeer *> *peers;

- (void)startIfEnabled;
- (void)setEnabled:(BOOL)enabled completion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)recoverIfNeededWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)refreshPeersWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)warmupPeers:(NSArray<NSString *> *)ips;
- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs;
- (NSString *)connectionModeForTargetIP:(nullable NSString *)targetIP;
- (BOOL)isOverlayAddress:(nullable NSString *)addressPortString;
- (BOOL)probeHostIP:(NSString *)targetIP basePort:(NSInteger)basePort timeoutMs:(NSInteger)timeoutMs error:(NSError * _Nullable * _Nullable)error;
- (void)selectTargetIP:(NSString *)targetIP
              basePort:(NSInteger)basePort
            completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion;
- (void)clearTarget;
- (void)clearTargetWithCompletion:(nullable dispatch_block_t)completion;
- (BOOL)isProxiedLoopbackAddress:(nullable NSString *)addressPortString;

@optional
/// Returns YES when the provider may currently own or be restoring the shared 127.0.0.1 GameStream loopback ports
/// (even while recovering or before SLNetworkRouter.activeProviderId is updated).
- (BOOL)mayHoldLoopbackPorts;

@end

NS_ASSUME_NONNULL_END
