#import <Cocoa/Cocoa.h>

@class SpectaclePreferencesController;

@interface SpectacleAppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation>

- (IBAction)showPreferencesWindow:(id)sender;

@end
