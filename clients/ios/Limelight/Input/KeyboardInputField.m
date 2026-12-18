//
//  KeyboardInputField.m
//  Moonlight
//
//  Created by Cameron Gutman on 12/2/22.
//  Copyright © 2022 Moonlight Game Streaming Project. All rights reserved.
//

#import "KeyboardInputField.h"
#import "SLTextInputSender.h"

@implementation KeyboardInputField {
    SLDictationStateTracker *_dictationTracker;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        _dictationTracker = [[SLDictationStateTracker alloc] init];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (self != nil) {
        _dictationTracker = [[SLDictationStateTracker alloc] init];
    }
    return self;
}

- (BOOL)isDictationActive {
    return _dictationTracker.isDictationActive;
}

- (UIEditingInteractionConfiguration) editingInteractionConfiguration {
    // Suppress the Undo menu that appears with a 3 finger tap
    return UIEditingInteractionConfigurationNone;
}

- (id)insertDictationResultPlaceholder {
    [_dictationTracker didInsertDictationResultPlaceholder];
    if ([UITextField instancesRespondToSelector:@selector(insertDictationResultPlaceholder)]) {
        return [super insertDictationResultPlaceholder];
    }
    return [[NSObject alloc] init];
}

- (void)removeDictationResultPlaceholder:(id)placeholder willInsertResult:(BOOL)willInsertResult {
    if ([UITextField instancesRespondToSelector:@selector(removeDictationResultPlaceholder:willInsertResult:)]) {
        [super removeDictationResultPlaceholder:placeholder willInsertResult:willInsertResult];
    }
    BOOL didEnd = [_dictationTracker didRemoveDictationResultPlaceholderWithWillInsertResult:willInsertResult];
    if (didEnd && self.onDictationRecordingDidEnd != nil) {
        self.onDictationRecordingDidEnd();
    }
}

- (void)dictationRecordingDidEnd {
    if ([UITextField instancesRespondToSelector:@selector(dictationRecordingDidEnd)]) {
        [super dictationRecordingDidEnd];
    }
    [_dictationTracker didEndDictationRecording];
    if (self.onDictationRecordingDidEnd != nil) {
        self.onDictationRecordingDidEnd();
    }
}

- (void)dictationRecognitionFailed {
    if ([UITextField instancesRespondToSelector:@selector(dictationRecognitionFailed)]) {
        [super dictationRecognitionFailed];
    }
    [_dictationTracker didFailDictationRecognition];
    if (self.onDictationRecordingDidEnd != nil) {
        self.onDictationRecordingDidEnd();
    }
}

- (BOOL)resignFirstResponder {
    [_dictationTracker reset];
    return [super resignFirstResponder];
}

@end
