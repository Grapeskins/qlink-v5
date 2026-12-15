//
//  DiscoveryWorker.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "DiscoveryWorker.h"
#import "Utils.h"
#import "HttpManager.h"
#import "ServerInfoResponse.h"
#import "HttpRequest.h"
#import "DataManager.h"
#if !TARGET_OS_TV
#import "TailscaleManager.h"
#endif

@implementation DiscoveryWorker {
    TemporaryHost* _host;
    NSString* _uniqueId;
}

static const float POLL_RATE = 2.0f; // Poll every 2 seconds

- (id) initWithHost:(TemporaryHost*)host uniqueId:(NSString*)uniqueId {
    self = [super init];
    _host = host;
    _uniqueId = uniqueId;
    return self;
}

- (TemporaryHost*) getHost {
    return _host;
}

- (void)main {
    while (!self.cancelled) {
        [self discoverHost];
        if (!self.cancelled) {
            [NSThread sleepForTimeInterval:POLL_RATE];
        }
    }
}

- (NSArray*) getHostAddressList {
    NSMutableArray *array = [[NSMutableArray alloc] initWithCapacity:3];

    if (_host.localAddress != nil) {
        [array addObject:_host.localAddress];
    }
    if (_host.address != nil) {
        [array addObject:_host.address];
    }
    if (_host.externalAddress != nil) {
        [array addObject:_host.externalAddress];
    }
    if (_host.ipv6Address != nil) {
        [array addObject:_host.ipv6Address];
    }
    
    // Remove duplicate addresses from the list.
    // This is done using an array rather than a set
    // to preserve insertion order of addresses.
    for (int i = 0; i < [array count]; i++) {
        NSString *addr1 = [array objectAtIndex:i];
        
        for (int j = 1; j < [array count]; j++) {
            if (i == j) {
                continue;
            }
            
            NSString *addr2 = [array objectAtIndex:j];
            
            if ([addr1 isEqualToString:addr2]) {
                // Remove the last address
                [array removeObjectAtIndex:j];
                
                // Begin searching again from the start
                i = -1;
                break;
            }
        }
    }
    
    return array;
}

- (void) discoverHost {
    BOOL receivedResponse = NO;
#if !TARGET_OS_TV
    TailscaleManager *tsManager = [self tailscaleManager];
    NSArray *allAddresses = [self getHostAddressList];
    NSMutableArray<NSString *> *lanAddresses = [NSMutableArray array];
    NSMutableArray<NSString *> *wanAddresses = [NSMutableArray array];

    NSMutableSet<NSString *> *knownTailscaleIPs = [NSMutableSet set];
    NSString *persistedTSIP = [tsManager persistedTailscaleIPForHostUUID:_host.uuid];
    if (persistedTSIP.length > 0) {
        [knownTailscaleIPs addObject:persistedTSIP];
    }
    for (TailscalePeer *peer in tsManager.state.peers) {
        if (peer.ip.length > 0) {
            [knownTailscaleIPs addObject:peer.ip];
        }
    }
    BOOL hasActiveProxy = tsManager.enabled && tsManager.activeTargetIP.length > 0;
    BOOL vpnActive = [self isActiveNetworkVPN];

    for (NSString *address in allAddresses) {
        NSString *hostOnly = TailscaleStripPortFromAddress(address);
        if (hostOnly.length > 0 && [knownTailscaleIPs containsObject:hostOnly]) {
            // Skip direct probes to embedded Tailscale peer IPs; they are reached via tsnet.
            continue;
        }
        BOOL isLoopback = TailscaleIsLoopbackAddress(address);
        if (isLoopback) {
            if (hasActiveProxy || [tsManager isProxiedLoopbackAddress:address]) {
                continue;
            }
            [lanAddresses addObject:address];
            continue;
        }
        if ([Utils isLinkLocalIPv4Address:address]) {
            // Never classify 169.254.0.0/16 link-local addresses as LAN candidates.
            continue;
        }
        BOOL isLocalCandidate = (_host.localAddress.length > 0 && [address isEqualToString:_host.localAddress]) ||
                                TailscaleIsPrivateLANAddress(address);
        if (isLocalCandidate) {
            if (vpnActive && ![self isAddressOnLocalEnInterface:address]) {
                // On 5G+VPN (or off-link VPN), private/local addresses are not on-link LAN;
                // route via Tailscale / WAN instead of classifying them as LAN.
                if (!(TailscaleIsCGNATAddress(address) && tsManager.enabled)) {
                    [wanAddresses addObject:address];
                }
            } else {
                [lanAddresses addObject:address];
            }
        } else if (TailscaleIsCGNATAddress(address) && tsManager.enabled) {
            // Unrecognized CGNAT manual/external address while Tailscale is enabled: leave for Tailscale step.
            continue;
        } else {
            [wanAddresses addObject:address];
        }
    }

    Log(LOG_D, @"%@ has %lu LAN and %lu WAN candidate addresses", _host.name, (unsigned long)lanAddresses.count, (unsigned long)wanAddresses.count);

    // 1. Probe LAN addresses first (highest priority, never route LAN traffic over Tailscale).
    BOOL hasTailscale = tsManager.enabled && [tsManager hasTailscaleAssociationForHost:_host];
    int lanAttempts = (_host.state == StateUnknown || hasTailscale) ? 1 : 2;
    for (int i = 0; i < lanAttempts && lanAddresses.count > 0; i++) {
        for (NSString *address in lanAddresses) {
            if (self.cancelled) {
                return;
            }
            ServerInfoResponse *serverInfoResp = [self requestInfoAtAddress:address cert:_host.serverCert];
            receivedResponse = [self checkResponse:serverInfoResp];
            if (receivedResponse) {
                _host.activeAddress = address;
                [serverInfoResp populateHost:_host];
                _host.state = StateOnline;
                if ([tsManager isProxyingHostUUID:_host.uuid] ||
                    (persistedTSIP.length > 0 && tsManager.activeTargetIP.length > 0 &&
                     [tsManager.activeTargetIP isEqualToString:persistedTSIP])) {
                    [tsManager clearTarget];
                }
                [tsManager setHostRoute:TailscaleHostRouteLAN relay:nil forUUID:_host.uuid];
                [self persistHostUpdate];
                Log(LOG_D, @"Received LAN response from %@ via %@", _host.name, address);
                return;
            }
        }
    }

    // 2. If LAN fails and Tailscale is enabled, check Tailscale channel state and peer reachability.
    if (tsManager.enabled) {
        TailscalePhase phase = tsManager.state.phase;
        if (hasTailscale &&
            (phase == TailscalePhaseStarting ||
             phase == TailscalePhaseRecovering ||
             tsManager.isRecovering ||
             tsManager.needsRecovery)) {
            _host.state = StateUnknown;
            return;
        }

        if (phase == TailscalePhaseRunning) {
            TailscalePeer *peer = [tsManager matchingOnlinePeerForHost:_host];
            if (peer != nil && peer.ip.length > 0) {
                BOOL isCurrentTarget = ([tsManager isProxyingHostUUID:_host.uuid] ||
                                        (tsManager.activeTargetIP.length > 0 && [tsManager.activeTargetIP isEqualToString:peer.ip]));
                NSString *mode = peer.connectionMode;
                NSString *relay = peer.relay;
                if (isCurrentTarget &&
                    tsManager.state.connectionMode.length > 0 &&
                    ![tsManager.state.connectionMode isEqualToString:@"idle"]) {
                    mode = tsManager.state.connectionMode;
                    if (tsManager.state.relay.length > 0) {
                        relay = tsManager.state.relay;
                    }
                }
                TailscaleHostRoute tsRoute = [mode isEqualToString:@"direct"]
                    ? TailscaleHostRouteTailscaleDirect
                    : TailscaleHostRouteTailscaleRelay;

                if (isCurrentTarget) {
                    NSString *savedAddress = _host.address;
                    NSString *savedLocal = _host.localAddress;
                    NSString *savedExternal = _host.externalAddress;
                    NSString *savedIPv6 = _host.ipv6Address;
                    NSInteger targetBasePort = tsManager.state.targetBasePort > 0
                        ? tsManager.state.targetBasePort
                        : (peer.basePort > 0 ? peer.basePort : TailscaleDefaultBasePort);
                    NSString *loopbackAddr = targetBasePort != TailscaleDefaultBasePort
                        ? [NSString stringWithFormat:@"127.0.0.1:%ld", (long)targetBasePort]
                        : @"127.0.0.1";
                    ServerInfoResponse *serverInfoResp = [self requestInfoAtAddress:loopbackAddr cert:_host.serverCert];
                    if (self.cancelled) {
                        return;
                    }
                    if ([self checkResponse:serverInfoResp]) {
                        _host.activeAddress = loopbackAddr;
                        [serverInfoResp populateHost:_host];
                        if (savedAddress.length > 0) _host.address = savedAddress;
                        if (savedLocal.length > 0) _host.localAddress = savedLocal;
                        if (savedExternal.length > 0) _host.externalAddress = savedExternal;
                        if (savedIPv6.length > 0) _host.ipv6Address = savedIPv6;
                        _host.activeAddress = loopbackAddr;
                        _host.state = StateOnline;
                        [tsManager bindHostUUID:_host.uuid toPeer:peer];
                        [tsManager setActiveTargetUuid:_host.uuid];
                        [tsManager setHostRoute:tsRoute relay:relay forUUID:_host.uuid];
                        [self persistHostUpdate];
                        return;
                    }
                    // Real 127.0.0.1 probe failed: never fake StateOnline; fall through to WAN/Offline.
                } else {
                    NSDictionary<NSString *, id> *binding = [tsManager persistedBindingForHostUUID:_host.uuid];
                    id portVal = binding[@"basePort"];
                    NSInteger persistedPort = [portVal isKindOfClass:NSNumber.class] ? [(NSNumber *)portVal integerValue] : 0;
                    NSInteger basePort = [peer resolvedBasePortWithFallback:persistedPort];
                    BOOL reachable = [tsManager probeHostIP:peer.ip basePort:basePort timeoutMs:2500 error:nil];
                    if (self.cancelled) {
                        return;
                    }
                    if (reachable) {
                        _host.state = StateOnline;
                        if (_host.activeAddress.length == 0 || TailscaleIsLoopbackAddress(_host.activeAddress)) {
                            _host.activeAddress = peer.ip;
                        }
                        [tsManager bindHostUUID:_host.uuid toPeer:peer];
                        [tsManager setHostRoute:tsRoute relay:relay forUUID:_host.uuid];
                        return;
                    }
                }
            }
        }
    }

    // 3. Try remaining WAN / IPv6 addresses.
    int wanAttempts = (_host.state == StateUnknown || hasTailscale) ? 1 : 2;
    for (int i = 0; i < wanAttempts && wanAddresses.count > 0; i++) {
        for (NSString *address in wanAddresses) {
            if (self.cancelled) {
                return;
            }
            ServerInfoResponse *serverInfoResp = [self requestInfoAtAddress:address cert:_host.serverCert];
            receivedResponse = [self checkResponse:serverInfoResp];
            if (receivedResponse) {
                _host.activeAddress = address;
                [serverInfoResp populateHost:_host];
                _host.state = StateOnline;
                [tsManager setHostRoute:TailscaleHostRouteWAN relay:nil forUUID:_host.uuid];
                [self persistHostUpdate];
                Log(LOG_D, @"Received WAN response from %@ via %@", _host.name, address);
                return;
            }
        }
    }

    // 4. All paths failed.
    _host.state = StateOffline;
    [tsManager clearHostRouteForUUID:_host.uuid];
#else
    NSArray *addresses = [self getHostAddressList];

    Log(LOG_D, @"%@ has %d unique addresses", _host.name, [addresses count]);

    for (int i = 0; i < (_host.state == StateUnknown ? 1 : 2); i++) {
        for (NSString *address in addresses) {
            if (self.cancelled) {
                return;
            }

            ServerInfoResponse* serverInfoResp = [self requestInfoAtAddress:address cert:_host.serverCert];
            receivedResponse = [self checkResponse:serverInfoResp];
            if (receivedResponse) {
                _host.activeAddress = address;
                [serverInfoResp populateHost:_host];
                [self persistHostUpdate];
                break;
            }
        }

        if (receivedResponse) {
            Log(LOG_D, @"Received serverinfo response on try %d", i);
            break;
        }
    }

    _host.state = receivedResponse ? StateOnline : StateOffline;
    if (receivedResponse) {
        Log(LOG_D, @"Received response from: %@\n{\n\t address:%@ \n\t localAddress:%@ \n\t externalAddress:%@ \n\t ipv6Address:%@ \n\t uuid:%@ \n\t mac:%@ \n\t pairState:%d \n\t online:%d \n\t activeAddress:%@ \n}", _host.name, _host.address, _host.localAddress, _host.externalAddress, _host.ipv6Address, _host.uuid, _host.mac, _host.pairState, _host.state, _host.activeAddress);
    }
#endif
}

#if !TARGET_OS_TV
- (TailscaleManager *)tailscaleManager {
    return [TailscaleManager sharedManager];
}

- (BOOL)isActiveNetworkVPN {
    return [Utils isActiveNetworkVPN];
}

- (BOOL)isAddressOnLocalEnInterface:(NSString *)address {
    return [Utils isAddressOnLocalEnInterface:address];
}
#endif

- (void)persistHostUpdate {
    if (self.skipPersistence) {
        return;
    }
    DataManager *dataManager = [[DataManager alloc] init];
    [dataManager updateHost:_host];
}

- (ServerInfoResponse*) requestInfoAtAddress:(NSString*)address cert:(NSData*)cert {
    HttpManager* hMan = [[HttpManager alloc] initWithAddress:address httpsPort:0 serverCert:cert];
    ServerInfoResponse* response = [[ServerInfoResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:response
                                                       withUrlRequest:[hMan newServerInfoRequest:true]
                                       fallbackError:401 fallbackRequest:[hMan newHttpServerInfoRequest]]];
    return response;
}

- (BOOL) checkResponse:(ServerInfoResponse*)response {
    if ([response isStatusOk]) {
        // If the response is from a different host then do not update this host
        if ((_host.uuid == nil || [[response getStringTag:TAG_UNIQUE_ID] isEqualToString:_host.uuid])) {
            return YES;
        } else {
            Log(LOG_I, @"Received response from incorrect host: %@ expected: %@", [response getStringTag:TAG_UNIQUE_ID], _host.uuid);
        }
    }
    return NO;
}

@end
