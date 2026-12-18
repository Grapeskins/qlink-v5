//
//  SLTextInputSender.h
//  Moonlight
//
//  UTF-8 safe chunked text sender, Compose mode preference store, and
//  direct-mode dictation/IME delta buffer.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Maximum UTF-8 byte length per wire chunk (strictly below moonlight-common-c's
/// 32-byte UTF8_TEXT_EVENT_MAX_COUNT / NV_UNICODE_PACKET.text[32] limit).
extern const NSUInteger SLTextInputMaxUtf8ChunkBytes;

/// NSUserDefaults key storing the persisted Compose vs Direct keyboard mode
/// preference (default = YES, Compose mode).
extern NSString * const SLKeyboardComposeModeDefaultsKey;

/// NSUserDefaults key storing whether tapping Send in Compose Bar automatically
/// appends a Return key press to submit (default = NO, insert text only).
extern NSString * const SLKeyboardComposeAutoSubmitDefaultsKey;

/// Sentinel character kept in the hidden direct-mode UITextField so backspace
/// presses can be detected without clearing user text mid-dictation.
extern NSString * const SLDirectKeyboardSentinel;

typedef NS_ENUM(NSInteger, SLTextInputStepType) {
    SLTextInputStepTypeUtf8Chunk = 0,
    SLTextInputStepTypeShiftReturn = 1,
    SLTextInputStepTypeReturn = 2,
};

@interface SLTextInputStep : NSObject

@property (nonatomic, readonly) SLTextInputStepType stepType;
@property (nonatomic, readonly, copy, nullable) NSString *text;
@property (nonatomic, readonly) NSUInteger utf8ByteLength;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)utf8ChunkStepWithText:(NSString *)text utf8ByteLength:(NSUInteger)utf8ByteLength;
+ (instancetype)shiftReturnStep;
+ (instancetype)returnStep;

@end

typedef void (^SLTextInputSendUtf8ChunkBlock)(const char *utf8Bytes, unsigned int length);
typedef void (^SLTextInputSendKeyBlock)(void);

@interface SLTextInputSender : NSObject

/// Delay between sequential packets on the serial dispatch queue (default: 8 ms).
@property (nonatomic) NSTimeInterval pacingIntervalMs;

/// Injectable transport hooks (default to moonlight-common-c LiSend* calls when nil).
@property (nonatomic, copy, nullable) SLTextInputSendUtf8ChunkBlock sendUtf8ChunkBlock;
@property (nonatomic, copy, nullable) SLTextInputSendKeyBlock sendShiftReturnBlock;
@property (nonatomic, copy, nullable) SLTextInputSendKeyBlock sendReturnBlock;
@property (nonatomic, copy, nullable) SLTextInputSendKeyBlock sendBackspaceBlock;

+ (BOOL)isComposeModeEnabled;
+ (void)setComposeModeEnabled:(BOOL)enabled;
+ (BOOL)isComposeModeEnabledInDefaults:(nullable NSUserDefaults *)defaults;
+ (void)setComposeModeEnabled:(BOOL)enabled inDefaults:(nullable NSUserDefaults *)defaults;

+ (BOOL)isComposeAutoSubmitEnabled;
+ (void)setComposeAutoSubmitEnabled:(BOOL)enabled;
+ (BOOL)isComposeAutoSubmitEnabledInDefaults:(nullable NSUserDefaults *)defaults;
+ (void)setComposeAutoSubmitEnabled:(BOOL)enabled inDefaults:(nullable NSUserDefaults *)defaults;

+ (NSString *)normalizeLineEndings:(NSString *)text;
+ (NSArray<NSString *> *)splitLineIntoUtf8Chunks:(NSString *)line;
+ (NSArray<NSString *> *)splitLineIntoUtf8Chunks:(NSString *)line maxBytes:(NSUInteger)maxBytes;
+ (NSArray<SLTextInputStep *> *)buildStepsForText:(NSString *)text submitEnter:(BOOL)submitEnter;

- (instancetype)init;
- (instancetype)initWithSendUtf8Chunk:(nullable SLTextInputSendUtf8ChunkBlock)sendUtf8Chunk
                      sendShiftReturn:(nullable SLTextInputSendKeyBlock)sendShiftReturn
                           sendReturn:(nullable SLTextInputSendKeyBlock)sendReturn;

- (void)sendText:(NSString *)text
     submitEnter:(BOOL)submitEnter
      completion:(nullable dispatch_block_t)completion;

- (void)sendBackspaces:(NSUInteger)backspaceCount
              thenText:(nullable NSString *)text
           submitEnter:(BOOL)submitEnter
            completion:(nullable dispatch_block_t)completion;

- (void)sendReturnWithCompletion:(nullable dispatch_block_t)completion;
- (void)sendBackspaceWithCompletion:(nullable dispatch_block_t)completion;
- (void)sendSerializedBlock:(dispatch_block_t)block
                 completion:(nullable dispatch_block_t)completion;

/// Cancels all queued/pending text input steps immediately.
- (void)cancelPending;

@end

/// Tracks UITextInput dictation placeholder and recording lifecycle so iOS 16+
/// Live Dictation (where primaryLanguage stays e.g. "zh-Hans"/"en-US") is
/// accurately recognized without prematurely resetting the direct-mode sentinel.
@interface SLDictationStateTracker : NSObject

@property (nonatomic, readonly, getter=isDictationActive) BOOL dictationActive;

+ (BOOL)isDictationModeActiveWithFieldDictationActive:(BOOL)dictationActive
                                      primaryLanguage:(nullable NSString *)primaryLanguage;

- (void)didInsertDictationResultPlaceholder;
- (BOOL)didRemoveDictationResultPlaceholderWithWillInsertResult:(BOOL)willInsertResult;
- (void)didEndDictationRecording;
- (void)didFailDictationRecognition;
- (void)reset;

@end

typedef struct {
    double originY;
    double height;
    double availableHeight;
} SLComposeBarVerticalLayout;

/// Pure geometry helpers shared by StreamFrameViewController and SLComposeInputBar
/// for height clamping, scroll activation/reset, and keyboard pan overlap.
@interface SLComposeBarLayoutHelper : NSObject

+ (SLComposeBarVerticalLayout)verticalLayoutForBoundsMaxY:(double)boundsMaxY
                                              safeAreaTop:(double)safeAreaTop
                                           safeAreaBottom:(double)safeAreaBottom
                                          keyboardOverlap:(double)keyboardOverlap
                                          preferredHeight:(double)preferredHeight;

+ (double)contentHeightForBarHeight:(double)barHeight verticalPadding:(double)verticalPadding;

+ (BOOL)shouldEnableScrollForFittedTextHeight:(double)fittedHeight contentHeight:(double)contentHeight;

+ (BOOL)shouldResetContentOffsetForShouldScroll:(BOOL)shouldScroll
                                       offsetX:(double)offsetX
                                       offsetY:(double)offsetY;

+ (double)keyboardPanOverlapForKeyboardOverlap:(double)keyboardOverlap
                                safeAreaBottom:(double)safeAreaBottom
                                 composeHeight:(double)composeHeight;

@end

@interface SLDirectKeyboardInputAction : NSObject

@property (nonatomic, readonly) NSUInteger backspaceCount;
@property (nonatomic, readonly, copy, nullable) NSString *textToSend;
@property (nonatomic, readonly) BOOL shouldResetFieldToSentinel;

- (instancetype)initWithBackspaceCount:(NSUInteger)backspaceCount
                            textToSend:(nullable NSString *)textToSend
            shouldResetFieldToSentinel:(BOOL)shouldResetFieldToSentinel;

@end

/// Tracks already-sent text for the hidden direct-mode UITextField so IME
/// marked-text composition and iOS Voice Dictation never have their text or
/// selection overwritten mid-session.
@interface SLDirectKeyboardInputBuffer : NSObject

@property (nonatomic, readonly, copy) NSString *committedText;

- (instancetype)init;
- (void)reset;

- (SLDirectKeyboardInputAction *)processEditingChangedWithText:(nullable NSString *)currentText
                                                 hasMarkedText:(BOOL)hasMarkedText
                                               isDictationMode:(BOOL)isDictationMode;

- (SLDirectKeyboardInputAction *)flushPendingWithText:(nullable NSString *)currentText
                                        hasMarkedText:(BOOL)hasMarkedText
                                      isDictationMode:(BOOL)isDictationMode;

@end

NS_ASSUME_NONNULL_END
