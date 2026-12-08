#import <XCTest/XCTest.h>

#import "SpectaclePermissionsManager.h"
#import "SpectacleUpdateController.h"

@interface SpectacleUpdateAndPermissionsTests : XCTestCase
@end

@implementation SpectacleUpdateAndPermissionsTests

#pragma mark - Helpers

- (NSString *)runShellAndCaptureStdout:(NSString *)script arguments:(NSArray<NSString *> *)arguments exitCode:(int *)exitCode
{
  NSMutableArray<NSString *> *fullArgs = [NSMutableArray arrayWithObjects:@"-c", script, @"test-sh", nil];
  if (arguments.count > 0) {
    [fullArgs addObjectsFromArray:arguments];
  }

  NSTask *task = [NSTask new];
  task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
  task.arguments = fullArgs;
  task.standardInput = [NSFileHandle fileHandleWithNullDevice];
  NSPipe *stdoutPipe = [NSPipe pipe];
  NSPipe *stderrPipe = [NSPipe pipe];
  task.standardOutput = stdoutPipe;
  task.standardError = stderrPipe;

  NSError *error = nil;
  XCTAssertTrue([task launchAndReturnError:&error], @"Failed to launch /bin/sh: %@", error);
  NSData *data = [stdoutPipe.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
  [stderrPipe.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
  [task waitUntilExit];
  if (exitCode) {
    *exitCode = task.terminationStatus;
  }
  return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

- (void)assertShellSyntaxValid:(NSString *)script
{
  NSTask *task = [NSTask new];
  task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
  task.arguments = @[@"-n", @"-c", script];
  task.standardInput = [NSFileHandle fileHandleWithNullDevice];
  task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  NSPipe *stderrPipe = [NSPipe pipe];
  task.standardError = stderrPipe;

  NSError *error = nil;
  XCTAssertTrue([task launchAndReturnError:&error], @"Failed to launch /bin/sh -n: %@", error);
  NSData *stderrData = [stderrPipe.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
  [task waitUntilExit];
  NSString *stderrText = [[NSString alloc] initWithData:stderrData encoding:NSUTF8StringEncoding];
  XCTAssertEqual(task.terminationStatus, 0, @"Shell syntax invalid: %@", stderrText);
}

#pragma mark - SemVer Tests

- (void)testSemVerParsingAndPrefixes
{
  SpectacleSemVer *v1 = [SpectacleSemVer parse:@"v1.4.2"];
  XCTAssertNotNil(v1);
  XCTAssertEqual(v1.major, 1);
  XCTAssertEqual(v1.minor, 4);
  XCTAssertEqual(v1.patch, 2);
  XCTAssertFalse(v1.isPrerelease);

  SpectacleSemVer *v2 = [SpectacleSemVer parse:@"  V2.5  "];
  XCTAssertNotNil(v2);
  XCTAssertEqual(v2.major, 2);
  XCTAssertEqual(v2.minor, 5);
  XCTAssertEqual(v2.patch, 0);

  SpectacleSemVer *v3 = [SpectacleSemVer parse:@"3"];
  XCTAssertNotNil(v3);
  XCTAssertEqual(v3.major, 3);
  XCTAssertEqual(v3.minor, 0);
  XCTAssertEqual(v3.patch, 0);

  XCTAssertNil([SpectacleSemVer parse:@""]);
  XCTAssertNil([SpectacleSemVer parse:@"v"]);
  XCTAssertNil([SpectacleSemVer parse:@"1.2.x"]);
  XCTAssertNil([SpectacleSemVer parse:@"1.2.0-"]);
  XCTAssertNil([SpectacleSemVer parse:@"+build"]);
}

- (void)testSemVerOrderingCoreTwoPartAndPrefixes
{
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"v1.4" toVersion:@"1.4.0"], NSOrderedSame);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"V2" toVersion:@"2.0.0"], NSOrderedSame);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4" toVersion:@"1.4.1"], NSOrderedAscending);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.9" toVersion:@"1.4.10"], NSOrderedAscending);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.10.0" toVersion:@"1.2.0"], NSOrderedDescending);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"2.0" toVersion:@"1.99.99"], NSOrderedDescending);

  XCTAssertTrue([SpectacleUpdateController isVersion:@"v1.4.1" newerThanVersion:@"1.4.0"]);
  XCTAssertTrue([SpectacleUpdateController isVersion:@"1.5" newerThanVersion:@"1.4.9"]);
  XCTAssertFalse([SpectacleUpdateController isVersion:@"1.4.0" newerThanVersion:@"v1.4"]);
  XCTAssertFalse([SpectacleUpdateController isVersion:@"1.3.9" newerThanVersion:@"1.4.0"]);
  XCTAssertFalse([SpectacleUpdateController isVersion:@"invalid" newerThanVersion:@"1.4.0"]);
}

- (void)testSemVerPrereleaseAndBuildMetadata
{
  // Pre-release < release
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.0-beta" toVersion:@"1.4.0"], NSOrderedAscending);
  XCTAssertTrue([SpectacleUpdateController isVersion:@"1.4.0" newerThanVersion:@"1.4.0-beta"]);
  XCTAssertFalse([SpectacleUpdateController isVersion:@"1.4.0-beta" newerThanVersion:@"1.4.0"]);
  XCTAssertTrue([SpectacleUpdateController isVersion:@"1.4.0-beta" newerThanVersion:@"1.3.9"]);

  // Pre-release identifier ordering
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.0-alpha" toVersion:@"1.4.0-alpha.1"], NSOrderedAscending);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.0-alpha.1" toVersion:@"1.4.0-alpha.beta"], NSOrderedAscending);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.0-beta.2" toVersion:@"1.4.0-beta.10"], NSOrderedAscending);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.0-beta.10" toVersion:@"1.4.0-rc.1"], NSOrderedAscending);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.0-rc.1" toVersion:@"1.4.0"], NSOrderedAscending);

  // Build metadata (+build) must be ignored in precedence
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.0+build.1" toVersion:@"1.4.0+build.2"], NSOrderedSame);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"v1.4.0+20261208" toVersion:@"1.4.0"], NSOrderedSame);
  XCTAssertFalse([SpectacleUpdateController isVersion:@"1.4.0+999" newerThanVersion:@"1.4.0+1"]);
  XCTAssertTrue([SpectacleUpdateController isVersion:@"1.4.0+build.1" newerThanVersion:@"1.4.0-rc.1+build.999"]);
  XCTAssertEqual([SpectacleUpdateController compareVersion:@"1.4.0-beta.1+aaa" toVersion:@"1.4.0-beta.1+bbb"], NSOrderedSame);
}

#pragma mark - SHA256SUMS.txt Parsing Tests

- (void)testParseSHA256SumsFormatsAndValidation
{
  NSString *digestA = @"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
  NSString *digestBUpper = @"ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789";
  NSString *digestC = @"fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
  NSString *digestD = @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  NSString *shortDigest = @"0123456789abcdef";
  NSString *longDigest = [digestA stringByAppendingString:@"00"];
  NSString *nonHexDigest = @"zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz";

  NSString *sample = [NSString stringWithFormat:
                      @"# release checksums\r\n"
                      @"\r\n"
                      @"%@  Spectacle-1.5.0-macOS-arm64.zip\r\n"
                      @"%@\tSpectacle-1.5.0-macOS-arm64.dmg\n"
                      @"%@ *Spectacle-1.5.0-binary.zip\n"
                      @"%@  *My App 1.5.0.dmg\n"
                      @"%@  too-short.zip\n"
                      @"%@  too-long.zip\n"
                      @"%@  non-hex.zip\n"
                      @"%@\n"
                      @"%@   \n",
                      digestA, digestBUpper, digestC, digestD,
                      shortDigest, longDigest, nonHexDigest, digestA, digestA];

  NSDictionary<NSString *, NSString *> *table = [SpectacleUpdateController parseSHA256Sums:sample];

  XCTAssertEqual(table.count, (NSUInteger)4);
  XCTAssertEqualObjects(table[@"Spectacle-1.5.0-macOS-arm64.zip"], digestA);
  XCTAssertEqualObjects(table[@"Spectacle-1.5.0-macOS-arm64.dmg"], digestBUpper.lowercaseString);
  XCTAssertEqualObjects(table[@"Spectacle-1.5.0-binary.zip"], digestC);
  XCTAssertEqualObjects(table[@"My App 1.5.0.dmg"], digestD);

  // Invalid entries must be ignored and no suffix matching allowed.
  XCTAssertNil(table[@"too-short.zip"]);
  XCTAssertNil(table[@"too-long.zip"]);
  XCTAssertNil(table[@"non-hex.zip"]);
  XCTAssertNil(table[@"arm64.zip"]);
}

- (void)testStreamingSHA256MultiChunkFile
{
  // Empty file vector: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
  NSString *tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
  [[NSFileManager defaultManager] createDirectoryAtPath:tempDir withIntermediateDirectories:YES attributes:nil error:nil];
  @try {
    NSString *emptyPath = [tempDir stringByAppendingPathComponent:@"empty.bin"];
    [[NSData data] writeToFile:emptyPath atomically:YES];
    XCTAssertEqualObjects([SpectaclePermissionsManager sha256HexForFileAtPath:emptyPath],
                          @"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");

    // 150 KiB (> 2x 64 KiB chunks) verified against /usr/bin/shasum -a 256.
    NSMutableData *bigData = [NSMutableData dataWithLength:(150 * 1024 + 137)];
    uint8_t *bytes = (uint8_t *)bigData.mutableBytes;
    for (NSUInteger i = 0; i < bigData.length; i++) {
      bytes[i] = (uint8_t)((i * 31 + 17) & 0xFF);
    }
    NSString *bigPath = [tempDir stringByAppendingPathComponent:@"big.bin"];
    [bigData writeToFile:bigPath atomically:YES];

    int exitCode = -1;
    NSString *shasumOut = [self runShellAndCaptureStdout:@"/usr/bin/shasum -a 256 \"$1\" | awk '{print $1}'"
                                               arguments:@[bigPath]
                                                exitCode:&exitCode];
    XCTAssertEqual(exitCode, 0);
    NSString *expected = [shasumOut stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    XCTAssertEqualObjects([SpectaclePermissionsManager sha256HexForFileAtPath:bigPath], expected);
  } @finally {
    [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
  }
}

#pragma mark - Asset Selection & Release Parsing Tests

- (SpectacleGitHubAsset *)assetNamed:(NSString *)name
{
  NSURL *url = [NSURL URLWithString:[@"https://example.com/releases/" stringByAppendingString:name]];
  return [[SpectacleGitHubAsset alloc] initWithName:name downloadURL:url size:1024];
}

- (void)testSelectMacAssetsPrefersMacOSAndIgnoresIOS
{
  NSArray<SpectacleGitHubAsset *> *assets = @[
    [self assetNamed:@"Spectacle-1.5.0-iOS.ipa"],
    [self assetNamed:@"Spectacle-1.5.0-iOS-unsigned.zip"],
    [self assetNamed:@"Spectacle-1.5.0-ios.dmg"],
    [self assetNamed:@"Spectacle-1.5.0.zip"],
    [self assetNamed:@"Spectacle-1.5.0-macOS-x86_64.zip"],
    [self assetNamed:@"Spectacle-1.5.0-macOS-arm64.zip"],
    [self assetNamed:@"Spectacle-1.5.0-other.dmg"],
    [self assetNamed:@"Spectacle-1.5.0-macOS-arm64.dmg"],
    [self assetNamed:@"extra-sha256-notes.txt"],
    [self assetNamed:@"SHA256SUMS.txt"],
  ];

  SpectacleSelectedMacAssets *selected = [SpectacleUpdateController selectMacAssetsFromAssets:assets];
  XCTAssertEqualObjects(selected.zipAsset.name, @"Spectacle-1.5.0-macOS-arm64.zip");
  XCTAssertEqualObjects(selected.dmgAsset.name, @"Spectacle-1.5.0-macOS-arm64.dmg");
  XCTAssertEqualObjects(selected.checksumAsset.name, @"SHA256SUMS.txt");
}

- (void)testSelectMacAssetsIgnoresIOSOnlyRelease
{
  NSArray<SpectacleGitHubAsset *> *assets = @[
    [self assetNamed:@"Spectacle-1.5.0.ipa"],
    [self assetNamed:@"Spectacle-1.5.0-ios.zip"],
    [self assetNamed:@"checksums-sha256.txt"],
  ];

  SpectacleSelectedMacAssets *selected = [SpectacleUpdateController selectMacAssetsFromAssets:assets];
  XCTAssertNil(selected.zipAsset);
  XCTAssertNil(selected.dmgAsset);
  XCTAssertEqualObjects(selected.checksumAsset.name, @"checksums-sha256.txt");
}

- (void)testSelectMacAssetsSupportsLegacyArm64Naming
{
  NSArray<SpectacleGitHubAsset *> *assets = @[
    [self assetNamed:@"Spectacle-1.4.0-arm64.dmg"],
    [self assetNamed:@"Spectacle-1.4.0-arm64.zip"],
    [self assetNamed:@"SHA256SUMS.txt"],
  ];

  SpectacleSelectedMacAssets *selected = [SpectacleUpdateController selectMacAssetsFromAssets:assets];
  XCTAssertEqualObjects(selected.zipAsset.name, @"Spectacle-1.4.0-arm64.zip");
  XCTAssertEqualObjects(selected.dmgAsset.name, @"Spectacle-1.4.0-arm64.dmg");
  XCTAssertEqualObjects(selected.checksumAsset.name, @"SHA256SUMS.txt");
}

- (void)testParseReleaseDictionaryFiltersDraftAndPrerelease
{
  NSDictionary *base = @{
    @"tag_name": @"v1.5.0",
    @"body": @"Release notes",
    @"html_url": @"https://github.com/streetdogg/spectacle/releases/tag/v1.5.0",
    @"draft": @NO,
    @"prerelease": @NO,
    @"assets": @[
      @{
        @"name": @"Spectacle-1.5.0-macOS-arm64.zip",
        @"browser_download_url": @"https://github.com/streetdogg/spectacle/releases/download/v1.5.0/Spectacle-1.5.0-macOS-arm64.zip",
        @"size": @(2048),
      },
      @{
        @"name": @"Spectacle-1.5.0-macOS-arm64.dmg",
        @"browser_download_url": @"https://github.com/streetdogg/spectacle/releases/download/v1.5.0/Spectacle-1.5.0-macOS-arm64.dmg",
        @"size": @(4096),
      },
      @{
        @"name": @"SHA256SUMS.txt",
        @"browser_download_url": @"https://github.com/streetdogg/spectacle/releases/download/v1.5.0/SHA256SUMS.txt",
        @"size": @(256),
      },
    ],
  };

  SpectacleGitHubRelease *release = [SpectacleUpdateController parseReleaseDictionary:base];
  XCTAssertNotNil(release);
  XCTAssertEqualObjects(release.version, @"1.5.0");
  XCTAssertEqualObjects(release.zipAsset.name, @"Spectacle-1.5.0-macOS-arm64.zip");
  XCTAssertEqualObjects(release.dmgAsset.name, @"Spectacle-1.5.0-macOS-arm64.dmg");
  XCTAssertEqualObjects(release.checksumAsset.name, @"SHA256SUMS.txt");

  // Preferred asset: .zip when self-replacing, .dmg when sandboxed/non-self-replacing.
  XCTAssertEqualObjects([SpectacleUpdateController preferredDownloadAssetForRelease:release canSelfReplace:YES].name,
                        @"Spectacle-1.5.0-macOS-arm64.zip");
  XCTAssertEqualObjects([SpectacleUpdateController preferredDownloadAssetForRelease:release canSelfReplace:NO].name,
                        @"Spectacle-1.5.0-macOS-arm64.dmg");

  NSMutableDictionary *draft = [base mutableCopy];
  draft[@"draft"] = @YES;
  XCTAssertNil([SpectacleUpdateController parseReleaseDictionary:draft]);

  NSMutableDictionary *pre = [base mutableCopy];
  pre[@"prerelease"] = @YES;
  XCTAssertNil([SpectacleUpdateController parseReleaseDictionary:pre]);
}

#pragma mark - Shell Quoting, AppleScript Escaping & Swap Scripts

- (void)testShellQuotingRoundTripsSpecialCharacters
{
  NSArray<NSString *> *trickyPaths = @[
    @"/Applications/Spectacle.app",
    @"/Users/O'Brien/My Apps/Spectacle's App.app",
    @"/tmp/dir with \"double quotes\" and \\backslash\\/$HOME/`id`/App.app",
    @"'''single'''quotes'''",
  ];

  for (NSString *path in trickyPaths) {
    NSString *quoted = [SpectacleUpdateController shellQuote:path];
    NSString *cmd = [NSString stringWithFormat:@"printf '%%s' %@", quoted];
    int exitCode = -1;
    NSString *output = [self runShellAndCaptureStdout:cmd arguments:nil exitCode:&exitCode];
    XCTAssertEqual(exitCode, 0);
    XCTAssertEqualObjects(output, path, @"Shell quote round-trip failed for: %@", path);
  }
}

- (void)testPrivilegedAppleScriptHandlesSpacesAndApostrophes
{
  NSString *appPath = @"/Users/O'Brien/My Apps/Spectacle \"Test\" \\1.app";
  NSString *backupPath = [appPath stringByAppendingString:@".backup.1234"];
  NSString *stagedPath = @"/tmp/O'Brien Stage/Spectacle.app";
  NSString *stageDir = @"/tmp/O'Brien Stage";
  NSString *zipPath = @"/tmp/O'Brien Zip/Spectacle's 1.5.0.zip";
  NSString *tempRoot = @"/tmp/O'Brien Root";

  NSString *cmd = [SpectacleUpdateController buildPrivilegedSwapCommandForAppPath:appPath
                                                                       backupPath:backupPath
                                                                    stagedAppPath:stagedPath
                                                                     stageDirPath:stageDir
                                                                          zipPath:zipPath
                                                                     tempRootPath:tempRoot];
  [self assertShellSyntaxValid:cmd];
  XCTAssertTrue([cmd containsString:@"ditto"]);
  XCTAssertTrue([cmd containsString:@"xattr -dr com.apple.quarantine"]);
  XCTAssertTrue([cmd containsString:@"chmod +x"]);
  // Privileged root script must NOT invoke tccutil (console user relaunch helper runs it instead).
  XCTAssertFalse([cmd containsString:@"tccutil"]);

  NSString *appleScriptSource = [SpectacleUpdateController buildAppleScriptSourceForPrivilegedCommand:cmd];
  XCTAssertTrue([appleScriptSource hasPrefix:@"do shell script \""]);
  XCTAssertTrue([appleScriptSource hasSuffix:@"\" with administrator privileges"]);

  // Compile (without executing) to verify valid AppleScript string literal escaping.
  NSAppleScript *script = [[NSAppleScript alloc] initWithSource:appleScriptSource];
  NSDictionary<NSString *, id> *compileError = nil;
  BOOL compiled = [script compileAndReturnError:&compileError];
  XCTAssertTrue(compiled, @"AppleScript failed to compile: %@", compileError);
}

- (void)testWritableSwapAndUnprivilegedRelaunchScripts
{
  NSArray<NSString *> *services = [SpectaclePermissionsManager managedTCCServices];
  NSString *swapScript = [SpectacleUpdateController buildWritableSwapScriptForPID:999999 tccServices:services];
  [self assertShellSyntaxValid:swapScript];

  XCTAssertTrue([swapScript containsString:@"while kill -0 999999"]);
  XCTAssertTrue([swapScript containsString:@"ditto \"$NEW_APP\" \"$APP\""]);
  XCTAssertTrue([swapScript containsString:@"xattr -dr com.apple.quarantine \"$APP\""]);
  XCTAssertTrue([swapScript containsString:@"chmod +x \"$APP/Contents/MacOS/\"*"]);
  XCTAssertTrue([swapScript containsString:@"tccutil reset 'Accessibility' \"$BUNDLE_ID\""]);
  XCTAssertFalse([swapScript containsString:@"reset All"]);
  XCTAssertFalse([swapScript containsString:@"reset 'All'"]);

  // Never allow "All" even if passed defensively.
  NSString *filteredScript = [SpectacleUpdateController buildWritableSwapScriptForPID:42 tccServices:@[@"All", @"Accessibility"]];
  XCTAssertFalse([filteredScript containsString:@"reset 'All'"]);
  XCTAssertTrue([filteredScript containsString:@"tccutil reset 'Accessibility' \"$BUNDLE_ID\""]);

  NSString *relaunchScript = [SpectacleUpdateController buildUnprivilegedRelaunchScriptForPID:999999 tccServices:services];
  [self assertShellSyntaxValid:relaunchScript];
  XCTAssertTrue([relaunchScript containsString:@"tccutil reset 'Accessibility' \"$BUNDLE_ID\""]);
  XCTAssertTrue([relaunchScript containsString:@"open \"$APP\""]);
}

- (void)testFirstAppBundleDiscoverySkipsMacOSXMetadata
{
  NSString *tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
  NSFileManager *fm = [NSFileManager defaultManager];
  [fm createDirectoryAtPath:[tempDir stringByAppendingPathComponent:@"__MACOSX"] withIntermediateDirectories:YES attributes:nil error:nil];
  [fm createFileAtPath:[tempDir stringByAppendingPathComponent:@"not-a-dir.app"] contents:[NSData data] attributes:nil];
  NSString *realApp = [tempDir stringByAppendingPathComponent:@"Spectacle.app"];
  [fm createDirectoryAtPath:realApp withIntermediateDirectories:YES attributes:nil error:nil];

  @try {
    NSString *found = [SpectacleUpdateController firstAppBundlePathInDirectory:tempDir];
    XCTAssertEqualObjects(found, realApp);
  } @finally {
    [fm removeItemAtPath:tempDir error:nil];
  }
}

#pragma mark - TCC Permissions Reset & Loop Guard Tests

- (void)testManagedTCCServicesAndCommands
{
  XCTAssertEqualObjects([SpectaclePermissionsManager managedTCCServices], @[@"Accessibility"]);

  NSString *resetCmd = [SpectaclePermissionsManager manualResetCommandForBundleIdentifier:@"com.divisiblebyzero.Spectacle"];
  XCTAssertEqualObjects(resetCmd, @"tccutil reset Accessibility \"com.divisiblebyzero.Spectacle\"");
  XCTAssertFalse([resetCmd containsString:@"All"]);

  NSString *quarantineCmd = [SpectaclePermissionsManager gatekeeperQuarantineCommandForAppPath:nil];
  XCTAssertEqualObjects(quarantineCmd, @"xattr -dr com.apple.quarantine \"/Applications/Spectacle.app\"");
}

- (void)testPostUpdateTCCGuardPreventsResetLoops
{
  NSString *suiteName = [NSString stringWithFormat:@"com.divisiblebyzero.Spectacle.Tests.%@", [NSUUID UUID].UUIDString];
  NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
  SpectaclePermissionsManager *manager = [SpectaclePermissionsManager new];

  NSString *buildA = [SpectaclePermissionsManager buildMarkerForShortVersion:@"1.4.0" buildVersion:@"100" executableDigest:@"aaaa"];
  NSString *buildB = [SpectaclePermissionsManager buildMarkerForShortVersion:@"1.5.0" buildVersion:@"101" executableDigest:@"bbbb"];
  NSString *buildBRebuild = [SpectaclePermissionsManager buildMarkerForShortVersion:@"1.5.0" buildVersion:@"101" executableDigest:@"cccc"];

  @try {
    // 1. Fresh install, untrusted: do NOT trigger post-update reset banner.
    XCTAssertFalse([manager evaluateAccessibilityStateWithTrusted:NO currentMarker:buildA userDefaults:defaults]);

    // 2. User grants permission on build A: record marker.
    XCTAssertFalse([manager evaluateAccessibilityStateWithTrusted:YES currentMarker:buildA userDefaults:defaults]);
    XCTAssertEqualObjects([defaults stringForKey:SpectacleLastAuthorizedAccessibilityBuildDefaultsKey], buildA);

    // 3. Same build A relaunched after user manually revoked permission: not a post-update change.
    XCTAssertFalse([manager evaluateAccessibilityStateWithTrusted:NO currentMarker:buildA userDefaults:defaults]);

    // 4. Upgraded to build B and untrusted: offer post-update reset once.
    XCTAssertTrue([manager evaluateAccessibilityStateWithTrusted:NO currentMarker:buildB userDefaults:defaults]);

    // 5. Mark reset attempted for build B immediately: subsequent launches on build B MUST NOT loop.
    [manager markResetAttemptedForMarker:buildB userDefaults:defaults];
    XCTAssertFalse([manager evaluateAccessibilityStateWithTrusted:NO currentMarker:buildB userDefaults:defaults]);

    // 6. Local ad-hoc rebuild at same version/build number but new executable SHA-256: offers reset again.
    XCTAssertTrue([manager evaluateAccessibilityStateWithTrusted:NO currentMarker:buildBRebuild userDefaults:defaults]);

    // 7. Re-authorized on rebuilt binary: updates authorized marker and clears reset-attempt marker.
    XCTAssertFalse([manager evaluateAccessibilityStateWithTrusted:YES currentMarker:buildBRebuild userDefaults:defaults]);
    XCTAssertEqualObjects([defaults stringForKey:SpectacleLastAuthorizedAccessibilityBuildDefaultsKey], buildBRebuild);
    XCTAssertNil([defaults stringForKey:SpectacleLastAccessibilityResetAttemptBuildDefaultsKey]);
  } @finally {
    [defaults removePersistentDomainForName:suiteName];
  }
}

#pragma mark - End-to-End Swap, Rollback & Ditto Round-Trip Tests

- (void)createFakeAppAtPath:(NSString *)appPath payload:(NSString *)payload permissions:(NSUInteger)mode
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *macOSDir = [[appPath stringByAppendingPathComponent:@"Contents"] stringByAppendingPathComponent:@"MacOS"];
  XCTAssertTrue([fm createDirectoryAtPath:macOSDir withIntermediateDirectories:YES attributes:nil error:nil]);
  NSString *binPath = [macOSDir stringByAppendingPathComponent:@"Spectacle"];
  XCTAssertTrue([[payload dataUsingEncoding:NSUTF8StringEncoding] writeToFile:binPath atomically:YES]);
  XCTAssertTrue([fm setAttributes:@{NSFilePosixPermissions: @(mode)} ofItemAtPath:binPath error:nil]);
}

- (void)testWritableSwapScriptExecutesAtomicallyWithSpacesAndApostrophes
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *sandbox = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"spectacle-swap-%@", [NSUUID UUID].UUIDString]];
  NSString *installDir = [sandbox stringByAppendingPathComponent:@"O'Brien's Apps"];
  NSString *targetApp = [installDir stringByAppendingPathComponent:@"Spectacle.app"];
  NSString *tempRoot = [sandbox stringByAppendingPathComponent:@"update root"];
  NSString *stageDir = [tempRoot stringByAppendingPathComponent:@"stage"];
  NSString *stagedApp = [stageDir stringByAppendingPathComponent:@"Spectacle.app"];
  NSString *zipPath = [tempRoot stringByAppendingPathComponent:@"Spectacle-1.5.0-macOS-arm64.zip"];
  NSString *fakeBin = [sandbox stringByAppendingPathComponent:@"bin"];
  NSString *logPath = [sandbox stringByAppendingPathComponent:@"calls.log"];

  @try {
    [self createFakeAppAtPath:targetApp payload:@"v1.4.0" permissions:0755];
    [self createFakeAppAtPath:stagedApp payload:@"v1.5.0" permissions:0644];
    XCTAssertTrue([fm createFileAtPath:zipPath contents:[@"zip" dataUsingEncoding:NSUTF8StringEncoding] attributes:nil]);
    XCTAssertTrue([fm createDirectoryAtPath:fakeBin withIntermediateDirectories:YES attributes:nil error:nil]);

    // Stub open & tccutil so we verify exact arguments without touching host TCC or launching apps.
    NSString *tccStub = [NSString stringWithFormat:@"#!/bin/sh\nprintf 'tccutil:%%s\\n' \"$*\" >> '%@'\n", logPath];
    NSString *openStub = [NSString stringWithFormat:@"#!/bin/sh\nprintf 'open:%%s\\n' \"$*\" >> '%@'\n", logPath];
    NSString *tccStubPath = [fakeBin stringByAppendingPathComponent:@"tccutil"];
    NSString *openStubPath = [fakeBin stringByAppendingPathComponent:@"open"];
    [tccStub writeToFile:tccStubPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [openStub writeToFile:openStubPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:tccStubPath error:nil];
    [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:openStubPath error:nil];

    // Obtain a guaranteed-exited PID.
    NSTask *noop = [NSTask new];
    noop.executableURL = [NSURL fileURLWithPath:@"/usr/bin/true"];
    XCTAssertTrue([noop launchAndReturnError:nil]);
    pid_t exitedPID = noop.processIdentifier;
    [noop waitUntilExit];

    NSString *script = [SpectacleUpdateController buildWritableSwapScriptForPID:exitedPID
                                                                    tccServices:[SpectaclePermissionsManager managedTCCServices]];

    NSTask *runner = [NSTask new];
    runner.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    runner.arguments = @[@"-c", script, @"update-helper", targetApp, stagedApp, stageDir, zipPath, @"com.divisiblebyzero.Spectacle", tempRoot];
    NSMutableDictionary<NSString *, NSString *> *env = [NSProcessInfo.processInfo.environment mutableCopy];
    env[@"PATH"] = [NSString stringWithFormat:@"%@:/usr/bin:/bin:/usr/sbin:/sbin", fakeBin];
    runner.environment = env;
    runner.standardInput = [NSFileHandle fileHandleWithNullDevice];
    runner.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    runner.standardError = [NSFileHandle fileHandleWithNullDevice];
    XCTAssertTrue([runner launchAndReturnError:nil]);
    [runner waitUntilExit];
    XCTAssertEqual(runner.terminationStatus, 0);

    NSString *installedBin = [[targetApp stringByAppendingPathComponent:@"Contents/MacOS"] stringByAppendingPathComponent:@"Spectacle"];
    NSString *installedPayload = [NSString stringWithContentsOfFile:installedBin encoding:NSUTF8StringEncoding error:nil];
    XCTAssertEqualObjects(installedPayload, @"v1.5.0");

    NSNumber *perms = [fm attributesOfItemAtPath:installedBin error:nil][NSFilePosixPermissions];
    XCTAssertTrue((perms.unsignedIntegerValue & 0111) == 0111, @"Expected executable bit restored, got %lo", perms.unsignedLongValue);

    XCTAssertFalse([fm fileExistsAtPath:tempRoot], @"Expected staging tempRoot to be removed");
    NSArray<NSString *> *remaining = [fm contentsOfDirectoryAtPath:installDir error:nil];
    XCTAssertEqualObjects(remaining, @[@"Spectacle.app"]);

    NSString *calls = [NSString stringWithContentsOfFile:logPath encoding:NSUTF8StringEncoding error:nil];
    NSString *expectedCalls = [NSString stringWithFormat:@"tccutil:reset Accessibility com.divisiblebyzero.Spectacle\nopen:%@\n", targetApp];
    XCTAssertEqualObjects(calls, expectedCalls);
  } @finally {
    [fm removeItemAtPath:sandbox error:nil];
  }
}

- (void)testPrivilegedSwapCommandSwapsAndRollsBackCleanly
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *sandbox = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"spectacle-priv-%@", [NSUUID UUID].UUIDString]];
  NSString *installDir = [sandbox stringByAppendingPathComponent:@"O'Brien's \"Apps\""];
  NSString *targetApp = [installDir stringByAppendingPathComponent:@"Spectacle.app"];
  NSString *backupApp = [targetApp stringByAppendingString:@".backup.test"];
  NSString *tempRoot = [sandbox stringByAppendingPathComponent:@"tmp root"];
  NSString *stageDir = [tempRoot stringByAppendingPathComponent:@"stage"];
  NSString *stagedApp = [stageDir stringByAppendingPathComponent:@"Spectacle.app"];
  NSString *zipPath = [tempRoot stringByAppendingPathComponent:@"update's.zip"];

  @try {
    // 1. Successful swap with spaces, apostrophes, and double quotes.
    [self createFakeAppAtPath:targetApp payload:@"v1.4.0" permissions:0755];
    [self createFakeAppAtPath:stagedApp payload:@"v1.5.0" permissions:0644];
    XCTAssertTrue([fm createFileAtPath:zipPath contents:[NSData data] attributes:nil]);

    NSString *cmd = [SpectacleUpdateController buildPrivilegedSwapCommandForAppPath:targetApp
                                                                         backupPath:backupApp
                                                                      stagedAppPath:stagedApp
                                                                       stageDirPath:stageDir
                                                                            zipPath:zipPath
                                                                       tempRootPath:tempRoot];
    int exitCode = -1;
    [self runShellAndCaptureStdout:cmd arguments:nil exitCode:&exitCode];
    XCTAssertEqual(exitCode, 0);

    NSString *installedBin = [[targetApp stringByAppendingPathComponent:@"Contents/MacOS"] stringByAppendingPathComponent:@"Spectacle"];
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:installedBin encoding:NSUTF8StringEncoding error:nil], @"v1.5.0");
    NSNumber *perms = [fm attributesOfItemAtPath:installedBin error:nil][NSFilePosixPermissions];
    XCTAssertTrue((perms.unsignedIntegerValue & 0111) == 0111);
    XCTAssertFalse([fm fileExistsAtPath:backupApp]);
    XCTAssertFalse([fm fileExistsAtPath:tempRoot]);

    // 2. Failed swap (missing staged bundle) MUST restore original app from backup.
    NSString *missingStaged = [sandbox stringByAppendingPathComponent:@"does-not-exist.app"];
    NSString *failCmd = [SpectacleUpdateController buildPrivilegedSwapCommandForAppPath:targetApp
                                                                             backupPath:backupApp
                                                                          stagedAppPath:missingStaged
                                                                           stageDirPath:stageDir
                                                                                zipPath:zipPath
                                                                           tempRootPath:nil];
    int failExitCode = 0;
    [self runShellAndCaptureStdout:failCmd arguments:nil exitCode:&failExitCode];
    XCTAssertNotEqual(failExitCode, 0);
    XCTAssertTrue([fm fileExistsAtPath:targetApp]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:installedBin encoding:NSUTF8StringEncoding error:nil], @"v1.5.0");
    XCTAssertFalse([fm fileExistsAtPath:backupApp]);
  } @finally {
    [fm removeItemAtPath:sandbox error:nil];
  }
}

- (void)testDittoRoundTripPreservesSymlinkAndAppDiscovery
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *sandbox = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"spectacle-ditto-%@", [NSUUID UUID].UUIDString]];
  NSString *srcApp = [sandbox stringByAppendingPathComponent:@"src/Spectacle.app"];
  NSString *zipPath = [sandbox stringByAppendingPathComponent:@"Spectacle-1.5.0-macOS-arm64.zip"];
  NSString *extractDir = [sandbox stringByAppendingPathComponent:@"extract"];

  @try {
    [self createFakeAppAtPath:srcApp payload:@"bin" permissions:0755];
    NSString *linkPath = [srcApp stringByAppendingPathComponent:@"Contents/CurrentLink"];
    XCTAssertTrue([fm createSymbolicLinkAtPath:linkPath withDestinationPath:@"MacOS/Spectacle" error:nil]);
    XCTAssertTrue([fm createDirectoryAtPath:extractDir withIntermediateDirectories:YES attributes:nil error:nil]);

    int packCode = -1;
    [self runShellAndCaptureStdout:@"/usr/bin/ditto -c -k --sequesterRsrc --keepParent \"$1\" \"$2\""
                         arguments:@[srcApp, zipPath]
                          exitCode:&packCode];
    XCTAssertEqual(packCode, 0);

    int unpackCode = -1;
    [self runShellAndCaptureStdout:@"/usr/bin/ditto -xk \"$1\" \"$2\""
                         arguments:@[zipPath, extractDir]
                          exitCode:&unpackCode];
    XCTAssertEqual(unpackCode, 0);

    NSString *discovered = [SpectacleUpdateController firstAppBundlePathInDirectory:extractDir];
    XCTAssertEqualObjects(discovered, [extractDir stringByAppendingPathComponent:@"Spectacle.app"]);

    NSString *unpackedLink = [discovered stringByAppendingPathComponent:@"Contents/CurrentLink"];
    XCTAssertEqualObjects([fm destinationOfSymbolicLinkAtPath:unpackedLink error:nil], @"MacOS/Spectacle");
  } @finally {
    [fm removeItemAtPath:sandbox error:nil];
  }
}

- (void)testOnBeforeQuitAndDownloadStartCallbackRegistration
{
  SpectacleUpdateController *controller = [SpectacleUpdateController new];
  __block BOOL flushed = NO;
  __block BOOL started = NO;
  controller.onBeforeQuit = ^{
    flushed = YES;
  };
  controller.onDownloadDidStart = ^{
    started = YES;
  };
  XCTAssertNotNil(controller.onBeforeQuit);
  XCTAssertNotNil(controller.onDownloadDidStart);
  controller.onBeforeQuit();
  controller.onDownloadDidStart();
  XCTAssertTrue(flushed);
  XCTAssertTrue(started);
}

- (void)testRejectsNonHTTPSAssetURLs
{
  SpectacleGitHubAsset *httpZip = [[SpectacleGitHubAsset alloc] initWithName:@"Spectacle-1.7.0-macOS-arm64.zip"
                                                                 downloadURL:[NSURL URLWithString:@"http://example.com/app.zip"]
                                                                        size:100];
  SpectacleGitHubAsset *fileDmg = [[SpectacleGitHubAsset alloc] initWithName:@"Spectacle-1.7.0-macOS-arm64.dmg"
                                                                 downloadURL:[NSURL URLWithString:@"file:///tmp/app.dmg"]
                                                                        size:100];
  SpectacleGitHubAsset *httpSums = [[SpectacleGitHubAsset alloc] initWithName:@"SHA256SUMS.txt"
                                                                  downloadURL:[NSURL URLWithString:@"http://example.com/SHA256SUMS.txt"]
                                                                         size:64];
  SpectacleGitHubAsset *httpsZip = [self assetNamed:@"Spectacle-1.7.0-macOS-arm64.zip"];

  SpectacleSelectedMacAssets *rejected = [SpectacleUpdateController selectMacAssetsFromAssets:@[httpZip, fileDmg, httpSums]];
  XCTAssertNil(rejected.zipAsset);
  XCTAssertNil(rejected.dmgAsset);
  XCTAssertNil(rejected.checksumAsset);

  SpectacleSelectedMacAssets *mixed = [SpectacleUpdateController selectMacAssetsFromAssets:@[httpZip, httpsZip]];
  XCTAssertEqualObjects(mixed.zipAsset.downloadURL.scheme, @"https");
}

- (void)testPendingPostUpdateAccessibilityGrantIsOneShot
{
  NSString *suiteName = [NSString stringWithFormat:@"com.divisiblebyzero.Spectacle.Pending.%@", [NSUUID UUID].UUIDString];
  NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
  SpectaclePermissionsManager *manager = [SpectaclePermissionsManager new];
  @try {
    XCTAssertFalse([manager consumePendingPostUpdateAccessibilityGrantFromUserDefaults:defaults]);
    [manager setPendingPostUpdateAccessibilityGrant:YES userDefaults:defaults];
    XCTAssertTrue([manager consumePendingPostUpdateAccessibilityGrantFromUserDefaults:defaults]);
    XCTAssertFalse([manager consumePendingPostUpdateAccessibilityGrantFromUserDefaults:defaults]);
  } @finally {
    [defaults removePersistentDomainForName:suiteName];
  }
}

- (void)testAutomaticPostUpdateTCCServicesMatchesSigningMode
{
  NSArray<NSString *> *expected = [SpectaclePermissionsManager isAdHocSigned] ? @[@"Accessibility"] : @[];
  XCTAssertEqualObjects([SpectaclePermissionsManager automaticPostUpdateTCCServices], expected);
}

- (void)testRollbackScriptsCleanPartialDestinationBeforeRestore
{
  NSString *writable = [SpectacleUpdateController buildWritableSwapScriptForPID:123 tccServices:@[@"Accessibility"]];
  XCTAssertTrue([writable containsString:@"rm -rf \"$APP\"\n  mv \"$BACKUP\" \"$APP\""]);

  NSString *priv = [SpectacleUpdateController buildPrivilegedSwapCommandForAppPath:@"/Applications/Spectacle.app"
                                                                        backupPath:@"/Applications/Spectacle.app.backup.1"
                                                                     stagedAppPath:@"/tmp/stage/Spectacle.app"
                                                                      stageDirPath:@"/tmp/stage"
                                                                           zipPath:@"/tmp/app.zip"
                                                                      tempRootPath:nil];
  XCTAssertTrue([priv containsString:@"(rm -rf '/Applications/Spectacle.app'; mv '/Applications/Spectacle.app.backup.1' '/Applications/Spectacle.app'; exit 1)"]);
}

@end
