#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import "SLEasyTierState.h"

@class SLNetworkRouter;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const SLEasyTierManagerDidUpdateStateNotification;
FOUNDATION_EXPORT NSString *const SLEasyTierProviderId;

@protocol SLEasyTierSecretStore <NSObject>
- (nullable NSString *)loadSecretForAccount:(NSString *)account status:(OSStatus * _Nullable)statusOut;
- (BOOL)saveSecret:(NSString *)secret forAccount:(NSString *)account;
- (void)deleteSecretForAccount:(NSString *)account;
@end

@interface SLEasyTierKeychainSecretStore : NSObject <SLEasyTierSecretStore>
- (instancetype)initWithService:(NSString *)service;
@end

@interface SLEasyTierManager : NSObject

@property (nonatomic, readonly) SLEasyTierState *state;
@property (nonatomic, readonly) BOOL enabled;
@property (nonatomic, readonly) BOOL isAvailable;
@property (nonatomic, readonly) BOOL isRecovering;
@property (nonatomic, readonly) BOOL needsRecovery;
@property (nonatomic, readonly, getter=isStreamBackgroundGraceActive) BOOL streamBackgroundGraceActive;
@property (nonatomic, copy, readonly) NSString *networkName;
@property (nonatomic, copy, readonly) NSString *networkSecret;
@property (nonatomic, copy, readonly) NSArray<NSString *> *customPeers;
@property (nonatomic, copy, readonly, nullable) NSString *activeTargetIP;
@property (nonatomic, copy, readonly, nullable) NSString *activeTargetName;
@property (nonatomic, copy, readonly, nullable) NSString *activeTargetUuid;
@property (nonatomic, copy, readonly, nullable) NSString *lastActiveTargetIP;
@property (nonatomic, copy, readonly, nullable) NSString *lastActiveTargetUuid;

+ (instancetype)sharedManager;

- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults
                         secretStore:(nullable id<SLEasyTierSecretStore>)secretStore
                              router:(nullable SLNetworkRouter *)router
               enableSystemObservers:(BOOL)enableSystemObservers NS_DESIGNATED_INITIALIZER;

- (void)startIfEnabled;
- (void)setEnabled:(BOOL)enabled completion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)recoverIfNeededWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)markNeedsRecovery;
- (void)beginStreamBackgroundGrace;
- (void)endStreamBackgroundGraceWithStillInBackground:(BOOL)stillInBackground;
- (void)shutdown;

- (BOOL)setCustomPeers:(NSArray<NSString *> *)peers error:(NSError * _Nullable * _Nullable)error;
- (void)regenerateCredentialsWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (BOOL)importInviteToken:(NSString *)rawToken
                    error:(NSError * _Nullable * _Nullable)error
               completion:(nullable void (^)(NSError * _Nullable startError))completion;
- (nullable NSString *)exportInviteTokenWithError:(NSError * _Nullable * _Nullable)error;

- (void)refreshPeersWithCompletion:(nullable void (^)(NSError * _Nullable error))completion;
- (void)warmupPeers:(NSArray<NSString *> *)ips;
- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs;
- (nullable NSString *)connectionModeForIP:(nullable NSString *)targetIP;
- (BOOL)probeHostIP:(NSString *)targetIP
           basePort:(NSInteger)basePort
          timeoutMs:(NSInteger)timeoutMs
              error:(NSError * _Nullable * _Nullable)error;
- (void)selectTargetIP:(NSString *)targetIP
              basePort:(NSInteger)basePort
            targetName:(nullable NSString *)targetName
            completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion;
- (void)selectPeer:(SLEasyTierPeer *)peer
        completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion;
- (void)clearTarget;
- (void)clearTargetWithCompletion:(nullable dispatch_block_t)completion;

- (void)setActiveTargetUuid:(nullable NSString *)uuid;
- (BOOL)isProxyingHostUUID:(nullable NSString *)uuid;
- (BOOL)isProxiedLoopbackAddress:(nullable NSString *)addressPortString;
- (BOOL)isOverlayAddress:(nullable NSString *)addressPortString;

/// Zero re-pairing helper: matches online EasyTier peers with non-empty uniqueId (case-insensitive)
/// against known paired host UUIDs and persists/updates their EasyTier bindings in SLNetworkRouter.
- (NSUInteger)syncBindingsForKnownHostUUIDs:(NSArray<NSString *> *)knownHostUUIDs;
- (void)bindHostUUID:(NSString *)uuid toPeer:(SLEasyTierPeer *)peer;
- (nullable SLEasyTierPeer *)matchingOnlinePeerForHostUUID:(nullable NSString *)uuid
                                                  hostName:(nullable NSString *)hostName
                                               hostAddress:(nullable NSString *)hostAddress;
- (BOOL)hasEasyTierAssociationForHostUUID:(nullable NSString *)uuid
                                 hostName:(nullable NSString *)hostName
                              hostAddress:(nullable NSString *)hostAddress
                            activeAddress:(nullable NSString *)activeAddress;
- (NSArray<NSString *> *)knownEasyTierIPsForHostUUID:(nullable NSString *)uuid
                                            hostName:(nullable NSString *)hostName
                                         hostAddress:(nullable NSString *)hostAddress;

/// Test hook: applies a normalized state snapshot through the full router sync & notification pipeline.
- (void)publishState:(SLEasyTierState *)newState;

@end

NS_ASSUME_NONNULL_END
