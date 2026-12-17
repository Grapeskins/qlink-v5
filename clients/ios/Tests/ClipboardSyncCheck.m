#import <Foundation/Foundation.h>
#import "SLClipboardProtocol.h"
#import "SLClipboardSyncManager.h"
#import "StreamModesResponse.h"
#include <assert.h>

static NSData *JSONData(id obj) {
    return [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
}

static void WaitUntilImpl(BOOL (^predicate)(void), NSTimeInterval timeout, int line) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!predicate() && deadline.timeIntervalSinceNow > 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, true);
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
    if (!predicate()) {
        fprintf(stderr, "WaitUntil failed at line %d\n", line);
        assert(0);
    }
}
#define WaitUntil(pred, timeout) WaitUntilImpl((pred), (timeout), __LINE__)

static void CheckProtocol(void) {
    // 1. SHA-256 hex digest
    assert([SLClipboardSHA256HexForString(@"hello")
        isEqualToString:@"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"]);
    assert([SLClipboardSHA256HexForString(nil) isEqualToString:@""]);
    assert([SLClipboardSHA256HexForString(@"") isEqualToString:@""]);
    assert([SLClipboardSHA256HexForData(nil) isEqualToString:@""]);
    assert([SLClipboardSHA256HexForData(NSData.data)
        isEqualToString:@"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"]);
    NSString *utf8Hash = SLClipboardSHA256HexForString(@"你好剪贴板🚀");
    assert(utf8Hash.length == 64);
    assert([utf8Hash isEqualToString:utf8Hash.lowercaseString]);

    // 2. URL builder
    assert(SLClipboardURL([NSURL URLWithString:@"http://192.168.1.10:47984"], 0, NO) == nil);
    assert(SLClipboardURL([NSURL URLWithString:@"https://"], 0, NO) == nil);

    NSURL *base = [NSURL URLWithString:@"https://192.168.1.10:47984"];
    NSURL *plainURL = SLClipboardURL(base, 0, NO);
    assert([plainURL.absoluteString isEqualToString:@"https://192.168.1.10:47984/sidelantern/v1/clipboard"]);

    NSURL *metaURL = SLClipboardURL(base, 0, YES);
    assert([metaURL.absoluteString isEqualToString:@"https://192.168.1.10:47984/sidelantern/v1/clipboard?meta_only=1"]);

    NSURL *sinceURL = SLClipboardURL([NSURL URLWithString:@"https://[::1]:47984/ignored?old=1#frag"], 42, NO);
    assert([sinceURL.absoluteString isEqualToString:@"https://[::1]:47984/sidelantern/v1/clipboard?since=42"]);

    NSURL *bothURL = SLClipboardURL(base, 99, YES);
    assert([bothURL.absoluteString isEqualToString:@"https://192.168.1.10:47984/sidelantern/v1/clipboard?since=99&meta_only=1"]);

    // 3. GET & PUT request builders + 1 MiB validation
    NSURLRequest *getReq = SLClipboardGetRequest(base, 7, NO, 8.0);
    assert([getReq.HTTPMethod isEqualToString:@"GET"]);
    assert([getReq.URL.absoluteString isEqualToString:@"https://192.168.1.10:47984/sidelantern/v1/clipboard?since=7"]);
    assert([[getReq valueForHTTPHeaderField:@"Cache-Control"] isEqualToString:@"no-store"]);
    assert(getReq.cachePolicy == NSURLRequestReloadIgnoringLocalCacheData);

    SLClipboardPayloadValidationResult validation = SLClipboardPayloadValid;
    assert(SLClipboardEncodePutPayload(nil, &validation) == nil && validation == SLClipboardPayloadEmpty);
    assert(SLClipboardEncodePutPayload(@"", &validation) == nil && validation == SLClipboardPayloadEmpty);

    unichar nulChars[4] = {'a', 0, 'b', 'c'};
    NSString *withNul = [NSString stringWithCharacters:nulChars length:4];
    assert(SLClipboardEncodePutPayload(withNul, &validation) == nil && validation == SLClipboardPayloadInvalid);

    // Exact 1 MiB ASCII text succeeds
    NSMutableString *exactMax = [NSMutableString stringWithCapacity:SLClipboardMaxTextBytes];
    NSString *chunk1K = [@"" stringByPaddingToLength:1024 withString:@"a" startingAtIndex:0];
    for (NSUInteger i = 0; i < SLClipboardMaxTextBytes / 1024; i++) {
        [exactMax appendString:chunk1K];
    }
    assert([exactMax lengthOfBytesUsingEncoding:NSUTF8StringEncoding] == SLClipboardMaxTextBytes);
    NSData *exactPayload = SLClipboardEncodePutPayload(exactMax, &validation);
    assert(exactPayload != nil && validation == SLClipboardPayloadValid);

    // 1 MiB + 1 byte fails with TooLarge
    NSString *overMax = [exactMax stringByAppendingString:@"b"];
    assert(SLClipboardEncodePutPayload(overMax, &validation) == nil && validation == SLClipboardPayloadTooLarge);

    // Multibyte UTF-8 text: 350,000 Chinese chars = 1,050,000 bytes > 1,048,576 -> TooLarge
    NSMutableString *multiByteOver = [NSMutableString stringWithCapacity:350000];
    NSString *zhChunk = [@"" stringByPaddingToLength:1000 withString:@"中" startingAtIndex:0];
    for (NSUInteger i = 0; i < 350; i++) {
        [multiByteOver appendString:zhChunk];
    }
    assert([multiByteOver lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > SLClipboardMaxTextBytes);
    assert(SLClipboardEncodePutPayload(multiByteOver, &validation) == nil && validation == SLClipboardPayloadTooLarge);

    NSURLRequest *putReq = SLClipboardPutRequest(base, @"hello world", 10.0, &validation);
    assert(putReq != nil && validation == SLClipboardPayloadValid);
    assert([putReq.HTTPMethod isEqualToString:@"PUT"]);
    assert([[putReq valueForHTTPHeaderField:@"Content-Type"] isEqualToString:@"application/json; charset=utf-8"]);
    assert([[putReq valueForHTTPHeaderField:@"Cache-Control"] isEqualToString:@"no-store"]);
    NSDictionary *decodedPut = [NSJSONSerialization JSONObjectWithData:putReq.HTTPBody options:0 error:nil];
    assert([decodedPut[@"text"] isEqualToString:@"hello world"]);

    // 4. Response parsing
    NSString *helloHash = SLClipboardSHA256HexForString(@"hello");
    NSData *get200 = JSONData(@{
        @"version": @1,
        @"enabled": @YES,
        @"revision": @42,
        @"has_text": @YES,
        @"mime": @"text/plain; charset=utf-8",
        @"hash": helloHash,
        @"text": @"hello",
    });
    SLClipboardResponse *r200 = [SLClipboardResponse parseWithStatusCode:200 headers:nil data:get200 error:nil];
    assert(r200.valid && r200.statusCode == 200 && r200.revision == 42 && r200.enabled && r200.hasText);
    assert([r200.contentHash isEqualToString:helloHash] && [r200.text isEqualToString:@"hello"]);

    NSData *meta200 = JSONData(@{
        @"version": @1,
        @"enabled": @YES,
        @"revision": @42,
        @"has_text": @YES,
        @"hash": helloHash,
    });
    SLClipboardResponse *rMeta = [SLClipboardResponse parseWithStatusCode:200 headers:nil data:meta200 error:nil];
    assert(rMeta.valid && rMeta.revision == 42 && rMeta.hasText && rMeta.text == nil);

    NSData *put200 = JSONData(@{
        @"version": @1,
        @"enabled": @YES,
        @"revision": @43,
        @"hash": helloHash,
        @"applied": @YES,
    });
    SLClipboardResponse *rPut = [SLClipboardResponse parseWithStatusCode:200 headers:nil data:put200 error:nil];
    assert(rPut.valid && rPut.revision == 43 && rPut.applied && [rPut.contentHash isEqualToString:helloHash]);

    SLClipboardResponse *r304 = [SLClipboardResponse parseWithStatusCode:304
                                                                 headers:@{@"x-clipboard-revision": @"43"}
                                                                    data:nil
                                                                   error:nil];
    assert(r304.valid && r304.statusCode == 304 && r304.revision == 43 && r304.enabled);

    SLClipboardResponse *r403 = [SLClipboardResponse parseWithStatusCode:403
                                                                 headers:nil
                                                                    data:JSONData(@{@"error": @"clipboard_disabled", @"enabled": @NO})
                                                                   error:nil];
    assert(r403.valid && r403.statusCode == 403 && !r403.enabled && [r403.errorCode isEqualToString:@"clipboard_disabled"]);

    SLClipboardResponse *r404 = [SLClipboardResponse parseWithStatusCode:404 headers:nil data:nil error:nil];
    assert(r404.valid && r404.statusCode == 404 && !r404.enabled && [r404.errorCode isEqualToString:@"not_supported"]);

    SLClipboardResponse *r409 = [SLClipboardResponse parseWithStatusCode:409
                                                                 headers:nil
                                                                    data:JSONData(@{@"error": @"no_active_stream"})
                                                                   error:nil];
    assert(r409.valid && r409.statusCode == 409 && [r409.errorCode isEqualToString:@"no_active_stream"]);

    // Invalid JSON / bad version / boolean revision rejected
    assert(![SLClipboardResponse parseWithStatusCode:200 headers:nil data:JSONData(@{@"version": @2, @"revision": @1}) error:nil].valid);
    assert(![SLClipboardResponse parseWithStatusCode:200 headers:nil data:JSONData(@{@"version": @1, @"revision": @YES}) error:nil].valid);
    assert(![SLClipboardResponse parseWithStatusCode:200 headers:nil data:[@"not json" dataUsingEncoding:NSUTF8StringEncoding] error:nil].valid);
    NSError *netErr = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    SLClipboardResponse *rNet = [SLClipboardResponse parseWithStatusCode:0 headers:nil data:nil error:netErr];
    assert(!rNet.valid && [rNet.errorCode isEqualToString:@"network_error"]);
}

static void CheckStreamModesCapabilities(void) {
    NSString *withClipboardOn = @"<root status_code=\"200\" version=\"1\" manual_video_version=\"1\" clipboard_version=\"1\" clipboard_enabled=\"1\">"
        "<mode id=\"primary\" available=\"1\" reason=\"\"/>"
        "<mode id=\"secondary\" available=\"0\" reason=\"secondary_display_unavailable\"/>"
        "<mode id=\"extend\" available=\"1\" reason=\"\"/></root>";
    StreamModesResponse *r1 = [[StreamModesResponse alloc] init];
    [r1 populateWithData:[withClipboardOn dataUsingEncoding:NSUTF8StringEncoding]];
    assert(r1.supportsDisplayModes && r1.supportsManualVideo && r1.supportsClipboard && r1.clipboardEnabled);

    NSString *withClipboardOff = [withClipboardOn stringByReplacingOccurrencesOfString:@"clipboard_enabled=\"1\"" withString:@"clipboard_enabled=\"0\""];
    StreamModesResponse *r2 = [[StreamModesResponse alloc] init];
    [r2 populateWithData:[withClipboardOff dataUsingEncoding:NSUTF8StringEncoding]];
    assert(r2.supportsDisplayModes && r2.supportsClipboard && !r2.clipboardEnabled);

    NSString *legacy = @"<root status_code=\"200\" version=\"1\">"
        "<mode id=\"primary\" available=\"1\" reason=\"\"/>"
        "<mode id=\"secondary\" available=\"1\" reason=\"\"/>"
        "<mode id=\"extend\" available=\"1\" reason=\"\"/></root>";
    StreamModesResponse *r3 = [[StreamModesResponse alloc] init];
    [r3 populateWithData:[legacy dataUsingEncoding:NSUTF8StringEncoding]];
    assert(r3.supportsDisplayModes && !r3.supportsClipboard && !r3.clipboardEnabled);
}

static void CheckSettingsDefaults(void) {
    NSString *suite = [@"SideLantern.ClipboardCheck." stringByAppendingString:NSUUID.UUID.UUIDString];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    assert([SLClipboardSyncManager isClipboardSyncEnabledInUserDefaults:defaults] == YES);
    [SLClipboardSyncManager setClipboardSyncEnabled:NO inUserDefaults:defaults];
    assert([SLClipboardSyncManager isClipboardSyncEnabledInUserDefaults:defaults] == NO);
    [SLClipboardSyncManager setClipboardSyncEnabled:YES inUserDefaults:defaults];
    assert([SLClipboardSyncManager isClipboardSyncEnabledInUserDefaults:defaults] == YES);
    [defaults removePersistentDomainForName:suite];
}

static void CheckBaselineHostToIOSAndExplicitSend(void) {
    __block uint64_t hostRev = 10;
    __block NSString *hostText = @"pre-existing host text";
    __block NSUInteger getCount = 0;
    __block NSUInteger baselineCalls = 0;
    __block NSUInteger notModifiedCalls = 0;
    __block NSUInteger putCount = 0;
    __block NSUInteger readerCalls = 0;
    __block NSString *localPasteboard = @"initial ios pasteboard";
    NSMutableArray<NSString *> *writtenTexts = [NSMutableArray array];

    SLClipboardSyncManager *manager = [[SLClipboardSyncManager alloc] initWithTransport:^SLClipboardCancelBlock _Nullable(
        NSString *method, uint64_t sinceRevision, BOOL metaOnly, NSString * _Nullable text, void (^completion)(SLClipboardResponse *)) {
        if ([method isEqualToString:@"GET"]) {
            getCount++;
            if (metaOnly) {
                baselineCalls++;
                assert(sinceRevision == 0);
                NSData *body = JSONData(@{
                    @"version": @1,
                    @"enabled": @YES,
                    @"revision": @(hostRev),
                    @"has_text": hostText.length > 0 ? @YES : @NO,
                    @"hash": SLClipboardSHA256HexForString(hostText),
                });
                completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
                return nil;
            }
            if (sinceRevision > 0 && sinceRevision == hostRev) {
                notModifiedCalls++;
                completion([SLClipboardResponse parseWithStatusCode:304
                                                            headers:@{@"X-Clipboard-Revision": @(hostRev).stringValue}
                                                               data:nil
                                                              error:nil]);
                return nil;
            }
            NSData *body = JSONData(@{
                @"version": @1,
                @"enabled": @YES,
                @"revision": @(hostRev),
                @"has_text": hostText.length > 0 ? @YES : @NO,
                @"hash": SLClipboardSHA256HexForString(hostText),
                @"text": hostText ?: @"",
            });
            completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
            return nil;
        } else {
            putCount++;
            assert([method isEqualToString:@"PUT"]);
            NSString *incomingHash = SLClipboardSHA256HexForString(text);
            NSString *currentHash = SLClipboardSHA256HexForString(hostText);
            BOOL applied = ![incomingHash isEqualToString:currentHash];
            if (applied) {
                hostText = [text copy];
                hostRev++;
            }
            NSData *body = JSONData(@{
                @"version": @1,
                @"enabled": @YES,
                @"revision": @(hostRev),
                @"hash": incomingHash,
                @"applied": @(applied),
            });
            completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
            return nil;
        }
    } pasteboardWriter:^(NSString *text) {
        [writtenTexts addObject:text];
        localPasteboard = text;
    } pasteboardReader:^NSString * _Nullable {
        readerCalls++;
        return localPasteboard;
    } callbackQueue:dispatch_get_main_queue()];

    manager.pollInterval = 0.02;
    manager.disabledBackoffInterval = 0.08;

    // 1. Start: baseline priming must NOT clobber local pasteboard, and must NEVER read pasteboard.
    [manager start];
    WaitUntil(^BOOL { return baselineCalls == 1 && notModifiedCalls >= 2; }, 2.0);
    assert(manager.state == SLClipboardSyncStateRunning);
    assert(manager.lastHostRevision == 10);
    assert(writtenTexts.count == 0);
    assert([localPasteboard isEqualToString:@"initial ios pasteboard"]);
    assert(readerCalls == 0); // Background polling MUST NEVER read UIPasteboard!

    // 2. Host copies new text -> automatically synced to iOS pasteboard once (anti-loop prevents duplicate write).
    hostText = @"copied on mac host";
    hostRev = 11;
    WaitUntil(^BOOL { return writtenTexts.count == 1; }, 2.0);
    assert([writtenTexts.firstObject isEqualToString:@"copied on mac host"]);
    assert(manager.lastHostRevision == 11);
    assert([manager.lastAppliedHash isEqualToString:SLClipboardSHA256HexForString(@"copied on mac host")]);
    assert(readerCalls == 0);

    // Wait a couple more polls with same rev -> no duplicate writes, still 0 reads.
    NSUInteger pollsBefore = getCount;
    WaitUntil(^BOOL { return getCount >= pollsBefore + 2; }, 2.0);
    assert(writtenTexts.count == 1);
    assert(readerCalls == 0);

    // 3. Explicit iOS -> Host send updates lastHostRevision & lastSentHash, preventing echo loop!
    __block BOOL sendDone = NO;
    __block SLClipboardSendResult sendResult = SLClipboardSendResultFailed;
    [manager sendTextToHost:@"typed on iphone" completion:^(SLClipboardSendResult result) {
        sendResult = result;
        sendDone = YES;
    }];
    WaitUntil(^BOOL { return sendDone; }, 2.0);
    assert(sendResult == SLClipboardSendResultSent);
    assert(putCount == 1);
    assert(manager.lastHostRevision == 12);
    assert([manager.lastSentHash isEqualToString:SLClipboardSHA256HexForString(@"typed on iphone")]);
    assert([hostText isEqualToString:@"typed on iphone"]);
    assert(readerCalls == 0);

    // Wait several poll ticks: next poll gets 304 and even if host returned same text, anti-loop blocks write.
    NSUInteger nmBefore = notModifiedCalls;
    WaitUntil(^BOOL { return notModifiedCalls >= nmBefore + 2; }, 2.0);
    assert(writtenTexts.count == 1); // Zero echo!

    // Sending identical text again returns Unchanged.
    sendDone = NO;
    [manager sendTextToHost:@"typed on iphone" completion:^(SLClipboardSendResult result) {
        sendResult = result;
        sendDone = YES;
    }];
    WaitUntil(^BOOL { return sendDone; }, 2.0);
    assert(sendResult == SLClipboardSendResultUnchanged);

    // Sending empty / >1 MiB rejected locally without network PUT.
    NSUInteger putsBeforeValidation = putCount;
    sendDone = NO;
    [manager sendTextToHost:@"" completion:^(SLClipboardSendResult result) {
        sendResult = result;
        sendDone = YES;
    }];
    WaitUntil(^BOOL { return sendDone; }, 2.0);
    assert(sendResult == SLClipboardSendResultEmpty && putCount == putsBeforeValidation);

    // 4. Explicit user-initiated pasteboard read invokes pasteboardReader ONCE and pushes to host.
    localPasteboard = @"explicit user pasteboard";
    sendDone = NO;
    [manager sendCurrentPasteboardToHostWithCompletion:^(SLClipboardSendResult result) {
        sendResult = result;
        sendDone = YES;
    }];
    WaitUntil(^BOOL { return sendDone; }, 2.0);
    assert(sendResult == SLClipboardSendResultSent);
    assert(readerCalls == 1);
    assert([hostText isEqualToString:@"explicit user pasteboard"]);
    assert(manager.lastHostRevision == 13);

    // 5. Pause & Resume preserves revision and pauses polling cleanly.
    [manager pause];
    WaitUntil(^BOOL { return manager.state == SLClipboardSyncStatePaused; }, 2.0);
    NSUInteger countAtPause = getCount;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.08]];
    assert(getCount == countAtPause);
    assert(manager.lastHostRevision == 13);

    hostText = @"copied while paused";
    hostRev = 14;
    [manager resume];
    WaitUntil(^BOOL { return writtenTexts.count == 2; }, 2.0);
    assert([writtenTexts[1] isEqualToString:@"copied while paused"]);
    assert(readerCalls == 1);

    __block NSUInteger cleanupCount = 0;
    manager.cleanupHandler = ^{ cleanupCount++; };
    [manager invalidate];
    WaitUntil(^BOOL { return manager.state == SLClipboardSyncStateStopped && cleanupCount == 1; }, 2.0);
    [manager invalidate];
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
    assert(cleanupCount == 1);
}

static void CheckStatusTransitions403_409_404(void) {
    __block NSInteger mode = 403; // Start with 403 clipboard_disabled
    __block NSUInteger polls = 0;
    __block NSUInteger readerCalls = 0;

    SLClipboardSyncManager *manager = [[SLClipboardSyncManager alloc] initWithTransport:^SLClipboardCancelBlock _Nullable(
        NSString *method, uint64_t sinceRevision, BOOL metaOnly, NSString * _Nullable text, void (^completion)(SLClipboardResponse *)) {
        (void)method; (void)sinceRevision; (void)metaOnly; (void)text;
        polls++;
        if (mode == 403) {
            completion([SLClipboardResponse parseWithStatusCode:403
                                                        headers:nil
                                                           data:JSONData(@{@"error": @"clipboard_disabled", @"enabled": @NO})
                                                          error:nil]);
        } else if (mode == 409) {
            completion([SLClipboardResponse parseWithStatusCode:409
                                                        headers:nil
                                                           data:JSONData(@{@"error": @"no_active_stream"})
                                                          error:nil]);
        } else if (mode == 404) {
            completion([SLClipboardResponse parseWithStatusCode:404 headers:nil data:nil error:nil]);
        } else {
            completion([SLClipboardResponse parseWithStatusCode:200
                                                        headers:nil
                                                           data:JSONData(@{
                                                               @"version": @1,
                                                               @"enabled": @YES,
                                                               @"revision": @5,
                                                               @"has_text": @NO,
                                                               @"hash": @"",
                                                           })
                                                          error:nil]);
        }
        return nil;
    } pasteboardWriter:^(NSString *text) {
        (void)text;
    } pasteboardReader:^NSString * _Nullable {
        readerCalls++;
        return @"never read";
    } callbackQueue:dispatch_get_main_queue()];

    manager.pollInterval = 0.02;
    manager.disabledBackoffInterval = 0.12;

    // 403 -> HostDisabled + slowed backoff interval
    [manager start];
    WaitUntil(^BOOL { return manager.state == SLClipboardSyncStateHostDisabled; }, 2.0);
    assert(manager.currentPollInterval >= 0.11);

    // Host re-enables -> recovers automatically to Running + normal pollInterval
    mode = 200;
    WaitUntil(^BOOL { return manager.state == SLClipboardSyncStateRunning; }, 2.0);
    assert(manager.currentPollInterval <= 0.03);

    // 409 -> transient retry on next tick without stopping
    mode = 409;
    NSUInteger pollsAt409 = polls;
    WaitUntil(^BOOL { return polls >= pollsAt409 + 2; }, 2.0);
    assert(manager.state == SLClipboardSyncStateRunning);

    // 404 -> Unsupported and cleanly stops polling
    mode = 404;
    WaitUntil(^BOOL { return manager.state == SLClipboardSyncStateUnsupported; }, 2.0);
    NSUInteger pollsAt404 = polls;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    assert(polls == pollsAt404);
    assert(readerCalls == 0);

    // Explicit PUT when host returns 404 -> SLClipboardSendResultUnsupported
    __block BOOL done = NO;
    __block SLClipboardSendResult putResult = SLClipboardSendResultSent;
    [manager sendTextToHost:@"hello" completion:^(SLClipboardSendResult result) {
        putResult = result;
        done = YES;
    }];
    WaitUntil(^BOOL { return done; }, 2.0);
    assert(putResult == SLClipboardSendResultUnsupported);
    [manager invalidate];
}

static void CheckLocalizationKeys(void) {
    NSString *sourcePath = @(__FILE__);
    NSString *iosRoot = [[sourcePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *enPath = [iosRoot stringByAppendingPathComponent:@"Limelight/en.lproj/StreamTarget.strings"];
    NSString *zhPath = [iosRoot stringByAppendingPathComponent:@"Limelight/zh-Hans.lproj/StreamTarget.strings"];
    NSDictionary *en = [NSDictionary dictionaryWithContentsOfFile:enPath];
    NSDictionary *zh = [NSDictionary dictionaryWithContentsOfFile:zhPath];
    assert(en != nil && zh != nil);

    NSArray<NSString *> *requiredKeys = @[
        @"clipboard.title",
        @"clipboard.description",
        @"clipboard.send_to_host",
        @"clipboard.sending",
        @"clipboard.status.sent",
        @"clipboard.status.unchanged",
        @"clipboard.status.empty",
        @"clipboard.status.too_large",
        @"clipboard.status.invalid",
        @"clipboard.status.host_disabled",
        @"clipboard.status.unsupported",
        @"clipboard.status.no_active_stream",
        @"clipboard.status.failed",
    ];
    for (NSString *key in requiredKeys) {
        assert([en[key] isKindOfClass:NSString.class] && [en[key] length] > 0);
        assert([zh[key] isKindOfClass:NSString.class] && [zh[key] length] > 0);
    }
}

static void CheckStaleInFlightGetAfterPutAndLocalHashVerification(void) {
    __block uint64_t hostRev = 10;
    __block NSString *hostText = @"baseline-host";
    __block NSUInteger getCount = 0;
    __block NSUInteger readerCalls = 0;
    __block BOOL holdNextNormalGet = YES;
    __block void (^heldGetCompletion)(SLClipboardResponse *) = nil;
    __block BOOL sendStaleLowerRevOnNextGet = NO;
    __block BOOL sendEchoWithBogusHashOnNextGet = NO;
    __block BOOL sendNewTextWithBogusHashOnNextGet = NO;
    NSMutableArray<NSString *> *writtenTexts = [NSMutableArray array];

    SLClipboardSyncManager *manager = [[SLClipboardSyncManager alloc] initWithTransport:^SLClipboardCancelBlock _Nullable(
        NSString *method, uint64_t sinceRevision, BOOL metaOnly, NSString * _Nullable text, void (^completion)(SLClipboardResponse *)) {
        if ([method isEqualToString:@"GET"]) {
            getCount++;
            if (metaOnly) {
                NSData *body = JSONData(@{
                    @"version": @1,
                    @"enabled": @YES,
                    @"revision": @(hostRev),
                    @"has_text": @YES,
                    @"hash": SLClipboardSHA256HexForString(hostText).uppercaseString,
                });
                completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
                return nil;
            }
            if (holdNextNormalGet) {
                holdNextNormalGet = NO;
                heldGetCompletion = [completion copy];
                return nil;
            }
            if (sendStaleLowerRevOnNextGet) {
                sendStaleLowerRevOnNextGet = NO;
                NSData *body = JSONData(@{
                    @"version": @1,
                    @"enabled": @YES,
                    @"revision": @9,
                    @"has_text": @YES,
                    @"hash": SLClipboardSHA256HexForString(@"older-rev-text"),
                    @"text": @"older-rev-text",
                });
                completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
                return nil;
            }
            if (sendEchoWithBogusHashOnNextGet) {
                sendEchoWithBogusHashOnNextGet = NO;
                NSData *body = JSONData(@{
                    @"version": @1,
                    @"enabled": @YES,
                    @"revision": @12,
                    @"has_text": @YES,
                    @"hash": @"BOGUS_UPPERCASE_SERVER_HASH",
                    @"text": @"ios-fresh",
                });
                completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
                return nil;
            }
            if (sendNewTextWithBogusHashOnNextGet) {
                sendNewTextWithBogusHashOnNextGet = NO;
                NSData *body = JSONData(@{
                    @"version": @1,
                    @"enabled": @YES,
                    @"revision": @13,
                    @"has_text": @YES,
                    @"hash": @"ANOTHER_BOGUS_SERVER_HASH",
                    @"text": @"host-after-bogus",
                });
                completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
                return nil;
            }
            completion([SLClipboardResponse parseWithStatusCode:304
                                                        headers:@{@"X-Clipboard-Revision": @(sinceRevision > hostRev ? sinceRevision : hostRev).stringValue}
                                                           data:nil
                                                          error:nil]);
            return nil;
        } else {
            hostText = [text copy];
            hostRev = 11;
            NSData *body = JSONData(@{
                @"version": @1,
                @"enabled": @YES,
                @"revision": @(hostRev),
                @"hash": @"UPPERCASE_WRONG_PUT_HASH",
                @"applied": @YES,
            });
            completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
            return nil;
        }
    } pasteboardWriter:^(NSString *text) {
        [writtenTexts addObject:text];
    } pasteboardReader:^NSString * _Nullable {
        readerCalls++;
        return @"never-read";
    } callbackQueue:dispatch_get_main_queue()];

    manager.pollInterval = 0.02;
    [manager start];
    // Wait until the first post-baseline GET is in flight and held.
    WaitUntil(^BOOL { return heldGetCompletion != nil; }, 2.0);
    assert(manager.lastHostRevision == 10);

    // Issue PUT while GET is in flight.
    __block BOOL sendDone = NO;
    __block SLClipboardSendResult sendResult = SLClipboardSendResultFailed;
    [manager sendTextToHost:@"ios-fresh" completion:^(SLClipboardSendResult result) {
        sendResult = result;
        sendDone = YES;
    }];
    WaitUntil(^BOOL { return sendDone; }, 2.0);
    assert(sendResult == SLClipboardSendResultSent);
    assert(manager.lastHostRevision == 11);
    assert([manager.lastSentHash isEqualToString:SLClipboardSHA256HexForString(@"ios-fresh")]);

    // Now complete the older in-flight GET with stale pre-PUT text (even at rev 10 or rev 11).
    void (^completeStaleGet)(SLClipboardResponse *) = heldGetCompletion;
    heldGetCompletion = nil;
    NSData *staleBody = JSONData(@{
        @"version": @1,
        @"enabled": @YES,
        @"revision": @10,
        @"has_text": @YES,
        @"hash": SLClipboardSHA256HexForString(@"stale-host-text"),
        @"text": @"stale-host-text",
    });
    completeStaleGet([SLClipboardResponse parseWithStatusCode:200 headers:nil data:staleBody error:nil]);

    // Wait for polling to continue cleanly; stale GET must NOT clobber pasteboard or regress revision.
    NSUInteger getsBefore = getCount;
    WaitUntil(^BOOL { return getCount >= getsBefore + 1; }, 2.0);
    assert(writtenTexts.count == 0);
    assert(manager.lastHostRevision == 11);

    // Out-of-order GET with revision < _lastHostRevision must be ignored.
    sendStaleLowerRevOnNextGet = YES;
    getsBefore = getCount;
    WaitUntil(^BOOL { return !sendStaleLowerRevOnNextGet && getCount >= getsBefore + 2; }, 2.0);
    assert(writtenTexts.count == 0);
    assert(manager.lastHostRevision == 11);

    // Server returns our sent text with bogus hash -> local SHA-256 still prevents echo.
    sendEchoWithBogusHashOnNextGet = YES;
    getsBefore = getCount;
    WaitUntil(^BOOL { return !sendEchoWithBogusHashOnNextGet && getCount >= getsBefore + 2; }, 2.0);
    assert(writtenTexts.count == 0);
    assert(manager.lastHostRevision == 12);

    // Server returns genuinely new text with bogus hash -> applied, and lastAppliedHash is local SHA-256.
    sendNewTextWithBogusHashOnNextGet = YES;
    WaitUntil(^BOOL { return writtenTexts.count == 1; }, 2.0);
    assert([writtenTexts[0] isEqualToString:@"host-after-bogus"]);
    assert(manager.lastHostRevision == 13);
    assert([manager.lastAppliedHash isEqualToString:SLClipboardSHA256HexForString(@"host-after-bogus")]);
    assert(readerCalls == 0);

    [manager invalidate];
}

static void CheckRecopyABABothDirections(void) {
    __block uint64_t hostRev = 10;
    __block NSString *hostText = @"initial-host";
    __block NSUInteger readerCalls = 0;
    NSMutableArray<NSString *> *writtenTexts = [NSMutableArray array];

    SLClipboardSyncManager *manager = [[SLClipboardSyncManager alloc] initWithTransport:^SLClipboardCancelBlock _Nullable(
        NSString *method, uint64_t sinceRevision, BOOL metaOnly, NSString * _Nullable text, void (^completion)(SLClipboardResponse *)) {
        if ([method isEqualToString:@"GET"]) {
            if (metaOnly) {
                NSData *body = JSONData(@{
                    @"version": @1,
                    @"enabled": @YES,
                    @"revision": @(hostRev),
                    @"has_text": @YES,
                    @"hash": SLClipboardSHA256HexForString(hostText),
                });
                completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
                return nil;
            }
            if (sinceRevision > 0 && sinceRevision == hostRev) {
                completion([SLClipboardResponse parseWithStatusCode:304
                                                            headers:@{@"X-Clipboard-Revision": @(hostRev).stringValue}
                                                               data:nil
                                                              error:nil]);
                return nil;
            }
            NSData *body = JSONData(@{
                @"version": @1,
                @"enabled": @YES,
                @"revision": @(hostRev),
                @"has_text": @YES,
                @"hash": SLClipboardSHA256HexForString(hostText),
                @"text": hostText,
            });
            completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
            return nil;
        } else {
            hostText = [text copy];
            hostRev++;
            NSData *body = JSONData(@{
                @"version": @1,
                @"enabled": @YES,
                @"revision": @(hostRev),
                @"hash": SLClipboardSHA256HexForString(text),
                @"applied": @YES,
            });
            completion([SLClipboardResponse parseWithStatusCode:200 headers:nil data:body error:nil]);
            return nil;
        }
    } pasteboardWriter:^(NSString *text) {
        [writtenTexts addObject:text];
    } pasteboardReader:^NSString * _Nullable {
        readerCalls++;
        return @"never-read";
    } callbackQueue:dispatch_get_main_queue()];

    manager.pollInterval = 0.02;
    [manager start];
    WaitUntil(^BOOL { return manager.lastHostRevision == 10; }, 2.0);

    // Sequence 1: A (iOS -> Host) -> B (Host -> iOS) -> A (Host -> iOS)
    __block BOOL sendDone = NO;
    [manager sendTextToHost:@"A" completion:^(SLClipboardSendResult result) {
        assert(result == SLClipboardSendResultSent);
        sendDone = YES;
    }];
    WaitUntil(^BOOL { return sendDone; }, 2.0);
    assert(manager.lastHostRevision == 11);
    assert([manager.lastSentHash isEqualToString:SLClipboardSHA256HexForString(@"A")]);
    assert(manager.lastAppliedHash == nil);

    hostText = @"B";
    hostRev = 12;
    WaitUntil(^BOOL { return writtenTexts.count == 1; }, 2.0);
    assert([writtenTexts[0] isEqualToString:@"B"]);
    assert(manager.lastSentHash == nil);
    assert([manager.lastAppliedHash isEqualToString:SLClipboardSHA256HexForString(@"B")]);

    hostText = @"A";
    hostRev = 13;
    WaitUntil(^BOOL { return writtenTexts.count == 2; }, 2.0);
    assert([writtenTexts[1] isEqualToString:@"A"]);
    assert([manager.lastAppliedHash isEqualToString:SLClipboardSHA256HexForString(@"A")]);

    // Sequence 2: B (Host -> iOS) -> C (iOS -> Host) -> B (Host -> iOS)
    hostText = @"B";
    hostRev = 14;
    WaitUntil(^BOOL { return writtenTexts.count == 3; }, 2.0);
    assert([writtenTexts[2] isEqualToString:@"B"]);

    sendDone = NO;
    [manager sendTextToHost:@"C" completion:^(SLClipboardSendResult result) {
        assert(result == SLClipboardSendResultSent);
        sendDone = YES;
    }];
    WaitUntil(^BOOL { return sendDone; }, 2.0);
    assert(manager.lastHostRevision == 15);
    assert(manager.lastAppliedHash == nil);
    assert([manager.lastSentHash isEqualToString:SLClipboardSHA256HexForString(@"C")]);

    hostText = @"B";
    hostRev = 16;
    WaitUntil(^BOOL { return writtenTexts.count == 4; }, 2.0);
    assert([writtenTexts[3] isEqualToString:@"B"]);
    assert(readerCalls == 0);

    [manager invalidate];
}

int main(void) {
    @autoreleasepool {
        CheckProtocol();
        CheckStreamModesCapabilities();
        CheckSettingsDefaults();
        CheckBaselineHostToIOSAndExplicitSend();
        CheckStatusTransitions403_409_404();
        CheckStaleInFlightGetAfterPutAndLocalHashVerification();
        CheckRecopyABABothDirections();
        CheckLocalizationKeys();
        puts("Clipboard sync protocol, state machine, anti-loop, and localization checks passed.");
    }
    return 0;
}
