#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SLLanguageOption) {
    SLLanguageOptionSystem = 0,
    SLLanguageOptionZhHans = 1,
    SLLanguageOptionEnglish = 2,
};

extern NSString * const SLLanguageCodeSystem;
extern NSString * const SLLanguageCodeZhHans;
extern NSString * const SLLanguageCodeEnglish;

extern NSString * const SLLanguageDefaultsKey;
extern NSString * const SLLanguageDidChangeNotification;
extern NSString * const SLLanguageCodeUserInfoKey;
extern NSString * const SLGitCommitInfoKey;

@interface SLLocalizedBundle : NSBundle
@end

@interface SLLanguageManager : NSObject

@property (nonatomic, readonly) SLLanguageOption selectedLanguageOption;
@property (nonatomic, copy, readonly) NSString *selectedLanguageCode;

+ (instancetype)sharedManager;
+ (void)installBundleOverrideIfNeeded;

+ (NSString *)languageCodeForOption:(SLLanguageOption)option;
+ (SLLanguageOption)languageOptionForCode:(nullable NSString *)code;
+ (NSString *)normalizedLanguageCodeForCode:(nullable NSString *)code;

- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults
                          baseBundle:(NSBundle *)baseBundle NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (void)installBundleOverride;
- (void)setSelectedLanguageOption:(SLLanguageOption)option;
- (void)setSelectedLanguageCode:(nullable NSString *)code;

// Build info helpers
+ (NSString *)appVersionDisplayString;
+ (NSString *)gitCommitDisplayString;
+ (NSString *)copyableBuildSummary;

+ (NSString *)appVersionDisplayStringForInfoDictionary:(nullable NSDictionary<NSString *, id> *)info;
+ (NSString *)gitCommitDisplayStringForInfoDictionary:(nullable NSDictionary<NSString *, id> *)info;
+ (NSString *)copyableBuildSummaryForInfoDictionary:(nullable NSDictionary<NSString *, id> *)info;

@end

NS_ASSUME_NONNULL_END
