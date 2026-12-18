//
//  SLComposeInputBar.m
//  Moonlight
//
//  Native Compose Bar overlay docked above KeyboardShortcutBar and the iOS
//  keyboard via SLKeyboardFrameTracker.
//

#import "SLComposeInputBar.h"
#import "SLTextInputSender.h"

#if !TARGET_OS_TV

static const CGFloat kBarVerticalPadding = 8.0;
static const CGFloat kBarHorizontalPadding = 8.0;
static const CGFloat kControlSpacing = 6.0;
static const CGFloat kActionButtonHeight = 36.0;
static const CGFloat kClearButtonWidth = 28.0;
static const NSInteger kMaxVisibleLines = 4;

@interface SLComposeTextView : UITextView
@property (nonatomic, copy, nullable) void (^commandReturnHandler)(void);
@end

@implementation SLComposeTextView

- (NSArray<UIKeyCommand *> *)keyCommands {
    UIKeyCommand *cmdReturn = [UIKeyCommand keyCommandWithInput:@"\r"
                                                  modifierFlags:UIKeyModifierCommand
                                                         action:@selector(handleCommandReturn:)];
    if (@available(iOS 15.0, *)) {
        cmdReturn.wantsPriorityOverSystemBehavior = YES;
    }
    return [([super keyCommands] ?: @[]) arrayByAddingObject:cmdReturn];
}

- (void)handleCommandReturn:(UIKeyCommand *)command {
    (void)command;
    if (self.commandReturnHandler != nil) {
        self.commandReturnHandler();
    }
}

@end

@interface SLComposeInputBar () <UITextViewDelegate>
@end

@implementation SLComposeInputBar {
    UIVisualEffectView *_blurView;
    UIView *_topBorderView;
    UIView *_fieldContainerView;
    SLComposeTextView *_textView;
    UILabel *_placeholderLabel;
    UIButton *_clearButton;
    UIButton *_autoSubmitButton;
    UIButton *_sendButton;
    BOOL _autoSubmitEnabled;
    CGFloat _lastReportedHeight;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        self.accessibilityIdentifier = @"compose-input-bar";
        self.backgroundColor = [UIColor colorWithWhite:0.11 alpha:0.86];
        self.clipsToBounds = YES;

        _blurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        _blurView.userInteractionEnabled = NO;
        [self addSubview:_blurView];

        _topBorderView = [[UIView alloc] initWithFrame:CGRectZero];
        _topBorderView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        _topBorderView.userInteractionEnabled = NO;
        [self addSubview:_topBorderView];

        _fieldContainerView = [[UIView alloc] initWithFrame:CGRectZero];
        _fieldContainerView.backgroundColor = UIColor.tertiarySystemFillColor;
        _fieldContainerView.layer.cornerRadius = 10.0;
        _fieldContainerView.layer.borderWidth = 0.5;
        _fieldContainerView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
        _fieldContainerView.clipsToBounds = YES;
        [self addSubview:_fieldContainerView];

        _textView = [[SLComposeTextView alloc] initWithFrame:CGRectZero];
        _textView.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        _textView.backgroundColor = UIColor.clearColor;
        _textView.textColor = UIColor.labelColor;
        _textView.tintColor = UIColor.systemBlueColor;
        _textView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCallout];
        _textView.textContainerInset = UIEdgeInsetsMake(8.0, 6.0, 8.0, 4.0);
        _textView.keyboardAppearance = UIKeyboardAppearanceDark;
        _textView.returnKeyType = UIReturnKeyDefault;
        _textView.autocorrectionType = UITextAutocorrectionTypeDefault;
        _textView.autocapitalizationType = UITextAutocapitalizationTypeSentences;
        _textView.spellCheckingType = UITextSpellCheckingTypeDefault;
        _textView.enablesReturnKeyAutomatically = NO;
        _textView.scrollEnabled = NO;
        _textView.delegate = self;
        _textView.accessibilityIdentifier = @"compose-text-view";
        __weak typeof(self) weakSelf = self;
        _textView.commandReturnHandler = ^{
            [weakSelf triggerSendWithEnter:YES];
        };
        [_fieldContainerView addSubview:_textView];

        _placeholderLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _placeholderLabel.text = NSLocalizedStringFromTable(@"compose.placeholder", @"KeyboardShortcuts", nil);
        _placeholderLabel.font = _textView.font;
        _placeholderLabel.textColor = UIColor.placeholderTextColor;
        _placeholderLabel.numberOfLines = 1;
        _placeholderLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _placeholderLabel.userInteractionEnabled = NO;
        _placeholderLabel.accessibilityIdentifier = @"compose-placeholder";
        [_fieldContainerView addSubview:_placeholderLabel];

        _clearButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImageSymbolConfiguration *clearSymbol = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
        [_clearButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill" withConfiguration:clearSymbol] forState:UIControlStateNormal];
        _clearButton.tintColor = UIColor.secondaryLabelColor;
        _clearButton.hidden = YES;
        _clearButton.accessibilityIdentifier = @"compose-clear-button";
        _clearButton.accessibilityLabel = NSLocalizedStringFromTable(@"compose.clear", @"KeyboardShortcuts", nil);
        [_clearButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
            (void)action;
            [weakSelf clearDraft];
        }] forControlEvents:UIControlEventTouchUpInside];
        [_fieldContainerView addSubview:_clearButton];

        _autoSubmitEnabled = [SLTextInputSender isComposeAutoSubmitEnabled];

        _autoSubmitButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _autoSubmitButton.accessibilityIdentifier = @"compose-auto-submit-toggle";
        [_autoSubmitButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
            (void)action;
            [weakSelf toggleAutoSubmit];
        }] forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_autoSubmitButton];

        _sendButton = [self makeActionButtonWithTitle:NSLocalizedStringFromTable(@"compose.send", @"KeyboardShortcuts", nil)
                                              primary:YES
                              accessibilityIdentifier:@"compose-send-button"
                                              handler:^{
            SLComposeInputBar *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            [strongSelf triggerSendWithEnter:strongSelf->_autoSubmitEnabled];
        }];
        [self addSubview:_sendButton];

        [self updateAutoSubmitAppearance];
        [self updateControlsForDraftState];
    }
    return self;
}

- (UIButton *)makeActionButtonWithTitle:(NSString *)title
                                primary:(BOOL)primary
                accessibilityIdentifier:(NSString *)accessibilityIdentifier
                                handler:(dispatch_block_t)handler {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *config = primary
        ? [UIButtonConfiguration filledButtonConfiguration]
        : [UIButtonConfiguration tintedButtonConfiguration];
    config.title = title;
    config.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    config.contentInsets = NSDirectionalEdgeInsetsMake(6.0, 10.0, 6.0, 10.0);
    config.baseBackgroundColor = primary ? UIColor.systemBlueColor : UIColor.tertiarySystemFillColor;
    config.baseForegroundColor = primary ? UIColor.whiteColor : UIColor.labelColor;
    config.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
        NSMutableDictionary *updated = [attrs mutableCopy];
        updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        return updated;
    };
    button.configuration = config;
    button.accessibilityIdentifier = accessibilityIdentifier;
    button.titleLabel.numberOfLines = 1;
    [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
        (void)action;
        if (handler != nil) {
            handler();
        }
    }] forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UITextView *)textView {
    return _textView;
}

- (NSString *)draftText {
    return _textView.text ?: @"";
}

- (void)setDraftText:(NSString *)draftText {
    _textView.text = draftText ?: @"";
    _textView.contentOffset = CGPointZero;
    [self updateControlsForDraftState];
    [self notifyPreferredHeightIfNeeded];
    [self setNeedsLayout];
}

- (BOOL)hasDraftText {
    return _textView.text.length > 0;
}

- (void)attachInputAccessoryView:(UIView *)accessoryView {
    if (_textView.inputAccessoryView != accessoryView) {
        _textView.inputAccessoryView = accessoryView;
        if (_textView.isFirstResponder) {
            [_textView reloadInputViews];
        }
    }
}

- (void)clearDraft {
    if (_textView.text.length == 0) {
        if (!CGPointEqualToPoint(_textView.contentOffset, CGPointZero)) {
            _textView.contentOffset = CGPointZero;
        }
        return;
    }
    _textView.text = @"";
    _textView.contentOffset = CGPointZero;
    [self updateControlsForDraftState];
    [self notifyPreferredHeightIfNeeded];
    [self setNeedsLayout];
}

- (BOOL)beginComposing {
    return [_textView becomeFirstResponder];
}

- (BOOL)endComposing {
    return [_textView resignFirstResponder];
}

- (void)triggerSendWithEnter:(BOOL)submitEnter {
    NSString *text = [_textView.text copy];
    if (text.length == 0) {
        return;
    }
    _textView.text = @"";
    _textView.contentOffset = CGPointZero;
    [self updateControlsForDraftState];
    [self notifyPreferredHeightIfNeeded];
    [self setNeedsLayout];
    if (self.sendHandler != nil) {
        self.sendHandler(text, submitEnter);
    }
}

- (BOOL)autoSubmitEnabled {
    return _autoSubmitEnabled;
}

- (void)setAutoSubmitEnabled:(BOOL)autoSubmitEnabled {
    if (_autoSubmitEnabled == autoSubmitEnabled) {
        return;
    }
    _autoSubmitEnabled = autoSubmitEnabled;
    [SLTextInputSender setComposeAutoSubmitEnabled:autoSubmitEnabled];
    [self updateAutoSubmitAppearance];
    [self setNeedsLayout];
}

- (void)toggleAutoSubmit {
    self.autoSubmitEnabled = !_autoSubmitEnabled;
}

- (void)updateAutoSubmitAppearance {
    UIButtonConfiguration *config = [UIButtonConfiguration tintedButtonConfiguration];
    NSString *title = NSLocalizedStringFromTable(@"compose.auto_submit", @"KeyboardShortcuts", nil);
    NSString *symbolName = _autoSubmitEnabled ? @"checkmark.square.fill" : @"square";
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightSemibold];
    config.image = [UIImage systemImageNamed:symbolName withConfiguration:symCfg];
    config.imagePadding = 4.0;
    config.title = title;
    config.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    config.contentInsets = NSDirectionalEdgeInsetsMake(6.0, 8.0, 6.0, 8.0);
    config.baseBackgroundColor = _autoSubmitEnabled ? UIColor.systemBlueColor : UIColor.tertiarySystemFillColor;
    config.baseForegroundColor = _autoSubmitEnabled ? UIColor.systemBlueColor : UIColor.secondaryLabelColor;
    config.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
        NSMutableDictionary *updated = [attrs mutableCopy];
        updated[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        return updated;
    };
    _autoSubmitButton.configuration = config;
    _autoSubmitButton.titleLabel.numberOfLines = 1;
    _autoSubmitButton.accessibilityValue = _autoSubmitEnabled ? @"1" : @"0";
}

- (void)updateControlsForDraftState {
    BOOL hasText = (_textView.text.length > 0);
    _placeholderLabel.hidden = hasText;
    _clearButton.hidden = !hasText;
    _sendButton.enabled = hasText;
    _sendButton.alpha = hasText ? 1.0 : 0.45;
}

- (CGFloat)minimumTextHeight {
    UIFont *font = _textView.font ?: [UIFont preferredFontForTextStyle:UIFontTextStyleCallout];
    CGFloat insets = _textView.textContainerInset.top + _textView.textContainerInset.bottom;
    return MAX(kActionButtonHeight, ceil(font.lineHeight + insets));
}

- (CGFloat)maximumTextHeight {
    UIFont *font = _textView.font ?: [UIFont preferredFontForTextStyle:UIFontTextStyleCallout];
    CGFloat insets = _textView.textContainerInset.top + _textView.textContainerInset.bottom;
    return ceil(font.lineHeight * kMaxVisibleLines + insets);
}

- (CGSize)buttonSizeForButton:(UIButton *)button {
    CGSize fitting = [button sizeThatFits:CGSizeMake(140.0, kActionButtonHeight)];
    return CGSizeMake(MAX(48.0, ceil(fitting.width)), kActionButtonHeight);
}

- (CGFloat)availableTextWidthForBarWidth:(CGFloat)width {
    CGFloat safeLeft = self.safeAreaInsets.left;
    CGFloat safeRight = self.safeAreaInsets.right;
    CGFloat autoSubmitWidth = [self buttonSizeForButton:_autoSubmitButton].width;
    CGFloat sendWidth = [self buttonSizeForButton:_sendButton].width;
    CGFloat rightControls = autoSubmitWidth + kControlSpacing + sendWidth;
    CGFloat fieldWidth = width - safeLeft - safeRight - (kBarHorizontalPadding * 2.0) - kControlSpacing - rightControls;
    CGFloat clearReserve = (_textView.text.length > 0) ? (kClearButtonWidth + 4.0) : 0.0;
    return MAX(80.0, fieldWidth - clearReserve);
}

- (CGFloat)preferredHeightForWidth:(CGFloat)width {
    CGFloat effectiveWidth = width > 0 ? width : CGRectGetWidth(self.bounds);
    if (effectiveWidth <= 0) {
        effectiveWidth = 320.0;
    }
    CGFloat textWidth = [self availableTextWidthForBarWidth:effectiveWidth];
    CGSize fitted = [_textView sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)];
    CGFloat minH = [self minimumTextHeight];
    CGFloat maxH = [self maximumTextHeight];
    CGFloat clampedTextH = MAX(minH, MIN(maxH, ceil(fitted.height)));
    return clampedTextH + (kBarVerticalPadding * 2.0);
}

- (void)notifyPreferredHeightIfNeeded {
    CGFloat width = CGRectGetWidth(self.bounds);
    if (width <= 0) {
        return;
    }
    CGFloat preferred = [self preferredHeightForWidth:width];
    if (fabs(preferred - _lastReportedHeight) > 0.5) {
        _lastReportedHeight = preferred;
        if (self.preferredHeightDidChange != nil) {
            self.preferredHeightDidChange();
        }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect bounds = self.bounds;
    _blurView.frame = bounds;
    CGFloat hairline = 1.0 / MAX(1.0, self.window.screen.scale ?: UIScreen.mainScreen.scale);
    _topBorderView.frame = CGRectMake(0, 0, CGRectGetWidth(bounds), hairline);

    CGFloat left = self.safeAreaInsets.left + kBarHorizontalPadding;
    CGFloat right = CGRectGetWidth(bounds) - self.safeAreaInsets.right - kBarHorizontalPadding;
    CGFloat contentTop = kBarVerticalPadding;
    CGFloat contentBottom = CGRectGetHeight(bounds) - kBarVerticalPadding;
    CGFloat contentHeight = (CGFloat)[SLComposeBarLayoutHelper contentHeightForBarHeight:CGRectGetHeight(bounds)
                                                                         verticalPadding:kBarVerticalPadding];
    CGFloat actionHeight = MIN(kActionButtonHeight, contentHeight);

    CGSize sendSize = [self buttonSizeForButton:_sendButton];
    CGSize autoSubmitSize = [self buttonSizeForButton:_autoSubmitButton];

    CGFloat sendX = right - sendSize.width;
    CGFloat autoSubmitX = sendX - kControlSpacing - autoSubmitSize.width;
    CGFloat buttonY = contentBottom - actionHeight;
    _sendButton.frame = CGRectMake(sendX, buttonY, sendSize.width, actionHeight);
    _autoSubmitButton.frame = CGRectMake(autoSubmitX, buttonY, autoSubmitSize.width, actionHeight);

    CGFloat fieldWidth = MAX(80.0, autoSubmitX - kControlSpacing - left);
    _fieldContainerView.frame = CGRectMake(left, contentTop, fieldWidth, contentHeight);

    BOOL hasText = (_textView.text.length > 0);
    CGFloat clearWidth = hasText ? kClearButtonWidth : 0.0;
    CGFloat textWidth = MAX(40.0, fieldWidth - clearWidth - (hasText ? 4.0 : 0.0));
    _textView.frame = CGRectMake(0, 0, textWidth, contentHeight);

    CGSize fitted = [_textView sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)];
    BOOL shouldScroll = [SLComposeBarLayoutHelper shouldEnableScrollForFittedTextHeight:fitted.height
                                                                          contentHeight:contentHeight];
    if (_textView.scrollEnabled != shouldScroll) {
        _textView.scrollEnabled = shouldScroll;
    }
    if ([SLComposeBarLayoutHelper shouldResetContentOffsetForShouldScroll:shouldScroll
                                                                  offsetX:_textView.contentOffset.x
                                                                  offsetY:_textView.contentOffset.y]) {
        _textView.contentOffset = CGPointZero;
    }

    if (hasText) {
        _clearButton.frame = CGRectMake(fieldWidth - kClearButtonWidth - 2.0,
                                        contentHeight - actionHeight,
                                        kClearButtonWidth,
                                        actionHeight);
    }

    CGFloat placeholderX = _textView.textContainerInset.left + _textView.textContainer.lineFragmentPadding;
    CGFloat placeholderY = _textView.textContainerInset.top;
    CGFloat placeholderWidth = MAX(0, textWidth - placeholderX - _textView.textContainerInset.right);
    CGFloat placeholderHeight = ceil((_placeholderLabel.font ?: _textView.font).lineHeight);
    _placeholderLabel.frame = CGRectMake(placeholderX, placeholderY, placeholderWidth, placeholderHeight);

    _lastReportedHeight = CGRectGetHeight(bounds);
}

#pragma mark - UITextViewDelegate

- (void)textViewDidBeginEditing:(UITextView *)textView {
    (void)textView;
    if (self.editingDidBeginHandler != nil) {
        self.editingDidBeginHandler();
    }
}

- (void)textViewDidEndEditing:(UITextView *)textView {
    (void)textView;
    if (self.editingDidEndHandler != nil) {
        self.editingDidEndHandler();
    }
}

- (void)textViewDidChange:(UITextView *)textView {
    (void)textView;
    [self updateControlsForDraftState];
    [self notifyPreferredHeightIfNeeded];
    [self setNeedsLayout];
}

@end

#endif
