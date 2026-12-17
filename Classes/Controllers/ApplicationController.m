//
//  GitTest_AppDelegate.m
//  GitTest
//
//  Created by Pieter de Bie on 13-06-08.
//  Copyright __MyCompanyName__ 2008 . All rights reserved.
//

#import "ApplicationController.h"
#import "PBGitRevisionCell.h"
#import "PBGitWindowController.h"
#import "PBServicesController.h"
#import "PBGitXProtocol.h"
#import "PBPrefsWindowController.h"
#import "PBNSURLPathUserDefaultsTransfomer.h"
#import "PBGitDefaults.h"
#import "OpenRecentController.h"
#import "PBGitBinary.h"
#import "GitX-Swift.h"

#import <Sparkle/SPUStandardUpdaterController.h>
#import <Sparkle/SPUUpdater.h>
#import <Sparkle/SPUUpdaterDelegate.h>

@protocol PBApplicationDocumentSource <NSObject>
@property (nonatomic, copy, readonly) NSArray<NSDocument *> *documents;
@end

@interface ApplicationController () <SPUUpdaterDelegate, NSMenuItemValidation>
@property (nonatomic, strong, readwrite, nullable) SPUStandardUpdaterController *updaterController;
@property (nonatomic, strong) PBApplicationComposition *composition;
// Whether a profile Sparkle sends with the current check includes GitX's Git versions.
@property (nonatomic) BOOL addsGitVersionsToProfile;
- (void)applyAppearancePreference;
- (void)openUITestRepositoryFromEnvironment:(NSDictionary<NSString *, NSString *> *)environment
							 documentSource:(id<PBApplicationDocumentSource>)documentSource;
- (void)openUITestRepositoryAtPath:(NSString *)path
					documentSource:(id<PBApplicationDocumentSource>)documentSource;
@end

@implementation ApplicationController

- (ApplicationController *)init
{
#ifdef DEBUG_BUILD
	[NSApp activateIgnoringOtherApps:YES];
#endif

	if (!(self = [super init]))
		return nil;

	// A scheduled check adds GitX's Git versions to Sparkle's profile; see updater:mayPerformUpdateCheck:error:.
	_addsGitVersionsToProfile = YES;
	self.composition = [[PBApplicationComposition alloc] initWithUserDefaults:[PBApplicationComposition startupUserDefaults]];
	[PBApplicationComposition setSharedComposition:self.composition];

	if (![[NSBundle bundleWithPath:@"/System/Library/Frameworks/Quartz.framework/Frameworks/QuickLookUI.framework"] load])
		if (![[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/QuickLookUI.framework"] load])
			NSLog(@"Could not load QuickLook");

	/* Value Transformers */
	NSValueTransformer *transformer = [[PBNSURLPathUserDefaultsTransfomer alloc] init];
	[NSValueTransformer setValueTransformer:transformer forName:@"PBNSURLPathUserDefaultsTransfomer"];

	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(appearancePreferenceChanged:)
												 name:PBAppearancePreferenceDidChangeNotification
											   object:nil];
	[self applyAppearancePreference];

	started = NO;
	return self;
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)applyAppearancePreference
{
	PBAppearancePreference preference = [PBGitDefaults appearancePreference];
	void (^applyAppearance)(void) = ^{
		switch (preference) {
			case PBAppearancePreferenceLight:
				NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
				break;
			case PBAppearancePreferenceDark:
				NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
				break;
			case PBAppearancePreferenceAutomatic:
			default:
				NSApp.appearance = nil;
				break;
		}
	};

	if (NSThread.isMainThread)
		applyAppearance();
	else
		dispatch_sync(dispatch_get_main_queue(), applyAppearance);
}

- (void)appearancePreferenceChanged:(NSNotification *)notification
{
	[self applyAppearancePreference];
}

- (void)applicationWillFinishLaunching:(NSNotification *)notification
{
	[self applyAppearancePreference];
}

- (void)registerServices
{
	// Register URL
	[NSURLProtocol registerClass:[PBGitXProtocol class]];

	// Register the service class
	PBServicesController *services = [[PBServicesController alloc] init];
	[NSApp setServicesProvider:services];

	// Force update the services menu if we have a new services version
	NSInteger serviceVersion = [[NSUserDefaults standardUserDefaults] integerForKey:@"Services Version"];
	if (serviceVersion < 2) {
		NSLog(@"Updating services menu…");
		NSUpdateDynamicServices();
		[[NSUserDefaults standardUserDefaults] setInteger:2 forKey:@"Services Version"];
	}
}

- (void)application:(NSApplication *)sender openFiles:(NSArray<NSString *> *)filenames
{
	NSMutableArray<NSURL *> *URLs = [NSMutableArray arrayWithCapacity:filenames.count];
	for (NSString *filename in filenames) [URLs addObject:[NSURL fileURLWithPath:filename]];
	PBRepositoryDocumentController *documentController = (PBRepositoryDocumentController *)[PBRepositoryDocumentController sharedDocumentController];
	if ([documentController isKindOfClass:PBRepositoryDocumentController.class])
		[documentController beginExplicitLaunchOpen];
	[[PBRepositoryOpenCoordinator shared] openURLs:URLs
									  sourceWindow:NSApp.keyWindow
										completion:^(__unused NSArray<NSDocument *> *documents, NSArray<NSError *> *errors) {
											if ([documentController isKindOfClass:PBRepositoryDocumentController.class])
												[documentController finishExplicitLaunchOpen];
											if (errors.count > 0) {
												BOOL isUnitTestHost = [NSProcessInfo.processInfo.environment objectForKey:@"XCTestConfigurationFilePath"] != nil;
												for (NSError *error in errors) {
													if (isUnitTestHost)
														NSLog(@"[Testing] Suppressed modal repository-open error: %@", error.localizedDescription);
													else
														[sender presentError:error];
												}
												[sender replyToOpenOrPrint:NSApplicationDelegateReplyFailure];
											} else {
												[sender replyToOpenOrPrint:NSApplicationDelegateReplySuccess];
											}
										}];
}

- (BOOL)applicationShouldOpenUntitledFile:(NSApplication *)sender
{
	if (!started || [[[NSDocumentController sharedDocumentController] documents] count])
		return NO;
	// Suppress the recents dialog during UI tests so the test-repo window
	// opens cleanly without a competing sheet/panel.
	if ([[[NSProcessInfo processInfo] environment] objectForKey:@"GITX_UITEST_REPO"])
		return NO;
	return YES;
}

- (BOOL)applicationOpenUntitledFile:(NSApplication *)theApplication
{
	[[PBWelcomeWindowController shared] show];
	return YES;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
	NSBundle *bundle = NSBundle.mainBundle;
	NSLog(@"[AppIdentity] Launched %@ (%@) at %@",
		  [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"], bundle.bundleIdentifier, bundle.bundlePath);
	NSDocumentController *documentController = NSDocumentController.sharedDocumentController;
	BOOL hasRepositoryDocumentController = [documentController isKindOfClass:PBRepositoryDocumentController.class];
	if (hasRepositoryDocumentController) {
		NSLog(@"[RepositoryOpening] Shared document controller invariant verified: %@", documentController.className);
	} else {
		NSLog(@"[RepositoryOpening] Invalid shared document controller; expected PBRepositoryDocumentController, got %@",
			  documentController ? documentController.className : @"nil");
#if DEBUG
		NSAssert(hasRepositoryDocumentController,
				 @"MainMenu.xib must install exactly one PBRepositoryDocumentController as the shared document controller");
#endif
	}

#if !DEBUG
	// Only enable Sparkle updates in Release builds
	// In Debug builds, skip updater to avoid EdDSA key validation errors
	NSLog(@"DEBUG: Initializing Sparkle updater (Release build)");
	self.updaterController = [[SPUStandardUpdaterController alloc] initWithUpdaterDelegate:self userDriverDelegate:nil];
	[self.updaterController.updater setSendsSystemProfile:YES];
#else
	NSLog(@"DEBUG: Skipping Sparkle updater initialization (Debug build)");
#endif

	// Make sure Git's SSH password requests get forwarded to our little UI tool:
	setenv("SSH_ASKPASS", [[[NSBundle mainBundle] pathForResource:@"gitx_askpasswd" ofType:@""] UTF8String], 1);
	setenv("DISPLAY", "localhost:0", 1);

	[NSApp registerObserverForAppearanceChanges:self];
	[PBApplicationIconController applySelectedIcon];
	[self registerServices];
	[[PBAutoFetchManager sharedManager] start];
	started = YES;
	NSDictionary *env = NSProcessInfo.processInfo.environment;
	BOOL shouldManageWindowSession = [PBWindowSessionLaunchPolicy shouldManageSessionForEnvironment:env];
	if (shouldManageWindowSession)
		[[PBWindowSessionCoordinator shared] applicationDidFinishLaunching];
	else
		NSLog(@"[Testing] Suppressed automatic repository-window restoration for the app-hosted test process");
	NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
	if ([arguments containsObject:@"--welcome"]) [[PBWelcomeWindowController shared] show];
	if ([arguments containsObject:@"--clone"]) [self showCloneRepository:self];

	// UI-test hook: open a repo path passed via environment variable so that
	// XCUITests always get a document window without relying on recents or
	// Launch Services registration.
	[self openUITestRepositoryFromEnvironment:env
							   documentSource:(id<PBApplicationDocumentSource>)documentController];
}

- (void)openUITestRepositoryFromEnvironment:(NSDictionary<NSString *, NSString *> *)environment
							 documentSource:(id<PBApplicationDocumentSource>)documentSource
{
	NSString *repositoryPath = environment[@"GITX_UITEST_REPO"];
	if (repositoryPath.length > 0)
		[self openUITestRepositoryAtPath:repositoryPath documentSource:documentSource];
}

- (void)openUITestRepositoryAtPath:(NSString *)path
					documentSource:(id<PBApplicationDocumentSource>)documentSource
{
	NSURL *repoURL = [NSURL fileURLWithPath:path];
	// UI tests request one deterministic document. Remove any windows that
	// AppKit restored from an earlier test process before opening it.
	for (NSDocument *document in documentSource.documents.copy) {
		if (![document.fileURL isEqual:repoURL])
			[document close];
	}
	// Route through the open coordinator rather than the document controller.
	// The coordinator dismisses the Welcome window, records the repository as
	// recent, and reuses an already-open document; opening the document
	// directly skips all of that, which is how a Welcome window shown during
	// launch used to survive for the rest of the session.
	dispatch_async(dispatch_get_main_queue(), ^{
		[[PBRepositoryOpenCoordinator shared] openKnownRepositoryURLs:@[ repoURL ]
														 sourceWindow:nil
														   completion:^(NSArray<NSDocument *> *documents, NSArray<NSError *> *errors) {
															   if (documents.count == 0)
																   NSLog(@"[UITest] Failed to open repo %@: %@", path, errors.firstObject);
														   }];
	});
}

- (IBAction)checkForUpdates:(id)sender
{
	NSLog(@"[Updates] Check for updates requested; updater %@",
		  self.updaterController ? @"present" : @"absent, as in Debug builds");
	[self.updaterController checkForUpdates:sender];
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem
{
	// Check for Updates needs an updater that can check now. The other items
	// the app delegate handles are always available.
	if (menuItem.action == @selector(checkForUpdates:))
		return self.updaterController.updater.canCheckForUpdates;
	return YES;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification
{
	[[PBWelcomeWindowController shared] showIfNeeded];
}

- (IBAction)terminate:(id)sender
{
	[RepositoryTerminationCoordinator requestApplicationTermination:sender];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender
{
	return [RepositoryTerminationCoordinator applicationShouldTerminate:sender];
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
	// Stop unattended fetching first: it outlives every window otherwise, and a
	// termination that stalls would keep running git against recent repositories.
	NSLog(@"[AutoFetch] Stopping automatic repository fetching for application termination");
	[[PBAutoFetchManager sharedManager] stopForApplicationTermination];

	if ([PBWindowSessionLaunchPolicy shouldManageSessionForEnvironment:NSProcessInfo.processInfo.environment])
		[[PBWindowSessionCoordinator shared] applicationWillTerminate];
	else
		NSLog(@"[Testing] Suppressed repository-window capture for the app-hosted test process");
}

- (void)windowWillClose:sender
{
	[firstResponder terminate:sender];
	[[PBWelcomeWindowController shared] showIfNeededAfterDelay];
}

// Override the default behavior
- (IBAction)openDocument:(id)sender
{
	NSOpenPanel *panel = [[NSOpenPanel alloc] init];

	[panel setCanChooseFiles:false];
	[panel setCanChooseDirectories:true];

	[panel beginWithCompletionHandler:^(NSInteger result) {
		if (result == NSModalResponseOK) {
			[[PBRepositoryOpenCoordinator shared] openURLs:@[ panel.URL ]
											  sourceWindow:NSApp.keyWindow
												completion:^(__unused NSArray<NSDocument *> *documents, NSArray<NSError *> *errors) {
													for (NSError *error in errors) [NSApp presentError:error];
												}];
		}
	}];
}

- (IBAction)openPreferencesWindow:(id)sender
{
	[[PBPrefsWindowController sharedPrefsWindowController] showWindow:nil];
}

- (IBAction)showAboutPanel:(id)sender
{
	NSString *gitversion = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleGitVersion"];
	NSMutableDictionary *dict = [[NSMutableDictionary alloc] init];
	if (gitversion)
		[dict addEntriesFromDictionary:[[NSDictionary alloc] initWithObjectsAndKeys:gitversion, @"Version", nil]];

#ifdef DEBUG_BUILD
	[dict addEntriesFromDictionary:[[NSDictionary alloc] initWithObjectsAndKeys:@"Half Dark (DEBUG)", @"ApplicationName", nil]];
#endif

	[dict addEntriesFromDictionary:[[NSDictionary alloc] initWithObjectsAndKeys:@"Half Dark", @"ApplicationName", nil]];

	[NSApp orderFrontStandardAboutPanelWithOptions:dict];
}

- (IBAction)showCloneRepository:(id)sender
{
	if (!cloneRepositoryPanel)
		cloneRepositoryPanel = [PBCloneRepositoryPanel panel];

	[cloneRepositoryPanel showWindow:self];
}

- (IBAction)installCliTool:(id)sender;
{
	BOOL success = NO;
	NSString *installationPath = @"/usr/local/bin/";
	NSString *installationName = @"gitx";
	NSString *toolPath = [[NSBundle mainBundle] pathForResource:@"gitx" ofType:@""];

	if (toolPath) {
		NSString *destinationPath = [installationPath stringByAppendingString:installationName];
		success = [PBCommandLineToolInstallation installToolPath:toolPath
													 inDirectory:installationPath
												 destinationPath:destinationPath];
	}

	NSAlert *alert = [[NSAlert alloc] init];
	if (success) {
		alert.messageText = NSLocalizedString(@"Installation Complete", @"Headline for successfully completed installation of the command line tool");
		alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"The gitx tool has been installed to %@.", @"Informative text for successfully completed installation of the command line tool at the location %@"), installationPath];
	} else {
		alert.messageText = NSLocalizedString(@"Installation Failed", @"Headline for failed installation of the command line tool");
		alert.informativeText = [NSString stringWithFormat:NSLocalizedString(@"Installation to %@ failed.", @"Informative text for successfully completed installation of the command line tool at the location %@"), installationPath];
	}
	[alert runModal];
}

#pragma mark Sparkle delegate methods

// Sparkle asks this before it builds each check's feed URL. Check for Updates and Check Now reached updaters in the
// nibs, which had no delegate, until this updater took them over, so a check the user starts sends Sparkle's weekly
// profile without GitX's Git versions, as it did then. Only a scheduled check, which this updater always made, adds
// them.
- (BOOL)updater:(SPUUpdater *)updater mayPerformUpdateCheck:(SPUUpdateCheck)updateCheck error:(NSError *__autoreleasing *)error
{
	self.addsGitVersionsToProfile = updateCheck == SPUUpdateCheckUpdatesInBackground;
	NSLog(@"Sparkle update check %ld may proceed; a profile sent with it %@ GitX's Git versions",
		  (long)updateCheck, self.addsGitVersionsToProfile ? @"includes" : @"omits");
	return YES;
}

- (NSArray *)feedParametersForUpdater:(SPUUpdater *)updater sendingSystemProfile:(BOOL)sendingProfile
{
	NSArray *keys = [NSArray arrayWithObjects:@"key", @"displayKey", @"value", @"displayValue", nil];
	NSMutableArray *feedParameters = [NSMutableArray array];

	// only add parameters if the profile is being sent this time, by a scheduled check
	if (sendingProfile && self.addsGitVersionsToProfile) {
		NSString *CFBundleGitVersion = [[[NSBundle mainBundle] infoDictionary] valueForKey:@"CFBundleGitVersion"];
		if (CFBundleGitVersion)
			[feedParameters addObject:[NSDictionary dictionaryWithObjects:[NSArray arrayWithObjects:@"CFBundleGitVersion", @"Full Version", CFBundleGitVersion, CFBundleGitVersion, nil]
																  forKeys:keys]];

		NSString *gitVersion = [PBGitBinary version];
		if (gitVersion)
			[feedParameters addObject:[NSDictionary dictionaryWithObjects:[NSArray arrayWithObjects:@"gitVersion", @"git Version", gitVersion, gitVersion, nil]
																  forKeys:keys]];
	}

	return feedParameters;
}


#pragma mark Help menu

- (IBAction)showHelp:(id)sender
{
	[[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://gitx.github.io"]];
}

- (IBAction)reportAProblem:(id)sender
{
	[[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/gitx/gitx/issues"]];
}

- (IBAction)showChangeLog:(id)sender
{
	[[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/gitx/gitx/releases"]];
}


@end
