//
//  StreamConfiguration.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamConfiguration.h"

@implementation StreamConfiguration
@synthesize host, httpsPort, appID, width, height, frameRate, bitRate, riKeyId, riKey, gamepadMask, appName, optimizeGameSettings, playAudioOnPC, swapABXYButtons, audioConfiguration, supportedVideoFormats, multiController, serverCert, rtspSessionUrl, serverCodecModeSupport;

- (id)copyWithZone:(NSZone *)zone {
    StreamConfiguration *copy = [[[self class] allocWithZone:zone] init];
    copy.host = [self.host copy];
    copy.httpsPort = self.httpsPort;
    copy.appVersion = [self.appVersion copy];
    copy.gfeVersion = [self.gfeVersion copy];
    copy.appID = [self.appID copy];
    copy.appName = [self.appName copy];
    copy.sideLanternMode = [self.sideLanternMode copy];
    copy.manualVideoEnabled = self.manualVideoEnabled;
    copy.remoteRoute = self.remoteRoute;
    copy.remoteTargetIP = [self.remoteTargetIP copy];
    copy.relayBitrateCapped = self.relayBitrateCapped;
    copy.savedTargetRemoteBitrateKbps = self.savedTargetRemoteBitrateKbps;
    copy.settingsHost = self.settingsHost;
    copy.rtspSessionUrl = [self.rtspSessionUrl copy];
    copy.serverCodecModeSupport = self.serverCodecModeSupport;
    copy.width = self.width;
    copy.height = self.height;
    copy.frameRate = self.frameRate;
    copy.bitRate = self.bitRate;
    copy.riKeyId = self.riKeyId;
    copy.riKey = [self.riKey copy];
    copy.gamepadMask = self.gamepadMask;
    copy.optimizeGameSettings = self.optimizeGameSettings;
    copy.playAudioOnPC = self.playAudioOnPC;
    copy.swapABXYButtons = self.swapABXYButtons;
    copy.audioConfiguration = self.audioConfiguration;
    copy.supportedVideoFormats = self.supportedVideoFormats;
    copy.multiController = self.multiController;
    copy.useFramePacing = self.useFramePacing;
    copy.serverCert = [self.serverCert copy];
    return copy;
}

@end
