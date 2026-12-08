#import "GitXTestTemporaryDirectory.h"
#import <XCTest/XCTest.h>
#import <ObjectiveGit/GTRepository.h>
#import <CoreServices/CoreServices.h>

#import "PBGitRepository.h"
#import "PBGitRepositoryWatcher.h"
#import "PBTask.h"

NS_ASSUME_NONNULL_BEGIN

@interface PBRepositoryRefreshCoordinator : NSObject
- (instancetype)initWithDelay:(NSTimeInterval)delay
			  deliveryHandler:(void (^)(NSUInteger eventType, NSArray<NSString *> *paths))deliveryHandler;
- (void)recordEventType:(NSUInteger)eventType paths:(NSArray<NSString *> *)paths;
- (void)cancel;
@end

@interface PBCommitRenderInput : NSObject
@property (nonatomic, copy, readonly) NSString *sha;
@property (nonatomic, copy, readonly) NSString *title;
- (instancetype)initWithSHA:(NSString *)sha
				  parentSHA:(nullable NSString *)parentSHA
				  shortName:(NSString *)shortName
					subject:(NSString *)subject
					 author:(NSString *)author
				 authorDate:(NSString *)authorDate;
@end

@class PBGitRepositoryWatcherEventPath;

@interface PBGitRepositoryWatcher (GitXTests)
- (nullable NSDate *)fileModificationDateAtPath:(NSString *)path;
- (BOOL)indexChanged;
- (BOOL)gitDirectoryChanged;
- (void)handleGitDirEventCallback:(NSArray<PBGitRepositoryWatcherEventPath *> *)eventPaths;
- (void)handleWorkDirEventCallback:(NSArray<PBGitRepositoryWatcherEventPath *> *)eventPaths;
@end

@interface PBGitRepositoryWatcherEventPath : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic) FSEventStreamEventFlags flag;
@end

@interface PBGitRepositoryWatcherCallbackContext : NSObject
- (instancetype)initWithWatcher:(PBGitRepositoryWatcher *)watcher;
@end

extern void PBGitRepositoryWatcherCallback(ConstFSEventStreamRef _Nullable streamRef,
										   void *clientCallBackInfo,
										   size_t numEvents,
										   void *eventPaths,
										   const FSEventStreamEventFlags eventFlags[],
										   const FSEventStreamEventId eventIds[]);

@interface PBThreadCheckedRepository : PBGitRepository

@property (nonatomic, readonly) NSUInteger offMainGTRepositoryAccessCount;

- (void)resetOffMainGTRepositoryAccessCount;

@end

@implementation PBThreadCheckedRepository {
	NSUInteger _offMainGTRepositoryAccessCount;
}

- (nullable GTRepository *)gtRepo
{
	if (!NSThread.isMainThread) {
		@synchronized(self) {
			_offMainGTRepositoryAccessCount++;
		}
	}
	return [super gtRepo];
}

- (NSUInteger)offMainGTRepositoryAccessCount
{
	@synchronized(self) {
		return _offMainGTRepositoryAccessCount;
	}
}

- (void)resetOffMainGTRepositoryAccessCount
{
	@synchronized(self) {
		_offMainGTRepositoryAccessCount = 0;
	}
}

@end

@interface PBGitRepositoryWatcherTests : XCTestCase

@property (nonatomic, strong) NSURL *repositoryURL;
@property (nonatomic, strong, nullable) PBThreadCheckedRepository *repository;
@property (nonatomic, strong, nullable) id previousUseWatcherPreference;
@property (nonatomic, strong, nullable) id previousFocusRefreshPreference;

@end


@implementation PBGitRepositoryWatcherTests

- (void)setUp
{
	[super setUp];

	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	self.previousUseWatcherPreference = [defaults objectForKey:@"PBUseRepositoryWatcher"];
	self.previousFocusRefreshPreference = [defaults objectForKey:@"PBRefreshOnApplicationFocus"];
	[defaults setBool:YES forKey:@"PBUseRepositoryWatcher"];
	[defaults setBool:NO forKey:@"PBRefreshOnApplicationFocus"];

	self.repositoryURL = [NSURL fileURLWithPath:[GitXTestTemporaryDirectory()
													stringByAppendingPathComponent:[NSString stringWithFormat:@"GitXWatcherTests-%@", NSUUID.UUID.UUIDString]]
									isDirectory:YES];
	NSError *error = nil;
	NSString *gitOutput = [PBTask outputForCommand:@"/usr/bin/git"
										 arguments:@[ @"init", @"--quiet", self.repositoryURL.path ]
									   inDirectory:nil
											 error:&error];
	XCTAssertNotNil(gitOutput, @"%@", error);
	NSString *trackedPath = [self.repositoryURL.path stringByAppendingPathComponent:@"changed.txt"];
	XCTAssertTrue([@"initial\n" writeToFile:trackedPath atomically:NO encoding:NSUTF8StringEncoding error:&error], @"%@", error);
	gitOutput = [PBTask outputForCommand:@"/usr/bin/git"
							   arguments:@[ @"add", @"changed.txt" ]
							 inDirectory:self.repositoryURL.path
								   error:&error];
	XCTAssertNotNil(gitOutput, @"%@", error);
	gitOutput = [PBTask outputForCommand:@"/usr/bin/git"
							   arguments:@[ @"-c", @"user.name=GitX Tests", @"-c", @"user.email=gitx-tests@example.com", @"commit", @"--quiet", @"-m", @"Initial" ]
							 inDirectory:self.repositoryURL.path
								   error:&error];
	XCTAssertNotNil(gitOutput, @"%@", error);
	self.repository = [[PBThreadCheckedRepository alloc] initWithURL:self.repositoryURL error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);
	[self.repository resetOffMainGTRepositoryAccessCount];
}

- (void)tearDown
{
	self.repository = nil;
	[[NSFileManager defaultManager] removeItemAtURL:self.repositoryURL error:nil];

	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	if (self.previousUseWatcherPreference) {
		[defaults setObject:self.previousUseWatcherPreference forKey:@"PBUseRepositoryWatcher"];
	} else {
		[defaults removeObjectForKey:@"PBUseRepositoryWatcher"];
	}
	if (self.previousFocusRefreshPreference) {
		[defaults setObject:self.previousFocusRefreshPreference forKey:@"PBRefreshOnApplicationFocus"];
	} else {
		[defaults removeObjectForKey:@"PBRefreshOnApplicationFocus"];
	}

	[super tearDown];
}

- (void)testWorkingTreeEditCallbackDeliversRepositoryNotificationOnMainThread
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	[watcher stop];
	XCTestExpectation *delivered = [self expectationWithDescription:@"Watcher delivered working-tree edit"];
	NSString *changedPath = [self.repositoryURL.path stringByAppendingPathComponent:@"changed.txt"];
	id notificationToken = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitRepositoryEventNotification
					object:self.repository
					 queue:NSOperationQueue.mainQueue
				usingBlock:^(NSNotification *notification) {
					XCTAssertTrue(NSThread.isMainThread);
					NSUInteger eventType = [notification.userInfo[kPBGitRepositoryEventTypeUserInfoKey] unsignedIntegerValue];
					XCTAssertNotEqual(eventType & PBGitRepositoryWatcherEventTypeWorkingDirectory, (NSUInteger)0);
					NSArray<NSString *> *paths = notification.userInfo[kPBGitRepositoryEventPathsUserInfoKey];
					XCTAssertTrue([paths containsObject:changedPath]);
					[delivered fulfill];
				}];

	NSError *error = nil;
	NSString *output = [PBTask outputForCommand:@"/bin/sh"
									  arguments:@[ @"-c", @"printf 'changed\\n' > changed.txt" ]
									inDirectory:self.repositoryURL.path
										  error:&error];
	XCTAssertNotNil(output, @"%@", error);
	PBGitRepositoryWatcherCallbackContext *context =
		[[PBGitRepositoryWatcherCallbackContext alloc] initWithWatcher:watcher];
	NSArray<NSString *> *eventPaths = @[ changedPath, self.repositoryURL.path ];
	FSEventStreamEventFlags eventFlags[] = {kFSEventStreamEventFlagNone, kFSEventStreamEventFlagNone};
	FSEventStreamEventId eventIds[] = {3, 4};
	PBGitRepositoryWatcherCallback(NULL,
								   (__bridge void *)context,
								   eventPaths.count,
								   (__bridge void *)eventPaths,
								   eventFlags,
								   eventIds);

	[self waitForExpectations:@[ delivered ] timeout:2.0];
	[[NSNotificationCenter defaultCenter] removeObserver:notificationToken];
	XCTAssertEqual(self.repository.offMainGTRepositoryAccessCount, (NSUInteger)0);
}

- (void)testWatcherOwnsDistinctRepositoryAndLibgit2Handles
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	GTRepository *statusRepository = [watcher valueForKey:@"statusRepository"];

	XCTAssertNotNil(statusRepository);
	XCTAssertNotEqual(statusRepository, self.repository.gtRepo);
	XCTAssertNotEqual(statusRepository.git_repository, self.repository.gtRepo.git_repository);
}

// Private watcher probes stay in the Objective-C compatibility fixture.
- (void)testWatcherSettlesUnchangedFilesAndBareRepositoriesHaveNoIndexChanges
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	[watcher stop];
	[watcher setValue:nil forKey:@"indexTouchDate"];
	XCTAssertTrue([watcher indexChanged]);
	XCTAssertFalse([watcher indexChanged]);
	BOOL changed = YES;
	for (NSUInteger attempt = 0; attempt < 100 && changed; attempt++) {
		changed = [watcher gitDirectoryChanged];
	}
	XCTAssertFalse(changed, @"Unchanged Git directory entries must settle without repeated refreshes");
	NSURL *bareURL = [self.repositoryURL URLByAppendingPathComponent:@"bare.git"];
	NSError *error = nil;
	NSString *output = [PBTask outputForCommand:@"/usr/bin/git" arguments:@[ @"init", @"--bare", bareURL.path ] inDirectory:self.repositoryURL.path error:&error];
	XCTAssertNotNil(output, @"%@", error);
	PBGitRepository *bare = [[PBGitRepository alloc] initWithURL:bareURL error:&error];
	XCTAssertNotNil(bare, @"%@", error);
	PBGitRepositoryWatcher *bareWatcher = [[PBGitRepositoryWatcher alloc] initWithRepository:bare];
	[bareWatcher stop];
	XCTAssertFalse([bareWatcher indexChanged]);
	XCTAssertTrue(bare.isBareRepository);
}

- (void)testWatcherReportsExistingAndMissingFileModificationDates
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	NSString *trackedPath = [self.repositoryURL.path stringByAppendingPathComponent:@"changed.txt"];
	NSString *missingPath = [self.repositoryURL.path stringByAppendingPathComponent:@"missing.txt"];

	XCTAssertNotNil([watcher fileModificationDateAtPath:trackedPath]);
	XCTAssertNil([watcher fileModificationDateAtPath:missingPath]);
}

- (void)testWorkingTreeCallbackRefreshesConservativelyWithoutIsolatedStatusHandle
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	[watcher stop];
	[watcher setValue:nil forKey:@"statusRepository"];
	NSString *changedPath = [self.repositoryURL.path stringByAppendingPathComponent:@"changed.txt"];
	PBGitRepositoryWatcherEventPath *eventPath = [PBGitRepositoryWatcherEventPath new];
	eventPath.path = changedPath;
	eventPath.flag = kFSEventStreamEventFlagNone;
	PBGitRepositoryWatcherEventPath *outsideEventPath = [PBGitRepositoryWatcherEventPath new];
	outsideEventPath.path = GitXTestTemporaryDirectory();
	outsideEventPath.flag = kFSEventStreamEventFlagNone;
	XCTestExpectation *notification =
		[self expectationForNotification:PBGitRepositoryEventNotification
								  object:self.repository
								 handler:^BOOL(NSNotification *note) {
									 NSUInteger eventType = [note.userInfo[kPBGitRepositoryEventTypeUserInfoKey] unsignedIntegerValue];
									 NSArray<NSString *> *paths = note.userInfo[kPBGitRepositoryEventPathsUserInfoKey];
									 XCTAssertNotEqual(eventType & PBGitRepositoryWatcherEventTypeWorkingDirectory, (NSUInteger)0);
									 XCTAssertEqualObjects(paths, @[ changedPath ]);
									 return YES;
								 }];

	[watcher handleWorkDirEventCallback:@[ outsideEventPath, eventPath ]];

	[self waitForExpectations:@[ notification ] timeout:2.0];
}

- (void)testWatcherCallbackIgnoresGitLockFiles
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	PBGitRepositoryWatcherCallbackContext *context =
		[[PBGitRepositoryWatcherCallbackContext alloc] initWithWatcher:watcher];
	NSString *lockPath = [[watcher valueForKey:@"gitDir"] stringByAppendingPathComponent:@"index.lock"];
	NSArray<NSString *> *eventPaths = @[ lockPath ];
	FSEventStreamEventFlags eventFlags[] = {kFSEventStreamEventFlagNone};
	FSEventStreamEventId eventIds[] = {1};
	XCTestExpectation *notification = [self expectationForNotification:PBGitRepositoryEventNotification
																object:self.repository
															   handler:nil];
	notification.inverted = YES;

	PBGitRepositoryWatcherCallback(NULL,
								   (__bridge void *)context,
								   eventPaths.count,
								   (__bridge void *)eventPaths,
								   eventFlags,
								   eventIds);

	[self waitForExpectations:@[ notification ] timeout:0.2];
}

- (void)testWatcherCallbackReportsGitDirectoryRootEventsDeterministically
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	[watcher stop];
	PBGitRepositoryWatcherCallbackContext *context =
		[[PBGitRepositoryWatcherCallbackContext alloc] initWithWatcher:watcher];
	NSError *error = nil;
	XCTAssertTrue([@"indexed change\n" writeToFile:[self.repositoryURL.path stringByAppendingPathComponent:@"changed.txt"]
										atomically:NO
										  encoding:NSUTF8StringEncoding
											 error:&error],
				  @"%@", error);
	NSString *output = [PBTask outputForCommand:@"/usr/bin/git"
									  arguments:@[ @"add", @"changed.txt" ]
									inDirectory:self.repositoryURL.path
										  error:&error];
	XCTAssertNotNil(output, @"%@", error);
	NSString *gitDirectoryPath = [watcher valueForKey:@"gitDir"];
	NSArray<NSString *> *eventPaths = @[ gitDirectoryPath ];
	FSEventStreamEventFlags eventFlags[] = {kFSEventStreamEventFlagRootChanged};
	FSEventStreamEventId eventIds[] = {2};
	XCTestExpectation *notification =
		[self expectationForNotification:PBGitRepositoryEventNotification
								  object:self.repository
								 handler:^BOOL(NSNotification *note) {
									 NSUInteger eventType =
										 [note.userInfo[kPBGitRepositoryEventTypeUserInfoKey] unsignedIntegerValue];
									 NSArray<NSString *> *paths = note.userInfo[kPBGitRepositoryEventPathsUserInfoKey];
									 XCTAssertNotEqual(eventType & PBGitRepositoryWatcherEventTypeIndex, (NSUInteger)0);
									 XCTAssertNotEqual(eventType & PBGitRepositoryWatcherEventTypeGitDirectory, (NSUInteger)0);
									 XCTAssertTrue([paths containsObject:gitDirectoryPath]);
									 return YES;
								 }];

	PBGitRepositoryWatcherCallback(NULL,
								   (__bridge void *)context,
								   eventPaths.count,
								   (__bridge void *)eventPaths,
								   eventFlags,
								   eventIds);

	NSMutableArray<PBGitRepositoryWatcherEventPath *> *branchEvents = [NSMutableArray array];
	for (NSString *path in @[
			 gitDirectoryPath,
			 [gitDirectoryPath stringByAppendingPathComponent:@"objects/pack"],
			 [gitDirectoryPath stringByAppendingPathComponent:@"index"],
			 [gitDirectoryPath stringByAppendingPathComponent:@"refs/heads/main"],
		 ]) {
		PBGitRepositoryWatcherEventPath *eventPath = [PBGitRepositoryWatcherEventPath new];
		eventPath.path = path;
		eventPath.flag = kFSEventStreamEventFlagNone;
		[branchEvents addObject:eventPath];
	}
	[watcher handleGitDirEventCallback:branchEvents];

	[self waitForExpectations:@[ notification ] timeout:2.0];
}

- (void)testWatcherCallbackReportsSharedReferenceEventsDeterministically
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	[watcher stop];
	NSURL *linkedURL = [self.repositoryURL URLByAppendingPathComponent:@"linked checkout" isDirectory:YES];
	NSError *error = nil;
	NSString *output = [PBTask outputForCommand:@"/usr/bin/git"
									  arguments:@[ @"worktree", @"add", @"--quiet", @"--detach", linkedURL.path, @"HEAD" ]
									inDirectory:self.repositoryURL.path
										  error:&error];
	XCTAssertNotNil(output, @"%@", error);
	PBGitRepository *linkedRepository = [[PBGitRepository alloc] initWithURL:linkedURL error:&error];
	XCTAssertNotNil(linkedRepository, @"%@", error);
	watcher = [linkedRepository valueForKey:@"watcher"];
	XCTAssertNotNil(watcher);
	[watcher stop];
	NSString *commonDirectory = [watcher valueForKey:@"commonDir"];
	XCTAssertNotNil(commonDirectory);
	XCTAssertNotEqualObjects(commonDirectory, [watcher valueForKey:@"gitDir"]);
	PBGitRepositoryWatcherCallbackContext *context =
		[[PBGitRepositoryWatcherCallbackContext alloc] initWithWatcher:watcher];
	// References live in the common Git directory, so they report as shared repository events.
	NSString *referencePath = [commonDirectory.stringByStandardizingPath stringByAppendingPathComponent:@"refs/heads/shared"];
	NSArray<NSString *> *eventPaths = @[ referencePath ];
	FSEventStreamEventFlags eventFlags[] = {kFSEventStreamEventFlagNone};
	FSEventStreamEventId eventIds[] = {3};
	XCTestExpectation *notification =
		[self expectationForNotification:PBGitRepositoryEventNotification
								  object:linkedRepository
								 handler:^BOOL(NSNotification *note) {
									 NSUInteger eventType =
										 [note.userInfo[kPBGitRepositoryEventTypeUserInfoKey] unsignedIntegerValue];
									 NSArray<NSString *> *paths = note.userInfo[kPBGitRepositoryEventPathsUserInfoKey];
									 return (eventType & PBGitRepositoryWatcherEventTypeGitDirectory) != 0 && [paths containsObject:referencePath];
								 }];

	PBGitRepositoryWatcherCallback(NULL,
								   (__bridge void *)context,
								   eventPaths.count,
								   (__bridge void *)eventPaths,
								   eventFlags,
								   eventIds);

	[self waitForExpectations:@[ notification ] timeout:2.0];
}

- (void)testWorkDirectoryCallbackIgnoresOutsideAndInitiallyIgnoredPaths
{
	PBGitRepositoryWatcher *watcher = [self.repository valueForKey:@"watcher"];
	[watcher stop];
	NSError *error = nil;
	NSString *ignoredPath = [self.repositoryURL.path stringByAppendingPathComponent:@"ignored.txt"];
	XCTAssertTrue([@"ignored.txt\n" writeToFile:[self.repositoryURL.path stringByAppendingPathComponent:@".gitignore"]
									 atomically:NO
									   encoding:NSUTF8StringEncoding
										  error:&error],
				  @"%@", error);
	XCTAssertTrue([@"ignored\n" writeToFile:ignoredPath atomically:NO encoding:NSUTF8StringEncoding error:&error], @"%@", error);

	NSMutableArray<PBGitRepositoryWatcherEventPath *> *events = [NSMutableArray array];
	for (NSString *path in @[ [self.repositoryURL.path stringByAppendingString:@"-outside"], ignoredPath ]) {
		PBGitRepositoryWatcherEventPath *eventPath = [PBGitRepositoryWatcherEventPath new];
		eventPath.path = path;
		eventPath.flag = kFSEventStreamEventFlagNone;
		[events addObject:eventPath];
	}
	XCTestExpectation *notification = [self expectationForNotification:PBGitRepositoryEventNotification
																object:self.repository
															   handler:nil];
	notification.inverted = YES;

	[watcher handleWorkDirEventCallback:events];

	[self waitForExpectations:@[ notification ] timeout:0.2];
}

- (void)testLinkedWorktreeWatcherOpensStatusRepositoryFromWorktree
{
	NSURL *worktreeURL = [NSURL fileURLWithPath:[GitXTestTemporaryDirectory()
													stringByAppendingPathComponent:[NSString stringWithFormat:@"GitXWatcherWorktree-%@", NSUUID.UUID.UUIDString]]
									isDirectory:YES];
	NSError *error = nil;
	NSString *output = [PBTask outputForCommand:@"/usr/bin/git"
									  arguments:@[ @"worktree", @"add", @"--quiet", @"-b", @"watcher-linked", worktreeURL.path, @"HEAD" ]
									inDirectory:self.repositoryURL.path
										  error:&error];
	XCTAssertNotNil(output, @"%@", error);

	PBThreadCheckedRepository *worktreeRepository = [[PBThreadCheckedRepository alloc] initWithURL:worktreeURL error:&error];
	XCTAssertNotNil(worktreeRepository, @"%@", error);
	PBGitRepositoryWatcher *watcher = [worktreeRepository valueForKey:@"watcher"];
	GTRepository *statusRepository = [watcher valueForKey:@"statusRepository"];
	XCTAssertEqualObjects([statusRepository.fileURL.path stringByStandardizingPath], [worktreeURL.path stringByStandardizingPath]);
	XCTAssertNotEqual(statusRepository.git_repository, worktreeRepository.gtRepo.git_repository);

	worktreeRepository = nil;
	output = [PBTask outputForCommand:@"/usr/bin/git"
							arguments:@[ @"worktree", @"remove", @"--force", worktreeURL.path ]
						  inDirectory:self.repositoryURL.path
								error:&error];
	XCTAssertNotNil(output, @"%@", error);
	[[NSFileManager defaultManager] removeItemAtURL:worktreeURL error:nil];
}

- (void)testScheduledStreamDoesNotRetainWatcher
{
	__weak PBGitRepositoryWatcher *weakWatcher = nil;
	@autoreleasepool {
		PBGitRepositoryWatcher *watcher = [[PBGitRepositoryWatcher alloc] initWithRepository:self.repository];
		weakWatcher = watcher;
	}

	XCTAssertNil(weakWatcher);
}

@end

@interface PBRepositoryRefreshPolicy : NSObject
+ (BOOL)shouldRefreshAfterApplicationActivation;
+ (BOOL)shouldRefreshStatCacheAfterApplicationActivation;
@end

@interface PBRepositoryFocusRefreshCoordinator : NSObject
- (instancetype)initWithRepository:(PBGitRepository *)repository
				 gitExecutablePath:(NSString *)gitExecutablePath
					refreshHandler:(void (^)(void))refreshHandler;
- (BOOL)shouldRefreshForSnapshotComponents:(NSArray<NSData *> *)snapshotComponents;
- (void)resetSnapshot;
@end

@interface NSObject (PBRefreshCoalescerTesting)
- (instancetype)initWithDeliveryHandler:(void (^)(void))deliveryHandler;
- (void)requestRefresh;
- (void)cancel;
@end

@interface RepositoryRefreshCoordinatorTests : XCTestCase
@end

@interface RefreshCoalescerTests : XCTestCase
@end

@implementation RefreshCoalescerTests

- (void)testBurstOfRefreshRequestsDeliversOnce
{
	Class coalescerClass = NSClassFromString(@"PBRefreshCoalescer");
	XCTAssertNotNil(coalescerClass);
	if (!coalescerClass) return;
	XCTestExpectation *delivered = [self expectationWithDescription:@"Refresh delivered"];
	__block NSUInteger deliveryCount = 0;
	id coalescer = [[coalescerClass alloc] initWithDeliveryHandler:^{
		deliveryCount++;
		[delivered fulfill];
	}];

	[coalescer requestRefresh];
	[coalescer requestRefresh];
	[coalescer requestRefresh];

	[self waitForExpectations:@[ delivered ] timeout:1.0];
	XCTAssertEqual(deliveryCount, (NSUInteger)1);
}

- (void)testRequestDuringDeliveryProducesOneTrailingRefresh
{
	Class coalescerClass = NSClassFromString(@"PBRefreshCoalescer");
	XCTAssertNotNil(coalescerClass);
	if (!coalescerClass) return;
	XCTestExpectation *delivered = [self expectationWithDescription:@"Initial and trailing refresh delivered"];
	delivered.expectedFulfillmentCount = 2;
	__block NSUInteger deliveryCount = 0;
	__block id coalescer = nil;
	coalescer = [[coalescerClass alloc] initWithDeliveryHandler:^{
		deliveryCount++;
		if (deliveryCount == 1) {
			[coalescer requestRefresh];
			[coalescer requestRefresh];
		}
		[delivered fulfill];
	}];

	[coalescer requestRefresh];

	[self waitForExpectations:@[ delivered ] timeout:1.0];
	XCTAssertEqual(deliveryCount, (NSUInteger)2);
}

- (void)testCancellationDropsPendingRefresh
{
	Class coalescerClass = NSClassFromString(@"PBRefreshCoalescer");
	XCTAssertNotNil(coalescerClass);
	if (!coalescerClass) return;
	XCTestExpectation *delivered = [self expectationWithDescription:@"Cancelled refresh is not delivered"];
	delivered.inverted = YES;
	id coalescer = [[coalescerClass alloc] initWithDeliveryHandler:^{
		[delivered fulfill];
	}];

	[coalescer requestRefresh];
	[coalescer cancel];

	[self waitForExpectations:@[ delivered ] timeout:0.1];
}

@end

NS_ASSUME_NONNULL_END

@implementation RepositoryRefreshCoordinatorTests

- (void)testTrailingDebounceUnionsEventTypesDeduplicatesPathsAndDeliversOnMainThread
{
	XCTestExpectation *delivered = [self expectationWithDescription:@"Refresh batch delivered"];
	__block NSUInteger deliveryCount = 0;
	PBRepositoryRefreshCoordinator *coordinator =
		[[PBRepositoryRefreshCoordinator alloc] initWithDelay:0.05
											  deliveryHandler:^(NSUInteger eventType, NSArray<NSString *> *paths) {
												  deliveryCount += 1;
												  XCTAssertTrue(NSThread.isMainThread);
												  XCTAssertEqual(eventType, (NSUInteger)6);
												  XCTAssertEqualObjects(paths, (@[ @"/repo/.git/HEAD", @"/repo/shared", @"/repo/work.swift" ]));
												  [delivered fulfill];
											  }];

	[coordinator recordEventType:2 paths:@[ @"/repo/.git/HEAD", @"/repo/shared" ]];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[coordinator recordEventType:4 paths:@[ @"/repo/work.swift", @"/repo/shared" ]];
	});

	[self waitForExpectations:@[ delivered ] timeout:1.0];
	XCTAssertEqual(deliveryCount, (NSUInteger)1);
}

- (void)testConcurrentEventsAreCoalescedWithoutDroppingPaths
{
	XCTestExpectation *delivered = [self expectationWithDescription:@"concurrent batch delivered"];
	__block NSUInteger deliveredEventType = 0;
	__block NSArray<NSString *> *deliveredPaths = nil;
	PBRepositoryRefreshCoordinator *coordinator = [[PBRepositoryRefreshCoordinator alloc]
		  initWithDelay:0.1
		deliveryHandler:^(NSUInteger eventType, NSArray<NSString *> *paths) {
			deliveredEventType = eventType;
			deliveredPaths = paths;
			[delivered fulfill];
		}];

	dispatch_queue_t eventQueue = dispatch_queue_create(
		"org.gitx.tests.concurrentRepositoryEvents",
		DISPATCH_QUEUE_CONCURRENT);
	dispatch_group_t eventGroup = dispatch_group_create();
	for (NSUInteger index = 0; index < 64; index++) {
		dispatch_group_async(eventGroup, eventQueue, ^{
			NSUInteger eventType = (NSUInteger)1 << (index % 4);
			NSString *path = [NSString stringWithFormat:@"/repository/path-%lu", (unsigned long)index];
			[coordinator recordEventType:eventType paths:@[ path ]];
		});
	}
	XCTAssertEqual(dispatch_group_wait(eventGroup, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), (long)0);

	[self waitForExpectations:@[ delivered ] timeout:2.0];
	XCTAssertEqual(deliveredEventType, (NSUInteger)0xF);
	XCTAssertEqual(deliveredPaths.count, (NSUInteger)64);
	XCTAssertEqualObjects(deliveredPaths.firstObject, @"/repository/path-0");
	XCTAssertEqualObjects(deliveredPaths.lastObject, @"/repository/path-9");
}

- (void)testCommitRenderInputMetadataCanBeReadOnBackgroundRenderQueue
{
	PBCommitRenderInput *input = [[PBCommitRenderInput alloc] initWithSHA:@"abcdef0123456789"
																parentSHA:nil
																shortName:@"abcdef0"
																  subject:@"Render safely"
																   author:@"Ada"
															   authorDate:@"Today"];
	XCTestExpectation *readFinished = [self expectationWithDescription:@"render metadata read"];
	__block NSString *renderedTitle = nil;

	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		renderedTitle = [NSString stringWithFormat:@"%@ — %@", input.sha, input.title];
		[readFinished fulfill];
	});

	[self waitForExpectations:@[ readFinished ] timeout:2.0];
	XCTAssertEqualObjects(renderedTitle, @"abcdef0123456789 — abcdef0  Render safely\nAda — Today");
}

- (void)testCancellationDropsPendingBatch
{
	XCTestExpectation *delivery = [self expectationWithDescription:@"Cancelled batch is not delivered"];
	delivery.inverted = YES;
	PBRepositoryRefreshCoordinator *coordinator =
		[[PBRepositoryRefreshCoordinator alloc] initWithDelay:0.02
											  deliveryHandler:^(NSUInteger eventType, NSArray<NSString *> *paths) {
												  [delivery fulfill];
											  }];

	[coordinator recordEventType:4 paths:@[ @"/repo/work.swift" ]];
	[coordinator cancel];
	[self waitForExpectations:@[ delivery ] timeout:0.1];
}

- (void)testCancellationDropsBatchAwaitingMainQueueCallback
{
	XCTestExpectation *delivery = [self expectationWithDescription:@"Queued callback is not delivered"];
	delivery.inverted = YES;
	PBRepositoryRefreshCoordinator *coordinator =
		[[PBRepositoryRefreshCoordinator alloc] initWithDelay:0.01
											  deliveryHandler:^(NSUInteger eventType, NSArray<NSString *> *paths) {
												  [delivery fulfill];
											  }];
	dispatch_semaphore_t cancelled = dispatch_semaphore_create(0);

	[coordinator recordEventType:4 paths:@[ @"/repo/work.swift" ]];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
				   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
					   [coordinator cancel];
					   dispatch_semaphore_signal(cancelled);
				   });

	long waitResult = dispatch_semaphore_wait(cancelled, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
	XCTAssertEqual(waitResult, 0L);
	[self waitForExpectations:@[ delivery ] timeout:0.1];
}

- (void)testEventsRecordedDuringDeliveryProduceOneTrailingReplay
{
	XCTestExpectation *delivered = [self expectationWithDescription:@"Initial and replay batches delivered"];
	delivered.expectedFulfillmentCount = 2;
	__block NSUInteger deliveryCount = 0;
	__block PBRepositoryRefreshCoordinator *coordinator;
	coordinator =
		[[PBRepositoryRefreshCoordinator alloc] initWithDelay:0.01
											  deliveryHandler:^(NSUInteger eventType, NSArray<NSString *> *paths) {
												  deliveryCount += 1;
												  if (deliveryCount == 1) {
													  XCTAssertEqual(eventType, (NSUInteger)2);
													  [coordinator recordEventType:4 paths:@[ @"/repo/a" ]];
													  [coordinator recordEventType:8 paths:@[ @"/repo/a", @"/repo/b" ]];
												  } else {
													  XCTAssertEqual(eventType, (NSUInteger)12);
													  XCTAssertEqualObjects(paths, (@[ @"/repo/a", @"/repo/b" ]));
												  }
												  [delivered fulfill];
											  }];
	[coordinator recordEventType:2 paths:@[ @"/repo/.git/HEAD" ]];
	[self waitForExpectations:@[ delivered ] timeout:1.0];
	XCTAssertEqual(deliveryCount, (NSUInteger)2);
	coordinator = nil;
}

- (void)testEmptyEventTypeDoesNotScheduleDelivery
{
	XCTestExpectation *delivery = [self expectationWithDescription:@"Empty event is ignored"];
	delivery.inverted = YES;
	PBRepositoryRefreshCoordinator *coordinator =
		[[PBRepositoryRefreshCoordinator alloc] initWithDelay:0.01
											  deliveryHandler:^(NSUInteger eventType, NSArray<NSString *> *paths) {
												  [delivery fulfill];
											  }];

	[coordinator recordEventType:0 paths:@[ @"/repo/ignored" ]];
	[self waitForExpectations:@[ delivery ] timeout:0.1];
}

@end

@interface RepositoryRefreshPolicyTests : XCTestCase
@end

@implementation RepositoryRefreshPolicyTests

- (void)testRefreshOnFocusPolicyIsOptIn
{
	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	NSString *key = @"PBRefreshOnApplicationFocus";
	id previousValue = [defaults objectForKey:key];

	[defaults removeObjectForKey:key];
	XCTAssertFalse([PBRepositoryRefreshPolicy shouldRefreshAfterApplicationActivation]);
	XCTAssertTrue([PBRepositoryRefreshPolicy shouldRefreshStatCacheAfterApplicationActivation]);
	[defaults setBool:YES forKey:key];
	XCTAssertTrue([PBRepositoryRefreshPolicy shouldRefreshAfterApplicationActivation]);
	XCTAssertFalse([PBRepositoryRefreshPolicy shouldRefreshStatCacheAfterApplicationActivation]);
	[defaults setBool:NO forKey:key];
	XCTAssertFalse([PBRepositoryRefreshPolicy shouldRefreshAfterApplicationActivation]);
	XCTAssertTrue([PBRepositoryRefreshPolicy shouldRefreshStatCacheAfterApplicationActivation]);

	if (previousValue) {
		[defaults setObject:previousValue forKey:key];
	} else {
		[defaults removeObjectForKey:key];
	}
}

- (void)testFocusRefreshCoordinatorOnlyRefreshesForChangedSnapshots
{
	PBGitRepository *repository = [[PBGitRepository alloc] init];
	PBRepositoryFocusRefreshCoordinator *coordinator = [[PBRepositoryFocusRefreshCoordinator alloc]
		initWithRepository:repository
		 gitExecutablePath:@"/usr/bin/git"
			refreshHandler:^{
			}];
	NSArray<NSData *> *initialSnapshot = @[ [@"a" dataUsingEncoding:NSUTF8StringEncoding], [@"bc" dataUsingEncoding:NSUTF8StringEncoding] ];
	NSArray<NSData *> *changedAtComponentBoundary = @[ [@"ab" dataUsingEncoding:NSUTF8StringEncoding], [@"c" dataUsingEncoding:NSUTF8StringEncoding] ];

	XCTAssertFalse([coordinator shouldRefreshForSnapshotComponents:initialSnapshot]);
	XCTAssertFalse([coordinator shouldRefreshForSnapshotComponents:initialSnapshot]);
	XCTAssertTrue([coordinator shouldRefreshForSnapshotComponents:changedAtComponentBoundary]);
	XCTAssertFalse([coordinator shouldRefreshForSnapshotComponents:changedAtComponentBoundary]);

	[coordinator resetSnapshot];
	XCTAssertFalse([coordinator shouldRefreshForSnapshotComponents:initialSnapshot]);
}

@end
