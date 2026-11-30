// "Also on this disk": space JunkCleanup will not touch, but the user might want to know about.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, CCInsightAction) {
    CCInsightActionNone,
    CCInsightActionCopyCommand,
    CCInsightActionOpenURL,
    /// Removes the downloaded Aerial videos not in use; they belong to root, so macOS asks for an administrator.
    CCInsightActionRemoveAerials,
    /// Removes Chrome's on-device AI model and sets Chrome's own policy that keeps it from downloading it again.
    CCInsightActionRemoveChromeAI,
};

@interface CCInsight : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic) long long bytes;
@property (nonatomic) CCInsightAction action;
/// The command to copy or the URL to open.
@property (nonatomic, copy, nullable) NSString *payload;
/// Extra values for the detail text after the size ({1}, {2}…).
@property (nonatomic, copy) NSArray<NSString *> *extra;
@property (nonatomic, readonly) NSString *titleKey;
@property (nonatomic, readonly) NSString *detailKey;
@end

@interface CCInsights : NSObject
/// Slow (sizes folders, asks tmutil); call off the main thread. trashTargetEnabled hides the Trash insight.
+ (NSArray<CCInsight *> *)scanWithTrashTargetEnabled:(BOOL)trashTargetEnabled;
/// What Apple Intelligence's models take, from MobileAsset's records in folder (the newest version of each model).
+ (long long)appleIntelligenceBytesInFolder:(NSString *)folder;

/// Where macOS keeps the Aerial videos it downloads for the wallpaper and the screen saver.
+ (NSString *)aerialFolder;
/// The wallpaper or the screen saver shuffles all Aerials: macOS then downloads every one of them and keeps them all.
+ (BOOL)aerialShuffleIn:(NSString *)wallpaperStore;
/// The downloaded Aerial videos (.mov one level down in folder) except those named in use (by asset id or file name).
+ (NSArray<NSString *> *)aerialVideosIn:(NSString *)folder keeping:(NSSet<NSString *> *)inUse;
/// The Aerials the wallpaper and the screen saver use now: asset ids from the wallpaper store and the shown video.
+ (NSSet<NSString *> *)aerialsInUse;
/// Where Chrome keeps its on-device AI model (Gemini Nano).
+ (NSString *)chromeModelFolder;
@end

NS_ASSUME_NONNULL_END
