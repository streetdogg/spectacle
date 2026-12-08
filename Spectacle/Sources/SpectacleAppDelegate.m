#import "SpectacleAppDelegate.h"

#import <stdlib.h>

#import "SpectacleAccessibilityElement.h"
#import "SpectacleDefaultShortcutHelpers.h"
#import "SpectacleMigratingShortcutStorage.h"
#import "SpectaclePermissionsManager.h"
#import "SpectaclePreferencesController.h"
#import "SpectacleScreenDetector.h"
#import "SpectacleShortcutJSONStorage.h"
#import "SpectacleShortcutManager.h"
#import "SpectacleShortcutUserDefaultsStorage.h"
#import "SpectacleUpdateController.h"
#import "SpectacleUtilities.h"
#import "SpectacleWindowPositionCalculator.h"
#import "SpectacleWindowPositionManager.h"

@implementation SpectacleAppDelegate
{
  NSStatusItem *_statusItem;
  NSMenuItem *_checkForUpdatesMenuItem;
  NSMenuItem *_disableShortcutsForAnHourMenuItem;
  NSMenuItem *_disableShortcutsForApplicationMenuItem;
  id<SpectacleShortcutStorage> _shortcutStorage;
  SpectacleShortcutManager *_shortcutManager;
  SpectacleWindowPositionManager *_windowPositionManager;
  SpectaclePreferencesController *_preferencesController;
  NSTimer *_disableShortcutsForAnHourTimer;
  NSSet<NSString *> *_blacklistedApplications;
  NSMutableSet<NSString *> *_disabledApplications;
  BOOL _shortcutsAreDisabledForAnHour;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
  [SpectacleUtilities registerDefaultsForBundle:[NSBundle mainBundle]];

  NSUserDefaults *userDefaults = [NSUserDefaults standardUserDefaults];
  _blacklistedApplications = [NSSet setWithArray:[userDefaults objectForKey:@"BlacklistedApplications"]];
  _disabledApplications = [NSMutableSet setWithArray:[userDefaults objectForKey:@"DisabledApplications"]];

  _shortcutStorage = [[SpectacleMigratingShortcutStorage alloc] initWithShortcutStorage:[SpectacleShortcutUserDefaultsStorage new]
                                                                   migrationDestination:[SpectacleShortcutJSONStorage new]];
  _shortcutManager = [[SpectacleShortcutManager alloc] initWithShortcutStorage:_shortcutStorage];

  SpectacleWindowPositionCalculator *windowPositionCalculator = [[SpectacleWindowPositionCalculator alloc] initWithErrorHandler:^(NSString *errorMessage) {
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"Encountered an unexpected error";
    alert.informativeText = errorMessage;
    [alert runModal];
  }];

  _windowPositionManager = [[SpectacleWindowPositionManager alloc] initWithScreenDetector:[SpectacleScreenDetector new]
                                                                 windowPositionCalculator:windowPositionCalculator
                                                                          sharedWorkspace:[NSWorkspace sharedWorkspace]];

  _preferencesController = [[SpectaclePreferencesController alloc] initWithShortcutManager:_shortcutManager
                                                                     windowPositionManager:_windowPositionManager
                                                                           shortcutStorage:_shortcutStorage];

  _shortcutsAreDisabledForAnHour = NO;

  [self observeNotifications];

  if ([userDefaults boolForKey:@"StatusItemEnabled"]) {
    [self enableStatusItem];
  }

  [self manageShortcuts];
  [self disableShortcutsIfFrontmostApplicationIsBlacklistedOrDisabled];

  __weak typeof(self) weakSelf = self;
  SpectacleUpdateController *updateController = [SpectacleUpdateController sharedController];
  updateController.onBeforeQuit = ^{
    [weakSelf flushPendingStateSynchronously];
  };
  updateController.onDownloadDidStart = ^{
    [weakSelf showGeneralPreferencesTab];
  };
  [updateController startAutomaticUpdateChecksIfEnabled];

  [self configureAccessibilityOnLaunch];
}

- (void)dealloc
{
  [[SpectaclePermissionsManager sharedManager] stopMonitoringAccessibilityTrust];
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [[NSWorkspace sharedWorkspace].notificationCenter removeObserver:self];
}

#pragma mark - Status item

- (void)enableStatusItem
{
  if (_statusItem) {
    return;
  }
  _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
  NSImage *statusImage = [NSBundle.mainBundle imageForResource:@"Spectacle Status Item"];
  statusImage.template = YES;
  _statusItem.button.image = statusImage;
  _statusItem.button.toolTip = [@"Spectacle " stringByAppendingString:SpectacleUtilities.applicationVersion];
  _statusItem.menu = [self statusMenu];
}

- (void)disableStatusItem
{
  if (_statusItem) {
    [[NSStatusBar systemStatusBar] removeStatusItem:_statusItem];
    _statusItem = nil;
  }
}

- (NSMenu *)statusMenu
{
  NSMenu *menu = [NSMenu new];
  menu.delegate = self;

  NSMenuItem *aboutItem = [[NSMenuItem alloc] initWithTitle:@"About Spectacle"
                                                     action:@selector(showAboutPanel:)
                                              keyEquivalent:@""];
  aboutItem.target = self;
  [menu addItem:aboutItem];

  _checkForUpdatesMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"MenuItemTitleCheckForUpdates", @"Check for Updates menu item")
                                                        action:@selector(checkForUpdates:)
                                                 keyEquivalent:@""];
  _checkForUpdatesMenuItem.target = self;
  [menu addItem:_checkForUpdatesMenuItem];

  [menu addItem:[NSMenuItem separatorItem]];

  NSMenuItem *preferencesItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"MenuItemTitleSettings", @"Settings menu item title")
                                                           action:@selector(showPreferencesWindow:)
                                                    keyEquivalent:@","];
  preferencesItem.target = self;
  [menu addItem:preferencesItem];

  NSMenuItem *hideFromMenuBarItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"MenuItemTitleHideFromMenuBar", @"Hide from Menu Bar menu item title")
                                                               action:@selector(hideFromMenuBar:)
                                                        keyEquivalent:@""];
  hideFromMenuBarItem.target = self;
  [menu addItem:hideFromMenuBarItem];

  [menu addItem:[NSMenuItem separatorItem]];

  NSMenuItem *disableItem = [[NSMenuItem alloc] initWithTitle:@"Disable Shortcuts" action:nil keyEquivalent:@""];
  NSMenu *disableMenu = [NSMenu new];
  disableMenu.autoenablesItems = NO;
  _disableShortcutsForAnHourMenuItem = [[NSMenuItem alloc] initWithTitle:@"For an Hour"
                                                                  action:@selector(disableOrEnableShortcutsForAnHour:)
                                                           keyEquivalent:@""];
  _disableShortcutsForAnHourMenuItem.target = self;
  [disableMenu addItem:_disableShortcutsForAnHourMenuItem];
  _disableShortcutsForApplicationMenuItem = [[NSMenuItem alloc] initWithTitle:@"For the Current Application"
                                                                       action:@selector(disableOrEnableShortcutsForApplication:)
                                                                keyEquivalent:@""];
  _disableShortcutsForApplicationMenuItem.target = self;
  [disableMenu addItem:_disableShortcutsForApplicationMenuItem];
  disableItem.submenu = disableMenu;
  [menu addItem:disableItem];

  [menu addItem:[NSMenuItem separatorItem]];

  NSMenuItem *restartItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"MenuItemTitleRestart", @"Restart Spectacle menu item title")
                                                       action:@selector(restartApplication:)
                                                keyEquivalent:@""];
  restartItem.target = self;
  [menu addItem:restartItem];

  NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Spectacle"
                                                    action:@selector(terminate:)
                                             keyEquivalent:@"q"];
  quitItem.target = NSApp;
  [menu addItem:quitItem];

  return menu;
}

#pragma mark - NSMenuDelegate

- (void)menuWillOpen:(NSMenu *)menu
{
  SpectacleUpdateController *updater = [SpectacleUpdateController sharedController];
  if (updater.state == SpectacleUpdateStateAvailable && updater.availableRelease) {
    _checkForUpdatesMenuItem.title = [NSString stringWithFormat:NSLocalizedString(@"MenuItemTitleUpdateAvailableFormat", @"Update available menu item"),
                                      updater.availableRelease.version];
  } else if (updater.state == SpectacleUpdateStateReadyToInstallDMG) {
    _checkForUpdatesMenuItem.title = NSLocalizedString(@"MenuItemTitleOpenDownloadedUpdate", @"Open downloaded update menu item");
  } else if (updater.isBusy && updater.statusMessage.length > 0) {
    _checkForUpdatesMenuItem.title = updater.statusMessage;
  } else {
    _checkForUpdatesMenuItem.title = NSLocalizedString(@"MenuItemTitleCheckForUpdates", @"Check for Updates menu item");
  }

  _disableShortcutsForAnHourMenuItem.state = _shortcutsAreDisabledForAnHour
    ? NSControlStateValueOn
    : NSControlStateValueOff;

  NSRunningApplication *frontmostApplication = [NSWorkspace sharedWorkspace].frontmostApplication;
  NSString *bundleIdentifier = frontmostApplication.bundleIdentifier;
  if (!bundleIdentifier || [_blacklistedApplications containsObject:bundleIdentifier]) {
    _disableShortcutsForApplicationMenuItem.title = @"For the Current Application";
    _disableShortcutsForApplicationMenuItem.state = NSControlStateValueOff;
    _disableShortcutsForApplicationMenuItem.enabled = NO;
  } else {
    NSString *applicationName = frontmostApplication.localizedName ?: @"the Current Application";
    _disableShortcutsForApplicationMenuItem.title = [NSString stringWithFormat:@"For %@", applicationName];
    _disableShortcutsForApplicationMenuItem.state = [_disabledApplications containsObject:bundleIdentifier]
      ? NSControlStateValueOn
      : NSControlStateValueOff;
    _disableShortcutsForApplicationMenuItem.enabled = YES;
  }
}

#pragma mark - Shortcut management

- (void)manageShortcuts
{
  SpectacleShortcutAction action = ^(SpectacleShortcut *shortcut) {
    [self->_windowPositionManager moveFrontmostWindowElement:[SpectacleAccessibilityElement frontmostWindowElement]
                                                      action:shortcut.windowAction];
  };

  NSArray<SpectacleShortcut *> *shortcuts = [_shortcutStorage loadShortcutsWithAction:action];
  if (shortcuts.count != 0) {
    NSMutableArray<SpectacleShortcut *> *mergedShortcuts = [shortcuts mutableCopy];
    NSMutableSet<NSString *> *existingNames = [NSMutableSet new];
    for (SpectacleShortcut *shortcut in shortcuts) {
      [existingNames addObject:shortcut.shortcutName];
    }
    for (SpectacleShortcut *defaultShortcut in SpectacleDefaultShortcutsWithAction(action)) {
      if (![existingNames containsObject:defaultShortcut.shortcutName]) {
        BOOL conflictsWithExisting = NO;
        for (SpectacleShortcut *existing in shortcuts) {
          if (!existing.isClearedShortcut && [existing isEqualToShortcut:defaultShortcut]) {
            conflictsWithExisting = YES;
            break;
          }
        }
        if (conflictsWithExisting) {
          [mergedShortcuts addObject:[[SpectacleShortcut alloc] initWithShortcutName:defaultShortcut.shortcutName
                                                                     shortcutKeyCode:-1
                                                                   shortcutModifiers:0
                                                                      shortcutAction:action]];
        } else {
          [mergedShortcuts addObject:defaultShortcut];
        }
      }
    }
    [_shortcutManager manageShortcuts:mergedShortcuts];
  } else {
    [_shortcutManager manageShortcuts:SpectacleDefaultShortcutsWithAction(action)];
  }
}

- (void)enableShortcutsIfPermittedForApplication:(NSRunningApplication *)application
{
  if (_shortcutsAreDisabledForAnHour) {
    return;
  }

  NSString *bundleIdentifier = application.bundleIdentifier;
  if (bundleIdentifier
      && ([_blacklistedApplications containsObject:bundleIdentifier]
          || [_disabledApplications containsObject:bundleIdentifier])) {
    return;
  }

  [_shortcutManager registerShortcuts];
}

- (void)enableShortcutsIfPermitted
{
  [self enableShortcutsIfPermittedForApplication:[NSWorkspace sharedWorkspace].frontmostApplication];
}

- (void)disableShortcutsIfFrontmostApplicationIsBlacklistedOrDisabled
{
  NSRunningApplication *frontmostApplication = [NSWorkspace sharedWorkspace].frontmostApplication;
  if (![_blacklistedApplications containsObject:frontmostApplication.bundleIdentifier]
      && ![_disabledApplications containsObject:frontmostApplication.bundleIdentifier]) {
    return;
  }
  [_shortcutManager unregisterShortcuts];
}

- (IBAction)disableOrEnableShortcutsForAnHour:(id)sender
{
  if (_shortcutsAreDisabledForAnHour) {
    _shortcutsAreDisabledForAnHour = NO;
    [_disableShortcutsForAnHourTimer invalidate];
    _disableShortcutsForAnHourTimer = nil;
    [self enableShortcutsIfPermitted];
  } else {
    _shortcutsAreDisabledForAnHour = YES;
    _disableShortcutsForAnHourTimer = [NSTimer scheduledTimerWithTimeInterval:3600
                                                                       target:self
                                                                     selector:@selector(disableOrEnableShortcutsForAnHour:)
                                                                     userInfo:nil
                                                                      repeats:NO];
    [_shortcutManager unregisterShortcuts];
  }
}

- (IBAction)disableOrEnableShortcutsForApplication:(id)sender
{
  NSRunningApplication *frontmostApplication = [NSWorkspace sharedWorkspace].frontmostApplication;
  NSString *bundleIdentifier = frontmostApplication.bundleIdentifier;
  if (!bundleIdentifier) {
    return;
  }
  if ([_disabledApplications containsObject:bundleIdentifier]) {
    [_disabledApplications removeObject:bundleIdentifier];
    [self enableShortcutsIfPermitted];
  } else {
    [_disabledApplications addObject:bundleIdentifier];
    [_shortcutManager unregisterShortcuts];
  }
  [NSUserDefaults.standardUserDefaults setObject:_disabledApplications.allObjects forKey:@"DisabledApplications"];
  [[NSNotificationCenter defaultCenter] postNotificationName:@"SpectacleDisabledApplicationsDidChangeNotification" object:self];
}

#pragma mark - Actions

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

- (IBAction)showAboutPanel:(id)sender
{
  [self activateApplication];
  [NSApp orderFrontStandardAboutPanel:sender];
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem
{
  if (menuItem.action == @selector(restartApplication:)) {
    return [SpectacleUpdateController sharedController].state != SpectacleUpdateStateInstalling;
  }
  return YES;
}

- (void)showGeneralPreferencesTab
{
  [self activateApplication];
  [_preferencesController selectTabWithIdentifier:SpectacleSettingsTabGeneralIdentifier animated:NO];
  [_preferencesController showWindow:self];
}

- (void)flushPendingStateSynchronously
{
  if (_disabledApplications) {
    [NSUserDefaults.standardUserDefaults setObject:_disabledApplications.allObjects forKey:@"DisabledApplications"];
  }
  [NSUserDefaults.standardUserDefaults synchronize];
  CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
}

- (IBAction)checkForUpdates:(id)sender
{
  SpectacleUpdateController *updater = [SpectacleUpdateController sharedController];
  if (updater.isBusy) {
    [self showGeneralPreferencesTab];
  } else if (updater.state == SpectacleUpdateStateAvailable || updater.state == SpectacleUpdateStateReadyToInstallDMG) {
    [updater presentAvailableUpdateAlertIfPossible];
  } else {
    [updater checkForUpdatesInitiatedByUser:YES];
  }
}

- (IBAction)showPreferencesWindow:(id)sender
{
  [self activateApplication];
  [_preferencesController showWindow:sender];
}

- (IBAction)hideFromMenuBar:(id)sender
{
  NSUserDefaults *userDefaults = NSUserDefaults.standardUserDefaults;
  if (![userDefaults boolForKey:@"BackgroundAlertSuppressed"]) {
    [self activateApplication];
    [SpectacleUtilities displayRunningInBackgroundAlertWithCallback:^(BOOL isConfirmed, BOOL isSuppressed) {
      if (!isConfirmed) {
        return;
      }
      [userDefaults setBool:isSuppressed forKey:@"BackgroundAlertSuppressed"];
      [userDefaults setBool:NO forKey:@"StatusItemEnabled"];
      [[NSNotificationCenter defaultCenter] postNotificationName:@"SpectacleStatusItemDisabledNotification" object:self];
    }];
    return;
  }
  [userDefaults setBool:NO forKey:@"StatusItemEnabled"];
  [[NSNotificationCenter defaultCenter] postNotificationName:@"SpectacleStatusItemDisabledNotification" object:self];
}

- (IBAction)restartApplication:(id)sender
{
  [self flushPendingStateSynchronously];

  pid_t pid = NSProcessInfo.processInfo.processIdentifier;
  NSString *relaunchScript = [SpectacleUpdateController buildUnprivilegedRelaunchScriptForPID:pid tccServices:@[]];
  NSTask *task = [NSTask new];
  task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
  task.arguments = @[@"-c", relaunchScript, @"relaunch-helper", NSBundle.mainBundle.bundlePath, @""];
  task.standardInput = [NSFileHandle fileHandleWithNullDevice];
  task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  task.standardError = [NSFileHandle fileHandleWithNullDevice];

  NSError *error = nil;
  if (![task launchAndReturnError:&error]) {
    NSLog(@"Failed to schedule Spectacle relaunch: %@", error.localizedDescription);
    return;
  }
  exit(0);
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)visibleWindows
{
  [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"StatusItemEnabled"];
  [self enableStatusItem];
  [[NSNotificationCenter defaultCenter] postNotificationName:@"SpectacleStatusItemEnabledNotification" object:self];
  return YES;
}

#pragma mark - Accessibility

- (void)configureAccessibilityOnLaunch
{
  SpectaclePermissionsManager *permissionsManager = [SpectaclePermissionsManager sharedManager];
  BOOL didResetDuringUpdate = [permissionsManager consumePendingPostUpdateAccessibilityGrant];
  BOOL shouldOfferPostUpdateReset = [permissionsManager evaluateAndRecordCurrentAccessibilityState];

  if (permissionsManager.isAccessibilityTrusted) {
    return;
  }

  __weak typeof(self) weakSelf = self;
  [permissionsManager startMonitoringAccessibilityTrustWithGrantedHandler:^{
    __strong typeof(weakSelf) strongSelf = weakSelf;
    if (!strongSelf) {
      return;
    }
    [strongSelf enableShortcutsIfPermitted];
    [strongSelf disableShortcutsIfFrontmostApplicationIsBlacklistedOrDisabled];
  }];

  if (didResetDuringUpdate) {
    // The swap helper already ran `tccutil reset Accessibility`; avoid a redundant second reset.
    [permissionsManager markResetAttemptedForCurrentBuild];
  }

  dispatch_async(dispatch_get_main_queue(), ^{
    if (permissionsManager.isAccessibilityTrusted) {
      return;
    }
    if (didResetDuringUpdate || !shouldOfferPostUpdateReset) {
      // Register the fresh binary in macOS's Accessibility list via the native prompt.
      [permissionsManager promptSystemAccessibilityDialog];
    }
    // Present the non-blocking Settings window with the Accessibility banner (and post-update Reset button if stale).
    [self showPreferencesWindow:self];
  });
}

- (void)recordAccessibilityStateIfAuthorized
{
  SpectaclePermissionsManager *permissionsManager = [SpectaclePermissionsManager sharedManager];
  [permissionsManager evaluateAndRecordCurrentAccessibilityState];
  if (permissionsManager.isAccessibilityTrusted) {
    [permissionsManager stopMonitoringAccessibilityTrust];
  }
}

#pragma mark - Workspace notifications

- (void)observeWorkspaceNotifications
{
  [[NSWorkspace sharedWorkspace].notificationCenter addObserver:self
                                                       selector:@selector(applicationDidActivate:)
                                                           name:NSWorkspaceDidActivateApplicationNotification
                                                         object:nil];
  [[NSWorkspace sharedWorkspace].notificationCenter addObserver:self
                                                       selector:@selector(applicationDidDeactivate:)
                                                           name:NSWorkspaceDidDeactivateApplicationNotification
                                                         object:nil];
}

- (void)observeNotifications
{
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(enableStatusItem)
                                               name:@"SpectacleStatusItemEnabledNotification"
                                             object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(disableStatusItem)
                                               name:@"SpectacleStatusItemDisabledNotification"
                                             object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(disabledApplicationsDidChange:)
                                               name:@"SpectacleDisabledApplicationsDidChangeNotification"
                                             object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(recordAccessibilityStateIfAuthorized)
                                               name:NSApplicationDidBecomeActiveNotification
                                             object:nil];
  [self observeWorkspaceNotifications];
}

- (void)disabledApplicationsDidChange:(NSNotification *)notification
{
  if (notification.object == self) {
    return;
  }
  NSArray<NSString *> *stored = [NSUserDefaults.standardUserDefaults arrayForKey:@"DisabledApplications"] ?: @[];
  _disabledApplications = [NSMutableSet setWithArray:stored];
  [self disableShortcutsIfFrontmostApplicationIsBlacklistedOrDisabled];
  [self enableShortcutsIfPermitted];
}

- (void)applicationDidActivate:(NSNotification *)notification
{
  NSRunningApplication *application = notification.userInfo[NSWorkspaceApplicationKey];
  NSString *bundleIdentifier = application.bundleIdentifier;
  if (bundleIdentifier
      && ([_blacklistedApplications containsObject:bundleIdentifier]
          || [_disabledApplications containsObject:bundleIdentifier])) {
    [_shortcutManager unregisterShortcuts];
  } else {
    [self enableShortcutsIfPermittedForApplication:application];
  }
}

- (void)applicationDidDeactivate:(NSNotification *)notification
{
  NSRunningApplication *application = notification.userInfo[NSWorkspaceApplicationKey];
  if ([_blacklistedApplications containsObject:application.bundleIdentifier]
      || [_disabledApplications containsObject:application.bundleIdentifier]) {
    [self enableShortcutsIfPermitted];
  }
}

@end
