#import "SLEasyTierState.h"
#include <arpa/inet.h>

NSString *const SLEasyTierErrorDomain = @"SideLantern.EasyTier";
NSString *const SLEasyTierInviteTokenPrefix = @"sl-et://v1/";
NSString *const SLEasyTierDefaultCIDR = @"10.126.126.0/24";
NSInteger const SLEasyTierDefaultBasePort = 47989;

static NSError *SLEasyTierError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:SLEasyTierErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"EasyTier error"}];
}

static NSString *SLEasyTierStringField(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    return [value isKindOfClass:NSString.class] ? (NSString *)value : @"";
}

static BOOL SLEasyTierBoolField(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value boolValue] : NO;
}

static NSInteger SLEasyTierIntField(NSDictionary *dict, NSString *key, NSInteger fallback) {
    id value = dict[key];
    return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value integerValue] : fallback;
}

static BOOL SLEasyTierIsValidBasePort(NSInteger port) {
    return port >= 1029 && port <= 65514;
}

static NSString *SLEasyTierNormalizeDirectIpFamily(NSString * _Nullable raw) {
    NSString *lower = [[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString] ?: @"";
    if ([lower isEqualToString:@"ipv4"] || [lower isEqualToString:@"ipv6"]) {
        return lower;
    }
    return @"";
}

static NSString *SLEasyTierNormalizeConnectionMode(NSString * _Nullable raw) {
    NSString *lower = [[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString] ?: @"";
    if ([lower isEqualToString:@"direct"] || [lower isEqualToString:@"relay"] || [lower isEqualToString:@"idle"]) {
        return lower;
    }
    return @"idle";
}

static SLEasyTierPhase SLEasyTierPhaseFromString(NSString *phase) {
    NSString *lower = phase.lowercaseString;
    if ([lower isEqualToString:@"starting"]) return SLEasyTierPhaseStarting;
    if ([lower isEqualToString:@"reconnecting"]) return SLEasyTierPhaseReconnecting;
    if ([lower isEqualToString:@"running"]) return SLEasyTierPhaseRunning;
    if ([lower isEqualToString:@"error"]) return SLEasyTierPhaseError;
    return SLEasyTierPhaseStopped;
}

static BOOL SLEasyTierHasControlCharacters(NSString *value) {
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar c = [value characterAtIndex:i];
        if (c <= 0x1F || c == 0x7F) {
            return YES;
        }
    }
    return NO;
}

static NSString * _Nullable SLEasyTierValidateNetworkField(id rawValue,
                                                           NSString *label,
                                                           NSUInteger maxLen,
                                                           NSError * _Nullable * _Nullable error) {
    if (![rawValue isKindOfClass:NSString.class]) {
        if (error) {
            *error = SLEasyTierError(400, [NSString stringWithFormat:@"Missing or invalid %@.", label]);
        }
        return nil;
    }
    NSString *trimmed = [(NSString *)rawValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || trimmed.length > maxLen) {
        if (error) {
            *error = SLEasyTierError(400, [NSString stringWithFormat:@"%@ length must be 1–%lu characters.", label, (unsigned long)maxLen]);
        }
        return nil;
    }
    if (SLEasyTierHasControlCharacters(trimmed)) {
        if (error) {
            *error = SLEasyTierError(400, [NSString stringWithFormat:@"%@ contains invalid control characters.", label]);
        }
        return nil;
    }
    return trimmed;
}

static BOOL SLEasyTierIsValidHostnameString(NSString *host) {
    if (host.length == 0 || host.length > 253) {
        return NO;
    }
    struct in_addr ipv4;
    if (inet_pton(AF_INET, host.UTF8String, &ipv4) == 1) {
        return YES;
    }
    // Reject IPv6 without brackets or malformed host characters
    if ([host containsString:@":"] || [host containsString:@"["] || [host containsString:@"]"] ||
        [host containsString:@"/"] || [host containsString:@"@"] || [host containsString:@"?"] ||
        [host containsString:@"#"]) {
        return NO;
    }
    for (NSUInteger i = 0; i < host.length; i++) {
        unichar c = [host characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') ||
                  (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') ||
                  c == '-' || c == '.' || c == '_';
        if (!ok) {
            return NO;
        }
    }
    if ([host hasPrefix:@"."] || [host hasSuffix:@"."] || [host containsString:@".."]) {
        return NO;
    }
    return YES;
}

NSString *SLEasyTierFormatHostname(NSString * _Nullable deviceName) {
    static NSString *const kSuffix = @"-sl-ios";
    static const NSUInteger kMaxTotalLength = 63;
    const NSUInteger maxPrefixLength = kMaxTotalLength - kSuffix.length;

    NSString *raw = [deviceName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    if ([raw.lowercaseString hasSuffix:@".local"]) {
        raw = [raw substringToIndex:raw.length - 6];
    }

    NSMutableString *clean = [NSMutableString string];
    BOOL lastWasHyphen = NO;
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if (c >= 'A' && c <= 'Z') {
            c = (unichar)(c - 'A' + 'a');
        }
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            [clean appendFormat:@"%c", (char)c];
            lastWasHyphen = NO;
        } else if (clean.length > 0 && !lastWasHyphen) {
            [clean appendString:@"-"];
            lastWasHyphen = YES;
        }
    }

    NSCharacterSet *hyphens = [NSCharacterSet characterSetWithCharactersInString:@"-"];
    NSString *prefix = [clean stringByTrimmingCharactersInSet:hyphens];
    if (prefix.length > maxPrefixLength) {
        prefix = [[prefix substringToIndex:maxPrefixLength] stringByTrimmingCharactersInSet:hyphens];
    }
    if (prefix.length == 0) {
        prefix = @"sidelantern";
    }
    return [prefix stringByAppendingString:kSuffix];
}

NSString * _Nullable SLEasyTierValidatePeerURL(NSString * _Nullable rawURL,
                                               NSError * _Nullable * _Nullable error) {
    if (![rawURL isKindOfClass:NSString.class]) {
        if (error) {
            *error = SLEasyTierError(400, @"Peer URL must be a tcp:// or udp:// string.");
        }
        return nil;
    }
    NSString *trimmed = [rawURL stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        if (error) {
            *error = SLEasyTierError(400, @"Peer URL cannot be empty.");
        }
        return nil;
    }
    if (SLEasyTierHasControlCharacters(trimmed)) {
        if (error) {
            *error = SLEasyTierError(400, @"Peer URL contains invalid control characters.");
        }
        return nil;
    }

    NSRange schemeSep = [trimmed rangeOfString:@"://"];
    if (schemeSep.location == NSNotFound || schemeSep.location == 0) {
        if (error) {
            *error = SLEasyTierError(400, [NSString stringWithFormat:@"Invalid peer URL '%@'. Expected tcp://host:port or udp://host:port.", trimmed]);
        }
        return nil;
    }
    NSString *scheme = [[trimmed substringToIndex:schemeSep.location] lowercaseString];
    if (![scheme isEqualToString:@"tcp"] && ![scheme isEqualToString:@"udp"]) {
        if (error) {
            *error = SLEasyTierError(400, [NSString stringWithFormat:@"Unsupported protocol '%@://'. Only tcp:// and udp:// are supported.", scheme]);
        }
        return nil;
    }

    NSString *authority = [trimmed substringFromIndex:NSMaxRange(schemeSep)];
    if (authority.length == 0 ||
        [authority containsString:@"/"] ||
        [authority containsString:@"?"] ||
        [authority containsString:@"#"] ||
        [authority containsString:@"@"] ||
        [authority rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) {
        if (error) {
            *error = SLEasyTierError(400, [NSString stringWithFormat:@"Invalid peer URL '%@'. Expected tcp://host:port or tcp://[ipv6]:port.", trimmed]);
        }
        return nil;
    }

    NSString *host = nil;
    NSString *portStr = nil;
    if ([authority hasPrefix:@"["]) {
        NSRange closeBracket = [authority rangeOfString:@"]"];
        if (closeBracket.location == NSNotFound || closeBracket.location <= 1) {
            if (error) {
                *error = SLEasyTierError(400, [NSString stringWithFormat:@"Invalid IPv6 peer URL '%@'.", trimmed]);
            }
            return nil;
        }
        host = [authority substringWithRange:NSMakeRange(1, closeBracket.location - 1)];
        struct in6_addr addr6;
        if (inet_pton(AF_INET6, host.UTF8String, &addr6) != 1) {
            if (error) {
                *error = SLEasyTierError(400, [NSString stringWithFormat:@"Invalid IPv6 address in '%@'.", trimmed]);
            }
            return nil;
        }
        NSString *remainder = [authority substringFromIndex:NSMaxRange(closeBracket)];
        if (![remainder hasPrefix:@":"]) {
            if (error) {
                *error = SLEasyTierError(400, [NSString stringWithFormat:@"Peer URL '%@' is missing a valid port.", trimmed]);
            }
            return nil;
        }
        portStr = [remainder substringFromIndex:1];
    } else {
        NSRange colon = [authority rangeOfString:@":"];
        if (colon.location == NSNotFound) {
            if (error) {
                *error = SLEasyTierError(400, [NSString stringWithFormat:@"Peer URL '%@' is missing a valid port.", trimmed]);
            }
            return nil;
        }
        // Reject multiple colons (e.g. unbracketed IPv6)
        if ([authority rangeOfString:@":" options:0 range:NSMakeRange(NSMaxRange(colon), authority.length - NSMaxRange(colon))].location != NSNotFound) {
            if (error) {
                *error = SLEasyTierError(400, [NSString stringWithFormat:@"IPv6 peer URLs must enclose the address in brackets: '%@'.", trimmed]);
            }
            return nil;
        }
        host = [authority substringToIndex:colon.location];
        portStr = [authority substringFromIndex:NSMaxRange(colon)];
        if (!SLEasyTierIsValidHostnameString(host)) {
            if (error) {
                *error = SLEasyTierError(400, [NSString stringWithFormat:@"Invalid host in peer URL '%@'.", trimmed]);
            }
            return nil;
        }
    }

    if (portStr.length == 0 || portStr.length > 5) {
        if (error) {
            *error = SLEasyTierError(400, [NSString stringWithFormat:@"Peer URL '%@' has an invalid port.", trimmed]);
        }
        return nil;
    }
    for (NSUInteger i = 0; i < portStr.length; i++) {
        unichar c = [portStr characterAtIndex:i];
        if (c < '0' || c > '9') {
            if (error) {
                *error = SLEasyTierError(400, [NSString stringWithFormat:@"Peer URL '%@' has a non-numeric port.", trimmed]);
            }
            return nil;
        }
    }
    NSInteger portNum = portStr.integerValue;
    if (portNum < 1 || portNum > 65535) {
        if (error) {
            *error = SLEasyTierError(400, [NSString stringWithFormat:@"Peer URL '%@' port must be between 1 and 65535.", trimmed]);
        }
        return nil;
    }
    return trimmed;
}

NSArray<NSString *> * _Nullable SLEasyTierNormalizeCustomPeers(NSArray<NSString *> * _Nullable rawPeers,
                                                               NSError * _Nullable * _Nullable error) {
    if (rawPeers == nil) {
        return @[];
    }
    if (![rawPeers isKindOfClass:NSArray.class]) {
        if (error) {
            *error = SLEasyTierError(400, @"Peer list must be an array of URLs.");
        }
        return nil;
    }
    NSMutableOrderedSet<NSString *> *seen = [NSMutableOrderedSet orderedSet];
    for (id item in rawPeers) {
        if (![item isKindOfClass:NSString.class]) {
            if (error) {
                *error = SLEasyTierError(400, @"Peer entry must be a string.");
            }
            return nil;
        }
        NSString *trimmed = [(NSString *)item stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length == 0) {
            continue;
        }
        NSString *validated = SLEasyTierValidatePeerURL(trimmed, error);
        if (validated == nil) {
            return nil;
        }
        [seen addObject:validated];
    }
    return [seen.array copy];
}

NSArray<NSString *> * _Nullable SLEasyTierParsePeersText(NSString * _Nullable text,
                                                         NSError * _Nullable * _Nullable error) {
    if (text.length == 0) {
        return @[];
    }
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@"\r\n,"];
    NSArray<NSString *> *parts = [text componentsSeparatedByCharactersInSet:separators];
    return SLEasyTierNormalizeCustomPeers(parts, error);
}

static NSString *SLEasyTierBase64URLEncode(NSData *data) {
    NSString *base64 = [data base64EncodedStringWithOptions:0];
    NSMutableString *urlSafe = [base64 mutableCopy];
    [urlSafe replaceOccurrencesOfString:@"+" withString:@"-" options:0 range:NSMakeRange(0, urlSafe.length)];
    [urlSafe replaceOccurrencesOfString:@"/" withString:@"_" options:0 range:NSMakeRange(0, urlSafe.length)];
    [urlSafe replaceOccurrencesOfString:@"=" withString:@"" options:0 range:NSMakeRange(0, urlSafe.length)];
    return [urlSafe copy];
}

static NSData * _Nullable SLEasyTierBase64URLDecode(NSString *encoded) {
    if (encoded.length == 0) {
        return nil;
    }
    for (NSUInteger i = 0; i < encoded.length; i++) {
        unichar c = [encoded characterAtIndex:i];
        BOOL ok = (c >= 'A' && c <= 'Z') ||
                  (c >= 'a' && c <= 'z') ||
                  (c >= '0' && c <= '9') ||
                  c == '-' || c == '_';
        if (!ok) {
            return nil;
        }
    }
    NSMutableString *standard = [encoded mutableCopy];
    [standard replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, standard.length)];
    [standard replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, standard.length)];
    NSUInteger remainder = standard.length % 4;
    if (remainder == 1) {
        return nil;
    }
    if (remainder > 0) {
        NSUInteger pad = 4 - remainder;
        for (NSUInteger i = 0; i < pad; i++) {
            [standard appendString:@"="];
        }
    }
    return [[NSData alloc] initWithBase64EncodedString:standard options:0];
}

NSString * _Nullable SLEasyTierEncodeInviteToken(SLEasyTierInvitePayload *payload,
                                                 NSError * _Nullable * _Nullable error) {
    if (payload == nil) {
        if (error) {
            *error = SLEasyTierError(400, @"Invite payload is nil.");
        }
        return nil;
    }
    NSString *networkName = SLEasyTierValidateNetworkField(payload.networkName, @"networkName", 64, error);
    if (networkName == nil) {
        return nil;
    }
    NSString *networkSecret = SLEasyTierValidateNetworkField(payload.networkSecret, @"networkSecret", 128, error);
    if (networkSecret == nil) {
        return nil;
    }
    NSArray<NSString *> *peers = SLEasyTierNormalizeCustomPeers(payload.peers, error);
    if (peers == nil) {
        return nil;
    }
    if (peers.count == 0) {
        if (error) {
            *error = SLEasyTierError(400, @"At least one EasyTier node address is required to generate an invite token.");
        }
        return nil;
    }

    NSDictionary<NSString *, id> *dict = @{
        @"v": @1,
        @"n": networkName,
        @"s": networkSecret,
        @"p": peers,
    };
    NSJSONWritingOptions opts = 0;
    if (@available(iOS 13.0, macOS 10.15, tvOS 13.0, *)) {
        opts = NSJSONWritingWithoutEscapingSlashes | NSJSONWritingSortedKeys;
    }
    NSError *jsonError = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict options:opts error:&jsonError];
    if (jsonData.length == 0 || jsonError != nil) {
        if (error) {
            *error = jsonError ?: SLEasyTierError(500, @"Failed to serialize invite token.");
        }
        return nil;
    }
    return [SLEasyTierInviteTokenPrefix stringByAppendingString:SLEasyTierBase64URLEncode(jsonData)];
}

SLEasyTierInvitePayload * _Nullable SLEasyTierDecodeInviteToken(NSString * _Nullable rawToken,
                                                                NSError * _Nullable * _Nullable error) {
    if (![rawToken isKindOfClass:NSString.class]) {
        if (error) {
            *error = SLEasyTierError(400, @"Invite token must be a string starting with sl-et://v1/.");
        }
        return nil;
    }
    NSString *trimmed = [rawToken stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        if (error) {
            *error = SLEasyTierError(400, @"Invite token is empty.");
        }
        return nil;
    }
    if (![trimmed hasPrefix:SLEasyTierInviteTokenPrefix]) {
        if (error) {
            *error = SLEasyTierError(400, @"Invite token must start with sl-et://v1/.");
        }
        return nil;
    }
    NSString *body = [trimmed substringFromIndex:SLEasyTierInviteTokenPrefix.length];
    NSData *jsonData = SLEasyTierBase64URLDecode(body);
    if (jsonData.length == 0) {
        if (error) {
            *error = SLEasyTierError(400, @"Invite token content is corrupted or invalid Base64url.");
        }
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        if (error) {
            *error = SLEasyTierError(400, @"Invite token payload must be a JSON object.");
        }
        return nil;
    }
    NSDictionary *dict = (NSDictionary *)parsed;
    id rawVersion = dict[@"v"];
    if (rawVersion != nil) {
        BOOL isBoolean = [rawVersion isKindOfClass:NSNumber.class] &&
                         CFGetTypeID((__bridge CFTypeRef)rawVersion) == CFBooleanGetTypeID();
        if (isBoolean || ![rawVersion isKindOfClass:NSNumber.class] || [(NSNumber *)rawVersion integerValue] != 1) {
            if (error) {
                *error = SLEasyTierError(400, @"Unsupported invite token version.");
            }
            return nil;
        }
    }

    NSString *networkName = SLEasyTierValidateNetworkField(dict[@"n"], @"networkName", 64, error);
    if (networkName == nil) {
        return nil;
    }
    NSString *networkSecret = SLEasyTierValidateNetworkField(dict[@"s"], @"networkSecret", 128, error);
    if (networkSecret == nil) {
        return nil;
    }
    id rawPeers = dict[@"p"];
    if (![rawPeers isKindOfClass:NSArray.class]) {
        if (error) {
            *error = SLEasyTierError(400, @"Invite token must include a node list.");
        }
        return nil;
    }
    NSArray<NSString *> *peers = SLEasyTierNormalizeCustomPeers((NSArray *)rawPeers, error);
    if (peers == nil) {
        return nil;
    }
    if (peers.count == 0) {
        if (error) {
            *error = SLEasyTierError(400, @"Invite token does not include any EasyTier node addresses.");
        }
        return nil;
    }
    return [[SLEasyTierInvitePayload alloc] initWithNetworkName:networkName
                                                  networkSecret:networkSecret
                                                          peers:peers];
}

BOOL SLEasyTierAddressMatchesCIDR(NSString * _Nullable addressPortString,
                                  NSString * _Nullable cidrString) {
    NSString *host = SLStripPortFromAddress(addressPortString);
    if (host.length == 0 || cidrString.length == 0) {
        return NO;
    }
    NSArray<NSString *> *parts = [cidrString componentsSeparatedByString:@"/"];
    if (parts.count != 2) {
        return NO;
    }
    NSString *netStr = [parts[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *prefixStr = [parts[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (netStr.length == 0 || prefixStr.length == 0) {
        return NO;
    }
    for (NSUInteger i = 0; i < prefixStr.length; i++) {
        unichar c = [prefixStr characterAtIndex:i];
        if (c < '0' || c > '9') {
            return NO;
        }
    }
    NSInteger prefixLen = prefixStr.integerValue;
    if (prefixLen < 0 || prefixLen > 32) {
        return NO;
    }
    struct in_addr ipAddr;
    struct in_addr netAddr;
    if (inet_pton(AF_INET, host.UTF8String, &ipAddr) != 1 ||
        inet_pton(AF_INET, netStr.UTF8String, &netAddr) != 1) {
        return NO;
    }
    uint32_t mask = (prefixLen == 0) ? 0u : (0xFFFFFFFFu << (32 - prefixLen));
    uint32_t ipHost = ntohl(ipAddr.s_addr);
    uint32_t netHost = ntohl(netAddr.s_addr);
    return (ipHost & mask) == (netHost & mask);
}

@implementation SLEasyTierInvitePayload

- (instancetype)initWithNetworkName:(NSString *)networkName
                      networkSecret:(NSString *)networkSecret
                              peers:(NSArray<NSString *> *)peers {
    if ((self = [super init])) {
        _networkName = [networkName copy] ?: @"";
        _networkSecret = [networkSecret copy] ?: @"";
        _peers = [peers copy] ?: @[];
    }
    return self;
}

@end

@implementation SLEasyTierPeer

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                      basePort:(NSInteger)basePort
         hasDiscoveredBasePort:(BOOL)hasDiscoveredBasePort
                      uniqueId:(nullable NSString *)uniqueId
                connectionMode:(nullable NSString *)connectionMode
                directIpFamily:(nullable NSString *)directIpFamily
                         relay:(nullable NSString *)relay
                         rttMs:(NSInteger)rttMs {
    if ((self = [super init])) {
        _peerID = [peerID copy] ?: @"";
        _hostname = [hostname copy] ?: @"";
        _ip = [ip copy] ?: @"";
        _os = [os copy] ?: @"";
        _online = online;
        _isSideLantern = isSideLantern;
        BOOL validPort = SLEasyTierIsValidBasePort(basePort);
        _basePort = validPort ? basePort : SLEasyTierDefaultBasePort;
        _hasDiscoveredBasePort = hasDiscoveredBasePort && validPort;
        _uniqueId = [uniqueId copy] ?: @"";
        _connectionMode = SLEasyTierNormalizeConnectionMode(connectionMode);
        _directIpFamily = SLEasyTierNormalizeDirectIpFamily(directIpFamily);
        _relay = [relay copy] ?: @"";
        _rttMs = MAX(0, rttMs);
    }
    return self;
}

- (NSInteger)resolvedBasePortWithFallback:(NSInteger)fallbackPort {
    if (_hasDiscoveredBasePort) {
        return _basePort;
    }
    if (SLEasyTierIsValidBasePort(fallbackPort)) {
        return fallbackPort;
    }
    return SLEasyTierDefaultBasePort;
}

- (NSString *)displayName {
    if (_hostname.length > 0) {
        return _hostname;
    }
    return _ip.length > 0 ? _ip : _peerID;
}

@end

@implementation SLEasyTierState

- (instancetype)initWithPhase:(SLEasyTierPhase)phase
                  phaseString:(NSString *)phaseString
           signalingConnected:(BOOL)signalingConnected
                           ip:(NSString *)ip
                         cidr:(NSString *)cidr
                     hostname:(NSString *)hostname
               connectionMode:(NSString *)connectionMode
               directIpFamily:(NSString *)directIpFamily
                        relay:(NSString *)relay
                     targetIP:(NSString *)targetIP
               targetBasePort:(NSInteger)targetBasePort
                        error:(nullable NSString *)error
                        peers:(NSArray<SLEasyTierPeer *> *)peers {
    if ((self = [super init])) {
        // Strict real signaling gate: never emit Running unless signalingConnected && ip.length > 0.
        NSString *safeIP = [ip copy] ?: @"";
        BOOL actuallyConnected = (phase == SLEasyTierPhaseRunning && signalingConnected && safeIP.length > 0);
        if (phase == SLEasyTierPhaseRunning && !actuallyConnected) {
            _phase = SLEasyTierPhaseStarting;
            _phaseString = @"starting";
        } else {
            _phase = phase;
            _phaseString = [phaseString copy] ?: @"stopped";
        }
        _signalingConnected = signalingConnected && safeIP.length > 0;
        _ip = safeIP;
        _cidr = [cidr copy] ?: @"";
        _hostname = [hostname copy] ?: @"";
        _connectionMode = actuallyConnected ? SLEasyTierNormalizeConnectionMode(connectionMode) : @"idle";
        _directIpFamily = actuallyConnected ? SLEasyTierNormalizeDirectIpFamily(directIpFamily) : @"";
        _relay = actuallyConnected ? ([relay copy] ?: @"") : @"";
        _targetIP = [targetIP copy] ?: @"";
        _targetBasePort = SLEasyTierIsValidBasePort(targetBasePort) ? targetBasePort : 0;
        _error = error.length > 0 ? [error copy] : nil;
        _peers = [peers copy] ?: @[];
    }
    return self;
}

- (BOOL)isConnected {
    return _phase == SLEasyTierPhaseRunning && _signalingConnected && _ip.length > 0;
}

+ (instancetype)stoppedState {
    return [[self alloc] initWithPhase:SLEasyTierPhaseStopped
                           phaseString:@"stopped"
                    signalingConnected:NO
                                    ip:@""
                                  cidr:@""
                              hostname:@""
                        connectionMode:@"idle"
                        directIpFamily:@""
                                 relay:@""
                              targetIP:@""
                        targetBasePort:0
                                 error:nil
                                 peers:@[]];
}

+ (instancetype)errorStateWithMessage:(NSString *)message {
    return [[self alloc] initWithPhase:SLEasyTierPhaseError
                           phaseString:@"error"
                    signalingConnected:NO
                                    ip:@""
                                  cidr:@""
                              hostname:@""
                        connectionMode:@"idle"
                        directIpFamily:@""
                                 relay:@""
                              targetIP:@""
                        targetBasePort:0
                                 error:message
                                 peers:@[]];
}

+ (instancetype)stateFromJSONString:(nullable NSString *)jsonString {
    if (jsonString.length == 0) {
        return [self stoppedState];
    }
    NSData *data = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length == 0) {
        return [self stoppedState];
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        return [self stoppedState];
    }
    NSDictionary *dict = (NSDictionary *)parsed;
    NSString *phaseStr = SLEasyTierStringField(dict, @"phase");
    if (phaseStr.length == 0) {
        phaseStr = @"stopped";
    }
    SLEasyTierPhase phase = SLEasyTierPhaseFromString(phaseStr);
    BOOL signalingConnected = SLEasyTierBoolField(dict, @"signalingConnected");
    NSString *ip = SLEasyTierStringField(dict, @"ip");
    NSString *cidr = SLEasyTierStringField(dict, @"cidr");
    NSString *hostname = SLEasyTierStringField(dict, @"hostname");
    NSString *connectionMode = SLEasyTierStringField(dict, @"connectionMode");
    NSString *directIpFamily = SLEasyTierStringField(dict, @"directIpFamily");
    NSString *relay = SLEasyTierStringField(dict, @"relay");
    NSString *targetIP = SLEasyTierStringField(dict, @"targetIp");
    if (targetIP.length == 0) {
        targetIP = SLEasyTierStringField(dict, @"targetIP");
    }
    NSInteger targetBasePort = SLEasyTierIntField(dict, @"targetBasePort", 0);
    NSString *rawError = SLEasyTierStringField(dict, @"error");
    NSString *errorMessage = rawError.length > 0 ? rawError : nil;

    NSMutableArray<SLEasyTierPeer *> *peers = [NSMutableArray array];
    id rawPeers = dict[@"peers"];
    if ([rawPeers isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)rawPeers) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *peerDict = (NSDictionary *)item;
            NSString *peerIP = SLEasyTierStringField(peerDict, @"ip");
            NSString *peerHost = SLEasyTierStringField(peerDict, @"hostname");
            if (peerIP.length == 0 && peerHost.length == 0) continue;

            BOOL isSideLantern = SLEasyTierBoolField(peerDict, @"isSideLantern");
            NSString *lowerHost = peerHost.lowercaseString;
            if (!isSideLantern && ([lowerHost hasSuffix:@"-sl-server"] || [lowerHost hasSuffix:@"-sl-desktop"])) {
                isSideLantern = YES;
            }
            NSInteger rawPort = SLEasyTierIntField(peerDict, @"basePort", SLEasyTierDefaultBasePort);
            BOOL hasDiscovered = SLEasyTierBoolField(peerDict, @"hasDiscoveredBasePort");
            if (!hasDiscovered && peerDict[@"hasDiscoveredBasePort"] == nil &&
                [peerDict[@"basePort"] isKindOfClass:NSNumber.class] &&
                SLEasyTierIsValidBasePort(rawPort)) {
                hasDiscovered = YES;
            }
            SLEasyTierPeer *peer = [[SLEasyTierPeer alloc] initWithPeerID:SLEasyTierStringField(peerDict, @"id")
                                                                 hostname:peerHost
                                                                       ip:peerIP
                                                                       os:SLEasyTierStringField(peerDict, @"os")
                                                                   online:SLEasyTierBoolField(peerDict, @"online")
                                                            isSideLantern:isSideLantern
                                                                 basePort:rawPort
                                                    hasDiscoveredBasePort:hasDiscovered
                                                                 uniqueId:SLEasyTierStringField(peerDict, @"uniqueId")
                                                           connectionMode:SLEasyTierStringField(peerDict, @"connectionMode")
                                                           directIpFamily:SLEasyTierStringField(peerDict, @"directIpFamily")
                                                                    relay:SLEasyTierStringField(peerDict, @"relay")
                                                                    rttMs:SLEasyTierIntField(peerDict, @"rttMs", 0)];
            [peers addObject:peer];
        }
    }

    [peers sortUsingComparator:^NSComparisonResult(SLEasyTierPeer *a, SLEasyTierPeer *b) {
        if (a.isSideLantern != b.isSideLantern) {
            return a.isSideLantern ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.online != b.online) {
            return a.online ? NSOrderedAscending : NSOrderedDescending;
        }
        NSComparisonResult nameCmp = [a.displayName localizedCaseInsensitiveCompare:b.displayName];
        if (nameCmp != NSOrderedSame) {
            return nameCmp;
        }
        return [a.peerID compare:b.peerID];
    }];

    return [[self alloc] initWithPhase:phase
                           phaseString:phaseStr
                    signalingConnected:signalingConnected
                                    ip:ip
                                  cidr:cidr
                              hostname:hostname
                        connectionMode:connectionMode
                        directIpFamily:directIpFamily
                                 relay:relay
                              targetIP:targetIP
                        targetBasePort:targetBasePort
                                 error:errorMessage
                                 peers:peers];
}

- (instancetype)stateWithPhase:(SLEasyTierPhase)phase
                   phaseString:(NSString *)phaseString
                         error:(nullable NSString *)error {
    return [[SLEasyTierState alloc] initWithPhase:phase
                                      phaseString:phaseString
                               signalingConnected:phase == SLEasyTierPhaseRunning ? self.signalingConnected : NO
                                               ip:self.ip
                                             cidr:self.cidr
                                         hostname:self.hostname
                                   connectionMode:self.connectionMode
                                   directIpFamily:self.directIpFamily
                                            relay:self.relay
                                         targetIP:self.targetIP
                                   targetBasePort:self.targetBasePort
                                            error:error
                                            peers:self.peers];
}

@end
