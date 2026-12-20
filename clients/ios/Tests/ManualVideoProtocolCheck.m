#import <Foundation/Foundation.h>
#import "ManualVideoController.h"
#import "SLVideoDecoderHelpers.h"
#import "StreamModesResponse.h"
#include <assert.h>

static ManualVideoSettings *Settings(NSInteger width, NSInteger height, NSInteger fps, NSInteger bitrate) {
    return [[ManualVideoSettings alloc] initWithWidth:width height:height frameRate:fps bitrate:bitrate];
}
static ManualVideoResponse *Parse(NSString *xml) {
    ManualVideoResponse *response = [[ManualVideoResponse alloc] init];
    [response populateWithData:[xml dataUsingEncoding:NSUTF8StringEncoding]];
    response.httpStatusCode = 200;
    return response;
}
static ManualVideoResponse *Response(NSInteger code, NSString *state, NSString *identifier, ManualVideoSettings *settings) {
    return Parse([NSString stringWithFormat:@"<root version=\"1\" status_code=\"%ld\"><session_id>%@</session_id><width>%ld</width><height>%ld</height><fps>%ld</fps><bitrate_kbps>%ld</bitrate_kbps><status>%@</status></root>",
        (long)code, identifier, (long)settings.width, (long)settings.height, (long)settings.frameRate, (long)settings.bitrate, state]);
}
static void Drain(NSMutableArray *scheduled) {
    NSUInteger iterations = 0;
    while (scheduled.count) {
        assert(++iterations < 256);
        void (^operation)(void) = scheduled.firstObject;
        [scheduled removeObjectAtIndex:0];
        operation();
    }
}
static void CheckOfficialBitrateBudget(void) {
    ManualVideoBitrateBudget *highQuality = [[ManualVideoBitrateBudget alloc] initWithBudget:80000 encoderBitrate:62988 audioChannels:2];
    assert([highQuality encoderBitrateForBudget:80000] == 62988);
    assert([highQuality encoderBitrateForBudget:40000] == 30988);
    assert([highQuality encoderBitrateForBudget:70000] == 54988);
    ManualVideoBitrateBudget *lowQuality = [[ManualVideoBitrateBudget alloc] initWithBudget:80000 encoderBitrate:71308 audioChannels:2];
    assert([lowQuality encoderBitrateForBudget:40000] == 35308); // 10% FEC and normal stereo audio.
    ManualVideoBitrateBudget *surround = [[ManualVideoBitrateBudget alloc] initWithBudget:80000 encoderBitrate:61964 audioChannels:6];
    assert([surround encoderBitrateForBudget:40000] == 29964);
    assert([highQuality encoderBitrateForBudget:499] == 0);
    assert([highQuality encoderBitrateForBudget:500] == 500); // Valid minimum budget clamps to host minimum (500 kbps).
    // Host max_bitrate-capped startup: proportional scaling without double audio+packet overhead deduction.
    ManualVideoBitrateBudget *limited = [[ManualVideoBitrateBudget alloc] initWithBudget:80000 encoderBitrate:50000 audioChannels:2];
    assert([limited encoderBitrateForBudget:80000] == 50000);
    assert([limited encoderBitrateForBudget:40000] == 25000);
    assert([limited encoderBitrateForBudget:1000] == 625);
    assert([limited encoderBitrateForBudget:500] == 500);
    ManualVideoBitrateBudget *heavilyLimited = [[ManualVideoBitrateBudget alloc] initWithBudget:100000 encoderBitrate:10000 audioChannels:6];
    assert([heavilyLimited encoderBitrateForBudget:100000] == 10000);
    assert([heavilyLimited encoderBitrateForBudget:50000] == 5000);
    assert([heavilyLimited encoderBitrateForBudget:2000] == 500);

    NSInteger savedBudget = 80000;
    for (NSUInteger connection = 0; connection < 2; connection++) {
        NSString *session = connection == 0 ? @"101" : @"102";
        __block ManualVideoSettings *current = Settings(2388, 1668, 120, savedBudget * 8 / 10 - 1012);
        __block ManualVideoSettings *pending = nil;
        __block NSUInteger posts = 0;
        __block ManualVideoFields committed = 0;
        __block NSInteger committedBudget = 0;
        NSMutableArray *scheduled = [NSMutableArray array];
        ManualVideoController *controller = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            if (settings) {
                assert([identifier isEqualToString:session]);
                assert(settings.width == 2388 && settings.height == 1668 && settings.frameRate == 120);
                posts++;
                pending = settings;
                done(Response(202, @"pending", session, current));
            } else {
                if (pending) { current = pending; pending = nil; }
                done(Response(200, posts ? @"applied" : @"idle", session, current));
            }
        } schedule:^(NSTimeInterval delay, void (^operation)(void)) { [scheduled addObject:[operation copy]]; }];
        controller.stateChanged = ^(ManualVideoController *state) {
            committed |= state.appliedFields;
            if (state.appliedFields & ManualVideoBitrate) committedBudget = state.appliedBitrateBudget;
        };
        [controller refreshWithBitrateBudget:savedBudget audioChannels:2];
        assert(posts == 0 && controller.state == ManualVideoReady);
        assert(controller.response.settings.bitrate != savedBudget);
        [controller refresh];
        assert(posts == 0 && committed == 0); // Discovery and sidebar refresh never change encoder bitrate.
        [controller requestSettings:current fields:ManualVideoBitrate bitrateBudget:savedBudget];
        assert(posts == 0); // Choosing the existing budget is a no-op.
        savedBudget = connection == 0 ? 40000 : 20000;
        [controller requestSettings:Settings(640, 360, 30, savedBudget) fields:ManualVideoBitrate bitrateBudget:savedBudget];
        assert(posts == 1 && controller.state == ManualVideoApplying && committed == 0);
        Drain(scheduled);
        assert(controller.state == ManualVideoReady && current.bitrate == savedBudget * 8 / 10 - 1012);
        assert(committed == ManualVideoBitrate && committedBudget == savedBudget);
        [controller refresh];
        assert(posts == 1);
        [controller cancel];
    }
    assert(savedBudget == 20000); // Stored budget never becomes the smaller encoder-only value.

    __block void (^queryReply)(ManualVideoResponse *);
    __block NSUInteger cancelledPosts = 0;
    ManualVideoController *cancelled = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
        if (settings) cancelledPosts++;
        else queryReply = [done copy];
    } schedule:nil];
    [cancelled refreshWithBitrateBudget:80000 audioChannels:2];
    [cancelled cancel];
    queryReply(Response(200, @"idle", @"105", Settings(1920, 1080, 60, 62988)));
    assert(cancelledPosts == 0 && !cancelled.available);
    queryReply = nil;
}

static void CheckResolutionNormalization(void) {
    NSInteger w = 0, h = 0;

    // Odd dimensions normalize down to even pixels so ManualVideoSettings.valid accepts them.
    assert(ManualVideoNormalizeResolution(2556, 1179, 256, 7680, YES, &w, &h));
    assert(w == 2556 && h == 1178);
    assert(Settings(w, h, 120, 20000).valid);

    // Portrait window dimensions normalize to landscape when forceLandscape is YES.
    assert(ManualVideoNormalizeResolution(1668, 2388, 256, 7680, YES, &w, &h));
    assert(w == 2388 && h == 1668);
    assert(Settings(w, h, 120, 20000).valid);

    assert(ManualVideoNormalizeResolution(1179, 2556, 256, 7680, YES, &w, &h));
    assert(w == 2556 && h == 1178);

    // Custom resolutions keep portrait orientation when requested, while still enforcing even pixels.
    assert(ManualVideoNormalizeResolution(1081, 1921, 256, 7680, NO, &w, &h));
    assert(w == 1080 && h == 1920);
    assert(Settings(w, h, 60, 10000).valid);

    // Clamping to min/max codec bounds and total 8K pixel cap.
    assert(ManualVideoNormalizeResolution(100, 150, 256, 7680, YES, &w, &h));
    assert(w == 256 && h == 256 && Settings(w, h, 60, 5000).valid);

    assert(ManualVideoNormalizeResolution(9999, 2160, 256, 7680, YES, &w, &h));
    assert(w == 7680 && h == 2160 && Settings(w, h, 60, 50000).valid);

    assert(ManualVideoNormalizeResolution(9999, 2160, 256, 4096, YES, &w, &h));
    assert(w == 4096 && h == 2160 && Settings(w, h, 60, 40000).valid);

    assert(ManualVideoNormalizeResolution(7680, 7680, 256, 7680, YES, &w, &h));
    assert(w == 5760 && h == 5760 && Settings(w, h, 60, 50000).valid);

    assert(ManualVideoNormalizeResolution(6500, 5200, 256, 7680, YES, &w, &h));
    assert((w % 2) == 0 && (h % 2) == 0 && Settings(w, h, 60, 50000).valid);

    // Invalid inputs fail cleanly with zero outputs.
    assert(!ManualVideoNormalizeResolution(0, 1080, 256, 7680, YES, &w, &h) && w == 0 && h == 0);
    assert(!ManualVideoNormalizeResolution(-1920, 1080, 256, 7680, YES, &w, &h) && w == 0 && h == 0);
    assert(!ManualVideoNormalizeResolution(NAN, 1080, 256, 7680, YES, &w, &h) && w == 0 && h == 0);
    assert(!ManualVideoNormalizeResolution(INFINITY, 1080, 256, 7680, YES, &w, &h) && w == 0 && h == 0);

    // Safe area normalization on iPhone 15 Pro (landscape & portrait) and iPad Pro 11" (landscape & portrait).
    assert(ManualVideoSafeAreaResolution(852, 393, 59, 59, 0, 21, 3.0, 7680, YES, &w, &h));
    assert(w == 2202 && h == 1178 && Settings(w, h, 120, 20000).valid);

    assert(ManualVideoSafeAreaResolution(393, 852, 0, 0, 59, 34, 3.0, 7680, YES, &w, &h));
    assert(w == 2276 && h == 1178 && Settings(w, h, 120, 20000).valid);

    assert(ManualVideoSafeAreaResolution(1194, 834, 0, 0, 0, 20, 2.0, 7680, YES, &w, &h));
    assert(w == 2388 && h == 1668 && Settings(w, h, 120, 20000).valid);

    assert(ManualVideoSafeAreaResolution(834, 1194, 0, 0, 24, 20, 2.0, 7680, YES, &w, &h));
    assert(w == 2300 && h == 1668 && Settings(w, h, 120, 20000).valid);

    assert(ManualVideoSafeAreaResolution(834, 1194, 0, 0, 24, 20, 2.0, 7680, NO, &w, &h));
    assert(w == 1668 && h == 2300 && Settings(w, h, 120, 20000).valid);

    assert(!ManualVideoSafeAreaResolution(300, 300, 200, 200, 0, 0, 2.0, 7680, YES, &w, &h) && w == 0 && h == 0);
    assert(!ManualVideoSafeAreaResolution(1194, 834, 0, 0, 0, 0, 0.0, 7680, YES, &w, &h) && w == 0 && h == 0);
}

static void CheckVideoDecoderHelpers(void) {
    // Stale parameter sets from an earlier IDR frame must be cleared before appending new ones.
    assert(!SLVideoShouldResetParameterSets(false, 0, 10));
    assert(!SLVideoShouldResetParameterSets(true, 10, 10));
    assert(SLVideoShouldResetParameterSets(true, 10, 11));
    assert(SLVideoShouldResetParameterSets(true, 100, 1));

    // Display layer must be recreated on failure OR resolution change, never on identical healthy IDR.
    assert(!SLVideoShouldReinitializeDisplayLayer(3840, 2160, 3840, 2160, false));
    assert(SLVideoShouldReinitializeDisplayLayer(3840, 2160, 3840, 2160, true));
    assert(SLVideoShouldReinitializeDisplayLayer(3840, 2160, 1920, 1080, false));
    assert(SLVideoShouldReinitializeDisplayLayer(1920, 1080, 2388, 1668, false));
    assert(!SLVideoShouldReinitializeDisplayLayer(1920, 1080, 0, 0, false));
    assert(SLVideoShouldReinitializeDisplayLayer(1920, 1080, 0, 0, true));

    // Start code validation prevents out-of-bounds reads on malformed parameter set NALUs.
    const uint8_t start3[] = {0x00, 0x00, 0x01, 0x67, 0x42};
    const uint8_t start3Exact4[] = {0x00, 0x00, 0x01, 0x67};
    const uint8_t start4[] = {0x00, 0x00, 0x00, 0x01, 0x67, 0x42};
    const uint8_t start4Exact5[] = {0x00, 0x00, 0x00, 0x01, 0x67};
    const uint8_t badShort[] = {0x00, 0x00, 0x01};
    const uint8_t badShort4[] = {0x00, 0x00, 0x00, 0x01};
    const uint8_t badPrefix[] = {0x01, 0x02, 0x03, 0x04, 0x05};
    assert(SLVideoParameterSetStartCodeLength(NULL, 10) == 0);
    assert(SLVideoParameterSetStartCodeLength(start3, -1) == 0);
    assert(SLVideoParameterSetStartCodeLength(start3, 0) == 0);
    assert(SLVideoParameterSetStartCodeLength(start3, sizeof(start3)) == 3);
    assert(SLVideoParameterSetStartCodeLength(start3Exact4, sizeof(start3Exact4)) == 3);
    assert(SLVideoParameterSetStartCodeLength(start4, sizeof(start4)) == 4);
    assert(SLVideoParameterSetStartCodeLength(start4Exact5, sizeof(start4Exact5)) == 4);
    assert(SLVideoParameterSetStartCodeLength(badShort, sizeof(badShort)) == 0);
    assert(SLVideoParameterSetStartCodeLength(badShort4, sizeof(badShort4)) == 0);
    assert(SLVideoParameterSetStartCodeLength(badPrefix, sizeof(badPrefix)) == 0);

    // Zero-length parameter set guard avoids UB VLA construction on incomplete IDR frames.
    assert(!SLVideoHasParameterSets(0));
    assert(SLVideoHasParameterSets(2));
    assert(SLVideoHasParameterSets(3));
}

int main(void) {
    @autoreleasepool {
        CheckOfficialBitrateBudget();
        CheckResolutionNormalization();
        CheckVideoDecoderHelpers();
        ManualVideoSettings *original = Settings(1920, 1080, 60, 9000);
        NSString *xml = @"<root version=\"1\" status_code=\"200\"><session_id>42</session_id><width>1920</width><height>1080</height><fps>60</fps><bitrate_kbps>9000</bitrate_kbps><status>idle</status></root>";
        assert(Parse(xml).validSession);
        assert([Parse(xml).settings isEqual:original]);
        assert(!Parse([xml stringByReplacingOccurrencesOfString:@"version=\"1\"" withString:@"version=\"2\""]).validSession);
        assert(!Parse([xml stringByReplacingOccurrencesOfString:@"<width>1920</width>" withString:@"<width>1920</width><width>1280</width>"]).validSession);
        assert(!Parse([xml stringByReplacingOccurrencesOfString:@"<fps>60</fps>" withString:@"<fps>60abc</fps>"]).validSession);
        assert(!Parse([xml stringByReplacingOccurrencesOfString:@"<session_id>42</session_id>" withString:@"<session_id>4294967296</session_id>"]).validSession);
        assert(!Parse([xml stringByReplacingOccurrencesOfString:@"<session_id>42</session_id>" withString:@"<session_id>٤٢</session_id>"]).validSession);
        assert(!Parse([xml substringToIndex:xml.length - 3]).validSession);
        assert(!Response(200, @"future", @"42", original).validSession);
        assert(!Response(200, @"idle", @"42", Settings(1921,1080,60,9000)).validSession);
        assert(!Settings(7680,7680,60,9000).valid);
        assert(!Settings(1920,1080,241,9000).valid);
        assert(!Settings(1920,1080,60,499).valid);
        assert(Settings(7680,4320,240,250000).valid);
        assert(Response(202, @"pending", @"4294967295", original).validSession);

        NSURLRequest *post = ManualVideoRequest([NSURL URLWithString:@"https://[::1]:47984/?uniqueid=legacy"], @"42", original);
        assert([post.HTTPMethod isEqualToString:@"POST"]);
        assert(post.timeoutInterval == 10);
        NSURLRequest *remotePost = ManualVideoRequestWithTimeout([NSURL URLWithString:@"https://100.64.1.9:47984"], @"42", original, 30);
        assert([remotePost.HTTPMethod isEqualToString:@"POST"] && remotePost.timeoutInterval == 30);
        NSURLRequest *fallbackTimeout = ManualVideoRequestWithTimeout([NSURL URLWithString:@"https://100.64.1.9:47984"], nil, nil, 0);
        assert([fallbackTimeout.HTTPMethod isEqualToString:@"GET"] && fallbackTimeout.timeoutInterval == 10);
        NSURLComponents *url = [NSURLComponents componentsWithURL:post.URL resolvingAgainstBaseURL:NO];
        assert([url.path isEqualToString:@"/sidelantern/v1/manual-video"]);
        assert(url.queryItems.count == 5);
        assert([ManualVideoRequest([NSURL URLWithString:@"https://host:47984"], nil, nil).HTTPMethod isEqualToString:@"GET"]);
        assert(!ManualVideoRequest([NSURL URLWithString:@"http://host"], @"42", original));
        assert(!ManualVideoRequest([NSURL URLWithString:@"https://host"], @"-1", original));

        NSString *modesXML = @"<root status_code=\"200\" version=\"1\" manual_video_version=\"1\"><mode id=\"primary\" available=\"0\" reason=\"capture_busy\"/><mode id=\"secondary\" available=\"0\" reason=\"capture_busy\"/><mode id=\"extend\" available=\"0\" reason=\"capture_busy\"/></root>";
        StreamModesResponse *modes = [[StreamModesResponse alloc] init];
        [modes populateWithData:[modesXML dataUsingEncoding:NSUTF8StringEncoding]];
        assert(modes.supportsManualVideo);
        [modes populateWithData:[[modesXML stringByReplacingOccurrencesOfString:@"manual_video_version=\"1\"" withString:@"manual_video_version=\"2\""] dataUsingEncoding:NSUTF8StringEncoding]];
        assert(modes.supportsDisplayModes && !modes.supportsManualVideo);

        NSMutableArray *scheduled = [[NSMutableArray alloc] init];
        NSMutableArray<ManualVideoSettings *> *posts = [[NSMutableArray alloc] init];
        __block ManualVideoSettings *current = original;
        __block ManualVideoSettings *pending = nil;
        __block NSUInteger pendingReads = 0;
        __block ManualVideoFields committed = 0;
        ManualVideoController *controller = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            if (settings) {
                assert([identifier isEqualToString:@"42"]);
                [posts addObject:settings]; pending = settings; pendingReads = 0;
                done(Response(202, @"pending", @"42", current));
            } else if (pending && pendingReads++ == 0) done(Response(200, @"pending", @"42", current));
            else {
                if (pending) { current = pending; pending = nil; }
                done(Response(200, posts.count ? @"applied" : @"idle", @"42", current));
            }
        } schedule:^(NSTimeInterval delay, void (^operation)(void)) { [scheduled addObject:[operation copy]]; }];
        controller.stateChanged = ^(ManualVideoController *state) { committed |= state.appliedFields; };
        [controller refresh]; assert(controller.available);
        [controller requestSettings:Settings(640,360,30,5500) fields:ManualVideoBitrate];
        assert(posts.count == 1 && posts[0].width == 1920 && posts[0].frameRate == 60);
        [controller requestSettings:Settings(640,360,30,5500) fields:ManualVideoBitrate];
        [controller requestSettings:Settings(1280,720,60,10000) fields:ManualVideoResolution];
        [controller requestSettings:Settings(1280,720,30,10000) fields:ManualVideoFrameRate];
        assert(controller.state == ManualVideoApplying && controller.response.settings.bitrate == 9000);
        Drain(scheduled);
        assert(posts.count == 2);
        assert([posts[1] isEqual:Settings(1280,720,30,5500)]);
        assert(controller.state == ManualVideoReady && committed == ManualVideoAll);

        __block BOOL submitted = NO;
        ManualVideoController *rejected = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            if (settings) { submitted = YES; done(Response(202,@"pending",@"42",original)); }
            else done(Response(200, submitted ? @"rejected" : @"idle", @"42", original));
        } schedule:^(NSTimeInterval delay, void (^operation)(void)) { [scheduled addObject:[operation copy]]; }];
        [rejected refresh];
        [rejected requestSettings:Settings(1920,1080,60,5000) fields:ManualVideoBitrate];
        Drain(scheduled);
        assert(rejected.state == ManualVideoFailed && rejected.available && [rejected.response.settings isEqual:original]);

        __block NSUInteger reads = 0, stalePosts = 0;
        ManualVideoController *stale = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            if (settings) stalePosts++;
            done(Response(200,@"idle", ++reads == 1 ? @"42" : @"43", original));
        } schedule:nil];
        [stale refresh]; [stale requestSettings:Settings(1920,1080,60,5000) fields:ManualVideoBitrate];
        assert(stale.state == ManualVideoUnavailable && stalePosts == 0);

        __block NSUInteger polls = 0;
        ManualVideoController *cancelled = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            polls++;
            done(Response(settings ? 202 : 200, settings ? @"pending" : @"idle", @"42", original));
        } schedule:^(NSTimeInterval delay, void (^operation)(void)) { [scheduled addObject:[operation copy]]; }];
        [cancelled refresh]; [cancelled requestSettings:Settings(1920,1080,60,5000) fields:ManualVideoBitrate];
        NSUInteger beforeCancel = polls;
        [cancelled cancel]; Drain(scheduled);
        assert(polls == beforeCancel && !cancelled.available);

        __block void (^lateReply)(ManualVideoResponse *);
        __block NSUInteger notifications = 0;
        ManualVideoController *inFlight = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            if (settings) lateReply = [done copy];
            else done(Response(200,@"idle",@"42",original));
        } schedule:nil];
        inFlight.stateChanged = ^(ManualVideoController *state) { notifications++; };
        [inFlight refresh]; [inFlight requestSettings:Settings(1920,1080,60,5000) fields:ManualVideoBitrate];
        NSUInteger beforeReply = notifications;
        [inFlight cancel]; lateReply(Response(202,@"pending",@"42",original));
        assert(notifications == beforeReply && !inFlight.available);
        lateReply = nil;

        ManualVideoController *limit = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            ManualVideoResponse *response = Response(settings ? 400 : 200,@"idle",@"42",original);
            if (settings) response = Parse([[[NSString alloc] initWithData:response.data encoding:NSUTF8StringEncoding]
                stringByReplacingOccurrencesOfString:@"</root>" withString:@"<reason>host_video_limit</reason></root>"]);
            done(response);
        } schedule:nil];
        [limit refresh]; [limit requestSettings:Settings(1920,1080,60,5000) fields:ManualVideoBitrate];
        assert(limit.state == ManualVideoFailed && limit.appliedFields == 0 && [limit.response.settings isEqual:original]);
        __block ManualVideoFields restoreCommits = 0;
        limit.stateChanged = ^(ManualVideoController *state) { restoreCommits |= state.appliedFields; };
        [limit refreshWithBitrateBudget:80000 audioChannels:2];
        [limit requestSettings:original fields:ManualVideoBitrate bitrateBudget:120000];
        assert(limit.state == ManualVideoFailed && restoreCommits == 0 && [limit.response.settings isEqual:original]);

        ManualVideoController *unsupported = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            assert(settings == nil);
            done(Parse(@"<root version=\"1\" status_code=\"404\"><status>no_manual_video_session</status></root>"));
        } schedule:nil];
        [unsupported refreshWithBitrateBudget:80000 audioChannels:2]; assert(unsupported.state == ManualVideoUnavailable && !unsupported.available);

        __block BOOL accepted = NO;
        __block NSUInteger timeoutPolls = 0;
        ManualVideoController *timeout = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            if (settings) accepted = YES;
            else if (accepted) timeoutPolls++;
            done(Response(settings ? 202 : 200, accepted ? @"pending" : @"idle", @"42", original));
        } schedule:^(NSTimeInterval delay, void (^operation)(void)) { [scheduled addObject:[operation copy]]; }];
        timeout.operationTimeout = 35;
        [timeout refresh]; [timeout requestSettings:Settings(1920,1080,60,5000) fields:ManualVideoBitrate];
        Drain(scheduled);
        assert(timeout.state == ManualVideoUnavailable && timeoutPolls == 140);

        // Two distinct budgets that clamp to the same 500 kbps encoder bitrate still trigger stateChanged sync without POSTing.
        __block NSUInteger clampPosts = 0;
        __block NSUInteger clampNotifications = 0;
        ManualVideoController *clampSync = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            if (settings) clampPosts++;
            done(Response(200, @"idle", @"42", Settings(1920, 1080, 60, 500)));
        } schedule:nil];
        [clampSync refreshWithBitrateBudget:10000 audioChannels:2];
        assert(clampSync.state == ManualVideoReady);
        clampSync.stateChanged = ^(ManualVideoController *state) { clampNotifications++; };
        [clampSync requestSettings:Settings(1920, 1080, 60, 1000) fields:ManualVideoBitrate bitrateBudget:1000];
        assert(clampPosts == 0 && clampNotifications == 1 && clampSync.state == ManualVideoReady);

        // Queueing a bitrate change while a sidebar refresh GET is still in flight transitions immediately to ManualVideoApplying.
        __block void (^pendingRefreshReply)(ManualVideoResponse *);
        __block NSUInteger queuedPosts = 0;
        __block NSInteger queuedAppliedBudget = 0;
        ManualVideoController *busyQueue = [[ManualVideoController alloc] initWithTransport:^(NSString *identifier, ManualVideoSettings *settings, void (^done)(ManualVideoResponse *)) {
            if (settings) {
                queuedPosts++;
                done(Response(202, @"pending", @"42", original));
            } else if (pendingRefreshReply == nil && queuedPosts == 0) {
                done(Response(200, @"idle", @"42", Settings(1920, 1080, 60, 10988))); // 15000 * 0.8 - 1012 = 10988
            } else if (queuedPosts == 0) {
                pendingRefreshReply = [done copy];
            } else {
                done(Response(200, @"applied", @"42", Settings(1920, 1080, 60, 6988))); // 10000 * 0.8 - 1012 = 6988
            }
        } schedule:^(NSTimeInterval delay, void (^operation)(void)) { [scheduled addObject:[operation copy]]; }];
        busyQueue.stateChanged = ^(ManualVideoController *state) {
            if (state.appliedFields & ManualVideoBitrate) queuedAppliedBudget = state.appliedBitrateBudget;
        };
        [busyQueue refreshWithBitrateBudget:15000 audioChannels:2];
        assert(busyQueue.state == ManualVideoReady);
        pendingRefreshReply = ^(ManualVideoResponse *r) {}; // sentinel so next GET pauses
        [busyQueue refresh];
        assert(busyQueue.state == ManualVideoLoading);
        [busyQueue requestSettings:Settings(1920, 1080, 60, 10000) fields:ManualVideoBitrate bitrateBudget:10000];
        assert(busyQueue.state == ManualVideoApplying && queuedPosts == 0);
        void (^resumeRefresh)(ManualVideoResponse *) = pendingRefreshReply;
        pendingRefreshReply = nil;
        resumeRefresh(Response(200, @"idle", @"42", Settings(1920, 1080, 60, 10988)));
        Drain(scheduled);
        assert(queuedPosts == 1 && busyQueue.state == ManualVideoReady && queuedAppliedBudget == 10000);

        puts("Manual video protocol and update-state checks passed");
    }
    return 0;
}
