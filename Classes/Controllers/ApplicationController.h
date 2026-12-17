//
//  GitTest_AppDelegate.h
//  GitTest
//
//  Created by Pieter de Bie on 13-06-08.
//  Copyright __MyCompanyName__ 2008 . All rights reserved.
//

#import <Cocoa/Cocoa.h>
#import "PBGitRepository.h"

NS_ASSUME_NONNULL_BEGIN

@class PBCloneRepositoryPanel;
@class SPUStandardUpdaterController;

@interface ApplicationController : NSObject <NSApplicationDelegate> {
	IBOutlet NSWindow *_Nullable window;
	IBOutlet id _Nullable firstResponder;

	PBCloneRepositoryPanel *_Nullable cloneRepositoryPanel;
	bool started;
}

/// The one Sparkle updater, which Release builds start at launch. Nil in
/// Debug builds, which have no key to verify an update with. Key-value
/// observable, so the Updates preferences bind through it.
@property (nonatomic, strong, readonly, nullable) SPUStandardUpdaterController *updaterController;

- (IBAction)openPreferencesWindow:(nullable id)sender;
- (IBAction)showAboutPanel:(nullable id)sender;

- (IBAction)installCliTool:(nullable id)sender;

- (IBAction)showHelp:(nullable id)sender;
- (IBAction)showChangeLog:(nullable id)sender;
- (IBAction)reportAProblem:(nullable id)sender;

- (IBAction)showCloneRepository:(nullable id)sender;

/// Checks for updates with `updaterController`; does nothing without one.
- (IBAction)checkForUpdates:(nullable id)sender;
@end

NS_ASSUME_NONNULL_END
