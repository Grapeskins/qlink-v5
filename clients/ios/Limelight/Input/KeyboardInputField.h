//
//  KeyboardInputField.h
//  Moonlight
//
//  Created by Cameron Gutman on 12/2/22.
//  Copyright © 2022 Moonlight Game Streaming Project. All rights reserved.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface KeyboardInputField : UITextField

@property (nonatomic, readonly, getter=isDictationActive) BOOL dictationActive;
@property (nonatomic, copy, nullable) void (^onDictationRecordingDidEnd)(void);

@end

NS_ASSUME_NONNULL_END
