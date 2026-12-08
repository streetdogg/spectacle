#import "SpectaclePermissionsManager.h"

#import <ApplicationServices/ApplicationServices.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>

NSString * const SpectacleAccessibilitySettingsURLString = @"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
NSString * const SpectacleLastAuthorizedAccessibilityBuildDefaultsKey = @"LastAuthorizedAccessibilityBuild";
NSString * const SpectacleLastAccessibilityResetAttemptBuildDefaultsKey = @"LastAccessibilityResetAttemptBuild";
NSString * const SpectaclePendingPostUpdateAccessibilityGrantDefaultsKey = @"PendingPostUpdateAccessibilityGrant";
NSString * const SpectaclePermissionsDidChangeNotification = @"SpectaclePermissionsDidChangeNotification";

static NSString * const SpectacleDefaultBundleIdentifier = @"com.divisiblebyzero.Spectacle";
static NSString * const SpectacleDefaultAppPath = @"/Applications/Spectacle.app";
static NSString * const SpectaclePermissionsErrorDomain = @"com.divisiblebyzero.Spectacle.Permissions";
static const NSUInteger SpectacleHashChunkSize = 65536;
static const NSTimeInterval SpectacleTrustPollInterval = 1.5;

@implementation SpectaclePermissionsManager
{
  NSString *_cachedBuildMarker;
  NSTimer *_trustPollTimer;
  dispatch_block_t _trustGrantedHandler;
}

- (void)dealloc
{
  [_trustPollTimer invalidate];
}

+ (instancetype)sharedManager
{
  static SpectaclePermissionsManager *sharedInstance = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    sharedInstance = [SpectaclePermissionsManager new];
  });
  return sharedInstance;
}

+ (NSArray<NSString *> *)managedTCCServices
{
  // Strictly limit TCC resets to the single privacy service Spectacle uses; never use "All".
  return @[@"Accessibility"];
}

+ (NSString *)bundleIdentifier
{
  NSString *identifier = NSBundle.mainBundle.bundleIdentifier;
  return identifier.length > 0 ? identifier : SpectacleDefaultBundleIdentifier;
}

+ (BOOL)isSandboxed
{
  return NSProcessInfo.processInfo.environment[@"APP_SANDBOX_CONTAINER_ID"] != nil;
}

+ (BOOL)isAdHocSigned
{
  SecCodeRef selfCode = NULL;
  if (SecCodeCopySelf(kSecCSDefaultFlags, &selfCode) != errSecSuccess || selfCode == NULL) {
    return YES;
  }

  CFDictionaryRef infoRef = NULL;
  OSStatus status = SecCodeCopySigningInformation(selfCode, kSecCSSigningInformation, &infoRef);
  CFRelease(selfCode);
  if (status != errSecSuccess || infoRef == NULL) {
    return YES;
  }

  NSDictionary *info = CFBridgingRelease(infoRef);
  NSNumber *flagsNumber = info[(__bridge NSString *)kSecCodeInfoFlags];
  uint32_t flags = flagsNumber.unsignedIntValue;
  if ((flags & kSecCodeSignatureAdhoc) != 0) {
    return YES;
  }

  NSString *teamID = info[(__bridge NSString *)kSecCodeInfoTeamIdentifier];
  return (teamID.length == 0);
}

+ (NSArray<NSString *> *)automaticPostUpdateTCCServices
{
  // Developer ID builds keep a stable code requirement across updates and do not need automatic TCC resets.
  return [self isAdHocSigned] ? [self managedTCCServices] : @[];
}

+ (NSString *)doubleQuotedShellArgument:(NSString *)value
{
  NSString *escaped = [value stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
  escaped = [escaped stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
  escaped = [escaped stringByReplacingOccurrencesOfString:@"$" withString:@"\\$"];
  escaped = [escaped stringByReplacingOccurrencesOfString:@"`" withString:@"\\`"];
  return [NSString stringWithFormat:@"\"%@\"", escaped];
}

+ (NSString *)manualResetCommandForBundleIdentifier:(NSString *)bundleIdentifier
{
  NSString *resolvedID = bundleIdentifier.length > 0 ? bundleIdentifier : SpectacleDefaultBundleIdentifier;
  NSString *quotedID = [self doubleQuotedShellArgument:resolvedID];
  NSMutableArray<NSString *> *commands = [NSMutableArray array];
  for (NSString *service in [self managedTCCServices]) {
    [commands addObject:[NSString stringWithFormat:@"tccutil reset %@ %@", service, quotedID]];
  }
  return [commands componentsJoinedByString:@" && "];
}

+ (NSString *)gatekeeperQuarantineCommandForAppPath:(NSString *)appPath
{
  NSString *resolvedPath = appPath.length > 0 ? appPath : SpectacleDefaultAppPath;
  return [NSString stringWithFormat:@"xattr -dr com.apple.quarantine %@", [self doubleQuotedShellArgument:resolvedPath]];
}

+ (NSString *)sha256HexForFileAtPath:(NSString *)path
{
  if (path.length == 0) {
    return nil;
  }
  NSInputStream *stream = [NSInputStream inputStreamWithFileAtPath:path];
  if (!stream) {
    return nil;
  }
  [stream open];

  CC_SHA256_CTX ctx;
  CC_SHA256_Init(&ctx);

  uint8_t *buffer = malloc(SpectacleHashChunkSize);
  if (!buffer) {
    [stream close];
    return nil;
  }

  NSInteger bytesRead = 0;
  while ((bytesRead = [stream read:buffer maxLength:SpectacleHashChunkSize]) > 0) {
    CC_SHA256_Update(&ctx, buffer, (CC_LONG)bytesRead);
  }
  free(buffer);
  [stream close];

  if (bytesRead < 0) {
    return nil;
  }

  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256_Final(digest, &ctx);

  NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
    [hex appendFormat:@"%02x", digest[i]];
  }
  return [hex copy];
}

+ (NSString *)buildMarkerForShortVersion:(NSString *)shortVersion
                            buildVersion:(NSString *)buildVersion
                        executableDigest:(NSString *)executableDigest
{
  NSString *shortPart = shortVersion.length > 0 ? shortVersion : @"0";
  NSString *buildPart = buildVersion.length > 0 ? buildVersion : @"0";
  if (executableDigest.length > 0) {
    return [NSString stringWithFormat:@"%@|%@|%@", shortPart, buildPart, executableDigest.lowercaseString];
  }
  return [NSString stringWithFormat:@"%@|%@", shortPart, buildPart];
}

+ (BOOL)shouldOfferPostUpdateResetForCurrentMarker:(NSString *)currentMarker
                              lastAuthorizedMarker:(NSString *)lastAuthorizedMarker
                          lastResetAttemptedMarker:(NSString *)lastResetAttemptedMarker
                                         isTrusted:(BOOL)isTrusted
{
  if (isTrusted || currentMarker.length == 0 || lastAuthorizedMarker.length == 0) {
    return NO;
  }
  if ([lastAuthorizedMarker isEqualToString:currentMarker]) {
    return NO;
  }
  if (lastResetAttemptedMarker.length > 0 && [lastResetAttemptedMarker isEqualToString:currentMarker]) {
    return NO;
  }
  return YES;
}

- (NSString *)currentBuildMarker
{
  if (!_cachedBuildMarker) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *shortVersion = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *buildVersion = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    NSString *digest = [SpectaclePermissionsManager sha256HexForFileAtPath:bundle.executablePath];
    _cachedBuildMarker = [SpectaclePermissionsManager buildMarkerForShortVersion:shortVersion
                                                                    buildVersion:buildVersion
                                                                executableDigest:digest];
  }
  return _cachedBuildMarker;
}

- (BOOL)isAccessibilityTrusted
{
  return AXIsProcessTrustedWithOptions(NULL);
}

- (BOOL)isPostUpdateAccessibilityStale
{
  NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
  return [SpectaclePermissionsManager shouldOfferPostUpdateResetForCurrentMarker:self.currentBuildMarker
                                                            lastAuthorizedMarker:[defaults stringForKey:SpectacleLastAuthorizedAccessibilityBuildDefaultsKey]
                                                        lastResetAttemptedMarker:[defaults stringForKey:SpectacleLastAccessibilityResetAttemptBuildDefaultsKey]
                                                                       isTrusted:self.isAccessibilityTrusted];
}

- (BOOL)evaluateAccessibilityStateWithTrusted:(BOOL)isTrusted
                                currentMarker:(NSString *)currentMarker
                                 userDefaults:(NSUserDefaults *)userDefaults
{
  if (isTrusted) {
    if (currentMarker.length > 0) {
      NSString *previous = [userDefaults stringForKey:SpectacleLastAuthorizedAccessibilityBuildDefaultsKey];
      if (![previous isEqualToString:currentMarker]) {
        [userDefaults setObject:currentMarker forKey:SpectacleLastAuthorizedAccessibilityBuildDefaultsKey];
      }
      if ([userDefaults objectForKey:SpectacleLastAccessibilityResetAttemptBuildDefaultsKey] != nil) {
        [userDefaults removeObjectForKey:SpectacleLastAccessibilityResetAttemptBuildDefaultsKey];
      }
    }
    return NO;
  }

  return [SpectaclePermissionsManager shouldOfferPostUpdateResetForCurrentMarker:currentMarker
                                                            lastAuthorizedMarker:[userDefaults stringForKey:SpectacleLastAuthorizedAccessibilityBuildDefaultsKey]
                                                        lastResetAttemptedMarker:[userDefaults stringForKey:SpectacleLastAccessibilityResetAttemptBuildDefaultsKey]
                                                                       isTrusted:NO];
}

- (BOOL)evaluateAndRecordCurrentAccessibilityState
{
  return [self evaluateAccessibilityStateWithTrusted:self.isAccessibilityTrusted
                                       currentMarker:self.currentBuildMarker
                                        userDefaults:NSUserDefaults.standardUserDefaults];
}

- (void)markResetAttemptedForMarker:(NSString *)marker userDefaults:(NSUserDefaults *)userDefaults
{
  if (marker.length == 0) {
    return;
  }
  [userDefaults setObject:marker forKey:SpectacleLastAccessibilityResetAttemptBuildDefaultsKey];
  [userDefaults synchronize];
}

- (void)markResetAttemptedForCurrentBuild
{
  [self markResetAttemptedForMarker:self.currentBuildMarker userDefaults:NSUserDefaults.standardUserDefaults];
  [[NSNotificationCenter defaultCenter] postNotificationName:SpectaclePermissionsDidChangeNotification object:self];
}

- (void)setPendingPostUpdateAccessibilityGrant:(BOOL)pending userDefaults:(NSUserDefaults *)userDefaults
{
  if (pending) {
    [userDefaults setBool:YES forKey:SpectaclePendingPostUpdateAccessibilityGrantDefaultsKey];
  } else {
    [userDefaults removeObjectForKey:SpectaclePendingPostUpdateAccessibilityGrantDefaultsKey];
  }
}

- (void)setPendingPostUpdateAccessibilityGrant:(BOOL)pending
{
  [self setPendingPostUpdateAccessibilityGrant:pending userDefaults:NSUserDefaults.standardUserDefaults];
}

- (BOOL)consumePendingPostUpdateAccessibilityGrantFromUserDefaults:(NSUserDefaults *)userDefaults
{
  BOOL pending = [userDefaults boolForKey:SpectaclePendingPostUpdateAccessibilityGrantDefaultsKey];
  if (pending) {
    [userDefaults removeObjectForKey:SpectaclePendingPostUpdateAccessibilityGrantDefaultsKey];
  }
  return pending;
}

- (BOOL)consumePendingPostUpdateAccessibilityGrant
{
  return [self consumePendingPostUpdateAccessibilityGrantFromUserDefaults:NSUserDefaults.standardUserDefaults];
}

- (void)startMonitoringAccessibilityTrustWithGrantedHandler:(dispatch_block_t)handler
{
  _trustGrantedHandler = [handler copy];
  if (self.isAccessibilityTrusted) {
    [self handleAccessibilityTrustGranted];
    return;
  }
  if (_trustPollTimer) {
    return;
  }
  _trustPollTimer = [NSTimer scheduledTimerWithTimeInterval:SpectacleTrustPollInterval
                                                     target:self
                                                   selector:@selector(trustPollTimerFired:)
                                                   userInfo:nil
                                                    repeats:YES];
  _trustPollTimer.tolerance = 0.5;
}

- (void)stopMonitoringAccessibilityTrust
{
  [_trustPollTimer invalidate];
  _trustPollTimer = nil;
}

- (void)trustPollTimerFired:(NSTimer *)timer
{
  if (self.isAccessibilityTrusted) {
    [self handleAccessibilityTrustGranted];
  }
}

- (void)handleAccessibilityTrustGranted
{
  [self stopMonitoringAccessibilityTrust];
  [self evaluateAndRecordCurrentAccessibilityState];
  [self setPendingPostUpdateAccessibilityGrant:NO];
  [[NSNotificationCenter defaultCenter] postNotificationName:SpectaclePermissionsDidChangeNotification object:self];
  if (_trustGrantedHandler) {
    _trustGrantedHandler();
  }
}

- (BOOL)resetAccessibilityPermissionWithError:(NSError * _Nullable * _Nullable)error
{
  // Update the build marker immediately so Spectacle never enters a reset loop on future launches.
  [self markResetAttemptedForCurrentBuild];

  if ([SpectaclePermissionsManager isSandboxed]) {
    if (error) {
      *error = [NSError errorWithDomain:SpectaclePermissionsErrorDomain
                                   code:1
                               userInfo:@{
                                 NSLocalizedDescriptionKey: NSLocalizedString(@"PermissionsAlertSandboxedBody", @"Sandboxed tccutil unsupported message")
                               }];
    }
    return NO;
  }

  NSString *bundleID = [SpectaclePermissionsManager bundleIdentifier];
  for (NSString *service in [SpectaclePermissionsManager managedTCCServices]) {
    if ([service caseInsensitiveCompare:@"All"] == NSOrderedSame) {
      continue;
    }

    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/tccutil"];
    task.arguments = @[@"reset", service, bundleID];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    NSPipe *stderrPipe = [NSPipe pipe];
    task.standardError = stderrPipe;

    NSError *launchError = nil;
    if (![task launchAndReturnError:&launchError]) {
      if (error) {
        *error = launchError;
      }
      return NO;
    }

    NSData *stderrData = [stderrPipe.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
    [task waitUntilExit];

    if (task.terminationStatus != 0) {
      NSString *stderrText = [[NSString alloc] initWithData:stderrData encoding:NSUTF8StringEncoding];
      stderrText = [stderrText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
      if (error) {
        NSString *message = stderrText.length > 0
          ? stderrText
          : [NSString stringWithFormat:@"tccutil exited with status %d.", task.terminationStatus];
        *error = [NSError errorWithDomain:SpectaclePermissionsErrorDomain
                                     code:task.terminationStatus
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
      }
      return NO;
    }
  }

  [[NSNotificationCenter defaultCenter] postNotificationName:SpectaclePermissionsDidChangeNotification object:self];
  return YES;
}

- (void)openAccessibilitySettings
{
  NSURL *url = [NSURL URLWithString:SpectacleAccessibilitySettingsURLString];
  if (url) {
    [[NSWorkspace sharedWorkspace] openURL:url];
  }
}

- (void)promptSystemAccessibilityDialog
{
  NSDictionary *options = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
  AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
}

- (void)copyCommandToPasteboard:(NSString *)command
{
  if (command.length == 0) {
    return;
  }
  NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
  [pasteboard clearContents];
  [pasteboard setString:command forType:NSPasteboardTypeString];
}

- (void)presentAlert:(NSAlert *)alert
          fromWindow:(NSWindow *)window
   completionHandler:(void (^)(NSModalResponse response))handler
{
  if (window && window.isVisible) {
    [alert beginSheetModalForWindow:window completionHandler:handler];
  } else {
    NSModalResponse response = [alert runModal];
    if (handler) {
      handler(response);
    }
  }
}

- (void)presentSandboxedResetInstructionsFromWindow:(NSWindow *)window
{
  [self markResetAttemptedForCurrentBuild];

  NSString *command = [SpectaclePermissionsManager manualResetCommandForBundleIdentifier:[SpectaclePermissionsManager bundleIdentifier]];
  NSAlert *alert = [NSAlert new];
  alert.alertStyle = NSAlertStyleInformational;
  alert.messageText = NSLocalizedString(@"PermissionsAlertSandboxedTitle", @"Sandboxed reset alert title");
  alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"PermissionsAlertSandboxedInstructionsFormat", @"Sandboxed reset alert instructions"), command];
  [alert addButtonWithTitle:NSLocalizedString(@"PermissionsButtonCopyCommand", @"Copy Command button")];
  [alert addButtonWithTitle:NSLocalizedString(@"AccessibilityBannerOpenSettingsButton", @"Open System Settings button")];
  [alert addButtonWithTitle:NSLocalizedString(@"ButtonLabelAffirmative", @"OK")];

  [self presentAlert:alert fromWindow:window completionHandler:^(NSModalResponse response) {
    if (response == NSAlertFirstButtonReturn) {
      [self copyCommandToPasteboard:command];
    } else if (response == NSAlertSecondButtonReturn) {
      [self openAccessibilitySettings];
    }
  }];
}

- (void)performResetAndOpenSettingsFromWindow:(NSWindow *)window
{
  NSError *error = nil;
  if ([self resetAccessibilityPermissionWithError:&error]) {
    [self promptSystemAccessibilityDialog];
    [self openAccessibilitySettings];
    [self startMonitoringAccessibilityTrustWithGrantedHandler:_trustGrantedHandler];
    return;
  }

  NSString *command = [SpectaclePermissionsManager manualResetCommandForBundleIdentifier:[SpectaclePermissionsManager bundleIdentifier]];
  NSAlert *alert = [NSAlert new];
  alert.alertStyle = NSAlertStyleWarning;
  alert.messageText = NSLocalizedString(@"PermissionsAlertResetFailedTitle", @"Reset failed title");
  alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"PermissionsAlertResetFailedFormat", @"Reset failed body format"),
                           error.localizedDescription ?: @"",
                           command];
  [alert addButtonWithTitle:NSLocalizedString(@"AccessibilityBannerOpenSettingsButton", @"Open System Settings button")];
  [alert addButtonWithTitle:NSLocalizedString(@"PermissionsButtonCopyCommand", @"Copy Command button")];
  [alert addButtonWithTitle:NSLocalizedString(@"ButtonLabelAffirmative", @"OK")];

  [self presentAlert:alert fromWindow:window completionHandler:^(NSModalResponse response) {
    if (response == NSAlertFirstButtonReturn) {
      [self openAccessibilitySettings];
    } else if (response == NSAlertSecondButtonReturn) {
      [self copyCommandToPasteboard:command];
    }
  }];
}

- (void)resetAndOpenAccessibilitySettingsFromWindow:(NSWindow *)window
                                   confirmIfTrusted:(BOOL)confirmIfTrusted
{
  if ([SpectaclePermissionsManager isSandboxed]) {
    [self presentSandboxedResetInstructionsFromWindow:window];
    return;
  }

  if (confirmIfTrusted && self.isAccessibilityTrusted) {
    NSAlert *confirm = [NSAlert new];
    confirm.alertStyle = NSAlertStyleInformational;
    confirm.messageText = NSLocalizedString(@"PermissionsAlertConfirmResetTitle", @"Confirm permission reset title");
    confirm.informativeText = NSLocalizedString(@"PermissionsAlertConfirmResetBody", @"Confirm permission reset body");
    [confirm addButtonWithTitle:NSLocalizedString(@"PermissionsButtonResetAndOpenSettings", @"Reset & Open Settings button")];
    [confirm addButtonWithTitle:NSLocalizedString(@"ButtonLabelNegative", @"Cancel")];

    [self presentAlert:confirm fromWindow:window completionHandler:^(NSModalResponse response) {
      if (response == NSAlertFirstButtonReturn) {
        [self performResetAndOpenSettingsFromWindow:window];
      }
    }];
    return;
  }

  [self performResetAndOpenSettingsFromWindow:window];
}

@end
