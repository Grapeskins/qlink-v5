#import <Foundation/Foundation.h>
#import "SLTextInputSender.h"
#include <assert.h>

static void Require(BOOL condition, NSString *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message.UTF8String);
        exit(1);
    }
}

static void CheckUtf8Chunking(void) {
    Require(SLTextInputMaxUtf8ChunkBytes == 28, @"SLTextInputMaxUtf8ChunkBytes must be 28 (< 32)");

    // Empty line
    Require([SLTextInputSender splitLineIntoUtf8Chunks:@""].count == 0, @"Empty line should yield 0 chunks");

    // Pure ASCII around 28-byte boundary
    NSString *ascii28 = @"1234567890123456789012345678";
    NSArray<NSString *> *chunks28 = [SLTextInputSender splitLineIntoUtf8Chunks:ascii28];
    Require(chunks28.count == 1 && [chunks28[0] isEqualToString:ascii28], @"28-byte ASCII should stay 1 chunk");

    NSString *ascii60 = @"abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    NSArray<NSString *> *chunks60 = [SLTextInputSender splitLineIntoUtf8Chunks:ascii60];
    Require(chunks60.count == 3, @"62-byte ASCII should split into 3 chunks");
    for (NSString *chunk in chunks60) {
        NSUInteger bytes = [chunk lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        Require(bytes > 0 && bytes <= 28, @"ASCII chunk exceeded 28 bytes");
    }
    Require([[chunks60 componentsJoinedByString:@""] isEqualToString:ascii60], @"ASCII round-trip mismatch");

    // 3-byte CJK characters: 10 chars = 30 bytes -> 9 chars (27 bytes) + 1 char (3 bytes)
    NSString *cjk10 = @"一二三四五六七八九十";
    NSArray<NSString *> *cjkChunks = [SLTextInputSender splitLineIntoUtf8Chunks:cjk10];
    Require(cjkChunks.count == 2, @"10 CJK chars (30 bytes) must split into 2 chunks");
    Require([cjkChunks[0] isEqualToString:@"一二三四五六七八九"], @"First CJK chunk should hold 9 chars (27 bytes)");
    Require([cjkChunks[1] isEqualToString:@"十"], @"Second CJK chunk should hold 1 char (3 bytes)");
    for (NSString *chunk in cjkChunks) {
        NSData *utf8 = [chunk dataUsingEncoding:NSUTF8StringEncoding];
        Require(utf8 != nil && utf8.length <= 28, @"CJK chunk UTF-8 invalid or > 28 bytes");
        NSString *decoded = [[NSString alloc] initWithData:utf8 encoding:NSUTF8StringEncoding];
        Require([decoded isEqualToString:chunk], @"CJK chunk failed UTF-8 round-trip");
    }

    // 4-byte emoji surrogate pairs: 8 emojis = 32 bytes -> 7 emojis (28 bytes) + 1 emoji (4 bytes)
    NSString *emojis8 = @"🚀🚀🚀🚀🚀🚀🚀🚀";
    NSArray<NSString *> *emojiChunks = [SLTextInputSender splitLineIntoUtf8Chunks:emojis8];
    Require(emojiChunks.count == 2, @"8 4-byte emojis (32 bytes) must split into 2 chunks");
    Require([emojiChunks[0] lengthOfBytesUsingEncoding:NSUTF8StringEncoding] == 28, @"First emoji chunk should be 28 bytes (7 emojis)");
    Require([emojiChunks[1] lengthOfBytesUsingEncoding:NSUTF8StringEncoding] == 4, @"Second emoji chunk should be 4 bytes (1 emoji)");
    Require([[emojiChunks componentsJoinedByString:@""] isEqualToString:emojis8], @"Emoji round-trip mismatch");

    // Mixed ASCII + CJK + 4-byte emoji right on boundary
    // 26 ASCII bytes + 3-byte CJK = 29 bytes -> must split cleanly at 26 + 3
    NSString *mixedCjk = @"abcdefghijklmnopqrstuvwxyz中";
    NSArray<NSString *> *mixedCjkChunks = [SLTextInputSender splitLineIntoUtf8Chunks:mixedCjk];
    Require(mixedCjkChunks.count == 2, @"26 ASCII + 3-byte CJK must split into 2 chunks");
    Require([mixedCjkChunks[0] isEqualToString:@"abcdefghijklmnopqrstuvwxyz"], @"Mixed CJK chunk 0 mismatch");
    Require([mixedCjkChunks[1] isEqualToString:@"中"], @"Mixed CJK chunk 1 mismatch");

    // 25 ASCII bytes + 4-byte emoji = 29 bytes -> must split cleanly at 25 + 4
    NSString *mixedEmoji = @"abcdefghijklmnopqrstuvwxy🚀";
    NSArray<NSString *> *mixedEmojiChunks = [SLTextInputSender splitLineIntoUtf8Chunks:mixedEmoji];
    Require(mixedEmojiChunks.count == 2, @"25 ASCII + 4-byte emoji must split into 2 chunks");
    Require([mixedEmojiChunks[0] isEqualToString:@"abcdefghijklmnopqrstuvwxy"], @"Mixed emoji chunk 0 mismatch");
    Require([mixedEmojiChunks[1] isEqualToString:@"🚀"], @"Mixed emoji chunk 1 mismatch");

    // Flag emojis (8 bytes each) and ZWJ family emoji (25 bytes)
    NSString *complexEmojis = @"🇨🇳🇨🇳🇨🇳🇨🇳👨‍👩‍👧‍👦你好世界🚀";
    NSArray<NSString *> *complexChunks = [SLTextInputSender splitLineIntoUtf8Chunks:complexEmojis];
    Require(complexChunks.count >= 3, @"Complex emoji string should split cleanly");
    for (NSString *chunk in complexChunks) {
        NSData *utf8 = [chunk dataUsingEncoding:NSUTF8StringEncoding];
        Require(utf8 != nil && utf8.length > 0 && utf8.length <= 28, @"Complex emoji chunk exceeded 28 bytes");
        NSString *decoded = [[NSString alloc] initWithData:utf8 encoding:NSUTF8StringEncoding];
        Require([decoded isEqualToString:chunk], @"Complex emoji chunk corrupted UTF-8");
    }
    Require([[complexChunks componentsJoinedByString:@""] isEqualToString:complexEmojis], @"Complex emoji round-trip mismatch");

    // Oversized single grapheme cluster (> 28 bytes of combining marks) falls back safely to scalar chunks <= 28 bytes
    NSMutableString *hugeCluster = [NSMutableString stringWithString:@"a"];
    for (int i = 0; i < 20; i++) {
        [hugeCluster appendString:@"́"]; // 2-byte UTF-8 combining acute accent -> 41 bytes total
    }
    NSArray<NSString *> *hugeChunks = [SLTextInputSender splitLineIntoUtf8Chunks:hugeCluster];
    Require(hugeChunks.count >= 2, @"Oversized combining cluster must split into multiple <= 28 byte chunks");
    for (NSString *chunk in hugeChunks) {
        NSData *utf8 = [chunk dataUsingEncoding:NSUTF8StringEncoding];
        Require(utf8 != nil && utf8.length > 0 && utf8.length <= 28, @"Oversized cluster chunk exceeded 28 bytes");
    }
    Require([[hugeChunks componentsJoinedByString:@""] isEqualToString:hugeCluster], @"Oversized cluster round-trip mismatch");
}

static void CheckMultiLineStepPlanning(void) {
    Require([SLTextInputSender buildStepsForText:@"" submitEnter:NO].count == 0, @"Empty text should produce 0 steps");
    Require([SLTextInputSender buildStepsForText:@"" submitEnter:YES].count == 0, @"Empty text with submitEnter should produce 0 steps");

    // Line-ending normalization (\r\n and \r -> \n) + preserved empty lines
    NSString *input = @"line1\r\n\nline3\rline4";
    NSArray<SLTextInputStep *> *stepsNoEnter = [SLTextInputSender buildStepsForText:input submitEnter:NO];
    // Expected: Utf8("line1"), ShiftReturn, ShiftReturn, Utf8("line3"), ShiftReturn, Utf8("line4")
    Require(stepsNoEnter.count == 6, @"Multi-line step count mismatch without submitEnter");
    Require(stepsNoEnter[0].stepType == SLTextInputStepTypeUtf8Chunk && [stepsNoEnter[0].text isEqualToString:@"line1"], @"Step 0 mismatch");
    Require(stepsNoEnter[1].stepType == SLTextInputStepTypeShiftReturn, @"Step 1 should be Shift+Return");
    Require(stepsNoEnter[2].stepType == SLTextInputStepTypeShiftReturn, @"Step 2 should be Shift+Return for empty line");
    Require(stepsNoEnter[3].stepType == SLTextInputStepTypeUtf8Chunk && [stepsNoEnter[3].text isEqualToString:@"line3"], @"Step 3 mismatch");
    Require(stepsNoEnter[4].stepType == SLTextInputStepTypeShiftReturn, @"Step 4 should be Shift+Return");
    Require(stepsNoEnter[5].stepType == SLTextInputStepTypeUtf8Chunk && [stepsNoEnter[5].text isEqualToString:@"line4"], @"Step 5 mismatch");

    NSArray<SLTextInputStep *> *stepsWithEnter = [SLTextInputSender buildStepsForText:input submitEnter:YES];
    Require(stepsWithEnter.count == 7, @"Multi-line step count mismatch with submitEnter");
    Require(stepsWithEnter[6].stepType == SLTextInputStepTypeReturn, @"Final step must be plain Return when submitEnter=YES");

    // Single line with submitEnter
    NSArray<SLTextInputStep *> *singleEnter = [SLTextInputSender buildStepsForText:@"你好" submitEnter:YES];
    Require(singleEnter.count == 2, @"Single line with submitEnter should produce 2 steps");
    Require(singleEnter[0].stepType == SLTextInputStepTypeUtf8Chunk && [singleEnter[0].text isEqualToString:@"你好"], @"Single line chunk mismatch");
    Require(singleEnter[1].stepType == SLTextInputStepTypeReturn, @"Single line submitEnter missing trailing Return");
}

static void CheckDispatchPacingAndCancellation(void) {
    NSMutableArray<NSString *> *events = [NSMutableArray array];
    NSLock *eventsLock = [[NSLock alloc] init];

    SLTextInputSender *sender = [[SLTextInputSender alloc]
        initWithSendUtf8Chunk:^(const char *utf8Bytes, unsigned int length) {
            Require(length > 0 && length <= 28, @"Wire chunk exceeded 28 bytes");
            NSString *chunk = [[NSString alloc] initWithBytes:utf8Bytes length:length encoding:NSUTF8StringEncoding];
            Require(chunk != nil, @"Wire chunk was not valid UTF-8");
            [eventsLock lock];
            [events addObject:[@"UTF8:" stringByAppendingString:chunk]];
            [eventsLock unlock];
        }
        sendShiftReturn:^{
            [eventsLock lock];
            [events addObject:@"SHIFT_RETURN"];
            [eventsLock unlock];
        }
        sendReturn:^{
            [eventsLock lock];
            [events addObject:@"RETURN"];
            [eventsLock unlock];
        }];
    sender.sendBackspaceBlock = ^{
        [eventsLock lock];
        [events addObject:@"BACKSPACE"];
        [eventsLock unlock];
    };
    sender.pacingIntervalMs = 5.0;

    // 1. Ordered sendBackspaces + multi-line + chunked CJK + submitEnter
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [sender sendBackspaces:2
                  thenText:@"一二三四五六七八九十\n🚀ok"
               submitEnter:YES
                completion:^{
        dispatch_semaphore_signal(done);
    }];
    long waited = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    Require(waited == 0, @"Timed out waiting for SLTextInputSender completion");

    NSArray<NSString *> *expected = @[
        @"BACKSPACE",
        @"BACKSPACE",
        @"UTF8:一二三四五六七八九",
        @"UTF8:十",
        @"SHIFT_RETURN",
        @"UTF8:🚀ok",
        @"RETURN",
    ];
    [eventsLock lock];
    Require([events isEqualToArray:expected],
            [NSString stringWithFormat:@"Dispatched events mismatch: %@", events]);
    [events removeAllObjects];
    [eventsLock unlock];

    // 2. Cancellation mid-flight stops queued chunks cleanly
    sender.pacingIntervalMs = 60.0;
    dispatch_semaphore_t firstChunkArrived = dispatch_semaphore_create(0);
    __block BOOL cancelledCompletionCalled = NO;
    sender.sendUtf8ChunkBlock = ^(const char *utf8Bytes, unsigned int length) {
        NSString *chunk = [[NSString alloc] initWithBytes:utf8Bytes length:length encoding:NSUTF8StringEncoding];
        [eventsLock lock];
        [events addObject:chunk ?: @""];
        NSUInteger count = events.count;
        [eventsLock unlock];
        if (count == 1) {
            dispatch_semaphore_signal(firstChunkArrived);
        }
    };

    // Build a string requiring 6 chunks (6 * 28 = 168 ASCII bytes)
    NSMutableString *longText = [NSMutableString string];
    for (int i = 0; i < 6; i++) {
        [longText appendString:@"1234567890123456789012345678"];
    }
    [sender sendText:longText submitEnter:YES completion:^{
        cancelledCompletionCalled = YES;
    }];

    waited = dispatch_semaphore_wait(firstChunkArrived, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    Require(waited == 0, @"First chunk did not arrive before cancellation");
    [sender cancelPending];

    // Wait briefly to confirm no remaining chunks or Return fire after cancelPending
    usleep(120 * 1000);
    [eventsLock lock];
    NSUInteger countAfterCancel = events.count;
    [events removeAllObjects];
    [eventsLock unlock];
    Require(countAfterCancel < 6, @"cancelPending did not stop queued chunks");
    Require(!cancelledCompletionCalled, @"Cancelled send should not invoke completion");

    // 3. Subsequent send after cancelPending works cleanly
    sender.pacingIntervalMs = 2.0;
    dispatch_semaphore_t done2 = dispatch_semaphore_create(0);
    sender.sendUtf8ChunkBlock = ^(const char *utf8Bytes, unsigned int length) {
        NSString *chunk = [[NSString alloc] initWithBytes:utf8Bytes length:length encoding:NSUTF8StringEncoding];
        [eventsLock lock];
        [events addObject:chunk ?: @""];
        [eventsLock unlock];
    };
    [sender sendText:@"recovered" submitEnter:NO completion:^{
        dispatch_semaphore_signal(done2);
    }];
    waited = dispatch_semaphore_wait(done2, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    Require(waited == 0, @"Sender did not recover after cancelPending");
    [eventsLock lock];
    Require([events isEqualToArray:@[@"recovered"]], @"Post-cancel send output mismatch");
    [events removeAllObjects];
    [eventsLock unlock];

    // 4. Serialized FIFO ordering across sendText, sendSerializedBlock (single-char ASCII),
    //    sendBackspaceWithCompletion, and sendReturnWithCompletion (no reordering!)
    sender.pacingIntervalMs = 2.0;
    sender.sendUtf8ChunkBlock = ^(const char *utf8Bytes, unsigned int length) {
        NSString *chunk = [[NSString alloc] initWithBytes:utf8Bytes length:length encoding:NSUTF8StringEncoding];
        [eventsLock lock];
        [events addObject:[@"UTF8:" stringByAppendingString:chunk ?: @""]];
        [eventsLock unlock];
    };
    dispatch_semaphore_t fifoDone = dispatch_semaphore_create(0);
    [sender sendSerializedBlock:^{
        usleep(10 * 1000); // Simulate low-level ASCII key hold time
        [eventsLock lock];
        [events addObject:@"LOW_LEVEL:a"];
        [eventsLock unlock];
    } completion:nil];
    [sender sendText:@"一二三四五六七八九十" submitEnter:NO completion:nil];
    [sender sendSerializedBlock:^{
        [eventsLock lock];
        [events addObject:@"LOW_LEVEL:b"];
        [eventsLock unlock];
    } completion:nil];
    [sender sendBackspaceWithCompletion:nil];
    [sender sendReturnWithCompletion:^{
        dispatch_semaphore_signal(fifoDone);
    }];

    waited = dispatch_semaphore_wait(fifoDone, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    Require(waited == 0, @"Timed out waiting for serialized FIFO ordering test");
    NSArray<NSString *> *expectedFifo = @[
        @"LOW_LEVEL:a",
        @"UTF8:一二三四五六七八九",
        @"UTF8:十",
        @"LOW_LEVEL:b",
        @"BACKSPACE",
        @"RETURN",
    ];
    [eventsLock lock];
    Require([events isEqualToArray:expectedFifo],
            [NSString stringWithFormat:@"Serialized FIFO ordering mismatch: %@", events]);
    [events removeAllObjects];
    [eventsLock unlock];

    // 5. Cancellation drops queued sendSerializedBlock / sendBackspace / sendReturn
    sender.pacingIntervalMs = 50.0;
    dispatch_semaphore_t gateEntered = dispatch_semaphore_create(0);
    dispatch_semaphore_t gateRelease = dispatch_semaphore_create(0);
    __block BOOL staleReturnRan = NO;
    [sender sendSerializedBlock:^{
        dispatch_semaphore_signal(gateEntered);
        dispatch_semaphore_wait(gateRelease, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    } completion:nil];
    [sender sendBackspaceWithCompletion:nil];
    [sender sendReturnWithCompletion:^{
        staleReturnRan = YES;
    }];
    waited = dispatch_semaphore_wait(gateEntered, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    Require(waited == 0, @"Gate block did not start");
    [sender cancelPending];
    dispatch_semaphore_signal(gateRelease);
    usleep(80 * 1000);
    [eventsLock lock];
    Require(events.count == 0 && !staleReturnRan,
            [NSString stringWithFormat:@"Cancelled queued keys still fired: %@", events]);
    [eventsLock unlock];
}

static void CheckIOS16LiveDictationLifecycle(void) {
    SLDictationStateTracker *tracker = [[SLDictationStateTracker alloc] init];
    SLDirectKeyboardInputBuffer *buf = [[SLDirectKeyboardInputBuffer alloc] init];

    Require(!tracker.isDictationActive, @"Tracker must start inactive");
    Require(![SLDictationStateTracker isDictationModeActiveWithFieldDictationActive:tracker.isDictationActive
                                                                    primaryLanguage:@"zh-Hans"],
            @"Regular zh-Hans keyboard must not be treated as dictation");
    Require([SLDictationStateTracker isDictationModeActiveWithFieldDictationActive:tracker.isDictationActive
                                                                   primaryLanguage:@"dictation"],
            @"Legacy iOS 15 primaryLanguage='dictation' must still report dictation active");

    // iOS 16+ Live Dictation: primaryLanguage stays "zh-Hans", UIKit inserts placeholder
    [tracker didInsertDictationResultPlaceholder];
    Require(tracker.isDictationActive, @"insertDictationResultPlaceholder must activate dictationActive");
    BOOL isDictation = [SLDictationStateTracker isDictationModeActiveWithFieldDictationActive:tracker.isDictationActive
                                                                              primaryLanguage:@"zh-Hans"];
    Require(isDictation, @"iOS 16+ Live Dictation with zh-Hans primaryLanguage must be detected");

    // UIKit removes placeholder with willInsertResult:YES right before inserting text;
    // dictationActive MUST stay YES so sentinel is NEVER prematurely reset mid-dictation!
    BOOL didEndOnInsert = [tracker didRemoveDictationResultPlaceholderWithWillInsertResult:YES];
    Require(!didEndOnInsert && tracker.isDictationActive,
            @"removeDictationResultPlaceholder:willInsertResult:YES must keep dictationActive=YES");

    // Phrase 1 arrives via EditingChanged (markedText == nil)
    isDictation = [SLDictationStateTracker isDictationModeActiveWithFieldDictationActive:tracker.isDictationActive
                                                                         primaryLanguage:@"zh-Hans"];
    SLDirectKeyboardInputAction *p1 = [buf processEditingChangedWithText:@"0今天" hasMarkedText:NO isDictationMode:isDictation];
    Require(p1.backspaceCount == 0 && [p1.textToSend isEqualToString:@"今天"] && !p1.shouldResetFieldToSentinel,
            @"iOS 16+ Live Dictation phrase 1 must NOT reset sentinel");

    // Phrase 2 arrives in same Live Dictation session without another placeholder
    SLDirectKeyboardInputAction *p2 = [buf processEditingChangedWithText:@"0今天天气不错" hasMarkedText:NO isDictationMode:isDictation];
    Require(p2.backspaceCount == 0 && [p2.textToSend isEqualToString:@"天气不错"] && !p2.shouldResetFieldToSentinel,
            @"iOS 16+ Live Dictation phrase 2 must emit incremental delta without resetting sentinel");

    // User stops dictation: dictationRecordingDidEnd clears dictationActive -> flush does NOT duplicate text or mutate non-empty textField
    [tracker didEndDictationRecording];
    Require(!tracker.isDictationActive, @"dictationRecordingDidEnd must clear dictationActive");
    isDictation = [SLDictationStateTracker isDictationModeActiveWithFieldDictationActive:tracker.isDictationActive
                                                                         primaryLanguage:@"zh-Hans"];
    Require(!isDictation, @"Dictation mode must be NO after dictationRecordingDidEnd");
    SLDirectKeyboardInputAction *flush = [buf flushPendingWithText:@"0今天天气不错" hasMarkedText:NO isDictationMode:isDictation];
    Require(flush.backspaceCount == 0 && flush.textToSend == nil && !flush.shouldResetFieldToSentinel,
            @"Flush after dictationRecordingDidEnd must not duplicate text or mutate non-empty UITextField");

    // Even when iOS 16+ UIFieldEditor swallows placeholder callbacks (isDictationMode == NO),
    // consecutive spoken phrases MUST NEVER reset sentinel while textField is non-empty!
    SLDirectKeyboardInputBuffer *liveBuf = [[SLDirectKeyboardInputBuffer alloc] init];
    SLDirectKeyboardInputAction *l1 = [liveBuf processEditingChangedWithText:@"0第一句" hasMarkedText:NO isDictationMode:NO];
    Require(l1.backspaceCount == 0 && [l1.textToSend isEqualToString:@"第一句"] && !l1.shouldResetFieldToSentinel,
            @"iOS 16+ Live Dictation without placeholder callback must never reset sentinel on phrase 1");
    SLDirectKeyboardInputAction *l2 = [liveBuf processEditingChangedWithText:@"0第一句第二句" hasMarkedText:NO isDictationMode:NO];
    Require(l2.backspaceCount == 0 && [l2.textToSend isEqualToString:@"第二句"] && !l2.shouldResetFieldToSentinel,
            @"iOS 16+ Live Dictation without placeholder callback must emit incremental phrase 2 without resetting sentinel");

    // Recognition cancelled (willInsertResult:NO) ends dictation when last placeholder closes
    [tracker didInsertDictationResultPlaceholder];
    [tracker didInsertDictationResultPlaceholder];
    Require(![tracker didRemoveDictationResultPlaceholderWithWillInsertResult:NO] && tracker.isDictationActive,
            @"Closing 1 of 2 placeholders must keep dictationActive=YES");
    Require([tracker didRemoveDictationResultPlaceholderWithWillInsertResult:NO] && !tracker.isDictationActive,
            @"Closing final placeholder with willInsertResult:NO must end dictation");

    // dictationRecognitionFailed clears active state immediately
    [tracker didInsertDictationResultPlaceholder];
    [tracker didFailDictationRecognition];
    Require(!tracker.isDictationActive, @"dictationRecognitionFailed must clear dictationActive");

    // reset (called from resignFirstResponder) clears active state immediately
    [tracker didInsertDictationResultPlaceholder];
    [tracker reset];
    Require(!tracker.isDictationActive, @"reset must clear dictationActive");
}

static void CheckComposeBarHeightClampingAndScrollReset(void) {
    // 1. Normal portrait iPhone (boundsMaxY=844, safeTop=47, safeBottom=34, kbOverlap=336, preferred=52)
    SLComposeBarVerticalLayout portrait = [SLComposeBarLayoutHelper verticalLayoutForBoundsMaxY:844.0
                                                                                    safeAreaTop:47.0
                                                                                 safeAreaBottom:34.0
                                                                                keyboardOverlap:336.0
                                                                                preferredHeight:52.0];
    Require(fabs(portrait.availableHeight - 461.0) < 0.01, @"Portrait availableHeight mismatch");
    Require(fabs(portrait.height - 52.0) < 0.01, @"Portrait bar height should match preferredHeight");
    Require(fabs(portrait.originY - 456.0) < 0.01, @"Portrait originY mismatch");
    Require(fabs((portrait.originY + portrait.height) - (844.0 - 336.0)) < 0.01,
            @"Portrait compose bar bottom must sit flush above keyboard");

    // 2. Tight iPhone landscape + large Dynamic Type (boundsMaxY=375, safeTop=0, safeBottom=21, kbOverlap=285, preferred=140)
    //    availableHeight = 375 - 285 - 0 = 90 < 140 -> MUST clamp height to 90 so bottom never goes under KeyboardShortcutBar!
    SLComposeBarVerticalLayout landscape = [SLComposeBarLayoutHelper verticalLayoutForBoundsMaxY:375.0
                                                                                     safeAreaTop:0.0
                                                                                  safeAreaBottom:21.0
                                                                                 keyboardOverlap:285.0
                                                                                 preferredHeight:140.0];
    Require(fabs(landscape.availableHeight - 90.0) < 0.01, @"Landscape availableHeight mismatch");
    Require(fabs(landscape.height - 90.0) < 0.01, @"Landscape bar height must clamp to availableHeight");
    Require(fabs(landscape.originY - 0.0) < 0.01, @"Landscape originY must stay at safeAreaTop");
    Require(fabs((landscape.originY + landscape.height) - (375.0 - 285.0)) < 0.01,
            @"Clamped landscape compose bar must never extend behind KeyboardShortcutBar");

    // 3. Extreme degenerate space (keyboardOverlap leaves < safeAreaTop) -> clamps safely to 0
    SLComposeBarVerticalLayout degenerate = [SLComposeBarLayoutHelper verticalLayoutForBoundsMaxY:320.0
                                                                                      safeAreaTop:50.0
                                                                                   safeAreaBottom:20.0
                                                                                  keyboardOverlap:290.0
                                                                                  preferredHeight:52.0];
    Require(degenerate.availableHeight == 0.0 && degenerate.height == 0.0,
            @"Degenerate available height must clamp cleanly to 0");

    // 4. Content height and scroll activation when clamped below 4 lines
    double contentH = [SLComposeBarLayoutHelper contentHeightForBarHeight:landscape.height verticalPadding:8.0];
    Require(fabs(contentH - 74.0) < 0.01, @"Clamped contentHeight should be barHeight - 2*padding");
    Require([SLComposeBarLayoutHelper contentHeightForBarHeight:10.0 verticalPadding:8.0] == 0.0,
            @"Tiny bar height contentHeight must clamp to 0, never negative");
    // Even if fittedHeight (96) < 4-line maxH (120), it exceeds clamped contentH (74) -> MUST scroll!
    Require([SLComposeBarLayoutHelper shouldEnableScrollForFittedTextHeight:96.0 contentHeight:contentH],
            @"Text taller than clamped contentHeight must enable scrolling");
    Require(![SLComposeBarLayoutHelper shouldEnableScrollForFittedTextHeight:74.5 contentHeight:contentH],
            @"Text within 1pt tolerance of contentHeight should not enable scrolling");

    // 5. Scroll offset reset when non-scrollable
    Require([SLComposeBarLayoutHelper shouldResetContentOffsetForShouldScroll:NO offsetX:0.0 offsetY:42.0],
            @"Non-scrollable text view with non-zero vertical offset must reset contentOffset");
    Require(![SLComposeBarLayoutHelper shouldResetContentOffsetForShouldScroll:NO offsetX:0.0 offsetY:0.0],
            @"Non-scrollable text view already at CGPointZero needs no redundant reset");
    Require(![SLComposeBarLayoutHelper shouldResetContentOffsetForShouldScroll:YES offsetX:0.0 offsetY:42.0],
            @"Scrollable text view must preserve user scroll offset");

    // 6. iPad floating keyboard pan overlap alignment
    double floatingOverlap = [SLComposeBarLayoutHelper keyboardPanOverlapForKeyboardOverlap:0.0
                                                                             safeAreaBottom:20.0
                                                                              composeHeight:52.0];
    Require(fabs(floatingOverlap - 72.0) < 0.01,
            @"iPad floating keyboard overlap must include safeAreaBottom + composeHeight");
    double dockedOverlap = [SLComposeBarLayoutHelper keyboardPanOverlapForKeyboardOverlap:300.0
                                                                           safeAreaBottom:34.0
                                                                            composeHeight:52.0];
    Require(fabs(dockedOverlap - 352.0) < 0.01,
            @"Docked keyboard overlap must be keyboardOverlap + composeHeight");
    double hiddenComposeOverlap = [SLComposeBarLayoutHelper keyboardPanOverlapForKeyboardOverlap:300.0
                                                                                  safeAreaBottom:34.0
                                                                                   composeHeight:0.0];
    Require(fabs(hiddenComposeOverlap - 300.0) < 0.01,
            @"Hidden compose bar must leave keyboard overlap unchanged");
}

static void CheckDirectModeDictationBuffer(void) {
    SLDirectKeyboardInputBuffer *buf = [[SLDirectKeyboardInputBuffer alloc] init];
    Require([buf.committedText isEqualToString:@"0"], @"Buffer should initialize to sentinel '0'");

    // 1. Normal single ASCII char (never mutates non-empty UITextField so iOS 16+ Live Dictation never breaks)
    SLDirectKeyboardInputAction *a1 = [buf processEditingChangedWithText:@"0a" hasMarkedText:NO isDictationMode:NO];
    Require(a1.backspaceCount == 0 && [a1.textToSend isEqualToString:@"a"] && !a1.shouldResetFieldToSentinel,
            @"Normal ASCII char failed");

    // 2. Backspacing down to sentinel '0', then past '0' to '' replenishes sentinel
    SLDirectKeyboardInputAction *a1b = [buf processEditingChangedWithText:@"0" hasMarkedText:NO isDictationMode:NO];
    Require(a1b.backspaceCount == 1 && a1b.textToSend == nil && !a1b.shouldResetFieldToSentinel,
            @"Backspace back to sentinel failed");
    SLDirectKeyboardInputAction *a2 = [buf processEditingChangedWithText:@"" hasMarkedText:NO isDictationMode:NO];
    Require(a2.backspaceCount == 1 && a2.textToSend == nil && a2.shouldResetFieldToSentinel,
            @"Backspace past sentinel must replenish sentinel");

    // 3. IME markedText composition must NEVER reset sentinel or emit provisional text
    SLDirectKeyboardInputAction *a3 = [buf processEditingChangedWithText:@"0ni" hasMarkedText:YES isDictationMode:NO];
    Require(a3.backspaceCount == 0 && a3.textToSend == nil && !a3.shouldResetFieldToSentinel,
            @"Marked text composition must not reset sentinel or emit provisional text");
    SLDirectKeyboardInputAction *a4 = [buf processEditingChangedWithText:@"0nihao" hasMarkedText:YES isDictationMode:NO];
    Require(a4.backspaceCount == 0 && a4.textToSend == nil && !a4.shouldResetFieldToSentinel,
            @"Ongoing marked text must not reset sentinel");
    // Candidate committed (markedTextRange == nil) without mutating non-empty textField
    SLDirectKeyboardInputAction *a5 = [buf processEditingChangedWithText:@"0你好" hasMarkedText:NO isDictationMode:NO];
    Require(a5.backspaceCount == 0 && [a5.textToSend isEqualToString:@"你好"] && !a5.shouldResetFieldToSentinel,
            @"Committed IME candidate should emit delta without resetting non-empty field");
    [buf reset];

    // 4. Voice Dictation: NEVER reset sentinel mid-dictation!
    // Provisional marked dictation
    SLDirectKeyboardInputAction *d1 = [buf processEditingChangedWithText:@"0今天" hasMarkedText:YES isDictationMode:YES];
    Require(d1.backspaceCount == 0 && d1.textToSend == nil && !d1.shouldResetFieldToSentinel,
            @"Marked dictation must not emit or reset");

    // Finalized dictation phrase while still in dictation mode
    SLDirectKeyboardInputAction *d2 = [buf processEditingChangedWithText:@"0今天天气" hasMarkedText:NO isDictationMode:YES];
    Require(d2.backspaceCount == 0 && [d2.textToSend isEqualToString:@"今天天气"] && !d2.shouldResetFieldToSentinel,
            @"Active dictation must emit delta WITHOUT resetting sentinel");
    Require([buf.committedText isEqualToString:@"0今天天气"], @"Committed prefix should advance during dictation");

    // Continuation phrase in same dictation session
    SLDirectKeyboardInputAction *d3 = [buf processEditingChangedWithText:@"0今天天气不错" hasMarkedText:NO isDictationMode:YES];
    Require(d3.backspaceCount == 0 && [d3.textToSend isEqualToString:@"不错"] && !d3.shouldResetFieldToSentinel,
            @"Dictation continuation should emit only incremental delta without resetting sentinel");

    // Mid-dictation speech revision ("不错" -> "很好")
    SLDirectKeyboardInputAction *d4 = [buf processEditingChangedWithText:@"0今天天气很好" hasMarkedText:NO isDictationMode:YES];
    Require(d4.backspaceCount == 2 && [d4.textToSend isEqualToString:@"很好"] && !d4.shouldResetFieldToSentinel,
            @"Dictation revision should emit exact backspaces and replacement delta without resetting sentinel");

    // Dictation ends: flushPending sends no duplicate text and leaves non-empty field untouched
    SLDirectKeyboardInputAction *d5 = [buf flushPendingWithText:@"0今天天气很好" hasMarkedText:NO isDictationMode:NO];
    Require(d5.backspaceCount == 0 && d5.textToSend == nil && !d5.shouldResetFieldToSentinel,
            @"Post-dictation flush should not duplicate text or mutate non-empty field");
    Require([buf.committedText isEqualToString:@"0今天天气很好"], @"Buffer should preserve committedText until field empties or resets");
    [buf reset];

    // 5. Dictation ends right after markedText clears: flush sends trailing text
    SLDirectKeyboardInputAction *d6 = [buf processEditingChangedWithText:@"0hello" hasMarkedText:YES isDictationMode:YES];
    Require(!d6.shouldResetFieldToSentinel && d6.textToSend == nil, @"Marked dictation step failed");
    SLDirectKeyboardInputAction *d7 = [buf flushPendingWithText:@"0hello world" hasMarkedText:NO isDictationMode:NO];
    Require(d7.backspaceCount == 0 && [d7.textToSend isEqualToString:@"hello world"] && !d7.shouldResetFieldToSentinel,
            @"Flush after dictation end should emit finalized text without mutating non-empty field");
    [buf reset];

    // 6. Emoji surrogate pair revision must never split UTF-16 surrogates
    SLDirectKeyboardInputAction *e1 = [buf processEditingChangedWithText:@"0😀" hasMarkedText:NO isDictationMode:YES];
    Require(e1.backspaceCount == 0 && [e1.textToSend isEqualToString:@"😀"] && !e1.shouldResetFieldToSentinel,
            @"Initial emoji in dictation failed");
    SLDirectKeyboardInputAction *e2 = [buf processEditingChangedWithText:@"0😁" hasMarkedText:NO isDictationMode:YES];
    Require(e2.backspaceCount == 1 && [e2.textToSend isEqualToString:@"😁"] && !e2.shouldResetFieldToSentinel,
            @"Emoji revision should emit 1 backspace and full replacement emoji without splitting surrogate pair");
}

static void CheckComposeModePersistence(void) {
    NSString *suite = [@"com.sidelantern.compose-mode-check." stringByAppendingString:NSUUID.UUID.UUIDString];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    @try {
        // Default on fresh install MUST be YES (Compose Mode)
        Require([SLTextInputSender isComposeModeEnabledInDefaults:defaults] == YES,
                @"Default SLKeyboardComposeModeEnabled must be YES (Compose Mode)");

        [SLTextInputSender setComposeModeEnabled:NO inDefaults:defaults];
        NSUserDefaults *reopened1 = [[NSUserDefaults alloc] initWithSuiteName:suite];
        Require([SLTextInputSender isComposeModeEnabledInDefaults:reopened1] == NO,
                @"Persisted Direct mode (NO) did not reload");

        [SLTextInputSender setComposeModeEnabled:YES inDefaults:defaults];
        NSUserDefaults *reopened2 = [[NSUserDefaults alloc] initWithSuiteName:suite];
        Require([SLTextInputSender isComposeModeEnabledInDefaults:reopened2] == YES,
                @"Persisted Compose mode (YES) did not reload");

        // Auto-submit toggle defaults to NO and persists across sessions
        Require([SLTextInputSender isComposeAutoSubmitEnabledInDefaults:defaults] == NO,
                @"Default SLKeyboardComposeAutoSubmitEnabled must be NO");
        [SLTextInputSender setComposeAutoSubmitEnabled:YES inDefaults:defaults];
        NSUserDefaults *reopened3 = [[NSUserDefaults alloc] initWithSuiteName:suite];
        Require([SLTextInputSender isComposeAutoSubmitEnabledInDefaults:reopened3] == YES,
                @"Persisted auto-submit (YES) did not reload");
        [SLTextInputSender setComposeAutoSubmitEnabled:NO inDefaults:defaults];
        NSUserDefaults *reopened4 = [[NSUserDefaults alloc] initWithSuiteName:suite];
        Require([SLTextInputSender isComposeAutoSubmitEnabledInDefaults:reopened4] == NO,
                @"Persisted auto-submit (NO) did not reload");
    } @finally {
        [defaults removePersistentDomainForName:suite];
    }
}

static void CheckSourceInvariants(NSString *iosRoot) {
    NSArray<NSString *> *noKeyboardGuideFiles = @[
        @"Limelight/Input/SLComposeInputBar.h",
        @"Limelight/Input/SLComposeInputBar.m",
        @"Limelight/Input/KeyboardShortcutBar.h",
        @"Limelight/Input/KeyboardShortcutBar.m",
        @"Limelight/Input/StreamView.h",
        @"Limelight/Input/StreamView.m",
        @"Limelight/ViewControllers/StreamFrameViewController.m",
    ];
    for (NSString *relPath in noKeyboardGuideFiles) {
        NSString *fullPath = [iosRoot stringByAppendingPathComponent:relPath];
        NSString *content = [NSString stringWithContentsOfFile:fullPath encoding:NSUTF8StringEncoding error:nil];
        Require(content != nil, [NSString stringWithFormat:@"Missing source file: %@", relPath]);
        Require([content rangeOfString:@"keyboardLayoutGuide"].location == NSNotFound,
                [NSString stringWithFormat:@"Forbidden keyboardLayoutGuide reference found in %@", relPath]);
    }

    // StreamView.m must not call raw LiSendUtf8TextEvent directly
    NSString *streamViewSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/Input/StreamView.m"]
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];
    Require([streamViewSrc rangeOfString:@"LiSendUtf8TextEvent"].location == NSNotFound,
            @"StreamView.m must route UTF-8 text through SLTextInputSender, not raw LiSendUtf8TextEvent");
    Require([streamViewSrc rangeOfString:@"sendReturnWithCompletion:"].location != NSNotFound,
            @"StreamView.m must route direct-mode Return through SLTextInputSender");
    Require([streamViewSrc rangeOfString:@"sendSerializedBlock:"].location != NSNotFound,
            @"StreamView.m must serialize low-level key events through SLTextInputSender");

    // SLComposeInputBar.m must preserve super keyCommands and reset contentOffset
    NSString *composeBarSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/Input/SLComposeInputBar.m"]
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];
    Require([composeBarSrc rangeOfString:@"[super keyCommands]"].location != NSNotFound,
            @"SLComposeTextView must preserve [super keyCommands]");
    Require([composeBarSrc rangeOfString:@"contentOffset = CGPointZero"].location != NSNotFound,
            @"SLComposeInputBar must reset _textView.contentOffset to CGPointZero");

    // KeyboardInputField.m must implement UITextInput dictation lifecycle callbacks
    NSString *keyFieldSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/Input/KeyboardInputField.m"]
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
    Require([keyFieldSrc rangeOfString:@"insertDictationResultPlaceholder"].location != NSNotFound &&
            [keyFieldSrc rangeOfString:@"removeDictationResultPlaceholder:"].location != NSNotFound &&
            [keyFieldSrc rangeOfString:@"dictationRecordingDidEnd"].location != NSNotFound &&
            [keyFieldSrc rangeOfString:@"dictationRecognitionFailed"].location != NSNotFound &&
            [keyFieldSrc rangeOfString:@"resignFirstResponder"].location != NSNotFound,
            @"KeyboardInputField.m must track full UITextInput dictation lifecycle");

    // StreamFrameViewController.m must exclude _composeInputBar from _exitSwipeRecognizer
    NSString *streamVcSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/ViewControllers/StreamFrameViewController.m"]
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
    NSRange exitSwipeRange = [streamVcSrc rangeOfString:@"if (gestureRecognizer == _exitSwipeRecognizer)"];
    Require(exitSwipeRange.location != NSNotFound, @"Missing _exitSwipeRecognizer guard in StreamFrameViewController.m");
    NSString *exitSwipeBlock = [streamVcSrc substringFromIndex:exitSwipeRange.location];
    NSRange endBrace = [exitSwipeBlock rangeOfString:@"}"];
    if (endBrace.location != NSNotFound) {
        exitSwipeBlock = [exitSwipeBlock substringToIndex:endBrace.location];
    }
    Require([exitSwipeBlock rangeOfString:@"isDescendantOfView:_composeInputBar"].location != NSNotFound,
            @"_exitSwipeRecognizer must ignore touches inside _composeInputBar");

    // Verify bilingual localization keys in KeyboardShortcuts.strings
    NSArray<NSString *> *requiredKeys = @[
        @"\"keyboard.mode.compose\"",
        @"\"keyboard.mode.direct\"",
        @"\"compose.placeholder\"",
        @"\"compose.clear\"",
        @"\"compose.send\"",
        @"\"compose.auto_submit\"",
    ];
    for (NSString *lang in @[@"en.lproj", @"zh-Hans.lproj"]) {
        NSString *stringsPath = [iosRoot stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Limelight/%@/KeyboardShortcuts.strings", lang]];
        NSString *stringsContent = [NSString stringWithContentsOfFile:stringsPath encoding:NSUTF8StringEncoding error:nil];
        Require(stringsContent != nil, [NSString stringWithFormat:@"Missing %@", stringsPath]);
        for (NSString *key in requiredKeys) {
            Require([stringsContent rangeOfString:key].location != NSNotFound,
                    [NSString stringWithFormat:@"Missing localization key %@ in %@", key, lang]);
        }
    }

    // Verify IPHONEOS_DEPLOYMENT_TARGET remains 15.0
    NSString *pbxproj = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Moonlight.xcodeproj/project.pbxproj"]
                                                  encoding:NSUTF8StringEncoding
                                                     error:nil];
    Require(pbxproj != nil, @"Missing project.pbxproj");
    Require([pbxproj rangeOfString:@"IPHONEOS_DEPLOYMENT_TARGET = 15.0;"].location != NSNotFound,
            @"IPHONEOS_DEPLOYMENT_TARGET = 15.0 missing from project.pbxproj");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        CheckUtf8Chunking();
        CheckMultiLineStepPlanning();
        CheckDispatchPacingAndCancellation();
        CheckDirectModeDictationBuffer();
        CheckIOS16LiveDictationLifecycle();
        CheckComposeBarHeightClampingAndScrollReset();
        CheckComposeModePersistence();
        if (argc > 1) {
            CheckSourceInvariants([NSString stringWithUTF8String:argv[1]]);
        }
        puts("Text input & compose checks passed: UTF-8 28-byte chunking (ASCII/CJK/emoji/mixed), multi-line Shift+Return & Send Enter, serialized FIFO pacing & cancelPending, direct-mode dictation/markedText buffer, iOS 16+ Live Dictation lifecycle, Compose Bar height clamping & scroll reset, Compose mode default persistence, and source invariants.");
    }
    return 0;
}
