#import "SLClipboardProtocol.h"
#import <CommonCrypto/CommonDigest.h>
#import <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <string.h>

const NSUInteger SLClipboardMaxTextBytes = 1048576;
const NSUInteger SLClipboardMaxRequestBodyBytes = 1572864;
NSString * const SLClipboardEndpointPath = @"/sidelantern/v1/clipboard";
NSString * const SLClipboardSyncEnabledDefaultsKey = @"SLClipboardSyncEnabled";

static const NSUInteger SLClipboardMaxResponseBodyBytes = 8 * 1024 * 1024;

static BOOL SLClipboardIsBoolean(id _Nullable value) {
    return [value isKindOfClass:NSNumber.class] &&
           CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static NSNumber * _Nullable SLClipboardUnsigned64(id _Nullable value) {
    if (![value isKindOfClass:NSNumber.class] || SLClipboardIsBoolean(value)) {
        return nil;
    }
    NSNumber *number = (NSNumber *)value;
    const char *objCType = number.objCType;
    if (objCType != NULL && (objCType[0] == 'f' || objCType[0] == 'd')) {
        double d = number.doubleValue;
        if (!isfinite(d) || d < 0 || floor(d) != d) {
            return nil;
        }
    } else if (number.longLongValue < 0 && strcmp(objCType ?: "", @encode(unsigned long long)) != 0) {
        return nil;
    }
    return number;
}

static BOOL SLClipboardParseUint64String(NSString * _Nullable text, uint64_t *valueOut) {
    if (![text isKindOfClass:NSString.class] || text.length == 0 || text.length > 20) {
        return NO;
    }
    NSCharacterSet *nonDigits = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    if ([text rangeOfCharacterFromSet:nonDigits].location != NSNotFound) {
        return NO;
    }
    unsigned long long parsed = 0;
    const char *utf8 = text.UTF8String;
    if (utf8 == NULL) {
        return NO;
    }
    for (const char *p = utf8; *p != '\0'; p++) {
        unsigned long long digit = (unsigned long long)(*p - '0');
        if (parsed > (UINT64_MAX - digit) / 10ULL) {
            return NO;
        }
        parsed = parsed * 10ULL + digit;
    }
    if (valueOut != NULL) {
        *valueOut = parsed;
    }
    return YES;
}

static NSDictionary * _Nullable SLClipboardParseJSONDictionary(NSData * _Nullable data) {
    if (data.length == 0 || data.length > SLClipboardMaxResponseBodyBytes) {
        return nil;
    }
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [json isKindOfClass:NSDictionary.class] ? (NSDictionary *)json : nil;
}

static NSString *SLClipboardFallbackErrorCode(NSInteger statusCode) {
    switch (statusCode) {
        case 400: return @"invalid_payload";
        case 401: return @"device_not_paired";
        case 403: return @"clipboard_disabled";
        case 404: return @"not_supported";
        case 409: return @"no_active_stream";
        case 413: return @"payload_too_large";
        case 415: return @"unsupported_media_type";
        case 503: return @"clipboard_unavailable";
        default: return @"request_failed";
    }
}

NSString *SLClipboardSHA256HexForData(NSData * _Nullable data) {
    if (data == nil) {
        return @"";
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    NSUInteger remaining = data.length;
    NSUInteger offset = 0;
    while (remaining > 0) {
        CC_LONG chunk = (CC_LONG)MIN(remaining, (NSUInteger)UINT32_MAX);
        CC_SHA256_Update(&ctx, bytes + offset, chunk);
        offset += chunk;
        remaining -= chunk;
    }
    CC_SHA256_Final(digest, &ctx);

    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    static const char kHexChars[] = "0123456789abcdef";
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        hex[i * 2] = kHexChars[(digest[i] >> 4) & 0x0F];
        hex[i * 2 + 1] = kHexChars[digest[i] & 0x0F];
    }
    hex[CC_SHA256_DIGEST_LENGTH * 2] = '\0';
    return [NSString stringWithUTF8String:hex];
}

NSString *SLClipboardSHA256HexForString(NSString * _Nullable text) {
    if (![text isKindOfClass:NSString.class] || text.length == 0) {
        return @"";
    }
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (utf8 == nil || utf8.length == 0) {
        return @"";
    }
    return SLClipboardSHA256HexForData(utf8);
}

NSURL * _Nullable SLClipboardURL(NSURL *baseURL, uint64_t sinceRevision, BOOL metaOnly) {
    if (baseURL == nil || ![baseURL.scheme.lowercaseString isEqualToString:@"https"] || baseURL.host.length == 0) {
        return nil;
    }
    NSURLComponents *components = [NSURLComponents componentsWithURL:baseURL resolvingAgainstBaseURL:NO];
    if (components == nil) {
        return nil;
    }
    components.path = SLClipboardEndpointPath;
    components.query = nil;
    components.fragment = nil;
    components.user = nil;
    components.password = nil;

    NSMutableArray<NSURLQueryItem *> *queryItems = [NSMutableArray array];
    if (sinceRevision > 0) {
        NSString *revString = [NSString stringWithFormat:@"%llu", (unsigned long long)sinceRevision];
        [queryItems addObject:[NSURLQueryItem queryItemWithName:@"since" value:revString]];
    }
    if (metaOnly) {
        [queryItems addObject:[NSURLQueryItem queryItemWithName:@"meta_only" value:@"1"]];
    }
    if (queryItems.count > 0) {
        components.queryItems = queryItems;
    }
    return components.URL;
}

NSData * _Nullable SLClipboardEncodePutPayload(NSString * _Nullable text,
                                               SLClipboardPayloadValidationResult * _Nullable validationOut) {
    if (![text isKindOfClass:NSString.class] || text.length == 0) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadEmpty;
        return nil;
    }
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (utf8 == nil) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadInvalid;
        return nil;
    }
    if (utf8.length == 0) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadEmpty;
        return nil;
    }
    if (memchr(utf8.bytes, 0, utf8.length) != NULL) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadInvalid;
        return nil;
    }
    if (utf8.length > SLClipboardMaxTextBytes) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadTooLarge;
        return nil;
    }

    NSError *jsonError = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:@{@"text": text} options:0 error:&jsonError];
    if (jsonData == nil || jsonError != nil) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadInvalid;
        return nil;
    }
    if (jsonData.length > SLClipboardMaxRequestBodyBytes) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadTooLarge;
        return nil;
    }
    if (validationOut != NULL) *validationOut = SLClipboardPayloadValid;
    return jsonData;
}

NSURLRequest * _Nullable SLClipboardGetRequest(NSURL *baseURL,
                                               uint64_t sinceRevision,
                                               BOOL metaOnly,
                                               NSTimeInterval timeout) {
    NSURL *url = SLClipboardURL(baseURL, sinceRevision, metaOnly);
    if (url == nil) {
        return nil;
    }
    NSTimeInterval effectiveTimeout = timeout > 0 ? timeout : 10.0;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:effectiveTimeout];
    request.HTTPMethod = @"GET";
    [request setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
    return request;
}

NSURLRequest * _Nullable SLClipboardPutRequest(NSURL *baseURL,
                                               NSString * _Nullable text,
                                               NSTimeInterval timeout,
                                               SLClipboardPayloadValidationResult * _Nullable validationOut) {
    NSURL *url = SLClipboardURL(baseURL, 0, NO);
    if (url == nil) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadInvalid;
        return nil;
    }
    NSData *payload = SLClipboardEncodePutPayload(text, validationOut);
    if (payload == nil) {
        return nil;
    }
    NSTimeInterval effectiveTimeout = timeout > 0 ? timeout : 10.0;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:effectiveTimeout];
    request.HTTPMethod = @"PUT";
    request.HTTPBody = payload;
    [request setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
    return request;
}

@implementation SLClipboardResponse

+ (instancetype)parseWithData:(nullable NSData *)data
                     response:(nullable NSHTTPURLResponse *)response
                        error:(nullable NSError *)error {
    return [self parseWithStatusCode:response ? response.statusCode : 0
                             headers:response.allHeaderFields
                                data:data
                               error:error];
}

+ (instancetype)parseWithStatusCode:(NSInteger)statusCode
                            headers:(nullable NSDictionary *)headers
                               data:(nullable NSData *)data
                              error:(nullable NSError *)error {
    SLClipboardResponse *result = [[self alloc] init];
    result->_statusCode = statusCode;

    if (error != nil) {
        result->_errorCode = @"network_error";
        result->_valid = NO;
        return result;
    }

    if (statusCode == 304) {
        uint64_t headerRev = 0;
        for (id key in headers) {
            if ([key isKindOfClass:NSString.class] &&
                [(NSString *)key caseInsensitiveCompare:@"X-Clipboard-Revision"] == NSOrderedSame) {
                id rawValue = headers[key];
                NSString *valueStr = [rawValue isKindOfClass:NSString.class]
                    ? (NSString *)rawValue
                    : ([rawValue isKindOfClass:NSNumber.class] ? [(NSNumber *)rawValue stringValue] : nil);
                if (SLClipboardParseUint64String(valueStr, &headerRev)) {
                    result->_revision = headerRev;
                }
                break;
            }
        }
        result->_enabled = YES;
        result->_valid = YES;
        return result;
    }

    if (statusCode == 200) {
        NSDictionary *json = SLClipboardParseJSONDictionary(data);
        if (json == nil) {
            result->_errorCode = @"invalid_response";
            result->_valid = NO;
            return result;
        }
        NSNumber *version = SLClipboardUnsigned64(json[@"version"]);
        NSNumber *revision = SLClipboardUnsigned64(json[@"revision"]);
        if (version == nil || version.unsignedLongLongValue != 1 || revision == nil) {
            result->_errorCode = @"invalid_response";
            result->_valid = NO;
            return result;
        }
        id enabledObj = json[@"enabled"];
        if (enabledObj != nil && !SLClipboardIsBoolean(enabledObj)) {
            result->_errorCode = @"invalid_response";
            result->_valid = NO;
            return result;
        }
        id hasTextObj = json[@"has_text"];
        if (hasTextObj != nil && !SLClipboardIsBoolean(hasTextObj)) {
            result->_errorCode = @"invalid_response";
            result->_valid = NO;
            return result;
        }
        id appliedObj = json[@"applied"];
        if (appliedObj != nil && !SLClipboardIsBoolean(appliedObj)) {
            result->_errorCode = @"invalid_response";
            result->_valid = NO;
            return result;
        }
        id hashObj = json[@"hash"];
        if (hashObj != nil && ![hashObj isKindOfClass:NSString.class]) {
            result->_errorCode = @"invalid_response";
            result->_valid = NO;
            return result;
        }
        id textObj = json[@"text"];
        if (textObj != nil && ![textObj isKindOfClass:NSString.class]) {
            result->_errorCode = @"invalid_response";
            result->_valid = NO;
            return result;
        }
        NSString *text = (NSString *)textObj;
        if (text != nil) {
            NSUInteger utf8Length = [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
            if (utf8Length > SLClipboardMaxTextBytes) {
                result->_errorCode = @"payload_too_large";
                result->_valid = NO;
                return result;
            }
        }

        result->_revision = revision.unsignedLongLongValue;
        result->_enabled = enabledObj != nil ? [enabledObj boolValue] : YES;
        result->_hasText = hasTextObj != nil ? [hasTextObj boolValue] : NO;
        result->_applied = appliedObj != nil ? [appliedObj boolValue] : NO;
        result->_contentHash = hashObj != nil ? [(NSString *)hashObj copy] : nil;
        result->_text = text.copy;
        result->_valid = YES;
        return result;
    }

    if (statusCode <= 0) {
        result->_errorCode = @"invalid_response";
        result->_valid = NO;
        return result;
    }

    NSDictionary *json = SLClipboardParseJSONDictionary(data);
    id errObj = json[@"error"];
    if ([errObj isKindOfClass:NSString.class] && [(NSString *)errObj length] > 0) {
        result->_errorCode = [(NSString *)errObj copy];
    } else {
        result->_errorCode = SLClipboardFallbackErrorCode(statusCode);
    }

    id enabledObj = json[@"enabled"];
    if (SLClipboardIsBoolean(enabledObj)) {
        result->_enabled = [enabledObj boolValue];
    } else {
        result->_enabled = (statusCode != 403 && statusCode != 404);
    }
    result->_valid = YES;
    return result;
}

@end
