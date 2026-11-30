#import "CCInsights.h"
#import "CCCore.h"
#import "CCEngine.h"
#include <glob.h>
#include <sys/stat.h>

@implementation CCInsight
- (NSString *)titleKey { return [NSString stringWithFormat:@"insight.%@.title", self.identifier]; }
- (NSString *)detailKey { return [NSString stringWithFormat:@"insight.%@.detail", self.identifier]; }
@end

static const long long GB = 1024LL * 1024 * 1024;

static CCInsight *Make(NSString *identifier, NSString *symbol, long long bytes, CCInsightAction action, NSString *payload) {
    CCInsight *i = [CCInsight new];
    i.identifier = identifier;
    i.symbol = symbol;
    i.bytes = bytes;
    i.action = action;
    i.payload = payload;
    i.extra = @[];
    return i;
}

static long long FolderSize(NSString *folder, BOOL *denied) {
    CCTarget *t = [CCTarget new];
    t.identifier = @"insight";
    t.rootPatterns = @[ folder ];
    CCScanOptions *options = [CCScanOptions new];
    options.maxTopEntries = 0;
    CCScanResult *r = [[CCScanEngine new] scanTarget:t options:options cancel:nil onBytes:nil];
    if (denied) *denied = r.accessDenied;
    return r.totalBytes;
}

static long long GlobSize(const char *pattern) {
    glob_t g;
    long long total = 0;
    if (glob(pattern, 0, NULL, &g) == 0) {
        for (size_t i = 0; i < g.gl_pathc; i++) {
            struct stat st;
            if (lstat(g.gl_pathv[i], &st) == 0 && S_ISREG(st.st_mode)) total += st.st_size;
        }
    }
    globfree(&g);
    return total;
}

static NSString *Run(NSString *tool, NSArray<NSString *> *arguments) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = arguments;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:nil]) return @"";
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

/// Apple Intelligence's on-device models, as MobileAsset records them: world-readable descriptors, read as plain property
/// lists, no private API. Several versions of one model can be on record; only the newest one counts.
static long long AppleIntelligenceBytes(NSString *folder) {
    NSArray<NSString *> *types = @[
        @"com.apple.MobileAsset.UAF.FM.GenerativeModels", @"com.apple.MobileAsset.UAF.FM.Visual", @"com.apple.MobileAsset.UAF.FM.CodeLM",
        @"com.apple.MobileAsset.UAF.Photos.MagicCleanup", @"com.apple.MobileAsset.UAF.Photos.SpatialPhotosRelive",
    ];
    NSString *prefix = @"AutoAssetDescriptors_Entry_";
    // "<type>_<model>_<version>_0.state": the newest version of each model and its size.
    NSMutableDictionary<NSString *, NSArray *> *newest = [NSMutableDictionary dictionary];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil]) {
        if (![name hasPrefix:prefix] || ![name hasSuffix:@"_0.state"]) continue;
        NSString *entry = [name substringWithRange:NSMakeRange(prefix.length, name.length - prefix.length - @"_0.state".length)];
        BOOL wanted = NO;
        for (NSString *type in types) wanted |= [entry hasPrefix:[type stringByAppendingString:@"_"]];
        NSRange cut = [entry rangeOfString:@"_" options:NSBackwardsSearch];
        if (!wanted || cut.location == NSNotFound) continue;
        NSString *model = [entry substringToIndex:cut.location], *version = [entry substringFromIndex:cut.location + 1];

        NSData *data = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]];
        NSDictionary *state = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
        if (![state isKindOfClass:NSDictionary.class]) continue;
        NSData *blob = state[@"SUCorePersistedStatePolicySecureCodedObjectsFields"][@"assetDescriptor"];
        NSDictionary *archive = [blob isKindOfClass:NSData.class]
            ? [NSPropertyListSerialization propertyListWithData:blob options:0 format:NULL error:nil] : nil;
        NSArray *objects = [archive isKindOfClass:NSDictionary.class] ? archive[@"$objects"] : nil;
        long long bytes = 0;
        for (id object in [objects isKindOfClass:NSArray.class] ? objects : @[])
            if ([object isKindOfClass:NSDictionary.class] && [object[@"downloadedFilesystemBytes"] isKindOfClass:NSNumber.class])
                bytes = [object[@"downloadedFilesystemBytes"] longLongValue];
        NSArray *known = newest[model];
        if (!known || [version compare:known[0] options:NSNumericSearch] == NSOrderedDescending) newest[model] = @[ version, @(bytes) ];
    }
    long long total = 0;
    for (NSArray *v in newest.allValues) total += [v[1] longLongValue];
    return total;
}

/// The wallpaper store (macOS 14+): a property list whose choices carry their configuration as an embedded property list.
static NSString *WallpaperStore(void) {
    return [CCHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/com.apple.wallpaper/Store/Index.plist"];
}

static void CollectAssetIds(id node, NSMutableSet<NSString *> *ids) {
    if ([node isKindOfClass:NSDictionary.class]) {
        for (id key in node) {
            id value = node[key];
            if ([key isEqual:@"assetID"] && [value isKindOfClass:NSString.class]) [ids addObject:value];
            else CollectAssetIds(value, ids);
        }
    } else if ([node isKindOfClass:NSArray.class]) {
        for (id value in node) CollectAssetIds(value, ids);
    } else if ([node isKindOfClass:NSData.class]) {
        id inner = [NSPropertyListSerialization propertyListWithData:node options:0 format:NULL error:nil];
        if (inner) CollectAssetIds(inner, ids);
    }
}

static NSSet<NSString *> *AssetIdsIn(NSString *store) {
    NSMutableSet *ids = [NSMutableSet set];
    NSData *data = [NSData dataWithContentsOfFile:store];
    id plist = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
    if (plist) CollectAssetIds(plist, ids);
    return ids;
}

@implementation CCInsights

+ (long long)appleIntelligenceBytesInFolder:(NSString *)folder { return AppleIntelligenceBytes(folder); }

+ (NSString *)chromeModelFolder {
    return [CCHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Google/Chrome/OptGuideOnDeviceModel"];
}

+ (NSString *)aerialFolder { return @"/Library/Application Support/com.apple.idleassetsd/Customer"; }

+ (BOOL)aerialShuffleIn:(NSString *)wallpaperStore {
    for (NSString *asset in AssetIdsIn(wallpaperStore))
        if ([asset hasPrefix:@"shuffle-"]) return YES;
    return NO;
}

+ (NSSet<NSString *> *)aerialsInUse {
    NSMutableSet *inUse = [AssetIdsIn(WallpaperStore()) mutableCopy];
    // The video on screen now; with a shuffle it is the only one named anywhere.
    NSString *shown = [[NSUserDefaults alloc] initWithSuiteName:@"com.apple.wallpaper"].dictionaryRepresentation[@"SystemWallpaperURL"];
    if ([shown isKindOfClass:NSString.class]) {
        NSString *path = [NSURL URLWithString:shown].path;
        if (path.length) [inUse addObject:path.lastPathComponent.stringByDeletingPathExtension];
    }
    return inUse;
}

+ (NSArray<NSString *> *)aerialVideosIn:(NSString *)folder keeping:(NSSet<NSString *> *)inUse {
    NSMutableSet *keep = [NSMutableSet set];
    for (NSString *name in inUse) [keep addObject:name.uppercaseString];
    NSMutableArray *found = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *quality in [fm contentsOfDirectoryAtPath:folder error:nil]) {
        NSString *dir = [folder stringByAppendingPathComponent:quality];
        struct stat st;
        if (lstat(dir.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name.pathExtension.lowercaseString isEqualToString:@"mov"]) continue;
            if ([keep containsObject:name.stringByDeletingPathExtension.uppercaseString]) continue;
            NSString *path = [dir stringByAppendingPathComponent:name];
            if (lstat(path.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode)) [found addObject:path];
        }
    }
    return found;
}

+ (NSArray<CCInsight *> *)scanWithTrashTargetEnabled:(BOOL)trashTargetEnabled {
    NSMutableArray<CCInsight *> *found = [NSMutableArray array];
    NSString *home = CCHomeDirectory();

    // Purgeable space: what macOS reports as available for important use beyond the plain free space —
    // mostly local Time Machine snapshots and iCloud files that can be evicted.
    NSURL *volume = [NSURL fileURLWithPath:home];
    NSDictionary *values = [volume resourceValuesForKeys:@[ NSURLVolumeAvailableCapacityKey, NSURLVolumeAvailableCapacityForImportantUsageKey ]
                                                   error:nil];
    long long available = [values[NSURLVolumeAvailableCapacityKey] longLongValue];
    long long important = [values[NSURLVolumeAvailableCapacityForImportantUsageKey] longLongValue];
    NSString *snapshots = Run(@"/usr/bin/tmutil", @[ @"listlocalsnapshots", @"/" ]);
    NSUInteger snapshotCount = 0;
    for (NSString *line in [snapshots componentsSeparatedByString:@"\n"])
        if ([line containsString:@"com.apple.TimeMachine"]) snapshotCount++;

    // Aerial videos: macOS marks them purgeable, so Finder counts them as available, yet it keeps every one the wallpaper
    // or the screen saver may show. With "Shuffle all Aerials" that is all of them, tens of gigabytes, never freed.
    long long purgeable = MAX(0, important - available);
    NSArray<NSString *> *aerials = [self aerialVideosIn:[self aerialFolder] keeping:[self aerialsInUse]];
    long long aerialBytes = 0;
    for (NSString *path in aerials) {
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) == 0) aerialBytes += (long long)st.st_blocks * 512;
    }
    if (aerialBytes >= GB) {
        BOOL shuffle = [self aerialShuffleIn:WallpaperStore()];
        CCInsight *i = shuffle
            ? Make(@"aerialshuffle", @"photo.on.rectangle", aerialBytes, CCInsightActionOpenURL,
                   @"x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")
            : Make(@"aerials", @"photo.on.rectangle", aerialBytes, CCInsightActionRemoveAerials, nil);
        i.extra = @[ CCFormatCount((long long)aerials.count) ];
        [found addObject:i];
        // What the Aerials explain is not shown twice.
        purgeable = MAX(0, purgeable - aerialBytes);
    }
    if (purgeable >= GB) {
        CCInsight *i = snapshotCount
            ? Make(@"snapshots", @"clock.arrow.circlepath", purgeable, CCInsightActionCopyCommand,
                   @"tmutil thinlocalsnapshots / 999999999999 4")
            : Make(@"purgeable", @"icloud", purgeable, CCInsightActionOpenURL,
                   @"x-apple.systempreferences:com.apple.settings.Storage");
        i.extra = @[ CCFormatCount((long long)snapshotCount) ];
        [found addObject:i];
    }

    // Chrome's on-device AI (Gemini Nano): about 4 GB that Chrome downloads by itself and downloads again when deleted,
    // unless its GenAILocalFoundationalModelSettings policy says not to.
    long long chromeModel = FolderSize([self chromeModelFolder], NULL);
    if (chromeModel >= GB / 2) [found addObject:Make(@"chromeai", @"sparkles", chromeModel, CCInsightActionRemoveChromeAI, nil)];

    // The sleep image is the macOS hiberfil.sys; swap files are its page file.
    // Since Catalina they live on the VM volume; older systems kept them in /private/var/vm.
    struct stat st;
    long long sleep = 0;
    for (NSString *path in @[ @"/System/Volumes/VM/sleepimage", @"/private/var/vm/sleepimage" ])
        if (lstat(path.fileSystemRepresentation, &st) == 0) sleep = MAX(sleep, (long long)st.st_size);
    if (sleep >= GB / 2)
        [found addObject:Make(@"sleepimage", @"moon.zzz", sleep, CCInsightActionCopyCommand, @"sudo pmset -a hibernatemode 0")];

    long long swap = MAX(GlobSize("/System/Volumes/VM/swapfile*"), GlobSize("/private/var/vm/swapfile*"));
    if (swap >= GB)
        [found addObject:Make(@"swap", @"memorychip", swap, CCInsightActionOpenURL,
                              @"file:///System/Applications/Utilities/Activity%20Monitor.app")];

    NSString *devices = [home stringByAppendingPathComponent:@"Library/Developer/CoreSimulator/Devices"];
    long long simulators = FolderSize(devices, NULL);
    if (simulators >= GB)
        [found addObject:Make(@"simulators", @"ipad.and.iphone", simulators, CCInsightActionCopyCommand, @"xcrun simctl delete unavailable")];

    // macOS keeps the models while Apple Intelligence is on; turning it off in Settings is the one public way to have
    // macOS remove them (on macOS 15 and 26 there is no other).
    long long intelligence = AppleIntelligenceBytes(@"/System/Library/AssetsV2/persisted/AutoAssetDescriptors");
    if (intelligence >= GB / 2)
        [found addObject:Make(@"appleintelligence", @"sparkles", intelligence, CCInsightActionOpenURL,
                              @"x-apple.systempreferences:com.apple.Siri-Settings.extension")];

    if (!trashTargetEnabled) {
        BOOL denied = NO;
        long long trash = FolderSize([home stringByAppendingPathComponent:@".Trash"], &denied);
        if (!denied && trash > 0)
            [found addObject:Make(@"trash", @"trash", trash, CCInsightActionNone, nil)];
    }

    [found sortUsingDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"bytes" ascending:NO] ]];
    return found;
}

@end
