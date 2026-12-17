#import "SLNetworkRouter.h"

NSString *const SLNetworkHostBindingsV2DefaultsKey = @"SideLanternNetworkHostBindingsV2";
NSString *const SLLegacyTailscaleHostBindingsDefaultsKey = @"SideLanternTailscaleHostBindings";
NSNotificationName const SLNetworkRouterDidUpdateStateNotification = @"SideLanternNetworkRouterDidUpdateStateNotification";

static BOOL SLRouteIsMesh(SLHostRoute route) {
    return route == SLHostRouteMeshDirect || route == SLHostRouteMeshRelay;
}

static BOOL SLProviderIsReady(id<SLMeshProvider> provider) {
    return provider != nil && provider.enabled && provider.phase == SLMeshPhaseRunning;
}

static NSString * _Nullable SLCanonicalHostUUID(NSString * _Nullable uuid) {
    if (uuid.length == 0) {
        return nil;
    }
    NSString *trimmed = [uuid stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        return nil;
    }
    return [trimmed uppercaseString];
}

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
            NSString *canonicalUUID = SLCanonicalHostUUID((NSString *)uuidKey);
            if (canonicalUUID.length == 0) {
                return;
            }
            if (![canonicalUUID isEqualToString:(NSString *)uuidKey]) {
                didMigrate = YES;
            }
            NSMutableDictionary<NSString *, SLMeshHostBinding *> *perProvider = self->_hostBindings[canonicalUUID];
            if (perProvider == nil) {
                perProvider = [NSMutableDictionary dictionary];
            }
            [(NSDictionary *)providerMapObj enumerateKeysAndObjectsUsingBlock:^(id pidKey, id bindingDict, BOOL *stop2) {
                if (![pidKey isKindOfClass:NSString.class] || ![bindingDict isKindOfClass:NSDictionary.class]) {
                    return;
                }
                SLMeshHostBinding *binding = [SLMeshHostBinding fromDictionary:(NSDictionary *)bindingDict providerId:(NSString *)pidKey];
                if (binding != nil && perProvider[(NSString *)pidKey] == nil) {
                    perProvider[(NSString *)pidKey] = binding;
                }
            }];
            if (perProvider.count > 0) {
                self->_hostBindings[canonicalUUID] = perProvider;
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
            NSString *uuid = SLCanonicalHostUUID((NSString *)uuidKey);
            if (uuid.length == 0) {
                return;
            }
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
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0 || binding == nil || binding.providerId.length == 0 || binding.peerIP.length == 0) {
        return;
    }
    @synchronized(self) {
        NSMutableDictionary<NSString *, SLMeshHostBinding *> *perProvider = _hostBindings[canonicalUUID];
        if (perProvider == nil) {
            perProvider = [NSMutableDictionary dictionary];
            _hostBindings[canonicalUUID] = perProvider;
        }
        perProvider[binding.providerId] = binding;
        [self persistBindingsLocked];
    }
}

- (nullable SLMeshHostBinding *)bindingForHostUUID:(nullable NSString *)uuid providerId:(NSString *)providerId {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0 || providerId.length == 0) {
        return nil;
    }
    @synchronized(self) {
        return _hostBindings[canonicalUUID][providerId];
    }
}

- (NSDictionary<NSString *, SLMeshHostBinding *> *)allBindingsForHostUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return @{};
    }
    @synchronized(self) {
        return [_hostBindings[canonicalUUID] copy] ?: @{};
    }
}

- (void)removeBindingsForHostUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return;
    }
    BOOL changed = NO;
    @synchronized(self) {
        changed = _hostRoutes[canonicalUUID] != nil || _hostProviders[canonicalUUID] != nil || _hostRelays[canonicalUUID] != nil;
        [_hostBindings removeObjectForKey:canonicalUUID];
        [_hostRoutes removeObjectForKey:canonicalUUID];
        [_hostProviders removeObjectForKey:canonicalUUID];
        [_hostRelays removeObjectForKey:canonicalUUID];
        [self persistBindingsLocked];
    }
    if (changed) {
        [self notifyStateChanged];
    }
}

- (void)removeBindingForHostUUID:(nullable NSString *)uuid providerId:(NSString *)providerId {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0 || providerId.length == 0) {
        return;
    }
    BOOL clearedRoute = NO;
    @synchronized(self) {
        NSMutableDictionary<NSString *, SLMeshHostBinding *> *perProvider = _hostBindings[canonicalUUID];
        [perProvider removeObjectForKey:providerId];
        if (perProvider.count == 0) {
            [_hostBindings removeObjectForKey:canonicalUUID];
        }
        NSString *routeProvider = _hostProviders[canonicalUUID];
        if (routeProvider.length == 0 || [routeProvider isEqualToString:providerId]) {
            if (_hostRoutes[canonicalUUID] != nil || routeProvider != nil || _hostRelays[canonicalUUID] != nil) {
                clearedRoute = YES;
            }
            [_hostRoutes removeObjectForKey:canonicalUUID];
            [_hostProviders removeObjectForKey:canonicalUUID];
            [_hostRelays removeObjectForKey:canonicalUUID];
        }
        [self persistBindingsLocked];
    }
    if (clearedRoute) {
        [self notifyStateChanged];
    }
}

#pragma mark - Active Route Tracking

- (SLHostRoute)hostRouteForUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return SLHostRouteNone;
    }
    @synchronized(self) {
        NSNumber *val = _hostRoutes[canonicalUUID];
        return val != nil ? (SLHostRoute)val.integerValue : SLHostRouteNone;
    }
}

- (nullable NSString *)hostProviderIdForUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return nil;
    }
    @synchronized(self) {
        return [_hostProviders[canonicalUUID] copy];
    }
}

- (nullable NSString *)hostRelayForUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return nil;
    }
    @synchronized(self) {
        return [_hostRelays[canonicalUUID] copy];
    }
}

- (void)setHostRoute:(SLHostRoute)route
          providerId:(nullable NSString *)providerId
               relay:(nullable NSString *)relay
             forUUID:(nullable NSString *)uuid {
    (void)[self setHostRoute:route
                  providerId:providerId
                       relay:relay
                     forUUID:uuid
        preservingProviderId:nil];
}

- (BOOL)setHostRoute:(SLHostRoute)route
          providerId:(nullable NSString *)providerId
               relay:(nullable NSString *)relay
             forUUID:(nullable NSString *)uuid
preservingProviderId:(nullable NSString *)providerIdToPreserve {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return NO;
    }
    BOOL changed = NO;
    @synchronized(self) {
        if (providerIdToPreserve.length > 0) {
            NSString *existingProvider = _hostProviders[canonicalUUID];
            if (existingProvider.length > 0 &&
                ![existingProvider isEqualToString:providerIdToPreserve]) {
                return NO;
            }
        }
        NSNumber *oldRoute = _hostRoutes[canonicalUUID];
        NSString *oldProvider = _hostProviders[canonicalUUID] ?: @"";
        NSString *oldRelay = _hostRelays[canonicalUUID] ?: @"";
        NSString *newProvider = providerId.length > 0 ? providerId : @"";
        NSString *newRelay = relay.length > 0 ? relay : @"";
        if (oldRoute == nil || oldRoute.integerValue != route ||
            ![oldProvider isEqualToString:newProvider] ||
            ![oldRelay isEqualToString:newRelay]) {
            changed = YES;
        }
        _hostRoutes[canonicalUUID] = @(route);
        if (providerId.length > 0) {
            _hostProviders[canonicalUUID] = [providerId copy];
        } else {
            [_hostProviders removeObjectForKey:canonicalUUID];
        }
        if (relay.length > 0) {
            _hostRelays[canonicalUUID] = [relay copy];
        } else {
            [_hostRelays removeObjectForKey:canonicalUUID];
        }
    }
    if (changed) {
        [self notifyStateChanged];
    }
    return YES;
}

- (void)clearHostRouteForUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return;
    }
    BOOL changed = NO;
    @synchronized(self) {
        changed = _hostRoutes[canonicalUUID] != nil || _hostProviders[canonicalUUID] != nil || _hostRelays[canonicalUUID] != nil;
        [_hostRoutes removeObjectForKey:canonicalUUID];
        [_hostProviders removeObjectForKey:canonicalUUID];
        [_hostRelays removeObjectForKey:canonicalUUID];
    }
    if (changed) {
        [self notifyStateChanged];
    }
}

- (void)clearHostRouteForUUID:(nullable NSString *)uuid providerId:(nullable NSString *)providerId {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return;
    }
    BOOL changed = NO;
    @synchronized(self) {
        if (providerId.length > 0) {
            NSString *currentProvider = _hostProviders[canonicalUUID] ?: @"";
            if (![currentProvider isEqualToString:providerId]) {
                return;
            }
        }
        changed = _hostRoutes[canonicalUUID] != nil || _hostProviders[canonicalUUID] != nil || _hostRelays[canonicalUUID] != nil;
        [_hostRoutes removeObjectForKey:canonicalUUID];
        [_hostProviders removeObjectForKey:canonicalUUID];
        [_hostRelays removeObjectForKey:canonicalUUID];
    }
    if (changed) {
        [self notifyStateChanged];
    }
}

- (void)clearHostRoutesForProviderId:(NSString *)providerId {
    if (providerId.length == 0) {
        return;
    }
    BOOL changed = NO;
    @synchronized(self) {
        NSMutableArray<NSString *> *uuidsToRemove = [NSMutableArray array];
        [_hostProviders enumerateKeysAndObjectsUsingBlock:^(NSString *uuid, NSString *owner, BOOL *stop) {
            if ([owner isEqualToString:providerId]) {
                [uuidsToRemove addObject:uuid];
            }
        }];
        for (NSString *uuid in uuidsToRemove) {
            [_hostRoutes removeObjectForKey:uuid];
            [_hostProviders removeObjectForKey:uuid];
            [_hostRelays removeObjectForKey:uuid];
            changed = YES;
        }
    }
    if (changed) {
        [self notifyStateChanged];
    }
}

- (void)notifyProviderStateChangedForProviderId:(nullable NSString *)providerId {
    (void)providerId;
    [self notifyStateChanged];
}

- (void)noteActiveTargetForHostUUID:(nullable NSString *)hostUUID
                        providerId:(nullable NSString *)providerId
                           targetIP:(nullable NSString *)targetIP {
    NSString *canonicalUUID = SLCanonicalHostUUID(hostUUID);
    @synchronized(self) {
        NSString *resolvedProviderId = providerId.length > 0 ? providerId : _activeProviderId;
        if (_activeProviderId.length > 0 && resolvedProviderId.length > 0 &&
            ![_activeProviderId isEqualToString:resolvedProviderId]) {
            return;
        }
        if (resolvedProviderId.length > 0) {
            _activeProviderId = [resolvedProviderId copy];
        }
        _activeTargetUUID = canonicalUUID;
        _activeTargetIP = targetIP.length > 0 ? [targetIP copy] : nil;
    }
}

- (void)clearActiveTargetForProviderId:(nullable NSString *)providerId {
    @synchronized(self) {
        if (providerId.length > 0) {
            if (_activeProviderId.length == 0 || ![_activeProviderId isEqualToString:providerId]) {
                return;
            }
        } else if (_activeProviderId.length == 0 && _activeTargetUUID.length == 0 && _activeTargetIP.length == 0) {
            return;
        }
        ++_targetGeneration;
        _activeProviderId = nil;
        _activeTargetUUID = nil;
        _activeTargetIP = nil;
    }
}

#pragma mark - Route Resolution for Streaming & Launch

- (void)notifyStateChanged {
    if ([NSThread isMainThread]) {
        [NSNotificationCenter.defaultCenter postNotificationName:SLNetworkRouterDidUpdateStateNotification
                                                          object:self];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SLNetworkRouterDidUpdateStateNotification object:self];
    });
}

- (BOOL)isOverlayRouteForUUID:(nullable NSString *)uuid {
    return SLRouteIsMesh([self hostRouteForUUID:uuid]);
}

- (nullable NSString *)providerIdForHostUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return nil;
    }
    @synchronized(self) {
        NSString *providerId = _hostProviders[canonicalUUID];
        if (providerId.length > 0) {
            return [providerId copy];
        }
        if (_activeProviderId.length > 0 && _activeTargetUUID.length > 0 &&
            [_activeTargetUUID isEqualToString:canonicalUUID]) {
            return [_activeProviderId copy];
        }
        NSDictionary<NSString *, SLMeshHostBinding *> *bindings = _hostBindings[canonicalUUID];
        if (bindings.count > 0) {
            for (NSString *candidate in _providerOrder) {
                if (bindings[candidate] != nil) {
                    return [candidate copy];
                }
            }
            return [[bindings.allKeys firstObject] copy];
        }
        return nil;
    }
}

- (nullable id<SLMeshProvider>)resolveProviderForHostUUID:(nullable NSString *)uuid
                                                  targetIP:(nullable NSString *)targetIP {
    NSString *providerId = [self providerIdForHostUUID:uuid];
    if (providerId.length > 0) {
        id<SLMeshProvider> provider = [self providerForId:providerId];
        if (provider != nil) {
            return provider;
        }
    }
    NSDictionary<NSString *, SLMeshHostBinding *> *bindings = [self allBindingsForHostUUID:uuid];
    NSString *strippedTarget = SLStripPortFromAddress(targetIP);
    if (bindings.count > 0) {
        if (strippedTarget.length > 0) {
            for (NSString *candidate in bindings.allKeys) {
                if ([bindings[candidate].peerIP isEqualToString:strippedTarget]) {
                    id<SLMeshProvider> provider = [self providerForId:candidate];
                    if (provider != nil) {
                        return provider;
                    }
                }
            }
        }
        for (NSString *candidate in bindings.allKeys) {
            id<SLMeshProvider> provider = [self providerForId:candidate];
            if (provider != nil) {
                return provider;
            }
        }
    }
    if (strippedTarget.length > 0) {
        for (id<SLMeshProvider> provider in [self registeredProviders]) {
            if (uuid.length == 0) {
                for (SLMeshPeer *peer in provider.peers) {
                    if ([peer.ip isEqualToString:strippedTarget]) {
                        return provider;
                    }
                }
            }
            if ([provider isOverlayAddress:strippedTarget]) {
                return provider;
            }
        }
    }
    return nil;
}

- (nullable id<SLMeshProvider>)providerForHostUUID:(nullable NSString *)uuid targetIP:(nullable NSString *)targetIP {
    return [self resolveProviderForHostUUID:uuid targetIP:targetIP];
}

- (BOOL)isProviderReadyForId:(nullable NSString *)providerId {
    if (providerId.length == 0) {
        return NO;
    }
    id<SLMeshProvider> provider = [self providerForId:providerId];
    if (provider == nil) {
        return NO;
    }
    return SLProviderIsReady(provider);
}

- (BOOL)isProviderReadyForActiveTarget {
    NSString *providerId = nil;
    @synchronized(self) {
        providerId = [_activeProviderId copy];
    }
    if (providerId.length == 0) {
        return [self registeredProviders].count == 0;
    }
    return [self isProviderReadyForId:providerId];
}

- (BOOL)isOverlayTargetReadyForHostUUID:(nullable NSString *)uuid targetIP:(nullable NSString *)targetIP {
    if (targetIP.length == 0) {
        return NO;
    }
    SLHostRoute route = [self hostRouteForUUID:uuid];
    if (route == SLHostRouteLAN || route == SLHostRouteWAN) {
        return NO;
    }
    BOOL overlayRoute = SLRouteIsMesh(route) || [self isOverlayAddress:targetIP forHostUUID:uuid];
    if (!overlayRoute) {
        return NO;
    }
    id<SLMeshProvider> provider = [self resolveProviderForHostUUID:uuid targetIP:targetIP];
    return SLProviderIsReady(provider);
}

- (nullable NSString *)connectionModeForHostUUID:(nullable NSString *)uuid targetIP:(nullable NSString *)targetIP {
    SLHostRoute route = [self hostRouteForUUID:uuid];
    if (route == SLHostRouteLAN || route == SLHostRouteWAN) {
        return @"idle";
    }
    id<SLMeshProvider> provider = [self resolveProviderForHostUUID:uuid targetIP:targetIP];
    NSString *providerMode = nil;
    if (provider != nil && targetIP.length > 0) {
        providerMode = [[provider connectionModeForTargetIP:targetIP] lowercaseString];
    }
    if (providerMode.length > 0 &&
        ([providerMode isEqualToString:@"direct"] || [providerMode isEqualToString:@"relay"])) {
        return providerMode;
    }
    if (route == SLHostRouteMeshDirect) {
        return @"direct";
    }
    if (route == SLHostRouteMeshRelay) {
        return @"relay";
    }
    return providerMode.length > 0 ? providerMode : @"idle";
}

- (nullable NSString *)waitForDirectForHostUUID:(nullable NSString *)uuid
                                       targetIP:(nullable NSString *)targetIP
                                      timeoutMs:(NSInteger)timeoutMs {
    SLHostRoute route = [self hostRouteForUUID:uuid];
    if (route == SLHostRouteLAN || route == SLHostRouteWAN) {
        return @"idle";
    }
    NSInteger clampedTimeout = MAX(0, MIN(3000, timeoutMs));
    if (targetIP.length == 0) {
        return [self connectionModeForHostUUID:uuid targetIP:targetIP] ?: @"idle";
    }
    id<SLMeshProvider> provider = [self resolveProviderForHostUUID:uuid targetIP:targetIP];
    if (!SLProviderIsReady(provider)) {
        return [self connectionModeForHostUUID:uuid targetIP:targetIP] ?: @"idle";
    }
    NSString *mode = [provider waitForDirect:targetIP timeoutMs:clampedTimeout];
    if (mode.length > 0) {
        return [mode lowercaseString];
    }
    return [self connectionModeForHostUUID:uuid targetIP:targetIP] ?: @"idle";
}

- (void)warmupPeers:(NSArray<NSString *> *)ips forHostUUID:(nullable NSString *)uuid {
    if (ips.count == 0) {
        return;
    }
    id<SLMeshProvider> provider = [self resolveProviderForHostUUID:uuid targetIP:ips.firstObject];
    if (SLProviderIsReady(provider)) {
        [provider warmupPeers:ips];
    }
}

- (BOOL)isOverlayAddress:(nullable NSString *)addressPortString forHostUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    SLHostRoute route = [self hostRouteForUUID:canonicalUUID];
    if (route == SLHostRouteLAN || route == SLHostRouteWAN) {
        return NO;
    }
    NSString *stripped = SLStripPortFromAddress(addressPortString);
    if (stripped.length == 0) {
        return NO;
    }
    BOOL globalScan = canonicalUUID.length == 0;
    NSMutableArray<NSString *> *matchingProviderIds = [NSMutableArray array];
    @synchronized(self) {
        NSDictionary<NSString *, SLMeshHostBinding *> *hostBindings = globalScan ? nil : _hostBindings[canonicalUUID];
        for (SLMeshHostBinding *binding in hostBindings.allValues) {
            if ([binding.peerIP isEqualToString:stripped] && binding.providerId.length > 0) {
                [matchingProviderIds addObject:binding.providerId];
            }
        }
        if (globalScan) {
            for (NSDictionary<NSString *, SLMeshHostBinding *> *perProvider in _hostBindings.allValues) {
                for (SLMeshHostBinding *binding in perProvider.allValues) {
                    if ([binding.peerIP isEqualToString:stripped] && binding.providerId.length > 0) {
                        [matchingProviderIds addObject:binding.providerId];
                    }
                }
            }
        }
    }
    for (NSString *providerId in matchingProviderIds) {
        if ([self isProviderReadyForId:providerId]) {
            return YES;
        }
    }
    for (id<SLMeshProvider> provider in [self registeredProviders]) {
        if (!SLProviderIsReady(provider)) {
            continue;
        }
        if ([provider isOverlayAddress:stripped]) {
            return YES;
        }
        if (globalScan) {
            for (SLMeshPeer *peer in provider.peers) {
                if ([[SLStripPortFromAddress(peer.ip) lowercaseString] isEqualToString:stripped.lowercaseString]) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

- (NSArray<NSString *> *)orderedBindingProviderIdsForHostUUID:(nullable NSString *)uuid
                                                      bindings:(NSDictionary<NSString *, SLMeshHostBinding *> *)bindings {
    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    NSString *preferred = [self providerIdForHostUUID:uuid];
    if (preferred.length > 0 && bindings[preferred] != nil) {
        [ordered addObject:preferred];
    }
    for (id<SLMeshProvider> provider in [self registeredProviders]) {
        NSString *pid = provider.providerId;
        if (pid.length > 0 && bindings[pid] != nil && ![ordered containsObject:pid]) {
            [ordered addObject:pid];
        }
    }
    for (NSString *pid in bindings.allKeys) {
        if (pid.length > 0 && ![ordered containsObject:pid]) {
            [ordered addObject:pid];
        }
    }
    return ordered;
}

- (BOOL)isLoopbackTargetForUUID:(nullable NSString *)uuid {
    NSString *canonicalUUID = SLCanonicalHostUUID(uuid);
    if (canonicalUUID.length == 0) {
        return NO;
    }
    BOOL isTarget = NO;
    @synchronized(self) {
        isTarget = _activeTargetIP.length > 0 &&
                   _activeTargetUUID.length > 0 &&
                   [_activeTargetUUID isEqualToString:canonicalUUID];
    }
    return isTarget && [self isProviderReadyForActiveTarget];
}

- (BOOL)isActiveLoopbackAddress:(nullable NSString *)addressPortString {
    if (!SLIsLoopbackAddressString(addressPortString)) {
        return NO;
    }
    if ([self isAnyProviderProxyingLoopbackAddress:addressPortString]) {
        return YES;
    }
    @synchronized(self) {
        if (_activeTargetIP.length == 0) {
            return NO;
        }
    }
    return [self isProviderReadyForActiveTarget];
}

- (BOOL)isRemoteRouteForAddress:(nullable NSString *)addressPortString
                       hostUUID:(nullable NSString *)hostUUID
                      vpnActive:(BOOL)vpnActive
                      onLinkLAN:(BOOL)onLinkLAN {
    BOOL loopbackAddress = SLIsLoopbackAddressString(addressPortString);
    BOOL emptyAddress = addressPortString.length == 0;
    if (loopbackAddress || emptyAddress) {
        if ([self isAnyProviderProxyingLoopbackAddress:addressPortString]) {
            return YES;
        }
        if ([self isLoopbackTargetForUUID:hostUUID]) {
            return YES;
        }
    }
    if (emptyAddress || loopbackAddress) {
        return vpnActive && !onLinkLAN;
    }
    if ([self isOverlayAddress:addressPortString forHostUUID:hostUUID]) {
        return YES;
    }
    if (SLIsCGNATAddressString(addressPortString) || SLIsTailscaleULAAddressString(addressPortString)) {
        return YES;
    }
    if (vpnActive && !onLinkLAN) {
        return YES;
    }
    SLHostRoute route = [self hostRouteForUUID:hostUUID];
    if (route == SLHostRouteLAN) {
        return NO;
    }
    if (SLRouteIsMesh(route) || route == SLHostRouteWAN) {
        return YES;
    }
    if (!onLinkLAN && !SLIsPrivateLANAddressString(addressPortString)) {
        return YES;
    }
    return NO;
}

- (nullable NSString *)targetIPForStreamAddress:(nullable NSString *)addressPortString
                                       hostUUID:(nullable NSString *)hostUUID {
    NSString *canonicalUUID = SLCanonicalHostUUID(hostUUID);
    NSString *stripped = SLStripPortFromAddress(addressPortString);
    BOOL isLoopback = SLIsLoopbackAddressString(addressPortString);
    BOOL isEmptyAddress = addressPortString.length == 0;
    NSString *activeIP = nil;
    NSString *activeUUID = nil;
    @synchronized(self) {
        activeIP = [_activeTargetIP copy];
        activeUUID = [_activeTargetUUID copy];
    }
    BOOL activeTargetReady = [self isProviderReadyForActiveTarget];
    if (isLoopback || isEmptyAddress) {
        BOOL activeTargetMatchesHost = activeIP.length > 0 &&
            (canonicalUUID.length == 0 || activeUUID.length == 0 || [activeUUID isEqualToString:canonicalUUID]);
        if (activeTargetMatchesHost && activeTargetReady) {
            return activeIP;
        }
        NSDictionary<NSString *, SLMeshHostBinding *> *bindings = [self allBindingsForHostUUID:canonicalUUID];
        for (NSString *pid in [self orderedBindingProviderIdsForHostUUID:canonicalUUID bindings:bindings]) {
            SLMeshHostBinding *binding = bindings[pid];
            if (binding.peerIP.length > 0 && [self isProviderReadyForId:pid]) {
                return binding.peerIP;
            }
        }
        if (activeIP.length > 0 && activeTargetReady) {
            return activeIP;
        }
        return nil;
    }
    if (activeIP.length > 0 && activeTargetReady &&
        [[SLStripPortFromAddress(activeIP) lowercaseString] isEqualToString:stripped.lowercaseString]) {
        return stripped;
    }
    NSDictionary<NSString *, SLMeshHostBinding *> *bindings = [self allBindingsForHostUUID:canonicalUUID];
    NSArray<NSString *> *orderedProviderIds = [self orderedBindingProviderIdsForHostUUID:canonicalUUID
                                                                               bindings:bindings];
    for (NSString *pid in orderedProviderIds) {
        SLMeshHostBinding *binding = bindings[pid];
        if (binding != nil &&
            [[SLStripPortFromAddress(binding.peerIP) lowercaseString] isEqualToString:stripped.lowercaseString] &&
            [self isProviderReadyForId:pid]) {
            return binding.peerIP;
        }
    }
    if (SLIsCGNATAddressString(stripped) || SLIsTailscaleULAAddressString(stripped)) {
        // Legacy address heuristic keeps CGNAT/ULA stream targets resolvable even before
        // a provider has been registered (for example during early launch/check flows).
        if ([self registeredProviders].count == 0) {
            return stripped;
        }
    }
    for (id<SLMeshProvider> provider in [self registeredProviders]) {
        if (!SLProviderIsReady(provider)) {
            continue;
        }
        if ([provider isOverlayAddress:stripped]) {
            return stripped;
        }
        if (canonicalUUID.length == 0) {
            for (SLMeshPeer *peer in provider.peers) {
                if ([[SLStripPortFromAddress(peer.ip) lowercaseString] isEqualToString:stripped.lowercaseString]) {
                    return peer.ip;
                }
            }
        }
    }
    return nil;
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

    NSString *canonicalHostUUID = SLCanonicalHostUUID(hostUUID);
    NSString *resolvedProviderId = [nextProvider.providerId copy];
    NSString *targetIPCopy = [targetIP copy];
    NSMutableArray<id<SLMeshProvider>> *providersToClear = [NSMutableArray array];
    uint64_t selectionGen = 0;
    @synchronized(self) {
        selectionGen = ++_targetGeneration;
        NSString *previousOwnerId = _activeProviderId;
        if (_activeProviderId.length > 0 && ![_activeProviderId isEqualToString:resolvedProviderId]) {
            _activeProviderId = nil;
            _activeTargetUUID = nil;
            _activeTargetIP = nil;
        }
        for (NSString *pid in _providers) {
            if ([pid isEqualToString:resolvedProviderId]) {
                continue;
            }
            id<SLMeshProvider> other = _providers[pid];
            if (other == nil) {
                continue;
            }
            BOOL mayHoldPorts = [other respondsToSelector:@selector(mayHoldLoopbackPorts)]
                ? [other mayHoldLoopbackPorts]
                : [other isProxiedLoopbackAddress:@"127.0.0.1"];
            if ((previousOwnerId.length > 0 && [pid isEqualToString:previousOwnerId]) ||
                mayHoldPorts ||
                [other isProxiedLoopbackAddress:@"127.0.0.1"]) {
                [providersToClear addObject:other];
            }
        }
    }

    void (^proceedSelect)(void) = ^{
        BOOL supersededBeforeSelect = NO;
        @synchronized(self) {
            supersededBeforeSelect = (self->_targetGeneration != selectionGen);
        }
        if (supersededBeforeSelect) {
            if (completion) {
                NSError *err = [NSError errorWithDomain:@"SideLantern.NetworkRouter"
                                                   code:499
                                               userInfo:@{NSLocalizedDescriptionKey: @"Target selection was superseded."}];
                completion(nil, err);
            }
            return;
        }
        [nextProvider selectTargetIP:targetIPCopy basePort:basePort completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable error) {
            BOOL stale = NO;
            BOOL stillActiveProvider = NO;
            @synchronized(self) {
                if (self->_targetGeneration != selectionGen) {
                    stale = YES;
                    stillActiveProvider = [self->_activeProviderId isEqualToString:resolvedProviderId];
                } else if (error == nil && loopbackAddress.length > 0) {
                    self->_activeProviderId = resolvedProviderId;
                    self->_activeTargetUUID = canonicalHostUUID;
                    self->_activeTargetIP = targetIPCopy;
                }
            }
            if (stale && error == nil && loopbackAddress.length > 0 && !stillActiveProvider) {
                [nextProvider clearTarget];
            }
            if (completion) {
                completion(loopbackAddress, error);
            }
        }];
    };

    // Release every other provider that could hold the shared 127.0.0.1 loopback ports
    // and wait for full socket teardown before binding the next provider.
    if (providersToClear.count == 1) {
        id<SLMeshProvider> prevProvider = providersToClear.firstObject;
        if ([prevProvider respondsToSelector:@selector(clearTargetWithCompletion:)]) {
            [prevProvider clearTargetWithCompletion:proceedSelect];
        } else {
            [prevProvider clearTarget];
            proceedSelect();
        }
    } else if (providersToClear.count > 1) {
        dispatch_group_t clearGroup = dispatch_group_create();
        for (id<SLMeshProvider> other in providersToClear) {
            if ([other respondsToSelector:@selector(clearTargetWithCompletion:)]) {
                dispatch_group_enter(clearGroup);
                [other clearTargetWithCompletion:^{
                    dispatch_group_leave(clearGroup);
                }];
            } else {
                [other clearTarget];
            }
        }
        dispatch_group_notify(clearGroup, dispatch_get_main_queue(), proceedSelect);
    } else {
        proceedSelect();
    }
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
        if (SLProviderIsReady(provider) && [provider isProxiedLoopbackAddress:addressPortString]) {
            return YES;
        }
    }
    return NO;
}

@end
