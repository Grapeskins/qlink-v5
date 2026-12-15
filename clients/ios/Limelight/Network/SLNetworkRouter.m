#import "SLNetworkRouter.h"

NSString *const SLNetworkHostBindingsV2DefaultsKey = @"SideLanternNetworkHostBindingsV2";
NSString *const SLLegacyTailscaleHostBindingsDefaultsKey = @"SideLanternTailscaleHostBindings";

@implementation SLNetworkRouter {
    NSUserDefaults *_defaults;
    NSMutableArray<NSString *> *_providerOrder;
    NSMutableDictionary<NSString *, id<SLMeshProvider>> *_providers;
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, SLMeshHostBinding *> *> *_hostBindings;
    NSMutableDictionary<NSString *, NSNumber *> *_hostRoutes;
    NSMutableDictionary<NSString *, NSString *> *_hostProviders;
    NSMutableDictionary<NSString *, NSString *> *_hostRelays;
    NSString *_activeProviderId;
    NSString *_activeTargetUUID;
    NSString *_activeTargetIP;
    uint64_t _targetGeneration;
}

+ (instancetype)sharedRouter {
    static SLNetworkRouter *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SLNetworkRouter alloc] initWithUserDefaults:NSUserDefaults.standardUserDefaults];
    });
    return instance;
}

- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults {
    if ((self = [super init])) {
        _defaults = userDefaults ?: NSUserDefaults.standardUserDefaults;
        _providerOrder = [NSMutableArray array];
        _providers = [NSMutableDictionary dictionary];
        _hostBindings = [NSMutableDictionary dictionary];
        _hostRoutes = [NSMutableDictionary dictionary];
        _hostProviders = [NSMutableDictionary dictionary];
        _hostRelays = [NSMutableDictionary dictionary];
        [self loadAndMigrateBindings];
    }
    return self;
}

- (void)loadAndMigrateBindings {
    __block BOOL didMigrate = NO;
    id savedV2 = [_defaults dictionaryForKey:SLNetworkHostBindingsV2DefaultsKey];
    if ([savedV2 isKindOfClass:NSDictionary.class]) {
        [(NSDictionary *)savedV2 enumerateKeysAndObjectsUsingBlock:^(id uuidKey, id providerMapObj, BOOL *stop) {
            if (![uuidKey isKindOfClass:NSString.class] || ![providerMapObj isKindOfClass:NSDictionary.class]) {
                return;
            }
            NSMutableDictionary<NSString *, SLMeshHostBinding *> *perProvider = [NSMutableDictionary dictionary];
            [(NSDictionary *)providerMapObj enumerateKeysAndObjectsUsingBlock:^(id pidKey, id bindingDict, BOOL *stop2) {
                if (![pidKey isKindOfClass:NSString.class] || ![bindingDict isKindOfClass:NSDictionary.class]) {
                    return;
                }
                SLMeshHostBinding *binding = [SLMeshHostBinding fromDictionary:(NSDictionary *)bindingDict providerId:(NSString *)pidKey];
                if (binding != nil) {
                    perProvider[(NSString *)pidKey] = binding;
                }
            }];
            if (perProvider.count > 0) {
                self->_hostBindings[(NSString *)uuidKey] = perProvider;
            }
        }];
    }

    // Non-destructively import legacy Tailscale V1 bindings for any UUID not yet present under "tailscale".
    id legacyV1 = [_defaults dictionaryForKey:SLLegacyTailscaleHostBindingsDefaultsKey];
    if ([legacyV1 isKindOfClass:NSDictionary.class]) {
        [(NSDictionary *)legacyV1 enumerateKeysAndObjectsUsingBlock:^(id uuidKey, id bindingDict, BOOL *stop) {
            if (![uuidKey isKindOfClass:NSString.class] || ![bindingDict isKindOfClass:NSDictionary.class]) {
                return;
            }
            NSString *uuid = (NSString *)uuidKey;
            NSMutableDictionary<NSString *, SLMeshHostBinding *> *perProvider = self->_hostBindings[uuid];
            if (perProvider[@"tailscale"] != nil) {
                return;
            }
            SLMeshHostBinding *binding = [SLMeshHostBinding fromDictionary:(NSDictionary *)bindingDict providerId:@"tailscale"];
            if (binding != nil) {
                if (perProvider == nil) {
                    perProvider = [NSMutableDictionary dictionary];
                    self->_hostBindings[uuid] = perProvider;
                }
                perProvider[@"tailscale"] = binding;
                didMigrate = YES;
            }
        }];
    }

    if (didMigrate) {
        [self persistBindingsLocked];
    }
}

- (void)persistBindingsLocked {
    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *serialized = [NSMutableDictionary dictionary];
    [_hostBindings enumerateKeysAndObjectsUsingBlock:^(NSString *uuid, NSMutableDictionary<NSString *, SLMeshHostBinding *> *perProvider, BOOL *stop) {
        NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *providerDict = [NSMutableDictionary dictionary];
        [perProvider enumerateKeysAndObjectsUsingBlock:^(NSString *pid, SLMeshHostBinding *binding, BOOL *stop2) {
            providerDict[pid] = [binding toDictionary];
        }];
        if (providerDict.count > 0) {
            serialized[uuid] = providerDict;
        }
    }];
    [_defaults setObject:serialized forKey:SLNetworkHostBindingsV2DefaultsKey];
}

#pragma mark - Provider Registry

- (void)registerProvider:(id<SLMeshProvider>)provider {
    if (provider == nil || provider.providerId.length == 0) {
        return;
    }
    @synchronized(self) {
        if (_providers[provider.providerId] == nil) {
            [_providerOrder addObject:provider.providerId];
        }
        _providers[provider.providerId] = provider;
    }
}

- (nullable id<SLMeshProvider>)providerForId:(nullable NSString *)providerId {
    @synchronized(self) {
        if (providerId.length == 0) {
            NSString *firstId = _providerOrder.firstObject;
            return firstId ? _providers[firstId] : nil;
        }
        return _providers[providerId];
    }
}

- (NSArray<id<SLMeshProvider>> *)registeredProviders {
    @synchronized(self) {
        NSMutableArray<id<SLMeshProvider>> *list = [NSMutableArray arrayWithCapacity:_providerOrder.count];
        for (NSString *pid in _providerOrder) {
            id<SLMeshProvider> p = _providers[pid];
            if (p != nil) {
                [list addObject:p];
            }
        }
        return [list copy];
    }
}

#pragma mark - Route Arbitration

+ (SLMeshRouteDecision *)arbitrateRouteWithLANReachable:(BOOL)lanReachable
                                             candidates:(NSArray<SLMeshRouteCandidate *> *)candidates
                                           wanReachable:(BOOL)wanReachable
                                         lastProviderId:(nullable NSString *)lastProviderId {
    if (lanReachable) {
        return [[SLMeshRouteDecision alloc] initWithRoute:SLHostRouteLAN
                                               providerId:nil
                                           connectionMode:@""
                                                    relay:nil
                                                     peer:nil];
    }

    NSMutableArray<SLMeshRouteCandidate *> *onlineCandidates = [NSMutableArray array];
    NSMutableArray<SLMeshRouteCandidate *> *directCandidates = [NSMutableArray array];
    for (SLMeshRouteCandidate *candidate in candidates) {
        if (candidate == nil || !candidate.online || candidate.providerId.length == 0) {
            continue;
        }
        [onlineCandidates addObject:candidate];
        if ([candidate.connectionMode isEqualToString:@"direct"]) {
            [directCandidates addObject:candidate];
        }
    }

    if (directCandidates.count > 0) {
        SLMeshRouteCandidate *best = directCandidates.firstObject;
        for (NSUInteger i = 1; i < directCandidates.count; i++) {
            SLMeshRouteCandidate *cur = directCandidates[i];
            NSInteger bestRtt = best.rttMs > 0 ? best.rttMs : NSIntegerMax;
            NSInteger curRtt = cur.rttMs > 0 ? cur.rttMs : NSIntegerMax;
            if (curRtt < bestRtt) {
                best = cur;
            } else if (curRtt == bestRtt && lastProviderId.length > 0 &&
                       [cur.providerId isEqualToString:lastProviderId] &&
                       ![best.providerId isEqualToString:lastProviderId]) {
                best = cur;
            }
        }
        return [[SLMeshRouteDecision alloc] initWithRoute:SLHostRouteMeshDirect
                                               providerId:best.providerId
                                           connectionMode:@"direct"
                                                    relay:nil
                                                     peer:best.peer];
    }

    if (onlineCandidates.count > 0) {
        SLMeshRouteCandidate *best = onlineCandidates.firstObject;
        for (NSUInteger i = 1; i < onlineCandidates.count; i++) {
            SLMeshRouteCandidate *cur = onlineCandidates[i];
            if (cur.relayPreferenceRank > best.relayPreferenceRank) {
                best = cur;
            } else if (cur.relayPreferenceRank == best.relayPreferenceRank &&
                       lastProviderId.length > 0 &&
                       [cur.providerId isEqualToString:lastProviderId] &&
                       ![best.providerId isEqualToString:lastProviderId]) {
                best = cur;
            }
        }
        return [[SLMeshRouteDecision alloc] initWithRoute:SLHostRouteMeshRelay
                                               providerId:best.providerId
                                           connectionMode:best.connectionMode.length > 0 ? best.connectionMode : @"relay"
                                                    relay:best.relay
                                                     peer:best.peer];
    }

    if (wanReachable) {
        return [[SLMeshRouteDecision alloc] initWithRoute:SLHostRouteWAN
                                               providerId:nil
                                           connectionMode:@""
                                                    relay:nil
                                                     peer:nil];
    }

    return [[SLMeshRouteDecision alloc] initWithRoute:SLHostRouteNone
                                           providerId:nil
                                       connectionMode:@""
                                                relay:nil
                                                 peer:nil];
}

#pragma mark - Bindings

- (void)bindHostUUID:(NSString *)uuid binding:(SLMeshHostBinding *)binding {
    if (uuid.length == 0 || binding == nil || binding.providerId.length == 0 || binding.peerIP.length == 0) {
        return;
    }
    @synchronized(self) {
        NSMutableDictionary<NSString *, SLMeshHostBinding *> *perProvider = _hostBindings[uuid];
        if (perProvider == nil) {
            perProvider = [NSMutableDictionary dictionary];
            _hostBindings[uuid] = perProvider;
        }
        perProvider[binding.providerId] = binding;
        [self persistBindingsLocked];
    }
}

- (nullable SLMeshHostBinding *)bindingForHostUUID:(nullable NSString *)uuid providerId:(NSString *)providerId {
    if (uuid.length == 0 || providerId.length == 0) {
        return nil;
    }
    @synchronized(self) {
        return _hostBindings[uuid][providerId];
    }
}

- (NSDictionary<NSString *, SLMeshHostBinding *> *)allBindingsForHostUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return @{};
    }
    @synchronized(self) {
        return [_hostBindings[uuid] copy] ?: @{};
    }
}

- (void)removeBindingsForHostUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return;
    }
    @synchronized(self) {
        [_hostBindings removeObjectForKey:uuid];
        [_hostRoutes removeObjectForKey:uuid];
        [_hostProviders removeObjectForKey:uuid];
        [_hostRelays removeObjectForKey:uuid];
        [self persistBindingsLocked];
    }
}

- (void)removeBindingForHostUUID:(nullable NSString *)uuid providerId:(NSString *)providerId {
    if (uuid.length == 0 || providerId.length == 0) {
        return;
    }
    @synchronized(self) {
        NSMutableDictionary<NSString *, SLMeshHostBinding *> *perProvider = _hostBindings[uuid];
        [perProvider removeObjectForKey:providerId];
        if (perProvider.count == 0) {
            [_hostBindings removeObjectForKey:uuid];
        }
        [self persistBindingsLocked];
    }
}

#pragma mark - Active Route Tracking

- (SLHostRoute)hostRouteForUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return SLHostRouteNone;
    }
    @synchronized(self) {
        NSNumber *val = _hostRoutes[uuid];
        return val != nil ? (SLHostRoute)val.integerValue : SLHostRouteNone;
    }
}

- (nullable NSString *)hostProviderIdForUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return nil;
    }
    @synchronized(self) {
        return [_hostProviders[uuid] copy];
    }
}

- (nullable NSString *)hostRelayForUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return nil;
    }
    @synchronized(self) {
        return [_hostRelays[uuid] copy];
    }
}

- (void)setHostRoute:(SLHostRoute)route
          providerId:(nullable NSString *)providerId
               relay:(nullable NSString *)relay
             forUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return;
    }
    @synchronized(self) {
        _hostRoutes[uuid] = @(route);
        if (providerId.length > 0) {
            _hostProviders[uuid] = [providerId copy];
        } else {
            [_hostProviders removeObjectForKey:uuid];
        }
        if (relay.length > 0) {
            _hostRelays[uuid] = [relay copy];
        } else {
            [_hostRelays removeObjectForKey:uuid];
        }
    }
}

- (void)clearHostRouteForUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return;
    }
    @synchronized(self) {
        [_hostRoutes removeObjectForKey:uuid];
        [_hostProviders removeObjectForKey:uuid];
        [_hostRelays removeObjectForKey:uuid];
    }
}

#pragma mark - Single Loopback Slot Coordination

- (nullable NSString *)activeProviderId {
    @synchronized(self) {
        return [_activeProviderId copy];
    }
}

- (nullable NSString *)activeTargetUUID {
    @synchronized(self) {
        return [_activeTargetUUID copy];
    }
}

- (nullable NSString *)activeTargetIP {
    @synchronized(self) {
        return [_activeTargetIP copy];
    }
}

- (void)selectTargetForHostUUID:(nullable NSString *)hostUUID
                     providerId:(nullable NSString *)providerId
                       targetIP:(NSString *)targetIP
                       basePort:(NSInteger)basePort
                     completion:(nullable void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion {
    id<SLMeshProvider> nextProvider = [self providerForId:providerId];
    if (nextProvider == nil || nextProvider.providerId.length == 0) {
        NSError *err = [NSError errorWithDomain:@"SideLantern.NetworkRouter"
                                           code:404
                                       userInfo:@{NSLocalizedDescriptionKey: @"Requested mesh provider is not registered."}];
        if (completion) {
            completion(nil, err);
        }
        return;
    }

    NSString *resolvedProviderId = [nextProvider.providerId copy];
    id<SLMeshProvider> prevProvider = nil;
    uint64_t selectionGen = 0;
    @synchronized(self) {
        selectionGen = ++_targetGeneration;
        if (_activeProviderId.length > 0 && ![_activeProviderId isEqualToString:resolvedProviderId]) {
            prevProvider = _providers[_activeProviderId];
            _activeProviderId = nil;
            _activeTargetUUID = nil;
            _activeTargetIP = nil;
        }
    }

    // Release previous provider's loopback slot before binding the next provider.
    if (prevProvider != nil) {
        [prevProvider clearTarget];
    }

    [nextProvider selectTargetIP:targetIP basePort:basePort completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable error) {
        BOOL stale = NO;
        BOOL stillActiveProvider = NO;
        @synchronized(self) {
            if (self->_targetGeneration != selectionGen) {
                stale = YES;
                stillActiveProvider = [self->_activeProviderId isEqualToString:resolvedProviderId];
            } else if (error == nil && loopbackAddress.length > 0) {
                self->_activeProviderId = resolvedProviderId;
                self->_activeTargetUUID = hostUUID.length > 0 ? [hostUUID copy] : nil;
                self->_activeTargetIP = [targetIP copy];
            }
        }
        if (stale && error == nil && loopbackAddress.length > 0 && !stillActiveProvider) {
            [nextProvider clearTarget];
        }
        if (completion) {
            completion(loopbackAddress, error);
        }
    }];
}

- (void)clearActiveTarget {
    id<SLMeshProvider> current = nil;
    @synchronized(self) {
        ++_targetGeneration;
        if (_activeProviderId.length > 0) {
            current = _providers[_activeProviderId];
        }
        _activeProviderId = nil;
        _activeTargetUUID = nil;
        _activeTargetIP = nil;
    }
    if (current != nil) {
        [current clearTarget];
    }
}

- (BOOL)isAnyProviderProxyingLoopbackAddress:(nullable NSString *)addressPortString {
    for (id<SLMeshProvider> provider in [self registeredProviders]) {
        if ([provider isProxiedLoopbackAddress:addressPortString]) {
            return YES;
        }
    }
    return NO;
}

@end
