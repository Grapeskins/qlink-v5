//
//  HttpManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/16/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "HttpResponse.h"
#import "HttpRequest.h"
#import "SLClipboardProtocol.h"
#import "StreamConfiguration.h"
#import "TemporaryHost.h"
@class ManualVideoSettings;

@interface HttpManager : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate>

@property (nonatomic) BOOL remoteRoute;

/**
 * @brief Returns an ephemeral NSURLSessionConfiguration with system proxy inheritance disabled.
 *
 * Sets connectionProxyDictionary to an empty dictionary so requests to loopback proxies
 * (e.g. embedded Tailscale/EasyTier 127.0.0.1 forwarders) and LAN hosts bypass VPN
 * HTTP/HTTPS/SOCKS/PAC proxy settings.
 *
 * @return A fresh ephemeral NSURLSessionConfiguration configured for direct connections.
 */
+ (NSURLSessionConfiguration *)ephemeralDirectSessionConfiguration;

- (id) initWithHost:(TemporaryHost*) host;
- (id) initWithAddress:(NSString*) hostAddressPortString httpsPort:(unsigned short) httpsPort serverCert:(NSData*) serverCert;
- (void) setServerCert:(NSData*) serverCert;
- (NSURLRequest*) newPairRequest:(NSData*)salt clientCert:(NSData*)clientCert;
- (NSURLRequest*) newUnpairRequest;
- (NSURLRequest*) newChallengeRequest:(NSData*)challenge;
- (NSURLRequest*) newChallengeRespRequest:(NSData*)challengeResp;
- (NSURLRequest*) newClientSecretRespRequest:(NSString*)clientPairSecret;
- (NSURLRequest*) newPairChallenge;
- (NSURLRequest*) newAppListRequest;
- (NSURLRequest*) newStreamModesRequest;
- (NSURLRequest *)newManualVideoRequestForSession:(NSString *)sessionIdentifier settings:(ManualVideoSettings *)settings;
- (NSURLRequest*) newServerInfoRequest:(bool)fastFail;
- (NSURLRequest*) newHttpServerInfoRequest:(bool)fastFail;
- (NSURLRequest*) newHttpServerInfoRequest;
- (NSURLRequest*) newLaunchOrResumeRequest:(NSString*)verb config:(StreamConfiguration*)config;
- (NSURLRequest*) newQuitAppRequest;
- (NSURLRequest*) newAppAssetRequestWithAppId:(NSString*)appId;
- (void) executeRequestSynchronously:(HttpRequest*)request;
- (void) cancelActiveRequests;
- (NSURL *)fileTransferBaseURL;
- (NSURLSession *)newFileTransferSession;
- (NSURL *)clipboardBaseURL;
- (NSURLSession *)newClipboardSession;
- (NSURL *)micWebSocketURL;
- (SecIdentityRef)getClientCertificate;
- (NSArray *)getCertificate:(SecIdentityRef)identity;
- (NSURLRequest *)newClipboardGetRequestSince:(uint64_t)sinceRevision metaOnly:(BOOL)metaOnly;
- (NSURLRequest *)newClipboardPutRequestWithText:(NSString *)text
                                validationResult:(SLClipboardPayloadValidationResult *)validationOut;
- (NSURLSessionDataTask *)performClipboardRequest:(NSURLRequest *)request
                                          session:(NSURLSession *)session
                                       completion:(void (^)(SLClipboardResponse *response))completion;

@end


