#import "SpectacleUpdateController.h"

#import <CommonCrypto/CommonDigest.h>
#import <stdlib.h>

#import "SpectaclePermissionsManager.h"
#import "SpectacleUtilities.h"

NSString * const SpectacleUpdateControllerDidChangeStateNotification = @"SpectacleUpdateControllerDidChangeStateNotification";

static NSString * const SpectacleAutoUpdateDefaultsKey = @"AutomaticallyCheckForUpdates";
static NSString * const SpectacleLastUpdateCheckDefaultsKey = @"LastUpdateCheckDate";
static NSString * const SpectacleSkippedVersionDefaultsKey = @"SkippedUpdateVersion";

static NSString * const SpectacleGitHubLatestReleaseAPI = @"https://api.github.com/repos/streetdogg/spectacle/releases/latest";
static NSString * const SpectacleGitHubReleasesPageURL = @"https://github.com/streetdogg/spectacle/releases";
static NSString * const SpectacleUpdatesTempFolderName = @"SpectacleUpdates";

static const NSTimeInterval SpectacleAutomaticCheckInterval = 24 * 60 * 60; // 24 hours
static const NSTimeInterval SpectacleLaunchCheckCooldown = 60 * 60;         // 1 hour
static const NSTimeInterval SpectacleRequestTimeout = 20.0;
static const NSTimeInterval SpectacleProgressThrottleInterval = 0.08;
static const NSUInteger SpectacleStreamChunkSize = 65536;                   // 64 KiB
static const NSInteger SpectacleAppleScriptUserCanceledCode = -128;

static BOOL SpectacleIsAllASCIIDigits(NSString *string)
{
  if (string.length == 0) {
    return NO;
  }
  for (NSUInteger i = 0; i < string.length; i++) {
    unichar c = [string characterAtIndex:i];
    if (c < '0' || c > '9') {
      return NO;
    }
  }
  return YES;
}

static BOOL SpectacleIsValidSHA256Hex(NSString *string)
{
  if (string.length != 64) {
    return NO;
  }
  for (NSUInteger i = 0; i < 64; i++) {
    unichar c = [string characterAtIndex:i];
    BOOL isHex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
    if (!isHex) {
      return NO;
    }
  }
  return YES;
}

static NSString *SpectacleTCCResetSnippet(NSArray<NSString *> *tccServices)
{
  NSMutableString *snippet = [NSMutableString string];
  for (NSString *service in tccServices) {
    if (service.length == 0 || [service caseInsensitiveCompare:@"All"] == NSOrderedSame) {
      continue;
    }
    NSString *quotedService = [SpectacleUpdateController shellQuote:service];
    [snippet appendFormat:@"tccutil reset %@ \"$BUNDLE_ID\" 2>/dev/null || true\n", quotedService];
  }
  return [snippet copy];
}

#pragma mark - SpectacleSemVer

@implementation SpectacleSemVer

+ (instancetype)parse:(NSString *)versionString
{
  if (![versionString isKindOfClass:[NSString class]]) {
    return nil;
  }

  NSString *trimmed = [versionString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (trimmed.length == 0) {
    return nil;
  }

  if ([trimmed hasPrefix:@"v"] || [trimmed hasPrefix:@"V"]) {
    trimmed = [trimmed substringFromIndex:1];
  }
  if (trimmed.length == 0) {
    return nil;
  }

  // Strip +build metadata first (ignored in SemVer precedence).
  NSRange plusRange = [trimmed rangeOfString:@"+"];
  if (plusRange.location != NSNotFound) {
    trimmed = [trimmed substringToIndex:plusRange.location];
  }
  if (trimmed.length == 0) {
    return nil;
  }

  NSString *corePart = trimmed;
  NSString *prereleasePart = nil;
  NSRange dashRange = [trimmed rangeOfString:@"-"];
  if (dashRange.location != NSNotFound) {
    corePart = [trimmed substringToIndex:dashRange.location];
    NSString *candidate = [trimmed substringFromIndex:(dashRange.location + 1)];
    if (candidate.length == 0) {
      return nil;
    }
    prereleasePart = candidate;
  }

  if (corePart.length == 0) {
    return nil;
  }

  NSArray<NSString *> *rawParts = [corePart componentsSeparatedByString:@"."];
  NSMutableArray<NSNumber *> *parsedParts = [NSMutableArray arrayWithCapacity:MAX(rawParts.count, (NSUInteger)3)];
  for (NSString *part in rawParts) {
    if (!SpectacleIsAllASCIIDigits(part)) {
      return nil;
    }
    long long value = strtoll(part.UTF8String, NULL, 10);
    [parsedParts addObject:@((NSInteger)value)];
  }

  return [[SpectacleSemVer alloc] initWithComponents:parsedParts prerelease:prereleasePart];
}

- (instancetype)initWithComponents:(NSArray<NSNumber *> *)components prerelease:(NSString *)prerelease
{
  if (self = [super init]) {
    _components = [components copy];
    _major = components.count > 0 ? components[0].integerValue : 0;
    _minor = components.count > 1 ? components[1].integerValue : 0;
    _patch = components.count > 2 ? components[2].integerValue : 0;
    _prerelease = [prerelease copy];
    _isPrerelease = (prerelease.length > 0);
  }
  return self;
}

- (NSComparisonResult)compare:(SpectacleSemVer *)other
{
  if (!other) {
    return NSOrderedDescending;
  }

  NSUInteger count = MAX(self.components.count, other.components.count);
  for (NSUInteger i = 0; i < count; i++) {
    NSInteger l = i < self.components.count ? self.components[i].integerValue : 0;
    NSInteger r = i < other.components.count ? other.components[i].integerValue : 0;
    if (l < r) {
      return NSOrderedAscending;
    }
    if (l > r) {
      return NSOrderedDescending;
    }
  }

  // SemVer 2.0: a pre-release version has lower precedence than a normal version.
  if (self.isPrerelease && !other.isPrerelease) {
    return NSOrderedAscending;
  }
  if (!self.isPrerelease && other.isPrerelease) {
    return NSOrderedDescending;
  }
  if (!self.isPrerelease && !other.isPrerelease) {
    return NSOrderedSame;
  }

  NSArray<NSString *> *lhsIDs = [self.prerelease componentsSeparatedByString:@"."];
  NSArray<NSString *> *rhsIDs = [other.prerelease componentsSeparatedByString:@"."];
  NSUInteger shared = MIN(lhsIDs.count, rhsIDs.count);

  for (NSUInteger i = 0; i < shared; i++) {
    NSString *l = lhsIDs[i];
    NSString *r = rhsIDs[i];
    BOOL lNumeric = SpectacleIsAllASCIIDigits(l);
    BOOL rNumeric = SpectacleIsAllASCIIDigits(r);

    if (lNumeric && rNumeric) {
      long long lv = strtoll(l.UTF8String, NULL, 10);
      long long rv = strtoll(r.UTF8String, NULL, 10);
      if (lv < rv) {
        return NSOrderedAscending;
      }
      if (lv > rv) {
        return NSOrderedDescending;
      }
    } else if (lNumeric != rNumeric) {
      // Numeric identifiers always have lower precedence than non-numeric identifiers.
      return lNumeric ? NSOrderedAscending : NSOrderedDescending;
    } else {
      NSComparisonResult lexical = [l compare:r options:NSLiteralSearch];
      if (lexical != NSOrderedSame) {
        return lexical;
      }
    }
  }

  if (lhsIDs.count < rhsIDs.count) {
    return NSOrderedAscending;
  }
  if (lhsIDs.count > rhsIDs.count) {
    return NSOrderedDescending;
  }
  return NSOrderedSame;
}

@end

#pragma mark - Models

@implementation SpectacleGitHubAsset

- (instancetype)initWithName:(NSString *)name downloadURL:(NSURL *)downloadURL size:(int64_t)size
{
  if (self = [super init]) {
    _name = [name copy];
    _downloadURL = downloadURL;
    _size = size;
  }
  return self;
}

@end

@implementation SpectacleSelectedMacAssets
@end

@implementation SpectacleGitHubRelease
@end

#pragma mark - SpectacleUpdateController

@interface SpectacleUpdateController () <NSURLSessionDataDelegate>
@end

@implementation SpectacleUpdateController
{
  NSTimer *_automaticCheckTimer;
  SpectacleUpdateState _state;
  NSString *_statusMessage;
  NSString *_lastErrorMessage;
  SpectacleGitHubRelease *_availableRelease;
  double _downloadProgress;
  int64_t _bytesReceived;
  int64_t _totalBytes;
  NSURL *_downloadedFileURL;
  BOOL _downloadedChecksumVerified;

  // Streaming download state (accessed strictly on _downloadQueue once active).
  NSOperationQueue *_downloadQueue;
  NSURLSession *_downloadSession;
  NSURLSessionDataTask *_downloadTask;
  SpectacleGitHubRelease *_activeRelease;
  SpectacleGitHubAsset *_activeAsset;
  NSString *_downloadTempRoot;
  NSURL *_downloadDestinationURL;
  NSFileHandle *_downloadFileHandle;
  NSMutableData *_downloadChunkBuffer;
  CC_SHA256_CTX _downloadSHA256Context;
  BOOL _downloadHashInitialized;
  int64_t _streamBytesReceived;
  int64_t _streamTotalBytes;
  CFAbsoluteTime _lastProgressUpdateTime;
  NSError *_downloadWriteError;
  BOOL _downloadCancelledByUser;
}

+ (instancetype)sharedController
{
  static SpectacleUpdateController *sharedInstance = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    sharedInstance = [SpectacleUpdateController new];
  });
  return sharedInstance;
}

- (instancetype)init
{
  if (self = [super init]) {
    _state = SpectacleUpdateStateIdle;
    _downloadQueue = [NSOperationQueue new];
    _downloadQueue.name = @"com.divisiblebyzero.Spectacle.UpdateDownload";
    _downloadQueue.maxConcurrentOperationCount = 1;
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = SpectacleRequestTimeout;
    _downloadSession = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:_downloadQueue];
  }
  return self;
}

- (void)dealloc
{
  [_automaticCheckTimer invalidate];
  [_downloadSession invalidateAndCancel];
}

#pragma mark - URLs & Request Helpers

+ (NSString *)latestReleaseAPIURLString
{
  return SpectacleGitHubLatestReleaseAPI;
}

+ (NSString *)releasesPageURLString
{
  return SpectacleGitHubReleasesPageURL;
}

+ (NSString *)userAgentString
{
  NSString *version = SpectacleUtilities.applicationVersion ?: @"1.0";
  return [NSString stringWithFormat:@"Spectacle-macOS/%@", version];
}

- (NSMutableURLRequest *)githubRequestForURL:(NSURL *)url acceptHeader:(NSString *)acceptHeader
{
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                         cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                     timeoutInterval:SpectacleRequestTimeout];
  if (acceptHeader.length > 0) {
    [request setValue:acceptHeader forHTTPHeaderField:@"Accept"];
  }
  [request setValue:[SpectacleUpdateController userAgentString] forHTTPHeaderField:@"User-Agent"];
  return request;
}

#pragma mark - Environment Detection

- (BOOL)isSandboxed
{
  return [SpectaclePermissionsManager isSandboxed];
}

- (BOOL)canSelfReplaceApp
{
  return !self.isSandboxed && [NSBundle.mainBundle.bundleURL.pathExtension isEqualToString:@"app"];
}

- (BOOL)isAppParentWritable
{
  NSString *parentPath = NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.path;
  return parentPath.length > 0 && [[NSFileManager defaultManager] isWritableFileAtPath:parentPath];
}

#pragma mark - Preferences & State

- (BOOL)automaticallyChecksForUpdates
{
  NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
  if ([defaults objectForKey:SpectacleAutoUpdateDefaultsKey] == nil) {
    return YES;
  }
  return [defaults boolForKey:SpectacleAutoUpdateDefaultsKey];
}

- (void)setAutomaticallyChecksForUpdates:(BOOL)automaticallyChecksForUpdates
{
  [NSUserDefaults.standardUserDefaults setBool:automaticallyChecksForUpdates forKey:SpectacleAutoUpdateDefaultsKey];
  if (automaticallyChecksForUpdates) {
    [self scheduleAutomaticCheckTimer];
  } else {
    [_automaticCheckTimer invalidate];
    _automaticCheckTimer = nil;
  }
  [self notifyStateChangedOnMainThread];
}

- (NSDate *)lastUpdateCheckDate
{
  return [NSUserDefaults.standardUserDefaults objectForKey:SpectacleLastUpdateCheckDefaultsKey];
}

- (void)setLastUpdateCheckDate:(NSDate *)date
{
  [NSUserDefaults.standardUserDefaults setObject:date forKey:SpectacleLastUpdateCheckDefaultsKey];
}

- (SpectacleUpdateState)state
{
  return _state;
}

- (BOOL)isBusy
{
  switch (_state) {
    case SpectacleUpdateStateChecking:
    case SpectacleUpdateStateDownloading:
    case SpectacleUpdateStateVerifying:
    case SpectacleUpdateStateInstalling:
      return YES;
    default:
      return NO;
  }
}

- (NSString *)statusMessage
{
  return _statusMessage;
}

- (NSString *)lastErrorMessage
{
  return _lastErrorMessage;
}

- (SpectacleGitHubRelease *)availableRelease
{
  return _availableRelease;
}

- (double)downloadProgress
{
  return _downloadProgress;
}

- (int64_t)bytesReceived
{
  return _bytesReceived;
}

- (int64_t)totalBytes
{
  return _totalBytes;
}

- (NSURL *)downloadedFileURL
{
  return _downloadedFileURL;
}

- (BOOL)downloadedChecksumVerified
{
  return _downloadedChecksumVerified;
}

- (void)transitionOnMainThread:(dispatch_block_t)mutations
{
  dispatch_block_t work = ^{
    if (mutations) {
      mutations();
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:SpectacleUpdateControllerDidChangeStateNotification
                                                        object:self];
  };
  if ([NSThread isMainThread]) {
    work();
  } else {
    dispatch_async(dispatch_get_main_queue(), work);
  }
}

- (void)notifyStateChangedOnMainThread
{
  [self transitionOnMainThread:nil];
}

- (void)setState:(SpectacleUpdateState)state statusMessage:(NSString *)message errorMessage:(NSString *)errorMessage
{
  [self transitionOnMainThread:^{
    self->_state = state;
    self->_statusMessage = [message copy];
    self->_lastErrorMessage = [errorMessage copy];
    if (state != SpectacleUpdateStateDownloading) {
      self->_downloadProgress = 0.0;
      self->_bytesReceived = 0;
      self->_totalBytes = 0;
    }
  }];
}

#pragma mark - Automatic Scheduling

- (void)startAutomaticUpdateChecksIfEnabled
{
  if (!self.automaticallyChecksForUpdates) {
    return;
  }
  [self scheduleAutomaticCheckTimer];

  NSDate *lastCheck = self.lastUpdateCheckDate;
  if (!lastCheck || [[NSDate date] timeIntervalSinceDate:lastCheck] >= SpectacleLaunchCheckCooldown) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (self.automaticallyChecksForUpdates) {
        [self checkForUpdatesInitiatedByUser:NO suppressPopup:YES];
      }
    });
  }
}

- (void)scheduleAutomaticCheckTimer
{
  [_automaticCheckTimer invalidate];
  _automaticCheckTimer = [NSTimer scheduledTimerWithTimeInterval:SpectacleAutomaticCheckInterval
                                                          target:self
                                                        selector:@selector(automaticCheckTimerFired:)
                                                        userInfo:nil
                                                         repeats:YES];
}

- (void)automaticCheckTimerFired:(NSTimer *)timer
{
  if (self.automaticallyChecksForUpdates) {
    [self checkForUpdatesInitiatedByUser:NO suppressPopup:YES];
  }
}

#pragma mark - Pure Testable Helpers

+ (NSComparisonResult)compareVersion:(NSString *)lhs toVersion:(NSString *)rhs
{
  SpectacleSemVer *l = [SpectacleSemVer parse:lhs];
  SpectacleSemVer *r = [SpectacleSemVer parse:rhs];
  if (l && r) {
    return [l compare:r];
  }
  if (l && !r) {
    return NSOrderedDescending;
  }
  if (!l && r) {
    return NSOrderedAscending;
  }
  return NSOrderedSame;
}

+ (BOOL)isVersion:(NSString *)remoteVersion newerThanVersion:(NSString *)localVersion
{
  SpectacleSemVer *remote = [SpectacleSemVer parse:remoteVersion];
  SpectacleSemVer *local = [SpectacleSemVer parse:localVersion];
  if (!remote || !local) {
    return NO;
  }
  return [remote compare:local] == NSOrderedDescending;
}

+ (NSDictionary<NSString *, NSString *> *)parseSHA256Sums:(NSString *)text
{
  if (![text isKindOfClass:[NSString class]] || text.length == 0) {
    return @{};
  }

  NSMutableDictionary<NSString *, NSString *> *table = [NSMutableDictionary dictionary];
  NSCharacterSet *horizontalWhitespace = [NSCharacterSet characterSetWithCharactersInString:@" \t"];
  NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];

  for (NSString *rawLine in lines) {
    NSString *line = [rawLine stringByTrimmingCharactersInSet:horizontalWhitespace];
    if (line.length == 0 || [line hasPrefix:@"#"]) {
      continue;
    }

    NSRange separatorRange = [line rangeOfCharacterFromSet:horizontalWhitespace];
    if (separatorRange.location == NSNotFound) {
      continue;
    }

    NSString *digest = [line substringToIndex:separatorRange.location];
    if (!SpectacleIsValidSHA256Hex(digest)) {
      continue;
    }

    NSUInteger filenameStart = separatorRange.location + separatorRange.length;
    while (filenameStart < line.length) {
      unichar c = [line characterAtIndex:filenameStart];
      if (c != ' ' && c != '\t') {
        break;
      }
      filenameStart++;
    }
    if (filenameStart >= line.length) {
      continue;
    }

    NSString *filename = [line substringFromIndex:filenameStart];
    if ([filename hasPrefix:@"*"]) {
      filename = [filename substringFromIndex:1];
    }
    filename = [filename stringByTrimmingCharactersInSet:horizontalWhitespace];
    if (filename.length == 0) {
      continue;
    }

    table[filename] = digest.lowercaseString;
  }

  return [table copy];
}

+ (NSInteger)macAssetRankForLowercaseName:(NSString *)lowerName
{
  BOOL hasMacOS = [lowerName containsString:@"macos"];
  BOOL hasPreferredArch = [lowerName containsString:@"arm64"] || [lowerName containsString:@"universal"];
  if (hasMacOS && hasPreferredArch) {
    return 4;
  }
  if (hasMacOS) {
    return 3;
  }
  if (hasPreferredArch) {
    return 2;
  }
  return 1;
}

+ (SpectacleSelectedMacAssets *)selectMacAssetsFromAssets:(NSArray<SpectacleGitHubAsset *> *)assets
{
  SpectacleSelectedMacAssets *selected = [SpectacleSelectedMacAssets new];
  NSInteger bestDMGRank = 0;
  NSInteger bestZipRank = 0;
  NSInteger bestChecksumRank = 0;

  for (SpectacleGitHubAsset *asset in assets) {
    if (![asset isKindOfClass:[SpectacleGitHubAsset class]] || asset.name.length == 0 || !asset.downloadURL) {
      continue;
    }
    NSString *lower = asset.name.lowercaseString;

    if ([lower isEqualToString:@"sha256sums.txt"]) {
      if (bestChecksumRank < 2) {
        selected.checksumAsset = asset;
        bestChecksumRank = 2;
      }
      continue;
    }
    if ([lower containsString:@"sha256"]) {
      if (bestChecksumRank < 1) {
        selected.checksumAsset = asset;
        bestChecksumRank = 1;
      }
      continue;
    }

    // Explicitly ignore iOS artifacts.
    if ([lower hasSuffix:@".ipa"] || [lower containsString:@"ios"]) {
      continue;
    }

    if ([lower hasSuffix:@".dmg"]) {
      NSInteger rank = [self macAssetRankForLowercaseName:lower];
      if (rank > bestDMGRank) {
        bestDMGRank = rank;
        selected.dmgAsset = asset;
      }
    } else if ([lower hasSuffix:@".zip"]) {
      NSInteger rank = [self macAssetRankForLowercaseName:lower];
      if (rank > bestZipRank) {
        bestZipRank = rank;
        selected.zipAsset = asset;
      }
    }
  }

  return selected;
}

+ (SpectacleGitHubRelease *)parseReleaseDictionary:(NSDictionary *)dict
{
  if (![dict isKindOfClass:[NSDictionary class]]) {
    return nil;
  }

  id draftValue = dict[@"draft"];
  if ([draftValue respondsToSelector:@selector(boolValue)] && [draftValue boolValue]) {
    return nil;
  }

  id prereleaseValue = dict[@"prerelease"];
  if ([prereleaseValue respondsToSelector:@selector(boolValue)] && [prereleaseValue boolValue]) {
    return nil;
  }

  NSString *tagName = [dict[@"tag_name"] isKindOfClass:[NSString class]] ? dict[@"tag_name"] : nil;
  if (tagName.length == 0 || ![SpectacleSemVer parse:tagName]) {
    return nil;
  }

  NSString *displayVersion = [tagName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if ([displayVersion hasPrefix:@"v"] || [displayVersion hasPrefix:@"V"]) {
    displayVersion = [displayVersion substringFromIndex:1];
  }
  NSRange plusRange = [displayVersion rangeOfString:@"+"];
  if (plusRange.location != NSNotFound) {
    displayVersion = [displayVersion substringToIndex:plusRange.location];
  }

  SpectacleGitHubRelease *release = [SpectacleGitHubRelease new];
  release.tagName = tagName;
  release.version = displayVersion;
  release.releaseNotes = [dict[@"body"] isKindOfClass:[NSString class]] ? dict[@"body"] : @"";

  NSString *htmlURLString = [dict[@"html_url"] isKindOfClass:[NSString class]] ? dict[@"html_url"] : SpectacleGitHubReleasesPageURL;
  release.htmlURL = [NSURL URLWithString:htmlURLString] ?: [NSURL URLWithString:SpectacleGitHubReleasesPageURL];

  NSArray *rawAssets = [dict[@"assets"] isKindOfClass:[NSArray class]] ? dict[@"assets"] : @[];
  NSMutableArray<SpectacleGitHubAsset *> *parsedAssets = [NSMutableArray arrayWithCapacity:rawAssets.count];
  for (id item in rawAssets) {
    if (![item isKindOfClass:[NSDictionary class]]) {
      continue;
    }
    NSString *name = [item[@"name"] isKindOfClass:[NSString class]] ? item[@"name"] : nil;
    NSString *urlString = [item[@"browser_download_url"] isKindOfClass:[NSString class]] ? item[@"browser_download_url"] : nil;
    if (name.length == 0 || urlString.length == 0) {
      continue;
    }
    NSURL *downloadURL = [NSURL URLWithString:urlString];
    if (!downloadURL) {
      continue;
    }
    int64_t size = [item[@"size"] respondsToSelector:@selector(longLongValue)] ? [item[@"size"] longLongValue] : 0;
    [parsedAssets addObject:[[SpectacleGitHubAsset alloc] initWithName:name downloadURL:downloadURL size:size]];
  }

  SpectacleSelectedMacAssets *selected = [self selectMacAssetsFromAssets:parsedAssets];
  release.dmgAsset = selected.dmgAsset;
  release.zipAsset = selected.zipAsset;
  release.checksumAsset = selected.checksumAsset;
  return release;
}

+ (SpectacleGitHubAsset *)preferredDownloadAssetForRelease:(SpectacleGitHubRelease *)release
                                            canSelfReplace:(BOOL)canSelfReplace
{
  if (!release) {
    return nil;
  }
  if (canSelfReplace && release.zipAsset) {
    return release.zipAsset;
  }
  return release.dmgAsset ?: release.zipAsset;
}

+ (NSString *)shellQuote:(NSString *)string
{
  NSString *safe = string ?: @"";
  NSString *escaped = [safe stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
  return [NSString stringWithFormat:@"'%@'", escaped];
}

+ (NSString *)escapeForAppleScript:(NSString *)string
{
  NSString *safe = string ?: @"";
  NSString *escaped = [safe stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
  escaped = [escaped stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
  return escaped;
}

+ (NSString *)buildWritableSwapScriptForPID:(pid_t)pid tccServices:(NSArray<NSString *> *)tccServices
{
  NSString *tccSnippet = SpectacleTCCResetSnippet(tccServices);
  return [NSString stringWithFormat:
          @"APP=\"$1\"\n"
          @"NEW_APP=\"$2\"\n"
          @"STAGE=\"$3\"\n"
          @"ZIP=\"$4\"\n"
          @"BUNDLE_ID=\"$5\"\n"
          @"TEMP_ROOT=\"$6\"\n"
          @"BACKUP=\"${APP}.backup.$$\"\n"
          @"while kill -0 %d 2>/dev/null; do sleep 0.15; done\n"
          @"mv \"$APP\" \"$BACKUP\" || exit 1\n"
          @"if mv \"$NEW_APP\" \"$APP\" 2>/dev/null || ditto \"$NEW_APP\" \"$APP\"; then\n"
          @"  rm -rf \"$BACKUP\"\n"
          @"else\n"
          @"  mv \"$BACKUP\" \"$APP\"\n"
          @"  exit 1\n"
          @"fi\n"
          @"xattr -dr com.apple.quarantine \"$APP\" 2>/dev/null || true\n"
          @"chmod +x \"$APP/Contents/MacOS/\"* 2>/dev/null || true\n"
          @"%@"
          @"sleep 0.2\n"
          @"open \"$APP\"\n"
          @"rm -rf \"$STAGE\" \"$ZIP\"\n"
          @"if [ -n \"$TEMP_ROOT\" ]; then rmdir \"$TEMP_ROOT\" 2>/dev/null || true; fi\n",
          (int)pid,
          tccSnippet];
}

+ (NSString *)buildPrivilegedSwapCommandForAppPath:(NSString *)appPath
                                        backupPath:(NSString *)backupPath
                                     stagedAppPath:(NSString *)stagedAppPath
                                      stageDirPath:(NSString *)stageDirPath
                                           zipPath:(NSString *)zipPath
                                      tempRootPath:(NSString *)tempRootPath
{
  NSString *appQ = [self shellQuote:appPath];
  NSString *backupQ = [self shellQuote:backupPath];
  NSString *newQ = [self shellQuote:stagedAppPath];
  NSString *stageQ = [self shellQuote:stageDirPath];
  NSString *zipQ = [self shellQuote:zipPath];

  NSString *cleanupSuffix = @"";
  if (tempRootPath.length > 0) {
    cleanupSuffix = [NSString stringWithFormat:@" && (rmdir %@ 2>/dev/null || true)", [self shellQuote:tempRootPath]];
  }

  return [NSString stringWithFormat:
          @"mv %@ %@ && ((mv %@ %@ 2>/dev/null || ditto %@ %@) && rm -rf %@ || (mv %@ %@; exit 1)) && (xattr -dr com.apple.quarantine %@ 2>/dev/null || true) && (chmod +x %@/Contents/MacOS/* 2>/dev/null || true) && rm -rf %@ %@%@",
          appQ, backupQ,
          newQ, appQ,
          newQ, appQ,
          backupQ,
          backupQ, appQ,
          appQ,
          appQ,
          stageQ, zipQ,
          cleanupSuffix];
}

+ (NSString *)buildAppleScriptSourceForPrivilegedCommand:(NSString *)shellCommand
{
  return [NSString stringWithFormat:@"do shell script \"%@\" with administrator privileges",
          [self escapeForAppleScript:shellCommand]];
}

+ (NSString *)buildUnprivilegedRelaunchScriptForPID:(pid_t)pid tccServices:(NSArray<NSString *> *)tccServices
{
  NSString *tccSnippet = SpectacleTCCResetSnippet(tccServices);
  return [NSString stringWithFormat:
          @"APP=\"$1\"\n"
          @"BUNDLE_ID=\"$2\"\n"
          @"while kill -0 %d 2>/dev/null; do sleep 0.15; done\n"
          @"%@"
          @"sleep 0.2\n"
          @"open \"$APP\"\n",
          (int)pid,
          tccSnippet];
}

+ (NSString *)firstAppBundlePathInDirectory:(NSString *)directoryPath
{
  if (directoryPath.length == 0) {
    return nil;
  }
  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSArray<NSString *> *entries = [fileManager contentsOfDirectoryAtPath:directoryPath error:nil];
  if (entries.count == 0) {
    return nil;
  }

  NSArray<NSString *> *sorted = [entries sortedArrayUsingSelector:@selector(compare:)];
  for (NSString *entry in sorted) {
    if ([entry isEqualToString:@"__MACOSX"]) {
      continue;
    }
    NSString *fullPath = [directoryPath stringByAppendingPathComponent:entry];
    BOOL isDirectory = NO;
    if ([entry.pathExtension.lowercaseString isEqualToString:@"app"]
        && [fileManager fileExistsAtPath:fullPath isDirectory:&isDirectory]
        && isDirectory) {
      return fullPath;
    }
  }
  return nil;
}

#pragma mark - Check for Updates

- (void)checkForUpdatesInitiatedByUser:(BOOL)userInitiated
{
  [self checkForUpdatesInitiatedByUser:userInitiated suppressPopup:!userInitiated];
}

- (void)checkForUpdatesInitiatedByUser:(BOOL)userInitiated suppressPopup:(BOOL)suppressPopup
{
  if (self.isBusy) {
    return;
  }

  SpectacleUpdateState previousState = _state;
  NSString *previousStatus = [_statusMessage copy];
  NSString *previousError = [_lastErrorMessage copy];

  [self setState:SpectacleUpdateStateChecking
   statusMessage:NSLocalizedString(@"UpdateStatusChecking", @"Checking for updates status")
    errorMessage:nil];

  NSURL *url = [NSURL URLWithString:SpectacleGitHubLatestReleaseAPI];
  NSMutableURLRequest *request = [self githubRequestForURL:url acceptHeader:@"application/vnd.github+json"];

  __weak typeof(self) weakSelf = self;
  NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
                                                               completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    __strong typeof(weakSelf) strongSelf = weakSelf;
    if (!strongSelf) {
      return;
    }

    NSHTTPURLResponse *httpResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    if (error || !data || (httpResponse && httpResponse.statusCode != 200)) {
      if (userInitiated) {
        NSString *detail = error.localizedDescription
          ?: [NSString stringWithFormat:@"GitHub returned HTTP %ld.", (long)(httpResponse ? httpResponse.statusCode : 0)];
        [strongSelf setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
        dispatch_async(dispatch_get_main_queue(), ^{
          [strongSelf presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertErrorTitle", @"Update check failed title")
                                         message:detail];
        });
      } else {
        // Ignore offline/network errors silently during background checks.
        SpectacleUpdateState restored = (previousState == SpectacleUpdateStateAvailable && strongSelf->_availableRelease)
          ? SpectacleUpdateStateAvailable
          : SpectacleUpdateStateIdle;
        [strongSelf setState:restored
               statusMessage:(restored == SpectacleUpdateStateAvailable ? previousStatus : nil)
                errorMessage:(restored == SpectacleUpdateStateAvailable ? previousError : nil)];
      }
      return;
    }

    NSError *jsonError = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    SpectacleGitHubRelease *release = [parsed isKindOfClass:[NSDictionary class]]
      ? [SpectacleUpdateController parseReleaseDictionary:(NSDictionary *)parsed]
      : nil;

    if (!release) {
      if (userInitiated) {
        // Distinguish draft/prerelease-only response from malformed JSON.
        BOOL isFilteredRelease = [parsed isKindOfClass:[NSDictionary class]]
          && (([parsed[@"draft"] respondsToSelector:@selector(boolValue)] && [parsed[@"draft"] boolValue])
              || ([parsed[@"prerelease"] respondsToSelector:@selector(boolValue)] && [parsed[@"prerelease"] boolValue]));
        if (isFilteredRelease) {
          NSString *currentVersion = SpectacleUtilities.applicationVersion ?: @"0.0.0";
          [strongSelf setLastUpdateCheckDate:[NSDate date]];
          [strongSelf transitionOnMainThread:^{
            strongSelf->_availableRelease = nil;
            strongSelf->_state = SpectacleUpdateStateUpToDate;
            strongSelf->_statusMessage = nil;
            strongSelf->_lastErrorMessage = nil;
          }];
          dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf presentUpToDateAlertWithCurrentVersion:currentVersion];
          });
        } else {
          NSString *detail = jsonError.localizedDescription ?: NSLocalizedString(@"UpdateAlertInvalidResponse", @"Invalid GitHub response");
          [strongSelf setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
          dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertErrorTitle", @"Update check failed title")
                                           message:detail];
          });
        }
      } else {
        [strongSelf setState:SpectacleUpdateStateIdle statusMessage:nil errorMessage:nil];
      }
      return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
      [strongSelf setLastUpdateCheckDate:[NSDate date]];

      NSString *currentVersion = SpectacleUtilities.applicationVersion ?: @"0.0.0";
      BOOL isNewer = [SpectacleUpdateController isVersion:release.version newerThanVersion:currentVersion];

      if (!isNewer) {
        [strongSelf transitionOnMainThread:^{
          strongSelf->_availableRelease = nil;
          strongSelf->_state = userInitiated ? SpectacleUpdateStateUpToDate : SpectacleUpdateStateIdle;
          strongSelf->_statusMessage = nil;
          strongSelf->_lastErrorMessage = nil;
        }];
        if (userInitiated) {
          [strongSelf presentUpToDateAlertWithCurrentVersion:currentVersion];
        }
        return;
      }

      if (!userInitiated) {
        NSString *skippedVersion = [NSUserDefaults.standardUserDefaults stringForKey:SpectacleSkippedVersionDefaultsKey];
        if ([skippedVersion isEqualToString:release.version]) {
          [strongSelf transitionOnMainThread:^{
            strongSelf->_availableRelease = nil;
            strongSelf->_state = SpectacleUpdateStateIdle;
            strongSelf->_statusMessage = nil;
            strongSelf->_lastErrorMessage = nil;
          }];
          return;
        }
      }

      NSString *availableStatus = [NSString stringWithFormat:NSLocalizedString(@"UpdateStatusAvailableFormat", @"Update available status"), release.version];
      [strongSelf transitionOnMainThread:^{
        strongSelf->_availableRelease = release;
        strongSelf->_state = SpectacleUpdateStateAvailable;
        strongSelf->_statusMessage = availableStatus;
        strongSelf->_lastErrorMessage = nil;
      }];

      if (!suppressPopup) {
        [strongSelf presentUpdateAvailableAlertForRelease:release currentVersion:currentVersion];
      }
    });
  }];
  [task resume];
}

- (void)presentAvailableUpdateAlertIfPossible
{
  if (_state == SpectacleUpdateStateReadyToInstallDMG && _downloadedFileURL) {
    [self openDownloadedDMGAndShowInstructions];
    return;
  }
  if (!_availableRelease) {
    [self checkForUpdatesInitiatedByUser:YES];
    return;
  }
  NSString *currentVersion = SpectacleUtilities.applicationVersion ?: @"0.0.0";
  [self presentUpdateAvailableAlertForRelease:_availableRelease currentVersion:currentVersion];
}

#pragma mark - Alerts

- (void)activateApplication
{
  if (@available(macOS 14.0, *)) {
    [NSApp activate];
  } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
  }
}

- (void)presentUpToDateAlertWithCurrentVersion:(NSString *)currentVersion
{
  [self activateApplication];
  NSAlert *alert = [NSAlert new];
  alert.alertStyle = NSAlertStyleInformational;
  alert.messageText = NSLocalizedString(@"UpdateAlertUpToDateTitle", @"Up to date alert title");
  alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"UpdateAlertUpToDateFormat", @"Up to date alert body"), currentVersion];
  [alert addButtonWithTitle:NSLocalizedString(@"ButtonLabelAffirmative", @"OK")];
  [alert runModal];
}

- (void)presentErrorAlertWithTitle:(NSString *)title message:(NSString *)message
{
  [self activateApplication];
  NSAlert *alert = [NSAlert new];
  alert.alertStyle = NSAlertStyleWarning;
  alert.messageText = title;
  alert.informativeText = message ?: @"";
  [alert addButtonWithTitle:NSLocalizedString(@"ButtonLabelAffirmative", @"OK")];
  [alert addButtonWithTitle:NSLocalizedString(@"UpdateButtonViewOnGitHub", @"View on GitHub button")];
  if ([alert runModal] == NSAlertSecondButtonReturn) {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:SpectacleGitHubReleasesPageURL]];
  }
}

- (void)presentUpdateAvailableAlertForRelease:(SpectacleGitHubRelease *)release currentVersion:(NSString *)currentVersion
{
  [self activateApplication];

  SpectacleGitHubAsset *asset = [SpectacleUpdateController preferredDownloadAssetForRelease:release
                                                                             canSelfReplace:self.canSelfReplaceApp];
  BOOL willSelfReplace = (self.canSelfReplaceApp && asset != nil && asset == release.zipAsset);

  NSAlert *alert = [NSAlert new];
  alert.alertStyle = NSAlertStyleInformational;
  alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"UpdateAlertAvailableTitleFormat", @"Update available title"), release.version];

  if (willSelfReplace) {
    NSString *bodyKey = self.isAppParentWritable
      ? @"UpdateAlertAvailableBodyFormat"
      : @"UpdateAlertAvailableAdminBodyFormat";
    alert.informativeText = [NSString stringWithFormat:NSLocalizedString(bodyKey, @"Update available body"), release.version, currentVersion];
  } else if (asset) {
    alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"UpdateAlertAvailableDMGBodyFormat", @"Update available DMG body"), release.version, currentVersion];
  } else {
    alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"UpdateAlertAvailableBodyFormat", @"Update available body"), release.version, currentVersion];
  }

  if (asset) {
    NSString *primaryTitle = willSelfReplace
      ? NSLocalizedString(@"UpdateButtonInstallAndRelaunch", @"Install & Relaunch button")
      : NSLocalizedString(@"UpdateButtonDownloadInstaller", @"Download Installer button");
    [alert addButtonWithTitle:primaryTitle];
    [alert addButtonWithTitle:NSLocalizedString(@"UpdateButtonLater", @"Later button")];
    [alert addButtonWithTitle:NSLocalizedString(@"UpdateButtonViewOnGitHub", @"View on GitHub button")];
    [alert addButtonWithTitle:NSLocalizedString(@"UpdateButtonSkipVersion", @"Skip This Version button")];
  } else {
    [alert addButtonWithTitle:NSLocalizedString(@"UpdateButtonViewOnGitHub", @"View on GitHub button")];
    [alert addButtonWithTitle:NSLocalizedString(@"UpdateButtonLater", @"Later button")];
  }

  NSModalResponse response = [alert runModal];
  if (asset) {
    if (response == NSAlertFirstButtonReturn) {
      [self startStreamingDownloadForRelease:release asset:asset];
    } else if (response == NSAlertThirdButtonReturn) {
      if (release.htmlURL) {
        [[NSWorkspace sharedWorkspace] openURL:release.htmlURL];
      }
    } else if (response == NSAlertThirdButtonReturn + 1) {
      [NSUserDefaults.standardUserDefaults setObject:release.version forKey:SpectacleSkippedVersionDefaultsKey];
      [self transitionOnMainThread:^{
        self->_availableRelease = nil;
        self->_state = SpectacleUpdateStateIdle;
        self->_statusMessage = nil;
        self->_lastErrorMessage = nil;
      }];
    }
  } else if (response == NSAlertFirstButtonReturn && release.htmlURL) {
    [[NSWorkspace sharedWorkspace] openURL:release.htmlURL];
  }
}

- (void)openDownloadedDMGAndShowInstructions
{
  NSURL *fileURL = _downloadedFileURL;
  SpectacleGitHubRelease *release = _availableRelease;
  BOOL verified = _downloadedChecksumVerified;
  if (!fileURL || ![[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
    [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                             message:NSLocalizedString(@"UpdateAlertDownloadFailed", @"Download failed")];
    return;
  }

  [[NSWorkspace sharedWorkspace] openURL:fileURL];

  NSString *quarantineCommand = [SpectaclePermissionsManager gatekeeperQuarantineCommandForAppPath:@"/Applications/Spectacle.app"];
  NSString *tccCommand = [SpectaclePermissionsManager manualResetCommandForBundleIdentifier:[SpectaclePermissionsManager bundleIdentifier]];
  NSString *verifiedNote = verified
    ? NSLocalizedString(@"UpdateDMGChecksumVerifiedNote", @"SHA-256 verified note")
    : @"";

  [self activateApplication];
  NSAlert *alert = [NSAlert new];
  alert.alertStyle = NSAlertStyleInformational;
  alert.messageText = [NSString stringWithFormat:NSLocalizedString(@"UpdateAlertDMGReadyTitleFormat", @"Installer ready title"),
                       release.version ?: @""];
  alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"UpdateAlertDMGReadyBodyFormat", @"Installer ready body"),
                           verifiedNote,
                           quarantineCommand,
                           tccCommand];
  [alert addButtonWithTitle:NSLocalizedString(@"UpdateButtonCopyQuarantineCommand", @"Copy Gatekeeper Command button")];
  [alert addButtonWithTitle:NSLocalizedString(@"UpdateButtonRevealInFinder", @"Reveal in Finder button")];
  [alert addButtonWithTitle:NSLocalizedString(@"ButtonLabelAffirmative", @"OK")];

  NSModalResponse response = [alert runModal];
  if (response == NSAlertFirstButtonReturn) {
    [[SpectaclePermissionsManager sharedManager] copyCommandToPasteboard:quarantineCommand];
  } else if (response == NSAlertSecondButtonReturn) {
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[fileURL]];
  }
}

#pragma mark - Streaming Download & Incremental SHA-256 Verification

- (void)startStreamingDownloadForRelease:(SpectacleGitHubRelease *)release asset:(SpectacleGitHubAsset *)asset
{
  if (self.isBusy) {
    return;
  }

  NSURL *updatesBaseURL = [[NSFileManager defaultManager].temporaryDirectory
                           URLByAppendingPathComponent:SpectacleUpdatesTempFolderName
                           isDirectory:YES];
  NSString *tempRoot = [updatesBaseURL.path stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
  NSError *dirError = nil;
  if (![[NSFileManager defaultManager] createDirectoryAtPath:tempRoot
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:&dirError]) {
    NSString *detail = dirError.localizedDescription ?: NSLocalizedString(@"UpdateAlertDownloadFailed", @"Download failed");
    [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
    [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                             message:detail];
    return;
  }

  NSString *safeFileName = asset.name.lastPathComponent.length > 0 ? asset.name.lastPathComponent : @"Spectacle.zip";
  NSURL *destinationURL = [NSURL fileURLWithPath:[tempRoot stringByAppendingPathComponent:safeFileName]];
  if (![[NSFileManager defaultManager] createFileAtPath:destinationURL.path contents:nil attributes:nil]) {
    [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
    NSString *detail = NSLocalizedString(@"UpdateAlertDownloadFailed", @"Download failed");
    [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
    [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                             message:detail];
    return;
  }

  NSError *handleError = nil;
  NSFileHandle *fileHandle = [NSFileHandle fileHandleForWritingToURL:destinationURL error:&handleError];
  if (!fileHandle) {
    [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
    NSString *detail = handleError.localizedDescription ?: NSLocalizedString(@"UpdateAlertDownloadFailed", @"Download failed");
    [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
    [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                             message:detail];
    return;
  }

  NSString *initialStatus = [NSString stringWithFormat:NSLocalizedString(@"UpdateStatusDownloadingFormat", @"Downloading status"), release.version];
  [self transitionOnMainThread:^{
    self->_availableRelease = release;
    self->_state = SpectacleUpdateStateDownloading;
    self->_statusMessage = initialStatus;
    self->_lastErrorMessage = nil;
    self->_downloadProgress = 0.0;
    self->_bytesReceived = 0;
    self->_totalBytes = asset.size;
    self->_downloadedFileURL = nil;
    self->_downloadedChecksumVerified = NO;
  }];

  [_downloadQueue addOperationWithBlock:^{
    self->_activeRelease = release;
    self->_activeAsset = asset;
    self->_downloadTempRoot = tempRoot;
    self->_downloadDestinationURL = destinationURL;
    self->_downloadFileHandle = fileHandle;
    self->_downloadChunkBuffer = [NSMutableData dataWithCapacity:SpectacleStreamChunkSize];
    CC_SHA256_Init(&self->_downloadSHA256Context);
    self->_downloadHashInitialized = YES;
    self->_streamBytesReceived = 0;
    self->_streamTotalBytes = asset.size;
    self->_lastProgressUpdateTime = 0.0;
    self->_downloadWriteError = nil;
    self->_downloadCancelledByUser = NO;

    NSMutableURLRequest *request = [self githubRequestForURL:asset.downloadURL acceptHeader:@"application/octet-stream"];
    NSURLSessionDataTask *task = [self->_downloadSession dataTaskWithRequest:request];
    self->_downloadTask = task;
    [task resume];
  }];
}

- (void)cancelDownload
{
  [_downloadQueue addOperationWithBlock:^{
    if (!self->_downloadTask) {
      return;
    }
    self->_downloadCancelledByUser = YES;
    [self->_downloadTask cancel];
  }];
}

- (BOOL)flushDownloadChunkBufferOnQueue:(NSError **)error
{
  if (_downloadChunkBuffer.length == 0) {
    return YES;
  }
  CC_SHA256_Update(&_downloadSHA256Context, _downloadChunkBuffer.bytes, (CC_LONG)_downloadChunkBuffer.length);
  BOOL wrote = [_downloadFileHandle writeData:_downloadChunkBuffer error:error];
  _downloadChunkBuffer.length = 0;
  return wrote;
}

- (void)closeDownloadFileHandleOnQueue
{
  if (_downloadFileHandle) {
    [_downloadFileHandle closeAndReturnError:nil];
    _downloadFileHandle = nil;
  }
}

- (void)resetDownloadSessionStateOnQueue
{
  [self closeDownloadFileHandleOnQueue];
  _downloadTask = nil;
  _activeRelease = nil;
  _activeAsset = nil;
  _downloadTempRoot = nil;
  _downloadDestinationURL = nil;
  _downloadChunkBuffer = nil;
  _downloadHashInitialized = NO;
  _streamBytesReceived = 0;
  _streamTotalBytes = 0;
  _lastProgressUpdateTime = 0.0;
  _downloadWriteError = nil;
  _downloadCancelledByUser = NO;
}

- (NSString *)formattedDownloadStatusForVersion:(NSString *)version
                                  bytesReceived:(int64_t)received
                                     totalBytes:(int64_t)total
{
  if (total > 0) {
    double ratio = MIN(1.0, MAX(0.0, (double)received / (double)total));
    NSInteger percent = (NSInteger)llround(ratio * 100.0);
    NSString *receivedText = [NSByteCountFormatter stringFromByteCount:received countStyle:NSByteCountFormatterCountStyleFile];
    NSString *totalText = [NSByteCountFormatter stringFromByteCount:total countStyle:NSByteCountFormatterCountStyleFile];
    return [NSString stringWithFormat:NSLocalizedString(@"UpdateStatusDownloadingProgressFormat", @"Downloading with progress status"),
            version, (long)percent, receivedText, totalText];
  }
  NSString *receivedText = [NSByteCountFormatter stringFromByteCount:received countStyle:NSByteCountFormatterCountStyleFile];
  return [NSString stringWithFormat:NSLocalizedString(@"UpdateStatusDownloadingBytesFormat", @"Downloading bytes status"),
          version, receivedText];
}

#pragma mark - NSURLSessionDataDelegate

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition disposition))completionHandler
{
  if (dataTask != _downloadTask) {
    completionHandler(NSURLSessionResponseCancel);
    return;
  }

  NSHTTPURLResponse *httpResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
  if (httpResponse && httpResponse.statusCode != 200) {
    _downloadWriteError = [NSError errorWithDomain:NSURLErrorDomain
                                              code:NSURLErrorBadServerResponse
                                          userInfo:@{
                                            NSLocalizedDescriptionKey: [NSString stringWithFormat:@"GitHub returned HTTP %ld while downloading update.",
                                                                        (long)httpResponse.statusCode]
                                          }];
    completionHandler(NSURLSessionResponseCancel);
    return;
  }

  if (response.expectedContentLength > 0) {
    _streamTotalBytes = response.expectedContentLength;
  }
  completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data
{
  if (dataTask != _downloadTask || _downloadWriteError) {
    return;
  }

  const uint8_t *bytes = (const uint8_t *)data.bytes;
  NSUInteger remaining = data.length;
  NSUInteger offset = 0;

  while (remaining > 0) {
    NSUInteger space = SpectacleStreamChunkSize - _downloadChunkBuffer.length;
    NSUInteger toCopy = MIN(space, remaining);
    [_downloadChunkBuffer appendBytes:(bytes + offset) length:toCopy];
    offset += toCopy;
    remaining -= toCopy;

    if (_downloadChunkBuffer.length >= SpectacleStreamChunkSize) {
      NSError *writeError = nil;
      if (![self flushDownloadChunkBufferOnQueue:&writeError]) {
        _downloadWriteError = writeError ?: [NSError errorWithDomain:NSCocoaErrorDomain
                                                                code:NSFileWriteUnknownError
                                                            userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"UpdateAlertDownloadFailed", @"Download failed")}];
        [dataTask cancel];
        return;
      }
    }
  }

  _streamBytesReceived += (int64_t)data.length;

  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if (now - _lastProgressUpdateTime >= SpectacleProgressThrottleInterval) {
    _lastProgressUpdateTime = now;
    int64_t received = _streamBytesReceived;
    int64_t total = _streamTotalBytes;
    double progress = total > 0 ? MIN(1.0, MAX(0.0, (double)received / (double)total)) : 0.0;
    NSString *version = _activeRelease.version ?: @"";
    NSString *status = [self formattedDownloadStatusForVersion:version bytesReceived:received totalBytes:total];

    [self transitionOnMainThread:^{
      if (self->_state == SpectacleUpdateStateDownloading) {
        self->_bytesReceived = received;
        self->_totalBytes = total;
        self->_downloadProgress = progress;
        self->_statusMessage = status;
      }
    }];
  }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error
{
  if (task != _downloadTask) {
    return;
  }

  SpectacleGitHubRelease *release = _activeRelease;
  SpectacleGitHubAsset *asset = _activeAsset;
  NSString *tempRoot = _downloadTempRoot;
  NSURL *destinationURL = _downloadDestinationURL;
  NSError *effectiveError = _downloadWriteError ?: error;
  BOOL cancelled = _downloadCancelledByUser || ([effectiveError.domain isEqualToString:NSURLErrorDomain] && effectiveError.code == NSURLErrorCancelled && !_downloadWriteError);

  if (!effectiveError) {
    NSError *flushError = nil;
    if (![self flushDownloadChunkBufferOnQueue:&flushError]) {
      effectiveError = flushError;
    }
  }

  NSString *computedDigest = nil;
  if (!effectiveError && _downloadHashInitialized) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &_downloadSHA256Context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
      [hex appendFormat:@"%02x", digest[i]];
    }
    computedDigest = [hex copy];
  }

  [self resetDownloadSessionStateOnQueue];

  if (cancelled) {
    if (tempRoot.length > 0) {
      [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
    }
    NSString *availableStatus = release
      ? [NSString stringWithFormat:NSLocalizedString(@"UpdateStatusAvailableFormat", @"Update available status"), release.version]
      : nil;
    [self setState:(release ? SpectacleUpdateStateAvailable : SpectacleUpdateStateIdle)
     statusMessage:availableStatus
      errorMessage:nil];
    return;
  }

  if (effectiveError || !destinationURL || computedDigest.length != 64) {
    if (tempRoot.length > 0) {
      [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
    }
    NSString *detail = effectiveError.localizedDescription ?: NSLocalizedString(@"UpdateAlertDownloadFailed", @"Download failed");
    [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
    dispatch_async(dispatch_get_main_queue(), ^{
      [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                               message:detail];
    });
    return;
  }

  if (release.checksumAsset) {
    [self verifyComputedSHA256:computedDigest
                forRelease:release
                     asset:asset
            destinationURL:destinationURL
                  tempRoot:tempRoot];
  } else {
    [self finishVerifiedDownloadForRelease:release
                                     asset:asset
                            destinationURL:destinationURL
                                  tempRoot:tempRoot
                          checksumVerified:NO];
  }
}

- (void)verifyComputedSHA256:(NSString *)computedDigest
                  forRelease:(SpectacleGitHubRelease *)release
                       asset:(SpectacleGitHubAsset *)asset
              destinationURL:(NSURL *)destinationURL
                    tempRoot:(NSString *)tempRoot
{
  [self setState:SpectacleUpdateStateVerifying
   statusMessage:NSLocalizedString(@"UpdateStatusVerifying", @"Verifying download status")
    errorMessage:nil];

  NSMutableURLRequest *request = [self githubRequestForURL:release.checksumAsset.downloadURL acceptHeader:@"text/plain"];
  __weak typeof(self) weakSelf = self;
  NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
                                                               completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    __strong typeof(weakSelf) strongSelf = weakSelf;
    if (!strongSelf) {
      return;
    }

    NSHTTPURLResponse *httpResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    NSString *failureReason = nil;

    if (error || !data || (httpResponse && httpResponse.statusCode != 200)) {
      failureReason = error.localizedDescription
        ?: [NSString stringWithFormat:@"GitHub returned HTTP %ld while fetching SHA256SUMS.txt.",
            (long)(httpResponse ? httpResponse.statusCode : 0)];
    } else {
      NSString *checksumText = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
      NSDictionary<NSString *, NSString *> *table = [SpectacleUpdateController parseSHA256Sums:checksumText];
      NSString *expectedHash = table[asset.name];
      if (expectedHash.length != 64) {
        failureReason = NSLocalizedString(@"UpdateAlertChecksumMissing", @"Checksum entry missing");
      } else if ([computedDigest caseInsensitiveCompare:expectedHash] != NSOrderedSame) {
        failureReason = NSLocalizedString(@"UpdateAlertChecksumFailedBody", @"Checksum mismatch");
      }
    }

    if (failureReason) {
      // Invariant #2: delete the unverified file immediately on checksum mismatch/failure.
      [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
      [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
      [strongSelf setState:SpectacleUpdateStateError statusMessage:failureReason errorMessage:failureReason];
      dispatch_async(dispatch_get_main_queue(), ^{
        [strongSelf presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertChecksumFailedTitle", @"Checksum failed title")
                                       message:failureReason];
      });
      return;
    }

    [strongSelf finishVerifiedDownloadForRelease:release
                                           asset:asset
                                  destinationURL:destinationURL
                                        tempRoot:tempRoot
                                checksumVerified:YES];
  }];
  [task resume];
}

- (void)finishVerifiedDownloadForRelease:(SpectacleGitHubRelease *)release
                                   asset:(SpectacleGitHubAsset *)asset
                          destinationURL:(NSURL *)destinationURL
                                tempRoot:(NSString *)tempRoot
                        checksumVerified:(BOOL)checksumVerified
{
  BOOL shouldSelfReplace = self.canSelfReplaceApp && [asset.name.lowercaseString hasSuffix:@".zip"];
  if (!shouldSelfReplace) {
    NSString *readyStatus = [NSString stringWithFormat:NSLocalizedString(@"UpdateStatusDMGReadyFormat", @"Installer ready status"), release.version];
    [self transitionOnMainThread:^{
      self->_availableRelease = release;
      self->_downloadedFileURL = destinationURL;
      self->_downloadedChecksumVerified = checksumVerified;
      self->_state = SpectacleUpdateStateReadyToInstallDMG;
      self->_statusMessage = readyStatus;
      self->_lastErrorMessage = nil;
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
      [self openDownloadedDMGAndShowInstructions];
    });
    return;
  }

  [self stageAndInstallZipAtURL:destinationURL
                       tempRoot:tempRoot
                  targetAppPath:NSBundle.mainBundle.bundlePath
                        release:release];
}

#pragma mark - Staging, Atomic Swap, Quarantine & Permission Reset

- (void)prepareStagedAppAtPath:(NSString *)stagedAppPath
{
  // Pre-clear Gatekeeper quarantine on staged bundle.
  NSTask *xattrTask = [NSTask new];
  xattrTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xattr"];
  xattrTask.arguments = @[@"-dr", @"com.apple.quarantine", stagedAppPath];
  xattrTask.standardInput = [NSFileHandle fileHandleWithNullDevice];
  xattrTask.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  xattrTask.standardError = [NSFileHandle fileHandleWithNullDevice];
  if ([xattrTask launchAndReturnError:nil]) {
    [xattrTask waitUntilExit];
  }

  // Ensure every executable inside Contents/MacOS/ has 0755 permissions.
  NSString *macOSDir = [[stagedAppPath stringByAppendingPathComponent:@"Contents"] stringByAppendingPathComponent:@"MacOS"];
  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSArray<NSString *> *binaries = [fileManager contentsOfDirectoryAtPath:macOSDir error:nil];
  for (NSString *entry in binaries) {
    NSString *binaryPath = [macOSDir stringByAppendingPathComponent:entry];
    BOOL isDirectory = NO;
    if ([fileManager fileExistsAtPath:binaryPath isDirectory:&isDirectory] && !isDirectory) {
      [fileManager setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:binaryPath error:nil];
    }
  }
}

- (void)flushStateSynchronouslyBeforeQuit
{
  if (self.onBeforeQuit) {
    self.onBeforeQuit();
  }
  [NSUserDefaults.standardUserDefaults synchronize];
}

- (BOOL)launchDetachedShellScript:(NSString *)script
                      processName:(NSString *)processName
                        arguments:(NSArray<NSString *> *)arguments
                            error:(NSError **)error
{
  NSMutableArray<NSString *> *fullArguments = [NSMutableArray arrayWithObjects:@"-c", script, processName, nil];
  [fullArguments addObjectsFromArray:arguments];

  NSTask *task = [NSTask new];
  task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
  task.arguments = fullArguments;
  task.standardInput = [NSFileHandle fileHandleWithNullDevice];
  task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  task.standardError = [NSFileHandle fileHandleWithNullDevice];
  return [task launchAndReturnError:error];
}

- (void)stageAndInstallZipAtURL:(NSURL *)zipURL
                       tempRoot:(NSString *)tempRoot
                  targetAppPath:(NSString *)targetAppPath
                        release:(SpectacleGitHubRelease *)release
{
  [self setState:SpectacleUpdateStateInstalling
   statusMessage:NSLocalizedString(@"UpdateStatusInstalling", @"Installing update status")
    errorMessage:nil];

  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSString *stageDir = [tempRoot stringByAppendingPathComponent:@"stage"];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:stageDir
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:&error]) {
      [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
      NSString *detail = error.localizedDescription ?: NSLocalizedString(@"UpdateAlertExtractFailed", @"Extract failed");
      [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
      dispatch_async(dispatch_get_main_queue(), ^{
        [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                                 message:detail];
      });
      return;
    }

    // Invariant #1: always unpack macOS .app bundles with ditto, never unzip.
    NSTask *ditto = [NSTask new];
    ditto.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
    ditto.arguments = @[@"-xk", zipURL.path, stageDir];
    ditto.standardInput = [NSFileHandle fileHandleWithNullDevice];
    ditto.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    NSPipe *stderrPipe = [NSPipe pipe];
    ditto.standardError = stderrPipe;
    if (![ditto launchAndReturnError:&error]) {
      [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
      NSString *detail = error.localizedDescription ?: NSLocalizedString(@"UpdateAlertExtractFailed", @"Extract failed");
      [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
      dispatch_async(dispatch_get_main_queue(), ^{
        [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                                 message:detail];
      });
      return;
    }
    NSData *stderrData = [stderrPipe.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
    [ditto waitUntilExit];

    NSString *stagedAppPath = [SpectacleUpdateController firstAppBundlePathInDirectory:stageDir];
    if (ditto.terminationStatus != 0 || stagedAppPath.length == 0) {
      [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
      NSString *stderrText = [[NSString alloc] initWithData:stderrData encoding:NSUTF8StringEncoding];
      stderrText = [stderrText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
      NSString *detail = stderrText.length > 0 ? stderrText : NSLocalizedString(@"UpdateAlertExtractFailed", @"Extract failed");
      [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
      dispatch_async(dispatch_get_main_queue(), ^{
        [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                                 message:detail];
      });
      return;
    }

    // Pre-clear quarantine and set 0755 executable bits on staged bundle.
    [self prepareStagedAppAtPath:stagedAppPath];

    dispatch_async(dispatch_get_main_queue(), ^{
      [self performAtomicSwapWithTargetAppPath:targetAppPath
                                 stagedAppPath:stagedAppPath
                                      stageDir:stageDir
                                       zipPath:zipURL.path
                                      tempRoot:tempRoot
                                       release:release];
    });
  });
}

- (void)performAtomicSwapWithTargetAppPath:(NSString *)targetAppPath
                             stagedAppPath:(NSString *)stagedAppPath
                                  stageDir:(NSString *)stageDir
                                   zipPath:(NSString *)zipPath
                                  tempRoot:(NSString *)tempRoot
                                   release:(SpectacleGitHubRelease *)release
{
  pid_t pid = NSProcessInfo.processInfo.processIdentifier;
  NSString *bundleID = [SpectaclePermissionsManager bundleIdentifier];
  NSArray<NSString *> *tccServices = [SpectaclePermissionsManager managedTCCServices];

  if (self.isAppParentWritable) {
    // Path A: parent directory writable (zero admin prompts).
    [self flushStateSynchronouslyBeforeQuit];

    NSString *script = [SpectacleUpdateController buildWritableSwapScriptForPID:pid tccServices:tccServices];
    NSError *launchError = nil;
    BOOL launched = [self launchDetachedShellScript:script
                                        processName:@"update-helper"
                                          arguments:@[targetAppPath, stagedAppPath, stageDir, zipPath, bundleID, tempRoot]
                                              error:&launchError];
    if (!launched) {
      [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
      NSString *detail = launchError.localizedDescription ?: NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title");
      [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
      [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                               message:detail];
      return;
    }

    // Invariant #6: use exit(0) after flushing state synchronously so modal sheets/alerts never block quit.
    exit(0);
  }

  // Path B: parent directory requires administrator privileges.
  [self flushStateSynchronouslyBeforeQuit];

  NSString *backupSuffix = [[NSUUID UUID].UUIDString substringToIndex:8];
  NSString *backupPath = [NSString stringWithFormat:@"%@.backup.%d.%@", targetAppPath, (int)pid, backupSuffix];
  NSString *privilegedCmd = [SpectacleUpdateController buildPrivilegedSwapCommandForAppPath:targetAppPath
                                                                                 backupPath:backupPath
                                                                              stagedAppPath:stagedAppPath
                                                                               stageDirPath:stageDir
                                                                                    zipPath:zipPath
                                                                               tempRootPath:tempRoot];
  NSString *appleScriptSource = [SpectacleUpdateController buildAppleScriptSourceForPrivilegedCommand:privilegedCmd];

  NSDictionary<NSString *, id> *errorDict = nil;
  NSAppleScript *appleScript = [[NSAppleScript alloc] initWithSource:appleScriptSource];
  NSAppleEventDescriptor *result = [appleScript executeAndReturnError:&errorDict];

  if (!result || errorDict != nil) {
    [[NSFileManager defaultManager] removeItemAtPath:tempRoot error:nil];
    NSInteger errorCode = [errorDict[NSAppleScriptErrorNumber] integerValue];
    if (errorCode == SpectacleAppleScriptUserCanceledCode) {
      NSString *availableStatus = release
        ? [NSString stringWithFormat:NSLocalizedString(@"UpdateStatusAvailableFormat", @"Update available status"), release.version]
        : nil;
      [self setState:(release ? SpectacleUpdateStateAvailable : SpectacleUpdateStateIdle)
       statusMessage:availableStatus
        errorMessage:nil];
      return;
    }

    NSString *detail = [errorDict[NSAppleScriptErrorMessage] isKindOfClass:[NSString class]]
      ? errorDict[NSAppleScriptErrorMessage]
      : NSLocalizedString(@"UpdateAlertCannotReplaceBody", @"Cannot replace app body");
    [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
    [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                             message:detail];
    return;
  }

  // Run tccutil reset inside the unprivileged relaunch helper so it targets the logged-in console user.
  NSString *relaunchScript = [SpectacleUpdateController buildUnprivilegedRelaunchScriptForPID:pid tccServices:tccServices];
  NSError *relaunchError = nil;
  if (![self launchDetachedShellScript:relaunchScript
                           processName:@"relaunch-helper"
                             arguments:@[targetAppPath, bundleID]
                                 error:&relaunchError]) {
    NSString *detail = relaunchError.localizedDescription ?: NSLocalizedString(@"UpdateAlertRelaunchFailed", @"Relaunch failed");
    [self setState:SpectacleUpdateStateError statusMessage:detail errorMessage:detail];
    [self presentErrorAlertWithTitle:NSLocalizedString(@"UpdateAlertInstallFailedTitle", @"Install failed title")
                             message:detail];
    return;
  }

  exit(0);
}

@end
