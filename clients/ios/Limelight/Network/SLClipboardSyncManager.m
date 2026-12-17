#import "SLClipboardSyncManager.h"
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE && !TARGET_OS_TV
#import <UIKit/UIKit.h>
#endif

static const NSTimeInterval SLClipboardDefaultPollInterval = 0.75;
static const NSTimeInterval SLClipboardDefaultDisabledBackoffInterval = 5.0;

@implementation SLClipboardSyncManager {
    SLClipboardTransportBlock _transport;
    SLClipboardPasteboardWriteBlock _pasteboardWriter;
    SLClipboardPasteboardReadBlock _pasteboardReader;
    dispatch_queue_t _queue;
    dispatch_queue_t _callbackQueue;

    uint64_t _generation;
    uint64_t _sendGeneration;
    NSUInteger _inFlightSendCount;
    BOOL _active;
    BOOL _paused;
    BOOL _invalidated;
    BOOL _baselinePrimed;
    BOOL _pollInFlight;
    SLClipboardCancelBlock _inFlightPollCancel;
    NSMutableArray<SLClipboardCancelBlock> *_inFlightSendCancels;
    NSCountedSet<NSString *> *_inFlightSentHashes;
    dispatch_source_t _pollTimer;

    SLClipboardSyncState _state;
    uint64_t _lastHostRevision;
    NSString *_lastHostHash;
    NSString *_lastAppliedHash;
    NSString *_lastSentHash;
    NSTimeInterval _currentPollInterval;
}

+ (BOOL)isClipboardSyncEnabled {
    return [self isClipboardSyncEnabledInUserDefaults:NSUserDefaults.standardUserDefaults];
}

+ (BOOL)isClipboardSyncEnabledInUserDefaults:(NSUserDefaults *)userDefaults {
    id value = [userDefaults objectForKey:SLClipboardSyncEnabledDefaultsKey];
    if (value == nil) {
        return YES;
    }
    if ([value isKindOfClass:NSNumber.class]) {
        return [(NSNumber *)value boolValue];
    }
    return YES;
}

+ (void)setClipboardSyncEnabled:(BOOL)enabled {
    [self setClipboardSyncEnabled:enabled inUserDefaults:NSUserDefaults.standardUserDefaults];
}

+ (void)setClipboardSyncEnabled:(BOOL)enabled inUserDefaults:(NSUserDefaults *)userDefaults {
    [userDefaults setBool:enabled forKey:SLClipboardSyncEnabledDefaultsKey];
}

- (instancetype)initWithTransport:(SLClipboardTransportBlock)transport {
    return [self initWithTransport:transport pasteboardWriter:nil pasteboardReader:nil callbackQueue:nil];
}

- (instancetype)initWithTransport:(SLClipboardTransportBlock)transport
                 pasteboardWriter:(nullable SLClipboardPasteboardWriteBlock)pasteboardWriter
                 pasteboardReader:(nullable SLClipboardPasteboardReadBlock)pasteboardReader
                    callbackQueue:(nullable dispatch_queue_t)callbackQueue {
    self = [super init];
    if (self) {
        _transport = [transport copy];
        _callbackQueue = callbackQueue ?: dispatch_get_main_queue();
        _queue = dispatch_queue_create("com.sidelantern.clipboard.sync", DISPATCH_QUEUE_SERIAL);
        _pollInterval = SLClipboardDefaultPollInterval;
        _disabledBackoffInterval = SLClipboardDefaultDisabledBackoffInterval;
        _currentPollInterval = _pollInterval;
        _state = SLClipboardSyncStateStopped;
        _inFlightSendCancels = [NSMutableArray array];
        _inFlightSentHashes = [NSCountedSet set];

        if (pasteboardWriter != nil) {
            _pasteboardWriter = [pasteboardWriter copy];
        } else {
#if TARGET_OS_IPHONE && !TARGET_OS_TV
            _pasteboardWriter = ^(NSString *text) {
                UIPasteboard.generalPasteboard.string = text;
            };
#else
            _pasteboardWriter = ^(NSString *text) {
                (void)text;
            };
#endif
        }

        if (pasteboardReader != nil) {
            _pasteboardReader = [pasteboardReader copy];
        } else {
#if TARGET_OS_IPHONE && !TARGET_OS_TV
            _pasteboardReader = ^NSString * _Nullable {
                return UIPasteboard.generalPasteboard.string;
            };
#else
            _pasteboardReader = ^NSString * _Nullable {
                return nil;
            };
#endif
        }
    }
    return self;
}

- (void)dealloc {
    if (_pollTimer != nil) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
    if (_inFlightPollCancel != nil) {
        _inFlightPollCancel();
        _inFlightPollCancel = nil;
    }
    for (SLClipboardCancelBlock cancel in _inFlightSendCancels) {
        cancel();
    }
    [_inFlightSendCancels removeAllObjects];
    if (!_invalidated && _cleanupHandler != nil) {
        _invalidated = YES;
        _cleanupHandler();
        _cleanupHandler = nil;
    }
}

#pragma mark - Thread-safe Property Accessors

- (SLClipboardSyncState)state {
    __block SLClipboardSyncState value;
    dispatch_sync(_queue, ^{ value = self->_state; });
    return value;
}

- (uint64_t)lastHostRevision {
    __block uint64_t value;
    dispatch_sync(_queue, ^{ value = self->_lastHostRevision; });
    return value;
}

- (NSString *)lastAppliedHash {
    __block NSString *value;
    dispatch_sync(_queue, ^{ value = self->_lastAppliedHash.copy; });
    return value;
}

- (NSString *)lastSentHash {
    __block NSString *value;
    dispatch_sync(_queue, ^{ value = self->_lastSentHash.copy; });
    return value;
}

- (NSTimeInterval)currentPollInterval {
    __block NSTimeInterval value;
    dispatch_sync(_queue, ^{ value = self->_currentPollInterval; });
    return value;
}

#pragma mark - Lifecycle

- (void)start {
    dispatch_async(_queue, ^{
        if (self->_invalidated) {
            return;
        }
        if (self->_active && !self->_paused) {
            return;
        }
        self->_generation++;
        [self cancelTimerAndPollOnQueue];
        self->_active = YES;
        self->_paused = NO;
        self->_baselinePrimed = NO;
        self->_lastHostRevision = 0;
        self->_lastHostHash = nil;
        self->_lastAppliedHash = nil;
        self->_lastSentHash = nil;
        self->_currentPollInterval = self.pollInterval;
        [self transitionStateOnQueue:SLClipboardSyncStateRunning];
        [self performPollOnQueue];
    });
}

- (void)pause {
    dispatch_async(_queue, ^{
        if (!self->_active || self->_paused) {
            return;
        }
        self->_paused = YES;
        self->_generation++;
        [self cancelTimerAndPollOnQueue];
        [self transitionStateOnQueue:SLClipboardSyncStatePaused];
    });
}

- (void)resume {
    dispatch_async(_queue, ^{
        if (self->_invalidated || !self->_active || !self->_paused) {
            return;
        }
        self->_paused = NO;
        self->_generation++;
        [self transitionStateOnQueue:SLClipboardSyncStateRunning];
        [self performPollOnQueue];
    });
}

- (void)stop {
    dispatch_async(_queue, ^{
        self->_active = NO;
        self->_paused = NO;
        self->_generation++;
        [self cancelTimerAndPollOnQueue];
        [self transitionStateOnQueue:SLClipboardSyncStateStopped];
    });
}

- (void)invalidate {
    dispatch_async(_queue, ^{
        self->_active = NO;
        self->_paused = NO;
        self->_generation++;
        self->_sendGeneration++;
        self->_inFlightSendCount = 0;
        [self cancelTimerAndPollOnQueue];
        NSArray<SLClipboardCancelBlock> *sends = [self->_inFlightSendCancels copy];
        [self->_inFlightSendCancels removeAllObjects];
        [self->_inFlightSentHashes removeAllObjects];
        for (SLClipboardCancelBlock cancel in sends) {
            cancel();
        }
        [self transitionStateOnQueue:SLClipboardSyncStateStopped];
        if (!self->_invalidated) {
            self->_invalidated = YES;
            void (^cleanup)(void) = self->_cleanupHandler;
            self->_cleanupHandler = nil;
            if (cleanup != nil) {
                cleanup();
            }
        }
    });
}

#pragma mark - Explicit iOS -> Host Send

- (void)sendCurrentPasteboardToHostWithCompletion:(nullable void (^)(SLClipboardSendResult result))completion {
    SLClipboardPasteboardReadBlock reader = _pasteboardReader;
    if (reader == nil) {
        [self sendTextToHost:nil completion:completion];
        return;
    }
    if (_callbackQueue == dispatch_get_main_queue() && NSThread.isMainThread) {
        NSString *text = reader();
        [self sendTextToHost:text completion:completion];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(_callbackQueue, ^{
        SLClipboardSyncManager *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        NSString *text = reader();
        [strongSelf sendTextToHost:text completion:completion];
    });
}

- (void)sendTextToHost:(nullable NSString *)text
            completion:(nullable void (^)(SLClipboardSendResult result))completion {
    SLClipboardPayloadValidationResult validation = SLClipboardPayloadValid;
    NSData *encoded = SLClipboardEncodePutPayload(text, &validation);
    if (encoded == nil) {
        SLClipboardSendResult mapped = SLClipboardSendResultInvalidPayload;
        if (validation == SLClipboardPayloadEmpty) {
            mapped = SLClipboardSendResultEmpty;
        } else if (validation == SLClipboardPayloadTooLarge) {
            mapped = SLClipboardSendResultTooLarge;
        }
        [self dispatchSendResult:mapped completion:completion];
        return;
    }

    NSString *textCopy = [text copy];
    NSString *sentHash = SLClipboardSHA256HexForString(textCopy);
    dispatch_queue_t callbackQueue = _callbackQueue;

    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        SLClipboardSyncManager *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_invalidated || strongSelf->_transport == nil) {
            if (completion != nil) {
                dispatch_async(callbackQueue, ^{
                    completion(SLClipboardSendResultFailed);
                });
            }
            return;
        }
        strongSelf->_sendGeneration++;
        strongSelf->_inFlightSendCount++;
        [strongSelf->_inFlightSentHashes addObject:sentHash];

        __block SLClipboardCancelBlock cancelBlock = nil;
        __block BOOL finished = NO;
        cancelBlock = strongSelf->_transport(@"PUT", 0, NO, textCopy, ^(SLClipboardResponse *response) {
            SLClipboardSyncManager *inner = weakSelf;
            if (inner == nil) {
                return;
            }
            dispatch_async(inner->_queue, ^{
                finished = YES;
                if (inner->_inFlightSendCount > 0) {
                    inner->_inFlightSendCount--;
                }
                inner->_sendGeneration++;
                if (cancelBlock != nil) {
                    [inner->_inFlightSendCancels removeObjectIdenticalTo:cancelBlock];
                    cancelBlock = nil;
                }
                [inner->_inFlightSentHashes removeObject:sentHash];
                [inner handlePutResponseOnQueue:response sentHash:sentHash completion:completion];
            });
        });

        if (cancelBlock != nil && !finished) {
            [strongSelf->_inFlightSendCancels addObject:cancelBlock];
        }
    });
}

- (void)handlePutResponseOnQueue:(SLClipboardResponse *)response
                        sentHash:(NSString *)sentHash
                      completion:(nullable void (^)(SLClipboardSendResult result))completion {
    if (response == nil || !response.valid) {
        [self dispatchSendResult:SLClipboardSendResultFailed completion:completion];
        return;
    }

    switch (response.statusCode) {
        case 200: {
            _lastHostRevision = MAX(_lastHostRevision, response.revision);
            _lastSentHash = [sentHash copy];
            _lastHostHash = [sentHash copy];
            if (![_lastAppliedHash isEqualToString:sentHash]) {
                _lastAppliedHash = nil;
            }
            _baselinePrimed = YES;
#ifdef Limelight_Logger_h
            Log(LOG_I, @"Clipboard PUT succeeded (rev=%llu, applied=%d)",
                (unsigned long long)_lastHostRevision, response.applied ? 1 : 0);
#endif
            SLClipboardSendResult result = response.applied
                ? SLClipboardSendResultSent
                : SLClipboardSendResultUnchanged;
            [self dispatchSendResult:result completion:completion];
            return;
        }
        case 403: {
            if (_active && !_paused) {
                _currentPollInterval = self.disabledBackoffInterval;
                [self transitionStateOnQueue:SLClipboardSyncStateHostDisabled];
            }
            [self dispatchSendResult:SLClipboardSendResultHostDisabled completion:completion];
            return;
        }
        case 404: {
            _active = NO;
            _paused = NO;
            _generation++;
            [self cancelTimerAndPollOnQueue];
            [self transitionStateOnQueue:SLClipboardSyncStateUnsupported];
            [self dispatchSendResult:SLClipboardSendResultUnsupported completion:completion];
            return;
        }
        case 409: {
            [self dispatchSendResult:SLClipboardSendResultNoActiveStream completion:completion];
            return;
        }
        case 413: {
            [self dispatchSendResult:SLClipboardSendResultTooLarge completion:completion];
            return;
        }
        case 400: {
            SLClipboardSendResult result = [response.errorCode isEqualToString:@"empty_text"]
                ? SLClipboardSendResultEmpty
                : SLClipboardSendResultInvalidPayload;
            [self dispatchSendResult:result completion:completion];
            return;
        }
        default: {
            [self dispatchSendResult:SLClipboardSendResultFailed completion:completion];
            return;
        }
    }
}

#pragma mark - Host -> iOS Polling (Internal, on _queue)

- (void)cancelTimerAndPollOnQueue {
    if (_pollTimer != nil) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
    if (_inFlightPollCancel != nil) {
        SLClipboardCancelBlock cancel = _inFlightPollCancel;
        _inFlightPollCancel = nil;
        cancel();
    }
    _pollInFlight = NO;
}

- (void)transitionStateOnQueue:(SLClipboardSyncState)newState {
    if (_state == newState) {
        return;
    }
    _state = newState;
    void (^handler)(SLClipboardSyncState) = self.stateChangedHandler;
    if (handler != nil) {
        dispatch_async(_callbackQueue, ^{
            handler(newState);
        });
    }
}

- (void)scheduleNextPollOnQueueWithDelay:(NSTimeInterval)delay {
    if (!_active || _paused || _invalidated) {
        return;
    }
    if (_pollTimer != nil) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
    NSTimeInterval safeDelay = MAX(0.01, delay);
    _currentPollInterval = safeDelay;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    uint64_t delayNs = (uint64_t)(safeDelay * (double)NSEC_PER_SEC);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs), DISPATCH_TIME_FOREVER, delayNs / 10);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        SLClipboardSyncManager *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (strongSelf->_pollTimer == timer) {
            dispatch_source_cancel(timer);
            strongSelf->_pollTimer = nil;
        }
        [strongSelf performPollOnQueue];
    });
    _pollTimer = timer;
    dispatch_resume(timer);
}

- (void)performPollOnQueue {
    if (!_active || _paused || _invalidated || _pollInFlight || _transport == nil) {
        return;
    }

    _pollInFlight = YES;
    uint64_t sessionGeneration = _generation;
    uint64_t sendGeneration = _sendGeneration;
    BOOL metaOnly = !_baselinePrimed;
    uint64_t sinceRev = _baselinePrimed ? _lastHostRevision : 0;

    __weak typeof(self) weakSelf = self;
    __block BOOL finished = NO;
    SLClipboardCancelBlock cancel = _transport(@"GET", sinceRev, metaOnly, nil, ^(SLClipboardResponse *response) {
        SLClipboardSyncManager *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        dispatch_async(strongSelf->_queue, ^{
            finished = YES;
            if (sessionGeneration != strongSelf->_generation || !strongSelf->_active || strongSelf->_paused || strongSelf->_invalidated) {
                return;
            }
            strongSelf->_pollInFlight = NO;
            strongSelf->_inFlightPollCancel = nil;
            BOOL staleForSend = (sendGeneration != strongSelf->_sendGeneration) || (strongSelf->_inFlightSendCount > 0);
            [strongSelf handlePollResponseOnQueue:response wasBaseline:metaOnly staleForSend:staleForSend];
        });
    });

    if (!finished && sessionGeneration == _generation) {
        _inFlightPollCancel = cancel;
    }
}

- (void)handlePollResponseOnQueue:(SLClipboardResponse *)response
                      wasBaseline:(BOOL)wasBaseline
                     staleForSend:(BOOL)staleForSend {
    if (response == nil || !response.valid) {
        [self scheduleNextPollOnQueueWithDelay:self.pollInterval];
        return;
    }

    if (staleForSend) {
        if (response.statusCode == 404) {
#ifdef Limelight_Logger_h
            Log(LOG_I, @"Clipboard endpoint unsupported on host (404); stopping sync for session");
#endif
            _active = NO;
            _paused = NO;
            _generation++;
            [self cancelTimerAndPollOnQueue];
            [self transitionStateOnQueue:SLClipboardSyncStateUnsupported];
            return;
        }
        [self scheduleNextPollOnQueueWithDelay:self.pollInterval];
        return;
    }

    switch (response.statusCode) {
        case 304: {
            _lastHostRevision = MAX(_lastHostRevision, response.revision);
            [self transitionStateOnQueue:SLClipboardSyncStateRunning];
            [self scheduleNextPollOnQueueWithDelay:self.pollInterval];
            return;
        }
        case 200: {
            [self transitionStateOnQueue:SLClipboardSyncStateRunning];
            if (response.revision < _lastHostRevision) {
                [self scheduleNextPollOnQueueWithDelay:self.pollInterval];
                return;
            }
            uint64_t previousRevision = _lastHostRevision;
            _lastHostRevision = MAX(_lastHostRevision, response.revision);

            if (wasBaseline) {
                NSString *normalizedHash = nil;
                if (response.hasText) {
                    if (response.text.length > 0) {
                        normalizedHash = SLClipboardSHA256HexForString(response.text);
                    } else if (response.contentHash.length > 0) {
                        normalizedHash = [[response.contentHash stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
                    }
                }
                _lastHostHash = normalizedHash.length > 0 ? [normalizedHash copy] : nil;
                _baselinePrimed = YES;
                if (response.hasText && normalizedHash.length > 0) {
                    _lastAppliedHash = [normalizedHash copy];
                }
#ifdef Limelight_Logger_h
                Log(LOG_I, @"Clipboard baseline primed (rev=%llu, hasText=%d)",
                    (unsigned long long)_lastHostRevision, response.hasText ? 1 : 0);
#endif
            } else if (response.hasText && response.text.length > 0) {
                NSString *effectiveHash = SLClipboardSHA256HexForString(response.text);
                if (effectiveHash.length > 0) {
                    _lastHostHash = [effectiveHash copy];
                    BOOL isEchoFromSend = (_lastSentHash.length > 0 && [effectiveHash isEqualToString:_lastSentHash]) ||
                                          [_inFlightSentHashes countForObject:effectiveHash] > 0;
                    BOOL isAlreadyApplied = (_lastAppliedHash.length > 0 && [effectiveHash isEqualToString:_lastAppliedHash]);
                    if (!isEchoFromSend && !isAlreadyApplied) {
                        _lastAppliedHash = [effectiveHash copy];
                        _lastSentHash = nil;
                        NSString *textToWrite = [response.text copy];
                        SLClipboardPasteboardWriteBlock writer = _pasteboardWriter;
#ifdef Limelight_Logger_h
                        Log(LOG_I, @"Clipboard synced from host (rev=%llu, bytes=%lu)",
                            (unsigned long long)_lastHostRevision,
                            (unsigned long)[textToWrite lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
#endif
                        if (writer != nil) {
                            dispatch_async(_callbackQueue, ^{
                                writer(textToWrite);
                            });
                        }
                    }
                }
            } else {
                _lastHostHash = nil;
                if (!response.hasText && response.revision > previousRevision) {
                    _lastSentHash = nil;
                    _lastAppliedHash = nil;
                }
            }

            [self scheduleNextPollOnQueueWithDelay:self.pollInterval];
            return;
        }
        case 403: {
#ifdef Limelight_Logger_h
            Log(LOG_I, @"Clipboard sync disabled on host (403); backing off poll interval");
#endif
            [self transitionStateOnQueue:SLClipboardSyncStateHostDisabled];
            [self scheduleNextPollOnQueueWithDelay:self.disabledBackoffInterval];
            return;
        }
        case 404: {
#ifdef Limelight_Logger_h
            Log(LOG_I, @"Clipboard endpoint unsupported on host (404); stopping sync for session");
#endif
            _active = NO;
            _paused = NO;
            _generation++;
            [self cancelTimerAndPollOnQueue];
            [self transitionStateOnQueue:SLClipboardSyncStateUnsupported];
            return;
        }
        case 409: {
            [self scheduleNextPollOnQueueWithDelay:self.pollInterval];
            return;
        }
        case 401: {
            [self scheduleNextPollOnQueueWithDelay:self.disabledBackoffInterval];
            return;
        }
        default: {
            [self scheduleNextPollOnQueueWithDelay:self.pollInterval];
            return;
        }
    }
}

- (void)dispatchSendResult:(SLClipboardSendResult)result
                completion:(nullable void (^)(SLClipboardSendResult result))completion {
    if (completion == nil) {
        return;
    }
    dispatch_async(_callbackQueue, ^{
        completion(result);
    });
}

@end
