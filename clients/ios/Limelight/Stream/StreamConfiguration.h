//
//  StreamConfiguration.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

@class TemporaryHost;
@interface StreamConfiguration : NSObject <NSCopying>

@property NSString* host;
@property unsigned short httpsPort;
@property NSString* appVersion;
@property NSString* gfeVersion;
@property NSString* appID;
@property NSString* appName;
@property (nonatomic, copy) NSString *sideLanternMode;
@property (nonatomic) BOOL manualVideoEnabled;
@property (nonatomic) BOOL remoteRoute;
@property (nonatomic, copy) NSString *remoteTargetIP;
@property (nonatomic) BOOL relayBitrateCapped;
@property (nonatomic) int savedTargetRemoteBitrateKbps;
@property (nonatomic, strong) TemporaryHost *settingsHost;
@property NSString* rtspSessionUrl;
@property int serverCodecModeSupport;
@property int width;
@property int height;
@property int frameRate;
@property int bitRate;
@property int riKeyId;
@property NSData* riKey;
@property int gamepadMask;
@property BOOL optimizeGameSettings;
@property BOOL playAudioOnPC;
@property BOOL swapABXYButtons;
@property int audioConfiguration;
@property int supportedVideoFormats;
@property BOOL multiController;
@property BOOL useFramePacing;
@property NSData* serverCert;

@end
