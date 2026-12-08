#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const SpectacleUpdateControllerDidChangeStateNotification;

typedef NS_ENUM(NSInteger, SpectacleUpdateState) {
  SpectacleUpdateStateIdle = 0,
  SpectacleUpdateStateChecking,
  SpectacleUpdateStateUpToDate,
  SpectacleUpdateStateAvailable,
  SpectacleUpdateStateDownloading,
  SpectacleUpdateStateVerifying,
  SpectacleUpdateStateReadyToInstallDMG,
  SpectacleUpdateStateInstalling,
  SpectacleUpdateStateError,
};

@interface SpectacleSemVer : NSObject

@property (nonatomic, readonly, assign) NSInteger major;
@property (nonatomic, readonly, assign) NSInteger minor;
@property (nonatomic, readonly, assign) NSInteger patch;
@property (nonatomic, readonly, copy) NSArray<NSNumber *> *components;
@property (nonatomic, readonly, copy, nullable) NSString *prerelease;
@property (nonatomic, readonly, assign) BOOL isPrerelease;

+ (nullable instancetype)parse:(NSString *)versionString;
- (NSComparisonResult)compare:(SpectacleSemVer *)other;

@end

@interface SpectacleGitHubAsset : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSURL *downloadURL;
@property (nonatomic, assign) int64_t size;

- (instancetype)initWithName:(NSString *)name downloadURL:(NSURL *)downloadURL size:(int64_t)size;

@end

@interface SpectacleSelectedMacAssets : NSObject

@property (nonatomic, strong, nullable) SpectacleGitHubAsset *dmgAsset;
@property (nonatomic, strong, nullable) SpectacleGitHubAsset *zipAsset;
@property (nonatomic, strong, nullable) SpectacleGitHubAsset *checksumAsset;

@end

@interface SpectacleGitHubRelease : NSObject

@property (nonatomic, copy) NSString *tagName;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *releaseNotes;
@property (nonatomic, strong, nullable) NSURL *htmlURL;
@property (nonatomic, strong, nullable) SpectacleGitHubAsset *dmgAsset;
@property (nonatomic, strong, nullable) SpectacleGitHubAsset *zipAsset;
@property (nonatomic, strong, nullable) SpectacleGitHubAsset *checksumAsset;

@end

@interface SpectacleUpdateController : NSObject

+ (instancetype)sharedController;

@property (nonatomic, assign) BOOL automaticallyChecksForUpdates;
@property (nonatomic, readonly, strong, nullable) NSDate *lastUpdateCheckDate;
@property (nonatomic, readonly, assign) SpectacleUpdateState state;
@property (nonatomic, readonly, copy, nullable) NSString *statusMessage;
@property (nonatomic, readonly, copy, nullable) NSString *lastErrorMessage;
@property (nonatomic, readonly, assign) BOOL isBusy;
@property (nonatomic, readonly, strong, nullable) SpectacleGitHubRelease *availableRelease;
@property (nonatomic, readonly, assign) double downloadProgress;
@property (nonatomic, readonly, assign) int64_t bytesReceived;
@property (nonatomic, readonly, assign) int64_t totalBytes;
@property (nonatomic, readonly, strong, nullable) NSURL *downloadedFileURL;
@property (nonatomic, readonly, assign) BOOL downloadedChecksumVerified;

@property (nonatomic, readonly, assign) BOOL isSandboxed;
@property (nonatomic, readonly, assign) BOOL canSelfReplaceApp;
@property (nonatomic, readonly, assign) BOOL isAppParentWritable;

/// Synchronous state flush invoked before spawning the update swap helper and calling exit(0).
@property (nonatomic, copy, nullable) dispatch_block_t onBeforeQuit;
/// Invoked on the main thread when a download starts so menu-bar triggers can reveal live progress.
@property (nonatomic, copy, nullable) dispatch_block_t onDownloadDidStart;

- (void)startAutomaticUpdateChecksIfEnabled;
- (void)checkForUpdatesInitiatedByUser:(BOOL)userInitiated;
- (void)checkForUpdatesInitiatedByUser:(BOOL)userInitiated suppressPopup:(BOOL)suppressPopup;
- (void)presentAvailableUpdateAlertIfPossible;
- (void)openDownloadedDMGAndShowInstructions;
- (void)cancelDownload;

#pragma mark - Pure Testable Helpers

+ (NSString *)latestReleaseAPIURLString;
+ (NSString *)releasesPageURLString;

+ (NSComparisonResult)compareVersion:(NSString *)lhs toVersion:(NSString *)rhs;
+ (BOOL)isVersion:(NSString *)remoteVersion newerThanVersion:(NSString *)localVersion;

+ (NSDictionary<NSString *, NSString *> *)parseSHA256Sums:(NSString *)text;
+ (SpectacleSelectedMacAssets *)selectMacAssetsFromAssets:(NSArray<SpectacleGitHubAsset *> *)assets;
+ (nullable SpectacleGitHubRelease *)parseReleaseDictionary:(NSDictionary *)dict;
+ (nullable SpectacleGitHubAsset *)preferredDownloadAssetForRelease:(SpectacleGitHubRelease *)release
                                                     canSelfReplace:(BOOL)canSelfReplace;

+ (NSString *)shellQuote:(NSString *)string;
+ (NSString *)escapeForAppleScript:(NSString *)string;
+ (NSString *)buildWritableSwapScriptForPID:(pid_t)pid tccServices:(NSArray<NSString *> *)tccServices;
+ (NSString *)buildPrivilegedSwapCommandForAppPath:(NSString *)appPath
                                        backupPath:(NSString *)backupPath
                                     stagedAppPath:(NSString *)stagedAppPath
                                      stageDirPath:(NSString *)stageDirPath
                                           zipPath:(NSString *)zipPath
                                      tempRootPath:(nullable NSString *)tempRootPath;
+ (NSString *)buildAppleScriptSourceForPrivilegedCommand:(NSString *)shellCommand;
+ (NSString *)buildUnprivilegedRelaunchScriptForPID:(pid_t)pid tccServices:(NSArray<NSString *> *)tccServices;
+ (nullable NSString *)firstAppBundlePathInDirectory:(NSString *)directoryPath;

@end

NS_ASSUME_NONNULL_END
