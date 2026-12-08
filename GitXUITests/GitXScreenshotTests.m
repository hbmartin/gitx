//
//  GitXScreenshotTests.m
//  GitXUITests
//
//  Screenshot tests using XCUIApplication.
//  Screenshots are saved as test attachments and uploaded as CI artifacts.
//  No external dependencies required.
//

#import <XCTest/XCTest.h>
#import <AppKit/AppKit.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>
#import "GitXUITests-Swift.h"

// The app needs fixtures outside the runner's container, which macOS protects as another app's data.
static NSString *GitXUIFixtureRoot(void)
{
	return [GitXUITestFixtureStorage rootForConfiguredScratch:NSProcessInfo.processInfo.environment[@"GITX_TEST_SCRATCH_ROOT"]];
}

static NSDictionary<NSString *, NSString *> *GitXIsolatedScreenshotGitEnvironment(NSDictionary<NSString *, NSString *> *inherited)
{
	NSMutableDictionary<NSString *, NSString *> *environment = inherited.mutableCopy;
	for (NSString *key in inherited) {
		if ([key hasPrefix:@"GIT_"]) [environment removeObjectForKey:key];
	}
	[environment addEntriesFromDictionary:@{
		@"GIT_CONFIG_GLOBAL" : @"/dev/null",
		@"GIT_CONFIG_SYSTEM" : @"/dev/null",
		@"GIT_CONFIG_NOSYSTEM" : @"1",
		@"GIT_CONFIG_COUNT" : @"3",
		@"GIT_CONFIG_KEY_0" : @"commit.gpgsign",
		@"GIT_CONFIG_VALUE_0" : @"false",
		@"GIT_CONFIG_KEY_1" : @"tag.gpgsign",
		@"GIT_CONFIG_VALUE_1" : @"false",
		@"GIT_CONFIG_KEY_2" : @"init.templateDir",
		@"GIT_CONFIG_VALUE_2" : @"/dev/null",
		@"GIT_AUTHOR_NAME" : @"GitX Tests",
		@"GIT_AUTHOR_EMAIL" : @"gitx-tests@example.invalid",
		@"GIT_COMMITTER_NAME" : @"GitX Tests",
		@"GIT_COMMITTER_EMAIL" : @"gitx-tests@example.invalid",
		@"GCM_INTERACTIVE" : @"never",
		@"GIT_ASKPASS" : @"/usr/bin/false",
		@"GIT_TERMINAL_PROMPT" : @"0",
		@"LC_ALL" : @"C",
	}];
	NSString *scratch = NSProcessInfo.processInfo.environment[@"GITX_TEST_SCRATCH_ROOT"];
	if (scratch.length) environment[@"TMPDIR"] = scratch;
	return environment;
}

@interface GitXScreenshotTests : XCTestCase
@property (nonatomic, strong) XCUIApplication *app;
@property (nonatomic, strong) NSMutableArray<NSString *> *temporaryRepositoryPaths;
@property (nonatomic, copy, nullable) void (^releaseGitValidation)(void);
- (NSString *)makeDirtyRepositoryFixture;
- (void)prepareDefaultLaunchEnvironment;
- (nullable NSString *)gitOutput:(NSArray<NSString *> *)arguments inDirectory:(NSString *)directory;
- (nullable NSString *)configureOriginForRepository:(NSString *)repositoryPath;
- (void)openPreferencesWaitingForElement:(XCUIElement *)element;
- (void)launchWithStagingLayout:(NSInteger)layout;
- (void)setLaunchPreference:(NSString *)key value:(NSString *)value;
- (void)openStagingViewWaitingForTable:(NSString *)tableIdentifier;
- (NSDictionary<NSString *, NSString *> *)launchEnvironmentForRepository:(NSString *)repositoryPath;
@end

@implementation GitXScreenshotTests

- (void)setUp
{
	[super setUp];
	self.continueAfterFailure = NO;
	self.app = [[XCUIApplication alloc] init];
	self.app.launchArguments = @[
		@"-ApplePersistenceIgnoreState", @"YES",
		@"-AppleLanguages", @"(en)",
		@"-AppleLocale", @"en_US_POSIX",
		@"-NSAutomaticWindowAnimationsEnabled", @"NO",
		@"-PBAutoFetchScope", @"0",
		@"-PBGitXPreferenceViewIdentifier", @"General"
	];
	self.temporaryRepositoryPaths = [NSMutableArray array];
}

- (void)prepareDefaultLaunchEnvironment
{
	if (self.app.launchEnvironment[@"GITX_UITEST_REPO"].length)
		return;
	// Explicit overrides are for local diagnostics; mutation tests install their own fixture.
	NSString *repoPath = NSProcessInfo.processInfo.environment[@"GITX_SCREENSHOT_REPO"];
	if (!repoPath.length)
		repoPath = [self makeDirtyRepositoryFixture];
	NSLog(@"[GitXScreenshotTests] isolated launch repository: %@", repoPath);
	self.app.launchEnvironment = [self launchEnvironmentForRepository:repoPath];
}

- (void)tearDown
{
	if (self.releaseGitValidation) self.releaseGitValidation();
	self.releaseGitValidation = nil;
	[self.app terminate];
	for (NSString *path in self.temporaryRepositoryPaths) {
		[[NSFileManager defaultManager] removeItemAtPath:path error:nil];
	}
	[super tearDown];
}

// MARK: - Helpers

- (void)testManagedLaunchEnvironmentForwardsCompleteOwnership
{
	NSDictionary<NSString *, NSString *> *environment = [self launchEnvironmentForRepository:@"/fixture/repository"];
	for (NSString *key in @[ @"GITX_VERIFICATION_SESSION", @"GITX_TEST_STDERR_DIRECTORY", @"GITX_TEST_PROGRESS_DIRECTORY", @"GITX_TEST_INVOCATION_ID" ]) {
		NSString *expected = NSProcessInfo.processInfo.environment[key];
		XCTAssertEqualObjects(environment[key], expected.length ? expected : nil);
	}
}

- (NSDictionary<NSString *, NSString *> *)launchEnvironmentForRepository:(NSString *)repositoryPath
{
	NSString *isolatedHome = [GitXUIFixtureRoot() stringByAppendingPathComponent:
													[NSString stringWithFormat:@"gitx-screenshot-home-%@", NSUUID.UUID.UUIDString]];
	NSError *error = nil;
	XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath:[isolatedHome stringByAppendingPathComponent:@"Library/Preferences"]
											withIntermediateDirectories:YES
															 attributes:nil
																  error:&error],
				  @"Failed to create isolated preferences home: %@", error);
	[self.temporaryRepositoryPaths addObject:isolatedHome];
	NSMutableDictionary<NSString *, NSString *> *environment = [GitXIsolatedScreenshotGitEnvironment(self.app.launchEnvironment) mutableCopy];
	[environment addEntriesFromDictionary:@{
		@"CFFIXED_USER_HOME" : isolatedHome,
		@"CFPREFERENCES_AVOID_DAEMON" : @"1",
		@"GITX_UITEST_REPO" : repositoryPath,
		@"GITX_UITEST_FORGE_STORAGE_ROOT" :
			[isolatedHome stringByAppendingPathComponent:@"Library/Application Support/GitX/Forge"],
	}];
	for (NSString *key in @[ @"GITX_VERIFICATION_SESSION", @"GITX_TEST_STDERR_DIRECTORY", @"GITX_TEST_PROGRESS_DIRECTORY", @"GITX_TEST_INVOCATION_ID" ]) {
		NSString *value = NSProcessInfo.processInfo.environment[key];
		if (value.length)
			environment[key] = value;
		else
			[environment removeObjectForKey:key];
	}
	return environment;
}

- (BOOL)waitForWindow
{
	XCUIElement *window = self.app.windows.firstMatch;
	if ([window waitForExistenceWithTimeout:20]) {
		return YES;
	}
	// Activate the app and give it one more chance — it may have launched
	// but not yet brought its window to the front.
	[self.app activate];
	return [self.app.windows.firstMatch waitForExistenceWithTimeout:10];
}

- (void)saveScreenshotNamed:(NSString *)name
{
	XCUIScreenshot *screenshot = [[XCUIScreen mainScreen] screenshot];
	XCTAttachment *attachment = [XCTAttachment attachmentWithScreenshot:screenshot];
	attachment.name = name;
	attachment.lifetime = XCTAttachmentLifetimeKeepAlways;
	[self addAttachment:attachment];
}

- (void)saveWindowScreenshotNamed:(NSString *)name
{
	XCUIElement *window = self.app.windows.firstMatch;
	if (!window.exists) {
		[self saveScreenshotNamed:name]; // fall back to full screen
		return;
	}
	XCUIScreenshot *screenshot = [window screenshot];
	XCTAttachment *attachment = [XCTAttachment attachmentWithScreenshot:screenshot];
	attachment.name = name;
	attachment.lifetime = XCTAttachmentLifetimeKeepAlways;
	[self addAttachment:attachment];
}

- (void)waitForElement:(XCUIElement *)element toHaveValue:(id)value timeout:(NSTimeInterval)timeout
{
	NSPredicate *predicate = [NSPredicate predicateWithFormat:@"value == %@", value];
	XCTNSPredicateExpectation *expectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:predicate object:element];
	[self waitForExpectations:@[ expectation ] timeout:timeout];
}

- (void)openPreferencesWaitingForElement:(XCUIElement *)element
{
	XCTAssertTrue([self waitForWindow], @"Preferences require the application to finish launching");
	[self.app activate];
	if ([element waitForExistenceWithTimeout:1]) return;
	XCUIElement *applicationMenu = self.app.menuBars.menuBarItems[@"Half Dark"];
	XCTAssertTrue([applicationMenu waitForExistenceWithTimeout:5], @"Preferences require the Half Dark application menu");
	[applicationMenu click];
	XCUIElement *settingsItem = self.app.menuItems[@"Settings…"];
	XCTAssertTrue([settingsItem waitForExistenceWithTimeout:5], @"The Half Dark application menu should offer Settings");
	[settingsItem click];
	XCTAssertTrue([element waitForExistenceWithTimeout:10],
				  @"The requested preferences pane should expose %@", element);
}
- (BOOL)runGit:(NSArray<NSString *> *)arguments inDirectory:(NSString *)directory
{
	NSError *error = nil;
	[GitXUITestRepositoryPolicy runGitArguments:arguments inDirectory:directory error:&error];
	if (error) NSLog(@"Screenshot fixture Git command failed: %@", error);
	return error == nil;
}

- (NSString *)gitOutput:(NSArray<NSString *> *)arguments inDirectory:(NSString *)directory
{
	NSTask *task = [[NSTask alloc] init];
	NSString *developerDirectory = NSProcessInfo.processInfo.environment[@"DEVELOPER_DIR"];
	if (!developerDirectory.length) {
		developerDirectory = @"/Applications/Xcode.app/Contents/Developer";
	}
	NSString *gitPath = [developerDirectory stringByAppendingPathComponent:@"usr/bin/git"];
	if (![[NSFileManager defaultManager] isExecutableFileAtPath:gitPath]) {
		gitPath = @"/usr/bin/git";
	}

	NSPipe *outputPipe = [NSPipe pipe];
	task.executableURL = [NSURL fileURLWithPath:gitPath];
	task.arguments = arguments;
	task.environment = GitXIsolatedScreenshotGitEnvironment(NSProcessInfo.processInfo.environment);
	task.currentDirectoryURL = [NSURL fileURLWithPath:directory isDirectory:YES];
	task.standardOutput = outputPipe;
	task.standardError = [NSFileHandle fileHandleWithNullDevice];
	NSError *error = nil;
	if (![task launchAndReturnError:&error]) return nil;
	NSData *output = [outputPipe.fileHandleForReading readDataToEndOfFile];
	[task waitUntilExit];
	if (task.terminationStatus != 0) return nil;

	NSString *string = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
	return [string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (NSString *)configureOriginForRepository:(NSString *)repositoryPath
{
	NSString *remotePath = [repositoryPath stringByAppendingString:@"-remote.git"];
	[self.temporaryRepositoryPaths addObject:remotePath];
	XCTAssertTrue(([self runGit:@[ @"init", @"--bare", @"--quiet", remotePath ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"remote", @"add", @"origin", remotePath ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"push", @"--quiet", @"--set-upstream", @"origin", @"main" ] inDirectory:repositoryPath]));
	return remotePath;
}

- (NSString *)makeDirtyRepositoryFixture
{
	NSString *repositoryPath = [GitXUIFixtureRoot() stringByAppendingPathComponent:[NSString stringWithFormat:@"gitx-dirty-%@", NSUUID.UUID.UUIDString]];
	[[NSFileManager defaultManager] createDirectoryAtPath:repositoryPath withIntermediateDirectories:YES attributes:nil error:nil];
	[self.temporaryRepositoryPaths addObject:repositoryPath];
	XCTAssertTrue(([self runGit:@[ @"init", @"-q", @"-b", @"main" ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"config", @"user.name", @"GitX Tests" ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"config", @"user.email", @"tests@gitx.invalid" ] inDirectory:repositoryPath]));
	[@"tracked\n" writeToFile:[repositoryPath stringByAppendingPathComponent:@"tracked.swift"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
	XCTAssertTrue(([self runGit:@[ @"add", @"tracked.swift" ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"commit", @"-q", @"-m", @"Initial" ] inDirectory:repositoryPath]));
	[@"tracked\nsecond\n" writeToFile:[repositoryPath stringByAppendingPathComponent:@"tracked.swift"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
	XCTAssertTrue(([self runGit:@[ @"add", @"tracked.swift" ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"commit", @"-q", @"-m", @"Second" ] inDirectory:repositoryPath]));
	[@"tracked\nsecond\nthird\n" writeToFile:[repositoryPath stringByAppendingPathComponent:@"tracked.swift"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
	XCTAssertTrue(([self runGit:@[ @"add", @"tracked.swift" ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"commit", @"-q", @"-m", @"Third" ] inDirectory:repositoryPath]));
	[@"tracked\nsecond\nthird\nchanged\n" writeToFile:[repositoryPath stringByAppendingPathComponent:@"tracked.swift"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
	[@"new\n" writeToFile:[repositoryPath stringByAppendingPathComponent:@"new.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
	return repositoryPath;
}

- (XCUIElement *)selectHistoryForCurrentBranch
{
	[self.app activate];
	NSPredicate *branchName = [NSPredicate predicateWithFormat:@"value == 'main' OR value == 'master'"];
	XCUIElement *branch = [self.app.staticTexts matchingPredicate:branchName].firstMatch;
	XCTAssertTrue([branch waitForExistenceWithTimeout:30], @"The repository's current branch should be visible in the sidebar");
	[branch click];
	XCUIElement *table = self.app.tables[@"CommitList"];
	XCTAssertTrue([table waitForExistenceWithTimeout:30], @"Selecting the current branch should open history");
	XCTAssertTrue([table.tableRows.firstMatch waitForExistenceWithTimeout:30],
				  @"Repository history should publish its first observable row before UI actions continue");
	return table;
}

- (void)setLaunchPreference:(NSString *)key value:(NSString *)value
{
	NSMutableArray<NSString *> *arguments = [self.app.launchArguments mutableCopy];
	NSString *flag = [@"-" stringByAppendingString:key];
	for (NSInteger index = (NSInteger)arguments.count - 1; index >= 0; index--) {
		if (![arguments[index] isEqualToString:flag])
			continue;
		[arguments removeObjectAtIndex:(NSUInteger)index];
		if ((NSUInteger)index < arguments.count)
			[arguments removeObjectAtIndex:(NSUInteger)index];
	}
	[arguments addObjectsFromArray:@[ flag, value ]];
	self.app.launchArguments = arguments;
}

- (void)launchWithStagingLayout:(NSInteger)layout
{
	[self.app terminate];
	[self setLaunchPreference:@"PBStagingFileListLayout" value:[NSString stringWithFormat:@"%ld", layout]];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
}

- (void)openStagingViewWaitingForTable:(NSString *)tableIdentifier
{
	XCTAssertTrue([self waitForWindow], @"Staging requires a repository window");
	XCUIElement *table = self.app.tables[@"CommitList"];
	XCTAssertTrue([table waitForExistenceWithTimeout:15], @"History should be open before showing uncommitted changes");
	XCUIElement *stagingTable = self.app.tables[tableIdentifier];
	XCUIElement *workingStateRow = self.app.staticTexts[@"Uncommitted Changes"];
	XCUIElement *workingStateToolbarButton = self.app.buttons[@"Uncommitted Changes"];
	NSPredicate *stagingReady = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		return stagingTable.exists || workingStateRow.exists || workingStateToolbarButton.exists;
	}];
	XCTNSPredicateExpectation *readyExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:stagingReady object:self.app];
	[self waitForExpectations:@[ readyExpectation ] timeout:30];
	// Exercise the remapped entry point: Cmd-2 selects the Uncommitted
	// Changes row, which swaps the Details tab to the staging pane.
	if (!stagingTable.exists) {
		[self.app activate];
		[self.app.windows.firstMatch typeKey:@"2" modifierFlags:XCUIKeyModifierCommand];
	}
	if (![stagingTable waitForExistenceWithTimeout:3]) {
		[self.app activate];
		XCTAssertTrue([workingStateToolbarButton waitForExistenceWithTimeout:5],
					  @"Staging should expose the Uncommitted Changes toolbar button as a fallback");
		[workingStateToolbarButton click];
	}
	XCTAssertTrue([stagingTable waitForExistenceWithTimeout:10],
				  @"The %@ list should be ready before using the staging pane", tableIdentifier);
}

// MARK: - Tests

- (void)testFolderOpenRoutesOrdinaryDottedAndBareRepositoriesThroughLaunchServices
{
	[self prepareDefaultLaunchEnvironment];
	NSString *ordinary = self.app.launchEnvironment[@"GITX_UITEST_REPO"];
	NSString *dotted = [ordinary stringByAppendingString:@".repository"];
	NSString *bare = [ordinary stringByAppendingString:@".git"];
	[self.temporaryRepositoryPaths addObjectsFromArray:@[ dotted, bare ]];
	XCTAssertTrue(([self runGit:@[ @"clone", @"--quiet", ordinary, dotted ] inDirectory:ordinary]));
	XCTAssertTrue(([self runGit:@[ @"clone", @"--quiet", @"--bare", ordinary, bare ] inDirectory:ordinary]));
	[self.app launch];
	XCTAssertTrue([self waitForWindow]);
	[self selectHistoryForCurrentBranch];
	NSURL *applicationURL = [[[NSBundle mainBundle].bundleURL URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"Half Dark.app"];
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:applicationURL.path]);
	for (NSString *path in @[ ordinary, dotted, bare ]) {
		NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
		XCUIElement *window = self.app.windows.firstMatch;
		XCUIElement *closing = self.app.windows[window.label];
		[window.buttons[XCUIIdentifierCloseWindow] click];
		XCTNSPredicateExpectation *closed = [[XCTNSPredicateExpectation alloc]
			initWithPredicate:[NSPredicate predicateWithFormat:@"exists == NO"]
					   object:closing];
		[self waitForExpectations:@[ closed ] timeout:10];
		XCTestExpectation *delivered = [self expectationWithDescription:@"Folder delivered to the running application"];
		[[NSWorkspace sharedWorkspace] openURLs:@[ url ]
						   withApplicationAtURL:applicationURL
								  configuration:[NSWorkspaceOpenConfiguration configuration]
							  completionHandler:^(NSRunningApplication *application, NSError *error) {
								  XCTAssertNil(error);
								  XCTAssertNotNil(application);
								  [delivered fulfill];
							  }];
		[self waitForExpectations:@[ delivered ] timeout:10];
		XCTAssertTrue([self waitForWindow]);
		[self selectHistoryForCurrentBranch];
		[self saveWindowScreenshotNamed:[@"launch-services-folder-" stringByAppendingString:path.lastPathComponent]];
	}
}

// Reuses this Objective-C class's private launch, fixture and screenshot lifecycle helpers.
- (void)testSettingsRemainResponsiveDuringGitValidationAndFallback
{
	[self prepareDefaultLaunchEnvironment];
	NSString *repository = self.app.launchEnvironment[@"GITX_UITEST_REPO"];
	NSString *statusBefore = [self gitOutput:@[ @"status", @"--porcelain" ] inDirectory:repository];
	NSString *directory = [GitXUIFixtureRoot() stringByAppendingPathComponent:
												 [NSString stringWithFormat:@"git-discovery-controls-%@", NSUUID.UUID.UUIDString]];
	XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL]);
	[self.temporaryRepositoryPaths addObject:directory];
	NSString *gate = [directory stringByAppendingPathComponent:@"git-validation.fifo"];
	NSString *started = [directory stringByAppendingPathComponent:@"git-validation-started"];
	NSString *released = [directory stringByAppendingPathComponent:@"git-validation-released"];
	NSString *wrapper = [[NSBundle bundleForClass:self.class] pathForResource:@"GitDiscoveryProxy" ofType:@"sh"];
	XCTAssertTrue([[NSFileManager defaultManager] isExecutableFileAtPath:wrapper]);
	XCTAssertEqual(mkfifo(gate.fileSystemRepresentation, 0600), 0);
	self.releaseGitValidation = ^{
		[@"ready" writeToFile:released atomically:YES encoding:NSUTF8StringEncoding error:NULL];
		int descriptor = open(gate.fileSystemRepresentation, O_WRONLY | O_NONBLOCK);
		// A bounded probe may already have timed out and closed its reader.
		if (descriptor >= 0) {
			fcntl(descriptor, F_SETNOSIGPIPE, 1);
			(void)write(descriptor, "ready\n", 6);
			close(descriptor);
		}
	};
	XCTAssertEqualObjects(([self gitOutput:@[ @"status", @"--porcelain" ] inDirectory:repository]), statusBefore);
	NSMutableDictionary *environment = self.app.launchEnvironment.mutableCopy;
	environment[@"GIT_PATH"] = @"/usr/bin/git"; // Deterministic fallback after the configured probe expires.
	environment[@"GITX_DISCOVERY_PROXY_GATE"] = gate;
	environment[@"GITX_DISCOVERY_PROXY_STARTED"] = started;
	environment[@"GITX_DISCOVERY_PROXY_RELEASE"] = released;
	self.app.launchEnvironment = environment;
	self.app.launchArguments = [self.app.launchArguments arrayByAddingObjectsFromArray:@[ @"-gitExecutable", wrapper ]];
	[self.app launch];
	XCTNSPredicateExpectation *probing = [[XCTNSPredicateExpectation alloc]
		initWithPredicate:[NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) {
			return [[NSFileManager defaultManager] fileExistsAtPath:started];
		}]
				   object:nil];
	[self waitForExpectations:@[ probing ] timeout:10];
	[self.app activate];
	XCUIElement *applicationMenu = self.app.menuBars.menuBarItems[@"Half Dark"];
	XCTAssertTrue([applicationMenu waitForExistenceWithTimeout:5]);
	[applicationMenu click];
	[self.app.menuItems[@"Settings…"] click];
	XCUIElement *setting = self.app.checkBoxes[@"Watch for changes in repositories"];
	XCTAssertTrue([setting waitForExistenceWithTimeout:5], @"The main queue should service Settings while validation is pending");
	XCUIElement *panel = [self.app.dialogs containingType:XCUIElementTypeCheckBox identifier:@"Watch for changes in repositories"].firstMatch;
	if (!panel.exists) panel = [self.app.windows containingType:XCUIElementTypeCheckBox identifier:@"Watch for changes in repositories"].firstMatch;
	XCTAttachment *attachment = [XCTAttachment attachmentWithScreenshot:[panel.exists ? panel : setting screenshot]];
	attachment.name = @"settings-responsive-during-git-validation";
	attachment.lifetime = XCTAttachmentLifetimeKeepAlways;
	[self addAttachment:attachment];
	// Leave the configured probe blocked: its independent deadline must settle discovery.
	XCUIElement *warning = self.app.sheets.buttons[@"OK"];
	XCTAssertTrue([warning waitForExistenceWithTimeout:10], @"A timed-out preference should produce a nonblocking warning sheet");
	if (warning.exists) {
		XCTAttachment *warningAttachment = [XCTAttachment attachmentWithScreenshot:self.app.sheets.firstMatch.screenshot];
		warningAttachment.name = @"git-discovery-rejected-preference-warning";
		warningAttachment.lifetime = XCTAttachmentLifetimeKeepAlways;
		[self addAttachment:warningAttachment];
		[warning click];
	}
	self.releaseGitValidation();
	XCUIElement *close = panel.buttons[XCUIIdentifierCloseWindow];
	XCTAssertTrue(close.exists, @"Close the Settings owner explicitly");
	if (close.exists) [close click];
	XCTAssertTrue([self waitForWindow]);
	[self selectHistoryForCurrentBranch];
	[self saveWindowScreenshotNamed:@"repository-open-after-git-validation"];
	XCTAssertEqualObjects(([self gitOutput:@[ @"status", @"--porcelain" ] inDirectory:repository]), statusBefore);
}

- (void)testMainWindowExists
{
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow],
				  @"Main window should appear within 30 seconds");
	XCTAssertFalse(self.app.staticTexts[@"WelcomeTitle"].exists,
				   @"A successful explicit repository open must suppress Welcome");
	[self saveWindowScreenshotNamed:@"successful-explicit-open-suppresses-welcome"];
}

- (void)testHistoryTabScreenshot
{
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow], @"History requires a repository window");
	[self selectHistoryForCurrentBranch];
	[self saveWindowScreenshotNamed:@"history-view"];
}

- (void)testStagingTabScreenshot
{
	[self launchWithStagingLayout:0];
	[self selectHistoryForCurrentBranch];
	[self openStagingViewWaitingForTable:@"PendingFiles"];
	XCTAssertTrue(self.app.tables[@"PendingFiles"].exists);
	XCUIElement *diff = self.app.textViews[@"NativeContentText"];
	XCTAssertTrue([diff waitForExistenceWithTimeout:10]);
	// The pane selects the first pending file automatically, so the diff
	// pane opens on a staging-chrome hunk rather than a placeholder.
	NSPredicate *initialDiff = [NSPredicate predicateWithFormat:@"value CONTAINS 'Hunk 1'"];
	[self waitForExpectations:@[ [[XCTNSPredicateExpectation alloc] initWithPredicate:initialDiff object:diff] ] timeout:10];

	[self saveWindowScreenshotNamed:@"staging-view"];
}

- (void)testSplitStagingTabScreenshot
{
	[self launchWithStagingLayout:1];
	[self selectHistoryForCurrentBranch];
	[self openStagingViewWaitingForTable:@"UnstagedFiles"];
	XCTAssertTrue([self.app.tables[@"StagedFiles"] waitForExistenceWithTimeout:10]);
	XCUIElement *diff = self.app.textViews[@"NativeContentText"];
	XCTAssertTrue([diff waitForExistenceWithTimeout:10]);
	NSPredicate *initialDiff = [NSPredicate predicateWithFormat:@"value CONTAINS 'Hunk 1'"];
	[self waitForExpectations:@[ [[XCTNSPredicateExpectation alloc] initWithPredicate:initialDiff object:diff] ] timeout:10];

	[self saveWindowScreenshotNamed:@"staging-view-split"];
}

- (void)testStagingOptionsDoNotOfferWhitespaceFiltering
{
	[self launchWithStagingLayout:0];
	[self selectHistoryForCurrentBranch];
	[self openStagingViewWaitingForTable:@"PendingFiles"];
	XCUIElement *options = self.app.buttons[@"StagingViewOptions"];
	XCTAssertTrue([options waitForExistenceWithTimeout:10]);
	[options click];
	XCUIElement *menu = options.menus.firstMatch;
	XCTAssertTrue([menu waitForExistenceWithTimeout:5]);
	XCTAssertTrue([menu.menuItems[@"openExternalDiff:"] waitForExistenceWithTimeout:5]);
	XCTAssertFalse(menu.menuItems[@"changeWhitespaceVisibility:"].exists);
	[self saveScreenshotNamed:@"staging-options"];
}

- (void)testStagingViewRemainsActiveAfterMovingWindow
{
	[self launchWithStagingLayout:0];
	[self selectHistoryForCurrentBranch];
	[self openStagingViewWaitingForTable:@"PendingFiles"];
	XCUIElement *diff = self.app.textViews[@"NativeContentText"];
	XCTAssertTrue([diff waitForExistenceWithTimeout:10]);
	NSPredicate *initialDiff = [NSPredicate predicateWithFormat:@"value CONTAINS 'Hunk 1'"];
	[self waitForExpectations:@[ [[XCTNSPredicateExpectation alloc] initWithPredicate:initialDiff object:diff] ] timeout:10];

	XCUIElement *window = self.app.windows.firstMatch;
	CGRect originalFrame = window.frame;
	[self.app activate];
	XCUICoordinate *dragStart = [[window coordinateWithNormalizedOffset:CGVectorMake(0, 0)]
		coordinateWithOffset:CGVectorMake(originalFrame.size.width * 0.5, 12)];
	XCUICoordinate *destination = [dragStart coordinateWithOffset:CGVectorMake(80, 50)];
	[dragStart clickForDuration:0.2 thenDragToCoordinate:destination];
	NSPredicate *frameChanged = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		return !CGPointEqualToPoint(window.frame.origin, originalFrame.origin);
	}];
	XCTNSPredicateExpectation *moveExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:frameChanged object:window];
	XCTAssertEqual([XCTWaiter waitForExpectations:@[ moveExpectation ] timeout:5], XCTWaiterResultCompleted);

	XCTAssertTrue([[diff.value description] containsString:@"Hunk 1"]);
	XCTAssertTrue(self.app.tables[@"PendingFiles"].hittable);
	[self saveWindowScreenshotNamed:@"staging-view-after-window-move"];
}

- (void)testPartiallyStagedAdditionShowsOnlyTheIndexedContent
{
	[self.app terminate];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	XCTAssertTrue(([self runGit:@[ @"reset", @"--hard", @"--quiet", @"HEAD" ] inDirectory:fixture]));
	XCTAssertTrue(([self runGit:@[ @"clean", @"-fd", @"--quiet" ] inDirectory:fixture]));
	NSString *newPath = [fixture stringByAppendingPathComponent:@"partial.txt"];
	XCTAssertTrue([@"staged line\n" writeToFile:newPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
	XCTAssertTrue(([self runGit:@[ @"add", @"partial.txt" ] inDirectory:fixture]));
	XCTAssertTrue([@"staged line\nunstaged line\n" writeToFile:newPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self launchWithStagingLayout:1];
	[self openStagingViewWaitingForTable:@"UnstagedFiles"];

	XCUIElement *stagedTable = self.app.tables[@"StagedFiles"];
	XCUIElement *unstagedTable = self.app.tables[@"UnstagedFiles"];
	XCUIElement *stagedFile = stagedTable.staticTexts[@"partial.txt"];
	if (![stagedFile waitForExistenceWithTimeout:10]) {
		[self.app.windows.firstMatch typeKey:@"r" modifierFlags:XCUIKeyModifierCommand];
	}
	XCTAssertTrue([stagedFile waitForExistenceWithTimeout:15]);
	XCTAssertTrue([unstagedTable.staticTexts[@"partial.txt"] waitForExistenceWithTimeout:10]);
	XCUIElement *diff = self.app.textViews.firstMatch;
	NSPredicate *indexedContent = [NSPredicate predicateWithFormat:@"value CONTAINS 'staged line' AND NOT value CONTAINS 'unstaged line'"];
	XCTNSPredicateExpectation *initialSelection = [[XCTNSPredicateExpectation alloc] initWithPredicate:indexedContent object:diff];
	if ([XCTWaiter waitForExpectations:@[ initialSelection ] timeout:2] != XCTWaiterResultCompleted) {
		[stagedFile click];
	}
	XCTNSPredicateExpectation *diffExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:indexedContent object:diff];
	[self waitForExpectations:@[ diffExpectation ] timeout:15];
	[self saveWindowScreenshotNamed:@"partially-staged-addition-index-diff"];
}

- (void)testHistoryRemainsUsableAfterResizingWhileHidden
{
	[self launchWithStagingLayout:0];
	XCTAssertTrue([self waitForWindow]);
	[self openStagingViewWaitingForTable:@"PendingFiles"];
	XCUIElement *window = self.app.windows.firstMatch;
	CGRect originalFrame = window.frame;
	XCUIElement *resizeButton = window.buttons[XCUIIdentifierFullScreenWindow];
	if (!resizeButton.exists) resizeButton = window.buttons[XCUIIdentifierZoomWindow];
	XCTAssertTrue([resizeButton waitForExistenceWithTimeout:5]);
	[resizeButton click];
	NSPredicate *frameChanged = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		return !CGSizeEqualToSize(window.frame.size, originalFrame.size);
	}];
	XCTNSPredicateExpectation *resizeExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:frameChanged object:window];
	[self waitForExpectations:@[ resizeExpectation ] timeout:5];

	XCUIElement *history = [self selectHistoryForCurrentBranch];
	XCTAssertTrue([history.tableRows.firstMatch waitForExistenceWithTimeout:15]);
	XCTAssertTrue(self.app.textViews.firstMatch.exists, @"The restored history view should retain its native diff renderer");
	[self saveWindowScreenshotNamed:@"history-after-hidden-resize"];
}

- (void)testSpaceStagesFilesAndSuccessfulCommitPushesWithoutASecondConfirmation
{
	[self.app terminate];
	NSString *repositoryPath = [self makeDirtyRepositoryFixture];
	[self configureOriginForRepository:repositoryPath];
	NSString *trackingRemotePath = [repositoryPath stringByAppendingString:@"-tracking-remote.git"];
	[self.temporaryRepositoryPaths addObject:trackingRemotePath];
	XCTAssertTrue(([self runGit:@[ @"init", @"--bare", @"--quiet", trackingRemotePath ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"remote", @"add", @"backup", trackingRemotePath ] inDirectory:repositoryPath]));
	XCTAssertTrue(([self runGit:@[ @"push", @"--quiet", @"--set-upstream", @"backup", @"main" ] inDirectory:repositoryPath]));
	NSString *remotePath = trackingRemotePath;
	NSString *initialHead = [self gitOutput:@[ @"rev-parse", @"HEAD" ] inDirectory:repositoryPath];
	NSString *initialRemoteHead = [self gitOutput:@[ @"--git-dir", remotePath, @"rev-parse", @"refs/heads/main" ] inDirectory:repositoryPath];
	XCTAssertEqualObjects(initialHead, initialRemoteHead);

	self.app.launchEnvironment = [self launchEnvironmentForRepository:repositoryPath];
	[self launchWithStagingLayout:1];
	[self openStagingViewWaitingForTable:@"UnstagedFiles"];

	XCUIElement *unstagedTable = self.app.tables[@"UnstagedFiles"];
	XCUIElement *stagedTable = self.app.tables[@"StagedFiles"];
	XCTAssertTrue([unstagedTable waitForExistenceWithTimeout:10]);
	XCTAssertTrue([stagedTable waitForExistenceWithTimeout:10]);
	XCUIElement *trackedFile = unstagedTable.staticTexts[@"tracked.swift"];
	XCTAssertTrue([trackedFile waitForExistenceWithTimeout:10]);
	[self.app activate];
	[trackedFile click];
	XCUIElement *trackedRow = [unstagedTable.tableRows containingType:XCUIElementTypeStaticText identifier:@"tracked.swift"].firstMatch;
	XCTNSPredicateExpectation *trackedSelection = [[XCTNSPredicateExpectation alloc] initWithPredicate:[NSPredicate predicateWithFormat:@"selected == YES"] object:trackedRow];
	[self waitForExpectations:@[ trackedSelection ] timeout:5];
	[unstagedTable typeKey:XCUIKeyboardKeySpace modifierFlags:0];
	XCTAssertTrue([stagedTable.staticTexts[@"tracked.swift"] waitForExistenceWithTimeout:10], @"Space should move the selected file to Staged Changes");

	XCUIElement *pushCheckbox = self.app.checkBoxes[@"PushAfterCommit"];
	XCUIElement *remotePopup = self.app.popUpButtons[@"PushRemote"];
	XCTAssertTrue([pushCheckbox waitForExistenceWithTimeout:10]);
	XCTAssertTrue(pushCheckbox.isEnabled);
	XCTAssertTrue([remotePopup waitForExistenceWithTimeout:10]);
	XCTAssertEqualObjects(remotePopup.value, @"backup", @"The checked-out branch's tracking remote should be preferred over origin");
	[pushCheckbox click];
	XCTAssertEqualObjects(pushCheckbox.value, @1);

	XCUIElement *message = self.app.textViews[@"CommitMessage"];
	XCTAssertTrue([message waitForExistenceWithTimeout:10]);
	[self saveWindowScreenshotNamed:@"commit-composer-full-width-message"];
	[message click];
	NSTask *pasteTask = [[NSTask alloc] init];
	pasteTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/pbcopy"];
	NSPipe *pasteInput = [NSPipe pipe];
	pasteTask.standardInput = pasteInput;
	XCTAssertTrue([pasteTask launchAndReturnError:nil]);
	[pasteInput.fileHandleForWriting writeData:[@"Commit and push UI test" dataUsingEncoding:NSUTF8StringEncoding]];
	[pasteInput.fileHandleForWriting closeFile];
	[pasteTask waitUntilExit];
	XCTAssertEqual(pasteTask.terminationStatus, 0);
	[message typeKey:@"v" modifierFlags:XCUIKeyModifierCommand];

	NSString *hookPath = [repositoryPath stringByAppendingPathComponent:@".git/hooks/pre-commit"];
	NSError *hookDirectoryError = nil;
	XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath:hookPath.stringByDeletingLastPathComponent
											withIntermediateDirectories:YES
															 attributes:nil
																  error:&hookDirectoryError],
				  @"Failed to create the intentional commit-hook directory: %@", hookDirectoryError);
	XCTAssertTrue([@"#!/bin/sh\nexit 1\n" writeToFile:hookPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
	XCTAssertTrue([[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions : @0755} ofItemAtPath:hookPath error:nil]);
	[self.app.buttons[@"CommitButton"] click];
	XCUIElement *hookFailure = self.app.staticTexts[@"Commit hook failed"];
	XCTAssertTrue([hookFailure waitForExistenceWithTimeout:10]);
	XCTAssertEqualObjects(pushCheckbox.value, @1, @"A failed commit must leave commit-and-push armed for retry");
	[self saveWindowScreenshotNamed:@"commit-hook-failure-preserves-push-choice"];
	XCTAssertEqualObjects(([self gitOutput:@[ @"rev-parse", @"HEAD" ] inDirectory:repositoryPath]), initialHead);
	XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:hookPath error:nil]);
	XCUIElement *forceCommit = self.app.buttons[@"Force Commit"];
	XCTAssertTrue([forceCommit waitForExistenceWithTimeout:5]);
	[forceCommit click];

	NSPredicate *remoteUpdated = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		NSString *localHead = [self gitOutput:@[ @"rev-parse", @"HEAD" ] inDirectory:repositoryPath];
		NSString *remoteHead = [self gitOutput:@[ @"--git-dir", remotePath, @"rev-parse", @"refs/heads/main" ] inDirectory:repositoryPath];
		return localHead.length > 0 && ![localHead isEqualToString:initialHead] && [localHead isEqualToString:remoteHead];
	}];
	XCTNSPredicateExpectation *pushExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:remoteUpdated object:repositoryPath];
	[self waitForExpectations:@[ pushExpectation ] timeout:20];
	[self saveWindowScreenshotNamed:@"commit-and-push-retry-succeeded"];

	// The successful commit leaves the repository clean, so the staging
	// pane dismisses with the Uncommitted Changes row. Re-dirty the
	// repository and reopen the pane to prove the push choice and remote
	// selection were remembered.
	NSString *followUpPath = [repositoryPath stringByAppendingPathComponent:@"follow-up.txt"];
	XCTAssertTrue([@"follow up\n" writeToFile:followUpPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
	[self openStagingViewWaitingForTable:@"UnstagedFiles"];
	pushCheckbox = self.app.checkBoxes[@"PushAfterCommit"];
	XCTAssertTrue([pushCheckbox waitForExistenceWithTimeout:10]);
	NSPredicate *checkboxRemembered = [NSPredicate predicateWithFormat:@"value == 1"];
	XCTNSPredicateExpectation *rememberedExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:checkboxRemembered object:pushCheckbox];
	[self waitForExpectations:@[ rememberedExpectation ] timeout:15];
	remotePopup = self.app.popUpButtons[@"PushRemote"];
	XCTAssertTrue([remotePopup waitForExistenceWithTimeout:10]);
	XCTAssertEqualObjects(remotePopup.value, @"backup", @"Remembering the checkbox should preserve the remote selection");
}

- (void)testPushControlsRefreshForRemotesAndDisableForDetachedHead
{
	[self.app terminate];
	// This journey verifies continuous filesystem updates, independently of the host's refresh preferences.
	[self setLaunchPreference:@"PBUseRepositoryWatcher" value:@"YES"];
	[self setLaunchPreference:@"PBRefreshOnApplicationFocus" value:@"NO"];
	NSString *repositoryPath = [self makeDirtyRepositoryFixture];
	self.app.launchEnvironment = [self launchEnvironmentForRepository:repositoryPath];
	[self launchWithStagingLayout:0];
	[self openStagingViewWaitingForTable:@"PendingFiles"];

	XCUIElement *pushCheckbox = self.app.checkBoxes[@"PushAfterCommit"];
	XCUIElement *remotePopup = self.app.popUpButtons[@"PushRemote"];
	XCTAssertTrue([pushCheckbox waitForExistenceWithTimeout:10]);
	XCTAssertFalse(pushCheckbox.isEnabled);
	XCTAssertFalse(remotePopup.isEnabled);
	XCTAssertEqualObjects(remotePopup.value, @"No Remotes");

	[self configureOriginForRepository:repositoryPath];
	NSPredicate *remoteAvailable = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		return pushCheckbox.isEnabled && remotePopup.isEnabled && [remotePopup.value isEqual:@"origin"];
	}];
	XCTNSPredicateExpectation *remoteExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:remoteAvailable object:pushCheckbox];
	[self waitForExpectations:@[ remoteExpectation ] timeout:15];

	XCTAssertTrue(([self runGit:@[ @"checkout", @"--quiet", @"--detach", @"HEAD" ] inDirectory:repositoryPath]));
	NSPredicate *detachedDisabled = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		return !pushCheckbox.isEnabled && !remotePopup.isEnabled;
	}];
	XCTNSPredicateExpectation *detachedExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:detachedDisabled object:pushCheckbox];
	[self waitForExpectations:@[ detachedExpectation ] timeout:15];
}

- (void)testUncommittedChangesRowAppearsForDirtyRepository
{
	[self.app terminate];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow]);
	[self selectHistoryForCurrentBranch];

	XCUIElement *workingState = [self.app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"value == '0 staged, 1 unstaged, 1 untracked'"]].firstMatch;
	XCTAssertTrue([workingState waitForExistenceWithTimeout:15], @"Dirty repositories should pin an Uncommitted Changes row above history");
	[self saveWindowScreenshotNamed:@"uncommitted-changes-row"];
}

- (void)testWorkingStateInsertionPreservesAnOlderCommitSelection
{
	[self.app terminate];
	[self setLaunchPreference:@"PBUseRepositoryWatcher" value:@"YES"];
	[self setLaunchPreference:@"PBRefreshOnApplicationFocus" value:@"NO"];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	XCTAssertTrue(([self runGit:@[ @"reset", @"--hard", @"--quiet", @"HEAD" ] inDirectory:fixture]));
	XCTAssertTrue(([self runGit:@[ @"clean", @"-fd", @"--quiet" ] inDirectory:fixture]));
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow]);
	XCUIElement *table = [self selectHistoryForCurrentBranch];
	XCUIElement *initialRow = [table.tableRows containingType:XCUIElementTypeStaticText identifier:@"Initial"].firstMatch;
	XCTAssertTrue([initialRow waitForExistenceWithTimeout:15]);
	[initialRow click];
	XCTAssertTrue(initialRow.isSelected);

	NSString *trackedPath = [fixture stringByAppendingPathComponent:@"tracked.swift"];
	XCTAssertTrue([@"tracked\nsecond\nthird\nexternal edit\n" writeToFile:trackedPath atomically:YES encoding:NSUTF8StringEncoding error:nil]);
	XCUIElement *workingState = [self.app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"value == '0 staged, 1 unstaged, 0 untracked'"]].firstMatch;
	XCTAssertTrue([workingState waitForExistenceWithTimeout:15]);
	XCUIElement *currentInitialRow = [table.tableRows containingType:XCUIElementTypeStaticText identifier:@"Initial"].firstMatch;
	XCTAssertTrue(currentInitialRow.isSelected, @"Adding Working State must not jump an older selection to HEAD. %@", table.debugDescription);
	[self saveWindowScreenshotNamed:@"working-state-preserves-old-selection"];
}

- (void)testMultipleCommitSelectionShowsDiffPresentationControl
{
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow], @"Commit selection requires a repository window");
	XCUIElement *table = [self selectHistoryForCurrentBranch];
	XCUIElement *firstCommit = [table.tableRows elementBoundByIndex:1];
	XCUIElement *secondCommit = [table.tableRows elementBoundByIndex:2];
	XCTAssertTrue([firstCommit waitForExistenceWithTimeout:15]);
	XCTAssertTrue([secondCommit waitForExistenceWithTimeout:15], @"The screenshot repository must contain at least two commits plus working state");
	[firstCommit click];
	[XCUIElement performWithKeyModifiers:XCUIKeyModifierCommand
								   block:^{
									   [secondCommit click];
								   }];

	XCUIElement *presentation = [[self.app descendantsMatchingType:XCUIElementTypeAny] elementMatchingPredicate:[NSPredicate predicateWithFormat:@"identifier == 'MultiCommitDiffPresentation'"]];
	XCTAssertTrue([presentation waitForExistenceWithTimeout:10]);
	[self saveWindowScreenshotNamed:@"multiple-commit-diff"];
}

- (void)testHistoryAndFetchPreferencesAreAvailable
{
	[self.app terminate];
	NSMutableArray<NSString *> *arguments = [self.app.launchArguments mutableCopy];
	arguments[arguments.count - 1] = @"History & Fetch";
	self.app.launchArguments = arguments;
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCUIElement *historySorting = self.app.checkBoxes[@"Allow commit columns to sort history"];
	[self openPreferencesWaitingForElement:historySorting];
	XCTAssertTrue([self.app.popUpButtons.firstMatch waitForExistenceWithTimeout:5]);
	[self saveWindowScreenshotNamed:@"history-fetch-preferences"];
}

- (void)testGeneralPreferencesOfferRefreshOnFocusWithoutCommitGuides
{
	[self.app terminate];
	[self setLaunchPreference:@"PBUseRepositoryWatcher" value:@"NO"];
	[self setLaunchPreference:@"PBRefreshOnApplicationFocus" value:@"YES"];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];

	XCUIElement *continuousWatch = self.app.checkBoxes[@"Watch for changes in repositories"];
	[self openPreferencesWaitingForElement:continuousWatch];
	XCUIElement *refreshOnFocus = self.app.checkBoxes[@"Refresh repositories when Half Dark regains focus"];
	XCTAssertTrue([refreshOnFocus waitForExistenceWithTimeout:5]);
	XCTAssertFalse([continuousWatch.value boolValue]);
	XCTAssertFalse(continuousWatch.isEnabled);
	XCTAssertTrue([refreshOnFocus.value boolValue]);
	XCTAssertTrue(refreshOnFocus.isEnabled);
	XCTAssertFalse(self.app.checkBoxes[@"Show column guides in commit message"].exists);
	[self saveWindowScreenshotNamed:@"refresh-on-focus-preference"];
}

- (void)testAppearancePreferenceOffersAutomaticLightAndDark
{
	NSArray<NSDictionary<NSString *, NSString *> *> *choices = @[
		@{@"title" : @"Dark", @"value" : @"2"},
		@{@"title" : @"Light", @"value" : @"1"},
		@{@"title" : @"Automatic (System)", @"value" : @"0"},
	];
	for (NSDictionary<NSString *, NSString *> *choice in choices) {
		[self.app terminate];
		NSMutableArray<NSString *> *arguments = [self.app.launchArguments mutableCopy];
		NSString *preferenceFlag = @"-PBAppearancePreference";
		for (NSInteger index = (NSInteger)arguments.count - 1; index >= 0; index--) {
			if (![arguments[index] isEqualToString:preferenceFlag])
				continue;
			[arguments removeObjectAtIndex:(NSUInteger)index];
			if ((NSUInteger)index < arguments.count)
				[arguments removeObjectAtIndex:(NSUInteger)index];
		}
		[arguments addObjectsFromArray:@[ preferenceFlag, choice[@"value"] ]];
		self.app.launchArguments = arguments;
		[self prepareDefaultLaunchEnvironment];
		[self.app launch];

		XCUIElement *appearance = self.app.popUpButtons[@"AppearancePreference"];
		[self openPreferencesWaitingForElement:appearance];
		[self waitForElement:appearance toHaveValue:choice[@"title"] timeout:30];
		[self saveWindowScreenshotNamed:[NSString stringWithFormat:@"appearance-%@", [choice[@"title"] lowercaseString]]];
	}
}

- (void)testDockIconPreferencesOfferFourRobotFaces
{
	[self.app terminate];
	NSMutableArray<NSString *> *arguments = [self.app.launchArguments mutableCopy];
	arguments[arguments.count - 1] = @"Dock Icon";
	self.app.launchArguments = arguments;
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];

	XCUIElement *firstButton = self.app.checkBoxes[@"DockIcon.0"];
	[self openPreferencesWaitingForElement:firstButton];
	NSArray<NSString *> *iconTitles = @[ @"Plus Eyes", @"Bracketed", @"Cursor", @"Mixed Diff" ];
	XCUIElementQuery *iconButtonQuery =
		[self.app.checkBoxes matchingPredicate:[NSPredicate predicateWithFormat:@"title IN %@", iconTitles]];
	NSArray<XCUIElement *> *buttons = iconButtonQuery.allElementsBoundByIndex;
	XCTAssertEqual(buttons.count, (NSUInteger)4, @"Each robot face should be available");
	[self saveWindowScreenshotNamed:@"dock-icon-robot-face-choices"];
}

- (void)testCommitContextMenuScreenshot
{
	[self.app terminate];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	XCTAssertTrue(([self runGit:@[ @"reset", @"--hard", @"--quiet", @"HEAD" ] inDirectory:fixture]));
	XCTAssertTrue(([self runGit:@[ @"clean", @"-fd", @"--quiet" ] inDirectory:fixture]));
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow], @"The context menu requires a repository window");
	XCUIElement *table = [self selectHistoryForCurrentBranch];
	XCUIElement *window = self.app.windows.firstMatch;
	XCUIElement *selectedRow = [table.tableRows containingType:XCUIElementTypeStaticText identifier:@"Third"].firstMatch;
	XCUIElement *clickedRow = [table.tableRows containingType:XCUIElementTypeStaticText identifier:@"Initial"].firstMatch;
	XCTAssertTrue([selectedRow waitForExistenceWithTimeout:15]);
	XCTAssertTrue([clickedRow waitForExistenceWithTimeout:15]);
	[selectedRow click];
	XCTAssertTrue(selectedRow.isSelected);

	[clickedRow rightClick];

	XCUIElement *menu = self.app.menus.firstMatch;
	XCTAssertTrue([menu waitForExistenceWithTimeout:5], @"Right-clicking a commit should open its context menu");
	XCTAssertTrue([menu.menuItems.firstMatch waitForExistenceWithTimeout:5], @"The commit context menu should finish populating");
	XCTAssertTrue(clickedRow.isSelected, @"The context menu and table selection should target the same commit");
	XCTAssertFalse(selectedRow.isSelected);
	[self saveWindowScreenshotNamed:@"commit-context-menu"];

	// Dismiss the menu
	[window typeKey:XCUIKeyboardKeyEscape modifierFlags:0];
}

- (void)testForgeNavigationToolbarMenuScreenshot
{
	[self.app terminate];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	XCTAssertTrue(([self runGit:@[ @"remote", @"add", @"origin", @"https://github.com/hbmartin/gitx.git" ]
					inDirectory:fixture]));
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow], @"Forge navigation requires a repository window");
	XCUIElement *history = [self selectHistoryForCurrentBranch];
	[self saveWindowScreenshotNamed:@"forge-navigation-available-window"];
	XCUIElementQuery *toolbarMenuButtons =
		[self.app.toolbars.firstMatch descendantsMatchingType:XCUIElementTypeMenuButton];
	XCUIElement *viewRemoteMenuButton =
		[toolbarMenuButtons matchingPredicate:[NSPredicate predicateWithFormat:@"label == %@", @"View Remote menu"]]
			.firstMatch;
	XCTAssertTrue([viewRemoteMenuButton waitForExistenceWithTimeout:10],
				  @"The native View Remote toolbar item should expose its labelled pull-down button");
	XCTAssertEqualObjects(viewRemoteMenuButton.label, @"View Remote menu");
	[viewRemoteMenuButton click];
	XCUIElement *toolbarMenu = viewRemoteMenuButton.menus.firstMatch;
	XCTAssertTrue([toolbarMenu waitForExistenceWithTimeout:5]);
	XCUIElement *toolbarPrimary = toolbarMenu.menuItems[@"GitX.Toolbar.ViewRemote.Primary"];
	XCUIElement *toolbarRepository = toolbarMenu.menuItems[@"GitX.Repository.ForgeLinks.Repository"];
	XCUIElement *toolbarNumber = toolbarMenu.menuItems[@"GitX.Repository.ForgeLinks.PullRequestOrIssue"];
	XCTAssertTrue([toolbarPrimary waitForExistenceWithTimeout:5]);
	XCTAssertTrue([toolbarRepository waitForExistenceWithTimeout:5]);
	XCTAssertTrue([toolbarNumber waitForExistenceWithTimeout:5]);
	XCTAssertEqualObjects(toolbarPrimary.label, @"View Remote");
	XCTAssertEqualObjects(toolbarRepository.label, @"View repository on GitHub");
	XCTAssertEqualObjects(toolbarNumber.label, @"Open pull request or issue on GitHub");
	[self saveScreenshotNamed:@"m0-forge-navigation-toolbar-menu"];
	[history click];
	NSPredicate *menuDismissed = [NSPredicate predicateWithFormat:@"exists == NO"];
	[self waitForExpectations:@[ [[XCTNSPredicateExpectation alloc] initWithPredicate:menuDismissed object:toolbarMenu] ]
					  timeout:5];
}

- (void)testForgeNavigationRepositoryMenuAndAmbiguousNumberChooserScreenshots
{
	[self.app terminate];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	XCTAssertTrue(([self runGit:@[ @"remote", @"add", @"origin", @"https://github.com/hbmartin/gitx.git" ]
					inDirectory:fixture]));
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow], @"Forge navigation requires a repository window");
	[self selectHistoryForCurrentBranch];

	XCUIElement *repositoryMenuBarItem = self.app.menuBars.menuBarItems[@"Repository"];
	XCTAssertTrue([repositoryMenuBarItem waitForExistenceWithTimeout:5]);
	[repositoryMenuBarItem click];
	XCUIElement *repositoryMenu = repositoryMenuBarItem.menus.firstMatch;
	XCTAssertTrue([repositoryMenu waitForExistenceWithTimeout:5]);
	XCUIElement *repositoryItem = repositoryMenu.menuItems[@"GitX.Repository.ForgeLinks.Repository"];
	XCUIElement *numberItem = repositoryMenu.menuItems[@"GitX.Repository.ForgeLinks.PullRequestOrIssue"];
	XCTAssertTrue([repositoryItem waitForExistenceWithTimeout:5]);
	XCTAssertTrue([numberItem waitForExistenceWithTimeout:5]);
	XCTAssertEqualObjects(repositoryItem.label, @"View repository on GitHub");
	XCTAssertEqualObjects(numberItem.label, @"Open pull request or issue on GitHub");
	[self saveScreenshotNamed:@"m0-forge-navigation-repository-menu"];
	[numberItem click];

	XCUIElement *referenceSheet = self.app.sheets.firstMatch;
	XCUIElement *referencePrompt = referenceSheet.staticTexts[@"Open Pull Request or Issue"];
	XCTAssertTrue([referencePrompt waitForExistenceWithTimeout:5]);
	XCUIElement *referenceField = referenceSheet.textFields[@"GitX.ForgeLinks.NumberedReference"];
	XCTAssertTrue([referenceField waitForExistenceWithTimeout:5]);
	[referenceField click];
	[referenceField typeText:@"#42"];
	XCUIElement *continueButton = referenceSheet.buttons[@"Continue"];
	XCTAssertTrue([continueButton waitForExistenceWithTimeout:5]);
	[continueButton click];

	XCUIElement *choiceSheet = self.app.sheets.firstMatch;
	XCUIElement *choicePrompt = choiceSheet.staticTexts[@"Choose a Destination"];
	XCTAssertTrue([choicePrompt waitForExistenceWithTimeout:5]);
	XCUIElement *destinationChoice = choiceSheet.popUpButtons[@"GitX.ForgeLinks.DestinationChoice"];
	XCTAssertTrue([destinationChoice waitForExistenceWithTimeout:5]);
	[destinationChoice click];
	XCUIElement *pullRequestChoice = destinationChoice.menuItems[@"hbmartin/gitx — Pull Request #42"];
	XCUIElement *issueChoice = destinationChoice.menuItems[@"hbmartin/gitx — Issue #42"];
	XCTAssertTrue([pullRequestChoice waitForExistenceWithTimeout:5]);
	XCTAssertTrue([issueChoice waitForExistenceWithTimeout:5]);
	[self saveScreenshotNamed:@"m0-forge-navigation-number-destination-chooser"];
}

- (void)testManualRefreshUpdatesCheckedOutBranchAndSidebar
{
	[self.app terminate];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	XCTAssertTrue(([self runGit:@[ @"reset", @"--hard", @"--quiet", @"HEAD" ] inDirectory:fixture]));
	XCTAssertTrue(([self runGit:@[ @"clean", @"-fd", @"--quiet" ] inDirectory:fixture]));
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow]);
	XCUIElement *currentBranch = [self.app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"value == 'main'"]].firstMatch;
	XCTAssertTrue([currentBranch waitForExistenceWithTimeout:10]);
	XCTAssertTrue(([self runGit:@[ @"checkout", @"--quiet", @"-b", @"feature/manual-ui-refresh" ] inDirectory:fixture]));

	XCUIElement *window = self.app.windows.firstMatch;
	[window typeKey:@"r" modifierFlags:XCUIKeyModifierCommand];
	XCUIElement *newBranch = [self.app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"value ENDSWITH 'manual-ui-refresh'"]].firstMatch;
	XCTAssertTrue([newBranch waitForExistenceWithTimeout:15], @"Manual refresh should reveal externally created branches");
	NSPredicate *updatedTitle = [NSPredicate predicateWithFormat:@"title CONTAINS 'feature/manual-ui-refresh'"];
	XCTNSPredicateExpectation *titleExpectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:updatedTitle object:window];
	[self waitForExpectations:@[ titleExpectation ] timeout:15];
	[self saveWindowScreenshotNamed:@"manual-refresh-updated-branch"];
}

- (void)testManualRefreshRevealsExternallyConfiguredRemoteBeforeFetch
{
	[self.app terminate];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	NSString *remotePath = [fixture stringByAppendingString:@"-cli-added-remote.git"];
	[self.temporaryRepositoryPaths addObject:remotePath];
	XCTAssertTrue(([self runGit:@[ @"init", @"--bare", @"--quiet", remotePath ] inDirectory:fixture]));
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow]);

	XCTAssertTrue(([self runGit:@[ @"remote", @"add", @"cli-added", remotePath ] inDirectory:fixture]));
	[self.app.windows.firstMatch typeKey:@"r" modifierFlags:XCUIKeyModifierCommand];
	XCUIElement *remote = [self.app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"value == 'cli-added'"]].firstMatch;
	XCTAssertTrue([remote waitForExistenceWithTimeout:15], @"Manual refresh should show a configured remote before its first fetch");
	[self saveWindowScreenshotNamed:@"manual-refresh-cli-added-remote"];
}

- (void)testJumpToCheckedOutBranchToolbarButtonAndHotkey
{
	[self.app terminate];
	NSString *fixture = [self makeDirtyRepositoryFixture];
	XCTAssertTrue(([self runGit:@[ @"reset", @"--hard", @"--quiet", @"HEAD" ] inDirectory:fixture]));
	XCTAssertTrue(([self runGit:@[ @"clean", @"-fd", @"--quiet" ] inDirectory:fixture]));
	self.app.launchEnvironment = [self launchEnvironmentForRepository:fixture];
	[self prepareDefaultLaunchEnvironment];
	[self.app launch];
	XCTAssertTrue([self waitForWindow]);
	[self selectHistoryForCurrentBranch];

	XCUIElement *window = self.app.windows.firstMatch;
	[self.app activate];
	[self saveWindowScreenshotNamed:@"checked-out-branch-available-window"];
	XCUIElement *button = self.app.buttons[@"Current Branch"];
	XCTAssertTrue([button waitForExistenceWithTimeout:30], @"The repository toolbar should expose the checked-out branch action");
	XCTAssertTrue([self.app.menuItems[@"Jump to Checked-Out Branch"] waitForExistenceWithTimeout:5], @"The View menu should expose the checked-out branch hotkey");

	XCTAssertTrue(([self runGit:@[ @"checkout", @"--quiet", @"-b", @"feature/hotkey-jump" ] inDirectory:fixture]));
	[window typeKey:@"j" modifierFlags:(XCUIKeyModifierCommand | XCUIKeyModifierOption)];
	XCUIElement *hotkeyBranch = [self.app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"value ENDSWITH 'hotkey-jump'"]].firstMatch;
	XCTAssertTrue([hotkeyBranch waitForExistenceWithTimeout:15], @"The hotkey should reveal the externally checked-out branch");
	NSPredicate *hotkeyTitle = [NSPredicate predicateWithFormat:@"title CONTAINS 'feature/hotkey-jump'"];
	[self waitForExpectations:@[ [[XCTNSPredicateExpectation alloc] initWithPredicate:hotkeyTitle object:window] ] timeout:15];

	XCTAssertTrue(([self runGit:@[ @"checkout", @"--quiet", @"-b", @"feature/button-jump" ] inDirectory:fixture]));
	[button click];
	XCUIElement *buttonBranch = [self.app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"value ENDSWITH 'button-jump'"]].firstMatch;
	XCTAssertTrue([buttonBranch waitForExistenceWithTimeout:15], @"The toolbar button should reveal the externally checked-out branch");
	NSPredicate *buttonTitle = [NSPredicate predicateWithFormat:@"title CONTAINS 'feature/button-jump'"];
	[self waitForExpectations:@[ [[XCTNSPredicateExpectation alloc] initWithPredicate:buttonTitle object:window] ] timeout:15];
	[self saveWindowScreenshotNamed:@"jump-to-checked-out-branch"];
}

@end
