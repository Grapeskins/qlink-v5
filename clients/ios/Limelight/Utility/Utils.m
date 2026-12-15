//
//  Utils.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "Utils.h"
#import "IdManager.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netdb.h>
#include <string.h>

@implementation Utils

+ (NSString*) deviceName {
#if TARGET_OS_SIMULATOR
    NSString* simulatorName = [NSProcessInfo.processInfo.environment[@"SIMULATOR_DEVICE_NAME"] trim];
    if (simulatorName.length > 0) {
        return simulatorName;
    }
#endif

    UIDevice* device = UIDevice.currentDevice;
    NSString* name = [device.name trim];
    NSString* model = [device.model trim];
    NSString* localizedModel = [device.localizedModel trim];
    // Since iOS 16, devices without the user-assigned-name entitlement return
    // a generic model name. Use the existing local identity to distinguish them.
    NSSet<NSString*>* genericNames = [NSSet setWithObjects:@"iPhone", @"iPad", @"iPod touch", @"Apple TV", @"iOS", nil];
    if (name.length > 0 && ![name isEqualToString:model] &&
        ![name isEqualToString:localizedModel] && ![genericNames containsObject:name]) {
        return name;
    }

    NSString* uniqueId = [IdManager getUniqueId];
    NSString* shortId = [[uniqueId substringToIndex:MIN(6, uniqueId.length)] uppercaseString];
    return [NSString stringWithFormat:@"%@-%@", model.length > 0 ? model : @"iOS", shortId];
}

+ (NSData*) randomBytes:(NSInteger)length {
    char* bytes = malloc(length);
    arc4random_buf(bytes, length);
    NSData* randomData = [NSData dataWithBytes:bytes length:length];
    free(bytes);
    return randomData;
}

+ (NSData*) hexToBytes:(NSString*) hex {
    unsigned long len = [hex length];
    NSMutableData* data = [NSMutableData dataWithCapacity:len / 2];
    char byteChars[3] = {'\0','\0','\0'};
    unsigned long wholeByte;
    
    const char *chars = [hex UTF8String];
    int i = 0;
    while (i < len) {
        byteChars[0] = chars[i++];
        byteChars[1] = chars[i++];
        wholeByte = strtoul(byteChars, NULL, 16);
        [data appendBytes:&wholeByte length:1];
    }
    
    return data;
}

+ (NSString*) bytesToHex:(NSData*)data {
    const unsigned char* bytes = [data bytes];
    NSMutableString *hex = [[NSMutableString alloc] init];
    for (int i = 0; i < [data length]; i++) {
        [hex appendFormat:@"%02X" , bytes[i]];
    }
    return hex;
}

+ (BOOL)isActiveNetworkVPN {
    NSDictionary *dict = CFBridgingRelease(CFNetworkCopySystemProxySettings());
    NSArray *keys = [dict[@"__SCOPED__"] allKeys];
    for (NSString *key in keys) {
        if ([key containsString:@"tap"] ||
            [key containsString:@"tun"] ||
            [key containsString:@"ppp"] ||
            [key containsString:@"ipsec"]) {
            return YES;
        }
    }
    return NO;
}

+ (BOOL)isTailscaleCGNATAddress:(NSString *)addressPort {
    if (addressPort.length == 0) {
        return NO;
    }
    NSString *address = [[self addressPortStringToAddress:addressPort] trim];
    if (address.length == 0) {
        return NO;
    }
    struct in_addr addr;
    if (inet_pton(AF_INET, address.UTF8String, &addr) != 1) {
        return NO;
    }
    uint32_t ip = ntohl(addr.s_addr);
    // 100.64.0.0/10 (RFC 6598 / Tailscale CGNAT)
    return (ip & 0xFFC00000) == 0x64400000;
}

+ (BOOL)isLinkLocalIPv4Address:(NSString *)addressPort {
    if (addressPort.length == 0) {
        return NO;
    }
    NSString *address = [[self addressPortStringToAddress:addressPort] trim];
    if (address.length == 0) {
        return NO;
    }
    struct in_addr addr;
    if (inet_pton(AF_INET, address.UTF8String, &addr) != 1) {
        return NO;
    }
    uint32_t ip = ntohl(addr.s_addr);
    // 169.254.0.0/16 (RFC 3927 link-local / APIPA)
    return (ip & 0xFFFF0000) == 0xA9FE0000;
}

+ (BOOL)isAddressOnLocalEnInterface:(NSString *)addressPort {
    if (addressPort.length == 0) {
        return NO;
    }
    NSString *address = [[self addressPortStringToAddress:addressPort] trim];
    if (address.length == 0) {
        return NO;
    }

    NSString *lower = address.lowercaseString;
    BOOL isMdnsLocal = [lower hasSuffix:@".local"] || [lower hasSuffix:@".local."];

    // Strip IPv6 zone identifier if present (e.g., fe80::1%en0).
    NSString *cleanAddress = address;
    NSRange zoneRange = [cleanAddress rangeOfString:@"%"];
    if (zoneRange.location != NSNotFound) {
        cleanAddress = [cleanAddress substringToIndex:zoneRange.location];
    }

    struct in_addr target4;
    struct in6_addr target6;
    BOOL isIPv4 = !isMdnsLocal && inet_pton(AF_INET, cleanAddress.UTF8String, &target4) == 1;
    BOOL isIPv6 = !isMdnsLocal && !isIPv4 && inet_pton(AF_INET6, cleanAddress.UTF8String, &target6) == 1;

    if (!isMdnsLocal && !isIPv4 && !isIPv6) {
        return NO;
    }

    if (isIPv4) {
        uint32_t ip = ntohl(target4.s_addr);
        // Never treat unspecified, loopback, link-local (169.254.0.0/16), or Tailscale CGNAT (100.64.0.0/10) as local LAN.
        if (ip == 0 || (ip & 0xFF000000) == 0x7F000000 || (ip & 0xFFFF0000) == 0xA9FE0000 || (ip & 0xFFC00000) == 0x64400000) {
            return NO;
        }
    } else if (isIPv6) {
        if (IN6_IS_ADDR_UNSPECIFIED(&target6) || IN6_IS_ADDR_LOOPBACK(&target6)) {
            return NO;
        }
        // Tailscale IPv6 ULA prefix fd7a:115c:a1e0::/48 is always remote.
        if (target6.s6_addr[0] == 0xfd && target6.s6_addr[1] == 0x7a &&
            target6.s6_addr[2] == 0x11 && target6.s6_addr[3] == 0x5c &&
            target6.s6_addr[4] == 0xa1 && target6.s6_addr[5] == 0xe0) {
            return NO;
        }
    }

    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0 || interfaces == NULL) {
        return NO;
    }

    BOOL onLink = NO;
    for (struct ifaddrs *ifa = interfaces; ifa != NULL; ifa = ifa->ifa_next) {
        if (ifa->ifa_name == NULL || ifa->ifa_addr == NULL || ifa->ifa_netmask == NULL) {
            continue;
        }
        if ((ifa->ifa_flags & IFF_UP) == 0 || (ifa->ifa_flags & IFF_LOOPBACK) != 0) {
            continue;
        }
        if (strncmp(ifa->ifa_name, "en", 2) != 0) {
            continue;
        }

        sa_family_t family = ifa->ifa_addr->sa_family;
        if (isMdnsLocal) {
            if (family == AF_INET) {
                uint32_t ifIp = ntohl(((struct sockaddr_in *)ifa->ifa_addr)->sin_addr.s_addr);
                if (ifIp != 0 && (ifIp & 0xFFFF0000) != 0xA9FE0000) {
                    onLink = YES;
                    break;
                }
            } else if (family == AF_INET6) {
                const struct in6_addr *if6 = &((struct sockaddr_in6 *)ifa->ifa_addr)->sin6_addr;
                if (!IN6_IS_ADDR_UNSPECIFIED(if6) && !IN6_IS_ADDR_LOOPBACK(if6) && !IN6_IS_ADDR_LINKLOCAL(if6)) {
                    onLink = YES;
                    break;
                }
            }
        } else if (isIPv4 && family == AF_INET && ifa->ifa_netmask->sa_family == AF_INET) {
            uint32_t ifAddr = ((struct sockaddr_in *)ifa->ifa_addr)->sin_addr.s_addr;
            uint32_t ifMask = ((struct sockaddr_in *)ifa->ifa_netmask)->sin_addr.s_addr;
            if (ifAddr != 0 && ifMask != 0 && (target4.s_addr & ifMask) == (ifAddr & ifMask)) {
                onLink = YES;
                break;
            }
        } else if (isIPv6 && family == AF_INET6 && ifa->ifa_netmask->sa_family == AF_INET6) {
            const struct in6_addr *if6 = &((struct sockaddr_in6 *)ifa->ifa_addr)->sin6_addr;
            const struct in6_addr *mask6 = &((struct sockaddr_in6 *)ifa->ifa_netmask)->sin6_addr;
            if (IN6_IS_ADDR_UNSPECIFIED(if6)) {
                continue;
            }
            BOOL hasMaskBit = NO;
            BOOL prefixMatches = YES;
            for (int i = 0; i < 16; i++) {
                if (mask6->s6_addr[i] != 0) {
                    hasMaskBit = YES;
                }
                if ((target6.s6_addr[i] & mask6->s6_addr[i]) != (if6->s6_addr[i] & mask6->s6_addr[i])) {
                    prefixMatches = NO;
                    break;
                }
            }
            if (hasMaskBit && prefixMatches) {
                onLink = YES;
                break;
            }
        }
    }

    freeifaddrs(interfaces);
    return onLink;
}

#if !TARGET_OS_TV
+ (void) launchUrl:(NSString*)urlString {
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:urlString] options:@{} completionHandler:nil];
}
#endif

+ (void) addHelpOptionToDialog:(UIAlertController*)dialog {
#if !TARGET_OS_TV
    // tvOS doesn't have a browser
    [dialog addAction:[UIAlertAction actionWithTitle:@"Help" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
        [Utils launchUrl:@"https://github.com/moonlight-stream/moonlight-docs/wiki/Troubleshooting"];
    }]];
#endif
}

+ (BOOL) parseAddressPortString:(NSString*)addressPort address:(NSRange*)address port:(NSRange*)port {
    if (![addressPort containsString:@":"]) {
        // If there's no port or IPv6 separator, the whole thing is an address
        *address = NSMakeRange(0, [addressPort length]);
        *port = NSMakeRange(NSNotFound, 0);
        return TRUE;
    }
    
    NSInteger locationOfOpeningBracket = [addressPort rangeOfString:@"["].location;
    NSInteger locationOfClosingBracket = [addressPort rangeOfString:@"]"].location;
    if (locationOfOpeningBracket != NSNotFound || locationOfClosingBracket != NSNotFound) {
        // If we have brackets, it's an IPv6 address
        if (locationOfOpeningBracket == NSNotFound || locationOfClosingBracket == NSNotFound ||
            locationOfClosingBracket < locationOfOpeningBracket) {
            // Invalid address format
            return FALSE;
        }
        
        // Cut at the brackets
        *address = NSMakeRange(locationOfOpeningBracket + 1, locationOfClosingBracket - locationOfOpeningBracket - 1);
    }
    else {
        // It's an IPv4 address, so just cut at the port separator
        *address = NSMakeRange(0, [addressPort rangeOfString:@":"].location);
    }
    
    NSUInteger remainingStringLocation = address->location + address->length;
    NSRange remainingStringRange = NSMakeRange(remainingStringLocation, [addressPort length] - remainingStringLocation);
    NSInteger locationOfPortSeparator = [addressPort rangeOfString:@":" options:0 range:remainingStringRange].location;
    if (locationOfPortSeparator != NSNotFound) {
        *port = NSMakeRange(locationOfPortSeparator + 1, [addressPort length] - locationOfPortSeparator - 1);
    }
    else {
        *port = NSMakeRange(NSNotFound, 0);
    }
    
    return TRUE;
}

+ (NSString*) addressPortStringToAddress:(NSString*)addressPort {
    NSRange addressRange, portRange;
    if (![self parseAddressPortString:addressPort address:&addressRange port:&portRange]) {
        return nil;
    }
    
    return [addressPort substringWithRange:addressRange];
}

+ (unsigned short) addressPortStringToPort:(NSString*)addressPort {
    NSRange addressRange, portRange;
    if (![self parseAddressPortString:addressPort address:&addressRange port:&portRange] || portRange.location == NSNotFound) {
        return 47989;
    }
    
    return [[addressPort substringWithRange:portRange] integerValue];
}

+ (NSString*) addressAndPortToAddressPortString:(NSString*)address port:(unsigned short)port {
    if ([address containsString:@":"]) {
        // IPv6 addresses require escaping
        return [NSString stringWithFormat:@"[%@]:%u", address, port];
    }
    else {
        return [NSString stringWithFormat:@"%@:%u", address, port];
    }
}

@end

@implementation NSString (NSStringWithTrim)

- (NSString *)trim {
    return [self stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

@end
