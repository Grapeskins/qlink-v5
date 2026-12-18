//
//  SLTextInputSender.m
//  Moonlight
//
//  UTF-8 safe chunked text sender, Compose mode preference store, and
//  direct-mode dictation/IME delta buffer.
//

#import "SLTextInputSender.h"

#if !defined(SL_TEXT_INPUT_NO_LIMELIGHT)
#include <Limelight.h>
#include <unistd.h>
#endif

const NSUInteger SLTextInputMaxUtf8ChunkBytes = 28;
NSString * const SLKeyboardComposeModeDefaultsKey = @"SLKeyboardComposeModeEnabled";
NSString * const SLKeyboardComposeAutoSubmitDefaultsKey = @"SLKeyboardComposeAutoSubmitEnabled";
NSString * const SLDirectKeyboardSentinel = @"0";

static const NSTimeInterval kDefaultPacingIntervalMs = 8.0;

#if !defined(SL_TEXT_INPUT_NO_LIMELIGHT)
static const short kVkReturn = (short)(0x0D | 0x8000);
static const short kVkLeftShift = (short)(0xA0 | 0x8000);
static const short kVkBackspace = (short)(0x08 | 0x8000);
static const useconds_t kKeyHoldDurationUsec = 15 * 1000;
#endif

@implementation SLTextInputStep

- (instancetype)initWithStepType:(SLTextInputStepType)stepType
                            text:(nullable NSString *)text
                  utf8ByteLength:(NSUInteger)utf8ByteLength {
    self = [super init];
    if (self != nil) {
        _stepType = stepType;
        _text = [text copy];
        _utf8ByteLength = utf8ByteLength;
    }
    return self;
}

+ (instancetype)utf8ChunkStepWithText:(NSString *)text utf8ByteLength:(NSUInteger)utf8ByteLength {
    return [[self alloc] initWithStepType:SLTextInputStepTypeUtf8Chunk
                                     text:text
                           utf8ByteLength:utf8ByteLength];
}

+ (instancetype)shiftReturnStep {
    return [[self alloc] initWithStepType:SLTextInputStepTypeShiftReturn
                                     text:nil
                           utf8ByteLength:0];
}

+ (instancetype)returnStep {
    return [[self alloc] initWithStepType:SLTextInputStepTypeReturn
                                     text:nil
                           utf8ByteLength:0];
}

@end

@implementation SLTextInputSender {
    dispatch_queue_t _serialQueue;
    NSCondition *_cancelCondition;
    uint64_t _generation;
    NSTimeInterval _lastEventUptime;
    uint64_t _lastEventGeneration;
}

+ (BOOL)isComposeModeEnabled {
    return [self isComposeModeEnabledInDefaults:NSUserDefaults.standardUserDefaults];
}

+ (void)setComposeModeEnabled:(BOOL)enabled {
    [self setComposeModeEnabled:enabled inDefaults:NSUserDefaults.standardUserDefaults];
}

+ (BOOL)isComposeModeEnabledInDefaults:(NSUserDefaults *)defaults {
    NSUserDefaults *targetDefaults = defaults ?: NSUserDefaults.standardUserDefaults;
    if ([targetDefaults objectForKey:SLKeyboardComposeModeDefaultsKey] == nil) {
        return YES;
    }
    return [targetDefaults boolForKey:SLKeyboardComposeModeDefaultsKey];
}

+ (void)setComposeModeEnabled:(BOOL)enabled inDefaults:(NSUserDefaults *)defaults {
    NSUserDefaults *targetDefaults = defaults ?: NSUserDefaults.standardUserDefaults;
    [targetDefaults setBool:enabled forKey:SLKeyboardComposeModeDefaultsKey];
}

+ (BOOL)isComposeAutoSubmitEnabled {
    return [self isComposeAutoSubmitEnabledInDefaults:NSUserDefaults.standardUserDefaults];
}

+ (void)setComposeAutoSubmitEnabled:(BOOL)enabled {
    [self setComposeAutoSubmitEnabled:enabled inDefaults:NSUserDefaults.standardUserDefaults];
}

+ (BOOL)isComposeAutoSubmitEnabledInDefaults:(NSUserDefaults *)defaults {
    NSUserDefaults *targetDefaults = defaults ?: NSUserDefaults.standardUserDefaults;
    if ([targetDefaults objectForKey:SLKeyboardComposeAutoSubmitDefaultsKey] == nil) {
        return NO;
    }
    return [targetDefaults boolForKey:SLKeyboardComposeAutoSubmitDefaultsKey];
}

+ (void)setComposeAutoSubmitEnabled:(BOOL)enabled inDefaults:(NSUserDefaults *)defaults {
    NSUserDefaults *targetDefaults = defaults ?: NSUserDefaults.standardUserDefaults;
    [targetDefaults setBool:enabled forKey:SLKeyboardComposeAutoSubmitDefaultsKey];
}

+ (NSString *)normalizeLineEndings:(NSString *)text {
    if (text.length == 0) {
        return @"";
    }
    NSString *normalized = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    return [normalized stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
}

+ (NSArray<NSString *> *)splitLineIntoUtf8Chunks:(NSString *)line {
    return [self splitLineIntoUtf8Chunks:line maxBytes:SLTextInputMaxUtf8ChunkBytes];
}

+ (void)appendScalarChunksForSubstring:(NSString *)substring
                              maxBytes:(NSUInteger)maxBytes
                            intoChunks:(NSMutableArray<NSString *> *)chunks {
    NSUInteger length = substring.length;
    NSUInteger index = 0;
    NSMutableString *currentChunk = [NSMutableString string];
    NSUInteger currentBytes = 0;

    while (index < length) {
        unichar ch = [substring characterAtIndex:index];
        NSUInteger unitLen = 1;
        if (ch >= 0xD800 && ch <= 0xDBFF && index + 1 < length) {
            unichar low = [substring characterAtIndex:index + 1];
            if (low >= 0xDC00 && low <= 0xDFFF) {
                unitLen = 2;
            }
        }
        NSString *scalarStr = [substring substringWithRange:NSMakeRange(index, unitLen)];
        index += unitLen;

        NSData *utf8 = [scalarStr dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8.length == 0 || utf8.length > maxBytes) {
            // Skip invalid unpaired surrogates or unencodable code units safely.
            continue;
        }
        if (currentBytes + utf8.length > maxBytes && currentChunk.length > 0) {
            [chunks addObject:[currentChunk copy]];
            [currentChunk setString:@""];
            currentBytes = 0;
        }
        [currentChunk appendString:scalarStr];
        currentBytes += utf8.length;
    }

    if (currentChunk.length > 0) {
        [chunks addObject:[currentChunk copy]];
    }
}

+ (NSArray<NSString *> *)splitLineIntoUtf8Chunks:(NSString *)line maxBytes:(NSUInteger)maxBytes {
    if (line.length == 0) {
        return @[];
    }
    // Each valid Unicode scalar is at most 4 UTF-8 bytes; clamp defensively.
    NSUInteger limit = MAX(maxBytes, (NSUInteger)4);
    NSMutableArray<NSString *> *chunks = [NSMutableArray array];
    NSMutableString *currentChunk = [NSMutableString string];
    NSUInteger currentBytes = 0;

    NSUInteger length = line.length;
    NSUInteger index = 0;
    while (index < length) {
        NSRange clusterRange = [line rangeOfComposedCharacterSequenceAtIndex:index];
        if (clusterRange.length == 0) {
            break;
        }
        NSString *cluster = [line substringWithRange:clusterRange];
        index = NSMaxRange(clusterRange);

        NSData *clusterUtf8 = [cluster dataUsingEncoding:NSUTF8StringEncoding];
        if (clusterUtf8.length == 0) {
            // Fallback for malformed UTF-16 sequences: salvage valid scalars.
            if (currentChunk.length > 0) {
                [chunks addObject:[currentChunk copy]];
                [currentChunk setString:@""];
                currentBytes = 0;
            }
            [self appendScalarChunksForSubstring:cluster maxBytes:limit intoChunks:chunks];
            continue;
        }

        if (clusterUtf8.length > limit) {
            if (currentChunk.length > 0) {
                [chunks addObject:[currentChunk copy]];
                [currentChunk setString:@""];
                currentBytes = 0;
            }
            [self appendScalarChunksForSubstring:cluster maxBytes:limit intoChunks:chunks];
            continue;
        }

        if (currentBytes + clusterUtf8.length > limit && currentChunk.length > 0) {
            [chunks addObject:[currentChunk copy]];
            [currentChunk setString:@""];
            currentBytes = 0;
        }
        [currentChunk appendString:cluster];
        currentBytes += clusterUtf8.length;
    }

    if (currentChunk.length > 0) {
        [chunks addObject:[currentChunk copy]];
    }
    return [chunks copy];
}

+ (NSArray<SLTextInputStep *> *)buildStepsForText:(NSString *)text submitEnter:(BOOL)submitEnter {
    if (text.length == 0) {
        return @[];
    }
    NSString *normalized = [self normalizeLineEndings:text];
    NSArray<NSString *> *lines = [normalized componentsSeparatedByString:@"\n"];
    NSMutableArray<SLTextInputStep *> *steps = [NSMutableArray array];

    for (NSUInteger lineIndex = 0; lineIndex < lines.count; lineIndex++) {
        NSString *line = lines[lineIndex];
        if (line.length > 0) {
            NSArray<NSString *> *chunks = [self splitLineIntoUtf8Chunks:line maxBytes:SLTextInputMaxUtf8ChunkBytes];
            for (NSString *chunk in chunks) {
                NSUInteger byteLength = [chunk lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                if (byteLength > 0 && byteLength <= SLTextInputMaxUtf8ChunkBytes) {
                    [steps addObject:[SLTextInputStep utf8ChunkStepWithText:chunk utf8ByteLength:byteLength]];
                }
            }
        }
        if (lineIndex + 1 < lines.count) {
            [steps addObject:[SLTextInputStep shiftReturnStep]];
        }
    }

    if (submitEnter) {
        [steps addObject:[SLTextInputStep returnStep]];
    }
    return [steps copy];
}

- (instancetype)init {
    return [self initWithSendUtf8Chunk:nil sendShiftReturn:nil sendReturn:nil];
}

- (instancetype)initWithSendUtf8Chunk:(SLTextInputSendUtf8ChunkBlock)sendUtf8Chunk
                      sendShiftReturn:(SLTextInputSendKeyBlock)sendShiftReturn
                           sendReturn:(SLTextInputSendKeyBlock)sendReturn {
    self = [super init];
    if (self != nil) {
        _serialQueue = dispatch_queue_create("com.sidelantern.text-input-sender", DISPATCH_QUEUE_SERIAL);
        _cancelCondition = [[NSCondition alloc] init];
        _generation = 0;
        _lastEventUptime = 0;
        _lastEventGeneration = 0;
        _pacingIntervalMs = kDefaultPacingIntervalMs;
        _sendUtf8ChunkBlock = [sendUtf8Chunk copy];
        _sendShiftReturnBlock = [sendShiftReturn copy];
        _sendReturnBlock = [sendReturn copy];
    }
    return self;
}

- (void)cancelPending {
    [_cancelCondition lock];
    _generation += 1;
    [_cancelCondition broadcast];
    [_cancelCondition unlock];
}

- (BOOL)isGenerationCancelled:(uint64_t)capturedGen {
    [_cancelCondition lock];
    BOOL cancelled = (_generation != capturedGen);
    [_cancelCondition unlock];
    return cancelled;
}

- (BOOL)waitPacingIntervalMs:(NSTimeInterval)pacingMs forGeneration:(uint64_t)capturedGen {
    if (pacingMs <= 0) {
        return ![self isGenerationCancelled:capturedGen];
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:(pacingMs / 1000.0)];
    [_cancelCondition lock];
    while (_generation == capturedGen && deadline.timeIntervalSinceNow > 0) {
        [_cancelCondition waitUntilDate:deadline];
    }
    BOOL active = (_generation == capturedGen);
    [_cancelCondition unlock];
    return active;
}

- (SLTextInputSendUtf8ChunkBlock)resolvedUtf8ChunkBlock {
    if (_sendUtf8ChunkBlock != nil) {
        return _sendUtf8ChunkBlock;
    }
#if !defined(SL_TEXT_INPUT_NO_LIMELIGHT)
    return ^(const char *utf8Bytes, unsigned int length) {
        if (utf8Bytes == NULL || length == 0 || length > SLTextInputMaxUtf8ChunkBytes) {
            return;
        }
        LiSendUtf8TextEvent(utf8Bytes, length);
    };
#else
    return ^(const char *utf8Bytes, unsigned int length) {
        (void)utf8Bytes;
        (void)length;
    };
#endif
}

- (SLTextInputSendKeyBlock)resolvedShiftReturnBlock {
    if (_sendShiftReturnBlock != nil) {
        return _sendShiftReturnBlock;
    }
#if !defined(SL_TEXT_INPUT_NO_LIMELIGHT)
    return ^{
        LiSendKeyboardEvent(kVkLeftShift, KEY_ACTION_DOWN, MODIFIER_SHIFT);
        LiSendKeyboardEvent(kVkReturn, KEY_ACTION_DOWN, MODIFIER_SHIFT);
        usleep(kKeyHoldDurationUsec);
        LiSendKeyboardEvent(kVkReturn, KEY_ACTION_UP, MODIFIER_SHIFT);
        LiSendKeyboardEvent(kVkLeftShift, KEY_ACTION_UP, 0);
    };
#else
    return ^{};
#endif
}

- (SLTextInputSendKeyBlock)resolvedReturnBlock {
    if (_sendReturnBlock != nil) {
        return _sendReturnBlock;
    }
#if !defined(SL_TEXT_INPUT_NO_LIMELIGHT)
    return ^{
        LiSendKeyboardEvent(kVkReturn, KEY_ACTION_DOWN, 0);
        usleep(kKeyHoldDurationUsec);
        LiSendKeyboardEvent(kVkReturn, KEY_ACTION_UP, 0);
    };
#else
    return ^{};
#endif
}

- (SLTextInputSendKeyBlock)resolvedBackspaceBlock {
    if (_sendBackspaceBlock != nil) {
        return _sendBackspaceBlock;
    }
#if !defined(SL_TEXT_INPUT_NO_LIMELIGHT)
    return ^{
        LiSendKeyboardEvent(kVkBackspace, KEY_ACTION_DOWN, 0);
        usleep(kKeyHoldDurationUsec);
        LiSendKeyboardEvent(kVkBackspace, KEY_ACTION_UP, 0);
    };
#else
    return ^{};
#endif
}

- (BOOL)waitInterEventPacingIfNeededMs:(NSTimeInterval)pacingMs forGeneration:(uint64_t)capturedGen {
    if (pacingMs <= 0 || _lastEventUptime <= 0 || _lastEventGeneration != capturedGen) {
        return ![self isGenerationCancelled:capturedGen];
    }
    NSTimeInterval elapsedMs = (NSProcessInfo.processInfo.systemUptime - _lastEventUptime) * 1000.0;
    if (elapsedMs < pacingMs) {
        return [self waitPacingIntervalMs:(pacingMs - elapsedMs) forGeneration:capturedGen];
    }
    return ![self isGenerationCancelled:capturedGen];
}

- (void)sendText:(NSString *)text
     submitEnter:(BOOL)submitEnter
      completion:(dispatch_block_t)completion {
    [self sendBackspaces:0 thenText:text submitEnter:submitEnter completion:completion];
}

- (void)sendBackspaces:(NSUInteger)backspaceCount
              thenText:(NSString *)text
           submitEnter:(BOOL)submitEnter
            completion:(dispatch_block_t)completion {
    NSArray<SLTextInputStep *> *steps = text.length > 0
        ? [SLTextInputSender buildStepsForText:text submitEnter:submitEnter]
        : @[];
    if (backspaceCount == 0 && steps.count == 0) {
        if (completion != nil) {
            completion();
        }
        return;
    }

    [_cancelCondition lock];
    uint64_t capturedGen = _generation;
    [_cancelCondition unlock];

    SLTextInputSendUtf8ChunkBlock sendUtf8Chunk = [self resolvedUtf8ChunkBlock];
    SLTextInputSendKeyBlock sendShiftReturn = [self resolvedShiftReturnBlock];
    SLTextInputSendKeyBlock sendReturn = [self resolvedReturnBlock];
    SLTextInputSendKeyBlock sendBackspace = [self resolvedBackspaceBlock];
    NSTimeInterval pacingMs = _pacingIntervalMs;
    NSUInteger totalEvents = backspaceCount + steps.count;

    __weak typeof(self) weakSelf = self;
    dispatch_async(_serialQueue, ^{
        SLTextInputSender *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (![strongSelf waitInterEventPacingIfNeededMs:pacingMs forGeneration:capturedGen]) {
            return;
        }
        NSUInteger emitted = 0;

        for (NSUInteger i = 0; i < backspaceCount; i++) {
            if ([strongSelf isGenerationCancelled:capturedGen]) {
                return;
            }
            sendBackspace();
            strongSelf->_lastEventUptime = NSProcessInfo.processInfo.systemUptime;
            strongSelf->_lastEventGeneration = capturedGen;
            emitted += 1;
            if (emitted < totalEvents) {
                if (![strongSelf waitPacingIntervalMs:pacingMs forGeneration:capturedGen]) {
                    return;
                }
            }
        }

        for (NSUInteger i = 0; i < steps.count; i++) {
            if ([strongSelf isGenerationCancelled:capturedGen]) {
                return;
            }
            SLTextInputStep *step = steps[i];
            switch (step.stepType) {
                case SLTextInputStepTypeUtf8Chunk: {
                    NSData *utf8 = [step.text dataUsingEncoding:NSUTF8StringEncoding];
                    if (utf8.length > 0 && utf8.length <= SLTextInputMaxUtf8ChunkBytes) {
                        sendUtf8Chunk((const char *)utf8.bytes, (unsigned int)utf8.length);
                    }
                    break;
                }
                case SLTextInputStepTypeShiftReturn:
                    sendShiftReturn();
                    break;
                case SLTextInputStepTypeReturn:
                    sendReturn();
                    break;
            }
            strongSelf->_lastEventUptime = NSProcessInfo.processInfo.systemUptime;
            strongSelf->_lastEventGeneration = capturedGen;
            emitted += 1;
            if (emitted < totalEvents) {
                if (![strongSelf waitPacingIntervalMs:pacingMs forGeneration:capturedGen]) {
                    return;
                }
            }
        }

        if (completion != nil && ![strongSelf isGenerationCancelled:capturedGen]) {
            completion();
        }
    });
}

- (void)sendSerializedBlock:(dispatch_block_t)block
                 completion:(dispatch_block_t)completion {
    if (block == nil) {
        if (completion != nil) {
            completion();
        }
        return;
    }

    [_cancelCondition lock];
    uint64_t capturedGen = _generation;
    [_cancelCondition unlock];

    dispatch_block_t workBlock = [block copy];
    NSTimeInterval pacingMs = _pacingIntervalMs;
    __weak typeof(self) weakSelf = self;
    dispatch_async(_serialQueue, ^{
        SLTextInputSender *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (![strongSelf waitInterEventPacingIfNeededMs:pacingMs forGeneration:capturedGen]) {
            return;
        }
        workBlock();
        strongSelf->_lastEventUptime = NSProcessInfo.processInfo.systemUptime;
        strongSelf->_lastEventGeneration = capturedGen;
        if (completion != nil && ![strongSelf isGenerationCancelled:capturedGen]) {
            completion();
        }
    });
}

- (void)sendReturnWithCompletion:(dispatch_block_t)completion {
    SLTextInputSendKeyBlock sendReturn = [self resolvedReturnBlock];
    [self sendSerializedBlock:sendReturn completion:completion];
}

- (void)sendBackspaceWithCompletion:(dispatch_block_t)completion {
    SLTextInputSendKeyBlock sendBackspace = [self resolvedBackspaceBlock];
    [self sendSerializedBlock:sendBackspace completion:completion];
}

@end

@implementation SLDictationStateTracker {
    NSUInteger _activePlaceholderCount;
    BOOL _dictationActive;
}

+ (BOOL)isDictationModeActiveWithFieldDictationActive:(BOOL)dictationActive
                                      primaryLanguage:(NSString *)primaryLanguage {
    return dictationActive || [primaryLanguage isEqualToString:@"dictation"];
}

- (BOOL)isDictationActive {
    return _dictationActive;
}

- (void)didInsertDictationResultPlaceholder {
    _activePlaceholderCount += 1;
    _dictationActive = YES;
}

- (BOOL)didRemoveDictationResultPlaceholderWithWillInsertResult:(BOOL)willInsertResult {
    if (_activePlaceholderCount > 0) {
        _activePlaceholderCount -= 1;
    }
    if (!willInsertResult && _activePlaceholderCount == 0 && _dictationActive) {
        _dictationActive = NO;
        return YES;
    }
    return NO;
}

- (void)didEndDictationRecording {
    _activePlaceholderCount = 0;
    _dictationActive = NO;
}

- (void)didFailDictationRecognition {
    _activePlaceholderCount = 0;
    _dictationActive = NO;
}

- (void)reset {
    _activePlaceholderCount = 0;
    _dictationActive = NO;
}

@end

@implementation SLComposeBarLayoutHelper

+ (SLComposeBarVerticalLayout)verticalLayoutForBoundsMaxY:(double)boundsMaxY
                                              safeAreaTop:(double)safeAreaTop
                                           safeAreaBottom:(double)safeAreaBottom
                                          keyboardOverlap:(double)keyboardOverlap
                                          preferredHeight:(double)preferredHeight {
    double bottomOffset = MAX(keyboardOverlap, safeAreaBottom);
    double availableHeight = MAX(0.0, boundsMaxY - bottomOffset - safeAreaTop);
    double clampedPreferred = MAX(0.0, preferredHeight);
    double barHeight = MIN(clampedPreferred, availableHeight);
    double originY = boundsMaxY - bottomOffset - barHeight;
    SLComposeBarVerticalLayout layout = {
        .originY = originY,
        .height = barHeight,
        .availableHeight = availableHeight,
    };
    return layout;
}

+ (double)contentHeightForBarHeight:(double)barHeight verticalPadding:(double)verticalPadding {
    double contentTop = verticalPadding;
    double contentBottom = barHeight - verticalPadding;
    return MAX(0.0, contentBottom - contentTop);
}

+ (BOOL)shouldEnableScrollForFittedTextHeight:(double)fittedHeight contentHeight:(double)contentHeight {
    return (fittedHeight > contentHeight + 1.0);
}

+ (BOOL)shouldResetContentOffsetForShouldScroll:(BOOL)shouldScroll
                                       offsetX:(double)offsetX
                                       offsetY:(double)offsetY {
    if (shouldScroll) {
        return NO;
    }
    return (offsetX != 0.0 || offsetY != 0.0);
}

+ (double)keyboardPanOverlapForKeyboardOverlap:(double)keyboardOverlap
                                safeAreaBottom:(double)safeAreaBottom
                                 composeHeight:(double)composeHeight {
    if (composeHeight > 0.0) {
        return MAX(keyboardOverlap, safeAreaBottom) + composeHeight;
    }
    return keyboardOverlap;
}

@end

@implementation SLDirectKeyboardInputAction

- (instancetype)initWithBackspaceCount:(NSUInteger)backspaceCount
                            textToSend:(NSString *)textToSend
            shouldResetFieldToSentinel:(BOOL)shouldResetFieldToSentinel {
    self = [super init];
    if (self != nil) {
        _backspaceCount = backspaceCount;
        _textToSend = [textToSend copy];
        _shouldResetFieldToSentinel = shouldResetFieldToSentinel;
    }
    return self;
}

@end

@implementation SLDirectKeyboardInputBuffer {
    NSString *_committedText;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _committedText = SLDirectKeyboardSentinel;
    }
    return self;
}

- (NSString *)committedText {
    return _committedText;
}

- (void)reset {
    _committedText = SLDirectKeyboardSentinel;
}

+ (NSUInteger)commonPrefixLengthBetween:(NSString *)first and:(NSString *)second {
    NSUInteger firstLen = first.length;
    NSUInteger secondLen = second.length;
    NSUInteger index = 0;

    while (index < firstLen && index < secondLen) {
        NSRange r1 = [first rangeOfComposedCharacterSequenceAtIndex:index];
        NSRange r2 = [second rangeOfComposedCharacterSequenceAtIndex:index];
        if (r1.length == 0 || r1.length != r2.length) {
            break;
        }
        NSString *s1 = [first substringWithRange:r1];
        NSString *s2 = [second substringWithRange:r2];
        if (![s1 isEqualToString:s2]) {
            break;
        }
        index = NSMaxRange(r1);
    }
    return index;
}

+ (NSUInteger)composedCharacterCountInString:(NSString *)string fromIndex:(NSUInteger)startIndex {
    NSUInteger count = 0;
    NSUInteger length = string.length;
    NSUInteger index = startIndex;
    while (index < length) {
        NSRange range = [string rangeOfComposedCharacterSequenceAtIndex:index];
        if (range.length == 0) {
            break;
        }
        count += 1;
        index = NSMaxRange(range);
    }
    return count;
}

- (SLDirectKeyboardInputAction *)computeDeltaForText:(NSString *)currentText
                                     isDictationMode:(BOOL)isDictationMode {
    NSString *effectiveText = currentText ?: @"";
    NSUInteger commonPrefix = [self.class commonPrefixLengthBetween:_committedText and:effectiveText];
    NSUInteger backspaces = [self.class composedCharacterCountInString:_committedText fromIndex:commonPrefix];
    NSString *deltaText = (commonPrefix < effectiveText.length)
        ? [effectiveText substringFromIndex:commonPrefix]
        : nil;

    // NEVER overwrite UITextField.text or selectedTextRange while non-empty!
    // On iOS 16+ Live Dictation, UIKit routes dictation callbacks to the private UIFieldEditor
    // and keeps textInputMode.primaryLanguage as the active keyboard locale, so programmatically
    // resetting textField.text to the sentinel kills ongoing dictation after the first word.
    // Only replenish the "0" sentinel when the field has been backspaced completely empty
    // (length == 0) so subsequent backspaces continue firing UIControlEventEditingChanged.
    if (effectiveText.length == 0 && !isDictationMode) {
        _committedText = SLDirectKeyboardSentinel;
        return [[SLDirectKeyboardInputAction alloc] initWithBackspaceCount:backspaces
                                                                textToSend:deltaText
                                                shouldResetFieldToSentinel:YES];
    }

    _committedText = [effectiveText copy];
    return [[SLDirectKeyboardInputAction alloc] initWithBackspaceCount:backspaces
                                                            textToSend:deltaText
                                            shouldResetFieldToSentinel:NO];
}

- (SLDirectKeyboardInputAction *)processEditingChangedWithText:(NSString *)currentText
                                                 hasMarkedText:(BOOL)hasMarkedText
                                               isDictationMode:(BOOL)isDictationMode {
    if (hasMarkedText) {
        // Never mutate UITextField.text or emit provisional IME/dictation text while markedTextRange != nil.
        return [[SLDirectKeyboardInputAction alloc] initWithBackspaceCount:0
                                                                textToSend:nil
                                                shouldResetFieldToSentinel:NO];
    }
    return [self computeDeltaForText:currentText isDictationMode:isDictationMode];
}

- (SLDirectKeyboardInputAction *)flushPendingWithText:(NSString *)currentText
                                        hasMarkedText:(BOOL)hasMarkedText
                                      isDictationMode:(BOOL)isDictationMode {
    if (hasMarkedText || isDictationMode) {
        return [[SLDirectKeyboardInputAction alloc] initWithBackspaceCount:0
                                                                textToSend:nil
                                                shouldResetFieldToSentinel:NO];
    }
    return [self computeDeltaForText:currentText isDictationMode:NO];
}

@end
