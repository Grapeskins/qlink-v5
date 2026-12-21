//
//  HttpManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/16/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "HttpManager.h"
#import "ManualVideoSettings.h"
#import "HttpRequest.h"
#import "CryptoManager.h"
#import "TemporaryApp.h"
#import "ServerInfoResponse.h"
#if !TARGET_OS_TV
#import "SLNetworkRouter.h"
#import "TailscaleState.h"
#endif

#include <libxml2/libxml/xmlreader.h>
#include <string.h>

#include <Limelight.h>

#define SHORT_TIMEOUT_SEC 2
#define NORMAL_TIMEOUT_SEC 5
#define MANUAL_VIDEO_LAN_TIMEOUT_SEC 10
#define DERP_PROXY_TIMEOUT_SEC 12
#define STREAM_MODES_REMOTE_TIMEOUT_SEC 25
#define MANUAL_VIDEO_REMOTE_TIMEOUT_SEC 30
#define LONG_TIMEOUT_SEC 60
#define EXTRA_LONG_TIMEOUT_SEC 180

@implementation HttpManager {
    NSString* _urlSafeHostName;
    NSString* _baseHTTPURL;
    NSString* _uniqueId;
    NSString* _urlSafeDeviceName;
    NSData* _serverCert;
    
    TemporaryHost *_host; // May be nil
    NSString* _baseHTTPSURL;
    NSURLSessionDataTask *_activeTask;
    BOOL _cancelled;
}

+ (NSURLSessionConfiguration *)ephemeralDirectSessionConfiguration {
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    // Disable system HTTP/HTTPS/SOCKS/PAC proxy inheritance (e.g. NEProxySettings from VPN apps)
    // so loopback proxy (127.0.0.1) and LAN requests always connect directly.
    configuration.connectionProxyDictionary = @{};
    return configuration;
}

+ (NSData*) fixXmlVersion:(NSData*) xmlData {
    NSString* dataString = [[NSString alloc] initWithData:xmlData encoding:NSUTF8StringEncoding];
    NSString* xmlString = [dataString stringByReplacingOccurrencesOfString:@"UTF-16" withString:@"UTF-8" options:NSCaseInsensitiveSearch range:NSMakeRange(0, [dataString length])];
    
    return [xmlString dataUsingEncoding:NSUTF8StringEncoding];
}

- (void) setServerCert:(NSData*) serverCert {
    _serverCert = serverCert;
}

- (id) initWithHost:(TemporaryHost*) host {
    self = [self initWithAddress:host.activeAddress httpsPort:host.httpsPort serverCert:host.serverCert];
    _host = host;
    return self;
}

- (id) initWithAddress:(NSString*) hostAddressPortString httpsPort:(unsigned short)httpsPort serverCert:(NSData*) serverCert {
    self = [super init];
    // Use the same UID for all Moonlight clients to allow them
    // quit games started on another Moonlight client.
    _uniqueId = @"0123456789ABCDEF";
    NSCharacterSet* queryValueCharacters = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    _urlSafeDeviceName = [[Utils deviceName] stringByAddingPercentEncodingWithAllowedCharacters:queryValueCharacters];
    _serverCert = serverCert;
    
    NSString* address = [Utils addressPortStringToAddress:hostAddressPortString];
    unsigned short port = [Utils addressPortStringToPort:hostAddressPortString];
    
    // If this is an IPv6 literal, we must properly enclose it in brackets
    if ([address containsString:@":"]) {
        _urlSafeHostName = [NSString stringWithFormat:@"[%@]", address];
    } else {
        _urlSafeHostName = address;
    }
    
    _baseHTTPURL = [NSString stringWithFormat:@"http://%@:%u", _urlSafeHostName, port];
    
    if (httpsPort) {
        _baseHTTPSURL = [NSString stringWithFormat:@"https://%@:%u", _urlSafeHostName, httpsPort];
    }
    
    return self;
}

- (BOOL) ensureHttpsUrlPopulated:(bool)fastFail {
    if (!_baseHTTPSURL) {
        // Use the caller's provided port if one was specified
        if (_host && _host.httpsPort != 0) {
            _baseHTTPSURL = [NSString stringWithFormat:@"https://%@:%u", _urlSafeHostName, _host.httpsPort];
        }
        else {
            // Query the host to retrieve the HTTPS port
            ServerInfoResponse* serverInfoResponse = [[ServerInfoResponse alloc] init];
            [self executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResponse withUrlRequest:[self newHttpServerInfoRequest:false]]];
            TemporaryHost* dummyHost = [[TemporaryHost alloc] init];
            if (![serverInfoResponse isStatusOk]) {
                return NO;
            }
            [serverInfoResponse populateHost:dummyHost];
            
            // Pass the port back if the caller provided storage for it
            if (_host) {
                _host.httpsPort = dummyHost.httpsPort;
            }
            
            _baseHTTPSURL = [NSString stringWithFormat:@"https://%@:%u", _urlSafeHostName, dummyHost.httpsPort];
        }
    }
    
    return YES;
}

- (void) cancelActiveRequests {
    NSURLSessionDataTask *taskToCancel = nil;
    @synchronized(self) {
        _cancelled = YES;
        taskToCancel = _activeTask;
    }
    [taskToCancel cancel];
}

- (void) executeRequestSynchronously:(HttpRequest*)request {
    // This is a special case to handle failure of HTTPS port fetching
    if (!request.request) {
        if (request.response) {
            request.response.statusCode = EHOSTDOWN;
            request.response.statusMessage = @"Host is unreachable";
        }

        return;
    }

    __block NSData* requestResp = nil;
    __block NSError* respError = nil;
    __block NSInteger httpStatusCode = 0;
    __block dispatch_semaphore_t requestLock = dispatch_semaphore_create(0);

    Log(LOG_D, @"Making Request: %@", request);
    NSURLSession* urlSession = [NSURLSession sessionWithConfiguration:[HttpManager ephemeralDirectSessionConfiguration] delegate:self delegateQueue:nil];
    NSURLSessionDataTask *task = [urlSession dataTaskWithRequest:request.request completionHandler:^(NSData * __nullable data, NSURLResponse * __nullable response, NSError * __nullable error) {

        if (error != NULL) {
            Log(LOG_D, @"Connection error: %@", error);
            respError = error;
        }
        else {
            if ([response isKindOfClass:NSHTTPURLResponse.class]) {
                httpStatusCode = [(NSHTTPURLResponse *)response statusCode];
            }
            Log(LOG_D, @"Received response: %@", response);

            if (data != NULL) {
                Log(LOG_D, @"\n\nReceived data: %@\n\n", [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
                if ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] != nil) {
                    requestResp = [HttpManager fixXmlVersion:data];
                } else {
                    requestResp = data;
                }
            }
        }

        dispatch_semaphore_signal(requestLock);
    }];

    BOOL alreadyCancelled = NO;
    @synchronized(self) {
        if (_cancelled) {
            alreadyCancelled = YES;
        } else {
            _activeTask = task;
        }
    }
    if (alreadyCancelled) {
        [urlSession invalidateAndCancel];
        if (request.response) {
            request.response.statusCode = NSURLErrorCancelled;
            request.response.statusMessage = @"Cancelled";
        }
        return;
    }

    [task resume];
    dispatch_semaphore_wait(requestLock, DISPATCH_TIME_FOREVER);

    BOOL wasCancelled = NO;
    @synchronized(self) {
        if (_activeTask == task) {
            _activeTask = nil;
        }
        wasCancelled = _cancelled;
    }
    [urlSession invalidateAndCancel];

    if (wasCancelled) {
        if (request.response) {
            request.response.statusCode = NSURLErrorCancelled;
            request.response.statusMessage = @"Cancelled";
        }
        return;
    }
    
    if (!respError && request.response) {
        [request.response populateWithData:requestResp];
        if ([request.response isKindOfClass:HttpResponse.class]) {
            [(HttpResponse *)request.response setHttpStatusCode:httpStatusCode];
        }
        
        // If the fallback error code was detected, issue the fallback request
        if (request.response.statusCode == request.fallbackError && request.fallbackRequest != NULL) {
            Log(LOG_D, @"Request failed with fallback error code: %d", request.fallbackError);
            request.request = request.fallbackRequest;
            request.fallbackError = 0;
            request.fallbackRequest = NULL;
            [self executeRequestSynchronously:request];
        }
    }
    else if (respError && [respError code] == NSURLErrorServerCertificateUntrusted) {
        // We must have a pinned cert for HTTPS. If we fail, it must be due to
        // a non-matching cert, not because we had no cert at all.
        assert(_serverCert != nil);
        
        if (request.fallbackRequest) {
            // This will fall back to HTTP on serverinfo queries to allow us to pair again
            // and get the server cert updated.
            Log(LOG_D, @"Attempting fallback request after certificate trust failure");
            request.request = request.fallbackRequest;
            request.fallbackError = 0;
            request.fallbackRequest = NULL;
            [self executeRequestSynchronously:request];
        }
    }
    else if (respError && request.response) {
        request.response.statusCode = [respError code];
        request.response.statusMessage = [respError localizedDescription];
    }
}

- (BOOL)isRemoteTransport {
    if (self.remoteRoute || [Utils isTailscaleCGNATAddress:_urlSafeHostName]) {
        return YES;
    }
    BOOL onLinkLAN = [Utils isAddressOnLocalEnInterface:_urlSafeHostName];
    if ([Utils isActiveNetworkVPN] && !onLinkLAN) {
        return YES;
    }
#if !TARGET_OS_TV
    SLNetworkRouter *networkRouter = SLNetworkRouter.sharedRouter;
    if ([networkRouter isAnyProviderProxyingLoopbackAddress:_urlSafeHostName]) {
        return YES;
    }
    if ([networkRouter isActiveLoopbackAddress:_urlSafeHostName] &&
        (_host == nil || _host.uuid.length == 0 || [networkRouter isLoopbackTargetForUUID:_host.uuid])) {
        return YES;
    }
    if ([networkRouter isRemoteRouteForAddress:_urlSafeHostName
                                      hostUUID:_host.uuid
                                     vpnActive:[Utils isActiveNetworkVPN]
                                     onLinkLAN:onLinkLAN]) {
        return YES;
    }
    if (_urlSafeHostName.length > 0 &&
        !onLinkLAN &&
        !TailscaleIsLoopbackAddress(_urlSafeHostName) &&
        !TailscaleIsPrivateLANAddress(_urlSafeHostName)) {
        return YES;
    }
#endif
    return NO;
}

- (NSURLRequest*) createRequestFromString:(NSString*) urlString timeout:(int)timeout {
    NSURL* url = [[NSURL alloc] initWithString:urlString];
    NSMutableURLRequest* request = [NSMutableURLRequest requestWithURL:url];
    int effectiveTimeout = timeout;
    BOOL needsDerpFloor = [Utils isTailscaleCGNATAddress:_urlSafeHostName];
#if !TARGET_OS_TV
    if (!needsDerpFloor) {
        needsDerpFloor = [SLNetworkRouter.sharedRouter isAnyProviderProxyingLoopbackAddress:_urlSafeHostName] ||
                         [SLNetworkRouter.sharedRouter isActiveLoopbackAddress:_urlSafeHostName];
    }
#endif
    if (needsDerpFloor && effectiveTimeout < DERP_PROXY_TIMEOUT_SEC) {
        effectiveTimeout = DERP_PROXY_TIMEOUT_SEC;
    }
    [request setTimeoutInterval:effectiveTimeout];
    return request;
}

- (NSURLRequest*) newPairRequest:(NSData*)salt clientCert:(NSData*)clientCert {
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&phrase=getservercert&salt=%@&clientcert=%@",
                           _baseHTTPURL, _uniqueId, _urlSafeDeviceName, [self bytesToHex:salt], [self bytesToHex:clientCert]];
    // This call blocks while waiting for the user to input the PIN on the PC
    return [self createRequestFromString:urlString timeout:EXTRA_LONG_TIMEOUT_SEC];
}

- (NSURLRequest*) newUnpairRequest {
    NSString* urlString = [NSString stringWithFormat:@"%@/unpair?uniqueid=%@", _baseHTTPURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newChallengeRequest:(NSData*)challenge {
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&clientchallenge=%@",
                           _baseHTTPURL, _uniqueId, _urlSafeDeviceName, [self bytesToHex:challenge]];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newChallengeRespRequest:(NSData*)challengeResp {
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&serverchallengeresp=%@",
                           _baseHTTPURL, _uniqueId, _urlSafeDeviceName, [self bytesToHex:challengeResp]];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newClientSecretRespRequest:(NSString*)clientPairSecret {
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&clientpairingsecret=%@", _baseHTTPURL, _uniqueId, _urlSafeDeviceName, clientPairSecret];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newPairChallenge {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&phrase=pairchallenge", _baseHTTPSURL, _uniqueId, _urlSafeDeviceName];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest *)newAppListRequest {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/applist?uniqueid=%@", _baseHTTPSURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest *)newStreamModesRequest {
    if (_serverCert == nil || ![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    NSString *url = [NSString stringWithFormat:@"%@/sidelantern/v1/stream-modes", _baseHTTPSURL];
    int timeout = [self isRemoteTransport] ? STREAM_MODES_REMOTE_TIMEOUT_SEC : NORMAL_TIMEOUT_SEC;
    return [self createRequestFromString:url timeout:timeout];
}

- (NSURL *)fileTransferBaseURL {
    if (!_serverCert || ![self ensureHttpsUrlPopulated:NO]) return nil;
    return [NSURL URLWithString:_baseHTTPSURL];
}

- (NSURLSession *)newFileTransferSession {
    NSURLSessionConfiguration *configuration = [HttpManager ephemeralDirectSessionConfiguration];
    configuration.URLCache = nil;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = 15;
    return [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
}

- (NSURL *)clipboardBaseURL {
    if (!_serverCert || ![self ensureHttpsUrlPopulated:NO]) return nil;
    return [NSURL URLWithString:_baseHTTPSURL];
}

- (NSURL *)micWebSocketURL {
    if (_serverCert.length == 0 || ![self ensureHttpsUrlPopulated:NO]) return nil;
    NSURLComponents *components = [NSURLComponents componentsWithString:_baseHTTPSURL];
    if (components == nil || components.host.length == 0) return nil;
    components.scheme = @"wss";
    components.path = @"/sidelantern/v1/mic";
    components.query = nil;
    components.fragment = nil;
    return components.URL;
}

- (NSURLSession *)newClipboardSession {
    NSURLSessionConfiguration *configuration = [HttpManager ephemeralDirectSessionConfiguration];
    configuration.URLCache = nil;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = [self isRemoteTransport] ? DERP_PROXY_TIMEOUT_SEC : MANUAL_VIDEO_LAN_TIMEOUT_SEC;
    return [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
}

- (NSURLRequest *)newClipboardGetRequestSince:(uint64_t)sinceRevision metaOnly:(BOOL)metaOnly {
    NSURL *baseURL = [self clipboardBaseURL];
    if (baseURL == nil) return nil;
    NSTimeInterval timeout = [self isRemoteTransport] ? DERP_PROXY_TIMEOUT_SEC : MANUAL_VIDEO_LAN_TIMEOUT_SEC;
    return SLClipboardGetRequest(baseURL, sinceRevision, metaOnly, timeout);
}

- (NSURLRequest *)newClipboardPutRequestWithText:(NSString *)text
                                validationResult:(SLClipboardPayloadValidationResult *)validationOut {
    NSURL *baseURL = [self clipboardBaseURL];
    if (baseURL == nil) {
        if (validationOut != NULL) *validationOut = SLClipboardPayloadInvalid;
        return nil;
    }
    NSTimeInterval timeout = [self isRemoteTransport] ? DERP_PROXY_TIMEOUT_SEC : MANUAL_VIDEO_LAN_TIMEOUT_SEC;
    return SLClipboardPutRequest(baseURL, text, timeout, validationOut);
}

- (NSURLSessionDataTask *)performClipboardRequest:(NSURLRequest *)request
                                          session:(NSURLSession *)session
                                       completion:(void (^)(SLClipboardResponse *response))completion {
    if (request == nil || session == nil) {
        if (completion != nil) {
            NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadURL userInfo:nil];
            completion([SLClipboardResponse parseWithStatusCode:0 headers:nil data:nil error:error]);
        }
        return nil;
    }
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *httpResponse = [response isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)response
            : nil;
        SLClipboardResponse *parsed = [SLClipboardResponse parseWithData:data
                                                                response:httpResponse
                                                                   error:error];
        if (completion != nil) {
            completion(parsed);
        }
    }];
    [task resume];
    return task;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response
    newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    // Keep paired SideLantern file transfer, clipboard, and mic payloads on the paired HTTPS endpoint.
    NSString *path = task.originalRequest.URL.path;
    BOOL blockRedirect = [path hasPrefix:@"/sidelantern/v1/files"] || [path hasPrefix:@"/sidelantern/v1/clipboard"] || [path hasPrefix:@"/sidelantern/v1/mic"];
    completionHandler(blockRedirect ? nil : request);
}

- (NSURLRequest *)newManualVideoRequestForSession:(NSString *)sessionIdentifier settings:(ManualVideoSettings *)settings {
    if (_serverCert == nil || ![self ensureHttpsUrlPopulated:NO]) return nil;
    NSTimeInterval timeout = [self isRemoteTransport] ? MANUAL_VIDEO_REMOTE_TIMEOUT_SEC : MANUAL_VIDEO_LAN_TIMEOUT_SEC;
    return ManualVideoRequestWithTimeout([NSURL URLWithString:_baseHTTPSURL], sessionIdentifier, settings, timeout);
}

- (NSURLRequest *)newServerInfoRequest:(bool)fastFail {
    if (_serverCert == nil) {
        // Use HTTP if the cert is not pinned yet
        return [self newHttpServerInfoRequest:fastFail];
    }
    
    if (![self ensureHttpsUrlPopulated:fastFail]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/serverinfo?uniqueid=%@", _baseHTTPSURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:(fastFail ? SHORT_TIMEOUT_SEC : NORMAL_TIMEOUT_SEC)];
}

- (NSURLRequest *)newHttpServerInfoRequest:(bool)fastFail {
    NSString* urlString = [NSString stringWithFormat:@"%@/serverinfo", _baseHTTPURL];
    return [self createRequestFromString:urlString timeout:(fastFail ? SHORT_TIMEOUT_SEC : NORMAL_TIMEOUT_SEC)];
}

- (NSURLRequest *)newHttpServerInfoRequest {
    return [self newHttpServerInfoRequest:false];
}

- (NSURLRequest*) newLaunchOrResumeRequest:(NSString*)verb config:(StreamConfiguration*)config {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    // Using an FPS value over 60 causes SOPS to default to 720p60,
    // so force it to 0 to ensure the correct resolution is set. We
    // used to use 60 here but that locked the frame rate to 60 FPS
    // on GFE 3.20.3. We do not do this hack for Sunshine (which is
    // indicated by a negative version in the last field.
    int fps = (config.frameRate > 60 && config.appVersion != nil && ![config.appVersion containsString:@".-"]) ? 0 : config.frameRate;
    
    NSString* urlString = [NSString stringWithFormat:@"%@/%@?uniqueid=%@&appid=%@&mode=%dx%dx%d&additionalStates=1&sops=%d&rikey=%@&rikeyid=%d%@&localAudioPlayMode=%d&surroundAudioInfo=%d&remoteControllersBitmap=%d&gcmap=%d&gcpersist=%d%s",
                           _baseHTTPSURL, verb, _uniqueId,
                           config.appID,
                           config.width, config.height, fps,
                           config.optimizeGameSettings ? 1 : 0,
                           [Utils bytesToHex:config.riKey], config.riKeyId,
                           (config.supportedVideoFormats & VIDEO_FORMAT_MASK_10BIT) ? @"&hdrMode=1&clientHdrCapVersion=0&clientHdrCapSupportedFlagsInUint32=0&clientHdrCapMetaDataId=NV_STATIC_METADATA_TYPE_1&clientHdrCapDisplayData=0x0x0x0x0x0x0x0x0x0x0": @"",
                           config.playAudioOnPC ? 1 : 0,
                           SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(config.audioConfiguration),
                           config.gamepadMask, config.gamepadMask,
                           !config.multiController ? 1 : 0,
                           LiGetLaunchUrlQueryParameters()];
    if (config.sideLanternMode != nil) {
        NSURLComponents *components = [NSURLComponents componentsWithString:urlString];
        NSMutableArray<NSURLQueryItem *> *items = [components.queryItems mutableCopy];
        [items addObject:[NSURLQueryItem queryItemWithName:@"sidelantern_mode" value:config.sideLanternMode]];
        if (config.manualVideoEnabled) [items addObject:[NSURLQueryItem queryItemWithName:@"sidelantern_manual_video" value:@"1"]];
        components.queryItems = items;
        urlString = components.URL.absoluteString;
    }
    Log(LOG_I, @"Requesting: %@", urlString);
    // This blocks while the app is launching
    return [self createRequestFromString:urlString timeout:LONG_TIMEOUT_SEC];
}

- (NSURLRequest*) newQuitAppRequest {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/cancel?uniqueid=%@", _baseHTTPSURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:LONG_TIMEOUT_SEC];
}

- (NSURLRequest*) newAppAssetRequestWithAppId:(NSString *)appId {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/appasset?uniqueid=%@&appid=%@&AssetType=2&AssetIdx=0", _baseHTTPSURL, _uniqueId, appId];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSString*) bytesToHex:(NSData*)data {
    const unsigned char* bytes = [data bytes];
    NSMutableString *hex = [[NSMutableString alloc] init];
    for (int i = 0; i < [data length]; i++) {
        [hex appendFormat:@"%02X" , bytes[i]];
    }
    return hex;
}

// Returns an array containing the certificate
- (NSArray*)getCertificate:(SecIdentityRef) identity {
    SecCertificateRef certificate = nil;
    
    SecIdentityCopyCertificate(identity, &certificate);
    
    return [[NSArray alloc] initWithObjects:(__bridge_transfer id)certificate, nil];
}

// Returns the identity
- (SecIdentityRef)getClientCertificate {
    SecIdentityRef identityApp = nil;
    CFDataRef p12Data = (__bridge CFDataRef)[CryptoManager readP12FromFile];

    CFStringRef password = CFSTR("limelight");
    const void *keys[] = { kSecImportExportPassphrase };
    const void *values[] = { password };
    CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 1, NULL, NULL);
    CFArrayRef items = nil;
    OSStatus securityError = SecPKCS12Import(p12Data, options, &items);

    if (securityError == errSecSuccess) {
        //Log(LOG_D, @"Success opening p12 certificate. Items: %ld", CFArrayGetCount(items));
        CFDictionaryRef identityDict = CFArrayGetValueAtIndex(items, 0);
        identityApp = (SecIdentityRef)CFRetain(CFDictionaryGetValue(identityDict, kSecImportItemIdentity));
        CFRelease(items);
    } else {
        Log(LOG_E, @"Error opening Certificate.");
    }
    
    CFRelease(options);
    CFRelease(password);
    
    return identityApp;
}

- (void)URLSession:(NSURLSession *)session didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(nonnull void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential * __nullable))completionHandler {
    // Allow untrusted server certificates
    if([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust])
    {
        if (SecTrustGetCertificateCount(challenge.protectionSpace.serverTrust) != 1) {
            Log(LOG_E, @"Server certificate count mismatch");
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        
        SecCertificateRef actualCert = SecTrustGetCertificateAtIndex(challenge.protectionSpace.serverTrust, 0);
        if (actualCert == nil) {
            Log(LOG_E, @"Server certificate parsing error");
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        
        CFDataRef actualCertData = SecCertificateCopyData(actualCert);
        if (actualCertData == nil) {
            Log(LOG_E, @"Server certificate data parsing error");
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        
        if (!CFEqual(actualCertData, (__bridge CFDataRef)_serverCert)) {
            Log(LOG_E, @"Server certificate mismatch");
            CFRelease(actualCertData);
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        
        CFRelease(actualCertData);
        
        // Allow TLS handshake to proceed
        completionHandler(NSURLSessionAuthChallengeUseCredential,
                          [NSURLCredential credentialForTrust: challenge.protectionSpace.serverTrust]);
    }
    // Respond to client certificate challenge with our certificate
    else if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodClientCertificate])
    {
        SecIdentityRef identity = [self getClientCertificate];
        NSArray* certArray = [self getCertificate:identity];
        NSURLCredential* newCredential = [NSURLCredential credentialWithIdentity:identity certificates:certArray persistence:NSURLCredentialPersistencePermanent];
        CFRelease(identity);
        completionHandler(NSURLSessionAuthChallengeUseCredential, newCredential);
    }
    else
    {
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
    }
}

@end
