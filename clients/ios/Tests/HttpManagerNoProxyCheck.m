#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "HttpManager.h"
#import "HttpRequest.h"
#import "HttpResponse.h"
#import "CryptoManager.h"
#import "ServerInfoResponse.h"
#import "TemporaryHost.h"
#import "Utils.h"
#include <assert.h>
#include <stdio.h>

void Log(LogLevel level, NSString *fmt, ...) {}
void LogTag(LogLevel level, NSString *tag, NSString *fmt, ...) {}

const char *LiGetLaunchUrlQueryParameters(void) {
    return "";
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"

@implementation CryptoManager
+ (NSData *)readP12FromFile { return nil; }
@end

@implementation ServerInfoResponse
- (BOOL)isStatusOk { return NO; }
- (void)populateHost:(TemporaryHost *)host {}
@end

@implementation TemporaryHost
@end

@implementation Utils
+ (NSString *)deviceName { return @"SideLanternTestDevice"; }
+ (NSString *)bytesToHex:(NSData *)data { return @""; }
+ (BOOL)isActiveNetworkVPN { return NO; }
+ (BOOL)isTailscaleCGNATAddress:(NSString *)addressPort { return NO; }
+ (BOOL)isAddressOnLocalEnInterface:(NSString *)addressPort { return NO; }
+ (NSString *)addressPortStringToAddress:(NSString *)addressPort {
    NSRange colon = [addressPort rangeOfString:@":" options:NSBackwardsSearch];
    if (colon.location == NSNotFound) {
        return addressPort ?: @"";
    }
    return [addressPort substringToIndex:colon.location];
}
+ (unsigned short)addressPortStringToPort:(NSString *)addressPort {
    NSRange colon = [addressPort rangeOfString:@":" options:NSBackwardsSearch];
    if (colon.location == NSNotFound || colon.location + 1 >= addressPort.length) {
        return 47989;
    }
    return (unsigned short)[[addressPort substringFromIndex:colon.location + 1] intValue];
}
@end

#pragma clang diagnostic pop

static NSMutableArray<NSURLSessionConfiguration *> *gCapturedConfigurations = nil;
static IMP gOriginalSessionWithConfigIMP = NULL;

typedef NSURLSession *(*SessionWithConfigFn)(id, SEL, NSURLSessionConfiguration *, id<NSURLSessionDelegate>, NSOperationQueue *);

static NSURLSession *CapturingSessionWithConfiguration(
    id self,
    SEL _cmd,
    NSURLSessionConfiguration *configuration,
    id<NSURLSessionDelegate> delegate,
    NSOperationQueue *queue
) {
    if (gCapturedConfigurations != nil && configuration != nil) {
        [gCapturedConfigurations addObject:[configuration copy]];
    }
    return ((SessionWithConfigFn)gOriginalSessionWithConfigIMP)(self, _cmd, configuration, delegate, queue);
}

static void AssertDirectNoProxyConfiguration(NSURLSessionConfiguration *configuration, const char *label) {
    if (configuration == nil) {
        fprintf(stderr, "FAIL: %s configuration was nil\n", label);
        assert(0);
    }
    if (configuration.connectionProxyDictionary == nil) {
        fprintf(stderr, "FAIL: %s connectionProxyDictionary was nil (inherits system VPN proxy)\n", label);
        assert(0);
    }
    if (configuration.connectionProxyDictionary.count != 0) {
        fprintf(stderr, "FAIL: %s connectionProxyDictionary was non-empty: %s\n",
                label, configuration.connectionProxyDictionary.description.UTF8String);
        assert(0);
    }
}

static void CheckDirectSessionConfigurationHelper(void) {
    NSURLSessionConfiguration *cfg1 = [HttpManager ephemeralDirectSessionConfiguration];
    NSURLSessionConfiguration *cfg2 = [HttpManager ephemeralDirectSessionConfiguration];

    AssertDirectNoProxyConfiguration(cfg1, "ephemeralDirectSessionConfiguration #1");
    AssertDirectNoProxyConfiguration(cfg2, "ephemeralDirectSessionConfiguration #2");
    assert(cfg1 != cfg2);

    // Mutating one returned configuration must not affect subsequent calls.
    cfg1.connectionProxyDictionary = @{ @"HTTPEnable": @1 };
    NSURLSessionConfiguration *cfg3 = [HttpManager ephemeralDirectSessionConfiguration];
    AssertDirectNoProxyConfiguration(cfg3, "ephemeralDirectSessionConfiguration #3 after mutation");
}

static void CheckSessionFactories(void) {
    NSData *dummyCert = [@"dummy-cert" dataUsingEncoding:NSUTF8StringEncoding];
    HttpManager *http = [[HttpManager alloc] initWithAddress:@"127.0.0.1:47989"
                                                   httpsPort:47984
                                                  serverCert:dummyCert];

    NSURLSession *fileSession = [http newFileTransferSession];
    assert(fileSession != nil);
    AssertDirectNoProxyConfiguration(fileSession.configuration, "newFileTransferSession");
    assert(fileSession.configuration.URLCache == nil);
    assert(fileSession.configuration.requestCachePolicy == NSURLRequestReloadIgnoringLocalCacheData);
    assert(fileSession.configuration.timeoutIntervalForRequest == 15);
    [fileSession invalidateAndCancel];

    NSURLSession *clipboardSession = [http newClipboardSession];
    assert(clipboardSession != nil);
    AssertDirectNoProxyConfiguration(clipboardSession.configuration, "newClipboardSession");
    assert(clipboardSession.configuration.URLCache == nil);
    assert(clipboardSession.configuration.requestCachePolicy == NSURLRequestReloadIgnoringLocalCacheData);
    [clipboardSession invalidateAndCancel];
}

static void CheckExecuteRequestSynchronouslyUsesNoProxySession(void) {
    HttpManager *http = [[HttpManager alloc] initWithAddress:@"127.0.0.1:47989"
                                                   httpsPort:47984
                                                  serverCert:nil];
    // Pre-cancel so executeRequestSynchronously: constructs its NSURLSession and exits immediately
    // without touching the network.
    [http cancelActiveRequests];

    HttpResponse *response = [[HttpResponse alloc] init];
    NSURLRequest *urlRequest = [http newHttpServerInfoRequest:true];
    HttpRequest *httpRequest = [HttpRequest requestForResponse:response withUrlRequest:urlRequest];

    Method method = class_getClassMethod(NSURLSession.class, @selector(sessionWithConfiguration:delegate:delegateQueue:));
    assert(method != NULL);
    gCapturedConfigurations = [NSMutableArray array];
    gOriginalSessionWithConfigIMP = method_setImplementation(method, (IMP)CapturingSessionWithConfiguration);

    @try {
        [http executeRequestSynchronously:httpRequest];
    } @finally {
        method_setImplementation(method, gOriginalSessionWithConfigIMP);
        gOriginalSessionWithConfigIMP = NULL;
    }

    assert(gCapturedConfigurations.count == 1);
    AssertDirectNoProxyConfiguration(gCapturedConfigurations.firstObject, "executeRequestSynchronously:");
    assert(response.statusCode == NSURLErrorCancelled);
    gCapturedConfigurations = nil;
}

static void CheckSourceUsesHelperForAllEphemeralSessions(NSString *iosRoot) {
    NSString *path = [iosRoot stringByAppendingPathComponent:@"Limelight/Network/HttpManager.m"];
    NSError *err = nil;
    NSString *src = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&err];
    assert(src != nil && err == nil);

    NSUInteger rawEphemeralCount = 0;
    NSRange searchRange = NSMakeRange(0, src.length);
    while (searchRange.location < src.length) {
        NSRange found = [src rangeOfString:@"ephemeralSessionConfiguration" options:0 range:searchRange];
        if (found.location == NSNotFound) {
            break;
        }
        rawEphemeralCount++;
        NSUInteger nextLoc = NSMaxRange(found);
        searchRange = NSMakeRange(nextLoc, src.length - nextLoc);
    }
    assert(rawEphemeralCount == 1);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        CheckDirectSessionConfigurationHelper();
        CheckSessionFactories();
        CheckExecuteRequestSynchronouslyUsesNoProxySession();
        if (argc > 1) {
            CheckSourceUsesHelperForAllEphemeralSessions([NSString stringWithUTF8String:argv[1]]);
        }
        puts("HttpManagerNoProxyCheck: all checks passed");
    }
    return 0;
}
