#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const SpectacleAccessibilitySettingsURLString;
extern NSString * const SpectacleLastAuthorizedAccessibilityBuildDefaultsKey;
extern NSString * const SpectacleLastAccessibilityResetAttemptBuildDefaultsKey;
extern NSString * const SpectaclePendingPostUpdateAccessibilityGrantDefaultsKey;
extern NSString * const SpectaclePermissionsDidChangeNotification;

@interface SpectaclePermissionsManager : NSObject

+ (instancetype)sharedManager;

+ (NSArray<NSString *> *)managedTCCServices;
+ (NSString *)bundleIdentifier;
+ (BOOL)isSandboxed;
+ (BOOL)isAdHocSigned;
+ (NSArray<NSString *> *)automaticPostUpdateTCCServices;

+ (NSString *)manualResetCommandForBundleIdentifier:(NSString *)bundleIdentifier;
+ (NSString *)gatekeeperQuarantineCommandForAppPath:(nullable NSString *)appPath;

+ (nullable NSString *)sha256HexForFileAtPath:(NSString *)path;
+ (NSString *)buildMarkerForShortVersion:(nullable NSString *)shortVersion
                            buildVersion:(nullable NSString *)buildVersion
                        executableDigest:(nullable NSString *)executableDigest;

+ (BOOL)shouldOfferPostUpdateResetForCurrentMarker:(NSString *)currentMarker
                              lastAuthorizedMarker:(nullable NSString *)lastAuthorizedMarker
                          lastResetAttemptedMarker:(nullable NSString *)lastResetAttemptedMarker
                                         isTrusted:(BOOL)isTrusted;

@property (nonatomic, readonly, copy) NSString *currentBuildMarker;
@property (nonatomic, readonly, assign) BOOL isAccessibilityTrusted;
@property (nonatomic, readonly, assign) BOOL isPostUpdateAccessibilityStale;

- (BOOL)evaluateAccessibilityStateWithTrusted:(BOOL)isTrusted
                                currentMarker:(NSString *)currentMarker
                                 userDefaults:(NSUserDefaults *)userDefaults;
- (BOOL)evaluateAndRecordCurrentAccessibilityState;
- (void)markResetAttemptedForCurrentBuild;
- (void)markResetAttemptedForMarker:(NSString *)marker userDefaults:(NSUserDefaults *)userDefaults;

- (void)setPendingPostUpdateAccessibilityGrant:(BOOL)pending;
- (void)setPendingPostUpdateAccessibilityGrant:(BOOL)pending userDefaults:(NSUserDefaults *)userDefaults;
- (BOOL)consumePendingPostUpdateAccessibilityGrant;
- (BOOL)consumePendingPostUpdateAccessibilityGrantFromUserDefaults:(NSUserDefaults *)userDefaults;

- (void)startMonitoringAccessibilityTrustWithGrantedHandler:(nullable dispatch_block_t)handler;
- (void)stopMonitoringAccessibilityTrust;

- (BOOL)resetAccessibilityPermissionWithError:(NSError * _Nullable * _Nullable)error;
- (void)openAccessibilitySettings;
- (void)promptSystemAccessibilityDialog;
- (void)copyCommandToPasteboard:(NSString *)command;

- (void)resetAndOpenAccessibilitySettingsFromWindow:(nullable NSWindow *)window
                                   confirmIfTrusted:(BOOL)confirmIfTrusted;
- (void)presentSandboxedResetInstructionsFromWindow:(nullable NSWindow *)window;

@end

NS_ASSUME_NONNULL_END
