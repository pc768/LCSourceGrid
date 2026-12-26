//
//  LCSourceGrid.m
//  LCSourceGrid - LiveContainer Sources UI Enhancer (iOS 15+, arm64)
//
//  Features:
//  - Removes LiveContainer's "too many apps in repo" truncation limit via UIKit UICollectionView
//  - Mode A (Flat): Top source pills ("All" + each repo) -> full IPA grid/cards
//  - Mode B (Two-Level): Styled Source cards/grid -> tap into repo -> full IPA grid/cards
//  - Switchable IPA layout: 3-col Grid / 4-col Grid / App Store-style List Cards
//  - Search, Sort (Default / Latest / A-Z), App Detail + Version Picker Sheet
//  - Native LiveContainer installation via livecontainer://install?url=...
//  - Floating toggle button on Sources tab (coexists cleanly with LCGridLayout on Apps tab)
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <limits.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <zlib.h>

@interface NSUserDefaults (LCSGLiveContainer)
+ (NSString *)lcGuestAppId;
+ (BOOL)isSideStore;
@end

#pragma mark - Constants & Keys

static NSString *const kLCSGEnabledKey       = @"LCSourceGrid.enabled";
static NSString *const kLCSGNavModeKey       = @"LCSourceGrid.navMode";      // 0 = Mode A (Flat), 1 = Mode B (Two-Level)
static NSString *const kLCSGLayoutModeKey    = @"LCSourceGrid.layoutMode";   // 0 = 3-col Grid, 1 = 4-col Grid, 2 = Card List
static NSString *const kLCSGSortModeKey      = @"LCSourceGrid.sortMode";     // 0 = Default, 1 = Date Desc, 2 = Name A-Z
static NSString *const kLCSGCustomSourcesKey = @"LCSourceGrid.customSources";
static NSString *const kLCSGPendingInstallKey = @"LCSourceGrid.pendingInstallURLs";
static NSString *const kLCSGHiddenExportAppsKey = @"LCSourceGrid.hiddenExportApps";
static NSString *const kLCSGLocalFolderBookmarkKey = @"LCSourceGrid.localFolderBookmark";

static NSString *LCSGPendingInstallQueuePath(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *directory = [documents stringByAppendingPathComponent:@"LCSourceGrid/ExportedIPAs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    return [directory stringByAppendingPathComponent:@"pending-install.plist"];
}

static NSArray<NSString *> *LCSGPendingInstallPaths(void) {
    NSArray<NSString *> *filePaths = [NSArray arrayWithContentsOfFile:LCSGPendingInstallQueuePath()];
    if (filePaths) return filePaths;
    return [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGPendingInstallKey] ?: @[];
}

static void LCSGSetPendingInstallPaths(NSArray<NSString *> *paths) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [paths writeToFile:LCSGPendingInstallQueuePath() atomically:YES];
    if (paths.count == 0) {
        [defaults removeObjectForKey:kLCSGPendingInstallKey];
    } else {
        [defaults setObject:paths forKey:kLCSGPendingInstallKey];
    }
    [defaults synchronize];
}
static NSString *const kLCSGLogFileName      = @"LCSourceGrid.log";
static NSString *const kLCSGUpdateSnapshotFileName = @"update-snapshots.json";

typedef NS_ENUM(NSInteger, LCSGAppBadge) {
    LCSGAppBadgeNone = 0,
    LCSGAppBadgeUpdated = 1,
    LCSGAppBadgeNew = 2
};

typedef NS_ENUM(NSInteger, LCSGInstallStatus) {
    LCSGInstallStatusNone = 0,
    LCSGInstallStatusUpToDate = 1,
    LCSGInstallStatusOutdated = 2,
    LCSGInstallStatusUnknown = 3
};

typedef NS_ENUM(NSInteger, LCSGNavMode) {
    LCSGNavModeFlat = 0,      // 方案 A：顶部胶囊切换源，直接看全部 IPA
    LCSGNavModeTwoLevel = 1   // 方案 B：两级结构（源卡片列表 -> 点进看全部 IPA）
};

typedef NS_ENUM(NSInteger, LCSGLayoutMode) {
    LCSGLayoutModeGrid3 = 0,  // 3 列网格
    LCSGLayoutModeGrid4 = 1,  // 4 列网格
    LCSGLayoutModeCards = 2   // 精致横排卡片
};

typedef NS_ENUM(NSInteger, LCSGSortMode) {
    LCSGSortModeDefault = 0,
    LCSGSortModeDateDesc = 1,
    LCSGSortModeNameAsc = 2
};

#pragma mark - Safe JSON & Color Helpers

static NSString *LCSGString(id obj) {
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
    return nil;
}

static NSArray *LCSGArray(id obj) {
    return [obj isKindOfClass:[NSArray class]] ? (NSArray *)obj : nil;
}

static NSDictionary *LCSGDict(id obj) {
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static long long LCSGInt64(id obj) {
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj longLongValue];
    if ([obj isKindOfClass:[NSString class]]) return [(NSString *)obj longLongValue];
    return 0;
}

static UIColor *LCSGColorFromHex(NSString *hexString) {
    if (!hexString || hexString.length == 0) return nil;
    NSString *clean = [[hexString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                       stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (clean.length == 6) {
        unsigned int rgb = 0;
        if ([[NSScanner scannerWithString:clean] scanHexInt:&rgb]) {
            return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                   green:((rgb >> 8) & 0xFF) / 255.0
                                    blue:(rgb & 0xFF) / 255.0
                                   alpha:1.0];
        }
    }
    return nil;
}

static NSString *LCSGFormatByteSize(long long bytes) {
    if (bytes <= 0) return @"";
    double mb = (double)bytes / (1024.0 * 1024.0);
    if (mb >= 1024.0) {
        return [NSString stringWithFormat:@"%.2f GB", mb / 1024.0];
    } else if (mb >= 1.0) {
        return [NSString stringWithFormat:@"%.1f MB", mb];
    } else {
        return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
    }
}

static NSArray<NSNumber *> *LCSGVersionComponents(NSString *version) {
    if (![version isKindOfClass:[NSString class]] || version.length == 0) return nil;
    NSString *value = [[version stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    if ([value hasPrefix:@"v"]) value = [value substringFromIndex:1];
    NSArray<NSString *> *parts = [value componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@".-_"]];
    NSMutableArray<NSNumber *> *components = [NSMutableArray array];
    for (NSString *part in parts) {
        if (part.length == 0) continue;
        long long number = 0;
        NSScanner *scanner = [NSScanner scannerWithString:part];
        if (![scanner scanLongLong:&number] || !scanner.isAtEnd) return nil;
        [components addObject:@(number)];
    }
    return components.count > 0 ? components : nil;
}

static NSComparisonResult LCSGCompareVersionStrings(NSString *installed, NSString *source) {
    NSArray<NSNumber *> *installedComponents = LCSGVersionComponents(installed);
    NSArray<NSNumber *> *sourceComponents = LCSGVersionComponents(source);
    if (!installedComponents || !sourceComponents) return NSOrderedSame;
    NSUInteger maxCount = MAX(installedComponents.count, sourceComponents.count);
    for (NSUInteger i = 0; i < maxCount; i++) {
        long long installedValue = i < installedComponents.count ? installedComponents[i].longLongValue : 0;
        long long sourceValue = i < sourceComponents.count ? sourceComponents[i].longLongValue : 0;
        if (sourceValue > installedValue) return NSOrderedDescending;
        if (sourceValue < installedValue) return NSOrderedAscending;
    }
    return NSOrderedSame;
}

static NSString *LCSGNormalizeURL(NSString *urlStr) {
    if (!urlStr) return nil;
    NSString *trimmed = [urlStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length < 8) return nil;
    if (![trimmed hasPrefix:@"http://"] && ![trimmed hasPrefix:@"https://"]) return nil;
    return trimmed;
}

static NSURL *LCSGResolvedURL(NSString *urlString, NSString *baseString) {
    if (!urlString) return nil;
    NSString *trimmed = [urlString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return nil;

    NSURL *base = baseString.length > 0 ? [NSURL URLWithString:baseString] : nil;
    NSURL *url = [NSURL URLWithString:trimmed relativeToURL:base];
    if (url) return url.absoluteURL;

    NSString *encoded = [trimmed stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    return [NSURL URLWithString:encoded relativeToURL:base].absoluteURL;
}

static NSString *LCSGHashString(NSString *str) {
    NSUInteger h = 5381;
    const char *cstr = [str UTF8String];
    if (!cstr) return @"0";
    while (*cstr) {
        h = ((h << 5) + h) + (unsigned char)(*cstr++);
    }
    return [NSString stringWithFormat:@"%016lx", (unsigned long)h];
}

#pragma mark - Logger

static void LCSGLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[LCSourceGrid] %@", msg);

    static dispatch_queue_t logQueue;
    static NSString *logPath;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQueue = dispatch_queue_create("com.lcsourcegrid.log", DISPATCH_QUEUE_SERIAL);
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
        NSString *logsDir = [paths.firstObject stringByAppendingPathComponent:@"Logs"];
        [[NSFileManager defaultManager] createDirectoryAtPath:logsDir withIntermediateDirectories:YES attributes:nil error:nil];
        logPath = [logsDir stringByAppendingPathComponent:kLCSGLogFileName];
    });

    dispatch_async(logQueue, ^{
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if ([[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } else {
            [data writeToFile:logPath atomically:YES];
        }
    });
}

#pragma mark - Data Models

@interface LCSGAppVersion : NSObject
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *date;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, assign) long long size;
@end

@implementation LCSGAppVersion
@end

@interface LCSGAppItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *developerName;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *tintColorHex;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *versionDate;
@property (nonatomic, copy) NSString *versionDescription;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, assign) long long size;
@property (nonatomic, copy) NSString *sourceName;
@property (nonatomic, copy) NSString *sourceURL;
@property (nonatomic, strong) NSArray<LCSGAppVersion *> *versions;
@property (nonatomic, copy) NSString *badge; // nil / updated / new
@property (nonatomic, copy) NSString *installedVersion;
@property (nonatomic, assign) LCSGInstallStatus installStatus;
@property (nonatomic, assign) BOOL isLocal;
@end

@implementation LCSGAppItem
@end

// Same bundleID across sources: keep only the highest version.
static NSArray<LCSGAppItem *> *LCSGDedupedApps(NSArray<LCSGAppItem *> *apps) {
    NSMutableDictionary<NSString *, LCSGAppItem *> *unique = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (LCSGAppItem *app in apps) {
        NSString *key = app.bundleIdentifier.length > 0
            ? app.bundleIdentifier.lowercaseString
            : [NSString stringWithFormat:@"%@|%@", app.name.lowercaseString ?: @"", app.downloadURL ?: @""];
        LCSGAppItem *existing = unique[key];
        if (!existing) {
            unique[key] = app;
            [order addObject:key];
            continue;
        }
        // Descending means app.version > existing.version.
        if (LCSGCompareVersionStrings(existing.version, app.version) == NSOrderedDescending) {
            unique[key] = app;
        }
    }
    NSMutableArray<LCSGAppItem *> *result = [NSMutableArray arrayWithCapacity:order.count];
    for (NSString *key in order) [result addObject:unique[key]];
    return result;
}

static NSString *LCSGInstallStatusText(LCSGAppItem *app) {
    switch (app.installStatus) {
        case LCSGInstallStatusUpToDate:
            return @"已安装·最新";
        case LCSGInstallStatusOutdated:
            return app.version.length > 0 ? [NSString stringWithFormat:@"已安装·可更新 v%@", app.version] : @"已安装·可更新";
        case LCSGInstallStatusUnknown:
            return @"已安装·版本未知";
        case LCSGInstallStatusNone:
        default:
            return nil;
    }
}

static NSString *LCSGVersionCompareText(LCSGAppItem *app) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (app.installedVersion.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"已安装 v%@", app.installedVersion]];
    }
    if (app.installStatus == LCSGInstallStatusUpToDate) {
        [parts addObject:@"已是最新"];
    } else if (app.version.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"可更新 v%@", app.version]];
    }
    return parts.count > 0 ? [parts componentsJoinedByString:@" · "] : @"";
}

@interface LCSGSourceRepo : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *tintColorHex;
@property (nonatomic, strong) NSArray<LCSGAppItem *> *apps;
@property (nonatomic, assign) BOOL isLoading;
@property (nonatomic, copy) NSString *errorMessage;
@property (nonatomic, assign) NSInteger updatedCount;
@property (nonatomic, assign) NSInteger newCount;
@property (nonatomic, readonly) NSInteger pendingCount;
@end

@implementation LCSGSourceRepo
- (NSInteger)pendingCount {
    NSInteger count = 0;
    for (LCSGAppItem *app in self.apps) {
        if (app.installStatus == LCSGInstallStatusOutdated) count += 1;
    }
    return count;
}
@end

#pragma mark - Local IPA ZIP Helpers

static NSData *LCSGInflateZIPEntry(NSData *compressed, NSUInteger expectedSize) {
    if (compressed.length == 0 || compressed.length > (NSUInteger)UINT_MAX) return nil;
    z_stream stream = {0};
    if (inflateInit2(&stream, -15) != Z_OK) return nil;

    NSUInteger capacity = expectedSize > 0 ? expectedSize : 64 * 1024;
    if (capacity > 256ULL * 1024 * 1024) capacity = 256ULL * 1024 * 1024;
    NSMutableData *output = [NSMutableData dataWithCapacity:capacity];
    if (!compressed.bytes) { inflateEnd(&stream); return nil; }
    stream.next_in = (Bytef *)compressed.bytes;
    stream.avail_in = (uInt)compressed.length;

    uint8_t buffer[64 * 1024];
    int result = Z_OK;
    while (result == Z_OK) {
        stream.next_out = buffer;
        stream.avail_out = (uInt)sizeof(buffer);
        result = inflate(&stream, Z_NO_FLUSH);
        NSUInteger produced = sizeof(buffer) - stream.avail_out;
        if (produced > 0) [output appendBytes:buffer length:produced];
    }
    inflateEnd(&stream);
    return (result == Z_STREAM_END || output.length > 0) ? output : nil;
}

static NSDictionary<NSString *, NSDictionary *> *LCSGZIPEntries(NSData *ipaData) {
    if (!ipaData || ipaData.length < 22) return nil;

    const uint8_t *bytes = ipaData.bytes;
    if (!bytes) return nil;
    NSUInteger totalLength = ipaData.length;
    NSUInteger minimumOffset = totalLength > 65557 ? totalLength - 65557 : 0;
    NSInteger eocdOffset = -1;
    for (NSInteger i = (NSInteger)totalLength - 22; i >= (NSInteger)minimumOffset; i--) {
        uint32_t signature = 0;
        memcpy(&signature, bytes + i, sizeof(signature));
        if (signature == 0x06054b50) {
            eocdOffset = i;
            break;
        }
    }
    if (eocdOffset < 0) return nil;

    uint16_t totalEntries = 0;
    uint32_t centralSize = 0;
    uint32_t centralOffset = 0;
    memcpy(&totalEntries, bytes + eocdOffset + 10, sizeof(totalEntries));
    memcpy(&centralSize, bytes + eocdOffset + 12, sizeof(centralSize));
    memcpy(&centralOffset, bytes + eocdOffset + 16, sizeof(centralOffset));
    if (centralOffset + centralSize > totalLength) return nil;

    NSMutableDictionary<NSString *, NSDictionary *> *entries = [NSMutableDictionary dictionary];
    NSUInteger offset = centralOffset;
    for (uint16_t index = 0; index < totalEntries; index++) {
        if (offset + 46 > totalLength) break;

        uint32_t signature = 0;
        memcpy(&signature, bytes + offset, sizeof(signature));
        if (signature != 0x02014b50) break;

        uint16_t method = 0;
        uint16_t nameLength = 0;
        uint16_t extraLength = 0;
        uint16_t commentLength = 0;
        uint32_t localOffset = 0;
        uint32_t compressedSize = 0;
        uint32_t uncompressedSize = 0;
        memcpy(&method, bytes + offset + 10, sizeof(method));
        memcpy(&compressedSize, bytes + offset + 20, sizeof(compressedSize));
        memcpy(&uncompressedSize, bytes + offset + 24, sizeof(uncompressedSize));
        memcpy(&nameLength, bytes + offset + 28, sizeof(nameLength));
        memcpy(&extraLength, bytes + offset + 30, sizeof(extraLength));
        memcpy(&commentLength, bytes + offset + 32, sizeof(commentLength));
        memcpy(&localOffset, bytes + offset + 42, sizeof(localOffset));

        NSUInteger nameStart = offset + 46;
        NSUInteger centralEnd = nameStart + nameLength + extraLength + commentLength;
        if (centralEnd > totalLength) break;
        NSString *name = [[NSString alloc] initWithBytes:bytes + nameStart
                                                   length:nameLength
                                                 encoding:NSUTF8StringEncoding];
        if (localOffset > totalLength || localOffset + 30 > totalLength) {
            offset = centralEnd;
            continue;
        }

        uint16_t localNameLength = 0;
        uint16_t localExtraLength = 0;
        memcpy(&localNameLength, bytes + localOffset + 26, sizeof(localNameLength));
        memcpy(&localExtraLength, bytes + localOffset + 28, sizeof(localExtraLength));
        NSUInteger localEnd = localOffset + 30 + localNameLength + localExtraLength;
        if (localEnd > totalLength) {
            offset = centralEnd;
            continue;
        }
        NSUInteger dataStart = localEnd;
        if (name.length > 0 && dataStart + compressedSize <= totalLength) {
            entries[name] = @{
                @"method": @(method),
                @"compressed": @(compressedSize),
                @"uncompressed": @(uncompressedSize),
                @"dataStart": @(dataStart)
            };
        }
        offset = centralEnd;
    }
    return entries.count > 0 ? entries : nil;
}

static NSData *LCSGZIPEntryData(NSData *ipaData, NSString *entryName) {
    if (!ipaData || entryName.length == 0) return nil;
    NSDictionary<NSString *, NSDictionary *> *entries = LCSGZIPEntries(ipaData);
    NSDictionary *entry = entries[entryName];
    if (!entry) return nil;

    NSUInteger dataStart = [entry[@"dataStart"] unsignedIntegerValue];
    uint32_t compressedSize = [entry[@"compressed"] unsignedIntValue];
    uint32_t uncompressedSize = [entry[@"uncompressed"] unsignedIntValue];
    uint16_t method = [entry[@"method"] unsignedShortValue];
    if (dataStart + compressedSize > ipaData.length) return nil;

    NSData *compressed = [ipaData subdataWithRange:NSMakeRange(dataStart, compressedSize)];
    if (method == 0) return compressed;
    if (method == 8) return LCSGInflateZIPEntry(compressed, uncompressedSize);
    return nil;
}

static NSString *LCSGAppDirectoryInZIP(NSData *ipaData) {
    NSDictionary<NSString *, NSDictionary *> *entries = LCSGZIPEntries(ipaData);
    for (NSString *name in entries) {
        if ([name hasPrefix:@"Payload/"]) {
            NSRange appRange = [name rangeOfString:@".app/"];
            if (appRange.location != NSNotFound) {
                return [name substringToIndex:appRange.location + appRange.length];
            }
        }
    }
    return nil;
}

static NSArray<NSString *> *LCSGIconNamesFromInfo(NSDictionary *info) {
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    NSDictionary *icons = LCSGDict(info[@"CFBundleIcons"]);
    NSDictionary *primary = LCSGDict(icons[@"CFBundlePrimaryIcon"]);
    id primaryFiles = primary[@"CFBundleIconFiles"];
    if ([primaryFiles isKindOfClass:[NSArray class]]) {
        for (id file in primaryFiles) {
            NSString *name = LCSGString(file);
            if (name.length > 0) [names addObject:name];
        }
    }
    id legacyFiles = info[@"CFBundleIconFiles"];
    if ([legacyFiles isKindOfClass:[NSArray class]]) {
        for (id file in legacyFiles) {
            NSString *name = LCSGString(file);
            if (name.length > 0) [names addObject:name];
        }
    }
    return [names array];
}

static NSDictionary *LCSGIPAInfoDictionary(NSData *ipaData, NSString *appDirectory) {
    if (appDirectory.length == 0) return nil;
    NSData *plistData = LCSGZIPEntryData(ipaData, [appDirectory stringByAppendingPathComponent:@"Info.plist"]);
    if (plistData.length == 0) return nil;
    NSError *error = nil;
    id plist = [NSPropertyListSerialization propertyListWithData:plistData
                                                         options:NSPropertyListImmutable
                                                          format:nil
                                                           error:&error];
    return LCSGDict(plist);
}

#pragma mark - Image Loader & Cache

@interface LCSGImageLoader : NSObject
+ (instancetype)shared;
- (void)loadImageURL:(NSString *)urlString completion:(void (^)(UIImage * _Nullable image, NSString *urlString))completion;
@end

@implementation LCSGImageLoader {
    NSCache<NSString *, UIImage *> *_memCache;
    NSString *_diskDir;
    NSURLSession *_session;
    NSMutableDictionary<NSString *, NSMutableArray *> *_inflight;
    dispatch_queue_t _syncQueue;
}

+ (instancetype)shared {
    static LCSGImageLoader *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGImageLoader alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _memCache = [[NSCache alloc] init];
        _memCache.countLimit = 400;
        _inflight = [NSMutableDictionary dictionary];
        _syncQueue = dispatch_queue_create("com.lcsourcegrid.imgcache", DISPATCH_QUEUE_SERIAL);

        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _diskDir = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridIcons"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_diskDir withIntermediateDirectories:YES attributes:nil error:nil];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        _session = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (void)loadImageURL:(NSString *)urlString completion:(void (^)(UIImage *, NSString *))completion {
    if (!urlString || urlString.length == 0) {
        if (completion) completion(nil, urlString);
        return;
    }

    UIImage *cached = [_memCache objectForKey:urlString];
    if (cached) {
        if (completion) completion(cached, urlString);
        return;
    }

    NSString *diskPath = [_diskDir stringByAppendingPathComponent:[LCSGHashString(urlString) stringByAppendingPathExtension:@"img"]];

    dispatch_async(_syncQueue, ^{
        if ([[NSFileManager defaultManager] fileExistsAtPath:diskPath]) {
            NSData *data = [NSData dataWithContentsOfFile:diskPath];
            UIImage *img = data ? [UIImage imageWithData:data] : nil;
            if (img) {
                [self->_memCache setObject:img forKey:urlString];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(img, urlString);
                });
                return;
            }
        }

        NSMutableArray *callbacks = self->_inflight[urlString];
        if (callbacks) {
            if (completion) [callbacks addObject:[completion copy]];
            return;
        }
        callbacks = [NSMutableArray array];
        if (completion) [callbacks addObject:[completion copy]];
        self->_inflight[urlString] = callbacks;

        NSURL *url = [NSURL URLWithString:urlString];
        if (!url) {
            NSArray *cbs = [self->_inflight[urlString] copy];
            [self->_inflight removeObjectForKey:urlString];
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(UIImage *, NSString *) in cbs) cb(nil, urlString);
            });
            return;
        }

        if (url.isFileURL) {
            NSData *fileData = [NSData dataWithContentsOfURL:url];
            UIImage *img = fileData.length > 0 ? [UIImage imageWithData:fileData] : nil;
            if (img) [self->_memCache setObject:img forKey:urlString];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(img, urlString);
            });
            return;
        }

        NSURLSessionDataTask *task = [self->_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            UIImage *img = nil;
            if (data.length > 0 && !error) {
                img = [UIImage imageWithData:data];
                if (img) {
                    [self->_memCache setObject:img forKey:urlString];
                    [data writeToFile:diskPath atomically:YES];
                }
            }
            dispatch_async(self->_syncQueue, ^{
                NSArray *cbs = [self->_inflight[urlString] copy];
                [self->_inflight removeObjectForKey:urlString];
                dispatch_async(dispatch_get_main_queue(), ^{
                    for (void (^cb)(UIImage *, NSString *) in cbs) cb(img, urlString);
                });
            });
        }];
        [task resume];
    });
}

@end

#pragma mark - Source Version Update Tracker

static NSString *LCSGUpdateKey(NSString *sourceURL, NSString *bundleID) {
    return [NSString stringWithFormat:@"%@#%@", sourceURL ?: @"", bundleID ?: @""];
}

static BOOL LCSGSnapshotEqual(NSDictionary *a, NSDictionary *b) {
    if (![a isKindOfClass:[NSDictionary class]] || ![b isKindOfClass:[NSDictionary class]]) return NO;
    NSArray *keys = @[@"version", @"date", @"description", @"downloadURL", @"size"];
    for (NSString *key in keys) {
        NSString *av = LCSGString(a[key]) ?: @"";
        NSString *bv = LCSGString(b[key]) ?: @"";
        if (![av isEqualToString:bv]) return NO;
    }
    return YES;
}

@interface LCSGSourceManager : NSObject
@property (nonatomic, strong) NSMutableArray<LCSGSourceRepo *> *repos;
@property (nonatomic, strong) NSMutableArray<NSString *> *diagnosticNotes;
+ (instancetype)shared;
- (NSArray<NSString *> *)discoverAllSourceURLs;
- (void)reloadAllSourcesForceNetwork:(BOOL)forceNetwork onUpdate:(void (^)(void))onUpdate;
- (void)addCustomSourceURL:(NSString *)urlString;
- (void)removeCustomSourceURL:(NSString *)urlString;
- (BOOL)isCustomSourceURL:(NSString *)urlString;
- (void)installAppWithDownloadURL:(NSString *)downloadURL fromVC:(UIViewController *)vc;
- (void)installApp:(LCSGAppItem *)app downloadURL:(NSString *)downloadURL versionString:(NSString *)versionString fromVC:(UIViewController *)vc;
@end

@interface LCSGUpdateTracker : NSObject
+ (instancetype)shared;
- (void)applyDiffsToRepo:(LCSGSourceRepo *)repo;
- (NSArray<LCSGAppItem *> *)pendingAppsFromRepos:(NSArray<LCSGSourceRepo *> *)repos;
- (NSInteger)globalPendingCount;
- (NSInteger)pendingCountForRepo:(LCSGSourceRepo *)repo;
- (void)forgetSourceURL:(NSString *)sourceURL;
- (void)clearAllPending;
@end

@implementation LCSGUpdateTracker {
    dispatch_queue_t _queue;
    NSString *_storePath;
    NSMutableDictionary *_seen;
    NSMutableDictionary *_pending;
}

+ (instancetype)shared {
    static LCSGUpdateTracker *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGUpdateTracker alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.lcsourcegrid.updates", DISPATCH_QUEUE_SERIAL);
        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *dir = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridUpdates"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        _storePath = [dir stringByAppendingPathComponent:kLCSGUpdateSnapshotFileName];
        [self loadStore];
    }
    return self;
}

- (void)loadStore {
    NSData *data = [NSData dataWithContentsOfFile:_storePath];
    _seen = [NSMutableDictionary dictionary];
    _pending = [NSMutableDictionary dictionary];
    if (!data) return;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSDictionary *root = [json isKindOfClass:[NSDictionary class]] ? json : @{};
    if ([root[@"seen"] isKindOfClass:[NSDictionary class]]) _seen = [root[@"seen"] mutableCopy];
    if ([root[@"pending"] isKindOfClass:[NSDictionary class]]) _pending = [root[@"pending"] mutableCopy];
}

- (void)saveStore {
    NSDictionary *root = @{@"seen": _seen ?: @{}, @"pending": _pending ?: @{}};
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    if (data) [data writeToFile:_storePath atomically:YES];
}

- (NSDictionary *)snapshotForApp:(LCSGAppItem *)app {
    return @{
        @"version": app.version ?: @"",
        @"date": app.versionDate ?: @"",
        @"description": app.versionDescription ?: @"",
        @"downloadURL": app.downloadURL ?: @"",
        @"size": [NSString stringWithFormat:@"%lld", app.size]
    };
}

- (void)applyDiffsToRepo:(LCSGSourceRepo *)repo {
    if (!repo) return;
    dispatch_sync(_queue, ^{
        repo.updatedCount = 0;
        repo.newCount = 0;
        NSString *sourceURL = repo.url ?: @"";
        if (sourceURL.length == 0) return;

        BOOL sourceKnown = _seen[sourceURL] != nil;
        NSMutableDictionary *seenSource = [_seen[sourceURL] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableSet *currentBundles = [NSMutableSet set];

    for (LCSGAppItem *app in repo.apps) {
        if (![app.bundleIdentifier isKindOfClass:[NSString class]] || app.bundleIdentifier.length == 0) {
            app.badge = nil;
            continue;
        }
        NSString *bundleID = app.bundleIdentifier;
        NSString *key = LCSGUpdateKey(sourceURL, bundleID);
        [currentBundles addObject:bundleID];

        NSDictionary *prior = [seenSource[bundleID] isKindOfClass:[NSDictionary class]] ? seenSource[bundleID] : nil;
        NSDictionary *current = [self snapshotForApp:app];
        LCSGAppBadge badge = LCSGAppBadgeNone;

        if (!prior) {
            badge = sourceKnown ? LCSGAppBadgeNew : LCSGAppBadgeNone;
        } else if (!LCSGSnapshotEqual(prior, current)) {
            badge = LCSGAppBadgeUpdated;
        } else {
            [_pending removeObjectForKey:key];
        }

        if (badge != LCSGAppBadgeNone) {
            _pending[key] = @{
                @"badge": badge == LCSGAppBadgeNew ? @"new" : @"updated",
                @"previousVersion": prior[@"version"] ?: @"",
                @"currentVersion": current[@"version"] ?: @""
            };
            if (badge == LCSGAppBadgeNew) repo.newCount += 1;
            else repo.updatedCount += 1;
            app.badge = badge == LCSGAppBadgeNew ? @"new" : @"updated";
        } else {
            app.badge = nil;
        }
        seenSource[bundleID] = current;
    }

    for (NSString *bundleID in [seenSource allKeys]) {
        if (![currentBundles containsObject:bundleID]) [seenSource removeObjectForKey:bundleID];
    }
    _seen[sourceURL] = seenSource;
    [self saveStore];
    });
}

- (NSArray<LCSGAppItem *> *)pendingAppsFromRepos:(NSArray<LCSGSourceRepo *> *)repos {
    NSMutableArray<LCSGAppItem *> *outdated = [NSMutableArray array];
    for (LCSGSourceRepo *repo in repos) {
        for (LCSGAppItem *app in repo.apps) {
            if (app.installStatus == LCSGInstallStatusOutdated) [outdated addObject:app];
        }
    }
    return LCSGDedupedApps(outdated);
}

- (NSInteger)pendingCountForRepo:(LCSGSourceRepo *)repo {
    NSInteger count = 0;
    for (LCSGAppItem *app in repo.apps) {
        if (app.installStatus == LCSGInstallStatusOutdated) count += 1;
    }
    return count;
}

- (NSInteger)globalPendingCount {
    // Deduped, matching the update list and title count.
    return (NSInteger)[self pendingAppsFromRepos:[LCSGSourceManager shared].repos].count;
}

- (void)forgetSourceURL:(NSString *)sourceURL {
    if (!sourceURL.length) return;
    dispatch_sync(_queue, ^{
        [_seen removeObjectForKey:sourceURL];
        NSString *prefix = [sourceURL stringByAppendingString:@"#"];
        for (NSString *key in [_pending allKeys]) {
            if ([key hasPrefix:prefix]) [_pending removeObjectForKey:key];
        }
        [self saveStore];
    });
}

- (void)clearAllPending {
    dispatch_sync(_queue, ^{
        [_pending removeAllObjects];
        [self saveStore];
    });
    for (LCSGSourceRepo *repo in [LCSGSourceManager shared].repos) {
        repo.updatedCount = 0;
        repo.newCount = 0;
        for (LCSGAppItem *app in repo.apps) app.badge = nil;
    }
}

@end

@interface LCSGInstalledAppRegistry : NSObject
+ (instancetype)shared;
- (NSDictionary<NSString *, NSString *> *)installedVersions;
- (void)reload;
@end

@implementation LCSGInstalledAppRegistry {
    NSMutableDictionary<NSString *, NSString *> *_versions;
}

+ (instancetype)shared {
    static LCSGInstalledAppRegistry *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGInstalledAppRegistry alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _versions = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSDictionary<NSString *, NSString *> *)installedVersions {
    @synchronized(self) {
        return [_versions copy];
    }
}

- (void)reload {
    @synchronized(self) {
        [_versions removeAllObjects];
        // Shared apps live in <AppGroup>/LiveContainer/Applications; scan
        // them first so private Documents/Applications wins on duplicates.
        NSMutableArray<NSString *> *groupPaths = [NSMutableArray array];
        SEL groupSel = NSSelectorFromString(@"lcAppGroupPath");
        if ([NSUserDefaults respondsToSelector:groupSel]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(NSUserDefaults.class, groupSel);
            NSString *p = [v isKindOfClass:NSString.class] ? v : nil;
            if (p.length) [groupPaths addObject:p];
        }
        Class sharedUtils = NSClassFromString(@"LCSharedUtils");
        SEL pathSel = NSSelectorFromString(@"appGroupPath");
        if ([sharedUtils respondsToSelector:pathSel]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(sharedUtils, pathSel);
            NSString *p = [v isKindOfClass:NSURL.class] ? [(NSURL *)v path]
                        : ([v isKindOfClass:NSString.class] ? v : nil);
            if (p.length && ![groupPaths containsObject:p]) [groupPaths addObject:p];
        }
        for (NSString *gid in @[@"group.com.kdt.livecontainer.shared",
                                @"group.com.SideStore.SideStore"]) {
            NSURL *url = [[NSFileManager defaultManager]
                containerURLForSecurityApplicationGroupIdentifier:gid];
            if (url.path.length && ![groupPaths containsObject:url.path])
                [groupPaths addObject:url.path];
        }
        for (NSString *groupPath in groupPaths) {
            [self addAppsInDirectory:
                [groupPath stringByAppendingPathComponent:@"LiveContainer/Applications"]];
        }
        NSArray<NSString *> *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *appsDirectory = [documents.firstObject stringByAppendingPathComponent:@"Applications"];
        [self addAppsInDirectory:appsDirectory];
    }
}

- (void)addAppsInDirectory:(NSString *)rootPath {
    if (rootPath.length == 0) return;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSError *error = nil;
    NSArray<NSString *> *topLevelItems = [fileManager contentsOfDirectoryAtPath:rootPath error:&error];
    if (error || topLevelItems.count == 0) return;

    for (NSString *folderName in topLevelItems) {
      @autoreleasepool {
        NSString *folderPath = [rootPath stringByAppendingPathComponent:folderName];
        BOOL isDirectory = NO;
        if (![fileManager fileExistsAtPath:folderPath isDirectory:&isDirectory] || !isDirectory) continue;

        NSString *appPath = folderPath;
        if (![folderName hasSuffix:@".app"]) {
            NSArray<NSString *> *innerItems = [fileManager contentsOfDirectoryAtPath:folderPath error:nil];
            for (NSString *innerName in innerItems ?: @[]) {
                if ([innerName hasSuffix:@".app"]) {
                    appPath = [folderPath stringByAppendingPathComponent:innerName];
                    break;
                }
            }
        }

        NSString *infoPlistPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
        NSDictionary *infoDictionary = [NSDictionary dictionaryWithContentsOfFile:infoPlistPath];
        NSString *bundleID = LCSGString(infoDictionary[@"CFBundleIdentifier"]);
        NSString *installedVersion = LCSGString(infoDictionary[@"CFBundleShortVersionString"]) ?: LCSGString(infoDictionary[@"CFBundleVersion"]);
        if (bundleID.length > 0 && installedVersion.length > 0) {
            _versions[bundleID] = installedVersion;
        }
      }
    }
}

@end

#pragma mark - Local IPA Manager

@interface LCSGLocalIPAManager : NSObject <UIDocumentPickerDelegate>
@property (nonatomic, strong, readonly) NSArray<LCSGAppItem *> *apps;
@property (nonatomic, copy, readonly) NSString *errorMessage;
@property (nonatomic, strong, readonly, nullable) NSURL *folderURL;
+ (instancetype)shared;
- (BOOL)hasFolder;
- (void)requestFolderFromViewController:(UIViewController *)viewController;
- (void)rescanWithCompletion:(nullable void (^)(void))completion;
- (NSArray<LCSGAppItem *> *)installableApps;
- (void)installApps:(NSArray<LCSGAppItem *> *)apps fromViewController:(nullable UIViewController *)viewController;
@end

@interface LCSGLocalIPAManager ()
@property (nonatomic, strong) NSArray<LCSGAppItem *> *apps;
@property (nonatomic, copy) NSString *errorMessage;
@property (nonatomic, strong, nullable) NSURL *folderURL;
@property (nonatomic, strong) UIDocumentPickerViewController *folderPicker;
@property (nonatomic, strong) dispatch_queue_t scanQueue;
@property (nonatomic, strong) NSString *iconCacheDirectory;
@property (nonatomic, copy) void (^onScanned)(void);
@end

@implementation LCSGLocalIPAManager

+ (instancetype)shared {
    static LCSGLocalIPAManager *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[LCSGLocalIPAManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _apps = @[];
        _scanQueue = dispatch_queue_create("com.lcsourcegrid.localipa", DISPATCH_QUEUE_SERIAL);
        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _iconCacheDirectory = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridLocalIcons"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_iconCacheDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return self;
}

- (BOOL)hasFolder {
    if (self.folderURL) return YES;
    NSString *base64 = [[NSUserDefaults standardUserDefaults] stringForKey:kLCSGLocalFolderBookmarkKey];
    return base64.length > 0;
}

- (BOOL)resolveFolderURLWithError:(NSError **)error {
    if (self.folderURL) return YES;

    NSString *base64 = [[NSUserDefaults standardUserDefaults] stringForKey:kLCSGLocalFolderBookmarkKey];
    NSData *bookmarkData = base64 ? [[NSData alloc] initWithBase64EncodedString:base64 options:0] : nil;
    if (bookmarkData.length == 0) {
        // No bookmark (e.g. after reinstall): fall back to Documents.
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (docs.length) {
            self.folderURL = [NSURL fileURLWithPath:docs];
            return YES;
        }
        self.errorMessage = @"请先选择存放本机 IPA 的文件夹";
        return NO;
    }

    BOOL stale = NO;
    NSURL *url = [NSURL URLByResolvingBookmarkData:bookmarkData
                                           options:0
                                     relativeToURL:nil
                               bookmarkDataIsStale:&stale
                                             error:error];
    if (!url) {
        self.errorMessage = @"文件夹书签已失效，请重新选择文件夹";
        return NO;
    }

    [url startAccessingSecurityScopedResource];
    self.folderURL = url;
    return YES;
}

- (void)saveBookmarkForURL:(NSURL *)url {
    NSError *error = nil;
    NSData *bookmarkData = [url bookmarkDataWithOptions:0
                          includingResourceValuesForKeys:nil
                                           relativeToURL:nil
                                                   error:&error];
    if (bookmarkData) {
        NSString *base64 = [bookmarkData base64EncodedStringWithOptions:0];
        [[NSUserDefaults standardUserDefaults] setObject:base64 forKey:kLCSGLocalFolderBookmarkKey];
    }
}

- (void)requestFolderFromViewController:(UIViewController *)viewController {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    self.folderPicker = picker;
    if (viewController) {
        [viewController presentViewController:picker animated:YES completion:nil];
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    self.folderPicker = nil;
    NSURL *url = urls.firstObject;
    if (!url) return;

    [url startAccessingSecurityScopedResource];
    self.folderURL = url;
    [self saveBookmarkForURL:url];
    self.errorMessage = nil;
    [self rescanWithCompletion:nil];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.folderPicker = nil;
}

- (void)rescanWithCompletion:(void (^)(void))completion {
    dispatch_async(self.scanQueue, ^{
        NSError *resolveError = nil;
        BOOL folderOK = NO;
        NSMutableArray<LCSGAppItem *> *items = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        NSUInteger ipaFileCount = 0;
        NSUInteger parseFailureCount = 0;
        __block NSError *folderError = nil;
        NSString *message = nil;

        @try {
            folderOK = [self resolveFolderURLWithError:&resolveError];

            if (!folderOK) {
                message = self.errorMessage.length > 0 ? self.errorMessage : @"无法访问本机 IPA 文件夹";
            } else {
                NSDirectoryEnumerator *enumerator = [[NSFileManager defaultManager] enumeratorAtURL:self.folderURL
                                                              includingPropertiesForKeys:@[NSURLFileSizeKey]
                                                                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                            errorHandler:^BOOL(NSURL *url, NSError *error) {
                                                                                folderError = error;
                                                                                return YES;
                                                                            }];
                NSURL *fileURL = nil;
                while ((fileURL = [enumerator nextObject])) {
                    @autoreleasepool {
                    if (![fileURL.pathExtension.lowercaseString isEqualToString:@"ipa"]) continue;
                    ipaFileCount++;
                    LCSGAppItem *item = [self appItemForIPAURL:fileURL];
                    if (!item) {
                        parseFailureCount++;
                        continue;
                    }
                    NSString *identity = item.bundleIdentifier.length > 0 ? item.bundleIdentifier : item.name;
                    NSString *key = [NSString stringWithFormat:@"%@|%@", identity, item.version ?: @""];
                    if ([seen containsObject:key]) continue;
                    [seen addObject:key];
                    [items addObject:item];
                    }
                }
            }

            if (items.count == 0) {
                if (ipaFileCount == 0) {
                    message = folderError.localizedDescription.length > 0 ? folderError.localizedDescription : @"文件夹中没有找到 IPA 文件";
                } else {
                    message = [NSString stringWithFormat:@"已找到 %lu 个 IPA，其中 %lu 个解析失败", (unsigned long)ipaFileCount, (unsigned long)parseFailureCount];
                }
            }

            [[LCSGInstalledAppRegistry shared] reload];
            NSDictionary<NSString *, NSString *> *installedVersions = [[LCSGInstalledAppRegistry shared] installedVersions];
            for (LCSGAppItem *app in items) {
                [self applyInstalledStatus:app installedVersions:installedVersions];
            }
        } @catch (NSException *exception) {
            NSLog(@"[LCSourceGrid] local IPA scan failed: %@", exception.reason);
            message = @"本机 IPA 扫描遇到异常，已跳过本次扫描";
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.apps = items;
            self.errorMessage = message;
            if (completion) completion();
            if (self.onScanned) self.onScanned();
        });
    });
}

- (nullable LCSGAppItem *)appItemForIPAURL:(NSURL *)ipaURL {
    @try {
        NSData *ipaData = [NSData dataWithContentsOfURL:ipaURL options:NSDataReadingMappedIfSafe error:nil];
        if (ipaData.length == 0) return nil;

        NSString *appDirectory = LCSGAppDirectoryInZIP(ipaData);
        NSDictionary *info = LCSGIPAInfoDictionary(ipaData, appDirectory);
        if (!info) return nil;

        NSString *bundleIdentifier = LCSGString(info[@"CFBundleIdentifier"]);
        NSString *version = LCSGString(info[@"CFBundleShortVersionString"]) ?: LCSGString(info[@"CFBundleVersion"]);
        if (bundleIdentifier.length == 0 || version.length == 0) return nil;

        NSString *name = LCSGString(info[@"CFBundleDisplayName"]) ?: LCSGString(info[@"CFBundleName"]) ?: [ipaURL.lastPathComponent stringByDeletingPathExtension];
        LCSGAppItem *item = [[LCSGAppItem alloc] init];
        item.name = name;
        item.bundleIdentifier = bundleIdentifier;
        item.version = version;
        item.isLocal = YES;
        item.sourceName = @"本机应用";
        item.sourceURL = self.folderURL.absoluteString;
        item.downloadURL = ipaURL.absoluteString;

        NSNumber *fileSize = nil;
        [ipaURL getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];
        item.size = fileSize.longLongValue;

        item.iconURL = [self iconURLForIPAData:ipaData appDirectory:appDirectory info:info ipaURL:ipaURL bundleID:bundleIdentifier version:version];

        LCSGAppVersion *versionItem = [[LCSGAppVersion alloc] init];
        versionItem.version = version;
        versionItem.downloadURL = item.downloadURL;
        versionItem.size = item.size;
        item.versions = @[versionItem];
        return item;
    } @catch (NSException *exception) {
        NSLog(@"[LCSourceGrid] local IPA parse failed: %@", exception.reason);
        return nil;
    }
}

- (nullable NSString *)iconURLForIPAData:(NSData *)ipaData
                            appDirectory:(NSString *)appDirectory
                                    info:(NSDictionary *)info
                                  ipaURL:(NSURL *)ipaURL
                                bundleID:(NSString *)bundleID
                                 version:(NSString *)version {
    if (appDirectory.length == 0) return nil;
    NSArray<NSString *> *iconNames = LCSGIconNamesFromInfo(info);
    for (NSString *rawName in iconNames) {
        NSArray<NSString *> *candidates = @[
            rawName,
            [rawName stringByAppendingPathExtension:@"png"],
            [rawName stringByAppendingString:@"@2x.png"]
        ];
        for (NSString *candidate in candidates) {
            NSData *iconData = LCSGZIPEntryData(ipaData, [appDirectory stringByAppendingPathComponent:candidate]);
            if (iconData.length == 0) continue;

            NSString *cacheKey = [LCSGHashString([NSString stringWithFormat:@"%@|%@|%@|%@", ipaURL.path, bundleID, version, candidate]) stringByAppendingPathExtension:@"png"];
            NSString *cachePath = [self.iconCacheDirectory stringByAppendingPathComponent:cacheKey];
            if ([iconData writeToFile:cachePath atomically:YES]) {
                return [NSURL fileURLWithPath:cachePath].absoluteString;
            }
        }
    }
    return nil;
}

- (void)applyInstalledStatus:(LCSGAppItem *)app installedVersions:(NSDictionary<NSString *, NSString *> *)installedVersions {
    NSString *installedVersion = app.bundleIdentifier.length > 0 ? installedVersions[app.bundleIdentifier] : nil;
    if (installedVersion.length == 0) {
        app.installedVersion = nil;
        app.installStatus = LCSGInstallStatusNone;
        app.badge = nil;
        return;
    }

    app.installedVersion = installedVersion;
    NSArray<NSNumber *> *installedComponents = LCSGVersionComponents(installedVersion);
    NSArray<NSNumber *> *sourceComponents = LCSGVersionComponents(app.version);
    if (!installedComponents || !sourceComponents) {
        app.installStatus = LCSGInstallStatusUnknown;
        app.badge = nil;
        return;
    }

    NSComparisonResult comparison = LCSGCompareVersionStrings(installedVersion, app.version);
    app.installStatus = comparison == NSOrderedDescending ? LCSGInstallStatusOutdated : LCSGInstallStatusUpToDate;
    app.badge = app.installStatus == LCSGInstallStatusOutdated ? @"updated" : nil;
}

- (NSArray<LCSGAppItem *> *)installableApps {
    NSMutableArray<LCSGAppItem *> *result = [NSMutableArray array];
    for (LCSGAppItem *app in self.apps) {
        if (app.installStatus != LCSGInstallStatusUpToDate) [result addObject:app];
    }
    return result;
}

- (void)installApps:(NSArray<LCSGAppItem *> *)apps fromViewController:(UIViewController *)viewController {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSFileManager *fileManager = [NSFileManager defaultManager];

    for (LCSGAppItem *app in apps) {
        if (!app.isLocal) continue;
        NSURL *fileURL = [NSURL URLWithString:app.downloadURL];
        if (!fileURL.isFileURL || ![fileManager fileExistsAtPath:fileURL.path]) continue;
        if ([seen containsObject:fileURL.path]) continue;
        [seen addObject:fileURL.path];
        [paths addObject:fileURL.path];
    }

    if (paths.count == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"暂无待安装 IPA"
                                                                       message:@"当前没有可批量安装的本机 IPA。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        if (viewController) [viewController presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"批量安装本机 IPA"
                                                                   message:[NSString stringWithFormat:@"将按顺序安装 %lu 个 IPA。", (unsigned long)paths.count]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"继续" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        LCSGSetPendingInstallPaths(paths);
        NSURL *firstFileURL = [NSURL fileURLWithPath:paths.firstObject];
        [self openInstallFileURL:firstFileURL];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
    if (viewController) [viewController presentViewController:alert animated:YES completion:nil];
}

- (void)openInstallFileURL:(NSURL *)fileURL {
    NSURLComponents *components = [NSURLComponents componentsWithString:@"livecontainer://install"];
    components.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:fileURL.absoluteString]];
    if (components.URL) {
        [[UIApplication sharedApplication] openURL:components.URL options:@{} completionHandler:nil];
    }
}

@end

#pragma mark - IPA Exporter

typedef NS_ENUM(NSInteger, LCSGExportState) {
    LCSGExportStateNone = 0,
    LCSGExportStateDownloading = 1,
    LCSGExportStateReady = 2,
    LCSGExportStateFailed = 3
};

static NSString *LCSGSanitizeFileName(NSString *name) {
    NSString *clean = name ?: @"";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    clean = [[clean componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"-"];
    clean = [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return clean.length > 0 ? clean : @"LCSourceGrid";
}

@interface LCSGExporter : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) void (^progressHandler)(double progress, long long bytesWritten, long long expectedBytes);
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *state;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSURLSessionDownloadTask *> *tasks;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *taskIDByKey;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSDictionary *> *metaByTaskID;
+ (instancetype)shared;
- (NSURL *)exportDirectoryURL;
- (LCSGExportState)stateForApp:(LCSGAppItem *)app;
- (NSURL *)fileURLForApp:(LCSGAppItem *)app;
- (NSURL *)savedFileURLForApp:(LCSGAppItem *)app;
- (void)deleteSavedFileForApp:(LCSGAppItem *)app;
- (void)removePendingInstallEntriesForFileURLs:(NSArray<NSURL *> *)fileURLs;
- (NSString *)detailTextForApp:(LCSGAppItem *)app;
- (NSString *)errorForApp:(LCSGAppItem *)app;
- (double)progressForApp:(LCSGAppItem *)app;
- (void)downloadApp:(LCSGAppItem *)app completion:(void (^)(void))completion;
- (void)downloadApp:(LCSGAppItem *)app progress:(void (^)(double progress, long long bytesWritten, long long expectedBytes))progress completion:(void (^)(void))completion;
- (void)cancelDownloadApp:(LCSGAppItem *)app;
- (void)restoreReadyStateForApps:(NSArray<LCSGAppItem *> *)apps;
- (NSArray<LCSGAppItem *> *)readyAppsFromApps:(NSArray<LCSGAppItem *> *)apps;
- (NSArray<NSURL *> *)readyFileURLsForApps:(NSArray<LCSGAppItem *> *)apps;
- (NSArray<LCSGAppItem *> *)readyAppItemsFromExportedIPAs;
@end

@implementation LCSGExporter

+ (instancetype)shared {
    static LCSGExporter *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGExporter alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 60.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
        _state = [NSMutableDictionary dictionary];
        _tasks = [NSMutableDictionary dictionary];
        _taskIDByKey = [NSMutableDictionary dictionary];
        _metaByTaskID = [NSMutableDictionary dictionary];
        [self exportDirectoryURL];
    }
    return self;
}

- (NSURL *)exportDirectoryURL {
    NSURL *documents = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *directory = [documents URLByAppendingPathComponent:@"LCSourceGrid/ExportedIPAs" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil];
    return directory;
}

- (NSString *)stateKeyForApp:(LCSGAppItem *)app {
    if (app.bundleIdentifier.length > 0) return app.bundleIdentifier;
    return app.name.length > 0 ? app.name : [NSString stringWithFormat:@"IPA-%p", app];
}

- (LCSGExportState)stateForApp:(LCSGAppItem *)app {
    NSDictionary *saved = _state[[self stateKeyForApp:app]];
    return (LCSGExportState)[saved[@"state"] integerValue];
}

- (NSURL *)fileURLForApp:(LCSGAppItem *)app {
    NSString *base = LCSGSanitizeFileName(app.name.length > 0 ? app.name : app.bundleIdentifier);
    NSString *version = app.version.length > 0 ? [NSString stringWithFormat:@"-%@", app.version] : @"";
    NSString *fileName = [[base stringByAppendingString:version] stringByAppendingPathExtension:@"ipa"];
    return [[self exportDirectoryURL] URLByAppendingPathComponent:fileName];
}

- (BOOL)isValidIPAAtPath:(NSString *)path {
    if (path.length == 0) return NO;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (![fileManager fileExistsAtPath:path]) return NO;
    NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
    NSNumber *size = attributes[NSFileSize];
    if (size.longLongValue <= 0) return NO;

    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return NO;
    NSData *magic = [handle readDataOfLength:2];
    [handle closeFile];
    if (magic.length < 2) return NO;
    const unsigned char *bytes = magic.bytes;
    return bytes[0] == 0x50 && bytes[1] == 0x4B; // P K
}

- (NSURL *)savedFileURLForApp:(LCSGAppItem *)app {
    NSDictionary *saved = _state[[self stateKeyForApp:app]];
    NSString *path = saved[@"path"];
    if (path.length > 0 && [self isValidIPAAtPath:path]) {
        return [NSURL fileURLWithPath:path];
    }
    NSURL *defaultURL = [self fileURLForApp:app];
    return [self isValidIPAAtPath:defaultURL.path] ? defaultURL : nil;
}

- (void)deleteSavedFileForApp:(LCSGAppItem *)app {
    [self cancelDownloadApp:app];

    NSString *key = [self stateKeyForApp:app];
    NSDictionary *savedState = _state[key];
    NSString *savedPath = savedState[@"path"];
    NSURL *savedFileURL = [self savedFileURLForApp:app];
    NSURL *defaultFileURL = [self fileURLForApp:app];

    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSURL *directory = [self exportDirectoryURL];
    NSArray<NSURL *> *files = [fileManager contentsOfDirectoryAtURL:directory
                                                 includingPropertiesForKeys:nil
                                                                    options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                      error:nil] ?: @[];

    NSString *sanitizedName = LCSGSanitizeFileName(app.name.length > 0 ? app.name : app.bundleIdentifier);
    NSString *sanitizedBundle = LCSGSanitizeFileName(app.bundleIdentifier);
    NSString *versionSuffix = app.version.length > 0 ? [NSString stringWithFormat:@"-%@", app.version] : @"";

    for (NSURL *fileURL in files) {
        if (![[fileURL.pathExtension lowercaseString] isEqualToString:@"ipa"]) continue;
        NSString *baseName = fileURL.lastPathComponent.stringByDeletingPathExtension;
        BOOL matchesName = [baseName isEqualToString:[sanitizedName stringByAppendingString:versionSuffix]] ||
                           [baseName hasPrefix:[sanitizedName stringByAppendingString:@"-"]];
        BOOL matchesBundle = sanitizedBundle.length > 0 && [baseName containsString:sanitizedBundle];
        if (matchesName || matchesBundle) {
            [fileManager removeItemAtURL:fileURL error:nil];
        }
    }

    if (savedPath.length > 0) [fileManager removeItemAtPath:savedPath error:nil];
    if (savedFileURL) [fileManager removeItemAtURL:savedFileURL error:nil];
    if (defaultFileURL) [fileManager removeItemAtURL:defaultFileURL error:nil];

    [self.state removeObjectForKey:key];

    NSMutableArray<NSURL *> *removedFileURLs = [NSMutableArray array];
    if (savedFileURL) [removedFileURLs addObject:savedFileURL];
    if (defaultFileURL) [removedFileURLs addObject:defaultFileURL];
    [self removePendingInstallEntriesForFileURLs:removedFileURLs];
}

- (void)removePendingInstallEntriesForFileURLs:(NSArray<NSURL *> *)fileURLs {
    NSArray<NSString *> *existing = LCSGPendingInstallPaths();
    NSMutableSet<NSString *> *removedPaths = [NSMutableSet set];
    for (NSURL *fileURL in fileURLs) {
        if (fileURL.path.length > 0) [removedPaths addObject:fileURL.path];
    }

    NSMutableArray<NSString *> *keptPaths = [NSMutableArray array];
    for (NSString *path in existing) {
        if (![removedPaths containsObject:path]) [keptPaths addObject:path];
    }
    LCSGSetPendingInstallPaths(keptPaths);
}

- (NSString *)detailTextForApp:(LCSGAppItem *)app {
    NSURL *savedFileURL = [self savedFileURLForApp:app];
    if (savedFileURL) {
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:savedFileURL.path error:nil];
        NSNumber *size = attributes[NSFileSize];
        if (size) return [NSString stringWithFormat:@"已下载 · %@", LCSGFormatByteSize(size.longLongValue)];
        return @"已下载";
    }

    NSString *key = [self stateKeyForApp:app];
    NSDictionary *saved = _state[key];
    LCSGExportState state = [self stateForApp:app];
    switch (state) {
        case LCSGExportStateDownloading: {
            long long expectedBytes = [saved[@"expectedBytes"] longLongValue];
            long long bytesWritten = [saved[@"bytesWritten"] longLongValue];
            double progress = [saved[@"progress"] doubleValue];
            if (expectedBytes > 0) {
                return [NSString stringWithFormat:@"IPA 下载中… %.0f%%", progress * 100.0];
            }
            return [NSString stringWithFormat:@"IPA 下载中… %@", LCSGFormatByteSize(bytesWritten)];
        }
        case LCSGExportStateReady: {
            NSURL *fileURL = [self savedFileURLForApp:app];
            NSDictionary *attributes = fileURL ? [[NSFileManager defaultManager] attributesOfItemAtPath:fileURL.path error:nil] : nil;
            NSNumber *size = attributes[NSFileSize];
            if (size) return [NSString stringWithFormat:@"已下载 · %@", LCSGFormatByteSize(size.longLongValue)];
            return @"已下载";
        }
        case LCSGExportStateFailed: {
            NSString *error = saved[@"error"];
            return error.length > 0 ? [NSString stringWithFormat:@"下载失败：%@", error] : @"下载失败，可重试";
        }
        case LCSGExportStateNone:
        default:
            return @"尚未下载";
    }
}

- (NSString *)errorForApp:(LCSGAppItem *)app {
    NSDictionary *saved = _state[[self stateKeyForApp:app]];
    NSString *error = saved[@"error"];
    return error.length > 0 ? error : nil;
}

- (double)progressForApp:(LCSGAppItem *)app {
    NSDictionary *saved = _state[[self stateKeyForApp:app]];
    return [saved[@"progress"] doubleValue];
}

- (void)downloadApp:(LCSGAppItem *)app completion:(void (^)(void))completion {
    [self downloadApp:app progress:nil completion:completion];
}

- (void)downloadApp:(LCSGAppItem *)app progress:(void (^)(double progress, long long bytesWritten, long long expectedBytes))progress completion:(void (^)(void))completion {
    NSString *key = [self stateKeyForApp:app];
    if (app.downloadURL.length == 0) {
        _state[key] = @{ @"state": @(LCSGExportStateFailed), @"error": @"缺少 IPA 下载地址" };
        if (completion) completion();
        return;
    }

    NSURL *downloadURL = LCSGResolvedURL(app.downloadURL, app.sourceURL);
    if (!downloadURL) {
        _state[key] = @{ @"state": @(LCSGExportStateFailed), @"error": @"IPA 下载地址无效" };
        if (completion) completion();
        return;
    }

    NSURLSessionDownloadTask *existingTask = _tasks[key];
    if (existingTask) [existingTask cancel];
    [_tasks removeObjectForKey:key];
    [_taskIDByKey removeObjectForKey:key];

    NSURL *fileURL = [self fileURLForApp:app];
    _state[key] = @{
        @"state": @(LCSGExportStateDownloading),
        @"progress": @(0.0),
        @"bytesWritten": @(0),
        @"expectedBytes": @(0)
    };

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:downloadURL];
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    request.timeoutInterval = 60.0;
    [request setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) LCSourceGrid" forHTTPHeaderField:@"User-Agent"];

    NSURLSessionDownloadTask *task = [self.session downloadTaskWithRequest:request];
    NSDictionary *meta = @{
        @"key": key,
        @"app": app,
        @"fileURL": fileURL,
        @"completion": completion ? [completion copy] : [NSNull null],
        @"progress": progress ? [progress copy] : [NSNull null]
    };
    _tasks[key] = task;
    _taskIDByKey[key] = @(task.taskIdentifier);
    _metaByTaskID[@(task.taskIdentifier)] = meta;
    [task resume];
}

- (void)cancelDownloadApp:(LCSGAppItem *)app {
    NSString *key = [self stateKeyForApp:app];
    NSURLSessionDownloadTask *task = _tasks[key];
    if (task) {
        [task cancel];
        [_metaByTaskID removeObjectForKey:@(task.taskIdentifier)];
    }
    [_tasks removeObjectForKey:key];
    [_taskIDByKey removeObjectForKey:key];
    [self.state removeObjectForKey:key];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    if (http && http.statusCode >= 400) {
        NSDictionary *meta = _metaByTaskID[@(downloadTask.taskIdentifier)];
        NSString *key = meta[@"key"];
        self->_state[key] = @{
            @"state": @(LCSGExportStateFailed),
            @"error": [NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode]
        };
        completionHandler(NSURLSessionResponseCancel);
    } else {
        completionHandler(NSURLSessionResponseAllow);
    }
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalBytesWritten totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    NSDictionary *meta = _metaByTaskID[@(downloadTask.taskIdentifier)];
    NSString *key = meta[@"key"];
    double progress = totalBytesExpectedToWrite > 0 ? (double)totalBytesWritten / (double)totalBytesExpectedToWrite : 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *saved = [self->_state[key] mutableCopy] ?: [NSMutableDictionary dictionary];
        saved[@"progress"] = @(progress);
        saved[@"bytesWritten"] = @(totalBytesWritten);
        saved[@"expectedBytes"] = @(totalBytesExpectedToWrite);
        self->_state[key] = saved;

        id progressObject = meta[@"progress"];
        if (![progressObject isKindOfClass:[NSNull class]]) {
            void (^progressBlock)(double, long long, long long) = progressObject;
            progressBlock(progress, totalBytesWritten, totalBytesExpectedToWrite);
        }
    });
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didFinishDownloadingToURL:(NSURL *)location {
    NSDictionary *meta = _metaByTaskID[@(downloadTask.taskIdentifier)];
    if (!meta) return;

    NSURL *fileURL = meta[@"fileURL"];
    BOOL validIPA = [self isValidIPAAtPath:location.path];
    [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
    NSError *moveError = nil;
    BOOL saved = validIPA && [[NSFileManager defaultManager] moveItemAtURL:location toURL:fileURL error:&moveError];
    NSString *key = meta[@"key"];

    dispatch_async(dispatch_get_main_queue(), ^{
        if (saved) {
            self->_state[key] = @{ @"state": @(LCSGExportStateReady), @"path": fileURL.path ?: @"" };
        } else {
            NSString *error = validIPA ? (moveError.localizedDescription ?: @"保存 IPA 失败") : @"下载内容不是有效 IPA";
            self->_state[key] = @{ @"state": @(LCSGExportStateFailed), @"error": error };
        }

        id completionObject = meta[@"completion"];
        if (![completionObject isKindOfClass:[NSNull class]]) {
            void (^completionBlock)(void) = completionObject;
            completionBlock();
        }
    });
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSDictionary *meta = _metaByTaskID[@(task.taskIdentifier)];
    if (!meta) return;

    NSString *key = meta[@"key"];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (error) {
            NSDictionary *existing = self->_state[key];
            NSString *existingError = existing[@"error"];
            BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
            if (!(existingError.length > 0 && cancelled)) {
                self->_state[key] = @{ @"state": @(LCSGExportStateFailed), @"error": error.localizedDescription ?: @"下载失败" };
            }
            id completionObject = meta[@"completion"];
            if (![completionObject isKindOfClass:[NSNull class]]) {
                void (^completionBlock)(void) = completionObject;
                completionBlock();
            }
        }

        [self->_tasks removeObjectForKey:key];
        [self->_taskIDByKey removeObjectForKey:key];
        [self->_metaByTaskID removeObjectForKey:@(task.taskIdentifier)];
    });
}

- (void)restoreReadyStateForApps:(NSArray<LCSGAppItem *> *)apps {
    for (LCSGAppItem *app in apps) {
        NSURL *fileURL = [self fileURLForApp:app];
        if ([self isValidIPAAtPath:fileURL.path]) {
            _state[[self stateKeyForApp:app]] = @{ @"state": @(LCSGExportStateReady), @"path": fileURL.path ?: @"" };
        }
    }
}

- (NSArray<LCSGAppItem *> *)readyAppsFromApps:(NSArray<LCSGAppItem *> *)apps {
    NSMutableArray<LCSGAppItem *> *readyApps = [NSMutableArray array];
    for (LCSGAppItem *app in apps) {
        if ([self savedFileURLForApp:app]) [readyApps addObject:app];
    }
    return readyApps;
}

- (NSArray<NSURL *> *)readyFileURLsForApps:(NSArray<LCSGAppItem *> *)apps {
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (LCSGAppItem *app in apps) {
        NSURL *fileURL = [self savedFileURLForApp:app];
        if (fileURL) [files addObject:fileURL];
    }
    return files;
}

- (NSArray<LCSGAppItem *> *)readyAppItemsFromExportedIPAs {
    NSURL *directory = [self exportDirectoryURL];
    NSArray<NSURL *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:directory
                                                          includingPropertiesForKeys:nil
                                                                             options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                               error:nil];
    NSMutableArray<LCSGAppItem *> *items = [NSMutableArray array];
    for (NSURL *fileURL in files) {
        if (![[fileURL.pathExtension lowercaseString] isEqualToString:@"ipa"]) continue;
        if (![self isValidIPAAtPath:fileURL.path]) continue;

        NSString *fileName = fileURL.lastPathComponent.stringByDeletingPathExtension;
        NSString *name = fileName;
        NSString *version = @"";
        NSRange dashRange = [fileName rangeOfString:@"-" options:NSBackwardsSearch];
        if (dashRange.location != NSNotFound) {
            version = [fileName substringFromIndex:dashRange.location + 1];
            name = [fileName substringToIndex:dashRange.location];
        }

        LCSGAppItem *app = [[LCSGAppItem alloc] init];
        app.name = name;
        app.bundleIdentifier = fileName;
        app.version = version;
        [items addObject:app];
    }
    return items;
}

@end

#pragma mark - LiveContainer Source Discovery & Parser

@implementation LCSGSourceManager {
    NSURLSession *_session;
    NSString *_repoCacheDir;
}

+ (instancetype)shared {
    static LCSGSourceManager *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGSourceManager alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _repos = [NSMutableArray array];
        _diagnosticNotes = [NSMutableArray array];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 20.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:cfg];

        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _repoCacheDir = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridRepos"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_repoCacheDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return self;
}

- (void)extractURLsFromObject:(id)obj intoSet:(NSMutableOrderedSet<NSString *> *)urls depth:(NSInteger)depth {
    if (!obj || depth > 5) return;

    if ([obj isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)obj;
        NSString *norm = LCSGNormalizeURL(s);
        if (norm) {
            [urls addObject:norm];
            return;
        }
        // Maybe JSON string
        if ([s hasPrefix:@"["] || [s hasPrefix:@"{"]) {
            NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            if (parsed) {
                [self extractURLsFromObject:parsed intoSet:urls depth:depth + 1];
            }
        }
    } else if ([obj isKindOfClass:[NSURL class]]) {
        NSString *norm = LCSGNormalizeURL([(NSURL *)obj absoluteString]);
        if (norm) [urls addObject:norm];
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            [self extractURLsFromObject:item intoSet:urls depth:depth + 1];
        }
    } else if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSArray *preferredKeys = @[@"sourceURL", @"sourceUrl", @"url", @"repoURL", @"repoUrl", @"feedURL", @"link"];
        BOOL foundPreferred = NO;
        for (NSString *k in preferredKeys) {
            id val = dict[k];
            if (val) {
                [self extractURLsFromObject:val intoSet:urls depth:depth + 1];
                foundPreferred = YES;
            }
        }
        if (!foundPreferred) {
            for (NSString *k in dict) {
                NSString *lk = k.lowercaseString;
                if ([lk containsString:@"source"] || [lk containsString:@"repo"] || [lk containsString:@"url"]) {
                    [self extractURLsFromObject:dict[k] intoSet:urls depth:depth + 1];
                }
            }
        }
    } else if ([obj isKindOfClass:[NSData class]]) {
        NSData *data = (NSData *)obj;
        if (data.length == 0 || data.length > 5 * 1024 * 1024) return;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (json) {
            [self extractURLsFromObject:json intoSet:urls depth:depth + 1];
            return;
        }
        id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil];
        if (plist) {
            [self extractURLsFromObject:plist intoSet:urls depth:depth + 1];
            return;
        }
        // Fallback: scan UTF-8 text inside encoded blobs for https:// URLs
        NSString *utf8 = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!utf8) utf8 = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        if (utf8.length > 0) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"https?://[A-Za-z0-9._~:/?#\\[\\]@!$&'()*+,;=%-]+" options:0 error:nil];
            NSArray<NSTextCheckingResult *> *matches = [re matchesInString:utf8 options:0 range:NSMakeRange(0, utf8.length)];
            for (NSTextCheckingResult *m in matches) {
                NSString *candidate = LCSGNormalizeURL([utf8 substringWithRange:m.range]);
                if (candidate && ![candidate hasSuffix:@".png"] && ![candidate hasSuffix:@".jpg"] && ![candidate hasSuffix:@".jpeg"] && ![candidate hasSuffix:@".ipa"]) {
                    [urls addObject:candidate];
                }
            }
        }
    }
}

- (void)scanUserDefaults:(NSUserDefaults *)defaults label:(NSString *)label intoSet:(NSMutableOrderedSet<NSString *> *)urls {
    if (!defaults) return;
    NSDictionary *rep = [defaults dictionaryRepresentation];
    for (NSString *key in rep) {
        if ([key hasPrefix:@"LCSourceGrid."]) continue;
        NSString *lk = key.lowercaseString;
        if ([lk containsString:@"source"] || [lk containsString:@"repo"] || [lk containsString:@"altsource"]) {
            NSUInteger before = urls.count;
            [self extractURLsFromObject:rep[key] intoSet:urls depth:0];
            NSUInteger added = urls.count - before;
            [self.diagnosticNotes addObject:[NSString stringWithFormat:@"[%@] key=%@ (%@) -> +%lu URLs",
                                             label, key, NSStringFromClass([rep[key] class]), (unsigned long)added]];
        }
    }
}

- (void)scanDirectory:(NSString *)dirPath label:(NSString *)label intoSet:(NSMutableOrderedSet<NSString *> *)urls {
    if (!dirPath) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    for (NSString *name in items) {
        NSString *lname = name.lowercaseString;
        if (!([lname containsString:@"source"] || [lname containsString:@"repo"])) continue;
        if (!([lname hasSuffix:@".json"] || [lname hasSuffix:@".plist"])) continue;
        NSString *full = [dirPath stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (!data) continue;
        NSUInteger before = urls.count;
        [self extractURLsFromObject:data intoSet:urls depth:0];
        NSUInteger added = urls.count - before;
        [self.diagnosticNotes addObject:[NSString stringWithFormat:@"[File:%@] %@ -> +%lu URLs",
                                         label, name, (unsigned long)added]];
    }
}

- (NSArray<NSString *> *)discoverAllSourceURLs {
    [self.diagnosticNotes removeAllObjects];
    NSMutableOrderedSet<NSString *> *urls = [NSMutableOrderedSet orderedSet];

    // 0. Built-in sources: always merged, survive reinstall/data loss.
    for (NSString *u in @[
        @"https://raw.githubusercontent.com/vaeann/AltSource/main/apps-all.json",
        @"https://cnb.cool/laincat/AltStore/-/git/raw/main/apps-acg.json",
        @"https://cnb.cool/laincat/AltStore/-/git/raw/main/apps-other.json",
        @"https://raw.githubusercontent.com/thunderfireCN/livecontainer-sources/main/yingyin-yule.json",
        @"https://raw.githubusercontent.com/thunderfireCN/livecontainer-sources/main/shiyong-gongju.json",
        @"https://community-apps.sidestore.io/sidecommunity.json",
        @"https://cnb.cool/laincat/AltStore/-/git/raw/main/apps.json",
        @"https://raw.githubusercontent.com/bebound/AltGallery/refs/heads/master/all-apps.json",
        @"https://raw.githubusercontent.com/jiz4oh/IPAs/master/apps.json",
        @"https://raw.githubusercontent.com/2nkn0w/ipalibrary.me-source/main/ipalibrary_source.json",
        @"https://raw.githubusercontent.com/imxieyi/Kernarium/main/sideload/source.json",
    ]) {
        NSString *norm = LCSGNormalizeURL(u);
        if (norm) [urls addObject:norm];
    }

    // 1. Standard UserDefaults
    [self scanUserDefaults:[NSUserDefaults standardUserDefaults] label:@"StandardUD" intoSet:urls];

    // 2. LiveContainer AppGroup UserDefaults (via LCSharedUtils if available)
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    if (sharedUtils) {
        SEL udSel = NSSelectorFromString(@"appGroupUserDefault");
        if ([sharedUtils respondsToSelector:udSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id groupUD = [sharedUtils performSelector:udSel];
#pragma clang diagnostic pop
            if ([groupUD isKindOfClass:[NSUserDefaults class]]) {
                [self scanUserDefaults:(NSUserDefaults *)groupUD label:@"AppGroupUD" intoSet:urls];
            }
        }
        SEL pathSel = NSSelectorFromString(@"appGroupPath");
        if ([sharedUtils respondsToSelector:pathSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id gp = [sharedUtils performSelector:pathSel];
#pragma clang diagnostic pop
            if ([gp isKindOfClass:[NSString class]]) {
                [self scanDirectory:(NSString *)gp label:@"AppGroup" intoSet:urls];
                [self scanDirectory:[(NSString *)gp stringByAppendingPathComponent:@"LiveContainer"] label:@"AppGroup/LC" intoSet:urls];
            }
        }
    }

    // 3. Sandbox Documents & Application Support
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    [self scanDirectory:docs label:@"Documents" intoSet:urls];
    [self scanDirectory:appSup label:@"AppSupport" intoSet:urls];

    // 4. User custom added URLs inside LCSourceGrid
    NSArray *custom = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGCustomSourcesKey];
    for (id item in custom) {
        NSString *norm = LCSGNormalizeURL(LCSGString(item));
        if (norm) [urls addObject:norm];
    }

    LCSGLog(@"Discovered %lu source URLs", (unsigned long)urls.count);
    return [urls array];
}

- (void)addCustomSourceURL:(NSString *)urlString {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableArray *list = [NSMutableArray arrayWithArray:[ud arrayForKey:kLCSGCustomSourcesKey] ?: @[]];
    if (![list containsObject:norm]) {
        [list addObject:norm];
        [ud setObject:list forKey:kLCSGCustomSourcesKey];
        [ud synchronize];
    }
}

- (void)removeCustomSourceURL:(NSString *)urlString {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableArray *list = [NSMutableArray arrayWithArray:[ud arrayForKey:kLCSGCustomSourcesKey] ?: @[]];
    [list removeObject:urlString];
    [ud setObject:list forKey:kLCSGCustomSourcesKey];
    [ud synchronize];
    [[LCSGUpdateTracker shared] forgetSourceURL:urlString];
}

// [PATCH] 判断某个源 URL 是否为插件自己添加的自定义源；LiveContainer 自带源不在 kLCSGCustomSourcesKey 里，返回 NO
- (BOOL)isCustomSourceURL:(NSString *)urlString {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return NO;
    NSArray *custom = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGCustomSourcesKey];
    return [custom containsObject:norm];
}

- (void)applyInstalledStatusToRepo:(LCSGSourceRepo *)repo {
    if (!repo) return;
    NSDictionary<NSString *, NSString *> *installedVersions = [[LCSGInstalledAppRegistry shared] installedVersions];
    for (LCSGAppItem *app in repo.apps) {
        NSString *bundleID = app.bundleIdentifier;
        NSString *installedVersion = bundleID.length > 0 ? installedVersions[bundleID] : nil;
        if (installedVersion.length == 0) {
            app.installedVersion = nil;
            app.installStatus = LCSGInstallStatusNone;
            app.badge = nil;
            continue;
        }
        app.installedVersion = installedVersion;
        NSArray<NSNumber *> *installedComponents = LCSGVersionComponents(installedVersion);
        NSArray<NSNumber *> *sourceComponents = LCSGVersionComponents(app.version);
        if (!installedComponents || !sourceComponents) {
            app.installStatus = LCSGInstallStatusUnknown;
            app.badge = nil;
            continue;
        }
        NSComparisonResult comparison = LCSGCompareVersionStrings(installedVersion, app.version);
        app.installStatus = comparison == NSOrderedDescending ? LCSGInstallStatusOutdated : LCSGInstallStatusUpToDate;
        app.badge = app.installStatus == LCSGInstallStatusOutdated ? @"updated" : nil;
    }
}

- (BOOL)parseJSONData:(NSData *)data intoRepo:(LCSGSourceRepo *)repo {
    if (data.length == 0) return NO;
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    NSDictionary *root = LCSGDict(obj);
    if (!root || err) return NO;

    repo.name = LCSGString(root[@"name"]) ?: [NSURL URLWithString:repo.url].host ?: repo.url;
    repo.subtitle = LCSGString(root[@"subtitle"]) ?: LCSGString(root[@"description"]) ?: @"";
    repo.iconURL = LCSGString(root[@"iconURL"]) ?: LCSGString(root[@"sourceicon"]) ?: LCSGString(root[@"icon"]);
    repo.tintColorHex = LCSGString(root[@"tintColor"]);

    NSArray *rawApps = LCSGArray(root[@"apps"]);
    NSMutableArray<LCSGAppItem *> *parsedApps = [NSMutableArray arrayWithCapacity:rawApps.count];

    for (id entry in rawApps) {
        NSDictionary *d = LCSGDict(entry);
        if (!d) continue;

        LCSGAppItem *item = [[LCSGAppItem alloc] init];
        item.name = LCSGString(d[@"name"]) ?: @"Unknown App";
        item.bundleIdentifier = LCSGString(d[@"bundleIdentifier"]) ?: LCSGString(d[@"bundleID"]) ?: @"";
        item.developerName = LCSGString(d[@"developerName"]) ?: @"";
        item.subtitle = LCSGString(d[@"subtitle"]) ?: @"";
        item.localizedDescription = LCSGString(d[@"localizedDescription"]) ?: LCSGString(d[@"description"]) ?: @"";
        item.iconURL = LCSGString(d[@"iconURL"]) ?: LCSGString(d[@"icon"]);
        item.tintColorHex = LCSGString(d[@"tintColor"]) ?: repo.tintColorHex;
        item.sourceName = repo.name;
        item.sourceURL = repo.url;

        // Parse versions array (AltSource v2)
        NSArray *rawVersions = LCSGArray(d[@"versions"]);
        NSMutableArray<LCSGAppVersion *> *vers = [NSMutableArray array];
        for (id vEntry in rawVersions) {
            NSDictionary *vd = LCSGDict(vEntry);
            if (!vd) continue;
            LCSGAppVersion *v = [[LCSGAppVersion alloc] init];
            v.version = LCSGString(vd[@"version"]) ?: @"";
            v.date = LCSGString(vd[@"date"]) ?: @"";
            v.downloadURL = LCSGString(vd[@"downloadURL"]);
            v.localizedDescription = LCSGString(vd[@"localizedDescription"]) ?: @"";
            v.size = LCSGInt64(vd[@"size"]);
            if (v.downloadURL.length > 0) {
                [vers addObject:v];
            }
        }

        // Top-level fields (AltSource v1 / fallback)
        NSString *topVer = LCSGString(d[@"version"]);
        NSString *topDate = LCSGString(d[@"versionDate"]);
        NSString *topDesc = LCSGString(d[@"versionDescription"]);
        NSString *topDL = LCSGString(d[@"downloadURL"]);
        long long topSize = LCSGInt64(d[@"size"]);

        if (vers.count > 0) {
            item.versions = vers;
            LCSGAppVersion *latest = vers.firstObject;
            item.version = topVer.length > 0 ? topVer : latest.version;
            item.versionDate = topDate.length > 0 ? topDate : latest.date;
            item.versionDescription = topDesc.length > 0 ? topDesc : latest.localizedDescription;
            item.downloadURL = latest.downloadURL.length > 0 ? latest.downloadURL : topDL;
            item.size = latest.size > 0 ? latest.size : topSize;
        } else {
            item.version = topVer ?: @"";
            item.versionDate = topDate ?: @"";
            item.versionDescription = topDesc ?: @"";
            item.downloadURL = topDL ?: @"";
            item.size = topSize;
            if (item.downloadURL.length > 0) {
                LCSGAppVersion *single = [[LCSGAppVersion alloc] init];
                single.version = item.version.length > 0 ? item.version : @"Latest";
                single.date = item.versionDate;
                single.downloadURL = item.downloadURL;
                single.localizedDescription = item.versionDescription;
                single.size = item.size;
                item.versions = @[single];
            } else {
                item.versions = @[];
            }
        }

        if (item.downloadURL.length > 0) {
            [parsedApps addObject:item];
        }
    }

    repo.apps = parsedApps;
    repo.errorMessage = nil;
    return YES;
}

- (void)reloadAllSourcesForceNetwork:(BOOL)forceNetwork onUpdate:(void (^)(void))onUpdate {
    [[LCSGInstalledAppRegistry shared] reload];
    NSArray<NSString *> *urls = [self discoverAllSourceURLs];
    [self.repos removeAllObjects];

    for (NSString *urlStr in urls) {
        LCSGSourceRepo *repo = [[LCSGSourceRepo alloc] init];
        repo.url = urlStr;
        repo.name = [NSURL URLWithString:urlStr].host ?: urlStr;
        repo.apps = @[];
        repo.isLoading = YES;
        [self.repos addObject:repo];

        NSString *cachePath = [_repoCacheDir stringByAppendingPathComponent:[LCSGHashString(urlStr) stringByAppendingPathExtension:@"json"]];
        if (!forceNetwork && [[NSFileManager defaultManager] fileExistsAtPath:cachePath]) {
            NSData *cachedData = [NSData dataWithContentsOfFile:cachePath];
            if ([self parseJSONData:cachedData intoRepo:repo]) {
                repo.isLoading = NO;
                [[LCSGUpdateTracker shared] applyDiffsToRepo:repo];
                [self applyInstalledStatusToRepo:repo];
            }
        }
    }

    if (onUpdate) {
        dispatch_async(dispatch_get_main_queue(), onUpdate);
    }

    for (LCSGSourceRepo *repo in [self.repos copy]) {
        if (!forceNetwork && !repo.isLoading && repo.apps.count > 0) continue;
        NSURL *url = [NSURL URLWithString:repo.url];
        if (!url) {
            repo.isLoading = NO;
            repo.errorMessage = @"无效链接";
            continue;
        }
        NSString *cachePath = [_repoCacheDir stringByAppendingPathComponent:[LCSGHashString(repo.url) stringByAppendingPathExtension:@"json"]];
        NSURLSessionDataTask *task = [_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            BOOL ok = NO;
            if (data.length > 0 && !error) {
                ok = [self parseJSONData:data intoRepo:repo];
                if (ok) {
                    [data writeToFile:cachePath atomically:YES];
                    [[LCSGUpdateTracker shared] applyDiffsToRepo:repo];
                    [self applyInstalledStatusToRepo:repo];
                }
            }
            if (!ok) {
                repo.errorMessage = error ? error.localizedDescription : @"JSON 解析失败";
            }
            repo.isLoading = NO;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (onUpdate) onUpdate();
            });
        }];
        [task resume];
    }
}

- (void)installAppWithDownloadURL:(NSString *)downloadURL fromVC:(UIViewController *)vc {
    if (downloadURL.length == 0) return;

    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *encoded = [downloadURL stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSString *schemeStr = [NSString stringWithFormat:@"livecontainer://install?url=%@", encoded ?: @""];
    NSURL *installURL = [NSURL URLWithString:schemeStr];

    LCSGLog(@"Triggering install URL: %@", schemeStr);
    if (installURL) {
        [[UIApplication sharedApplication] openURL:installURL options:@{} completionHandler:^(BOOL success) {
            if (!success && vc) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法唤起原生安装"
                                                                                   message:@"已为你准备好直链，可复制后在 LiveContainer 中手动安装。"
                                                                            preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"复制 IPA 链接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                        [UIPasteboard generalPasteboard].string = downloadURL;
                    }]];
                    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
                    [vc presentViewController:alert animated:YES completion:nil];
                });
            }
        }];
    }
}

- (void)installApp:(LCSGAppItem *)app downloadURL:(NSString *)downloadURL versionString:(NSString *)versionString fromVC:(UIViewController *)vc {
    if (!app) return;

    NSString *targetURL = downloadURL.length > 0 ? downloadURL : app.downloadURL;
    LCSGAppItem *installApp = app;
    if (downloadURL.length > 0 && ![downloadURL isEqualToString:app.downloadURL]) {
        installApp = [[LCSGAppItem alloc] init];
        installApp.name = app.name;
        installApp.bundleIdentifier = app.bundleIdentifier;
        installApp.developerName = app.developerName;
        installApp.sourceName = app.sourceName;
        installApp.sourceURL = app.sourceURL;
        installApp.version = versionString.length > 0 ? versionString : app.version;
        installApp.downloadURL = downloadURL;
        installApp.isLocal = app.isLocal;
    }

    NSURL *localFileURL = [NSURL URLWithString:targetURL];
    if (installApp.isLocal && localFileURL.isFileURL) {
        NSURLComponents *components = [NSURLComponents componentsWithString:@"livecontainer://install"];
        components.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:localFileURL.absoluteString]];
        if (components.URL) {
            [[UIApplication sharedApplication] openURL:components.URL options:@{} completionHandler:nil];
        }
        return;
    }

    [[LCSGExporter shared] downloadApp:installApp completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            NSURL *fileURL = [[LCSGExporter shared] savedFileURLForApp:installApp];
            if (fileURL) {
                NSURLComponents *components = [NSURLComponents componentsWithString:@"livecontainer://install"];
                components.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:fileURL.absoluteString]];
                NSURL *installURL = components.URL;
                if (installURL) {
                    [[UIApplication sharedApplication] openURL:installURL options:@{} completionHandler:nil];
                    return;
                }
            }
            [self installAppWithDownloadURL:targetURL fromVC:vc];
        });
    }];
}

@end

#pragma mark - UI Cells

// 1. Top Source Filter Pill Cell (Mode A)
@interface LCSGPillCell : UICollectionViewCell
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, copy) void (^onLongPress)(void); // [PATCH] 长按回调（胶囊删除用）
- (void)configureWithTitle:(NSString *)title selected:(BOOL)selected;
@end

@implementation LCSGPillCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;
        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _titleLabel.textAlignment = NSTextAlignmentCenter;
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:_titleLabel];
        [NSLayoutConstraint activateConstraints:@[
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_titleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:6],
            [_titleLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-6]
        ]];

        // [PATCH] 长按胶囊：触发删除流程（是否可删由回调方判断）
        UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        [self.contentView addGestureRecognizer:longPress];
    }
    return self;
}

- (void)configureWithTitle:(NSString *)title selected:(BOOL)selected {
    _titleLabel.text = title;
    if (selected) {
        self.contentView.backgroundColor = [UIColor systemBlueColor];
        _titleLabel.textColor = [UIColor whiteColor];
    } else {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _titleLabel.textColor = [UIColor labelColor];
    }
}

// [PATCH] 长按手势：只在按下瞬间触发一次
- (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan && self.onLongPress) {
        self.onLongPress();
    }
}
@end

// 2. Source Repo Card Cell (Mode B Level 1)
@interface LCSGSourceCardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UILabel *countBadge;
@property (nonatomic, copy) NSString *currentIconURL;
@property (nonatomic, copy) void (^onLongPress)(void); // [PATCH] 长按回调（源卡片删除用）
- (void)configureWithRepo:(LCSGSourceRepo *)repo;
@end

@implementation LCSGSourceCardCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 12;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor tertiarySystemFillColor];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.font = [UIFont systemFontOfSize:12];
        _subtitleLabel.textColor = [UIColor secondaryLabelColor];
        _subtitleLabel.numberOfLines = 2;
        _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _countBadge = [[UILabel alloc] init];
        _countBadge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _countBadge.textColor = [UIColor systemBlueColor];
        _countBadge.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.12];
        _countBadge.textAlignment = NSTextAlignmentCenter;
        _countBadge.layer.cornerRadius = 11;
        _countBadge.layer.masksToBounds = YES;
        _countBadge.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_subtitleLabel];
        [self.contentView addSubview:_countBadge];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:48],
            [_iconView.heightAnchor constraintEqualToConstant:48],

            [_countBadge.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
            [_countBadge.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_countBadge.heightAnchor constraintEqualToConstant:24],
            [_countBadge.widthAnchor constraintGreaterThanOrEqualToConstant:58],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12],
            [_nameLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_countBadge.leadingAnchor constant:-10],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:14],

            [_subtitleLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_subtitleLabel.trailingAnchor constraintEqualToAnchor:_countBadge.leadingAnchor constant:-10],
            [_subtitleLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:3],
            [_subtitleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-10]
        ]];

        // [PATCH] 长按源卡片：触发删除流程（是否可删由回调方判断）
        UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        [self.contentView addGestureRecognizer:longPress];
    }
    return self;
}

- (void)configureWithRepo:(LCSGSourceRepo *)repo {
    _nameLabel.text = repo.name ?: repo.url;
    if (repo.errorMessage.length > 0) {
        _subtitleLabel.text = [NSString stringWithFormat:@"加载失败: %@", repo.errorMessage];
    } else {
        _subtitleLabel.text = repo.subtitle.length > 0 ? repo.subtitle : repo.url;
    }

    if (repo.isLoading) {
        _countBadge.text = @" 加载中 ";
        _countBadge.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.12];
    } else if (repo.pendingCount > 0) {
        _countBadge.text = [NSString stringWithFormat:@" 更新 %ld ", (long)repo.pendingCount];
        _countBadge.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.12];
    } else {
        _countBadge.text = [NSString stringWithFormat:@" %lu 个 ", (unsigned long)repo.apps.count];
        _countBadge.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.12];
    }

    self.currentIconURL = repo.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"books.vertical.fill"];
    _iconView.tintColor = [UIColor systemBlueColor];

    if (repo.iconURL.length > 0) {
        NSString *targetURL = repo.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}

// [PATCH] 长按手势：只在按下瞬间触发一次
- (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan && self.onLongPress) {
        self.onLongPress();
    }
}
@end

// 3. App Grid Cell (3-col / 4-col)
@interface LCSGAppGridCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *versionLabel;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, copy) NSString *currentIconURL;
- (void)configureWithApp:(LCSGAppItem *)app;
@end

@implementation LCSGAppGridCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 16;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _iconView.layer.borderWidth = 0.5;
        _iconView.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.3].CGColor;
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.textAlignment = NSTextAlignmentCenter;
        _nameLabel.numberOfLines = 1;
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _versionLabel = [[UILabel alloc] init];
        _versionLabel.font = [UIFont systemFontOfSize:10];
        _versionLabel.textColor = [UIColor secondaryLabelColor];
        _versionLabel.textAlignment = NSTextAlignmentCenter;
        _versionLabel.numberOfLines = 2;
        _versionLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _badgeLabel = [[UILabel alloc] init];
        _badgeLabel.font = [UIFont systemFontOfSize:9 weight:UIFontWeightBold];
        _badgeLabel.textColor = [UIColor whiteColor];
        _badgeLabel.backgroundColor = [UIColor systemRedColor];
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.layer.cornerRadius = 8;
        _badgeLabel.layer.masksToBounds = YES;
        _badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_versionLabel];
        [_iconView addSubview:_badgeLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4],
            [_iconView.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            [_iconView.widthAnchor constraintEqualToAnchor:self.contentView.widthAnchor multiplier:0.78],
            [_iconView.heightAnchor constraintEqualToAnchor:_iconView.widthAnchor],

            [_badgeLabel.topAnchor constraintEqualToAnchor:_iconView.topAnchor constant:-2],
            [_badgeLabel.trailingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:-2],
            [_badgeLabel.heightAnchor constraintEqualToConstant:16],
            [_badgeLabel.widthAnchor constraintGreaterThanOrEqualToConstant:34],

            [_nameLabel.topAnchor constraintEqualToAnchor:_iconView.bottomAnchor constant:5],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:2],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-2],

            [_versionLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:1],
            [_versionLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:2],
            [_versionLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-2]
        ]];
    }
    return self;
}

- (void)configureWithApp:(LCSGAppItem *)app {
    _nameLabel.text = app.name;
    NSString *compareText = LCSGVersionCompareText(app);
    _versionLabel.text = compareText.length > 0 ? compareText : (app.version.length > 0 ? [NSString stringWithFormat:@"v%@", app.version] : app.sourceName);
    _badgeLabel.hidden = app.badge.length == 0;
    if ([app.badge isEqualToString:@"new"]) {
        _badgeLabel.text = @"新增";
        _badgeLabel.backgroundColor = [UIColor systemOrangeColor];
    } else if ([app.badge isEqualToString:@"updated"]) {
        _badgeLabel.text = @"更新";
        _badgeLabel.backgroundColor = [UIColor systemRedColor];
    }

    self.currentIconURL = app.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"app.fill"];
    _iconView.tintColor = LCSGColorFromHex(app.tintColorHex) ?: [UIColor systemGray3Color];

    if (app.iconURL.length > 0) {
        NSString *targetURL = app.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}
@end

// 4. App Horizontal Card Cell
@interface LCSGAppCardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *descLabel;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UIButton *installButton;
@property (nonatomic, copy) NSString *currentIconURL;
@property (nonatomic, copy) void (^onInstallTap)(void);
- (void)configureWithApp:(LCSGAppItem *)app;
@end

@implementation LCSGAppCardCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 18;
        self.contentView.layer.masksToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 13;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor tertiarySystemFillColor];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _metaLabel = [[UILabel alloc] init];
        _metaLabel.font = [UIFont systemFontOfSize:11];
        _metaLabel.textColor = [UIColor secondaryLabelColor];
        _metaLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _descLabel = [[UILabel alloc] init];
        _descLabel.font = [UIFont systemFontOfSize:12];
        _descLabel.textColor = [UIColor secondaryLabelColor];
        _descLabel.numberOfLines = 1;
        _descLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _installButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_installButton setTitle:@"安装" forState:UIControlStateNormal];
        _installButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        [_installButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        _installButton.backgroundColor = [UIColor systemBlueColor];
        _installButton.layer.cornerRadius = 15;
        _installButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_installButton addTarget:self action:@selector(handleInstallTap) forControlEvents:UIControlEventTouchUpInside];

        _badgeLabel = [[UILabel alloc] init];
        _badgeLabel.font = [UIFont systemFontOfSize:9 weight:UIFontWeightBold];
        _badgeLabel.textColor = [UIColor whiteColor];
        _badgeLabel.backgroundColor = [UIColor systemRedColor];
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.layer.cornerRadius = 8;
        _badgeLabel.layer.masksToBounds = YES;
        _badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_metaLabel];
        [self.contentView addSubview:_descLabel];
        [self.contentView addSubview:_installButton];
        [_iconView addSubview:_badgeLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:52],
            [_iconView.heightAnchor constraintEqualToConstant:52],

            [_badgeLabel.topAnchor constraintEqualToAnchor:_iconView.topAnchor constant:-2],
            [_badgeLabel.trailingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:-2],
            [_badgeLabel.heightAnchor constraintEqualToConstant:16],
            [_badgeLabel.widthAnchor constraintGreaterThanOrEqualToConstant:34],

            [_installButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_installButton.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_installButton.widthAnchor constraintEqualToConstant:62],
            [_installButton.heightAnchor constraintEqualToConstant:30],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:10],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:_installButton.leadingAnchor constant:-8],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:12],

            [_metaLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_metaLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_metaLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2],

            [_descLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_descLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_descLabel.topAnchor constraintEqualToAnchor:_metaLabel.bottomAnchor constant:2]
        ]];
    }
    return self;
}

- (void)handleInstallTap {
    if (self.onInstallTap) self.onInstallTap();
}

- (void)configureWithApp:(LCSGAppItem *)app {
    _nameLabel.text = app.name;
    NSMutableArray *parts = [NSMutableArray array];
    if (app.version.length > 0) [parts addObject:app.version];
    if (app.size > 0) [parts addObject:LCSGFormatByteSize(app.size)];
    if (app.bundleIdentifier.length > 0) [parts addObject:app.bundleIdentifier];
    NSString *installStatusText = LCSGInstallStatusText(app);
    if (installStatusText.length > 0) [parts addObject:installStatusText];
    _metaLabel.text = [parts componentsJoinedByString:@" · "];
    _descLabel.text = app.subtitle.length > 0 ? app.subtitle : (app.localizedDescription.length > 0 ? app.localizedDescription : app.sourceName);
    _badgeLabel.hidden = app.badge.length == 0;
    if ([app.badge isEqualToString:@"new"]) {
        _badgeLabel.text = @"新增";
        _badgeLabel.backgroundColor = [UIColor systemOrangeColor];
    } else if ([app.badge isEqualToString:@"updated"]) {
        _badgeLabel.text = @"更新";
        _badgeLabel.backgroundColor = [UIColor systemRedColor];
    }

    UIColor *accent = LCSGColorFromHex(app.tintColorHex);
    _installButton.backgroundColor = accent ?: [UIColor systemBlueColor];
    self.contentView.backgroundColor = accent ? [accent colorWithAlphaComponent:0.12] : [UIColor secondarySystemBackgroundColor];

    self.currentIconURL = app.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"app.fill"];
    _iconView.tintColor = accent ?: [UIColor systemGray3Color];

    if (app.iconURL.length > 0) {
        NSString *targetURL = app.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}
@end

#pragma mark - App Detail & Version Picker Sheet

@interface LCSGAppDetailViewController : UIViewController
@property (nonatomic, strong) LCSGAppItem *app;
@end

@implementation LCSGAppDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-30]
    ]];

    // Header Row
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.spacing = 14;
    header.alignment = UIStackViewAlignmentCenter;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = 16;
    iconView.layer.masksToBounds = YES;
    iconView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    iconView.image = [UIImage systemImageNamed:@"app.fill"];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [iconView.widthAnchor constraintEqualToConstant:68].active = YES;
    [iconView.heightAnchor constraintEqualToConstant:68].active = YES;
    if (self.app.iconURL.length > 0) {
        [[LCSGImageLoader shared] loadImageURL:self.app.iconURL completion:^(UIImage *image, NSString *u) {
            if (image) iconView.image = image;
        }];
    }

    UIStackView *titleCol = [[UIStackView alloc] init];
    titleCol.axis = UILayoutConstraintAxisVertical;
    titleCol.spacing = 4;

    UILabel *nameLbl = [[UILabel alloc] init];
    nameLbl.text = self.app.name;
    nameLbl.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    nameLbl.numberOfLines = 2;

    UILabel *subLbl = [[UILabel alloc] init];
    NSString *detailSubtitle = [NSString stringWithFormat:@"%@ · %@", self.app.developerName.length > 0 ? self.app.developerName : self.app.sourceName, self.app.bundleIdentifier];
    NSString *installStatusText = LCSGInstallStatusText(self.app);
    subLbl.text = installStatusText.length > 0 ? [NSString stringWithFormat:@"%@ · %@", detailSubtitle, installStatusText] : detailSubtitle;
    subLbl.font = [UIFont systemFontOfSize:12];
    subLbl.textColor = [UIColor secondaryLabelColor];
    subLbl.numberOfLines = 2;

    [titleCol addArrangedSubview:nameLbl];
    [titleCol addArrangedSubview:subLbl];

    [header addArrangedSubview:iconView];
    [header addArrangedSubview:titleCol];
    [stack addArrangedSubview:header];

    // Primary Install Button + Copy Link Button
    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 10;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *installBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    NSString *btnTitle = self.app.version.length > 0 ? [NSString stringWithFormat:@"安装 v%@", self.app.version] : @"立即安装";
    [installBtn setTitle:btnTitle forState:UIControlStateNormal];
    [installBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    installBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    installBtn.backgroundColor = LCSGColorFromHex(self.app.tintColorHex) ?: [UIColor systemBlueColor];
    installBtn.layer.cornerRadius = 12;
    [installBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [installBtn addTarget:self action:@selector(tapInstallLatest) forControlEvents:UIControlEventTouchUpInside];

    UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [copyBtn setTitle:@"复制 IPA 直链" forState:UIControlStateNormal];
    copyBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    copyBtn.backgroundColor = [UIColor secondarySystemBackgroundColor];
    copyBtn.layer.cornerRadius = 12;
    [copyBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [copyBtn addTarget:self action:@selector(tapCopyURL) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:installBtn];
    [btnRow addArrangedSubview:copyBtn];
    [stack addArrangedSubview:btnRow];

    // Description
    NSString *descText = self.app.localizedDescription.length > 0 ? self.app.localizedDescription : self.app.subtitle;
    if (descText.length > 0) {
        UILabel *descTitle = [[UILabel alloc] init];
        descTitle.text = @"应用简介";
        descTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [stack addArrangedSubview:descTitle];

        UILabel *descLbl = [[UILabel alloc] init];
        descLbl.text = descText;
        descLbl.font = [UIFont systemFontOfSize:14];
        descLbl.textColor = [UIColor secondaryLabelColor];
        descLbl.numberOfLines = 0;
        [stack addArrangedSubview:descLbl];
    }

    // Version History
    if (self.app.versions.count > 0) {
        UILabel *verTitle = [[UILabel alloc] init];
        verTitle.text = [NSString stringWithFormat:@"可用版本 (%lu)", (unsigned long)self.app.versions.count];
        verTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [stack addArrangedSubview:verTitle];

        NSUInteger maxShow = MIN(self.app.versions.count, (NSUInteger)30);
        for (NSUInteger i = 0; i < maxShow; i++) {
            LCSGAppVersion *v = self.app.versions[i];
            UIView *row = [[UIView alloc] init];
            row.backgroundColor = [UIColor secondarySystemBackgroundColor];
            row.layer.cornerRadius = 12;
            row.translatesAutoresizingMaskIntoConstraints = NO;

            UILabel *vLbl = [[UILabel alloc] init];
            NSString *sizeStr = LCSGFormatByteSize(v.size);
            NSString *dateShort = v.date.length >= 10 ? [v.date substringToIndex:10] : (v.date ?: @"");
            vLbl.text = [NSString stringWithFormat:@"v%@  %@  %@", v.version ?: @"?", dateShort, sizeStr];
            vLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            vLbl.translatesAutoresizingMaskIntoConstraints = NO;

            UIButton *vBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [vBtn setTitle:@"安装" forState:UIControlStateNormal];
            vBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
            vBtn.tag = (NSInteger)i;
            [vBtn addTarget:self action:@selector(tapInstallVersion:) forControlEvents:UIControlEventTouchUpInside];
            vBtn.translatesAutoresizingMaskIntoConstraints = NO;

            [row addSubview:vLbl];
            [row addSubview:vBtn];
            [NSLayoutConstraint activateConstraints:@[
                [row.heightAnchor constraintEqualToConstant:44],
                [vLbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12],
                [vLbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vBtn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],
                [vBtn.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vLbl.trailingAnchor constraintLessThanOrEqualToAnchor:vBtn.leadingAnchor constant:-8]
            ]];
            [stack addArrangedSubview:row];
        }
    }
}

- (void)tapInstallLatest {
    [self dismissViewControllerAnimated:YES completion:^{
        [[LCSGSourceManager shared] installApp:self.app downloadURL:nil versionString:nil fromVC:nil];
    }];
}

- (void)tapInstallVersion:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx >= 0 && (NSUInteger)idx < self.app.versions.count) {
        LCSGAppVersion *version = self.app.versions[(NSUInteger)idx];
        [self dismissViewControllerAnimated:YES completion:^{
            [[LCSGSourceManager shared] installApp:self.app downloadURL:version.downloadURL versionString:version.version fromVC:nil];
        }];
    }
}

- (void)tapCopyURL {
    [UIPasteboard generalPasteboard].string = self.app.downloadURL ?: @"";
    UIAlertController *ok = [UIAlertController alertControllerWithTitle:@"已复制" message:self.app.downloadURL preferredStyle:UIAlertControllerStyleAlert];
    [ok addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ok animated:YES completion:nil];
}

@end

#pragma mark - IPA Export Controller

@interface LCSGExportViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, copy) NSArray<LCSGAppItem *> *apps;
@property (nonatomic, copy) NSArray<LCSGAppItem *> *initialApps;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *actionBarView;
@property (nonatomic, strong) UIAlertController *progressAlert;
@property (nonatomic, strong) UIView *batchProgressBar;
@property (nonatomic, strong) UIButton *installAllButton;
@property (nonatomic, strong) UIButton *selectAllButton;
@property (nonatomic, strong) UIButton *shareReadyButton;
@property (nonatomic, strong) UIButton *clearSelectedButton;
@property (nonatomic, copy) NSArray *pendingInstallURLs;
@property (nonatomic, strong) NSMutableIndexSet *selectedRows;
@property (nonatomic, strong) UILabel *diagnosticLabel;
@end

@implementation LCSGExportViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"IPA 导出";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.rowHeight = 64;
    self.tableView.estimatedRowHeight = 64;
    self.tableView.hidden = NO;
    self.tableView.alpha = 1.0;
    self.tableView.backgroundView = nil;
    self.tableView.backgroundColor = [UIColor systemBackgroundColor];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.tableView];
    self.selectedRows = [NSMutableIndexSet indexSet];

    UIView *actionBar = [[UIView alloc] init];
    actionBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.actionBarView = actionBar;
    [self.view addSubview:actionBar];

    UIStackView *primaryRow = [self actionRow];
    UIStackView *secondaryRow = [self actionRow];

    UIButton *downloadAll = [self makeActionButtonWithTitle:@"下载全部" action:@selector(tapDownloadAll) color:[UIColor systemBlueColor]];
    self.installAllButton = [self makeActionButtonWithTitle:@"安装全部" action:@selector(tapInstallAll) color:[UIColor systemBlueColor]];
    self.selectAllButton = [self makeActionButtonWithTitle:@"全选" action:@selector(tapSelectAll) color:[UIColor secondaryLabelColor]];
    self.shareReadyButton = [self makeActionButtonWithTitle:@"一键分享" action:@selector(tapShareReady) color:[UIColor secondaryLabelColor]];
    self.clearSelectedButton = [self makeActionButtonWithTitle:@"删除所选" action:@selector(tapClearSelected) color:[UIColor systemRedColor]];

    [primaryRow addArrangedSubview:downloadAll];
    [primaryRow addArrangedSubview:self.installAllButton];
    [secondaryRow addArrangedSubview:self.selectAllButton];
    [secondaryRow addArrangedSubview:self.shareReadyButton];
    [secondaryRow addArrangedSubview:self.clearSelectedButton];

    UIStackView *actionStack = [[UIStackView alloc] initWithArrangedSubviews:@[primaryRow, secondaryRow]];
    actionStack.axis = UILayoutConstraintAxisVertical;
    actionStack.spacing = 10;
    actionStack.distribution = UIStackViewDistributionFillEqually;
    actionStack.translatesAutoresizingMaskIntoConstraints = NO;
    [actionBar addSubview:actionStack];

    self.batchProgressBar = [[UIView alloc] init];
    self.batchProgressBar.hidden = YES;
    self.batchProgressBar.translatesAutoresizingMaskIntoConstraints = NO;

    self.diagnosticLabel = [[UILabel alloc] init];
    self.diagnosticLabel.font = [UIFont systemFontOfSize:12];
    self.diagnosticLabel.textColor = [UIColor secondaryLabelColor];
    self.diagnosticLabel.textAlignment = NSTextAlignmentCenter;
    self.diagnosticLabel.numberOfLines = 0;
    self.diagnosticLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.diagnosticLabel.hidden = YES;

    [self.view addSubview:self.batchProgressBar];
    [self.view addSubview:self.diagnosticLabel];

    [NSLayoutConstraint activateConstraints:@[
        [actionBar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [actionBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14],
        [actionBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14],
        [actionBar.heightAnchor constraintEqualToConstant:100],
        [actionStack.topAnchor constraintEqualToAnchor:actionBar.topAnchor],
        [actionStack.leadingAnchor constraintEqualToAnchor:actionBar.leadingAnchor],
        [actionStack.trailingAnchor constraintEqualToAnchor:actionBar.trailingAnchor],
        [actionStack.bottomAnchor constraintEqualToAnchor:actionBar.bottomAnchor],
        [self.batchProgressBar.topAnchor constraintEqualToAnchor:actionBar.bottomAnchor constant:8],
        [self.batchProgressBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14],
        [self.batchProgressBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14],
        [self.diagnosticLabel.topAnchor constraintEqualToAnchor:self.batchProgressBar.bottomAnchor constant:8],
        [self.diagnosticLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [self.diagnosticLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16]
    ]];
}

- (UIStackView *)actionRow {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.distribution = UIStackViewDistributionFillEqually;
    row.alignment = UIStackViewAlignmentFill;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    return row;
}

- (UIButton *)makeActionButtonWithTitle:(NSString *)title action:(SEL)action color:(UIColor *)color {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [button setTitleColor:color forState:UIControlStateNormal];
    button.backgroundColor = [color colorWithAlphaComponent:0.12];
    button.layer.cornerRadius = 10;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintEqualToConstant:44].active = YES;
    return button;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat top = CGRectGetMaxY(self.actionBarView.frame) + 8.0;
    self.tableView.frame = CGRectMake(0.0, top, self.view.bounds.size.width, self.view.bounds.size.height - top);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadExportApps];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf reloadExportApps];
    });
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self reloadExportApps];
}

- (NSSet<NSString *> *)hiddenIdentitiesForApp:(LCSGAppItem *)app {
    NSMutableSet<NSString *> *identities = [NSMutableSet set];
    if (app.bundleIdentifier.length > 0) [identities addObject:[app.bundleIdentifier lowercaseString]];
    if (app.name.length > 0) [identities addObject:[app.name lowercaseString]];
    return identities;
}

- (NSString *)hiddenExportAppsFilePath {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *directory = [documents stringByAppendingPathComponent:@"LCSourceGrid/ExportedIPAs"];
    return [directory stringByAppendingPathComponent:@"hidden-export-apps.plist"];
}

- (NSMutableSet<NSString *> *)hiddenExportAppIdentities {
    NSMutableSet<NSString *> *hidden = [NSMutableSet set];
    NSArray<NSString *> *defaultsList = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGHiddenExportAppsKey] ?: @[];
    [hidden addObjectsFromArray:defaultsList];
    NSArray<NSString *> *fileList = [NSArray arrayWithContentsOfFile:[self hiddenExportAppsFilePath]];
    if (fileList) [hidden addObjectsFromArray:fileList];
    return hidden;
}

- (void)hideExportApps:(NSArray<LCSGAppItem *> *)apps {
    NSMutableSet<NSString *> *hidden = [self hiddenExportAppIdentities];
    for (LCSGAppItem *app in apps) {
        [hidden addObjectsFromArray:[[self hiddenIdentitiesForApp:app] allObjects]];
    }
    NSArray<NSString *> *saved = [hidden allObjects];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:saved forKey:kLCSGHiddenExportAppsKey];
    [defaults synchronize];
    NSString *directory = [[self hiddenExportAppsFilePath] stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    [saved writeToFile:[self hiddenExportAppsFilePath] atomically:YES];
}

- (void)reloadExportApps {
    NSArray<LCSGSourceRepo *> *repos = [LCSGSourceManager shared].repos;
    NSMutableArray<LCSGAppItem *> *allRepoApps = [NSMutableArray array];
    for (LCSGSourceRepo *repo in repos) [allRepoApps addObjectsFromArray:repo.apps ?: @[]];
    NSArray<LCSGAppItem *> *pendingUpdateApps = [[LCSGUpdateTracker shared] pendingAppsFromRepos:repos];

    NSMutableArray<LCSGAppItem *> *baseApps = [NSMutableArray array];
    if (self.initialApps.count > 0) [baseApps addObjectsFromArray:self.initialApps];
    if (pendingUpdateApps.count > 0) [baseApps addObjectsFromArray:pendingUpdateApps];
    if (allRepoApps.count > 0) [baseApps addObjectsFromArray:allRepoApps];

    NSMutableSet<NSString *> *hiddenIdentities = [self hiddenExportAppIdentities];
    NSMutableArray<LCSGAppItem *> *exportApps = [NSMutableArray array];
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    for (LCSGAppItem *app in baseApps) {
        if (app.installStatus != LCSGInstallStatusOutdated) continue;
        if ([hiddenIdentities intersectsSet:[self hiddenIdentitiesForApp:app]]) continue;
        NSString *identity = app.bundleIdentifier.length > 0 ? app.bundleIdentifier : app.name;
        NSString *key = [NSString stringWithFormat:@"%@|%@", identity, app.version ?: @""];
        if (key.length > 0) {
            if ([seenKeys containsObject:key]) continue;
            [seenKeys addObject:key];
        }
        [exportApps addObject:app];
    }
    for (LCSGAppItem *app in [[LCSGExporter shared] readyAppItemsFromExportedIPAs]) {
        if ([hiddenIdentities intersectsSet:[self hiddenIdentitiesForApp:app]]) continue;
        NSString *identity = app.bundleIdentifier.length > 0 ? app.bundleIdentifier : app.name;
        NSString *key = [NSString stringWithFormat:@"%@|%@", identity, app.version ?: @""];
        if (key.length > 0 && ![seenKeys containsObject:key]) {
            [seenKeys addObject:key];
            [exportApps addObject:app];
        }
    }
    [[LCSGExporter shared] restoreReadyStateForApps:exportApps];
    self.apps = exportApps;
    [self.selectedRows removeAllIndexes];
    self.pendingInstallURLs = [self loadPendingInstallURLs];
    [self updateInstallButtonTitle];
    [self updateSelectAllButtonTitle];
    [self updateShareButtonTitle];
    [self.tableView reloadData];

    if (self.pendingInstallURLs.count > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self installNextPending];
        });
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.apps.count;
}

- (UIContextualAction *)deleteExportActionForRowAtIndexPath:(NSIndexPath *)indexPath {
    LCSGAppItem *app = self.apps[(NSUInteger)indexPath.row];
    UIContextualAction *action = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                          title:@"删除"
                                                                        handler:^(UIContextualAction * _Nonnull contextualAction, UIView * _Nonnull sourceView, void (^ _Nonnull completionHandler)(BOOL)) {
        [self hideExportApps:@[app]];
        [[LCSGExporter shared] deleteSavedFileForApp:app];
        NSMutableArray *apps = [NSMutableArray arrayWithArray:self.apps];
        [apps removeObjectAtIndex:indexPath.row];
        self.apps = apps;
        [self.tableView deleteRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
        completionHandler(YES);
    }];
    action.backgroundColor = [UIColor systemRedColor];
    return action;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    return [UISwipeActionsConfiguration configurationWithActions:@[[self deleteExportActionForRowAtIndexPath:indexPath]]];
}

- (UIContextualAction *)shareExportActionForRowAtIndexPath:(NSIndexPath *)indexPath {
    LCSGAppItem *app = self.apps[(NSUInteger)indexPath.row];
    UIContextualAction *action = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                          title:@"分享"
                                                                        handler:^(UIContextualAction * _Nonnull contextualAction, UIView * _Nonnull sourceView, void (^ _Nonnull completionHandler)(BOOL)) {
        NSURL *fileURL = [[LCSGExporter shared] savedFileURLForApp:app];
        if (!fileURL) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"IPA 文件不存在" message:@"请先下载这个 App 的 IPA，再进行分享。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            completionHandler(YES);
            return;
        }

        UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
        activity.popoverPresentationController.sourceView = self.tableView;
        activity.popoverPresentationController.sourceRect = self.tableView.bounds;
        [self presentViewController:activity animated:YES completion:^{
            completionHandler(YES);
        }];
    }];
    action.backgroundColor = [UIColor systemBlueColor];
    return action;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    return [UISwipeActionsConfiguration configurationWithActions:@[[self shareExportActionForRowAtIndexPath:indexPath]]];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self.selectedRows containsIndex:indexPath.row]) {
        [self.selectedRows removeIndex:indexPath.row];
    } else {
        [self.selectedRows addIndex:indexPath.row];
    }
    [self updateSelectAllButtonTitle];
    [self updateShareButtonTitle];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellIdentifier = @"ExportCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellIdentifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellIdentifier];
    }

    LCSGAppItem *app = self.apps[(NSUInteger)indexPath.row];
    NSString *appTitle = app.name.length > 0 ? app.name : app.bundleIdentifier;
    BOOL selected = [self.selectedRows containsIndex:indexPath.row];
    cell.textLabel.text = selected ? [@"✓ " stringByAppendingString:appTitle] : appTitle;
    NSMutableArray<NSString *> *rowParts = [NSMutableArray array];
    BOOL versionsMatch = app.installedVersion.length > 0 && app.version.length > 0 &&
        [app.installedVersion isEqualToString:app.version];
    if (app.installedVersion.length > 0) {
        if (versionsMatch) {
            [rowParts addObject:@"已安装"];
        } else {
            [rowParts addObject:[NSString stringWithFormat:@"v%@", app.installedVersion]];
            [rowParts addObject:@"已安装"];
        }
    }
    if (app.installedVersion.length > 0 && app.version.length > 0 && !versionsMatch) {
        [rowParts addObject:[NSString stringWithFormat:@"可更新 v%@", app.version]];
    }
    NSString *exportDetail = [[LCSGExporter shared] detailTextForApp:app];
    if (exportDetail.length > 0) [rowParts addObject:exportDetail];
    cell.detailTextLabel.text = [rowParts componentsJoinedByString:@" · "];
    cell.accessoryView = nil;

    for (UIView *subview in cell.contentView.subviews) {
        if (subview.tag >= 1000) [subview removeFromSuperview];
    }

    NSURL *savedFileURL = [[LCSGExporter shared] savedFileURLForApp:app];
    LCSGExportState state = savedFileURL ? LCSGExportStateReady : [[LCSGExporter shared] stateForApp:app];
    if (state == LCSGExportStateDownloading) {
        double progress = [[LCSGExporter shared] progressForApp:app];
        cell.detailTextLabel.text = [cell.detailTextLabel.text stringByAppendingFormat:@" · %.0f%%", progress * 100.0];
        UIProgressView *progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        progressView.tag = 1001;
        progressView.progress = progress;
        [cell.contentView addSubview:progressView];

        UILabel *percentLabel = [[UILabel alloc] init];
        percentLabel.tag = 1002;
        percentLabel.text = [NSString stringWithFormat:@"%.0f%%", progress * 100.0];
        percentLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        percentLabel.textColor = [UIColor secondaryLabelColor];
        percentLabel.textAlignment = NSTextAlignmentRight;
        [cell.contentView addSubview:percentLabel];

        [NSLayoutConstraint activateConstraints:@[
            [progressView.leadingAnchor constraintEqualToAnchor:cell.contentView.layoutMarginsGuide.leadingAnchor],
            [progressView.trailingAnchor constraintEqualToAnchor:percentLabel.leadingAnchor constant:-6],
            [progressView.topAnchor constraintEqualToAnchor:cell.detailTextLabel.bottomAnchor constant:5],
            [progressView.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-6],
            [progressView.heightAnchor constraintEqualToConstant:3],
            [percentLabel.trailingAnchor constraintEqualToAnchor:cell.contentView.layoutMarginsGuide.trailingAnchor],
            [percentLabel.centerYAnchor constraintEqualToAnchor:progressView.centerYAnchor]
        ]];
    }

    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tag = indexPath.row;
    button.frame = CGRectMake(0, 0, 64, 32);

    if (state == LCSGExportStateReady) {
        UIButton *installButton = [UIButton buttonWithType:UIButtonTypeSystem];
        installButton.tag = indexPath.row;
        [installButton setTitle:@"安装" forState:UIControlStateNormal];
        [installButton addTarget:self action:@selector(tapInstallReady:) forControlEvents:UIControlEventTouchUpInside];

        UIButton *shareButton = [UIButton buttonWithType:UIButtonTypeSystem];
        shareButton.tag = indexPath.row;
        [shareButton setTitle:@"分享" forState:UIControlStateNormal];
        [shareButton addTarget:self action:@selector(tapShareApp:) forControlEvents:UIControlEventTouchUpInside];

        UIStackView *actionStack = [[UIStackView alloc] initWithArrangedSubviews:@[installButton, shareButton]];
        actionStack.axis = UILayoutConstraintAxisHorizontal;
        actionStack.spacing = 10.0;
        actionStack.frame = CGRectMake(0, 0, 128, 32);
        cell.accessoryView = actionStack;
    } else {
        BOOL downloading = (state == LCSGExportStateDownloading);
        [button setTitle:downloading ? @"下载中" : @"下载" forState:UIControlStateNormal];
        [button addTarget:self action:@selector(tapDownloadApp:) forControlEvents:UIControlEventTouchUpInside];
        button.enabled = !downloading;
        cell.accessoryView = button;
    }
    return cell;
}

- (void)tapDownloadApp:(UIButton *)sender {
    [self startDownloadApp:self.apps[(NSUInteger)sender.tag]];
}

- (void)startDownloadApp:(LCSGAppItem *)app {
    self.progressAlert = [UIAlertController alertControllerWithTitle:@"正在下载 IPA"
                                                             message:[NSString stringWithFormat:@"%@\n0%%", app.name ?: @""]
                                                      preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [self.progressAlert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction * _Nonnull action) {
        [[LCSGExporter shared] cancelDownloadApp:app];
        [weakSelf.tableView reloadData];
    }]];
    [self presentViewController:self.progressAlert animated:YES completion:nil];

    [[LCSGExporter shared] downloadApp:app progress:^(double progress, long long bytesWritten, long long expectedBytes) {
        NSString *status = expectedBytes > 0 ? [NSString stringWithFormat:@"%.0f%%", progress * 100.0] : LCSGFormatByteSize(bytesWritten);
        weakSelf.progressAlert.message = [NSString stringWithFormat:@"%@\n%@", app.name ?: @"", status];
    } completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.progressAlert dismissViewControllerAnimated:YES completion:^{
                [weakSelf.tableView reloadData];
                [weakSelf promptInstallApp:app];
            }];
        });
    }];
}

- (void)tapInstallReady:(UIButton *)sender {
    [self promptInstallApp:self.apps[(NSUInteger)sender.tag]];
}

- (void)promptInstallApp:(LCSGAppItem *)app {
    NSURL *fileURL = [[LCSGExporter shared] savedFileURLForApp:app];
    if (!fileURL) return;

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"IPA 已下载"
                                                                 message:[NSString stringWithFormat:@"是否现在安装 %@？", app.name ?: app.bundleIdentifier ?: @""]
                                                          preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"安装" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [self openInstallURLForFileURL:fileURL];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
    [[self topmostViewController] presentViewController:alert animated:YES completion:nil];
}

- (void)openInstallURLForFileURL:(NSURL *)fileURL {
    NSURLComponents *components = [NSURLComponents componentsWithString:@"livecontainer://install"];
    components.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:fileURL.absoluteString]];
    NSURL *installURL = components.URL;
    if (installURL) {
        [[UIApplication sharedApplication] openURL:installURL options:@{} completionHandler:nil];
    }
}

- (NSArray *)fileURLsFromReadyApps:(NSArray *)apps {
    NSMutableArray *fileURLs = [NSMutableArray array];
    for (LCSGAppItem *app in apps) {
        NSURL *fileURL = [[LCSGExporter shared] savedFileURLForApp:app];
        if (fileURL) [fileURLs addObject:fileURL];
    }
    return fileURLs;
}

- (void)savePendingInstallURLs {
    NSMutableArray *paths = [NSMutableArray array];
    for (NSURL *fileURL in self.pendingInstallURLs) {
        if (fileURL.path) [paths addObject:fileURL.path];
    }
    LCSGSetPendingInstallPaths(paths);
}

- (NSArray *)loadPendingInstallURLs {
    NSArray *paths = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGPendingInstallKey] ?: @[];
    NSMutableArray *fileURLs = [NSMutableArray array];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *path in paths) {
        NSURL *fileURL = [NSURL fileURLWithPath:path];
        if ([fileManager fileExistsAtPath:fileURL.path]) [fileURLs addObject:fileURL];
    }
    return fileURLs;
}

- (void)updateInstallButtonTitle {
    NSString *installTitle = LCSGPendingInstallPaths().count > 0 ? @"继续安装" : @"安装全部";
    [self.installAllButton setTitle:installTitle forState:UIControlStateNormal];
}

- (void)updateSelectAllButtonTitle {
    NSUInteger selectedCount = self.selectedRows.count;
    NSUInteger totalCount = self.apps.count;
    NSString *title = [NSString stringWithFormat:@"全选 %lu/%lu", (unsigned long)selectedCount, (unsigned long)totalCount];
    [self.selectAllButton setTitle:title forState:UIControlStateNormal];
}

- (NSUInteger)readyAppCount {
    LCSGExporter *exporter = [LCSGExporter shared];
    NSUInteger readyCount = 0;
    for (LCSGAppItem *app in self.apps) {
        NSURL *savedFileURL = [exporter savedFileURLForApp:app];
        LCSGExportState state = savedFileURL ? LCSGExportStateReady : [exporter stateForApp:app];
        if (state == LCSGExportStateReady) readyCount += 1;
    }
    return readyCount;
}

- (NSArray<LCSGAppItem *> *)selectedApps {
    NSMutableArray<LCSGAppItem *> *selectedApps = [NSMutableArray array];
    [self.selectedRows enumerateIndexesUsingBlock:^(NSUInteger row, BOOL *stop) {
        if (row < self.apps.count) [selectedApps addObject:self.apps[row]];
    }];
    return selectedApps;
}

- (void)updateShareButtonTitle {
    NSUInteger selectedCount = self.selectedRows.count;
    NSUInteger totalCount = self.apps.count;
    NSString *title = [NSString stringWithFormat:@"一键分享 %lu/%lu", (unsigned long)selectedCount, (unsigned long)totalCount];
    [self.shareReadyButton setTitle:title forState:UIControlStateNormal];
}

- (void)tapInstallAll {
    NSArray *readyApps = [[LCSGExporter shared] readyAppsFromApps:self.apps];
    NSArray *fileURLs = [self fileURLsFromReadyApps:readyApps];
    if (fileURLs.count == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"暂无已下载 IPA" message:@"请先下载可更新 App 的 IPA。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"一键安装"
                                                                 message:[NSString stringWithFormat:@"将按顺序安装 %lu 个已下载 IPA。LiveContainer 会逐个打开安装流程，是否继续？", (unsigned long)fileURLs.count]
                                                          preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"继续" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        self.pendingInstallURLs = fileURLs;
        [self savePendingInstallURLs];
        [self openInstallURLForFileURL:fileURLs.firstObject];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
    [[self topmostViewController] presentViewController:alert animated:YES completion:nil];
}

- (void)installNextPending {
    NSArray<NSString *> *paths = LCSGPendingInstallPaths();
    if (paths.count == 0) {
        [self updateInstallButtonTitle];
        return;
    }

    NSMutableArray<NSString *> *remaining = [NSMutableArray arrayWithArray:paths];
    NSString *path = remaining.firstObject;
    if (remaining.count > 1) {
        [remaining removeObjectAtIndex:0];
        LCSGSetPendingInstallPaths(remaining);
        path = remaining.firstObject;
    } else {
        LCSGSetPendingInstallPaths(@[]);
    }

    NSURL *fileURL = [NSURL fileURLWithPath:path];
    [self openInstallURLForFileURL:fileURL];
    [self updateInstallButtonTitle];
}

- (UIViewController *)topmostViewController {
    UIViewController *viewController = self;
    while (viewController.presentedViewController) viewController = viewController.presentedViewController;
    return viewController;
}

- (void)tapShareApp:(UIButton *)sender {
    LCSGAppItem *app = self.apps[(NSUInteger)sender.tag];
    NSURL *fileURL = [[LCSGExporter shared] savedFileURLForApp:app];
    if (!fileURL) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"IPA 文件不存在" message:@"请重新下载这个 App 的 IPA。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
    activity.popoverPresentationController.sourceView = sender;
    [[self topmostViewController] presentViewController:activity animated:YES completion:nil];
}

- (void)tapSelectAll {
    [self.selectedRows removeAllIndexes];
    [self.selectedRows addIndexesInRange:NSMakeRange(0, self.apps.count)];
    [self updateSelectAllButtonTitle];
    [self updateShareButtonTitle];
    [self.tableView reloadData];
}

- (void)tapClearSelected {
    if (self.selectedRows.count == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"未选择项目" message:@"请先勾选要删除的 App。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    NSMutableArray<LCSGAppItem *> *selectedApps = [NSMutableArray array];
    [self.selectedRows enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL * _Nonnull stop) {
        [selectedApps addObject:self.apps[idx]];
    }];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"删除所选 IPA"
                                                                 message:[NSString stringWithFormat:@"将删除 %lu 个 IPA 的本地文件，并从导出列表隐藏，是否继续？", (unsigned long)selectedApps.count]
                                                          preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        [self hideExportApps:selectedApps];
        for (LCSGAppItem *app in selectedApps) {
            [[LCSGExporter shared] deleteSavedFileForApp:app];
        }
        NSMutableArray<LCSGAppItem *> *remaining = [NSMutableArray arrayWithArray:self.apps];
        [remaining removeObjectsInArray:selectedApps];
        self.apps = remaining;
        [self.selectedRows removeAllIndexes];
        [self.tableView reloadData];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tapDownloadAll {
    __weak typeof(self) weakSelf = self;
    NSMutableArray<LCSGAppItem *> *pendingApps = [NSMutableArray array];
    for (LCSGAppItem *app in self.apps) {
        if (![[LCSGExporter shared] savedFileURLForApp:app]) [pendingApps addObject:app];
    }

    if (pendingApps.count == 0) {
        UIViewController *presenter = [self topmostViewController];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"下载完成" message:@"所有 IPA 都已经下载到本地。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
        return;
    }

    NSUInteger total = pendingApps.count;
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    __block NSUInteger remaining = total;

    for (LCSGAppItem *app in pendingApps) {
        [[LCSGExporter shared] downloadApp:app progress:^(double progress, long long bytesWritten, long long expectedBytes) {
            [weakSelf.tableView reloadData];
        } completion:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                LCSGExportState state = [[LCSGExporter shared] stateForApp:app];
                if (state == LCSGExportStateFailed) {
                    NSString *reason = [[LCSGExporter shared] errorForApp:app] ?: @"下载失败";
                    [failures addObject:[NSString stringWithFormat:@"%@：%@", app.name ?: app.bundleIdentifier ?: @"未命名", reason]];
                }
                remaining--;
                [weakSelf.tableView reloadData];

                if (remaining == 0) {
                    if (failures.count == 0) return;
                    UIAlertController *failureAlert = [UIAlertController alertControllerWithTitle:@"部分 IPA 下载失败"
                                                                                         message:[failures componentsJoinedByString:@"\n"]
                                                                                      preferredStyle:UIAlertControllerStyleAlert];
                    [failureAlert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                    [[weakSelf topmostViewController] presentViewController:failureAlert animated:YES completion:nil];
                }
            });
        }];
    }
}

- (void)tapShareReady {
    NSArray<LCSGAppItem *> *selectedApps = [self selectedApps];
    NSArray<NSURL *> *files = [[LCSGExporter shared] readyFileURLsForApps:selectedApps];
    if (selectedApps.count == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"未选择项目" message:@"请先勾选要分享的 App。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (files.count == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"暂无已下载 IPA" message:@"所选 App 还没有下载完成，请先下载 IPA。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:files applicationActivities:nil];
    activity.popoverPresentationController.sourceView = self.installAllButton;
    activity.popoverPresentationController.sourceRect = self.installAllButton.bounds;
    [[self topmostViewController] presentViewController:activity animated:YES completion:nil];
}

@end

#pragma mark - Main Overlay Controller

@interface LCSGOverlayViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UISearchBarDelegate>
@property (nonatomic, assign) LCSGNavMode navMode;
@property (nonatomic, assign) LCSGLayoutMode layoutMode;
@property (nonatomic, assign) LCSGSortMode sortMode;
@property (nonatomic, assign) NSInteger selectedPillIndex;     // Mode A: 0 = All, 1..N = Repo[i-1]
@property (nonatomic, strong, nullable) LCSGSourceRepo *activeRepo; // Mode B Level 2
@property (nonatomic, copy) NSString *searchQuery;

@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIButton *backButton;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *refreshButton;
@property (nonatomic, strong) UIButton *modeButton;
@property (nonatomic, strong) UIButton *settingsButton;
@property (nonatomic, strong) UIButton *exportButton;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UICollectionView *pillCollectionView;
@property (nonatomic, strong) NSLayoutConstraint *pillHeightConstraint;
@property (nonatomic, strong) UICollectionView *mainCollectionView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIRefreshControl *refreshControl;

@property (nonatomic, strong) NSArray<LCSGAppItem *> *displayedApps;

// [PATCH] 删除自定义源
- (void)presentDeleteSourceSheetForRepo:(LCSGSourceRepo *)repo fromView:(UIView *)sourceView;
- (void)presentDeleteSourceConfirmationForURL:(NSString *)urlString displayName:(NSString *)displayName;
- (void)deleteCustomSourceURL:(NSString *)urlString;
- (void)presentDeleteCustomSourcePicker;
@end

@implementation LCSGOverlayViewController

- (instancetype)init {
    self = [super init];
    if (self) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _navMode = [ud integerForKey:kLCSGNavModeKey];
        _layoutMode = [ud integerForKey:kLCSGLayoutModeKey];
        _sortMode = [ud integerForKey:kLCSGSortModeKey];
        _selectedPillIndex = 0;
        _searchQuery = @"";
        _displayedApps = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    __weak typeof(self) weakSelf = self;
    [LCSGLocalIPAManager shared].onScanned = ^{
        [weakSelf rebuildDisplayedApps];
    };

    [self setupUI];
    [self reloadSourcesForce:NO];
}

- (void)setupUI {
    // Top Header Bar
    _topBar = [[UIView alloc] init];
    _topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_topBar];

    _backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_backButton setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    [_backButton setTitle:@" 源" forState:UIControlStateNormal];
    _backButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [_backButton addTarget:self action:@selector(tapBack) forControlEvents:UIControlEventTouchUpInside];
    _backButton.hidden = YES;
    _backButton.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = @"源 · 全部 IPA";
    _titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    _titleLabel.textColor = [UIColor labelColor];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _refreshButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_refreshButton setImage:[UIImage systemImageNamed:@"arrow.clockwise"] forState:UIControlStateNormal];
    [_refreshButton addTarget:self action:@selector(tapRefresh) forControlEvents:UIControlEventTouchUpInside];
    _refreshButton.translatesAutoresizingMaskIntoConstraints = NO;

    _modeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_modeButton setImage:[UIImage systemImageNamed:@"square.grid.2x2"] forState:UIControlStateNormal];
    [_modeButton addTarget:self action:@selector(tapCycleLayout) forControlEvents:UIControlEventTouchUpInside];
    _modeButton.translatesAutoresizingMaskIntoConstraints = NO;

    _settingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_settingsButton setImage:[UIImage systemImageNamed:@"slider.horizontal.3"] forState:UIControlStateNormal];
    [_settingsButton addTarget:self action:@selector(tapSettings) forControlEvents:UIControlEventTouchUpInside];
    _settingsButton.translatesAutoresizingMaskIntoConstraints = NO;

    _exportButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_exportButton setImage:[UIImage systemImageNamed:@"square.and.arrow.up"] forState:UIControlStateNormal];
    [_exportButton addTarget:self action:@selector(tapExport) forControlEvents:UIControlEventTouchUpInside];
    _exportButton.backgroundColor = [UIColor systemBlueColor];
    _exportButton.tintColor = [UIColor whiteColor];
    _exportButton.layer.cornerRadius = 24;
    _exportButton.layer.shadowColor = [UIColor blackColor].CGColor;
    _exportButton.layer.shadowOpacity = 0.25;
    _exportButton.layer.shadowOffset = CGSizeMake(0, 3);
    _exportButton.layer.shadowRadius = 6;
    _exportButton.translatesAutoresizingMaskIntoConstraints = NO;

    [_topBar addSubview:_backButton];
    [_topBar addSubview:_titleLabel];
    [_topBar addSubview:_refreshButton];
    [_topBar addSubview:_modeButton];
    [_topBar addSubview:_settingsButton];

    // Search Bar
    _searchBar = [[UISearchBar alloc] init];
    _searchBar.placeholder = @"搜索全部源中的 IPA 名称 / Bundle ID";
    _searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _searchBar.delegate = self;
    _searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_searchBar];

    // Top Source Pills (Mode A)
    UICollectionViewFlowLayout *pillLayout = [[UICollectionViewFlowLayout alloc] init];
    pillLayout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    pillLayout.minimumInteritemSpacing = 8;
    pillLayout.sectionInset = UIEdgeInsetsMake(0, 14, 0, 14);

    _pillCollectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:pillLayout];
    _pillCollectionView.backgroundColor = [UIColor clearColor];
    _pillCollectionView.showsHorizontalScrollIndicator = NO;
    _pillCollectionView.dataSource = self;
    _pillCollectionView.delegate = self;
    [_pillCollectionView registerClass:[LCSGPillCell class] forCellWithReuseIdentifier:@"PillCell"];
    _pillCollectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_pillCollectionView];

    // Main Collection View
    UICollectionViewFlowLayout *mainLayout = [[UICollectionViewFlowLayout alloc] init];
    mainLayout.scrollDirection = UICollectionViewScrollDirectionVertical;
    mainLayout.minimumInteritemSpacing = 10;
    mainLayout.minimumLineSpacing = 12;
    mainLayout.sectionInset = UIEdgeInsetsMake(10, 14, 110, 14);

    _mainCollectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:mainLayout];
    _mainCollectionView.backgroundColor = [UIColor clearColor];
    _mainCollectionView.alwaysBounceVertical = YES;
    _mainCollectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _mainCollectionView.dataSource = self;
    _mainCollectionView.delegate = self;
    [_mainCollectionView registerClass:[LCSGSourceCardCell class] forCellWithReuseIdentifier:@"SourceCardCell"];
    [_mainCollectionView registerClass:[LCSGAppGridCell class] forCellWithReuseIdentifier:@"AppGridCell"];
    [_mainCollectionView registerClass:[LCSGAppCardCell class] forCellWithReuseIdentifier:@"AppCardCell"];
    _mainCollectionView.translatesAutoresizingMaskIntoConstraints = NO;

    _refreshControl = [[UIRefreshControl alloc] init];
    [_refreshControl addTarget:self action:@selector(tapRefresh) forControlEvents:UIControlEventValueChanged];
    _mainCollectionView.refreshControl = _refreshControl;

    [self.view addSubview:_mainCollectionView];

    _emptyLabel = [[UILabel alloc] init];
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.numberOfLines = 0;
    _emptyLabel.font = [UIFont systemFontOfSize:14];
    _emptyLabel.textColor = [UIColor secondaryLabelColor];
    _emptyLabel.hidden = YES;
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_emptyLabel];
    [self.view addSubview:_exportButton];

    _pillHeightConstraint = [_pillCollectionView.heightAnchor constraintEqualToConstant:40];

    [NSLayoutConstraint activateConstraints:@[
        [_topBar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:4],
        [_topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
        [_topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
        [_topBar.heightAnchor constraintEqualToConstant:40],

        [_backButton.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor],
        [_backButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor constant:2],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_refreshButton.leadingAnchor constant:-8],

        [_settingsButton.trailingAnchor constraintEqualToAnchor:_topBar.trailingAnchor],
        [_settingsButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_settingsButton.widthAnchor constraintEqualToConstant:34],

        [_modeButton.trailingAnchor constraintEqualToAnchor:_settingsButton.leadingAnchor constant:-6],
        [_modeButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_modeButton.widthAnchor constraintEqualToConstant:34],

        [_refreshButton.trailingAnchor constraintEqualToAnchor:_modeButton.leadingAnchor constant:-6],
        [_refreshButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_refreshButton.widthAnchor constraintEqualToConstant:34],

        [_searchBar.topAnchor constraintEqualToAnchor:_topBar.bottomAnchor constant:2],
        [_searchBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:6],
        [_searchBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-6],
        [_searchBar.heightAnchor constraintEqualToConstant:44],

        [_pillCollectionView.topAnchor constraintEqualToAnchor:_searchBar.bottomAnchor constant:2],
        [_pillCollectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_pillCollectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        _pillHeightConstraint,

        [_mainCollectionView.topAnchor constraintEqualToAnchor:_pillCollectionView.bottomAnchor constant:4],
        [_mainCollectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_mainCollectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_mainCollectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_emptyLabel.centerXAnchor constraintEqualToAnchor:_mainCollectionView.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:_mainCollectionView.centerYAnchor constant:-30],
        [_emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
        [_emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-32],

        [_exportButton.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-18],
        [_exportButton.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-128],
        [_exportButton.widthAnchor constraintEqualToConstant:48],
        [_exportButton.heightAnchor constraintEqualToConstant:48]
    ]];

    [self updateChromeState];
}

- (BOOL)isShowingSourceList {
    return (self.navMode == LCSGNavModeTwoLevel && self.activeRepo == nil && self.searchQuery.length == 0);
}

- (BOOL)isShowingLocalApps {
    return (self.navMode == LCSGNavModeFlat && self.selectedPillIndex == 2);
}

- (void)updateChromeState {
    BOOL showPills = (self.navMode == LCSGNavModeFlat);
    _pillHeightConstraint.constant = showPills ? 40 : 0;
    _pillCollectionView.hidden = !showPills;

    BOOL showBack = (self.navMode == LCSGNavModeTwoLevel && self.activeRepo != nil);
    _backButton.hidden = !showBack;
    _titleLabel.hidden = showBack;

    NSString *layoutIcon = @"square.grid.2x2";
    if (self.layoutMode == LCSGLayoutModeGrid4) layoutIcon = @"square.grid.3x3";
    else if (self.layoutMode == LCSGLayoutModeCards) layoutIcon = @"list.bullet.rectangle";
    [_modeButton setImage:[UIImage systemImageNamed:layoutIcon] forState:UIControlStateNormal];

    if (showBack) {
        [_backButton setTitle:[NSString stringWithFormat:@" %@ (%lu)", self.activeRepo.name, (unsigned long)self.displayedApps.count] forState:UIControlStateNormal];
    } else if ([self isShowingSourceList]) {
        _titleLabel.text = [NSString stringWithFormat:@"订阅源 (%lu)", (unsigned long)[LCSGSourceManager shared].repos.count];
    } else if ([self isShowingLocalApps]) {
        _titleLabel.text = [NSString stringWithFormat:@"本机应用 · 共 %lu 个 IPA", (unsigned long)self.displayedApps.count];
    } else {
        _titleLabel.text = [NSString stringWithFormat:@"源 · 共 %lu 个 IPA", (unsigned long)self.displayedApps.count];
    }
}

- (void)rebuildDisplayedApps {
    NSArray<LCSGSourceRepo *> *repos = [LCSGSourceManager shared].repos;
    NSMutableArray<LCSGAppItem *> *result = [NSMutableArray array];

    if (self.navMode == LCSGNavModeTwoLevel && self.activeRepo != nil) {
        [result addObjectsFromArray:self.activeRepo.apps ?: @[]];
    } else if (self.navMode == LCSGNavModeFlat) {
        if (self.selectedPillIndex == 1) {
            [result addObjectsFromArray:[[LCSGUpdateTracker shared] pendingAppsFromRepos:repos]];
        } else if (self.selectedPillIndex == 2) {
            [result addObjectsFromArray:[LCSGLocalIPAManager shared].apps ?: @[]];
        } else if (self.selectedPillIndex <= 0 || (NSUInteger)(self.selectedPillIndex - 3) >= repos.count) {
            for (LCSGSourceRepo *r in repos) {
                [result addObjectsFromArray:r.apps ?: @[]];
            }
        } else {
            LCSGSourceRepo *r = repos[(NSUInteger)(self.selectedPillIndex - 3)];
            [result addObjectsFromArray:r.apps ?: @[]];
        }
    } else if (self.searchQuery.length > 0) {
        // Two-level mode with active search searches across ALL repos
        for (LCSGSourceRepo *r in repos) {
            [result addObjectsFromArray:r.apps ?: @[]];
        }
    }

    // Dedup across sources (same bundleID keeps highest version); local apps untouched.
    if (![self isShowingLocalApps]) {
        result = [LCSGDedupedApps(result) mutableCopy];
    }

    // Search Filter
    if (self.searchQuery.length > 0) {
        NSString *q = self.searchQuery.lowercaseString;
        NSMutableArray<LCSGAppItem *> *filtered = [NSMutableArray array];
        for (LCSGAppItem *app in result) {
            if ([app.name.lowercaseString containsString:q] ||
                [app.bundleIdentifier.lowercaseString containsString:q] ||
                [app.subtitle.lowercaseString containsString:q] ||
                [app.sourceName.lowercaseString containsString:q]) {
                [filtered addObject:app];
            }
        }
        result = filtered;
    }

    // Sort
    if (self.sortMode == LCSGSortModeNameAsc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            return [a.name localizedCaseInsensitiveCompare:b.name];
        }];
    } else if (self.sortMode == LCSGSortModeDateDesc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            NSString *da = a.versionDate ?: @"";
            NSString *db = b.versionDate ?: @"";
            return [db compare:da];
        }];
    }

    self.displayedApps = result;
    [self updateChromeState];

    if ([self isShowingLocalApps]) {
        _emptyLabel.hidden = (self.displayedApps.count > 0);
        NSString *message = [LCSGLocalIPAManager shared].errorMessage;
        _emptyLabel.text = message.length > 0 ? message : @"尚未选择文件夹\n\n点击右上角设置按钮，选择存放本机 IPA 的文件夹";
    } else if (repos.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = @"未自动检测到订阅源\n\n点击右上角设置按钮可「手动导入源链接」\n或查看「诊断信息」";
    } else if (![self isShowingSourceList] && self.displayedApps.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = self.searchQuery.length > 0 ? @"没有匹配的 IPA" : @"正在拉取订阅源或该源为空";
    } else {
        _emptyLabel.hidden = YES;
    }

    [_pillCollectionView reloadData];
    [_mainCollectionView reloadData];
}

- (void)reloadSourcesForce:(BOOL)force {
    __weak typeof(self) weakSelf = self;
    [[LCSGSourceManager shared] reloadAllSourcesForceNetwork:force onUpdate:^{
        [weakSelf.refreshControl endRefreshing];
        [weakSelf rebuildDisplayedApps];
    }];
}

#pragma mark - Actions

- (void)tapBack {
    self.activeRepo = nil;
    [self rebuildDisplayedApps];
}

- (void)tapRefresh {
    if ([self isShowingLocalApps]) {
        [self rescanLocalApps];
        return;
    }
    [self reloadSourcesForce:YES];
}

- (void)rescanLocalApps {
    __weak typeof(self) weakSelf = self;
    [[LCSGLocalIPAManager shared] rescanWithCompletion:^{
        [weakSelf rebuildDisplayedApps];
    }];
}

- (void)presentLocalAppActions {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"本机应用"
                                                                   message:@"选择文件夹后，IPA 只会显示在本机应用分组"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"选择 / 更换文件夹" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf presentLocalFolderPicker];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重新扫描本机 IPA" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf rescanLocalApps];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"批量安装未安装 / 可更新" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [[LCSGLocalIPAManager shared] installApps:[LCSGLocalIPAManager shared].installableApps fromViewController:weakSelf];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _exportButton;
    sheet.popoverPresentationController.sourceRect = _exportButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentLocalFolderPicker {
    [[LCSGLocalIPAManager shared] requestFolderFromViewController:self];
}

- (void)tapCycleLayout {
    self.layoutMode = (self.layoutMode + 1) % 3;
    [[NSUserDefaults standardUserDefaults] setInteger:self.layoutMode forKey:kLCSGLayoutModeKey];
    [self updateChromeState];
    [_mainCollectionView reloadData];
}

- (void)tapExport {
    if ([self isShowingLocalApps]) {
        [self presentLocalAppActions];
        return;
    }
    NSArray<LCSGAppItem *> *exportSnapshot = [self.displayedApps copy] ?: @[];
    LCSGExportViewController *exportVC = [[LCSGExportViewController alloc] init];
    exportVC.initialApps = exportSnapshot;
    exportVC.apps = exportSnapshot;
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:exportVC];
    [self presentViewController:navigation animated:YES completion:nil];
}

- (void)tapSettings {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"源视图设置 (LCSourceGrid)"
                                                                   message:@"支持一级平铺与两级进入自由切换，全量展示无截断"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    NSString *navA = (self.navMode == LCSGNavModeFlat) ? @"✓ 方案 A：顶部胶囊平铺（全部源 + 单源）" : @"方案 A：顶部胶囊平铺（全部源 + 单源）";
    NSString *navB = (self.navMode == LCSGNavModeTwoLevel) ? @"✓ 方案 B：两级进入（源卡片 -> 全部 IPA）" : @"方案 B：两级进入（源卡片 -> 全部 IPA）";

    [sheet addAction:[UIAlertAction actionWithTitle:navA style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.navMode = LCSGNavModeFlat;
        self.activeRepo = nil;
        [[NSUserDefaults standardUserDefaults] setInteger:self.navMode forKey:kLCSGNavModeKey];
        [self rebuildDisplayedApps];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:navB style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.navMode = LCSGNavModeTwoLevel;
        self.activeRepo = nil;
        [[NSUserDefaults standardUserDefaults] setInteger:self.navMode forKey:kLCSGNavModeKey];
        [self rebuildDisplayedApps];
    }]];

    NSString *sortTitle = @"排序：默认顺序";
    if (self.sortMode == LCSGSortModeDateDesc) sortTitle = @"排序：最近更新优先";
    else if (self.sortMode == LCSGSortModeNameAsc) sortTitle = @"排序：按名称 A-Z";
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"切换%@", sortTitle] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.sortMode = (self.sortMode + 1) % 3;
        [[NSUserDefaults standardUserDefaults] setInteger:self.sortMode forKey:kLCSGSortModeKey];
        [self rebuildDisplayedApps];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"手动添加 / 导入源链接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self presentAddSourceAlert];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"本机 IPA：选择 / 更换文件夹" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self presentLocalFolderPicker];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"本机 IPA：重新扫描" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self rescanLocalApps];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"本机 IPA：批量安装" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [[LCSGLocalIPAManager shared] installApps:[LCSGLocalIPAManager shared].installableApps fromViewController:self];
    }]];

    // [PATCH] 删除自定义源入口（只删插件自己加的源）
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除自定义源…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self presentDeleteCustomSourcePicker];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"查看源发现诊断信息" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *diag = [[LCSGSourceManager shared].diagnosticNotes componentsJoinedByString:@"\n"];
        if (diag.length == 0) diag = @"未发现匹配的 UserDefaults 键或本地 JSON 文件。";
        UIAlertController *dAlert = [UIAlertController alertControllerWithTitle:@"诊断信息" message:diag preferredStyle:UIAlertControllerStyleAlert];
        [dAlert addAction:[UIAlertAction actionWithTitle:@"复制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            [UIPasteboard generalPasteboard].string = diag;
        }]];
        [dAlert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:dAlert animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"清除全部更新标记" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [[LCSGUpdateTracker shared] clearAllPending];
        [self rebuildDisplayedApps];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _settingsButton;
    sheet.popoverPresentationController.sourceRect = _settingsButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentAddSourceAlert {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加订阅源 URL"
                                                                   message:@"输入 AltStore / SideStore 源 JSON 链接（支持粘贴）"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://example.com/apps.json";
        tf.keyboardType = UIKeyboardTypeURL;
        NSString *clip = [UIPasteboard generalPasteboard].string;
        if (LCSGNormalizeURL(clip)) tf.text = clip;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加并刷新" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *url = alert.textFields.firstObject.text;
        if (LCSGNormalizeURL(url)) {
            [[LCSGSourceManager shared] addCustomSourceURL:url];
            [self reloadSourcesForce:YES];
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - [PATCH] 删除自定义源

// [PATCH] 长按源卡片 / 胶囊：仅自定义源弹出红色“删除此源”，点后进入二次确认
- (void)presentDeleteSourceSheetForRepo:(LCSGSourceRepo *)repo fromView:(UIView *)sourceView {
    if (!repo || !repo.url) return;
    if (![[LCSGSourceManager shared] isCustomSourceURL:repo.url]) return; // 非自定义源不提供删除
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:repo.name ?: repo.url
                                                                   message:repo.url
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除此源" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf presentDeleteSourceConfirmationForURL:repo.url displayName:repo.name];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    UIView *anchor = sourceView ?: self.view;
    sheet.popoverPresentationController.sourceView = anchor;
    sheet.popoverPresentationController.sourceRect = anchor.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

// [PATCH] 删除二次确认弹窗：确认后才真正删除
- (void)presentDeleteSourceConfirmationForURL:(NSString *)urlString displayName:(NSString *)displayName {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return;
    if (![[LCSGSourceManager shared] isCustomSourceURL:norm]) return; // 只删自定义源
    NSString *msg = [NSString stringWithFormat:@"确定要删除此源吗？\n%@\n%@", displayName ?: norm, norm];
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"删除此源" message:msg preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf deleteCustomSourceURL:norm];
    }]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:confirm animated:YES completion:nil];
}

// [PATCH] 执行删除：只删 kLCSGCustomSourcesKey 里的自定义源，然后刷新源列表
- (void)deleteCustomSourceURL:(NSString *)urlString {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return;
    if (![[LCSGSourceManager shared] isCustomSourceURL:norm]) return;
    [[LCSGSourceManager shared] removeCustomSourceURL:norm];
    LCSGLog(@"[PATCH] Removed custom source: %@", norm);
    // 若正好看的是这个源，先回到列表 / 全部，避免指向已删的源
    if (self.activeRepo && [self.activeRepo.url isEqualToString:norm]) self.activeRepo = nil;
    if (self.navMode == LCSGNavModeFlat && self.selectedPillIndex > 0) self.selectedPillIndex = 0;
    [self reloadSourcesForce:YES];
}

// [PATCH] 设置里的“删除自定义源…”：列出插件自己加的源，点一个再确认删除
- (void)presentDeleteCustomSourcePicker {
    NSArray *custom = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGCustomSourcesKey];
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    for (id item in custom) {
        NSString *norm = LCSGNormalizeURL(LCSGString(item));
        if (norm && ![urls containsObject:norm]) [urls addObject:norm];
    }
    if (urls.count == 0) {
        UIAlertController *none = [UIAlertController alertControllerWithTitle:@"删除自定义源" message:@"当前没有插件添加的自定义源。" preferredStyle:UIAlertControllerStyleAlert];
        [none addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:none animated:YES completion:nil];
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"删除自定义源" message:@"只会删除插件自己添加的源，LiveContainer 自带的源不会动。" preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *url in urls) {
        NSString *display = url;
        for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) {
            if ([r.url isEqualToString:url]) {
                display = [NSString stringWithFormat:@"%@\n%@", r.name ?: url, url];
                break;
            }
        }
        [sheet addAction:[UIAlertAction actionWithTitle:display style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            LCSGSourceRepo *repo = nil;
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) {
                if ([r.url isEqualToString:url]) { repo = r; break; }
            }
            [self presentDeleteSourceConfirmationForURL:url displayName:repo.name];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _settingsButton;
    sheet.popoverPresentationController.sourceRect = _settingsButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - UISearchBarDelegate

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.searchQuery = searchText ?: @"";
    [self rebuildDisplayedApps];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - UICollectionViewDataSource & Delegate

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    if (collectionView == _pillCollectionView) {
        return (NSInteger)[LCSGSourceManager shared].repos.count + 3;
    }
    if ([self isShowingSourceList]) {
        return (NSInteger)[LCSGSourceManager shared].repos.count;
    }
    return (NSInteger)self.displayedApps.count;
}

- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        LCSGPillCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"PillCell" forIndexPath:indexPath];
        if (indexPath.item == 0) {
            NSMutableArray<LCSGAppItem *> *allApps = [NSMutableArray array];
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) [allApps addObjectsFromArray:r.apps ?: @[]];
            NSUInteger total = LCSGDedupedApps(allApps).count;
            [cell configureWithTitle:[NSString stringWithFormat:@"全部 (%lu)", (unsigned long)total] selected:(self.selectedPillIndex == 0)];
            cell.onLongPress = nil; // [PATCH] “全部”胶囊不可删除
        } else if (indexPath.item == 1) {
            NSInteger pending = [[LCSGUpdateTracker shared] globalPendingCount];
            [cell configureWithTitle:[NSString stringWithFormat:@"更新 (%ld)", (long)pending] selected:(self.selectedPillIndex == 1)];
            cell.onLongPress = nil;
        } else if (indexPath.item == 2) {
            NSUInteger localCount = [LCSGLocalIPAManager shared].apps.count;
            [cell configureWithTitle:[NSString stringWithFormat:@"本机应用 (%lu)", (unsigned long)localCount] selected:(self.selectedPillIndex == 2)];
            __weak typeof(self) weakSelf = self;
            cell.onLongPress = ^{
                [weakSelf presentLocalAppActions];
            };
        } else {
            LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)(indexPath.item - 3)];
            NSString *t = [NSString stringWithFormat:@"%@ (%lu)", repo.name, (unsigned long)repo.apps.count];
            [cell configureWithTitle:t selected:(self.selectedPillIndex == indexPath.item)];
            // [PATCH] 长按胶囊删除自定义源（非自定义源不弹窗）
            __weak typeof(self) weakSelf = self;
            __weak LCSGPillCell *weakCell = cell;
            cell.onLongPress = ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf presentDeleteSourceSheetForRepo:repo fromView:weakCell];
            };
        }
        return cell;
    }

    if ([self isShowingSourceList]) {
        LCSGSourceCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"SourceCardCell" forIndexPath:indexPath];
        LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)indexPath.item];
        [cell configureWithRepo:repo];
        // [PATCH] 长按源卡片删除自定义源（非自定义源不弹窗）
        __weak typeof(self) weakSelf = self;
        __weak LCSGSourceCardCell *weakCell = cell;
        cell.onLongPress = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf presentDeleteSourceSheetForRepo:repo fromView:weakCell];
        };
        return cell;
    }

    LCSGAppItem *app = self.displayedApps[(NSUInteger)indexPath.item];
    if (self.layoutMode == LCSGLayoutModeCards) {
        LCSGAppCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppCardCell" forIndexPath:indexPath];
        [cell configureWithApp:app];
        __weak typeof(self) weakSelf = self;
        cell.onInstallTap = ^{
            [[LCSGSourceManager shared] installApp:app downloadURL:nil versionString:nil fromVC:weakSelf];
        };
        return cell;
    } else {
        LCSGAppGridCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppGridCell" forIndexPath:indexPath];
        [cell configureWithApp:app];
        return cell;
    }
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)collectionViewLayout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        NSString *title = @"";
        if (indexPath.item == 0) {
            NSMutableArray<LCSGAppItem *> *allApps = [NSMutableArray array];
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) [allApps addObjectsFromArray:r.apps ?: @[]];
            NSUInteger total = LCSGDedupedApps(allApps).count;
            title = [NSString stringWithFormat:@"全部 (%lu)", (unsigned long)total];
        } else if (indexPath.item == 1) {
            NSInteger pending = [[LCSGUpdateTracker shared] globalPendingCount];
            title = [NSString stringWithFormat:@"更新 (%ld)", (long)pending];
        } else if (indexPath.item == 2) {
            NSUInteger localCount = [LCSGLocalIPAManager shared].apps.count;
            title = [NSString stringWithFormat:@"本机应用 (%lu)", (unsigned long)localCount];
        } else {
            LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)(indexPath.item - 3)];
            title = [NSString stringWithFormat:@"%@ (%lu)", repo.name, (unsigned long)repo.apps.count];
        }
        CGSize textSize = [title sizeWithAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]}];
        return CGSizeMake(ceil(textSize.width) + 28.0, 32.0);
    }

    CGFloat width = collectionView.bounds.size.width - 28.0;
    if (width < 100) width = UIScreen.mainScreen.bounds.size.width - 28.0;

    if ([self isShowingSourceList]) {
        return CGSizeMake(width, 76);
    }
    if (self.layoutMode == LCSGLayoutModeCards) {
        return CGSizeMake(width, 78);
    }
    NSInteger cols = (self.layoutMode == LCSGLayoutModeGrid4) ? 4 : 3;
    CGFloat spacing = 10.0 * (cols - 1);
    CGFloat itemW = floor((width - spacing) / cols);
    CGFloat itemH = itemW * 0.78 + 42.0;
    return CGSizeMake(itemW, itemH);
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        self.selectedPillIndex = indexPath.item;
        [self rebuildDisplayedApps];
        if (indexPath.item == 2 && [LCSGLocalIPAManager shared].apps.count == 0) {
            [self rescanLocalApps];
        }
        [collectionView scrollToItemAtIndexPath:indexPath atScrollPosition:UICollectionViewScrollPositionCenteredHorizontally animated:YES];
        return;
    }

    if ([self isShowingSourceList]) {
        LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)indexPath.item];
        self.activeRepo = repo;
        [self rebuildDisplayedApps];
        return;
    }

    LCSGAppItem *app = self.displayedApps[(NSUInteger)indexPath.item];
    LCSGAppDetailViewController *detail = [[LCSGAppDetailViewController alloc] init];
    detail.app = app;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = detail.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    [self presentViewController:detail animated:YES completion:nil];
}

@end

#pragma mark - Host Tab Observer & Floating Switcher

@interface LCSGHostCoordinator : NSObject
@property (nonatomic, weak) UITabBarController *tabBarController;
@property (nonatomic, strong) LCSGOverlayViewController *overlayVC;
@property (nonatomic, strong) UIButton *floatingToggleButton;
@property (nonatomic, strong) UIButton *continueInstallButton;
@property (nonatomic, assign) BOOL overlayActive;
+ (instancetype)shared;
- (void)start;
@end

@implementation LCSGHostCoordinator {
    NSTimer *_pollTimer;
}

+ (instancetype)shared {
    static LCSGHostCoordinator *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGHostCoordinator alloc] init];
    });
    return inst;
}

- (void)start {
    self.overlayActive = [[NSUserDefaults standardUserDefaults] boolForKey:kLCSGEnabledKey];
    LCSGLog(@"Coordinator starting (initial overlayActive=%d)", self.overlayActive);

    dispatch_async(dispatch_get_main_queue(), ^{
        self->_pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                            target:self
                                                          selector:@selector(tick)
                                                          userInfo:nil
                                                           repeats:YES];
    });
}

- (UIWindow *)activeKeyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
    return nil;
}

- (UITabBarController *)findTabBarControllerFrom:(UIViewController *)vc {
    if (!vc) return nil;
    if ([vc isKindOfClass:[UITabBarController class]]) return (UITabBarController *)vc;
    if (vc.presentedViewController) {
        UITabBarController *found = [self findTabBarControllerFrom:vc.presentedViewController];
        if (found) return found;
    }
    for (UIViewController *child in vc.childViewControllers) {
        UITabBarController *found = [self findTabBarControllerFrom:child];
        if (found) return found;
    }
    return nil;
}

- (BOOL)isSideStoreViewController:(UIViewController *)viewController {
    if (!viewController) return NO;
    NSString *className = NSStringFromClass(viewController.class);
    NSArray<NSString *> *markers = @[@"SideStore", @"AltStore", @"SourcesViewController", @"BrowseViewController", @"FeaturedViewController"];
    for (NSString *marker in markers) {
        if ([className containsString:marker]) return YES;
    }
    for (UIViewController *child in viewController.childViewControllers) {
        if ([self isSideStoreViewController:child]) return YES;
    }
    return NO;
}

- (BOOL)isSideStoreTabBarController:(UITabBarController *)tabBarController {
    NSString *className = NSStringFromClass(tabBarController.class);
    if ([className containsString:@"SideStore"] || [className containsString:@"AltStore"]) return YES;
    return [self isSideStoreViewController:tabBarController.selectedViewController];
}

- (BOOL)runningInsideBuiltinSideStore {
    if ([NSUserDefaults respondsToSelector:@selector(isSideStore)] && [NSUserDefaults isSideStore]) {
        return YES;
    }
    NSString *mainBundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    if ([mainBundlePath containsString:@"SideStoreApp.framework"]) return YES;
    for (NSBundle *framework in NSBundle.allFrameworks) {
        if ([framework.bundlePath containsString:@"SideStoreApp.framework"]) return YES;
    }
    return NO;
}

- (BOOL)isOnSourcesTab:(UITabBarController *)tbc {
    if (!tbc) return NO;
    NSString *title = (tbc.tabBar.selectedItem.title ?: tbc.selectedViewController.tabBarItem.title ?: @"").lowercaseString;
    if ([title isEqualToString:@"源"] || [title isEqualToString:@"sources"] || [title isEqualToString:@"repos"]) {
        return YES;
    }
    // LiveContainer 3.8.x has 4 tabs: 0=源, 1=App, 2=模块, 3=设置
    if (tbc.viewControllers.count >= 4 && tbc.selectedIndex == 0) {
        return YES;
    }
    return NO;
}

- (void)ensureFloatingButtonInWindow:(UIWindow *)window {
    if (!window) return;
    if (!self.floatingToggleButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.backgroundColor = [UIColor systemBlueColor];
        btn.tintColor = [UIColor whiteColor];
        btn.layer.cornerRadius = 24;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.25;
        btn.layer.shadowOffset = CGSizeMake(0, 3);
        btn.layer.shadowRadius = 6;
        [btn addTarget:self action:@selector(toggleOverlay) forControlEvents:UIControlEventTouchUpInside];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        self.floatingToggleButton = btn;
    }
    if (self.floatingToggleButton.superview != window) {
        [self.floatingToggleButton removeFromSuperview];
        [window addSubview:self.floatingToggleButton];
        [NSLayoutConstraint activateConstraints:@[
            [self.floatingToggleButton.trailingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.trailingAnchor constant:-18],
            [self.floatingToggleButton.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-68],
            [self.floatingToggleButton.widthAnchor constraintEqualToConstant:48],
            [self.floatingToggleButton.heightAnchor constraintEqualToConstant:48]
        ]];
    }
    NSString *iconName = self.overlayActive ? @"list.bullet" : @"square.grid.2x2.fill";
    [self.floatingToggleButton setImage:[UIImage systemImageNamed:iconName] forState:UIControlStateNormal];
    [window bringSubviewToFront:self.floatingToggleButton];
}

- (void)continueInstallNext {
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithArray:LCSGPendingInstallPaths()];
    if (paths.count == 0) return;

    NSString *path = paths.firstObject;
    if (paths.count > 1) {
        [paths removeObjectAtIndex:0];
        LCSGSetPendingInstallPaths(paths);
        path = paths.firstObject;
    } else {
        LCSGSetPendingInstallPaths(@[]);
    }

    NSURL *fileURL = [NSURL fileURLWithPath:path];
    if ([[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
        NSURLComponents *components = [NSURLComponents componentsWithString:@"livecontainer://install"];
        components.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:fileURL.absoluteString]];
        NSURL *installURL = components.URL;
        if (installURL) {
            [[UIApplication sharedApplication] openURL:installURL options:@{} completionHandler:nil];
        }
    }
}

- (void)ensureContinueInstallButtonInWindow:(UIWindow *)window {
    if (!window) return;
    if (!self.continueInstallButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.backgroundColor = [UIColor systemGreenColor];
        btn.tintColor = [UIColor whiteColor];
        [btn setTitle:@"继续安装" forState:UIControlStateNormal];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        btn.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
        btn.layer.cornerRadius = 22;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.25;
        btn.layer.shadowOffset = CGSizeMake(0, 3);
        btn.layer.shadowRadius = 6;
        [btn addTarget:self action:@selector(continueInstallNext) forControlEvents:UIControlEventTouchUpInside];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        self.continueInstallButton = btn;
    }

    if (self.continueInstallButton.superview != window) {
        [self.continueInstallButton removeFromSuperview];
        [window addSubview:self.continueInstallButton];
        [NSLayoutConstraint activateConstraints:@[
            [self.continueInstallButton.trailingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.trailingAnchor constant:-18],
            [self.continueInstallButton.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-128],
            [self.continueInstallButton.heightAnchor constraintEqualToConstant:44]
        ]];
    }

    NSUInteger pendingCount = LCSGPendingInstallPaths().count;
    NSString *title = pendingCount > 1 ? [NSString stringWithFormat:@"继续安装 · %lu", (unsigned long)pendingCount] : @"继续安装";
    [self.continueInstallButton setTitle:title forState:UIControlStateNormal];
    self.continueInstallButton.hidden = (pendingCount == 0);
    [window bringSubviewToFront:self.continueInstallButton];
}

- (void)mountOverlayOnTabBarController:(UITabBarController *)tbc {
    UIViewController *targetVC = tbc.selectedViewController;
    if (!targetVC) return;

    if (!self.overlayVC) {
        self.overlayVC = [[LCSGOverlayViewController alloc] init];
    }

    if (self.overlayVC.parentViewController != targetVC) {
        [self.overlayVC willMoveToParentViewController:nil];
        [self.overlayVC.view removeFromSuperview];
        [self.overlayVC removeFromParentViewController];

        [targetVC addChildViewController:self.overlayVC];
        self.overlayVC.view.frame = targetVC.view.bounds;
        self.overlayVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [targetVC.view addSubview:self.overlayVC.view];
        [self.overlayVC didMoveToParentViewController:targetVC];
    }
    self.overlayVC.view.hidden = NO;
    [targetVC.view bringSubviewToFront:self.overlayVC.view];
}

- (void)hideOverlay {
    if (self.overlayVC) {
        self.overlayVC.view.hidden = YES;
    }
}

- (void)toggleOverlay {
    self.overlayActive = !self.overlayActive;
    [[NSUserDefaults standardUserDefaults] setBool:self.overlayActive forKey:kLCSGEnabledKey];
    [[NSUserDefaults standardUserDefaults] synchronize];

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    [self tick];
}

- (void)tick {
    @try {
        UIWindow *window = [self activeKeyWindow];
        if (!window) return;

        UITabBarController *tbc = self.tabBarController;
        if (!tbc || tbc.view.window != window) {
            tbc = [self findTabBarControllerFrom:window.rootViewController];
            self.tabBarController = tbc;
        }
        if (!tbc) return;

        BOOL sideStore = [self runningInsideBuiltinSideStore] || [self isSideStoreTabBarController:tbc];
        BOOL onSources = !sideStore && [self isOnSourcesTab:tbc];
        BOOL hasModal = (tbc.presentedViewController != nil || self.overlayVC.presentedViewController != nil);

        [self ensureFloatingButtonInWindow:window];
        [self ensureContinueInstallButtonInWindow:window];
        self.floatingToggleButton.hidden = (!onSources || hasModal);
        self.continueInstallButton.hidden = (sideStore || LCSGPendingInstallPaths().count == 0 || hasModal);

        if (onSources && self.overlayActive) {
            [self mountOverlayOnTabBarController:tbc];
        } else {
            [self hideOverlay];
        }
    } @catch (NSException *exception) {
        NSLog(@"[LCSourceGrid] coordinator tick failed: %@", exception.reason);
    }
}

@end

#pragma mark - Entry Point

__attribute__((constructor))
static void LCSGInit(void) {
    @autoreleasepool {
        // Host gate: only run inside LiveContainer host process, never inside guest apps or built-in SideStore
        if (!NSClassFromString(@"LCSharedUtils")) {
            return;
        }
        NSString *guestAppId = [NSUserDefaults lcGuestAppId];
        if (guestAppId.length > 0) {
            return;
        }
        if ([NSUserDefaults respondsToSelector:@selector(isSideStore)] && [NSUserDefaults isSideStore]) {
            return;
        }
        NSString *mainBundlePath = NSBundle.mainBundle.bundlePath ?: @"";
        if ([mainBundlePath containsString:@"SideStoreApp.framework"]) {
            return;
        }
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        LCSGLog(@"Loaded inside LiveContainer %@ (%@)",
                info[@"CFBundleShortVersionString"] ?: @"?",
                info[@"CFBundleVersion"] ?: @"?");
        [[LCSGHostCoordinator shared] start];
    }
}
