#import "GitXTestTemporaryDirectory.h"
#import <XCTest/XCTest.h>
#import <ObjectiveGit/GTCommit.h>
#import <ObjectiveGit/GTEnumerator.h>
#import <ObjectiveGit/GTOID.h>
#import <ObjectiveGit/GTRepository.h>
#import "MAKVONotificationCenter.h"
#import "PBMacros.h"
#import "PBError.h"
#import "PBChangedFile.h"
#import "PBGraphCellInfo.h"
#import "PBGitBinary.h"
#import "PBGitCommit.h"
#import "PBGitDefaults.h"
#import "PBGitGrapher.h"
#import "PBGitHistoryList.h"
#import "PBGitHistoryGrapher.h"
#import "PBGitHistoryController.h"
#import "PBGitIndex.h"
#import "PBGitRef.h"
#import "PBGitRepository.h"
#import "PBGitRepository_PBGitBinarySupport.h"
#import "PBGitRevList.h"
#import "PBGitRevSpecifier.h"
#import "PBGitSidebarControllerCompatibility.h"
#import "PBGitStash.h"
#import "PBNativeContentView.h"
#import "PBSourceViewItem.h"
#import "PBUncommittedChanges.h"
#import "PBWorkingTree.h"
#import "PBTask.h"
#import "PBTerminalUtil.h"
#import "PBWebHistoryControllerCompatibility.h"
#import <objc/runtime.h>

// The production writer's state is authoritative before queued KVO deliveries.
__attribute__((objc_runtime_name("_TtC4GitX28IndexRepositoryCommandRunner")))
@interface IndexRepositoryCommandRunner : NSObject
@property (nonatomic, readonly) BOOL isWriterBusy;
- (instancetype)initWithRepository:(PBGitRepository *)repository;
@end

@interface PBTerminalUtil (GitXHookTests)
+ (NSString *_Nonnull)shellQuote:(NSString *_Nonnull)string;
@end

@interface PBNativeContentView (GitXCoreTests)
- (nullable NSString *)patchWithFileHeader:(NSArray<NSString *> *)fileHeader
								 hunkLines:(NSArray<NSString *> *)hunkLines
						   selectedIndexes:(NSIndexSet *)selectedIndexes
								   reverse:(BOOL)reverse;
- (NSString *)pathForDiffHeaderAtIndex:(NSUInteger)headerIndex lines:(NSArray<NSString *> *)lines;
@end

@interface PBGitHistoryList (GitXCoreTests) <PBGitHistoryGrapherDelegate>
- (NSSet<GTOID *> *)baseCommits;
- (void)setCurrentRevList:(PBGitRevList *)parser;
- (void)resetGraphing;
- (NSInvocationOperation *)operationForCommits:(NSArray *)commits;
- (void)finishGraphingForQueue:(nullable NSOperationQueue *)queue revisionList:(nullable PBGitRevList *)parser;
- (void)updateProjectHistoryForRev:(PBGitRevSpecifier *)revision;
@end

// Hold the real invocation after its publication and legacy delegate callback
// have reached the main queue. Releasing the semaphore is an observable test
// boundary, not a timing assumption about when NSOperation becomes finished.
@interface PBGitHistoryHeldGrapher : PBGitHistoryGrapher
@property (nonatomic, strong) XCTestExpectation *callbacksDelivered;
@property (nonatomic, strong) dispatch_semaphore_t releaseGraphing;
@property (nonatomic) BOOL holdsBeforePublication;
@end

@implementation PBGitHistoryHeldGrapher
- (void)graphCommits:(NSArray *)commits
{
	if (self.holdsBeforePublication) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[self.callbacksDelivered fulfill];
		});
		dispatch_semaphore_wait(self.releaseGraphing, DISPATCH_TIME_FOREVER);
		[super graphCommits:commits];
		return;
	}
	[super graphCommits:commits];
	dispatch_async(dispatch_get_main_queue(), ^{
		[self.callbacksDelivered fulfill];
	});
	dispatch_semaphore_wait(self.releaseGraphing, DISPATCH_TIME_FOREVER);
}
@end

// The fixture controls the parser completion boundary on the main thread.
// Real PBGitRevList generation, error, and cancellation behavior is covered by
// the integration tests; this isolates graph completion ordering/source reuse.
@interface PBGitHistoryControlledRevList : PBGitRevList
@property (nonatomic) BOOL testParsing;
@property (nonatomic, copy, nullable) dispatch_block_t testLoadCompletion;
- (void)completeTestLoad;
@end

@implementation PBGitHistoryControlledRevList
- (BOOL)isParsing
{
	return self.testParsing;
}
- (void)loadRevisionsWithCompletionBlock:(void (^)(void))completion
{
	self.testParsing = YES;
	self.testLoadCompletion = completion;
}
- (void)cancel
{
	[super cancel];
	self.testParsing = NO;
	self.testLoadCompletion = nil;
}
- (void)completeTestLoad
{
	self.testParsing = NO;
	dispatch_block_t completion = self.testLoadCompletion;
	self.testLoadCompletion = nil;
	if (completion) completion();
}
@end

// NSOperationQueue may retain already-finished operations briefly. Model that
// documented boundary without trying to win its removal race with real timing.
@interface PBGitHistoryQueueMembershipProbe : NSOperationQueue
@property (nonatomic, copy) NSArray<NSOperation *> *testOperations;
@end

@implementation PBGitHistoryQueueMembershipProbe
- (NSArray<NSOperation *> *)operations
{
	return self.testOperations;
}
@end

// Keep a newly created queue suspended until the test has attached a receipt
// to its actual production operation completion, eliminating a start race.
@interface PBGitHistoryPausedQueues : PBGitHistoryList
@end

@implementation PBGitHistoryPausedQueues
- (void)resetGraphing
{
	[super resetGraphing];
	NSOperationQueue *queue = [self valueForKey:@"graphQueue"];
	queue.suspended = YES;
}
@end

@interface PBGitBinary (GitXCoreTests)
+ (nullable NSString *)versionForPath:(nullable NSString *)path;
+ (nullable NSString *)extractGitVersion:(nullable NSString *)versionString;
+ (BOOL)acceptBinary:(nullable NSString *)path;
@end

static NSUInteger PBBinaryVersionProbeCount;
@interface PBBinaryVersionCacheProbe : PBGitBinary
@end
@implementation PBBinaryVersionCacheProbe
+ (void)initialize
{
}
+ (NSString *)versionForPath:(NSString *)path
{
	PBBinaryVersionProbeCount++;
	return @"2.50.1";
}
@end

@interface PBGitCommit (GitXCoreTests)
@property (nonatomic, readonly) NSString *dateString;
- (BOOL)isOnSameBranchAs:(nullable PBGitCommit *)otherCommit;
@end

@interface PBGitCommit (GitXCoreGraphTests)
- (void)setParents:(NSArray<GTOID *> *)parents;
@end

@interface PBCommitRecoveryRepository : PBGitRepository
@property (nonatomic, copy, nullable) NSString *recoveryPatchOutput;
@property (nonatomic) NSUInteger recoveryPatchInvocationCount;
@end

@implementation PBCommitRecoveryRepository
- (nullable NSString *)outputOfTaskWithArguments:(NSArray *)arguments error:(NSError **)error
{
	self.recoveryPatchInvocationCount++;
	if (!self.recoveryPatchOutput && error) {
		*error = [NSError errorWithDomain:@"GitXTests.PatchRecovery"
									 code:1
								 userInfo:@{NSLocalizedDescriptionKey : @"Expected patch failure"}];
	}
	return self.recoveryPatchOutput;
}
@end

@interface PBGitIndex (GitXCoreTests)
- (void)postCommitUpdate:(NSString *)update;
- (void)postCommitOutput:(NSString *)output;
@end

@interface PBGitRevList (GitXCoreTests)
- (nullable GTEnumerator *)enumeratorForRepository:(GTRepository *)repository error:(NSError **)error;
- (void)updateCommits:(NSArray<PBGitCommit *> *)revisions
			operation:(NSOperation *)operation
		   generation:(NSUInteger)generation;
- (BOOL)isLoadGenerationCurrent:(NSUInteger)generation;
- (void)setupEnumerator:(GTEnumerator *)enumerator forRevspec:(PBGitRevSpecifier *)rev;
@end

@interface PBGitRevListEnumeratorFailureStub : PBGitRevList
@end

@implementation PBGitRevListEnumeratorFailureStub

- (nullable GTEnumerator *)enumeratorForRepository:(GTRepository *)repository error:(NSError **)error
{
	if (error) {
		*error = [NSError errorWithDomain:@"GitXTests.RevisionList"
									 code:1
								 userInfo:@{NSLocalizedDescriptionKey : @"forced enumerator failure"}];
	}
	return nil;
}

@end

// Drive a mid-walk ObjectiveGit error deterministically, without racing a real
// fetch/gc against the revision list's asynchronous object lookup.
@interface GTRevisionEnumerationErrorStub : GTEnumerator
@property (nonatomic, copy) NSArray<GTOID *> *oidsBeforeError;
@property (nonatomic, strong) NSError *terminalError;
@property (nonatomic) NSUInteger deliveredOIDCount;
@property (nonatomic) NSUInteger reportedErrorCount;
@property (nonatomic) NSTimeInterval firstOIDDelay;
@property (nonatomic) BOOL rejectsReferences;
@property (nonatomic) NSUInteger rejectedReferenceCount;
@property (nonatomic, copy) dispatch_block_t didExhaust;
@end

@implementation GTRevisionEnumerationErrorStub

- (BOOL)pushReferenceName:(NSString *)referenceName error:(NSError **)error
{
	if (!self.rejectsReferences) return [super pushReferenceName:referenceName error:error];
	self.rejectedReferenceCount++;
	if (error) *error = [NSError errorWithDomain:@"GitXTests.RevisionEnumeration"
											code:1
										userInfo:@{NSLocalizedDescriptionKey : @"Reference disappeared before it was pushed"}];
	return NO;
}

- (nullable GTOID *)nextOIDWithSuccess:(BOOL *)success error:(NSError **)error
{
	// Exercise the production 200ms publication gate, rather than calling its
	// private publication method directly. This is a clock boundary test.
	if (self.deliveredOIDCount == 0 && self.firstOIDDelay > 0)
		[NSThread sleepForTimeInterval:self.firstOIDDelay];
	if (self.deliveredOIDCount < self.oidsBeforeError.count) {
		if (success) *success = YES;
		if (error) *error = nil;
		return self.oidsBeforeError[self.deliveredOIDCount++];
	}
	if (success) *success = NO;
	if (error) *error = self.terminalError;
	self.reportedErrorCount++;
	if (self.didExhaust) self.didExhaust();
	return nil;
}

@end

// Hold the first object read while the enumerator queues later commits, so
// cancellation exercises queued work without depending on thread timing.
@interface PBRevisionBlockingCache : NSCache
@property (nonatomic, strong) XCTestExpectation *entered;
@property (nonatomic, strong) dispatch_semaphore_t releaseRead;
@property (atomic) NSUInteger lookupCount;
@end

@implementation PBRevisionBlockingCache
- (id)objectForKey:(id)key
{
	self.lookupCount++;
	if (self.lookupCount == 1) {
		[self.entered fulfill];
		dispatch_semaphore_wait(self.releaseRead, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
	}
	return [super objectForKey:key];
}
@end

@interface PBGitRevListScriptedEnumeratorStub : PBGitRevList
@property (nonatomic, strong) GTEnumerator *scriptedEnumerator;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *publicationSizes;
@end

@implementation PBGitRevListScriptedEnumeratorStub

- (void)updateCommits:(NSArray<PBGitCommit *> *)revisions operation:(NSOperation *)operation generation:(NSUInteger)generation
{
	[self.publicationSizes addObject:@(revisions.count)];
	[super updateCommits:revisions operation:operation generation:generation];
}

- (nullable GTEnumerator *)enumeratorForRepository:(GTRepository *)repository error:(NSError **)error
{
	return self.scriptedEnumerator;
}

@end

@interface PBWebHistoryController (GitXCoreTests)
- (BOOL)isGenerationCurrent:(NSUInteger)generation;
- (NSUInteger)beginContentGeneration;
- (nullable NSString *)runGitArguments:(NSArray<NSString *> *)arguments
							generation:(NSUInteger)generation
								 error:(NSError **)error;
- (NSArray<PBGitCommit *> *)oldestFirst:(NSArray<PBGitCommit *> *)commits;
- (NSArray *)renderInputsForCommits:(NSArray<PBGitCommit *> *)commits;
- (NSDictionary<NSString *, id> *)imageSourceForRevisions:(NSArray<NSString *> *)revisions workingTree:(BOOL)workingTree;
- (NSArray<NSString *> *)diffArgumentsWithTail:(NSArray<NSString *> *)tail;
- (BOOL)inputsShareAncestryPath:(NSArray *)inputs generation:(NSUInteger)generation;
- (nullable NSArray<NSDictionary *> *)sequentialSectionsForInputs:(NSArray *)inputs
													 imageSources:(NSArray<NSDictionary<NSString *, id> *> *)imageSources
													   generation:(NSUInteger)generation;
- (nullable NSArray<NSDictionary *> *)combinedSectionsForInputs:(NSArray *)inputs
													imageSource:(NSDictionary<NSString *, id> *)imageSource
													 generation:(NSUInteger)generation;
- (void)changeContentTo:(NSArray<PBGitCommit *> *)commits;
- (NSArray<NSDictionary *> *)sections:(NSArray<NSDictionary *> *)sections applyingDiffLayout:(NSInteger)layout;
- (nullable NSData *)dataForGitObject:(NSString *)object imageSource:(NSDictionary<NSString *, id> *)imageSource;
- (nullable NSData *)nativeContentView:(PBNativeContentView *)view
					  imageDataForPath:(NSString *)path
							   section:(NSUInteger)sectionIndex
						   imageSource:(NSDictionary<NSString *, id> *)imageSource;
- (void)nativeContentView:(PBNativeContentView *)view selectCommit:(NSString *)sha;
- (void)presentationChanged:(NSSegmentedControl *)sender;
- (void)layoutChanged:(NSSegmentedControl *)sender;
@end

@interface PBWebHistoryTaskSpy : PBTask
@property (nonatomic) NSUInteger terminationCount;
@end

@implementation PBWebHistoryTaskSpy

- (void)terminate
{
	self.terminationCount++;
}

@end

@interface PBWebHistoryContentViewSpy : PBNativeContentView
@property (nonatomic) XCTestExpectation *installationExpectation;
@property (nonatomic) XCTestExpectation *messageExpectation;
@property (nonatomic) BOOL installedOnMainThread;
@property (nonatomic) BOOL messageShownOnMainThread;
@property (nonatomic) NSUInteger installationCount;
@property (nonatomic) NSUInteger pageUpCount;
@property (nonatomic) NSUInteger pageDownCount;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *installedSections;
@property (nonatomic, copy) NSString *lastMessage;
@end

@implementation PBWebHistoryContentViewSpy

- (void)showMessage:(NSString *)message
{
	self.lastMessage = message;
	self.messageShownOnMainThread = NSThread.isMainThread;
	[self.messageExpectation fulfill];
	self.messageExpectation = nil;
}

- (void)showDiffSections:(NSArray<NSDictionary<NSString *, id> *> *)sections
{
	self.installedOnMainThread = NSThread.isMainThread;
	self.installationCount++;
	self.installedSections = sections;
	[self.installationExpectation fulfill];
}

- (void)scrollPageUp
{
	self.pageUpCount++;
}

- (void)scrollPageDown
{
	self.pageDownCount++;
}

@end

@interface PBWebHistorySelectionControllerSpy : PBGitHistoryController
@property (nonatomic, copy) NSString *selectedSHA;
@end

@implementation PBWebHistorySelectionControllerSpy

- (void)selectCommit:(GTOID *)commit
{
	self.selectedSHA = commit.SHA;
}

@end

@interface PBWebHistoryControllerOrderingSpy : PBWebHistoryController
@property (nonatomic) XCTestExpectation *firstRenderStartedExpectation;
@property (nonatomic) dispatch_semaphore_t allowFirstRender;
@property (nonatomic) NSUInteger renderCount;
@property (nonatomic) NSMutableArray<NSNumber *> *renderedGenerations;
@end

@implementation PBWebHistoryControllerOrderingSpy

- (instancetype)init
{
	self = [super init];
	if (!self) return nil;
	_allowFirstRender = dispatch_semaphore_create(0);
	_renderedGenerations = [NSMutableArray array];
	return self;
}

- (nullable NSArray<NSDictionary *> *)sequentialSectionsForInputs:(NSArray *)inputs
													 imageSources:(NSArray<NSDictionary<NSString *, id> *> *)imageSources
													   generation:(NSUInteger)generation
{
	NSUInteger renderIndex = 0;
	@synchronized(self) {
		renderIndex = self.renderCount++;
		[self.renderedGenerations addObject:@(generation)];
	}
	if (renderIndex == 0) {
		[self.firstRenderStartedExpectation fulfill];
		dispatch_semaphore_wait(self.allowFirstRender, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
	}
	return @[ @{
		PBNativeSectionTitleKey : @"Characterized render",
		PBNativeSectionTextKey : [NSString stringWithFormat:@"generation-%lu", (unsigned long)generation],
		PBNativeSectionContextKey : @"readOnly",
		PBNativeSectionImageSourceKey : imageSources.firstObject ?: @{},
	} ];
}

@end

@interface PBWebHistoryControllerAncestrySpy : PBWebHistoryController
@property (nonatomic) BOOL sharesAncestryPath;
@end

@implementation PBWebHistoryControllerAncestrySpy

- (BOOL)inputsShareAncestryPath:(NSArray *)inputs generation:(NSUInteger)generation
{
	return self.sharesAncestryPath;
}

@end

@interface PBGitRepository (GitXCoreHookTests)
- (NSString *)pathForHook:(NSString *)name;
@end

@interface PBRepositoryWithoutConfiguration : PBGitRepository
@property (nonatomic) BOOL hidesGitRepository;
@property (nullable, nonatomic, copy) NSURL *retainedGitURL;
@end

@implementation PBRepositoryWithoutConfiguration

- (GTRepository *)gtRepo
{
	return self.hidesGitRepository ? nil : super.gtRepo;
}

- (NSURL *)gitURL
{
	return self.hidesGitRepository ? self.retainedGitURL : super.gitURL;
}

@end

@interface PBGitTree (GitXCoreTests)
- (BOOL)hasBinaryHeader:(nullable NSString *)contents;
- (BOOL)hasBinaryAttributes;
@end

@interface PBGitSidebarController (GitXCoreTests)
- (PBSourceViewItem *)addRevSpec:(PBGitRevSpecifier *)rev;
- (void)repositorySettingsDidChange:(NSNotification *)notification;
- (BOOL)outlineView:(NSOutlineView *)outlineView shouldEditTableColumn:(nullable NSTableColumn *)tableColumn item:(id)item;
- (BOOL)outlineView:(NSOutlineView *)outlineView shouldSelectItem:(id)item;
@end

@interface GitXTestRepository : NSObject

@property (nonatomic, copy, readonly) NSString *path;

- (nullable instancetype)initWithError:(NSError *_Nullable *_Nullable)error;
- (nullable NSString *)git:(NSArray<NSString *> *)arguments error:(NSError *_Nullable *_Nullable)error;
- (nullable NSString *)git:(NSArray<NSString *> *)arguments
			   environment:(NSDictionary<NSString *, NSString *> *)environment
					 error:(NSError *_Nullable *_Nullable)error;
- (BOOL)writeText:(NSString *)text
		   toPath:(NSString *)relativePath
			error:(NSError *_Nullable *_Nullable)error;
- (BOOL)commitAllWithMessage:(NSString *)message error:(NSError *_Nullable *_Nullable)error;
- (BOOL)commitAllWithMessage:(NSString *)message
						date:(NSString *)date
					   error:(NSError *_Nullable *_Nullable)error;

@end

@implementation GitXTestRepository

- (nullable instancetype)initWithError:(NSError *_Nullable *_Nullable)error
{
	self = [super init];
	if (!self) return nil;

	_path = [GitXTestTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"GitXTests-%@", NSUUID.UUID.UUIDString]];
	if (![[NSFileManager defaultManager] createDirectoryAtPath:_path withIntermediateDirectories:YES attributes:nil error:error])
		return nil;

	if (![self git:@[ @"init", @"--quiet", @"--initial-branch=main" ] error:error] ||
		![self git:@[ @"config", @"user.name", @"GitX Test" ] error:error] ||
		![self git:@[ @"config", @"user.email", @"gitx-tests@example.invalid" ] error:error])
		return nil;

	return self;
}

- (void)dealloc
{
	[[NSFileManager defaultManager] removeItemAtPath:self.path error:nil];
}

- (nullable NSString *)git:(NSArray<NSString *> *)arguments error:(NSError *_Nullable *_Nullable)error
{
	return [PBTask outputForCommand:PBGitBinary.path arguments:arguments inDirectory:self.path error:error];
}

- (nullable NSString *)git:(NSArray<NSString *> *)arguments
			   environment:(NSDictionary<NSString *, NSString *> *)environment
					 error:(NSError *_Nullable *_Nullable)error
{
	PBTask *task = [PBTask taskWithLaunchPath:PBGitBinary.path arguments:arguments inDirectory:self.path];
	task.additionalEnvironment = environment;
	if (![task launchTask:error]) return nil;
	return task.standardOutputString;
}

- (BOOL)writeText:(NSString *)text
		   toPath:(NSString *)relativePath
			error:(NSError *_Nullable *_Nullable)error
{
	NSString *absolutePath = [self.path stringByAppendingPathComponent:relativePath];
	NSString *parent = absolutePath.stringByDeletingLastPathComponent;
	if (![[NSFileManager defaultManager] createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:error])
		return NO;
	return [text writeToFile:absolutePath atomically:YES encoding:NSUTF8StringEncoding error:error];
}

- (BOOL)commitAllWithMessage:(NSString *)message error:(NSError *_Nullable *_Nullable)error
{
	return [self git:@[ @"add", @"--all" ] error:error] != nil &&
		[self git:@[ @"commit", @"--quiet", @"-m", message ]
			error:error] != nil;
}

- (BOOL)commitAllWithMessage:(NSString *)message
						date:(NSString *)date
					   error:(NSError *_Nullable *_Nullable)error
{
	NSDictionary<NSString *, NSString *> *environment = @{
		@"GIT_AUTHOR_DATE" : date,
		@"GIT_COMMITTER_DATE" : date,
	};
	return [self git:@[ @"add", @"--all" ] error:error] != nil &&
		[self git:@[ @"commit", @"--quiet", @"-m", message ]
			environment:environment
				  error:error] != nil;
}

@end

@interface GitXRepositoryTestCase : XCTestCase

@property (nonatomic, strong) GitXTestRepository *fixture;
@property (nonatomic, strong) PBGitRepository *repository;

- (void)refreshIndexAfterPerforming:(dispatch_block_t)operation;
- (void)waitForHistoryUpdate;
- (nullable PBChangedFile *)changedFileAtPath:(NSString *)path;
- (nullable PBGitTree *)treeAtPath:(NSString *)path inRoot:(PBGitTree *)root;

@end


@implementation GitXRepositoryTestCase

- (void)setUp
{
	[super setUp];
	NSError *error = nil;
	self.fixture = [[GitXTestRepository alloc] initWithError:&error];
	XCTAssertNotNil(self.fixture, @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"first line\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"initial commit" error:&error], @"%@", error);
	self.repository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);
}

- (void)tearDown
{
	// Successful repository mutations schedule asynchronous revision parsing.
	// Keep the temporary repository alive until that work is fully published so
	// a following test cannot inherit an ObjectiveGit operation with a nil repo.
	if (self.repository != nil) {
		[self waitForHistoryUpdate];
		[self.repository.revisionList cleanup];
		// Failed mutations also schedule stat-cache reconciliation. Do not delete
		// the fixture while its Git writer or publication is still in flight.
		PBGitIndex *index = self.repository.index;
		[index cancelCommitSubmission];
		IndexRepositoryCommandRunner *runner = [[IndexRepositoryCommandRunner alloc] initWithRepository:self.repository];
		if (index.mutationReconciliationPending || index.submissionActive || runner.isWriterBusy) {
			NSPredicate *idle = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
				return !index.mutationReconciliationPending && !index.submissionActive && !runner.isWriterBusy;
			}];
			XCTNSPredicateExpectation *expectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:idle object:index];
			[self waitForExpectations:@[ expectation ] timeout:10.0];
		}
		[index close];
	}
	self.repository = nil;
	self.fixture = nil;
	[super tearDown];
}

- (void)refreshIndexAfterPerforming:(dispatch_block_t)operation
{
	XCTestExpectation *expectation = [self expectationWithDescription:@"index refresh finished"];
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexFinishedIndexRefresh
					object:self.repository.index
					 queue:NSOperationQueue.mainQueue
				usingBlock:^(__unused NSNotification *notification) {
					[expectation fulfill];
				}];
	operation();
	[self waitForExpectations:@[ expectation ] timeout:10.0];
	[[NSNotificationCenter defaultCenter] removeObserver:token];
	PBGitIndex *index = self.repository.index;
	IndexRepositoryCommandRunner *runner = [[IndexRepositoryCommandRunner alloc] initWithRepository:self.repository];
	if (index.mutationReconciliationPending || runner.isWriterBusy) {
		NSPredicate *idle = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
			return !index.mutationReconciliationPending && !runner.isWriterBusy;
		}];
		XCTNSPredicateExpectation *quiescent = [[XCTNSPredicateExpectation alloc] initWithPredicate:idle object:index];
		[self waitForExpectations:@[ quiescent ] timeout:10.0];
	}
}

- (void)waitForHistoryUpdate
{
	PBGitHistoryList *history = self.repository.revisionList;
	if (!history.isUpdating) return;
	NSPredicate *finished = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		return !history.isUpdating;
	}];
	XCTNSPredicateExpectation *expectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:finished object:history];
	[self waitForExpectations:@[ expectation ] timeout:10.0];
}

- (nullable PBChangedFile *)changedFileAtPath:(NSString *)path
{
	for (PBChangedFile *file in self.repository.index.indexChanges) {
		if ([file.path isEqualToString:path])
			return file;
	}
	return nil;
}

- (nullable PBGitTree *)treeAtPath:(NSString *)path inRoot:(PBGitTree *)root
{
	NSMutableArray<PBGitTree *> *pending = [root.children mutableCopy];
	while (pending.count) {
		PBGitTree *candidate = pending.firstObject;
		[pending removeObjectAtIndex:0];
		if ([candidate.fullPath isEqualToString:path]) return candidate;
		[pending addObjectsFromArray:candidate.children];
	}
	return nil;
}

@end


@interface GitXRefAndRevisionTests : XCTestCase
@end

@implementation GitXRefAndRevisionTests

- (void)setUp
{
	[super setUp];
	XCTestExpectation *ready = [self expectationWithDescription:@"Validated shared Git before facade tests"];
	[PBGitBinary whenAvailable:^(NSString *path, NSError *error) {
		XCTAssertNotNil(path);
		XCTAssertNil(error);
		[ready fulfill];
	}];
	[self waitForExpectations:@[ ready ] timeout:10];
}

- (void)testGitVersionGetterUsesTheValidatedCacheWithoutLaunchingAnotherProbe
{
	(void)PBGitBinary.path;
	PBBinaryVersionProbeCount = 0;
	XCTAssertNotNil(PBBinaryVersionCacheProbe.version);
	XCTAssertEqual(PBBinaryVersionProbeCount, 0U);
}

- (void)testGitBinaryRejectsOldMalformedAndFailingExecutablesWithoutReplacingAcceptedPath
{
	NSString *originalPath = PBGitBinary.path;
	NSURL *directory = [NSURL fileURLWithPath:[GitXTestTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
	XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL]);
	@try {
		for (NSString *output in @[ @"git version 1.5.9", @"not a git version", @"git version 1.6.0", @"git version 2.50.1" ]) {
			NSURL *executable = [directory URLByAppendingPathComponent:@"git"];
			NSString *script = [NSString stringWithFormat:@"#!/bin/sh\nprintf '%%s\\n' '%@'\n", output];
			XCTAssertTrue([script writeToURL:executable atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
			XCTAssertTrue([NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions : @0755} ofItemAtPath:executable.path error:NULL]);
			BOOL expected = [output hasPrefix:@"git version 1.6"] || [output hasPrefix:@"git version 2."];
			XCTAssertEqual([PBGitBinary acceptBinary:executable.path], expected);
			if (!expected) XCTAssertEqualObjects(PBGitBinary.path, originalPath);
		}
		NSURL *nonexecutable = [directory URLByAppendingPathComponent:@"not-executable"];
		XCTAssertTrue([@"not executable" writeToURL:nonexecutable atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
		XCTAssertNil([PBGitBinary versionForPath:nonexecutable.path]);
	} @finally {
		BOOL restored = [PBGitBinary acceptBinary:originalPath];
		XCTAssertTrue(restored);
		XCTAssertEqualObjects(PBGitBinary.path, originalPath);
		if (restored) [NSFileManager.defaultManager removeItemAtURL:directory error:NULL];
	}
}

- (void)testGitBinaryDiscoveryPreservesLegitimateSpacesInExecutablePaths
{
	NSString *originalPath = PBGitBinary.path;
	NSURL *directory = [NSURL fileURLWithPath:[GitXTestTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
	XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL]);
	@try {
		for (NSString *name in @[ @"git ", @" git", @"git with spaces " ]) {
			NSURL *executable = [directory URLByAppendingPathComponent:name];
			XCTAssertTrue([@"#!/bin/sh\nprintf 'git version 2.50.1\\n'\n" writeToURL:executable atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
			XCTAssertTrue([NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions : @0755} ofItemAtPath:executable.path error:NULL]);
			XCTAssertTrue([PBGitBinary acceptBinary:executable.path]);
			XCTAssertEqualObjects(PBGitBinary.path, executable.path);
			XCTAssertTrue([PBGitBinary acceptBinary:[executable.path stringByAppendingString:@"\r\n"]]);
			XCTAssertEqualObjects(PBGitBinary.path, executable.path);
		}
	} @finally {
		BOOL restored = [PBGitBinary acceptBinary:originalPath];
		XCTAssertTrue(restored);
		XCTAssertEqualObjects(PBGitBinary.path, originalPath);
		if (restored) [NSFileManager.defaultManager removeItemAtURL:directory error:NULL];
	}
}

- (void)testGitBinaryDiscoveryCompatibilitySurface
{
	XCTAssertNil([PBGitBinary versionForPath:nil]);
	XCTAssertNil([PBGitBinary versionForPath:@"/path/that/does/not/exist"]);
	XCTAssertNil([PBGitBinary extractGitVersion:nil]);
	XCTAssertNil([PBGitBinary extractGitVersion:@"not a git version"]);
	XCTAssertEqualObjects([PBGitBinary extractGitVersion:@"git version 2.51.0 (Apple Git-155)"], @"2.51.0");

	XCTAssertFalse([PBGitBinary acceptBinary:nil]);
	XCTAssertFalse([PBGitBinary acceptBinary:@" \n"]);
	XCTAssertFalse([PBGitBinary acceptBinary:@"/path/that/does/not/exist"]);
	NSString *configuredPath = PBGitBinary.path;
	XCTAssertTrue([PBGitBinary acceptBinary:[configuredPath stringByAppendingString:@"\n"]]);
	XCTAssertEqualObjects(PBGitBinary.path, configuredPath);
	XCTAssertNotNil(PBGitBinary.version);

	NSArray<NSString *> *locations = PBGitBinary.searchLocations;
	XCTAssertTrue([locations containsObject:@"/usr/bin/git"]);
	XCTAssertTrue([PBGitBinary.notFoundError containsString:@"/usr/bin/git"]);
}

- (void)testRefClassificationAndNames
{
	PBGitRef *branch = [PBGitRef refFromString:@"refs/heads/feature/nested"];
	XCTAssertTrue(branch.isBranch);
	XCTAssertEqualObjects(branch.branchName, @"feature/nested");
	XCTAssertEqualObjects(branch.shortName, @"feature/nested");
	XCTAssertEqualObjects(branch.refishType, kGitXBranchType);

	PBGitRef *tag = [PBGitRef refFromString:@"refs/tags/v1.2.3"];
	XCTAssertTrue(tag.isTag);
	XCTAssertEqualObjects(tag.tagName, @"v1.2.3");
	XCTAssertEqualObjects(tag.refishType, kGitXTagType);

	PBGitRef *remoteBranch = [PBGitRef refFromString:@"refs/remotes/origin/team/topic"];
	XCTAssertTrue(remoteBranch.isRemote);
	XCTAssertTrue(remoteBranch.isRemoteBranch);
	XCTAssertEqualObjects(remoteBranch.remoteName, @"origin");
	XCTAssertEqualObjects(remoteBranch.remoteBranchName, @"team/topic");
	XCTAssertEqualObjects(remoteBranch.remoteRef.ref, @"refs/remotes/origin");
	XCTAssertEqualObjects(remoteBranch.refishType, kGitXRemoteBranchType);

	PBGitRef *stash = [PBGitRef refFromString:@"refs/stash@{2}"];
	XCTAssertTrue(stash.isStash);
	XCTAssertEqualObjects(stash.shortName, @"stash@{2}");
	XCTAssertEqualObjects(stash.refishType, kGitXStashType);
}

- (void)testRefEqualityUsesFullReference
{
	PBGitRef *first = [PBGitRef refFromString:@"refs/heads/main"];
	PBGitRef *same = [PBGitRef refFromString:@"refs/heads/main"];
	PBGitRef *tag = [PBGitRef refFromString:@"refs/tags/main"];
	XCTAssertTrue([first isEqualToRef:same]);
	XCTAssertFalse([first isEqualToRef:tag]);
}

- (void)testRevisionSpecifierDistinguishesSimpleAndComplexRevisions
{
	PBGitRevSpecifier *simple = [[PBGitRevSpecifier alloc] initWithParameters:@[ @"refs/heads/main" ]];
	XCTAssertTrue(simple.isSimpleRef);
	XCTAssertEqualObjects(simple.simpleRef, @"refs/heads/main");
	XCTAssertEqualObjects(simple.ref.ref, @"refs/heads/main");
	XCTAssertFalse(simple.hasPathLimiter);

	NSArray<NSString *> *complexValues = @[ @"HEAD~2", @"main..topic", @"branch@{upstream}", @"-invalid", @"name with space" ];
	for (NSString *value in complexValues) {
		PBGitRevSpecifier *complex = [[PBGitRevSpecifier alloc] initWithParameters:@[ value ]];
		XCTAssertFalse(complex.isSimpleRef, @"%@ should be complex", value);
		XCTAssertNil(complex.simpleRef);
	}

	PBGitRevSpecifier *pathLimited = [[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD", @"--", @"Sources" ]];
	XCTAssertTrue(pathLimited.hasPathLimiter);
	XCTAssertEqualObjects(pathLimited.title, @"“Sources”");
}

- (void)testRevisionSpecifierCopyAndWellKnownFilters
{
	PBGitRevSpecifier *source = [[PBGitRevSpecifier alloc] initWithParameters:@[ @"main", @"--", @"file.txt" ] description:@"selection"];
	source.workingDirectory = [NSURL fileURLWithPath:@"/tmp"];
	PBGitRevSpecifier *copy = [source copy];
	XCTAssertNotEqual(source, copy);
	XCTAssertEqualObjects(source.parameters, copy.parameters);
	XCTAssertEqualObjects(source.description, copy.description);
	XCTAssertEqualObjects(source.workingDirectory, copy.workingDirectory);
	XCTAssertTrue(PBGitRevSpecifier.allBranchesRevSpec.isAllBranchesRev);
	XCTAssertTrue(PBGitRevSpecifier.localBranchesRevSpec.isLocalBranchesRev);
}

- (void)testSourceViewHierarchySortsFindsAndPrunesChildren
{
	PBSourceViewItem *root = [PBSourceViewItem groupItemWithTitle:@"Root"];
	PBSourceViewItem *folder = [PBSourceViewItem itemWithTitle:@"Folder"];
	PBSourceViewItem *bravo = [PBSourceViewItem itemWithTitle:@"Bravo"];
	PBSourceViewItem *alpha = [PBSourceViewItem itemWithTitle:@"Alpha"];
	PBGitRevSpecifier *revision = [[PBGitRevSpecifier alloc] initWithParameters:@[ @"refs/heads/topic" ]];
	PBSourceViewItem *revisionItem = [PBSourceViewItem itemWithRevSpec:revision];
	PBGitRevSpecifier *otherRevision = [[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD~1" ]];
	PBSourceViewItem *otherRevisionItem = [PBSourceViewItem itemWithRevSpec:otherRevision];
	XCTAssertEqualObjects(otherRevisionItem.revSpecifier, otherRevision);

	[root addChild:folder];
	[folder addChild:bravo];
	[folder addChild:alpha];
	[folder addChild:revisionItem];

	XCTAssertEqualObjects([folder.sortedChildren valueForKey:@"title"], (@[ @"Alpha", @"Bravo", @"topic" ]));
	XCTAssertTrue([[folder description] containsString:@"Folder"]);
	XCTAssertEqualObjects([alpha valueForKey:@"stringValue"], @"Alpha");
	XCTAssertEqual([root findRev:revision], revisionItem);

	NSUInteger childCount = folder.sortedChildren.count;
	[folder removeChild:nil];
	XCTAssertEqual(folder.sortedChildren.count, childCount, @"Removing a nil child should be a no-op");

	[folder removeChild:alpha];
	[folder removeChild:bravo];
	[folder removeChild:revisionItem];
	XCTAssertEqual(root.sortedChildren.count, (NSUInteger)0, @"An empty non-group folder should prune itself");
}

- (void)testErrorAndLoggingCompatibilityHelpers
{
	NSError *underlying = [NSError errorWithDomain:@"GitXTests" code:7 userInfo:nil];
	NSDictionary *customInfo = @{@"custom" : @"value"};
	XCTAssertNotNil([NSError pb_errorWithDescription:@"description" failureReason:@"reason"]);
	XCTAssertEqualObjects([NSError pb_errorWithDescription:@"description" failureReason:@"reason" userInfo:customInfo].userInfo[@"custom"], @"value");
	XCTAssertEqualObjects([NSError pb_errorWithDescription:@"description" failureReason:@"reason" underlyingError:underlying].userInfo[NSUnderlyingErrorKey], underlying);
	XCTAssertEqualObjects([NSError pb_errorWithDescription:@"description" failureReason:@"reason" underlyingError:underlying userInfo:customInfo].domain, PBGitXErrorDomain);

	NSError *error = nil;
	XCTAssertFalse(PBReturnError(&error, @"description", @"reason", underlying));
	XCTAssertNotNil(error);
	XCTAssertFalse(PBReturnError(NULL, @"description", @"reason", underlying));
	error = nil;
	XCTAssertFalse(PBReturnErrorWithUserInfo(&error, @"description", @"reason", customInfo));
	XCTAssertNotNil(error);
	XCTAssertFalse(PBReturnErrorWithUserInfo(NULL, @"description", @"reason", customInfo));
	error = nil;
	XCTAssertFalse(PBReturnErrorWithBuilder(&error, ^{
		return underlying;
	}));
	XCTAssertEqualObjects(error, underlying);
	XCTAssertFalse(PBReturnErrorWithBuilder(NULL, ^{
		return underlying;
	}));

	PBLogFunctionImpl(__FUNCTION__, nil);
	PBLogFunctionImpl(__FUNCTION__, @"formatted %@", @"message");
	PBLogErrorImpl(__FUNCTION__, nil);
	PBLogErrorImpl(__FUNCTION__, underlying);
}

@end


@interface GitXRepositoryIntegrationTests : GitXRepositoryTestCase
@end


@implementation GitXRepositoryIntegrationTests

- (void)testPlainChangedFileIdentityIsNonnull
{
	PBChangedFile *file = [PBChangedFile new];
	XCTAssertNotNil(file.path);
	XCTAssertNotNil(file.rawPath);
	XCTAssertEqual(file.path.length, 0U);
	XCTAssertEqual(file.rawPath.length, 0U);
	XCTAssertNil(file.safePath);
}

- (void)testCommitIdentityReferencesAndSVNMetadataCompatibility
{
	[self.repository readCurrentBranch];
	[self waitForHistoryUpdate];
	PBGitCommit *commit = self.repository.headCommit;
	PBGitCommit *anotherWrapper = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:commit.gtCommit];
	XCTAssertTrue([commit isEqual:commit]);
	XCTAssertFalse([commit isEqual:anotherWrapper]);
	XCTAssertTrue([commit isOnSameBranchAs:commit]);
	XCTAssertTrue(commit.isOnHeadBranch);
	XCTAssertEqualObjects(commit.authorDate, commit.committerDate);
	XCTAssertEqualObjects(commit.subject, @"initial commit");
	XCTAssertEqualObjects(commit.shortName, commit.gtCommit.shortSHA);
	XCTAssertEqualObjects(commit.refishName, commit.SHA);
	XCTAssertEqualObjects(commit.refishType, kGitXCommitType);
	XCTAssertNil(commit.SVNRevision);

	PBGitRef *ref = [PBGitRef refFromString:@"refs/heads/recovery-characterization"];
	commit.refs = [NSMutableArray array];
	XCTAssertFalse([commit hasRef:ref]);
	[commit removeRef:ref];
	[commit addRef:ref];
	XCTAssertTrue([commit hasRef:[PBGitRef refFromString:@"refs/heads/recovery-characterization"]]);
	XCTAssertFalse([commit hasRef:[PBGitRef refFromString:@"refs/heads/other"]]);
	[commit removeRef:ref];
	XCTAssertFalse([commit hasRef:ref]);
	[self.repository.refs removeObjectForKey:commit.OID];
	[commit removeRef:ref];
	XCTAssertFalse([commit hasRef:ref]);
	[commit addRef:ref];
	XCTAssertTrue([commit hasRef:ref]);

	NSError *error = nil;
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"svn-remote.svn.url", @"https://example.invalid/svn" ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"metadata\n" toPath:@"svn-metadata.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"metadata\n\ngit-svn-id: https://example.invalid/svn@123 abc\ngit-svn-id: https://example.invalid/svn@456 def" error:&error], @"%@", error);
	PBGitRepository *svnRepository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(svnRepository, @"%@", error);
	GTReference *svnHead = [svnRepository.gtRepo headReferenceWithError:&error];
	GTCommit *svnTarget = (GTCommit *)[svnHead resolvedTarget];
	XCTAssertNotNil(svnTarget, @"%@", error);
	PBGitCommit *svnCommit = [[PBGitCommit alloc] initWithRepository:svnRepository andCommit:svnTarget];
	XCTAssertEqualObjects(svnCommit.SVNRevision, @"456");
}

- (NSArray<PBGitCommit *> *)loadCommitsForRevision:(PBGitRevSpecifier *)revision
{
	PBGitRevList *revisionList = [[PBGitRevList alloc] initWithRepository:self.repository rev:revision shouldGraph:NO];
	XCTestExpectation *completion = [self expectationWithDescription:[NSString stringWithFormat:@"loaded %@", revision.description]];
	[revisionList loadRevisionsWithCompletionBlock:^{
		[completion fulfill];
	}];
	[self waitForExpectations:@[ completion ] timeout:10.0];
	XCTAssertFalse(revisionList.isParsing);
	NSArray<PBGitCommit *> *commits = [revisionList.commits copy] ?: @[];
	[revisionList cancel];
	return commits;
}

- (void)testRevisionLoadGenerationSuppressesSupersededAndCancelledCompletions
{
	PBGitRevList *revisionList = [[PBGitRevList alloc] initWithRepository:self.repository
																	  rev:[PBGitRevSpecifier allBranchesRevSpec]
															  shouldGraph:NO];
	NSOperationQueue *operationQueue = [revisionList valueForKey:@"operationQueue"];
	operationQueue.suspended = YES;
	XCTestExpectation *superseded = [self expectationWithDescription:@"superseded generation ignored"];
	superseded.inverted = YES;
	XCTestExpectation *latest = [self expectationWithDescription:@"latest generation completed"];
	[revisionList loadRevisionsWithCompletionBlock:^{
		[superseded fulfill];
	}];
	XCTAssertTrue(revisionList.isParsing);
	[revisionList loadRevisionsWithCompletionBlock:^{
		[latest fulfill];
	}];
	operationQueue.suspended = NO;
	[self waitForExpectations:@[ latest, superseded ] timeout:2.0];

	operationQueue.suspended = YES;
	XCTestExpectation *cancelled = [self expectationWithDescription:@"cancelled generation ignored"];
	cancelled.inverted = YES;
	[revisionList loadRevisionsWithCompletionBlock:^{
		[cancelled fulfill];
	}];
	[revisionList cancel];
	operationQueue.suspended = NO;
	[self waitForExpectations:@[ cancelled ] timeout:0.2];
}

- (void)testCancelledRevisionLoadDoesNotPublishOrComplete
{
	PBGitRevList *revisionList = [[PBGitRevList alloc] initWithRepository:self.repository
																	  rev:[PBGitRevSpecifier allBranchesRevSpec]
															  shouldGraph:NO];
	NSOperationQueue *operationQueue = [revisionList valueForKey:@"operationQueue"];
	operationQueue.suspended = YES;
	XCTestExpectation *completion = [self expectationWithDescription:@"cancelled load completion is suppressed"];
	completion.inverted = YES;

	[revisionList loadRevisionsWithCompletionBlock:^{
		[completion fulfill];
	}];
	XCTAssertTrue(revisionList.isParsing);
	[revisionList cancel];

	operationQueue.suspended = NO;
	[operationQueue waitUntilAllOperationsAreFinished];
	[self waitForExpectations:@[ completion ] timeout:0.2];

	XCTAssertNil(revisionList.commits);
	XCTAssertFalse(revisionList.isParsing);
}

- (void)testReleasedRevisionListDrainsPendingLoadSafely
{
	__weak PBGitRevList *weakRevisionList = nil;
	NSOperationQueue *operationQueue = nil;
	XCTestExpectation *completion = [self expectationWithDescription:@"released revision list does not complete"];
	completion.inverted = YES;

	@autoreleasepool {
		PBGitRevList *revisionList = [[PBGitRevList alloc] initWithRepository:self.repository
																		  rev:[PBGitRevSpecifier allBranchesRevSpec]
																  shouldGraph:NO];
		weakRevisionList = revisionList;
		operationQueue = [revisionList valueForKey:@"operationQueue"];
		operationQueue.suspended = YES;
		[revisionList loadRevisionsWithCompletionBlock:^{
			[completion fulfill];
		}];
		XCTAssertTrue(revisionList.isParsing);
		revisionList = nil;
	}

	XCTAssertNil(weakRevisionList);
	operationQueue.suspended = NO;
	[operationQueue waitUntilAllOperationsAreFinished];
	[self waitForExpectations:@[ completion ] timeout:0.2];
}

- (void)testCancellationDuringACommitReadSkipsQueuedObjectsAndPublication
{
	NSError *error = nil;
	GTCommit *head = (GTCommit *)[[self.repository.gtRepo headReferenceWithError:&error] resolvedTarget];
	XCTAssertNotNil(head, @"%@", error);
	PBGitCommit *cached = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:head];
	GTRevisionEnumerationErrorStub *enumerator = [[GTRevisionEnumerationErrorStub alloc] initWithRepository:self.repository.gtRepo error:&error];
	enumerator.oidsBeforeError = @[ head.OID, head.OID, head.OID ];
	XCTestExpectation *enumerated = [self expectationWithDescription:@"All object reads are queued"];
	enumerator.didExhaust = ^{
		[enumerated fulfill];
	};
	PBRevisionBlockingCache *cache = [[PBRevisionBlockingCache alloc] init];
	cache.entered = [self expectationWithDescription:@"First object read is held"];
	cache.releaseRead = dispatch_semaphore_create(0);
	[cache setObject:cached forKey:head.OID];
	PBGitRevListScriptedEnumeratorStub *list = [[PBGitRevListScriptedEnumeratorStub alloc]
		initWithRepository:self.repository
					   rev:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD" ]]
			   shouldGraph:NO];
	list.scriptedEnumerator = enumerator;
	[list setValue:cache forKey:@"commitCache"];
	XCTestExpectation *completion = [self expectationWithDescription:@"Cancelled history cannot publish completion"];
	completion.inverted = YES;
	[list loadRevisionsWithCompletionBlock:^{
		[completion fulfill];
	}];
	[self waitForExpectations:@[ cache.entered, enumerated ] timeout:3];
	[list cancel];
	dispatch_semaphore_signal(cache.releaseRead);
	NSOperationQueue *queue = [list valueForKey:@"operationQueue"];
	[queue waitUntilAllOperationsAreFinished];
	[self waitForExpectations:@[ completion ] timeout:0.2];
	XCTAssertEqual(cache.lookupCount, (NSUInteger)1, @"Queued commits must not be read after cancellation");
	XCTAssertNil(list.commits);
	XCTAssertFalse(list.isParsing);
}

- (void)testRevisionLoadCompletesEmptyWhenRepositoryIsUnavailable
{
	PBGitRevList *revisionList = [[PBGitRevList alloc] initWithRepository:nil
																	  rev:[PBGitRevSpecifier allBranchesRevSpec]
															  shouldGraph:NO];
	XCTestExpectation *completion = [self expectationWithDescription:@"missing repository completes empty"];
	[revisionList loadRevisionsWithCompletionBlock:^{
		[completion fulfill];
	}];

	[self waitForExpectations:@[ completion ] timeout:2.0];
	XCTAssertEqual(revisionList.commits.count, 0);
}

- (void)testRevisionLoadCompletesEmptyWhenEnumeratorCreationFails
{
	PBGitRevList *revisionList = [[PBGitRevListEnumeratorFailureStub alloc] initWithRepository:self.repository
																						   rev:[PBGitRevSpecifier allBranchesRevSpec]
																				   shouldGraph:NO];
	XCTestExpectation *completion = [self expectationWithDescription:@"enumerator failure completes empty"];
	[revisionList loadRevisionsWithCompletionBlock:^{
		[completion fulfill];
	}];

	[self waitForExpectations:@[ completion ] timeout:2.0];
	XCTAssertEqual(revisionList.commits.count, 0);
}

- (void)testRevisionEnumerationErrorPublishesValidPrefixAndCompletesBeforeNormalRetry
{
	NSError *error = nil;
	GTReference *head = [self.repository.gtRepo headReferenceWithError:&error];
	GTCommit *headCommit = (GTCommit *)[head resolvedTarget];
	XCTAssertNotNil(headCommit, @"%@", error);
	PBGitCommit *previousCommit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:headCommit];
	PBGitRevListScriptedEnumeratorStub *revisionList = [[PBGitRevListScriptedEnumeratorStub alloc]
		initWithRepository:self.repository
					   rev:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD" ]]
			   shouldGraph:NO];

	for (NSArray<GTOID *> *validPrefix in @[ @[], @[ headCommit.OID ] ]) {
		GTRevisionEnumerationErrorStub *enumerator = [[GTRevisionEnumerationErrorStub alloc]
			initWithRepository:self.repository.gtRepo
						 error:&error];
		XCTAssertNotNil(enumerator, @"%@", error);
		enumerator.oidsBeforeError = validPrefix;
		enumerator.terminalError = [NSError errorWithDomain:@"RevisionEnumerationTests"
													   code:-1
												   userInfo:@{NSLocalizedDescriptionKey : @"Object database changed during enumeration"}];
		revisionList.scriptedEnumerator = enumerator;
		// An empty failed load must replace rows from the previous generation.
		revisionList.commits = [NSMutableArray arrayWithObject:previousCommit];
		XCTestExpectation *completion = [self expectationWithDescription:
												  [NSString stringWithFormat:@"enumeration error after %lu valid commits", (unsigned long)validPrefix.count]];
		[revisionList loadRevisionsWithCompletionBlock:^{
			XCTAssertTrue(NSThread.isMainThread);
			[completion fulfill];
		}];
		[self waitForExpectations:@[ completion ] timeout:2.0];

		XCTAssertFalse(revisionList.isParsing);
		XCTAssertEqual(enumerator.reportedErrorCount, (NSUInteger)1);
		XCTAssertEqual(enumerator.deliveredOIDCount, validPrefix.count);
		XCTAssertEqualObjects([revisionList.commits valueForKey:@"OID"], validPrefix,
							  @"Only the successfully enumerated prefix may be published after a walk error");

		revisionList.scriptedEnumerator = [[GTEnumerator alloc] initWithRepository:self.repository.gtRepo error:&error];
		XCTAssertNotNil(revisionList.scriptedEnumerator, @"%@", error);
		XCTestExpectation *retry = [self expectationWithDescription:@"normal retry after enumeration error"];
		[revisionList loadRevisionsWithCompletionBlock:^{
			XCTAssertTrue(NSThread.isMainThread);
			[retry fulfill];
		}];
		[self waitForExpectations:@[ retry ] timeout:2.0];

		XCTAssertFalse(revisionList.isParsing);
		XCTAssertEqualObjects([revisionList.commits valueForKey:@"OID"], (@[ headCommit.OID ]));
	}
}

- (void)assertCommitsAreUniqueAndChildrenPrecedeParents:(NSArray<PBGitCommit *> *)commits
{
	NSMutableDictionary<NSString *, NSNumber *> *indexesBySHA = [NSMutableDictionary dictionaryWithCapacity:commits.count];
	[commits enumerateObjectsUsingBlock:^(PBGitCommit *commit, NSUInteger index, __unused BOOL *stop) {
		XCTAssertNil(indexesBySHA[commit.SHA], @"Revision list published %@ more than once", commit.SHA);
		indexesBySHA[commit.SHA] = @(index);
	}];
	XCTAssertEqual(indexesBySHA.count, commits.count);

	[commits enumerateObjectsUsingBlock:^(PBGitCommit *commit, NSUInteger childIndex, __unused BOOL *stop) {
		for (GTOID *parent in commit.parents) {
			NSNumber *parentIndex = indexesBySHA[parent.SHA];
			XCTAssertNotNil(parentIndex, @"The full history should contain parent %@ of %@", parent.SHA, commit.SHA);
			if (parentIndex)
				XCTAssertLessThan(childIndex, parentIndex.unsignedIntegerValue,
								  @"Child %@ must precede parent %@", commit.subject, parent.SHA);
		}
	}];
}

- (void)testRepositoryDiscoversHeadAndReferences
{
	XCTAssertFalse(self.repository.isBareRepository);
	XCTAssertFalse(self.repository.isShallowRepository);
	XCTAssertEqualObjects(self.repository.workingDirectory.stringByResolvingSymlinksInPath,
						  self.fixture.path.stringByResolvingSymlinksInPath);
	XCTAssertEqualObjects(self.repository.projectName, self.fixture.path.lastPathComponent);
	XCTAssertEqualObjects(self.repository.getIndexURL.path.stringByResolvingSymlinksInPath,
						  [[self.fixture.path stringByAppendingPathComponent:@".git/index"] stringByResolvingSymlinksInPath]);
	XCTAssertEqualObjects(self.repository.gitIgnoreFilename.lastPathComponent, @".gitignore");
	XCTAssertEqualObjects(self.repository.gitIgnoreFilename.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath,
						  self.fixture.path.stringByResolvingSymlinksInPath);
	XCTAssertFalse(self.repository.hasSVNRemote);
	XCTAssertFalse(self.repository.hasSVNRemote, @"The cached SVN result should remain stable");
	XCTAssertNotNil(self.repository.headOID);
	XCTAssertEqualObjects(self.repository.headRef.ref.ref, @"refs/heads/main");
	XCTAssertTrue([self.repository revisionExists:@"HEAD"]);
	XCTAssertFalse([self.repository revisionExists:@"refs/heads/missing"]);

	PBGitRef *main = [self.repository refForName:@"main"];
	XCTAssertEqualObjects(main.ref, @"refs/heads/main");
	XCTAssertTrue([self.repository refExists:main]);
	XCTAssertTrue([self.repository checkRefFormat:@"refs/heads/valid-name"]);
	XCTAssertFalse([self.repository checkRefFormat:@"invalid ref"]);
}

- (void)testCreateReloadAndDeleteBranchAndTag
{
	NSError *error = nil;
	XCTAssertTrue([self.repository createBranch:@"feature/integration" atRefish:self.repository.headRef.ref error:&error], @"%@", error);
	XCTAssertTrue([self.repository createTag:@"v-test" message:@"integration tag" atRefish:self.repository.headRef.ref error:&error], @"%@", error);
	[self.repository reloadRefs];

	PBGitRef *branch = [self.repository refForName:@"feature/integration"];
	PBGitRef *tag = [self.repository refForName:@"v-test"];
	XCTAssertNotNil(branch);
	XCTAssertNotNil(tag);
	XCTAssertTrue([self.repository refExists:branch]);
	XCTAssertTrue([self.repository refExists:tag]);
	XCTAssertTrue([self.repository deleteRef:branch error:&error], @"%@", error);
	XCTAssertTrue([self.repository deleteRef:tag error:&error], @"%@", error);
	XCTAssertFalse([self.repository refExists:branch]);
	XCTAssertFalse([self.repository refExists:tag]);
}

- (void)testManualRevisionRefreshReloadsExternallyChangedHeadAndBranches
{
	NSError *error = nil;
	[self.repository readCurrentBranch];
	XCTAssertEqualObjects(self.repository.currentBranch.simpleRef, @"refs/heads/main");
	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"-b", @"feature/manual-refresh" ] error:&error]), @"%@", error);

	[self.repository forceUpdateRevisions];

	XCTAssertEqualObjects(self.repository.headRef.simpleRef, @"refs/heads/feature/manual-refresh");
	XCTAssertNotNil([self.repository refForName:@"feature/manual-refresh"]);
	XCTAssertEqualObjects(self.repository.currentBranch.simpleRef, @"refs/heads/main");
}

- (void)testManualRevisionRefreshReloadsRefsWhileViewingComplexRevision
{
	NSError *error = nil;
	self.repository.currentBranch = [[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD~0" ]];
	XCTAssertFalse(self.repository.currentBranch.isSimpleRef);
	XCTAssertEqualObjects(self.repository.headRef.simpleRef, @"refs/heads/main");
	XCTAssertNil([self.repository refForName:@"feature/complex-refresh"]);
	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"-b", @"feature/complex-refresh" ] error:&error]), @"%@", error);

	[self.repository forceUpdateRevisions];

	XCTAssertEqualObjects(self.repository.headRef.simpleRef, @"refs/heads/feature/complex-refresh");
	XCTAssertNotNil([self.repository refForName:@"feature/complex-refresh"]);
	XCTAssertFalse(self.repository.currentBranch.isSimpleRef);
}

- (void)testRemoteDiscoveryUsesLocalFixture
{
	NSError *error = nil;
	XCTAssertTrue([self.repository addRemote:@"origin" withURL:self.fixture.path error:&error], @"%@", error);
	XCTAssertEqualObjects(self.repository.remotes, (@[ @"origin" ]));
	XCTAssertTrue(self.repository.hasRemotes);
	NSString *fetchOutput = [self.fixture git:@[ @"fetch", @"--quiet", @"origin" ] error:&error];
	XCTAssertNotNil(fetchOutput, @"%@", error);
	[self.repository reloadRefs];
	XCTAssertNotNil([self.repository refForName:@"origin/main"]);
}

- (void)testRepositoryDiscoversExternallyConfiguredRemoteBeforeFetch
{
	NSError *error = nil;
	NSString *remotePath = [self.fixture.path stringByAppendingString:@"-configured-remote.git"];
	@try {
		XCTAssertNotNil(([self.fixture git:@[ @"init", @"--bare", @"--quiet", remotePath ] error:&error]), @"%@", error);
		XCTAssertNotNil(([self.fixture git:@[ @"remote", @"add", @"cli-added", remotePath ] error:&error]), @"%@", error);

		XCTAssertEqualObjects(self.repository.remotes, (@[ @"cli-added" ]));
		XCTAssertNil([self.repository refForName:@"cli-added/main"], @"An unfetched remote should not need tracking refs to be discoverable");
	} @finally {
		[[NSFileManager defaultManager] removeItemAtPath:remotePath error:nil];
	}
}

- (void)testSidebarIncludesExternallyConfiguredRemoteBeforeFetch
{
	NSError *error = nil;
	NSString *remotePath = [self.fixture.path stringByAppendingString:@"-sidebar-remote.git"];
	@try {
		XCTAssertNotNil(([self.fixture git:@[ @"init", @"--bare", @"--quiet", remotePath ] error:&error]), @"%@", error);
		PBGitSidebarController *sidebar = [[PBGitSidebarController alloc] initWithRepository:self.repository superController:nil];
		(void)sidebar.view;
		PBGitRevSpecifier *otherRevision = [[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD~1" ]];
		PBSourceViewItem *otherRevisionItem = [sidebar addRevSpec:otherRevision];
		XCTAssertEqualObjects(otherRevisionItem.revSpecifier, otherRevision);
		[sidebar selectCurrentBranch];
		XCTAssertGreaterThanOrEqual(sidebar.sourceView.selectedRow, (NSInteger)0);
		XCTAssertFalse([sidebar outlineView:sidebar.sourceView shouldSelectItem:sidebar.remotes]);
		XCTAssertFalse([sidebar outlineView:sidebar.sourceView shouldEditTableColumn:nil item:sidebar.remotes]);
		XCTAssertFalse([[[sidebar.remotes.sortedChildren valueForKey:@"title"] copy] containsObject:@"cli-added"]);

		XCTAssertNotNil(([self.fixture git:@[ @"remote", @"add", @"cli-added", remotePath ] error:&error]), @"%@", error);
		XCTAssertNil([self.repository refForName:@"cli-added/main"]);
		[self.repository reloadRefs];
		NSArray<NSString *> *remoteNames = [sidebar.remotes.sortedChildren valueForKey:@"title"];
		XCTAssertTrue([remoteNames containsObject:@"cli-added"], @"The sidebar should not require fetched tracking refs to show a configured remote");
		[sidebar closeView];
	} @finally {
		[[NSFileManager defaultManager] removeItemAtPath:remotePath error:nil];
	}
}

- (void)testSidebarSettingsReloadPreservesAUsableSelection
{
	PBGitSidebarController *sidebar = [[PBGitSidebarController alloc] initWithRepository:self.repository superController:nil];
	(void)sidebar.view;
	@try {
		[sidebar selectCurrentBranch];
		[sidebar repositorySettingsDidChange:[NSNotification notificationWithName:@"PBRepositorySettingsDidChangeNotification"
																		   object:self.repository]];

		XCTAssertGreaterThanOrEqual(sidebar.sourceView.selectedRow, (NSInteger)0);

		[sidebar repositorySettingsDidChange:[NSNotification notificationWithName:@"PBRepositorySettingsDidChangeNotification"
																		   object:self.repository]];

		XCTAssertGreaterThanOrEqual(sidebar.sourceView.selectedRow, (NSInteger)0);
	} @finally {
		[sidebar closeView];
	}
}

- (void)testDeletingRemoteBranchRemovesOnlyLocalTrackingReference
{
	NSError *error = nil;
	NSString *remotePath = [self.fixture.path stringByAppendingString:@"-tracking-remote.git"];
	@try {
		XCTAssertNotNil(([self.fixture git:@[ @"init", @"--bare", @"--quiet", remotePath ] error:&error]), @"%@", error);
		XCTAssertTrue([self.repository addRemote:@"origin" withURL:remotePath error:&error], @"%@", error);
		XCTAssertNotNil(([self.fixture git:@[ @"push", @"--quiet", @"--set-upstream", @"origin", @"main" ] error:&error]), @"%@", error);
		[self.repository reloadRefs];

		PBGitRef *trackingBranch = [self.repository refForName:@"origin/main"];
		XCTAssertNotNil(trackingBranch);
		XCTAssertEqualObjects(trackingBranch.refishType, kGitXRemoteBranchType);
		NSString *remoteHeadBefore = [self.fixture git:@[ @"--git-dir", remotePath, @"rev-parse", @"refs/heads/main" ] error:&error];
		XCTAssertNotNil(remoteHeadBefore, @"%@", error);

		XCTAssertTrue([self.repository deleteRef:trackingBranch error:&error], @"%@", error);
		XCTAssertNil([self.repository refForName:@"origin/main"]);
		NSString *remoteHeadAfter = [self.fixture git:@[ @"--git-dir", remotePath, @"rev-parse", @"refs/heads/main" ] error:&error];
		XCTAssertEqualObjects(remoteHeadAfter, remoteHeadBefore, @"Removing a tracking ref must not delete the server branch");
	} @finally {
		[[NSFileManager defaultManager] removeItemAtPath:remotePath error:nil];
	}
}

- (void)testPushToSelectedRemoteAndFailurePreservesLocalHead
{
	NSError *error = nil;
	NSString *remotePath = [self.fixture.path stringByAppendingString:@"-push-remote.git"];
	@try {
		XCTAssertNotNil(([self.fixture git:@[ @"init", @"--bare", @"--quiet", remotePath ] error:&error]), @"%@", error);
		XCTAssertTrue([self.repository addRemote:@"origin" withURL:remotePath error:&error], @"%@", error);
		PBGitRef *branchRef = self.repository.headRef.ref;
		PBGitRef *remoteRef = [PBGitRef refFromString:@"refs/remotes/origin"];
		XCTAssertTrue([self.repository pushBranch:branchRef toRemote:remoteRef error:&error], @"%@", error);

		NSString *localHead = [self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error];
		NSString *remoteHead = [self.fixture git:@[ @"--git-dir", remotePath, @"rev-parse", @"refs/heads/main" ] error:&error];
		XCTAssertEqualObjects(localHead, remoteHead);

		XCTAssertTrue([self.fixture writeText:@"local commit retained after push failure\n" toPath:@"failure.txt" error:&error], @"%@", error);
		XCTAssertTrue([self.fixture commitAllWithMessage:@"local commit before failed push" error:&error], @"%@", error);
		NSString *headBeforeFailure = [self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error];
		NSString *missingRemotePath = [remotePath stringByAppendingString:@"-missing"];
		XCTAssertNotNil(([self.fixture git:@[ @"remote", @"set-url", @"origin", missingRemotePath ] error:&error]), @"%@", error);

		error = nil;
		XCTAssertFalse([self.repository pushBranch:branchRef toRemote:remoteRef error:&error]);
		XCTAssertNotNil(error);
		XCTAssertEqualObjects(([self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]), headBeforeFailure);
	} @finally {
		[[NSFileManager defaultManager] removeItemAtPath:remotePath error:nil];
	}
}

- (void)testPushTagToSelectedRemote
{
	NSError *error = nil;
	NSString *remotePath = [self.fixture.path stringByAppendingString:@"-tag-remote.git"];
	@try {
		XCTAssertNotNil(([self.fixture git:@[ @"init", @"--bare", @"--quiet", remotePath ] error:&error]), @"%@", error);
		XCTAssertTrue([self.repository addRemote:@"origin" withURL:remotePath error:&error], @"%@", error);
		XCTAssertTrue([self.repository createTag:@"v-selected" message:@"" atRefish:self.repository.headRef.ref error:&error], @"%@", error);
		PBGitRef *tag = [self.repository refForName:@"v-selected"];
		PBGitRef *remote = [PBGitRef refFromString:@"refs/remotes/origin"];
		XCTAssertNotNil(tag);
		XCTAssertEqualObjects(tag.refishType, kGitXTagType);

		XCTAssertTrue([self.repository pushBranch:tag toRemote:remote error:&error], @"%@", error);
		NSString *localTag = [self.fixture git:@[ @"rev-parse", @"refs/tags/v-selected" ] error:&error];
		NSString *remoteTag = [self.fixture git:@[ @"--git-dir", remotePath, @"rev-parse", @"refs/tags/v-selected" ] error:&error];
		XCTAssertEqualObjects(remoteTag, localTag);
	} @finally {
		[[NSFileManager defaultManager] removeItemAtPath:remotePath error:nil];
	}
}

- (void)testDetachedHeadIsRepresentedByHeadSpecifier
{
	NSError *error = nil;
	NSString *checkoutOutput = [self.fixture git:@[ @"checkout", @"--quiet", @"--detach", @"HEAD" ] error:&error];
	XCTAssertNotNil(checkoutOutput, @"%@", error);
	self.repository = nil;
	self.repository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);
	XCTAssertEqualObjects(self.repository.headRef.simpleRef, @"HEAD");
	XCTAssertEqualObjects(self.repository.headRef.title, @"“detached HEAD”");
	XCTAssertNotNil(self.repository.headOID);
}

- (void)testBareAndShallowRepositoryDiscovery
{
	NSError *error = nil;
	NSString *barePath = [self.fixture.path stringByAppendingString:@"-bare.git"];
	NSString *shallowPath = [self.fixture.path stringByAppendingString:@"-shallow"];
	@try {
		NSString *bareOutput = [self.fixture git:@[ @"clone", @"--bare", @"--quiet", self.fixture.path, barePath ] error:&error];
		XCTAssertNotNil(bareOutput, @"%@", error);
		PBGitRepository *bare = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:barePath] error:&error];
		XCTAssertNotNil(bare, @"%@", error);
		XCTAssertTrue(bare.isBareRepository);
		XCTAssertFalse(bare.isShallowRepository);
		XCTAssertNotNil(bare.headOID);

		XCTAssertTrue([self.fixture writeText:@"second commit\n" toPath:@"second.txt" error:&error], @"%@", error);
		XCTAssertTrue([self.fixture commitAllWithMessage:@"second commit" error:&error], @"%@", error);
		NSString *sourceURL = [NSURL fileURLWithPath:self.fixture.path].absoluteString;
		NSString *shallowOutput = [self.fixture git:@[ @"clone", @"--quiet", @"--depth", @"1", sourceURL, shallowPath ] error:&error];
		XCTAssertNotNil(shallowOutput, @"%@", error);
		PBGitRepository *shallow = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:shallowPath] error:&error];
		XCTAssertNotNil(shallow, @"%@", error);
		XCTAssertTrue(shallow.isShallowRepository);
		NSString *commitCount = [PBTask outputForCommand:PBGitBinary.path arguments:@[ @"rev-list", @"--count", @"HEAD" ] inDirectory:shallowPath error:&error];
		XCTAssertEqualObjects([commitCount stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet], @"1");
	} @finally {
		[[NSFileManager defaultManager] removeItemAtPath:barePath error:nil];
		[[NSFileManager defaultManager] removeItemAtPath:shallowPath error:nil];
	}
}

- (void)testLinkedWorktreeDiscovery
{
	NSError *error = nil;
	NSString *worktreePath = [self.fixture.path stringByAppendingString:@"-worktree"];
	PBGitRepository *worktree = nil;
	@try {
		NSString *output = [self.fixture git:@[ @"worktree", @"add", @"--quiet", @"-b", @"linked", worktreePath ] error:&error];
		XCTAssertNotNil(output, @"%@", error);
		worktree = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:worktreePath] error:&error];
		XCTAssertNotNil(worktree, @"%@", error);
		XCTAssertEqualObjects(worktree.workingDirectory.stringByResolvingSymlinksInPath,
							  worktreePath.stringByResolvingSymlinksInPath);
		XCTAssertEqualObjects(worktree.headRef.ref.branchName, @"linked");
	} @finally {
		worktree = nil;
		[self.fixture git:@[ @"worktree", @"remove", @"--force", worktreePath ] error:nil];
		[[NSFileManager defaultManager] removeItemAtPath:worktreePath error:nil];
	}
}

- (void)testSubmoduleDiscovery
{
	NSError *error = nil;
	GitXTestRepository *submoduleSource = [[GitXTestRepository alloc] initWithError:&error];
	XCTAssertNotNil(submoduleSource, @"%@", error);
	XCTAssertTrue([submoduleSource writeText:@"child\n" toPath:@"child.txt" error:&error], @"%@", error);
	XCTAssertTrue([submoduleSource commitAllWithMessage:@"child commit" error:&error], @"%@", error);
	NSString *output = [self.fixture git:@[ @"-c", @"protocol.file.allow=always", @"submodule", @"add", @"--quiet", submoduleSource.path, @"Modules/Child" ] error:&error];
	XCTAssertNotNil(output, @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"add submodule" error:&error], @"%@", error);
	[self.repository reloadRefs];
	XCTAssertEqual(self.repository.submodules.count, 1);
	XCTAssertNotNil([self.repository submoduleAtPath:@"Modules/Child" error:&error], @"%@", error);
}

- (void)testCommitGraphDecoratesMergeHistory
{
	NSError *error = nil;
	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"-b", @"topic" ] error:&error]));
	XCTAssertTrue([self.fixture writeText:@"topic\n" toPath:@"topic.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"topic commit" error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"main" ] error:&error]));
	XCTAssertTrue([self.fixture writeText:@"main\n" toPath:@"main.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"main commit" error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"merge", @"--quiet", @"--no-ff", @"topic", @"-m", @"merge topic" ] error:&error]));

	NSString *revisionOutput = [self.fixture git:@[ @"rev-list", @"--topo-order", @"--all" ] error:&error];
	NSArray<NSString *> *revisions = [revisionOutput componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
	PBGitGrapher *grapher = [[PBGitGrapher alloc] init];
	NSMutableArray<PBGitCommit *> *commits = [NSMutableArray array];
	__block long maximumColumns = 0;
	for (NSString *SHA in revisions) {
		if (!SHA.length) continue;
		GTCommit *gtCommit = [self.repository.gtRepo lookUpObjectBySHA:SHA objectType:GTObjectTypeCommit error:&error];
		XCTAssertNotNil(gtCommit, @"%@", error);
		PBGitCommit *commit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:gtCommit];
		[grapher decorateCommit:commit];
		XCTAssertNotNil(commit.lineInfo);
		maximumColumns = MAX(maximumColumns, commit.lineInfo.numColumns);
		[commits addObject:commit];
	}
	XCTAssertGreaterThanOrEqual(maximumColumns, 2, @"A merge should use at least two graph lanes");

	PBGitGrapher *refreshedGrapher = [[PBGitGrapher alloc] init];
	for (PBGitCommit *commit in commits) {
		PBGraphCellInfo *publishedLineInfo = commit.lineInfo;
		[refreshedGrapher decorateCommit:commit];
		XCTAssertNotEqual(commit.lineInfo, publishedLineInfo, @"A refresh must not mutate line info that AppKit may be drawing");
	}

	XCTAssertGreaterThanOrEqual(commits.count, 3);
	PBGitCommit *laneSeed = commits[0];
	PBGitCommit *mergeCommit = commits[1];
	PBGitCommit *displayedParent = commits[2];
	[laneSeed setParents:@[ displayedParent.OID ]];
	PBGitGrapher *displayedParentGrapher = [[PBGitGrapher alloc] init];
	[displayedParentGrapher decorateCommit:laneSeed];
	[mergeCommit setParents:@[ laneSeed.OID, displayedParent.OID ]];
	[displayedParentGrapher decorateCommit:mergeCommit];
	XCTAssertGreaterThanOrEqual(mergeCommit.lineInfo.nLines, 3);
	XCTAssertTrue([mergeCommit.lineInfo.description containsString:@"position:"]);
	XCTAssertTrue([mergeCommit.lineInfo.debugDescription containsString:@"colorIndex:"]);
}

- (void)testGraphCellInfoReplacesItsOwnedLineBuffer
{
	struct PBGitGraphLine *initialLines = calloc(1, sizeof(struct PBGitGraphLine));
	PBGraphCellInfo *cellInfo = [[PBGraphCellInfo alloc] initWithPosition:1 andLines:initialLines];
	XCTAssertEqual(cellInfo.lines, initialLines);

	struct PBGitGraphLine *replacementLines = calloc(1, sizeof(struct PBGitGraphLine));
	cellInfo.lines = replacementLines;
	XCTAssertEqual(cellInfo.lines, replacementLines);
}

- (void)testCommitMetadataCompatibilityAccessors
{
	[self.repository readCurrentBranch];
	[self waitForHistoryUpdate];
	PBGitCommit *commit = self.repository.headCommit;

	XCTAssertNotNil(commit);
	XCTAssertGreaterThan(commit.dateString.length, (NSUInteger)0);
	XCTAssertEqualObjects(commit.message, @"initial commit\n");
	XCTAssertEqualObjects(commit.author, @"GitX Test");
	XCTAssertEqualObjects(commit.authorEmail, @"gitx-tests@example.invalid");
	XCTAssertEqualObjects(commit.committer, @"GitX Test");
	XCTAssertEqualObjects(commit.committerEmail, @"gitx-tests@example.invalid");
	XCTAssertGreaterThan(commit.committerDate.length, (NSUInteger)0);
	XCTAssertEqual(commit.treeContents.count, commit.tree.children.count);
	XCTAssertEqual(commit.hash, commit.OID.hash);
	XCTAssertFalse([commit isOnSameBranchAs:nil]);
}

- (void)testRevisionWalkContinuesWhenEnumeratedReferencesCannotBePushed
{
	NSError *error = nil;
	GTRevisionEnumerationErrorStub *enumerator = [[GTRevisionEnumerationErrorStub alloc] initWithRepository:self.repository.gtRepo error:&error];
	XCTAssertNotNil(enumerator, @"%@", error);
	enumerator.rejectsReferences = YES;
	PBGitRevSpecifier *rev = [[PBGitRevSpecifier alloc] initWithParameters:@[ @"--branches" ]];
	PBGitRevList *list = [[PBGitRevList alloc] initWithRepository:self.repository rev:rev shouldGraph:NO];
	[list setupEnumerator:enumerator forRevspec:rev];
	XCTAssertGreaterThan(enumerator.rejectedReferenceCount, (NSUInteger)0);
}

- (void)testRevisionWalkPublishesTimedBatchesAndDeduplicatesTheirCommitIdentity
{
	NSError *error = nil;
	GTCommit *head = (GTCommit *)[[self.repository.gtRepo headReferenceWithError:&error] resolvedTarget];
	XCTAssertNotNil(head, @"%@", error);
	GTRevisionEnumerationErrorStub *enumerator = [[GTRevisionEnumerationErrorStub alloc] initWithRepository:self.repository.gtRepo error:&error];
	NSMutableArray<GTOID *> *oids = [NSMutableArray array];
	for (NSUInteger index = 0; index < 120; index++) [oids addObject:head.OID];
	enumerator.oidsBeforeError = oids;
	enumerator.firstOIDDelay = 0.25;
	PBGitRevListScriptedEnumeratorStub *revisionList = [[PBGitRevListScriptedEnumeratorStub alloc]
		initWithRepository:self.repository
					   rev:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD" ]]
			   shouldGraph:YES];
	revisionList.scriptedEnumerator = enumerator;
	revisionList.publicationSizes = [NSMutableArray array];
	XCTestExpectation *completion = [self expectationWithDescription:@"timed walk completes after both publications"];
	[revisionList loadRevisionsWithCompletionBlock:^{
		[completion fulfill];
	}];
	[self waitForExpectations:@[ completion ] timeout:5];
	XCTAssertEqualObjects(revisionList.publicationSizes, (@[ @100, @20 ]));
	XCTAssertEqualObjects([revisionList.commits valueForKey:@"OID"], (@[ head.OID ]));
}

- (void)testRevisionListPublishesIncrementalBatches
{
	NSError *error = nil;
	NSString *firstSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(firstSHA, @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"second\n" toPath:@"second.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"second commit" error:&error], @"%@", error);
	NSString *secondSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(secondSHA, @"%@", error);

	GTCommit *firstGTCommit = [self.repository.gtRepo lookUpObjectBySHA:firstSHA objectType:GTObjectTypeCommit error:&error];
	GTCommit *secondGTCommit = [self.repository.gtRepo lookUpObjectBySHA:secondSHA objectType:GTObjectTypeCommit error:&error];
	XCTAssertNotNil(firstGTCommit, @"%@", error);
	XCTAssertNotNil(secondGTCommit, @"%@", error);
	PBGitCommit *firstCommit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:firstGTCommit];
	PBGitCommit *secondCommit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:secondGTCommit];

	PBGitRevList *revisionList = [[PBGitRevList alloc]
		initWithRepository:self.repository
					   rev:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD" ]]
			   shouldGraph:NO];
	[revisionList setValue:@1 forKey:@"loadGeneration"];
	[revisionList setValue:@YES forKey:@"resetCommits"];
	[revisionList setValue:[NSMutableSet set] forKey:@"publishedSHAs"];
	NSOperation *operation = [NSBlockOperation blockOperationWithBlock:^{
	}];

	[revisionList updateCommits:@[ firstCommit ] operation:operation generation:1];
	XCTAssertEqualObjects([revisionList.commits valueForKey:@"SHA"], (@[ firstSHA ]));
	[revisionList updateCommits:@[ secondCommit ] operation:operation generation:1];
	XCTAssertEqualObjects([revisionList.commits valueForKey:@"SHA"], (@[ firstSHA, secondSHA ]));

	NSOperationQueue *operationQueue = [revisionList valueForKey:@"operationQueue"];
	operationQueue.suspended = YES;
	NSBlockOperation *pendingOperation = [NSBlockOperation blockOperationWithBlock:^{
	}];
	[operationQueue addOperation:pendingOperation];
	XCTAssertTrue(revisionList.isParsing);
	[pendingOperation cancel];
	operationQueue.suspended = NO;
	[operationQueue waitUntilAllOperationsAreFinished];
	XCTAssertFalse(revisionList.isParsing);
}

- (void)testRevisionListChecksLoadGenerationAcrossQueues
{
	PBGitRevList *revisionList = [[PBGitRevList alloc]
		initWithRepository:self.repository
					   rev:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD" ]]
			   shouldGraph:NO];
	[revisionList setValue:@7 forKey:@"loadGeneration"];
	XCTAssertTrue([revisionList isLoadGenerationCurrent:7]);
	XCTAssertFalse([revisionList isLoadGenerationCurrent:8]);

	XCTestExpectation *backgroundCheck = [self expectationWithDescription:@"background generation check"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
		XCTAssertTrue([revisionList isLoadGenerationCurrent:7]);
		[backgroundCheck fulfill];
	});
	[self waitForExpectations:@[ backgroundCheck ] timeout:2.0];
}

- (void)testWebHistoryGitRunnerExecutesForCurrentGeneration
{
	PBGitHistoryController *historyController = [[PBGitHistoryController alloc]
		initWithRepository:self.repository
		   superController:nil];
	PBWebHistoryController *webHistoryController = [PBWebHistoryController new];
	webHistoryController.repository = self.repository;
	[webHistoryController setValue:historyController forKey:@"historyController"];
	NSUInteger generation = [webHistoryController beginContentGeneration];
	NSError *error = nil;

	NSString *output = [webHistoryController runGitArguments:@[ @"rev-parse", @"--is-inside-work-tree" ]
												  generation:generation
													   error:&error];

	XCTAssertNil(error);
	XCTAssertEqualObjects([output stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet], @"true");
	XCTAssertNil([webHistoryController dataForGitObject:@"HEAD:missing.png" imageSource:@{}]);
}

- (void)testWebHistoryBuildsSequentialAndCombinedSectionsForAnAncestryPath
{
	NSError *error = nil;
	NSString *firstSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(firstSHA, @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"second line\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"second commit" error:&error], @"%@", error);
	NSString *secondSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(secondSHA, @"%@", error);

	GTCommit *firstObject = [self.repository.gtRepo lookUpObjectBySHA:firstSHA objectType:GTObjectTypeCommit error:&error];
	GTCommit *secondObject = [self.repository.gtRepo lookUpObjectBySHA:secondSHA objectType:GTObjectTypeCommit error:&error];
	XCTAssertNotNil(firstObject, @"%@", error);
	XCTAssertNotNil(secondObject, @"%@", error);
	PBGitCommit *firstCommit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:firstObject];
	PBGitCommit *secondCommit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:secondObject];
	PBGitHistoryController *historyController = [[PBGitHistoryController alloc]
		initWithRepository:self.repository
		   superController:nil];
	PBWebHistoryController *webHistoryController = [PBWebHistoryController new];
	webHistoryController.repository = self.repository;
	[webHistoryController setValue:historyController forKey:@"historyController"];
	NSArray *inputs = [webHistoryController renderInputsForCommits:@[ firstCommit, secondCommit ]];
	NSDictionary<NSString *, id> *firstImageSource = [webHistoryController imageSourceForRevisions:@[ firstSHA ] workingTree:NO];
	NSDictionary<NSString *, id> *secondImageSource = [webHistoryController imageSourceForRevisions:@[ secondSHA ] workingTree:NO];
	NSUInteger generation = [webHistoryController beginContentGeneration];

	XCTAssertTrue([webHistoryController inputsShareAncestryPath:inputs generation:generation]);
	NSArray<NSDictionary *> *sequential = [webHistoryController sequentialSectionsForInputs:inputs
																			   imageSources:@[ firstImageSource, secondImageSource ]
																				 generation:generation];
	XCTAssertEqual(sequential.count, (NSUInteger)2);
	XCTAssertTrue([sequential[1][@"text"] containsString:@"second line"]);
	NSArray<NSDictionary *> *combined = [webHistoryController combinedSectionsForInputs:inputs
																			imageSource:secondImageSource
																			 generation:generation];
	XCTAssertEqual(combined.count, (NSUInteger)1);
	XCTAssertTrue([combined.firstObject[@"title"] containsString:@"Combined Diff"]);
	NSData *trackedData = [webHistoryController dataForGitObject:@"HEAD:tracked.txt" imageSource:secondImageSource];
	XCTAssertEqualObjects([[NSString alloc] initWithData:trackedData encoding:NSUTF8StringEncoding], @"second line\n");

	PBWebHistoryContentViewSpy *combinedView = [[PBWebHistoryContentViewSpy alloc] initWithFrame:NSZeroRect];
	combinedView.installationExpectation = [self expectationWithDescription:@"combined render installed"];
	[webHistoryController setValue:combinedView forKey:@"nativeView"];
	[webHistoryController setValue:dispatch_queue_create("com.gitx.tests.history-combined", DISPATCH_QUEUE_SERIAL)
							forKey:@"renderQueue"];
	NSSegmentedControl *presentation = [NSSegmentedControl segmentedControlWithLabels:@[ @"Sequential", @"Combined" ]
																		 trackingMode:NSSegmentSwitchTrackingSelectOne
																			   target:nil
																			   action:nil];
	presentation.selectedSegment = 1;
	[webHistoryController setValue:presentation forKey:@"presentationControl"];
	NSSegmentedControl *layout = [NSSegmentedControl segmentedControlWithLabels:@[ @"Unified", @"Side by Side" ]
																   trackingMode:NSSegmentSwitchTrackingSelectOne
																		 target:nil
																		 action:nil];
	[webHistoryController setValue:layout forKey:@"layoutControl"];
	[webHistoryController changeContentTo:@[ secondCommit, firstCommit ]];
	[self waitForExpectations:@[ combinedView.installationExpectation ] timeout:5.0];
	XCTAssertEqual(combinedView.installedSections.count, (NSUInteger)1);
	XCTAssertEqual(presentation.selectedSegment, (NSInteger)1);
	XCTAssertNil(presentation.toolTip);

	PBWebHistoryControllerAncestrySpy *disconnectedController = [PBWebHistoryControllerAncestrySpy new];
	disconnectedController.repository = self.repository;
	[disconnectedController setValue:historyController forKey:@"historyController"];
	PBWebHistoryContentViewSpy *disconnectedView = [[PBWebHistoryContentViewSpy alloc] initWithFrame:NSZeroRect];
	disconnectedView.installationExpectation = [self expectationWithDescription:@"disconnected render installed"];
	[disconnectedController setValue:disconnectedView forKey:@"nativeView"];
	[disconnectedController setValue:dispatch_queue_create("com.gitx.tests.history-disconnected", DISPATCH_QUEUE_SERIAL)
							  forKey:@"renderQueue"];
	NSSegmentedControl *disconnectedPresentation = [NSSegmentedControl segmentedControlWithLabels:@[ @"Sequential", @"Combined" ]
																					 trackingMode:NSSegmentSwitchTrackingSelectOne
																						   target:nil
																						   action:nil];
	disconnectedPresentation.selectedSegment = 1;
	[disconnectedController setValue:disconnectedPresentation forKey:@"presentationControl"];
	[disconnectedController setValue:layout forKey:@"layoutControl"];
	[disconnectedController changeContentTo:@[ secondCommit, firstCommit ]];
	[self waitForExpectations:@[ disconnectedView.installationExpectation ] timeout:5.0];
	XCTAssertEqual(disconnectedView.installedSections.count, (NSUInteger)2);
	XCTAssertEqual(disconnectedPresentation.selectedSegment, (NSInteger)0);
	XCTAssertNotNil(disconnectedPresentation.toolTip);
}

- (void)testWebHistoryGenerationCancellationFailureAndUnsignedBoundaryBehavior
{
	PBGitHistoryController *historyController = [[PBGitHistoryController alloc]
		initWithRepository:self.repository
		   superController:nil];
	PBWebHistoryController *webHistoryController = [PBWebHistoryController new];
	webHistoryController.repository = self.repository;
	[webHistoryController setValue:historyController forKey:@"historyController"];
	PBWebHistoryTaskSpy *activeTask = [PBWebHistoryTaskSpy new];
	[webHistoryController setValue:activeTask forKey:@"activeTask"];

	NSUInteger firstGeneration = [webHistoryController beginContentGeneration];
	XCTAssertEqual(activeTask.terminationCount, (NSUInteger)1);
	XCTAssertNil([webHistoryController valueForKey:@"activeTask"]);
	XCTAssertTrue([webHistoryController isGenerationCurrent:firstGeneration]);
	NSUInteger currentGeneration = [webHistoryController beginContentGeneration];
	XCTAssertFalse([webHistoryController isGenerationCurrent:firstGeneration]);
	XCTAssertTrue([webHistoryController isGenerationCurrent:currentGeneration]);

	NSError *staleError = nil;
	NSString *staleOutput = [webHistoryController runGitArguments:@[ @"rev-parse", @"HEAD" ]
													   generation:firstGeneration
															error:&staleError];
	XCTAssertNil(staleOutput);
	XCTAssertNil(staleError, @"A stale generation is discarded before launching Git");
	XCTAssertNil([webHistoryController sequentialSectionsForInputs:@[]
													  imageSources:@[]
														generation:firstGeneration]);

	NSError *launchError = nil;
	XCTAssertNil([webHistoryController runGitArguments:@[ @"gitx-characterized-invalid-subcommand" ]
											generation:currentGeneration
												 error:&launchError]);
	XCTAssertNotNil(launchError);
	XCTAssertNil([webHistoryController valueForKey:@"activeTask"], @"Failed Git work releases the active task");

	[webHistoryController setValue:@(NSUIntegerMax) forKey:@"contentGeneration"];
	XCTAssertEqual([webHistoryController beginContentGeneration], (NSUInteger)0,
				   @"NSUInteger generation rollover is intentionally preserved");
	XCTAssertTrue([webHistoryController isGenerationCurrent:0]);

	PBWebHistoryController *unwiredController = [PBWebHistoryController new];
	NSUInteger unwiredGeneration = [unwiredController beginContentGeneration];
	NSString *unwiredOutput = [unwiredController runGitArguments:@[ @"rev-parse", @"HEAD" ]
													  generation:unwiredGeneration
														   error:nil];
	XCTAssertNil(unwiredOutput);
	NSDictionary *unwiredSection = @{PBNativeSectionTextKey : @"diff"};
	NSArray<NSDictionary *> *unwiredSections = [unwiredController sections:@[ unwiredSection ] applyingDiffLayout:0];
	XCTAssertEqual(unwiredSections.count, (NSUInteger)1);
	XCTAssertEqualObjects(unwiredSections.firstObject[PBNativeSectionDiffLayoutKey], @0);
	XCTAssertEqualObjects(unwiredSections.firstObject[PBNativeSectionSuppressionPatternsKey], @[]);
	PBWebHistoryContentViewSpy *unwiredView = [[PBWebHistoryContentViewSpy alloc] initWithFrame:NSZeroRect];
	[unwiredController setValue:unwiredView forKey:@"nativeView"];
	[unwiredController didLoad];
	XCTAssertEqualObjects(unwiredController.diff, @"");
	XCTAssertEqualObjects(unwiredView.lastMessage, @"No commit selected");
}

- (void)testWebHistoryBoundaryOrderingDisconnectedAncestryAndImageFallbacks
{
	NSError *error = nil;
	NSString *firstSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(firstSHA, @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"second line\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"second commit" error:&error], @"%@", error);
	NSString *secondSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(secondSHA, @"%@", error);
	GTCommit *firstObject = [self.repository.gtRepo lookUpObjectBySHA:firstSHA objectType:GTObjectTypeCommit error:&error];
	GTCommit *secondObject = [self.repository.gtRepo lookUpObjectBySHA:secondSHA objectType:GTObjectTypeCommit error:&error];
	PBGitCommit *firstCommit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:firstObject];
	PBGitCommit *secondCommit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:secondObject];
	PBGitHistoryController *historyController = [[PBGitHistoryController alloc]
		initWithRepository:self.repository
		   superController:nil];
	PBWebHistoryController *webHistoryController = [PBWebHistoryController new];
	webHistoryController.repository = self.repository;
	[webHistoryController setValue:historyController forKey:@"historyController"];
	NSUInteger generation = [webHistoryController beginContentGeneration];

	NSArray<PBGitCommit *> *oldestFirst = [webHistoryController oldestFirst:@[ secondCommit, firstCommit ]];
	XCTAssertEqualObjects(oldestFirst, (@[ firstCommit, secondCommit ]));
	XCTAssertTrue([webHistoryController inputsShareAncestryPath:@[] generation:generation]);
	XCTAssertEqual([webHistoryController sequentialSectionsForInputs:@[] imageSources:@[] generation:generation].count,
				   (NSUInteger)0);
	NSArray *reverseInputs = [webHistoryController renderInputsForCommits:@[ secondCommit, firstCommit ]];
	XCTAssertFalse([webHistoryController inputsShareAncestryPath:reverseInputs generation:generation],
				   @"Newest-to-oldest input is not one forward ancestry path");

	NSArray<NSString *> *arguments = [webHistoryController diffArgumentsWithTail:@[ @"base", @"head" ]];
	XCTAssertEqualObjects(arguments.firstObject, @"diff");
	XCTAssertEqualObjects([arguments subarrayWithRange:NSMakeRange(arguments.count - 2, 2)], (@[ @"base", @"head" ]));
	XCTAssertTrue([[arguments componentsJoinedByString:@" "] containsString:@"--unified="],
				  @"The characterized diff command includes the configured context-line option");

	NSString *unicodePath = @"folder/spaced ünicode.txt";
	NSData *workingData = [@"working image bytes" dataUsingEncoding:NSUTF8StringEncoding];
	XCTAssertTrue([self.fixture writeText:@"working image bytes" toPath:unicodePath error:&error], @"%@", error);
	NSDictionary<NSString *, id> *workingSource = [webHistoryController imageSourceForRevisions:@[] workingTree:YES];
	XCTAssertEqualObjects([webHistoryController nativeContentView:[PBNativeContentView new]
												 imageDataForPath:unicodePath
														  section:0
													  imageSource:workingSource],
						  workingData);
	NSData *invalidLaunchData = [webHistoryController dataForGitObject:@"HEAD:tracked.txt"
														   imageSource:@{
															   PBNativeImageSourceGitLaunchPathKey : @"/not/a/git/binary",
															   PBNativeImageSourceGitDirectoryKey : self.repository.gitURL.path,
														   }];
	XCTAssertNil(invalidLaunchData);
	XCTAssertNil([webHistoryController nativeContentView:[PBNativeContentView new]
										imageDataForPath:@"missing.png"
												 section:0
											 imageSource:@{}]);

	NSString *configOutput = [self.fixture git:@[ @"config", @"gitx.diffSuppressionPatterns", @" ^generated/ \n# note\n\n.*\\.lock$ " ]
										 error:&error];
	XCTAssertNotNil(configOutput, @"%@", error);
	NSDictionary *original = @{PBNativeSectionTextKey : @"diff"};
	NSArray<NSDictionary *> *configured = [webHistoryController sections:@[ original ] applyingDiffLayout:1];
	XCTAssertEqualObjects(configured.firstObject[PBNativeSectionDiffLayoutKey], @1);
	XCTAssertEqualObjects(configured.firstObject[PBNativeSectionSuppressionPatternsKey], (@[ @"^generated/", @".*\\.lock$" ]));
	XCTAssertNil(original[PBNativeSectionDiffLayoutKey], @"Section decoration preserves the caller's dictionary");
}

- (void)testWebHistorySerialRenderingRejectsStaleInstallKeepsOwnerAliveAndInstallsOnMain
{
	[self.repository readCurrentBranch];
	[self waitForHistoryUpdate];
	PBGitCommit *commit = self.repository.headCommit;
	XCTAssertNotNil(commit);
	PBGitHistoryController *historyController = [[PBGitHistoryController alloc]
		initWithRepository:self.repository
		   superController:nil];
	PBWebHistoryContentViewSpy *contentView = [[PBWebHistoryContentViewSpy alloc] initWithFrame:NSZeroRect];
	contentView.installationExpectation = [self expectationWithDescription:@"current generation installed"];
	NSMutableArray<NSNumber *> *renderedGenerations = nil;
	__weak PBWebHistoryControllerOrderingSpy *weakController = nil;

	@autoreleasepool {
		PBWebHistoryControllerOrderingSpy *webHistoryController = [PBWebHistoryControllerOrderingSpy new];
		weakController = webHistoryController;
		webHistoryController.repository = self.repository;
		[webHistoryController setValue:historyController forKey:@"historyController"];
		[webHistoryController setValue:contentView forKey:@"nativeView"];
		[webHistoryController setValue:dispatch_queue_create("com.gitx.tests.history-render", DISPATCH_QUEUE_SERIAL)
								forKey:@"renderQueue"];
		NSSegmentedControl *presentation = [NSSegmentedControl segmentedControlWithLabels:@[ @"Sequential", @"Combined" ]
																			 trackingMode:NSSegmentSwitchTrackingSelectOne
																				   target:nil
																				   action:nil];
		presentation.selectedSegment = 0;
		[webHistoryController setValue:presentation forKey:@"presentationControl"];
		NSSegmentedControl *layout = [NSSegmentedControl segmentedControlWithLabels:@[ @"Unified", @"Side by Side" ]
																	   trackingMode:NSSegmentSwitchTrackingSelectOne
																			 target:nil
																			 action:nil];
		layout.selectedSegment = 0;
		[webHistoryController setValue:layout forKey:@"layoutControl"];
		webHistoryController.firstRenderStartedExpectation = [self expectationWithDescription:@"first serial render started"];
		renderedGenerations = webHistoryController.renderedGenerations;

		[webHistoryController changeContentTo:@[ commit ]];
		[self waitForExpectations:@[ webHistoryController.firstRenderStartedExpectation ] timeout:2.0];
		[webHistoryController changeContentTo:@[ commit ]];
		XCTAssertEqualObjects(contentView.lastMessage, @"Loading diff…");
		dispatch_semaphore_signal(webHistoryController.allowFirstRender);
		webHistoryController = nil;
		XCTAssertNotNil(weakController, @"Queued rendering keeps its owner alive through delivery");
	}

	[self waitForExpectations:@[ contentView.installationExpectation ] timeout:5.0];
	XCTAssertTrue(contentView.installedOnMainThread);
	XCTAssertEqual(contentView.installationCount, (NSUInteger)1, @"The stale first generation never installs");
	XCTAssertEqualObjects([contentView.installedSections valueForKey:PBNativeSectionTextKey], (@[ @"generation-2" ]));
	XCTAssertEqualObjects(renderedGenerations, (@[ @1, @2 ]), @"The serial queue preserves callback order");

	XCTestExpectation *ownerReleased = [self expectationWithDescription:@"render owner released"];
	dispatch_async(dispatch_get_main_queue(), ^{
		XCTAssertNil(weakController);
		[ownerReleased fulfill];
	});
	[self waitForExpectations:@[ ownerReleased ] timeout:2.0];
}

- (void)testWebHistoryNibLifecycleObservationActionsNavigationAndRevisionImageFallbacks
{
	PBWebHistorySelectionControllerSpy *historyController = [[PBWebHistorySelectionControllerSpy alloc]
		initWithRepository:self.repository
		   superController:nil];
	historyController.webCommits = @[];
	PBWebHistoryController *webHistoryController = [PBWebHistoryController new];
	NSView *hostView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 720, 480)];
	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	id previousPresentation = [defaults objectForKey:@"PBMultiCommitDiffPresentation"];
	[self addTeardownBlock:^{
		if (previousPresentation)
			[defaults setObject:previousPresentation forKey:@"PBMultiCommitDiffPresentation"];
		else
			[defaults removeObjectForKey:@"PBMultiCommitDiffPresentation"];
	}];
	webHistoryController.view = hostView;
	[webHistoryController setValue:historyController forKey:@"historyController"];

	[webHistoryController awakeFromNib];
	XCTAssertEqual(webHistoryController.repository, self.repository);
	XCTAssertEqual(webHistoryController.nativeView.superview, hostView);
	XCTAssertEqual(webHistoryController.nativeView.delegate, webHistoryController);
	NSSegmentedControl *presentation = [webHistoryController valueForKey:@"presentationControl"];
	NSSegmentedControl *layout = [webHistoryController valueForKey:@"layoutControl"];
	XCTAssertEqualObjects(presentation.accessibilityIdentifier, @"MultiCommitDiffPresentation");
	XCTAssertEqualObjects(layout.accessibilityIdentifier, @"DiffLayout");
	XCTAssertTrue(presentation.hidden);

	XCTestExpectation *initialLoadFinished = [self expectationWithDescription:@"deferred initial history load finished"];
	dispatch_async(dispatch_get_main_queue(), ^{
		[initialLoadFinished fulfill];
	});
	[self waitForExpectations:@[ initialLoadFinished ] timeout:2.0];
	XCTAssertEqualObjects(webHistoryController.diff, @"");

	[webHistoryController.nativeView removeFromSuperview];
	PBWebHistoryContentViewSpy *contentView = [[PBWebHistoryContentViewSpy alloc] initWithFrame:hostView.bounds];
	contentView.delegate = (id<PBNativeContentViewDelegate>)webHistoryController;
	[hostView addSubview:contentView];
	[webHistoryController setValue:contentView forKey:@"nativeView"];
	historyController.webCommits = @[];
	XCTAssertEqualObjects(contentView.lastMessage, @"No commit selected");
	contentView.messageExpectation = [self expectationWithDescription:@"background observation delivered"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
		historyController.webCommits = @[];
	});
	[self waitForExpectations:@[ contentView.messageExpectation ] timeout:2.0];
	XCTAssertTrue(contentView.messageShownOnMainThread);

	presentation.selectedSegment = 1;
	[webHistoryController presentationChanged:presentation];
	XCTAssertEqual([[NSUserDefaults standardUserDefaults] integerForKey:@"PBMultiCommitDiffPresentation"], (NSInteger)1);
	layout.selectedSegment = 1;
	[webHistoryController layoutChanged:layout];
	[webHistoryController refreshDisplayedContent];
	[webHistoryController preferencesChanged];
	XCTAssertEqualObjects(contentView.lastMessage, @"No commit selected");

	[webHistoryController sendKey:@"j"];
	[webHistoryController sendKey:@"k"];
	[webHistoryController sendKey:@"ignored"];
	[webHistoryController scrollPageUp];
	[webHistoryController scrollPageDown];
	XCTAssertEqual(contentView.pageUpCount, (NSUInteger)1);
	XCTAssertEqual(contentView.pageDownCount, (NSUInteger)1);

	NSError *error = nil;
	NSString *headSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(headSHA, @"%@", error);
	[webHistoryController nativeContentView:contentView selectCommit:headSHA];
	XCTAssertEqualObjects(historyController.selectedSHA, headSHA);

	NSDictionary<NSString *, id> *indexSource = [webHistoryController imageSourceForRevisions:@[ @":" ] workingTree:NO];
	NSData *indexData = [webHistoryController nativeContentView:contentView
											   imageDataForPath:@"tracked.txt"
														section:0
													imageSource:indexSource];
	XCTAssertEqualObjects([[NSString alloc] initWithData:indexData encoding:NSUTF8StringEncoding], @"first line\n");
	NSDictionary<NSString *, id> *revisionSource = [webHistoryController imageSourceForRevisions:@[ @"missing-revision", @"HEAD" ]
																					 workingTree:NO];
	NSData *revisionData = [webHistoryController nativeContentView:contentView
												  imageDataForPath:@"tracked.txt"
														   section:0
													   imageSource:revisionSource];
	XCTAssertEqualObjects([[NSString alloc] initWithData:revisionData encoding:NSUTF8StringEncoding], @"first line\n");

	NSUInteger generationBeforeClose = [[webHistoryController valueForKey:@"contentGeneration"] unsignedIntegerValue];
	[webHistoryController closeView];
	XCTAssertNil(webHistoryController.nativeView);
	XCTAssertEqual([[webHistoryController valueForKey:@"contentGeneration"] unsignedIntegerValue], generationBeforeClose + 1);

	// PBWebController intentionally defers didLoad to the main queue. Closing a
	// window before that callback arrives must retain Objective-C's nil-message
	// behavior after this controller is implemented in Swift.
	[webHistoryController didLoad];
	[webHistoryController sendKey:@"j"];
	[webHistoryController sendKey:@"k"];
	[webHistoryController scrollPageUp];
	[webHistoryController scrollPageDown];
	[webHistoryController refreshDisplayedContent];
	[webHistoryController preferencesChanged];
	XCTAssertNil(webHistoryController.nativeView);
	XCTAssertEqualObjects(webHistoryController.diff, @"");
}

- (void)testRevisionListGroupsIncomingBranchCommitsWhenConfigured
{
	NSError *error = nil;
	NSString *groupingKey = @"PBHistoryGroupIncomingBranchCommits";
	id previousGrouping = [[NSUserDefaults standardUserDefaults] objectForKey:groupingKey];
	[self addTeardownBlock:^{
		if (previousGrouping)
			[[NSUserDefaults standardUserDefaults] setObject:previousGrouping forKey:groupingKey];
		else
			[[NSUserDefaults standardUserDefaults] removeObjectForKey:groupingKey];
	}];
	NSDictionary<NSString *, NSString *> *baseDate = @{
		@"GIT_AUTHOR_DATE" : @"2030-01-01T12:00:00Z",
		@"GIT_COMMITTER_DATE" : @"2030-01-01T12:00:00Z",
	};
	XCTAssertNotNil(([self.fixture git:@[ @"commit", @"--quiet", @"--amend", @"--no-edit" ]
						   environment:baseDate
								 error:&error]),
					@"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"branch", @"topic" ] error:&error]), @"%@", error);

	XCTAssertTrue([self.fixture writeText:@"main one\n" toPath:@"main.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"main-1" date:@"2030-01-05T12:00:00Z" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"main two\n" toPath:@"main.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"main-2" date:@"2030-01-04T12:00:00Z" error:&error], @"%@", error);

	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"topic" ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"topic one\n" toPath:@"topic.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"topic-1" date:@"2030-01-03T12:00:00Z" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"topic two\n" toPath:@"topic.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"topic-2" date:@"2030-01-02T12:00:00Z" error:&error], @"%@", error);

	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"main" ] error:&error]), @"%@", error);
	NSDictionary<NSString *, NSString *> *mergeDate = @{
		@"GIT_AUTHOR_DATE" : @"2030-01-06T12:00:00Z",
		@"GIT_COMMITTER_DATE" : @"2030-01-06T12:00:00Z",
	};
	XCTAssertNotNil(([self.fixture git:@[ @"merge", @"--quiet", @"--no-ff", @"topic", @"-m", @"merge topic" ]
						   environment:mergeDate
								 error:&error]),
					@"%@", error);

	[self.repository reloadRefs];
	[[NSUserDefaults standardUserDefaults] setBool:YES forKey:groupingKey];
	NSArray<PBGitCommit *> *grouped =
		[self loadCommitsForRevision:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD" ]]];
	XCTAssertEqualObjects([grouped valueForKey:@"subject"],
						  (@[ @"merge topic", @"topic-2", @"topic-1", @"main-2", @"main-1", @"initial commit" ]));
	[self assertCommitsAreUniqueAndChildrenPrecedeParents:grouped];

	[[NSUserDefaults standardUserDefaults] setBool:NO forKey:groupingKey];
	NSArray<PBGitCommit *> *dateOrdered =
		[self loadCommitsForRevision:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD" ]]];
	XCTAssertEqualObjects([dateOrdered valueForKey:@"subject"],
						  (@[ @"merge topic", @"main-2", @"main-1", @"topic-2", @"topic-1", @"initial commit" ]));
	[self assertCommitsAreUniqueAndChildrenPrecedeParents:dateOrdered];
}

- (void)testRevisionListHandlesSimpleAllRangeMissingAndInvalidSpecifications
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"second\n" toPath:@"second.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"second commit" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"third\n" toPath:@"third.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"third commit" error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"tag", @"revision-list-tag", @"HEAD^" ] error:&error]), @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"update-ref", @"refs/remotes/origin/main", @"HEAD" ] error:&error]), @"%@", error);
	[self.repository reloadRefs];

	NSArray<PBGitCommit *> *simple =
		[self loadCommitsForRevision:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD" ]]];
	XCTAssertEqualObjects([simple valueForKey:@"subject"],
						  (@[ @"third commit", @"second commit", @"initial commit" ]));

	NSArray<PBGitCommit *> *all = [self loadCommitsForRevision:PBGitRevSpecifier.allBranchesRevSpec];
	XCTAssertEqual(all.count, (NSUInteger)3);
	[self assertCommitsAreUniqueAndChildrenPrecedeParents:all];

	NSArray<PBGitCommit *> *range =
		[self loadCommitsForRevision:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD~2..HEAD" ]]];
	XCTAssertEqualObjects([range valueForKey:@"subject"], (@[ @"third commit", @"second commit" ]));

	NSArray<PBGitCommit *> *complexObject =
		[self loadCommitsForRevision:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD~1" ]]];
	XCTAssertEqualObjects([complexObject valueForKey:@"subject"], (@[ @"second commit", @"initial commit" ]));

	NSArray<PBGitCommit *> *missing =
		[self loadCommitsForRevision:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"refs/heads/missing" ]]];
	XCTAssertEqual(missing.count, (NSUInteger)0);

	NSArray<PBGitCommit *> *invalid =
		[self loadCommitsForRevision:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"missing..also-missing" ]]];
	XCTAssertEqual(invalid.count, (NSUInteger)0);
}

- (nullable PBGitCommit *)historyCompletionTestHeadCommit
{
	NSError *error = nil;
	GTReference *head = [self.repository.gtRepo headReferenceWithError:&error];
	GTCommit *target = (GTCommit *)[head resolvedTarget];
	XCTAssertNotNil(target, @"%@", error);
	if (!target) return nil;
	return [[PBGitCommit alloc] initWithRepository:self.repository andCommit:target];
}

- (PBGitHistoryList *)idleHistoryListWithParserCommits:(NSArray<PBGitCommit *> *)parserCommits
{
	PBGitHistoryList *history = [[PBGitHistoryList alloc] initWithRepository:self.repository];
	history.projectRevList.commits = [parserCommits mutableCopy];
	[history setCurrentRevList:history.projectRevList];
	[history resetGraphing];
	return history;
}

- (void)waitForGraphQueueToDrain:(NSOperationQueue *)queue
{
	NSPredicate *drained = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		return queue.operationCount == 0;
	}];
	XCTNSPredicateExpectation *expectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:drained object:queue];
	[self waitForExpectations:@[ expectation ] timeout:10.0];
}

- (void)waitForHistoryListToFinish:(PBGitHistoryList *)history
{
	NSPredicate *finished = [NSPredicate predicateWithBlock:^BOOL(__unused id object, __unused NSDictionary *bindings) {
		return !history.isUpdating;
	}];
	XCTNSPredicateExpectation *expectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:finished object:history];
	[self waitForExpectations:@[ expectation ] timeout:10.0];
}

- (void)testHistoryGraphOperationOwnsAnImmutableParserSnapshot
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitHistoryList *history = [self idleHistoryListWithParserCommits:@[ commit ]];
	NSOperationQueue *queue = [history valueForKey:@"graphQueue"];
	queue.suspended = YES;
	PBGitHistoryGrapher *snapshotGrapher = [[PBGitHistoryGrapher alloc]
		initWithBaseCommits:[NSSet set]
			viewAllBranches:YES
					  queue:queue
				   delegate:history];
	[history setValue:snapshotGrapher forKey:@"grapher"];
	NSInvocationOperation *operation = [history operationForCommits:history.projectRevList.commits];
	[queue addOperation:operation];
	[history.projectRevList.commits removeAllObjects];
	queue.suspended = NO;
	[self waitForGraphQueueToDrain:queue];
	[self waitForHistoryListToFinish:history];
	XCTAssertEqualObjects([history.commits valueForKey:@"SHA"], (@[ commit.SHA ]));
	[history cleanup];
}

- (void)testHistoryGrapherPublishesBeforeItsInvocationFinishes
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitHistoryList *history = [self idleHistoryListWithParserCommits:@[ commit ]];
	NSOperationQueue *queue = [history valueForKey:@"graphQueue"];
	PBGitHistoryHeldGrapher *heldGrapher = [[PBGitHistoryHeldGrapher alloc]
		initWithBaseCommits:[NSSet set]
			viewAllBranches:YES
					  queue:queue
				   delegate:history];
	heldGrapher.callbacksDelivered = [self expectationWithDescription:@"real grapher publication and early callback delivered"];
	heldGrapher.releaseGraphing = dispatch_semaphore_create(0);
	[history setValue:heldGrapher forKey:@"grapher"];
	NSInvocationOperation *operation = [history operationForCommits:@[ commit ]];

	@try {
		[queue addOperation:operation];
		[self waitForExpectations:@[ heldGrapher.callbacksDelivered ] timeout:10.0];
		XCTAssertTrue(operation.executing);
		XCTAssertFalse(operation.finished);
		XCTAssertTrue(history.isUpdating, @"The invocation is still executing after its delegate callback");
		XCTAssertEqualObjects([history.commits valueForKey:@"SHA"], (@[ commit.SHA ]));
	} @finally {
		dispatch_semaphore_signal(heldGrapher.releaseGraphing);
	}

	[self waitForGraphQueueToDrain:queue];
	[self waitForHistoryListToFinish:history];
	XCTAssertFalse(history.isUpdating);
	XCTAssertEqual(history.commits.count, (NSUInteger)1);
	[history cleanup];
}

- (void)testHistoryFinishedGraphingClearsTheCurrentEmptySnapshot
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitHistoryList *history = [self idleHistoryListWithParserCommits:@[]];
	history.commits = [NSMutableArray arrayWithObject:commit];
	XCTAssertTrue(history.isUpdating);

	[history finishGraphingForQueue:[history valueForKey:@"graphQueue"] revisionList:history.projectRevList];

	XCTAssertFalse(history.isUpdating);
	XCTAssertEqual(history.commits.count, (NSUInteger)0);
	XCTAssertFalse([[history valueForKey:@"resetCommits"] boolValue]);
	[history cleanup];
}

- (void)testHistoryParserFailureFinishesAndClearsTheOldSnapshot
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitHistoryList *history = [[PBGitHistoryList alloc] initWithRepository:self.repository];
	history.commits = [NSMutableArray arrayWithObject:commit];
	history.projectRevList = [[PBGitRevListEnumeratorFailureStub alloc]
		initWithRepository:self.repository
					   rev:[PBGitRevSpecifier allBranchesRevSpec]
			   shouldGraph:NO];

	PBGitRevSpecifier *revision = self.repository.headRef;
	XCTAssertNotNil(revision);
	[history updateProjectHistoryForRev:revision];
	XCTAssertTrue(history.isUpdating);
	[self waitForHistoryListToFinish:history];

	XCTAssertEqual(history.commits.count, (NSUInteger)0);
	XCTAssertFalse(history.projectRevList.isParsing);
	[history cleanup];
}

- (PBGitHistoryHeldGrapher *)heldGrapherForHistory:(PBGitHistoryList *)history beforePublication:(BOOL)beforePublication
{
	PBGitHistoryHeldGrapher *heldGrapher = [[PBGitHistoryHeldGrapher alloc]
		initWithBaseCommits:[NSSet set]
			viewAllBranches:YES
					  queue:[history valueForKey:@"graphQueue"]
				   delegate:history];
	heldGrapher.callbacksDelivered = [self expectationWithDescription:@"held graph invocation reached its controlled boundary"];
	heldGrapher.releaseGraphing = dispatch_semaphore_create(0);
	heldGrapher.holdsBeforePublication = beforePublication;
	[history setValue:heldGrapher forKey:@"grapher"];
	return heldGrapher;
}

- (XCTestExpectation *)completionReceiptForGraphOperation:(NSOperation *)operation
{
	XCTestExpectation *receipt = [self expectationWithDescription:@"actual graph operation completion delivered on main"];
	dispatch_block_t originalCompletion = operation.completionBlock;
	operation.completionBlock = ^{
		if (originalCompletion) originalCompletion();
		// The production completion enqueues its main callback first. This
		// receipt observes that delivery rather than polling or sleeping.
		dispatch_async(dispatch_get_main_queue(), ^{
			[receipt fulfill];
		});
	};
	return receipt;
}

- (void)testSupersededGraphQueueCompletionCannotFinishTheCurrentLoad
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitHistoryList *history = [self idleHistoryListWithParserCommits:@[ commit ]];
	NSOperationQueue *oldQueue = [history valueForKey:@"graphQueue"];
	PBGitHistoryHeldGrapher *heldGrapher = [self heldGrapherForHistory:history beforePublication:NO];
	NSInvocationOperation *oldOperation = [history operationForCommits:@[ commit ]];
	XCTestExpectation *oldCompletion = [self completionReceiptForGraphOperation:oldOperation];

	@try {
		[oldQueue addOperation:oldOperation];
		[self waitForExpectations:@[ heldGrapher.callbacksDelivered ] timeout:10.0];
		[history resetGraphing];
		XCTAssertNotEqual([history valueForKey:@"graphQueue"], oldQueue);
	} @finally {
		dispatch_semaphore_signal(heldGrapher.releaseGraphing);
	}
	[self waitForExpectations:@[ oldCompletion ] timeout:10.0];
	XCTAssertTrue(history.isUpdating, @"An old invocation cannot finish a new, otherwise idle graph generation");

	NSOperationQueue *currentQueue = [history valueForKey:@"graphQueue"];
	[currentQueue addOperation:[history operationForCommits:@[ commit ]]];
	[self waitForHistoryListToFinish:history];
	XCTAssertEqualObjects([history.commits valueForKey:@"SHA"], (@[ commit.SHA ]));
	[history cleanup];
}

- (void)testSupersededGraphParserCompletionCannotFinishTheCurrentLoad
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitHistoryList *history = [self idleHistoryListWithParserCommits:@[ commit ]];
	NSOperationQueue *queue = [history valueForKey:@"graphQueue"];
	PBGitHistoryHeldGrapher *heldGrapher = [self heldGrapherForHistory:history beforePublication:NO];
	NSInvocationOperation *oldOperation = [history operationForCommits:@[ commit ]];
	XCTestExpectation *oldCompletion = [self completionReceiptForGraphOperation:oldOperation];
	PBGitRevList *newParser = [[PBGitRevList alloc] initWithRepository:self.repository
																   rev:PBGitRevSpecifier.allBranchesRevSpec
														   shouldGraph:NO];
	newParser.commits = [NSMutableArray arrayWithObject:commit];

	@try {
		[queue addOperation:oldOperation];
		[self waitForExpectations:@[ heldGrapher.callbacksDelivered ] timeout:10.0];
		[history setCurrentRevList:newParser];
	} @finally {
		dispatch_semaphore_signal(heldGrapher.releaseGraphing);
	}
	[self waitForExpectations:@[ oldCompletion ] timeout:10.0];
	XCTAssertTrue(history.isUpdating, @"The queue alone does not identify the active parser source");

	PBGitHistoryGrapher *currentGrapher = [[PBGitHistoryGrapher alloc] initWithBaseCommits:[NSSet set]
																		   viewAllBranches:YES
																					 queue:queue
																				  delegate:history];
	[history setValue:currentGrapher forKey:@"grapher"];
	[queue addOperation:[history operationForCommits:@[ commit ]]];
	[self waitForHistoryListToFinish:history];
	XCTAssertEqual(history.commits.count, (NSUInteger)1);
	[history cleanup];
}

- (void)testHistoryCleanupRejectsLateGraphPublicationAndCompletion
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitHistoryList *history = [self idleHistoryListWithParserCommits:@[ commit ]];
	NSOperationQueue *queue = [history valueForKey:@"graphQueue"];
	PBGitHistoryHeldGrapher *heldGrapher = [self heldGrapherForHistory:history beforePublication:YES];
	NSInvocationOperation *operation = [history operationForCommits:@[ commit ]];
	XCTestExpectation *completion = [self completionReceiptForGraphOperation:operation];

	@try {
		[queue addOperation:operation];
		[self waitForExpectations:@[ heldGrapher.callbacksDelivered ] timeout:10.0];
		XCTAssertEqual(history.commits.count, (NSUInteger)0);
		[history cleanup];
		XCTAssertNil([history valueForKey:@"currentRevList"]);
		XCTAssertNil([history valueForKey:@"graphQueue"]);
	} @finally {
		dispatch_semaphore_signal(heldGrapher.releaseGraphing);
	}
	[self waitForExpectations:@[ completion ] timeout:10.0];
	XCTAssertEqual(history.commits.count, (NSUInteger)0, @"Closing a history list invalidates queued publications");
	XCTAssertTrue(history.isUpdating, @"A late completion must not mutate the invalidated load's state");
}

- (void)testCancelledQueuedGraphOperationFinishesWithoutReplacingTheSnapshot
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitHistoryList *history = [self idleHistoryListWithParserCommits:@[ commit ]];
	NSMutableArray *previousSnapshot = [NSMutableArray arrayWithObject:commit];
	history.commits = previousSnapshot;
	NSOperationQueue *queue = [history valueForKey:@"graphQueue"];
	queue.suspended = YES;
	NSInvocationOperation *operation = [history operationForCommits:@[ commit ]];
	XCTestExpectation *completion = [self completionReceiptForGraphOperation:operation];
	[queue addOperation:operation];
	[operation cancel];
	queue.suspended = NO;

	[self waitForExpectations:@[ completion ] timeout:10.0];
	XCTAssertTrue(operation.finished);
	XCTAssertTrue(operation.cancelled);
	XCTAssertFalse(history.isUpdating);
	XCTAssertEqual(history.commits, previousSnapshot, @"Cancelled graph work publishes no replacement data");
	[history cleanup];
}

- (void)testReusedProjectParserCompletionFinishesItsCurrentGraphQueue
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitRevSpecifier *revision = self.repository.headRef;
	XCTAssertNotNil(revision);
	if (!revision) return;
	PBGitHistoryPausedQueues *history = [[PBGitHistoryPausedQueues alloc] initWithRepository:self.repository];
	PBGitHistoryControlledRevList *sharedParser = [[PBGitHistoryControlledRevList alloc]
		initWithRepository:self.repository
					   rev:PBGitRevSpecifier.allBranchesRevSpec
			   shouldGraph:NO];
	history.projectRevList = sharedParser;
	[history updateProjectHistoryForRev:revision];
	NSOperationQueue *originalQueue = [history valueForKey:@"graphQueue"];
	sharedParser.commits = [NSMutableArray arrayWithObject:commit];

	PBGitRevList *temporaryParser = [[PBGitRevList alloc]
		initWithRepository:self.repository
					   rev:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD~0" ]]
			   shouldGraph:YES];
	[history setCurrentRevList:temporaryParser];
	[history resetGraphing];
	[history updateProjectHistoryForRev:revision];
	NSOperationQueue *currentQueue = [history valueForKey:@"graphQueue"];
	XCTAssertNotEqual(currentQueue, originalQueue);
	XCTAssertEqual([history valueForKey:@"currentRevList"], sharedParser);
	XCTAssertTrue(sharedParser.isParsing);
	XCTAssertEqual(currentQueue.operations.count, (NSUInteger)1);
	NSOperation *graphOperation = currentQueue.operations.firstObject;
	XCTestExpectation *graphCompletion = [self completionReceiptForGraphOperation:graphOperation];
	currentQueue.suspended = NO;
	[self waitForExpectations:@[ graphCompletion ] timeout:10.0];
	XCTAssertTrue(history.isUpdating, @"Graph completion must wait for parsing even after all graph work finished");
	XCTAssertTrue(sharedParser.isParsing);

	[sharedParser completeTestLoad];
	[self waitForHistoryListToFinish:history];
	XCTAssertFalse(sharedParser.isParsing);
	XCTAssertEqualObjects([history.commits valueForKey:@"SHA"], (@[ commit.SHA ]));
	[history cleanup];
}

- (void)testOldParserLoadCompletionAndUnsourcedCallbackCannotFinishANewLoad
{
	PBGitCommit *commit = [self historyCompletionTestHeadCommit];
	if (!commit) return;
	PBGitRevSpecifier *revision = self.repository.headRef;
	XCTAssertNotNil(revision);
	if (!revision) return;
	PBGitHistoryPausedQueues *history = [[PBGitHistoryPausedQueues alloc] initWithRepository:self.repository];
	PBGitHistoryControlledRevList *oldParser = [[PBGitHistoryControlledRevList alloc]
		initWithRepository:self.repository
					   rev:PBGitRevSpecifier.allBranchesRevSpec
			   shouldGraph:NO];
	history.projectRevList = oldParser;
	[history updateProjectHistoryForRev:revision];
	PBGitRevList *currentParser = [[PBGitRevList alloc]
		initWithRepository:self.repository
					   rev:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD~0" ]]
			   shouldGraph:YES];
	currentParser.commits = [NSMutableArray array];
	[history setCurrentRevList:currentParser];
	[history resetGraphing];

	[oldParser completeTestLoad];
	XCTestExpectation *parserCompletionDelivered = [self expectationWithDescription:@"old parser's main completion delivered"];
	dispatch_async(dispatch_get_main_queue(), ^{
		[parserCompletionDelivered fulfill];
	});
	[self waitForExpectations:@[ parserCompletionDelivered ] timeout:10.0];
	XCTAssertTrue(history.isUpdating);
	[history finishedGraphing];
	XCTAssertTrue(history.isUpdating, @"A callback without a source token cannot settle another load");

	NSOperationQueue *queue = [history valueForKey:@"graphQueue"];
	[queue addOperation:[history operationForCommits:@[]]];
	queue.suspended = NO;
	[self waitForHistoryListToFinish:history];
	XCTAssertEqual(history.commits.count, (NSUInteger)0);
	[history cleanup];
}

- (void)testFinishedQueueMembersDoNotBlockSettlementButUnfinishedMembersDo
{
	PBGitHistoryList *history = [self idleHistoryListWithParserCommits:@[]];
	PBGitHistoryQueueMembershipProbe *queue = [PBGitHistoryQueueMembershipProbe new];
	NSBlockOperation *finished = [NSBlockOperation blockOperationWithBlock:^{
	}];
	NSBlockOperation *pending = [NSBlockOperation blockOperationWithBlock:^{
	}];
	[finished start];
	queue.testOperations = @[ finished, pending ];
	[history setValue:queue forKey:@"graphQueue"];

	[history finishGraphingForQueue:nil revisionList:history.projectRevList];
	[history finishGraphingForQueue:queue revisionList:nil];
	[history finishGraphingForQueue:queue revisionList:history.projectRevList];
	XCTAssertTrue(history.isUpdating);
	[pending start];
	[history finishGraphingForQueue:queue revisionList:history.projectRevList];
	XCTAssertFalse(history.isUpdating, @"Finished members do not represent pending graph work");
	XCTAssertEqual(queue.operations.count, (NSUInteger)2);
	XCTAssertEqual(history.commits.count, (NSUInteger)0);
	[history cleanup];
}

- (void)testNormalHistoryLoadPublishesEveryCommitOnce
{
	NSError *error = nil;
	for (NSUInteger index = 0; index < 4; index++) {
		NSString *path = [NSString stringWithFormat:@"history-%lu.txt", (unsigned long)index];
		XCTAssertTrue([self.fixture writeText:path toPath:path error:&error], @"%@", error);
		XCTAssertTrue([self.fixture commitAllWithMessage:path error:&error], @"%@", error);
	}
	NSString *expectedText = [self.fixture git:@[ @"rev-list", @"--count", @"HEAD" ] error:&error];
	NSUInteger expectedCount = expectedText.integerValue;

	[self.repository reloadRefs];
	[self.repository readCurrentBranch];
	[self waitForHistoryUpdate];

	NSArray<PBGitCommit *> *commits = self.repository.revisionList.commits;
	NSSet<NSString *> *uniqueSHAs = [NSSet setWithArray:[commits valueForKey:@"SHA"]];
	XCTAssertEqual(commits.count, expectedCount);
	XCTAssertEqual(uniqueSHAs.count, expectedCount);
}

- (void)testRapidHistoryRefreshKeepsAUniqueNonemptySnapshot
{
	NSError *error = nil;
	for (NSUInteger index = 0; index < 12; index++) {
		NSString *path = [NSString stringWithFormat:@"rapid-history-%lu.txt", (unsigned long)index];
		XCTAssertTrue([self.fixture writeText:path toPath:path error:&error], @"%@", error);
		XCTAssertTrue([self.fixture commitAllWithMessage:path error:&error], @"%@", error);
	}
	NSUInteger expectedCount = [[self.fixture git:@[ @"rev-list", @"--count", @"HEAD" ] error:&error] integerValue];
	[self.repository reloadRefs];
	[self.repository readCurrentBranch];
	[self waitForHistoryUpdate];

	PBGitHistoryList *history = self.repository.revisionList;
	XCTAssertEqual(history.commits.count, expectedCount);
	NSMutableArray<NSNumber *> *publishedCounts = [NSMutableArray array];
	__weak PBGitHistoryList *weakHistory = history;
	id<MAKVOObservation> observation = [history addObserver:self
													keyPath:@"commits"
													options:0
													  block:^(__unused MAKVONotification *notification) {
														  [publishedCounts addObject:@(weakHistory.commits.count)];
													  }];

	[self.repository forceUpdateRevisions];
	XCTAssertEqual(history.commits.count, expectedCount, @"Refresh should retain the previous snapshot until replacement data is ready");
	[self.repository forceUpdateRevisions];
	[self waitForHistoryUpdate];
	[observation remove];

	NSArray<PBGitCommit *> *commits = history.commits;
	NSSet<NSString *> *uniqueSHAs = [NSSet setWithArray:[commits valueForKey:@"SHA"]];
	XCTAssertFalse([publishedCounts containsObject:@0], @"A nonempty refresh should not flash an empty commit list");
	XCTAssertEqual(commits.count, expectedCount);
	XCTAssertEqual(uniqueSHAs.count, expectedCount);
}

- (void)testSelectingComplexRevisionKeepsSharedProjectHistoryLoadAlive
{
	PBGitHistoryList *history = [[PBGitHistoryList alloc] initWithRepository:self.repository];
	PBGitRevList *projectRevisionList = [history valueForKey:@"projectRevList"];
	NSOperationQueue *projectQueue = [projectRevisionList valueForKey:@"operationQueue"];
	projectQueue.suspended = YES;
	[history setCurrentRevList:projectRevisionList];
	[projectRevisionList loadRevisionsWithCompletionBlock:nil];
	NSUInteger activeGeneration = [[projectRevisionList valueForKey:@"loadGeneration"] unsignedIntegerValue];

	PBGitRevList *complexRevisionList = [[PBGitRevList alloc]
		initWithRepository:self.repository
					   rev:[[PBGitRevSpecifier alloc] initWithParameters:@[ @"HEAD~0" ]]
			   shouldGraph:YES];
	[history setCurrentRevList:complexRevisionList];

	XCTAssertEqual([[projectRevisionList valueForKey:@"loadGeneration"] unsignedIntegerValue], activeGeneration);

	[history cleanup];
	projectQueue.suspended = NO;
	[projectQueue waitUntilAllOperationsAreFinished];
}

- (void)testCleanupCancelsActiveSharedProjectHistoryLoad
{
	PBGitHistoryList *history = [[PBGitHistoryList alloc] initWithRepository:self.repository];
	PBGitRevList *projectRevisionList = [history valueForKey:@"projectRevList"];
	NSOperationQueue *projectQueue = [projectRevisionList valueForKey:@"operationQueue"];
	projectQueue.suspended = YES;
	[history setCurrentRevList:projectRevisionList];
	[projectRevisionList loadRevisionsWithCompletionBlock:nil];
	NSUInteger activeGeneration = [[projectRevisionList valueForKey:@"loadGeneration"] unsignedIntegerValue];

	[history cleanup];
	XCTAssertGreaterThan([[projectRevisionList valueForKey:@"loadGeneration"] unsignedIntegerValue], activeGeneration,
						 @"History cleanup must cancel the active shared project revision load");
	projectQueue.suspended = NO;
	[projectQueue waitUntilAllOperationsAreFinished];
}

- (void)testUnchangedSymlinkRenameUsesRenameMetadata
{
	NSError *error = nil;
	NSString *oldPath = [self.fixture.path stringByAppendingPathComponent:@"linked.json"];
	NSString *newPath = [self.fixture.path stringByAppendingPathComponent:@"moved-link.json"];
	XCTAssertTrue([[NSFileManager defaultManager] createSymbolicLinkAtPath:oldPath withDestinationPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"add symlink" error:&error], @"%@", error);
	XCTAssertTrue([[NSFileManager defaultManager] moveItemAtPath:oldPath toPath:newPath error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"rename symlink" error:&error], @"%@", error);

	NSString *diff = [self.fixture git:@[ @"diff", @"--find-renames", @"--no-ext-diff", @"HEAD^", @"HEAD" ] error:&error];
	XCTAssertNotNil(diff, @"%@", error);
	XCTAssertTrue([diff containsString:@"similarity index 100%"]);
	XCTAssertTrue([diff containsString:@"rename from linked.json"]);
	XCTAssertTrue([diff containsString:@"rename to moved-link.json"]);
	XCTAssertFalse([diff containsString:@"deleted file mode"]);
	XCTAssertFalse([diff containsString:@"new file mode"]);

	PBNativeContentView *view = [[PBNativeContentView alloc] initWithFrame:NSMakeRect(0, 0, 500, 300)];
	NSArray<NSString *> *lines = [diff componentsSeparatedByString:@"\n"];
	XCTAssertEqualObjects([view pathForDiffHeaderAtIndex:0 lines:lines], @"moved-link.json");
}

- (void)testConfiguredRelativeHooksPathRunsExecutablePreCommitHook
{
	NSError *error = nil;
	NSString *marker = @"configured pre-commit hook ran";
	NSString *hook = [NSString stringWithFormat:@"#!/bin/sh\nprintf '%@\\n'\nexit 23\n", marker];
	XCTAssertTrue([self.fixture writeText:hook toPath:@".githooks/pre-commit" error:&error], @"%@", error);
	NSString *hookPath = [self.fixture.path stringByAppendingPathComponent:@".githooks/pre-commit"];
	NSDictionary *attributes = @{NSFilePosixPermissions : @0755};
	XCTAssertTrue([[NSFileManager defaultManager] setAttributes:attributes ofItemAtPath:hookPath error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"core.hooksPath", @".githooks" ] error:&error]), @"%@", error);
	self.repository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);
	XCTAssertTrue([self.repository hookExists:@"pre-commit"]);

	NSError *hookError = nil;
	XCTAssertFalse([self.repository executeHook:@"pre-commit" error:&hookError]);
	XCTAssertEqualObjects(hookError.userInfo[PBHookNameErrorKey], @"pre-commit");
	NSError *taskError = hookError.userInfo[NSUnderlyingErrorKey];
	XCTAssertEqualObjects(taskError.userInfo[PBTaskTerminationStatusKey], @23);
	XCTAssertTrue([taskError.userInfo[PBTaskTerminationOutputKey] containsString:marker]);
	XCTAssertTrue([hookError.localizedFailureReason containsString:marker]);

	NSString *silentHook = @"#!/bin/sh\nexit 24\n";
	XCTAssertTrue([self.fixture writeText:silentHook toPath:@".githooks/gitx-silent" error:&error], @"%@", error);
	NSString *silentHookPath = [self.fixture.path stringByAppendingPathComponent:@".githooks/gitx-silent"];
	XCTAssertTrue([[NSFileManager defaultManager] setAttributes:attributes ofItemAtPath:silentHookPath error:&error], @"%@", error);
	NSError *silentHookError = nil;
	XCTAssertFalse([self.repository executeHook:@"gitx-silent" error:&silentHookError]);
	XCTAssertEqualObjects(silentHookError.localizedFailureReason, @"The gitx-silent hook reported an error.");
	NSError *silentTaskError = silentHookError.userInfo[NSUnderlyingErrorKey];
	XCTAssertEqualObjects(silentTaskError.userInfo[PBTaskTerminationStatusKey], @24);
	XCTAssertEqualObjects(silentTaskError.userInfo[PBTaskTerminationOutputKey], @"");

	XCTAssertNotNil(([self.fixture git:@[ @"config", @"core.hooksPath", @"/dev/null" ] error:&error]), @"%@", error);
	XCTAssertFalse([self.repository hookExists:@"pre-commit"]);
	NSError *disabledHookError = nil;
	XCTAssertTrue([self.repository executeHook:@"pre-commit" error:&disabledHookError]);
	XCTAssertNil(disabledHookError);

	PBRepositoryWithoutConfiguration *repositoryWithoutConfiguration =
		[[PBRepositoryWithoutConfiguration alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path]
														error:&error];
	XCTAssertNotNil(repositoryWithoutConfiguration, @"%@", error);
	repositoryWithoutConfiguration.retainedGitURL = repositoryWithoutConfiguration.gitURL;
	repositoryWithoutConfiguration.hidesGitRepository = YES;
	XCTAssertEqualObjects(
		[repositoryWithoutConfiguration pathForHook:@"pre-commit"],
		[repositoryWithoutConfiguration.gitURL.path stringByAppendingPathComponent:@"hooks/pre-commit"]);
}

- (void)testHeadCommitAncestryAndBranchFilterBoundaries
{
	NSError *error = nil;
	NSString *initialSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(initialSHA, @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"second\n" toPath:@"second.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"second commit" error:&error], @"%@", error);

	[self.repository reloadRefs];
	[self.repository readCurrentBranch];
	[self waitForHistoryUpdate];

	PBGitCommit *head = self.repository.headCommit;
	PBGitCommit *initialCommit = nil;
	for (PBGitCommit *commit in self.repository.revisionList.projectCommits) {
		if ([commit.SHA isEqualToString:initialSHA]) {
			initialCommit = commit;
			break;
		}
	}
	GTOID *initialOID = initialCommit.OID;
	XCTAssertNotNil(head);
	XCTAssertNotNil(initialOID);
	XCTAssertTrue([self.repository isOIDOnSameBranch:head.OID asOID:initialOID]);
	XCTAssertTrue([self.repository isOIDOnSameBranch:head.OID asOID:head.OID]);
	XCTAssertFalse([self.repository isOIDOnSameBranch:nil asOID:head.OID]);
	XCTAssertTrue([self.repository isOIDOnHeadBranch:initialOID]);
	XCTAssertFalse([self.repository isOIDOnHeadBranch:nil]);
	XCTAssertTrue([self.repository isRefOnHeadBranch:self.repository.headRef.ref]);
	XCTAssertFalse([self.repository isRefOnHeadBranch:nil]);
	XCTAssertNil([self.repository OIDForRef:nil]);
	XCTAssertNil([self.repository commitForRef:nil]);
	XCTAssertNil([self.repository commitForOID:nil]);

	self.repository.currentBranchFilter = kGitXAllBranchesFilter;
	self.repository.currentBranchFilter = kGitXSelectedBranchFilter;
	self.repository.hasChanged = NO;
	[self.repository lazyReload];
	self.repository.hasChanged = YES;
	[self.repository lazyReload];
}

- (void)testSelectedBranchBaseCommitsUseTheCurrentBranchTip
{
	[self.repository readCurrentBranch];
	self.repository.currentBranchFilter = kGitXSelectedBranchFilter;
	GTOID *expectedOID = [self.repository OIDForRef:self.repository.currentBranch.ref];
	XCTAssertNotNil(expectedOID);

	PBGitHistoryList *history = [[PBGitHistoryList alloc] initWithRepository:self.repository];
	XCTAssertEqualObjects([history baseCommits], [NSSet setWithObject:expectedOID]);
	[history cleanup];
}

- (void)testRemoteBranchBaseCommitsIncludeOnlyTheSelectedRemotesTrackingRefs
{
	NSError *error = nil;
	NSString *headSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(headSHA, @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"origin main\n" toPath:@"origin-main.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"origin main" error:&error], @"%@", error);
	NSString *originMainSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(originMainSHA, @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"origin topic\n" toPath:@"origin-topic.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"origin topic" error:&error], @"%@", error);
	NSString *originTopicSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(originTopicSHA, @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"reset", @"--hard", @"--quiet", headSHA ] error:&error]), @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"update-ref", @"refs/remotes/origin/main", originMainSHA ] error:&error]), @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"update-ref", @"refs/remotes/origin/topic", originTopicSHA ] error:&error]), @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"update-ref", @"refs/remotes/upstream/main", headSHA ] error:&error]), @"%@", error);
	[self.repository reloadRefs];
	self.repository.currentBranch = [[PBGitRevSpecifier alloc]
		initWithRef:[PBGitRef refFromString:@"refs/remotes/origin/main"]];
	self.repository.currentBranchFilter = kGitXLocalRemoteBranchesFilter;
	GTOID *originMainOID = [self.repository OIDForRef:self.repository.currentBranch.ref];
	GTOID *originTopicOID = [self.repository OIDForRef:[PBGitRef refFromString:@"refs/remotes/origin/topic"]];
	GTOID *upstreamMainOID = [self.repository OIDForRef:[PBGitRef refFromString:@"refs/remotes/upstream/main"]];
	XCTAssertNotNil(originMainOID);
	XCTAssertNotNil(originTopicOID);
	XCTAssertNotNil(upstreamMainOID);
	XCTAssertNotEqualObjects(originMainOID, originTopicOID);
	XCTAssertNotEqualObjects(originMainOID, upstreamMainOID);
	NSSet<GTOID *> *expectedOIDs = [NSSet setWithObjects:originMainOID, originTopicOID, nil];

	PBGitHistoryList *history = [[PBGitHistoryList alloc] initWithRepository:self.repository];
	XCTAssertEqualObjects([history baseCommits], expectedOIDs);
	[history cleanup];
}

- (void)testStashLifecycleAndNewIgnoreFile
{
	NSError *error = nil;
	XCTAssertEqual(self.repository.stashes.count, (NSUInteger)0);
	XCTAssertNil([self.repository stashForRef:[PBGitRef refFromString:@"refs/stash@{0}"]]);

	XCTAssertTrue([self.fixture writeText:@"working change\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.repository stashSave:&error], @"%@", error);
	PBGitStash *stash = self.repository.stashes.firstObject;
	XCTAssertNotNil(stash);
	XCTAssertTrue([[self.repository stashForRef:stash.ref].ref isEqualToRef:stash.ref]);
	XCTAssertTrue([self.repository stashApply:stash error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"reset", @"--hard", @"--quiet", @"HEAD" ] error:&error]), @"%@", error);
	XCTAssertTrue([self.repository stashPop:stash error:&error], @"%@", error);
	XCTAssertEqual(self.repository.stashes.count, (NSUInteger)0);

	XCTAssertNotNil(([self.fixture git:@[ @"reset", @"--hard", @"--quiet", @"HEAD" ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"staged change\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"add", @"tracked.txt" ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"unstaged\n" toPath:@"untracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.repository stashSaveWithKeepIndex:YES error:&error], @"%@", error);
	stash = self.repository.stashes.firstObject;
	XCTAssertNotNil(stash);
	XCTAssertTrue([self.repository stashDrop:stash error:&error], @"%@", error);
	XCTAssertEqual(self.repository.stashes.count, (NSUInteger)0);

	NSArray<NSString *> *ignoredPaths = @[ @"build/", @"*.temporary" ];
	XCTAssertTrue([self.repository ignoreFilePaths:ignoredPaths error:&error], @"%@", error);
	NSString *ignoreContents = [NSString stringWithContentsOfFile:self.repository.gitIgnoreFilename
														 encoding:NSUTF8StringEncoding
															error:&error];
	XCTAssertEqualObjects(ignoreContents, [ignoredPaths componentsJoinedByString:@"\n"]);
}

- (void)testRemoteTrackingFetchPullAndDeletionWorkflows
{
	NSError *error = nil;
	NSString *remotePath = [self.fixture.path stringByAppendingString:@"-workflow-remote.git"];
	@try {
		PBGitRef *main = self.repository.headRef.ref;
		NSError *missingTrackingError = nil;
		XCTAssertNil([self.repository remoteRefForBranch:main error:&missingTrackingError]);
		XCTAssertNotNil(missingTrackingError);

		XCTAssertNotNil(([self.fixture git:@[ @"init", @"--bare", @"--quiet", remotePath ] error:&error]), @"%@", error);
		XCTAssertTrue([self.repository addRemote:@"origin" withURL:remotePath error:&error], @"%@", error);
		XCTAssertNotNil(([self.fixture git:@[ @"push", @"--quiet", @"--set-upstream", @"origin", @"main" ] error:&error]), @"%@", error);
		[self.repository reloadRefs];

		PBGitRef *tracking = [self.repository remoteRefForBranch:main error:&error];
		XCTAssertEqualObjects(tracking.ref, @"refs/remotes/origin/main");
		XCTAssertEqualObjects([self.repository remoteRefForBranch:tracking error:&error].ref, @"refs/remotes/origin");
		XCTAssertTrue([self.repository fetchRemoteForRef:nil error:&error], @"%@", error);
		XCTAssertTrue([self.repository fetchRemoteForRef:main error:&error], @"%@", error);
		XCTAssertTrue([self.repository pullBranch:main fromRemote:nil rebase:NO error:&error], @"%@", error);
		XCTAssertTrue([self.repository pullBranch:main fromRemote:tracking.remoteRef rebase:YES error:&error], @"%@", error);

		PBGitRef *remote = [PBGitRef refFromString:@"refs/remotes/origin"];
		XCTAssertTrue([self.repository deleteRemote:remote error:&error], @"%@", error);
		XCTAssertFalse(self.repository.hasRemotes);
		XCTAssertFalse([self.repository deleteRemote:main error:&error]);
		XCTAssertFalse([self.repository deleteRemote:nil error:&error]);
	} @finally {
		[[NSFileManager defaultManager] removeItemAtPath:remotePath error:nil];
	}
}

- (void)testCheckoutFilesMergeAndExpectedMutationFailures
{
	NSError *error = nil;
	XCTAssertTrue([self.repository createBranch:@"topic" atRefish:self.repository.headRef.ref error:&error], @"%@", error);
	PBGitRef *topic = [self.repository refForName:@"topic"];
	XCTAssertTrue([self.repository checkoutRefish:topic error:&error], @"%@", error);
	XCTAssertEqualObjects(self.repository.headRef.ref.branchName, @"topic");

	XCTAssertTrue([self.fixture writeText:@"topic work\n" toPath:@"topic.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"topic work" error:&error], @"%@", error);
	PBGitRef *main = [self.repository refForName:@"main"];
	XCTAssertTrue([self.repository checkoutRefish:main error:&error], @"%@", error);
	XCTAssertTrue([self.repository mergeWithRefish:topic error:&error], @"%@", error);
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[self.fixture.path stringByAppendingPathComponent:@"topic.txt"]]);

	XCTAssertTrue([self.fixture writeText:@"local edit\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.repository checkoutFiles:@[ @"tracked.txt" ] fromRefish:self.repository.headRef.ref error:&error], @"%@", error);
	XCTAssertFalse([self.repository checkoutFiles:@[] fromRefish:self.repository.headRef.ref error:&error]);
	XCTAssertFalse([self.repository checkoutFiles:nil fromRefish:self.repository.headRef.ref error:&error]);
	XCTAssertFalse([self.repository cherryPickRefish:nil error:&error]);
	XCTAssertFalse([self.repository resetRefish:GTRepositoryResetTypeHard to:nil error:&error]);
	XCTAssertFalse([self.repository createBranch:nil atRefish:self.repository.headRef.ref error:&error]);
	XCTAssertFalse([self.repository createBranch:@"missing-target" atRefish:nil error:&error]);
	XCTAssertFalse([self.repository createTag:nil message:@"" atRefish:self.repository.headRef.ref error:&error]);
	XCTAssertFalse([self.repository deleteRef:nil error:&error]);

	NSError *checkoutError = nil;
	PBGitRef *missing = [PBGitRef refFromString:@"refs/heads/does-not-exist"];
	XCTAssertFalse([self.repository checkoutRefish:missing error:&checkoutError]);
	XCTAssertNotNil(checkoutError);

	error = nil;
	XCTAssertTrue([self.repository createTag:@"checkout-point" message:@"" atRefish:self.repository.headRef.ref error:&error], @"%@", error);
	PBGitRef *tag = [self.repository refForName:@"checkout-point"];
	XCTAssertTrue([self.repository checkoutRefish:tag error:&error], @"%@", error);
	XCTAssertEqualObjects(self.repository.headRef.simpleRef, @"HEAD");
}

- (void)testCherryPickResetAndRebaseWorkflows
{
	NSError *error = nil;
	NSString *initialSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"-b", @"cherry-source" ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"cherry\n" toPath:@"cherry.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"cherry source" error:&error], @"%@", error);
	NSString *cherrySHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"main" ] error:&error]), @"%@", error);
	[self.repository reloadRefs];

	PBGitRef *cherry = [PBGitRef refFromString:@"refs/heads/cherry-source"];
	XCTAssertTrue([self.repository cherryPickRefish:cherry error:&error], @"%@", error);
	PBGitRef *initial = [PBGitRef refFromString:initialSHA];
	XCTAssertTrue([self.repository resetRefish:GTRepositoryResetTypeSoft to:initial error:&error], @"%@", error);
	PBGitRef *cherryCommit = [PBGitRef refFromString:cherrySHA];
	XCTAssertTrue([self.repository resetRefish:GTRepositoryResetTypeMixed to:cherryCommit error:&error], @"%@", error);
	XCTAssertTrue([self.repository resetRefish:GTRepositoryResetTypeHard to:initial error:&error], @"%@", error);

	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"-B", @"main", initialSHA ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"upstream\n" toPath:@"upstream.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"upstream" error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"checkout", @"--quiet", @"-B", @"rebasing", initialSHA ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"topic\n" toPath:@"rebasing.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"rebasing" error:&error], @"%@", error);
	[self.repository reloadRefs];
	PBGitRef *main = [self.repository refForName:@"main"];
	XCTAssertTrue([self.repository rebaseBranch:nil onRefish:main error:&error], @"%@", error);
}

- (void)testDiffReferenceUpdateMissingSubmoduleAndSuccessfulHookOutput
{
	NSError *error = nil;
	NSString *initialSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertTrue([self.fixture writeText:@"second line\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"second" error:&error], @"%@", error);
	[self.repository reloadRefs];
	[self.repository readCurrentBranch];
	[self waitForHistoryUpdate];

	PBGitCommit *head = self.repository.headCommit;
	PBGitCommit *initial = nil;
	for (PBGitCommit *commit in self.repository.revisionList.projectCommits) {
		if ([commit.SHA isEqualToString:initialSHA]) {
			initial = commit;
			break;
		}
	}
	XCTAssertNotNil(head);
	XCTAssertNotNil(initial);
	if (head == nil || initial == nil) {
		XCTFail(@"Expected both initial and HEAD commits before testing the diff");
		return;
	}
	NSString *diff = [self.repository performDiff:initial against:head forFiles:@[ @"tracked.txt" ]];
	XCTAssertTrue([diff containsString:@"tracked.txt"]);
	XCTAssertEqualObjects([self.repository performDiff:head against:nil forFiles:nil], @"");

	XCTAssertTrue([self.repository createBranch:@"movable" atRefish:initial error:&error], @"%@", error);
	PBGitRef *movable = [self.repository refForName:@"movable"];
	XCTAssertTrue([self.repository updateReference:movable toPointAtCommit:head error:&error], @"%@", error);
	NSString *movedSHA = [[self.fixture git:@[ @"rev-parse", @"refs/heads/movable" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertEqualObjects(movedSHA, head.SHA);

	NSError *submoduleError = nil;
	XCTAssertNil([self.repository submoduleAtPath:@"Missing/Child" error:&submoduleError]);
	XCTAssertNotNil(submoduleError);

	NSString *hook = @"#!/bin/sh\nprintf 'hook:%s' \"$1\"\n";
	XCTAssertTrue([self.fixture writeText:hook toPath:@".git/hooks/gitx-success" error:&error], @"%@", error);
	NSString *hookPath = [self.fixture.path stringByAppendingPathComponent:@".git/hooks/gitx-success"];
	XCTAssertTrue([[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions : @0755}
												   ofItemAtPath:hookPath
														  error:&error],
				  @"%@", error);
	NSString *output = nil;
	XCTAssertTrue([self.repository executeHook:@"gitx-success" arguments:@[ @"argument" ] output:&output error:&error], @"%@", error);
	XCTAssertEqualObjects(output, @"hook:argument");
}

- (void)testRepositoryInitializationAndRemoteFailureErrors
{
	NSError *error = nil;
	NSString *notARepository = [GitXTestTemporaryDirectory() stringByAppendingPathComponent:
														   [NSString stringWithFormat:@"GitXNotARepository-%@", NSUUID.UUID.UUIDString]];
	XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath:notARepository
											withIntermediateDirectories:YES
															 attributes:nil
																  error:&error]);
	PBGitRepository *invalid = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:notARepository] error:&error];
	XCTAssertNil(invalid);
	XCTAssertNotNil(error);
	[[NSFileManager defaultManager] removeItemAtPath:notARepository error:nil];

	error = nil;
	PBGitRef *missingRemote = [PBGitRef refFromString:@"refs/remotes/missing"];
	XCTAssertFalse([self.repository fetchRemoteForRef:missingRemote error:&error]);
	XCTAssertNotNil(error);
	XCTAssertFalse([self.repository addRemote:@"origin" withURL:@"/path/that/does/not/exist" error:&error]);
}

- (void)testMutationFailuresReturnStructuredErrors
{
	NSError *error = nil;
	[self.repository readCurrentBranch];
	[self waitForHistoryUpdate];
	PBGitCommit *head = self.repository.headCommit;
	PBGitRef *missing = [PBGitRef refFromString:@"refs/heads/does-not-exist"];
	XCTAssertNotNil(head);

	XCTAssertFalse([self.repository checkoutFiles:@[ @"tracked.txt" ] fromRefish:missing error:&error]);
	XCTAssertNotNil(error);
	error = nil;
	XCTAssertFalse([self.repository mergeWithRefish:missing error:&error]);
	XCTAssertNotNil(error);
	error = nil;
	XCTAssertFalse([self.repository cherryPickRefish:missing error:&error]);
	XCTAssertNotNil(error);
	error = nil;
	XCTAssertFalse([self.repository resetRefish:GTRepositoryResetTypeHard to:missing error:&error]);
	XCTAssertNotNil(error);
	error = nil;
	XCTAssertFalse([self.repository rebaseBranch:nil onRefish:missing error:&error]);
	XCTAssertNotNil(error);
	error = nil;
	XCTAssertFalse([self.repository rebaseBranch:self.repository.headRef.ref onRefish:missing error:&error]);
	XCTAssertNotNil(error);
	error = nil;
	XCTAssertFalse([self.repository createBranch:@"invalid branch name" atRefish:self.repository.headRef.ref error:&error]);
	XCTAssertNotNil(error);
	error = nil;
	PBGitRef *invalid = [PBGitRef refFromString:@"refs/heads/invalid branch name"];
	XCTAssertFalse([self.repository updateReference:invalid toPointAtCommit:head error:&error]);
	XCTAssertNotNil(error);
	XCTAssertEqualObjects(error.localizedFailureReason, @"The reference invalid branch name couldn't be updated");
	error = nil;
	PBGitRef *empty = [PBGitRef refFromString:@""];
	XCTAssertFalse([self.repository deleteRef:empty error:&error]);
	XCTAssertNotNil(error);

	error = nil;
	XCTAssertTrue([self.fixture writeText:@"stashed once\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.repository stashSave:&error], @"%@", error);
	PBGitStash *stash = self.repository.stashes.firstObject;
	XCTAssertTrue([self.repository stashDrop:stash error:&error], @"%@", error);
	error = nil;
	XCTAssertFalse([self.repository stashDrop:stash error:&error]);
	XCTAssertNotNil(error);

	error = nil;
	XCTAssertNil([self.repository remoteRefForBranch:missing error:&error]);
	XCTAssertNotNil(error);
}

@end


@interface GitXIndexIntegrationTests : GitXRepositoryTestCase

- (NSString *)installHookNamed:(NSString *)name
					  contents:(NSString *)contents
						 error:(NSError *_Nullable *_Nullable)error;
- (PBChangedFile *)stageTrackedText:(NSString *)text error:(NSError *_Nullable *_Nullable)error;

@end


@implementation GitXIndexIntegrationTests

- (NSString *)installHookNamed:(NSString *)name
					  contents:(NSString *)contents
						 error:(NSError *_Nullable *_Nullable)error
{
	NSString *relativePath = [@".git/hooks" stringByAppendingPathComponent:name];
	XCTAssertTrue([self.fixture writeText:contents toPath:relativePath error:error],
				  @"%@",
				  error ? *error : nil);
	NSString *path = [self.fixture.path stringByAppendingPathComponent:relativePath];
	XCTAssertTrue([[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions : @0755}
												   ofItemAtPath:path
														  error:error],
				  @"%@",
				  error ? *error : nil);
	return path;
}

- (PBChangedFile *)stageTrackedText:(NSString *)text error:(NSError *_Nullable *_Nullable)error
{
	XCTAssertTrue([self.fixture writeText:text toPath:@"tracked.txt" error:error],
				  @"%@",
				  error ? *error : nil);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];
	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	XCTAssertNotNil(tracked);
	[self refreshIndexAfterPerforming:^{
		XCTAssertTrue([self.repository.index stageFiles:@[ tracked ]]);
	}];
	XCTAssertFalse(self.repository.index.mutationReconciliationPending);
	XCTAssertTrue(tracked.hasStagedChanges);
	return tracked;
}

- (void)testPrepareCommitMessageRunsHookAndTrimsOneTrailingNewline
{
	NSError *error = nil;
	[self installHookNamed:@"prepare-commit-msg"
				  contents:@"#!/bin/sh\nprintf 'prepared message\\n' > \"$1\"\n"
					 error:&error];

	NSString *message = [self.repository.index createPrepareCommitMessage];

	XCTAssertEqualObjects(message, @"prepared message");
}

- (void)testLegacyCommitPhaseAndEmptyOutputNotifications
{
	__block NSNotification *statusNotification = nil;
	__block NSUInteger outputNotificationCount = 0;
	id statusToken = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexCommitStatus
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					statusNotification = notification;
				}];
	id outputToken = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexCommitOutput
					object:self.repository.index
					 queue:nil
				usingBlock:^(__unused NSNotification *notification) {
					outputNotificationCount += 1;
				}];

	[self.repository.index postCommitUpdate:@"Creating tree"];
	[self.repository.index postCommitOutput:@""];

	[[NSNotificationCenter defaultCenter] removeObserver:statusToken];
	[[NSNotificationCenter defaultCenter] removeObserver:outputToken];
	XCTAssertEqualObjects(statusNotification.userInfo[@"description"], @"Creating tree");
	XCTAssertEqualObjects(statusNotification.userInfo[@"phase"], @0);
	XCTAssertEqual(outputNotificationCount, (NSUInteger)0);
}

- (void)testPrepareCommitMessageFailurePublishesHookOutput
{
	NSError *error = nil;
	[self installHookNamed:@"prepare-commit-msg"
				  contents:@"#!/bin/sh\nprintf 'prepare was blocked\\n' >&2\nexit 17\n"
					 error:&error];
	__block NSNotification *failure = nil;
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexCommitHookFailed
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					failure = notification;
				}];

	NSString *message = [self.repository.index createPrepareCommitMessage];

	[[NSNotificationCenter defaultCenter] removeObserver:token];
	XCTAssertNil(message);
	XCTAssertTrue([failure.userInfo[@"description"] containsString:@"prepare was blocked"]);
}

- (void)testPrepareCommitMessageForAmendPassesCommitAndHeadSHA
{
	NSError *error = nil;
	NSString *argumentsPath = [self.fixture.path stringByAppendingPathComponent:@"prepare hook's arguments.txt"];
	NSString *hook = [NSString stringWithFormat:@"#!/bin/sh\nprintf '%%s|%%s' \"$2\" \"$3\" > %@\nprintf 'amended message\\n' > \"$1\"\n", [PBTerminalUtil shellQuote:argumentsPath]];
	[self installHookNamed:@"prepare-commit-msg" contents:hook error:&error];
	NSString *headSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	self.repository.index.amend = YES;

	NSString *message = [self.repository.index createPrepareCommitMessage];
	NSString *arguments = [NSString stringWithContentsOfFile:argumentsPath encoding:NSUTF8StringEncoding error:&error];
	NSString *expectedArguments = [NSString stringWithFormat:@"commit|%@", headSHA];

	XCTAssertEqualObjects(message, @"amended message");
	XCTAssertEqualObjects(arguments, expectedArguments);
}

- (void)testVerifiedCommitRunsHooksAndPublishesSuccess
{
	NSError *error = nil;
	[self stageTrackedText:@"verified contents\n" error:&error];
	NSString *markerPath = [self.fixture.path stringByAppendingPathComponent:@"commit hook's order.txt"];
	[self installHookNamed:@"pre-commit"
				  contents:[NSString stringWithFormat:@"#!/bin/sh\nprintf 'pre output\\n'\nprintf 'pre\\n' >> %@\n", [PBTerminalUtil shellQuote:markerPath]]
					 error:&error];
	[self installHookNamed:@"commit-msg"
				  contents:[NSString stringWithFormat:@"#!/bin/sh\nprintf 'message output\\n'\nprintf 'message:%%s\\n' \"$(head -n 1 \"$1\")\" >> %@\n", [PBTerminalUtil shellQuote:markerPath]]
					 error:&error];
	[self installHookNamed:@"post-commit"
				  contents:[NSString stringWithFormat:@"#!/bin/sh\nprintf 'post output\\n'\nprintf 'post\\n' >> %@\n", [PBTerminalUtil shellQuote:markerPath]]
					 error:&error];
	__block NSNotification *finished = nil;
	__block NSMutableString *streamedOutput = [NSMutableString string];
	__block NSUInteger eventSequence = 0;
	__block NSUInteger lastOutputSequence = 0;
	__block NSUInteger completionSequence = 0;
	XCTestExpectation *finishedExpectation = [self expectationWithDescription:@"verified commit finished"];
	id finishedToken = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexFinishedCommit
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					XCTAssertTrue(NSThread.isMainThread);
					completionSequence = ++eventSequence;
					finished = notification;
					[finishedExpectation fulfill];
				}];
	id outputToken = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexCommitOutput
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					XCTAssertTrue(NSThread.isMainThread);
					lastOutputSequence = ++eventSequence;
					[streamedOutput appendString:notification.userInfo[@"output"]];
				}];

	[self.repository.index commitWithMessage:@"verified subject\nbody" andVerify:YES];
	[self waitForExpectations:@[ finishedExpectation ] timeout:10];

	[[NSNotificationCenter defaultCenter] removeObserver:finishedToken];
	[[NSNotificationCenter defaultCenter] removeObserver:outputToken];
	NSString *message = [self.fixture git:@[ @"show", @"-s", @"--format=%B", @"HEAD" ] error:&error];
	NSString *hookOrder = [NSString stringWithContentsOfFile:markerPath encoding:NSUTF8StringEncoding error:&error];
	XCTAssertEqualObjects(message, @"verified subject\nbody\n");
	XCTAssertEqualObjects(hookOrder, @"pre\nmessage:verified subject\npost\n");
	XCTAssertEqualObjects(streamedOutput, @"pre output\nmessage output\npost output\n");
	XCTAssertLessThan(lastOutputSequence, completionSequence);
	XCTAssertEqualObjects(finished.userInfo[@"success"], @YES);
	XCTAssertEqual([finished.userInfo[@"sha"] length], 40);
}

- (void)testPostCommitHookFailurePublishesCompletedCommitWithHookDiagnostics
{
	NSError *error = nil;
	[self stageTrackedText:@"post hook failure contents\n" error:&error];
	[self installHookNamed:@"post-commit"
				  contents:@"#!/bin/sh\nprintf 'post-commit denied\\n' >&2\nexit 25\n"
					 error:&error];
	__block NSNotification *finished = nil;
	XCTestExpectation *finishedExpectation = [self expectationWithDescription:@"commit completion after post hook failure"];
	id finishedToken = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexFinishedCommit
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					finished = notification;
					[finishedExpectation fulfill];
				}];

	[self.repository.index commitWithMessage:@"post hook failure" andVerify:NO];
	[self waitForExpectations:@[ finishedExpectation ] timeout:10];

	[[NSNotificationCenter defaultCenter] removeObserver:finishedToken];
	NSString *message = [self.fixture git:@[ @"show", @"-s", @"--format=%s", @"HEAD" ] error:&error];
	XCTAssertEqualObjects(message, @"post hook failure\n");
	XCTAssertEqualObjects(finished.userInfo[@"success"], @NO);
	XCTAssertTrue([finished.userInfo[@"description"] containsString:@"Post-commit hook failed"]);
	XCTAssertEqual([finished.userInfo[@"sha"] length], 40);
}

- (void)testPreCommitFailurePublishesOutputAndDoesNotMoveHead
{
	NSError *error = nil;
	[self stageTrackedText:@"blocked contents\n" error:&error];
	[self installHookNamed:@"pre-commit"
				  contents:@"#!/bin/sh\nprintf 'pre-commit denied\\n' >&2\nexit 19\n"
					 error:&error];
	NSString *originalHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	__block NSNotification *failure = nil;
	XCTestExpectation *failureExpectation = [self expectationWithDescription:@"pre-commit failure"];
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexCommitHookFailed
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					XCTAssertTrue(NSThread.isMainThread);
					failure = notification;
					[failureExpectation fulfill];
				}];

	[self.repository.index commitWithMessage:@"blocked commit" andVerify:YES];
	[self waitForExpectations:@[ failureExpectation ] timeout:10];

	[[NSNotificationCenter defaultCenter] removeObserver:token];
	NSString *currentHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertEqualObjects(currentHead, originalHead);
	XCTAssertTrue([failure.userInfo[@"description"] containsString:@"pre-commit denied"]);
}

- (void)testCommitMessageFailurePublishesOutputAndDoesNotMoveHead
{
	NSError *error = nil;
	[self stageTrackedText:@"message blocked contents\n" error:&error];
	[self installHookNamed:@"commit-msg"
				  contents:@"#!/bin/sh\nprintf 'message denied\\n' >&2\nexit 21\n"
					 error:&error];
	NSString *originalHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	__block NSNotification *failure = nil;
	XCTestExpectation *failureExpectation = [self expectationWithDescription:@"commit-msg failure"];
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexCommitHookFailed
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					XCTAssertTrue(NSThread.isMainThread);
					failure = notification;
					[failureExpectation fulfill];
				}];

	[self.repository.index commitWithMessage:@"blocked message" andVerify:YES];
	[self waitForExpectations:@[ failureExpectation ] timeout:10];

	[[NSNotificationCenter defaultCenter] removeObserver:token];
	NSString *currentHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertEqualObjects(currentHead, originalHead);
	XCTAssertTrue([failure.userInfo[@"description"] containsString:@"message denied"]);
}

- (void)testSigningFailurePublishesCommitObjectFailure
{
	NSError *error = nil;
	[self stageTrackedText:@"signed contents\n" error:&error];
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"commit.gpgSign", @"true" ] error:&error]), @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"gpg.program", @"gitx-missing-gpg" ] error:&error]), @"%@", error);
	__block NSNotification *failure = nil;
	XCTestExpectation *failureExpectation = [self expectationWithDescription:@"signing failure"];
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexCommitFailed
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					XCTAssertTrue(NSThread.isMainThread);
					failure = notification;
					[failureExpectation fulfill];
				}];

	[self.repository.index commitWithMessage:@"signed commit" andVerify:NO];
	[self waitForExpectations:@[ failureExpectation ] timeout:10];

	[[NSNotificationCenter defaultCenter] removeObserver:token];
	XCTAssertEqualObjects(failure.userInfo[@"description"], @"Could not create a commit object");
}

- (void)testRefUpdateFailurePublishesFailureAndLeavesHeadUnchanged
{
	NSError *error = nil;
	[self stageTrackedText:@"locked ref contents\n" error:&error];
	NSString *originalHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	NSString *lockPath = [self.fixture.path stringByAppendingPathComponent:@".git/refs/heads/main.lock"];
	XCTAssertTrue([NSData.data writeToFile:lockPath options:NSDataWritingAtomic error:&error], @"%@", error);
	__block NSNotification *failure = nil;
	XCTestExpectation *failureExpectation = [self expectationWithDescription:@"ref update failure"];
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexCommitFailed
					object:self.repository.index
					 queue:nil
				usingBlock:^(NSNotification *notification) {
					XCTAssertTrue(NSThread.isMainThread);
					failure = notification;
					[failureExpectation fulfill];
				}];

	[self.repository.index commitWithMessage:@"locked ref commit" andVerify:NO];
	[self waitForExpectations:@[ failureExpectation ] timeout:10];

	[[NSNotificationCenter defaultCenter] removeObserver:token];
	[[NSFileManager defaultManager] removeItemAtPath:lockPath error:nil];
	NSString *currentHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertEqualObjects(currentHead, originalHead);
	XCTAssertTrue([failure.userInfo[@"description"] containsString:@"cannot lock ref"]);
	XCTAssertTrue([failure.userInfo[@"description"] containsString:@"main.lock"]);
}

- (void)testRefreshStageAndUnstageTrackedAndUnicodePaths
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"first line\nsecond line\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"new contents\n" toPath:@"folder/spaced ünicode.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];

	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	PBChangedFile *untracked = [self changedFileAtPath:@"folder/spaced ünicode.txt"];
	XCTAssertNotNil(tracked);
	XCTAssertNotNil(untracked);
	XCTAssertEqual(tracked.status, MODIFIED);
	XCTAssertEqual(untracked.status, NEW);
	XCTAssertTrue(tracked.hasUnstagedChanges);
	XCTAssertTrue(untracked.hasUnstagedChanges);

	[self refreshIndexAfterPerforming:^{
		XCTAssertTrue(([self.repository.index stageFiles:@[ tracked, untracked ]]));
	}];
	NSString *cached = [self.fixture git:@[ @"diff", @"--cached", @"--name-only" ] error:&error];
	XCTAssertTrue([cached containsString:@"tracked.txt"]);
	XCTAssertTrue([cached containsString:@"folder/spaced"]);
	[self refreshIndexAfterPerforming:^{
		XCTAssertTrue(([self.repository.index unstageFiles:@[ tracked, untracked ]]));
	}];
	NSString *cachedAfterUnstage = [self.fixture git:@[ @"diff", @"--cached", @"--name-only" ] error:&error];
	XCTAssertEqualObjects(cachedAfterUnstage, @"");
}

- (void)testRepositoryCommandInputWrappersForwardStandardInput
{
	NSError *error = nil;
	NSString *expected = @"e69de29bb2d1d6434b8b29ae775ad8c2e48c5391";
	NSString *output = [self.repository outputOfTaskWithArguments:@[ @"hash-object", @"--stdin" ]
															input:@""
															error:&error];
	XCTAssertEqualObjects(output, expected);
	BOOL launched = [self.repository launchTaskWithArguments:@[ @"hash-object", @"-w", @"--stdin" ]
													   input:@"stored through stdin"
													   error:&error];
	XCTAssertTrue(launched, @"%@", error);
	BOOL wrapperLaunched = [self.repository launchTaskWithArguments:@[ @"status", @"--porcelain" ] error:&error];
	XCTAssertTrue(wrapperLaunched, @"%@", error);
}

- (void)testRefreshStatCacheCompletesWithARefreshedSnapshot
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"stat cache refresh\n" toPath:@"tracked.txt" error:&error], @"%@", error);

	[self refreshIndexAfterPerforming:^{
		[self.repository.index refreshStatCache];
	}];

	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	XCTAssertNotNil(tracked);
	XCTAssertTrue(tracked.hasUnstagedChanges);
}

- (void)testDiffAndPatchRoundTrip
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"first line\nchanged line\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];
	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	XCTAssertNotNil(tracked);
	NSString *diff = [self.repository.index diffForFile:tracked staged:NO contextLines:3];
	XCTAssertTrue([diff containsString:@"+changed line"]);

	[self refreshIndexAfterPerforming:^{
		XCTAssertTrue([self.repository.index applyPatch:diff stage:YES reverse:NO]);
	}];
	NSString *stagedDiff = [self.fixture git:@[ @"diff", @"--cached" ] error:&error];
	XCTAssertTrue([stagedDiff containsString:@"+changed line"]);

	[self refreshIndexAfterPerforming:^{
		XCTAssertTrue([self.repository.index applyPatch:diff stage:YES reverse:YES]);
	}];
	NSString *unstagedDiff = [self.fixture git:@[ @"diff", @"--cached" ] error:&error];
	XCTAssertEqualObjects(unstagedDiff, @"");
	XCTAssertFalse([self.repository.index applyPatch:@"not a patch\n" stage:YES reverse:NO]);
}

- (void)testRefreshRepresentsPartiallyStagedFileInBothSections
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"first line\nstaged line\nunstaged line\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	NSString *patch = @"diff --git a/tracked.txt b/tracked.txt\n"
					  @"--- a/tracked.txt\n"
					  @"+++ b/tracked.txt\n"
					  @"@@ -1 +1,2 @@\n"
					  @" first line\n"
					  @"+staged line\n";
	[self refreshIndexAfterPerforming:^{
		XCTAssertTrue([self.repository.index applyPatch:patch stage:YES reverse:NO]);
	}];

	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	XCTAssertNotNil(tracked);
	XCTAssertEqual(tracked.status, MODIFIED);
	XCTAssertTrue(tracked.hasStagedChanges);
	XCTAssertTrue(tracked.hasUnstagedChanges);
	NSString *stagedDiff = [self.repository.index diffForFile:tracked staged:YES contextLines:3];
	NSString *unstagedDiff = [self.repository.index diffForFile:tracked staged:NO contextLines:3];
	XCTAssertTrue([stagedDiff containsString:@"+staged line"]);
	XCTAssertFalse([stagedDiff containsString:@"unstaged line"]);
	XCTAssertTrue([unstagedDiff containsString:@"+unstaged line"]);
}

- (void)testRefreshDistinguishesPartiallyStagedAdditionFromUntrackedFile
{
	NSError *error = nil;
	NSString *partiallyStagedPath = @"folder/spaced ünicode.txt";
	XCTAssertTrue([self.fixture writeText:@"first staged line\n" toPath:partiallyStagedPath error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"add", @"--", partiallyStagedPath ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"first staged line\nsecond unstaged line\n" toPath:partiallyStagedPath error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"never staged\n" toPath:@"untracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];

	PBChangedFile *partiallyStaged = [self changedFileAtPath:partiallyStagedPath];
	XCTAssertNotNil(partiallyStaged);
	XCTAssertEqual(partiallyStaged.status, NEW);
	XCTAssertTrue(partiallyStaged.hasStagedChanges);
	XCTAssertTrue(partiallyStaged.hasUnstagedChanges);

	PBChangedFile *untracked = [self changedFileAtPath:@"untracked.txt"];
	XCTAssertNotNil(untracked);
	XCTAssertEqual(untracked.status, NEW);
	XCTAssertFalse(untracked.hasStagedChanges);
	XCTAssertTrue(untracked.hasUnstagedChanges);
	XCTAssertEqualObjects([self.repository.index diffForFile:untracked staged:NO contextLines:3], @"never staged\n");

	NSString *cached = [self.fixture git:@[ @"diff", @"--cached", @"--", partiallyStagedPath ] error:&error];
	NSString *working = [self.fixture git:@[ @"diff", @"--", partiallyStagedPath ] error:&error];
	XCTAssertTrue([cached containsString:@"+first staged line"]);
	XCTAssertFalse([cached containsString:@"second unstaged line"]);
	XCTAssertTrue([working containsString:@" first staged line"]);
	XCTAssertTrue([working containsString:@"+second unstaged line"]);

	NSString *stagedDiff = [self.repository.index diffForFile:partiallyStaged staged:YES contextLines:3];
	NSString *unstagedDiff = [self.repository.index diffForFile:partiallyStaged staged:NO contextLines:3];
	XCTAssertTrue([stagedDiff containsString:@"+first staged line"]);
	XCTAssertFalse([stagedDiff containsString:@"second unstaged line"]);
	XCTAssertTrue([unstagedDiff containsString:@" first staged line"]);
	XCTAssertTrue([unstagedDiff containsString:@"+second unstaged line"]);
	XCTAssertFalse([unstagedDiff containsString:@"+first staged line"]);
}

- (void)testWholeFileUnstageAfterPartialStageIgnoresStaleIndexMetadata
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"first line\nstaged line\nunstaged line\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	NSString *patch = @"diff --git a/tracked.txt b/tracked.txt\n"
					  @"--- a/tracked.txt\n"
					  @"+++ b/tracked.txt\n"
					  @"@@ -1 +1,2 @@\n"
					  @" first line\n"
					  @"+staged line\n";
	[self refreshIndexAfterPerforming:^{
		XCTAssertTrue([self.repository.index applyPatch:patch stage:YES reverse:NO]);
	}];

	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	XCTAssertNotNil(tracked);
	tracked.commitBlobMode = @"100644";
	tracked.commitBlobSHA = [[self.fixture git:@[ @"rev-parse", @":tracked.txt" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertTrue([self.repository.index unstageFiles:@[ tracked ]]);

	NSString *stagedNames = [self.fixture git:@[ @"diff", @"--cached", @"--name-only" ] error:&error];
	NSString *workingText = [NSString stringWithContentsOfFile:[self.fixture.path stringByAppendingPathComponent:@"tracked.txt"] encoding:NSUTF8StringEncoding error:&error];
	XCTAssertEqualObjects(stagedNames, @"");
	XCTAssertEqualObjects(workingText, @"first line\nstaged line\nunstaged line\n");
}

- (void)testAmendRefreshTreatsFileAddedByLastCommitAsNew
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"new file\n" toPath:@"amended.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"add file" error:&error], @"%@", error);
	self.repository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);

	[self refreshIndexAfterPerforming:^{
		self.repository.index.amend = YES;
	}];

	PBChangedFile *added = [self changedFileAtPath:@"amended.txt"];
	XCTAssertNotNil(added);
	XCTAssertEqual(added.status, NEW);
	XCTAssertTrue(added.hasStagedChanges);
	XCTAssertFalse(added.hasUnstagedChanges);
}

- (void)testAmendingOrdinaryCommitPreservesItsParent
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"second commit\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"ordinary commit" error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"commit.gpgSign", @"false" ] error:&error]), @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"core.hooksPath", @"/dev/null" ] error:&error]), @"%@", error);

	NSString *originalHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	NSString *originalParent = [[self.fixture git:@[ @"rev-parse", @"HEAD^" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	self.repository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);

	[self refreshIndexAfterPerforming:^{
		self.repository.index.amend = YES;
	}];
	XCTestExpectation *finishedExpectation = [self expectationForNotification:PBGitIndexFinishedCommit
																	   object:self.repository.index
																	  handler:nil];
	[self.repository.index commitWithMessage:@"amended ordinary commit" andVerify:NO];
	[self waitForExpectations:@[ finishedExpectation ] timeout:10];

	NSString *amendedHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	NSString *amendedParents = [[self.fixture git:@[ @"show", @"-s", @"--format=%P", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotEqualObjects(amendedHead, originalHead);
	XCTAssertEqualObjects(amendedParents, originalParent);
}

- (void)testAmendingMergeCommitPreservesAllParents
{
	NSError *error = nil;
	XCTAssertNotNil(([self.fixture git:@[ @"switch", @"--quiet", @"-c", @"side" ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"side\n" toPath:@"side.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"side commit" error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"switch", @"--quiet", @"main" ] error:&error]), @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"main\n" toPath:@"main.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"main commit" error:&error], @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"merge", @"--quiet", @"--no-ff", @"side", @"-m", @"merge side" ] error:&error]), @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"commit.gpgSign", @"false" ] error:&error]), @"%@", error);
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"core.hooksPath", @"/dev/null" ] error:&error]), @"%@", error);

	NSString *originalHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	NSString *originalParents = [[self.fixture git:@[ @"show", @"-s", @"--format=%P", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(originalHead, @"%@", error);
	XCTAssertEqual([originalParents componentsSeparatedByString:@" "].count, 2);
	self.repository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);

	[self refreshIndexAfterPerforming:^{
		self.repository.index.amend = YES;
	}];
	XCTestExpectation *finishedExpectation = [self expectationForNotification:PBGitIndexFinishedCommit
																	   object:self.repository.index
																	  handler:nil];
	[self.repository.index commitWithMessage:@"amended merge commit" andVerify:NO];
	[self waitForExpectations:@[ finishedExpectation ] timeout:10];

	NSString *amendedHead = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	NSString *amendedParents = [[self.fixture git:@[ @"show", @"-s", @"--format=%P", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	XCTAssertNotNil(amendedHead, @"%@", error);
	XCTAssertNotEqualObjects(amendedHead, originalHead);
	XCTAssertEqualObjects(amendedParents, originalParents);
}

- (void)testAmendCanUnstageModifiedFileAddedByLastCommit
{
	NSError *error = nil;
	NSString *path = @"folder/spaced ünicode.txt";
	XCTAssertTrue([self.fixture writeText:@"committed\n" toPath:path error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"add file" error:&error], @"%@", error);
	self.repository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"committed\nmodified\n" toPath:path error:&error], @"%@", error);

	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];
	XCTAssertEqual([self changedFileAtPath:path].status, MODIFIED);
	[self refreshIndexAfterPerforming:^{
		self.repository.index.amend = YES;
	}];
	PBChangedFile *added = [self changedFileAtPath:path];
	XCTAssertNotNil(added);
	XCTAssertEqual(added.status, NEW);
	XCTAssertTrue(added.hasStagedChanges);
	XCTAssertTrue(added.hasUnstagedChanges);
	XCTAssertTrue([self.repository.index unstageFiles:@[ added ]]);

	NSString *stagedNames = [self.fixture git:@[ @"diff", @"--cached", @"--name-only", @"HEAD^" ] error:&error];
	NSString *indexEntry = [self.fixture git:@[ @"ls-files", @"--stage", @"--", path ] error:&error];
	NSString *workingText = [NSString stringWithContentsOfFile:[self.fixture.path stringByAppendingPathComponent:path] encoding:NSUTF8StringEncoding error:&error];
	XCTAssertEqualObjects(stagedNames, @"");
	XCTAssertEqualObjects(indexEntry, @"");
	XCTAssertEqualObjects(workingText, @"committed\nmodified\n");
}

- (void)testRefreshPublishesOneCoherentIndexUpdate
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"changed\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"untracked\n" toPath:@"untracked.txt" error:&error], @"%@", error);
	__block NSUInteger updateCount = 0;
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexIndexUpdated
					object:self.repository.index
					 queue:NSOperationQueue.mainQueue
				usingBlock:^(__unused NSNotification *notification) {
					updateCount++;
				}];

	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];

	[[NSNotificationCenter defaultCenter] removeObserver:token];
	XCTAssertEqual(updateCount, 1);
	XCTAssertNotNil([self changedFileAtPath:@"tracked.txt"]);
	XCTAssertNotNil([self changedFileAtPath:@"untracked.txt"]);
}

- (void)testReadOnlyRefreshSucceedsWhileIndexLockExists
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"changed\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	NSString *lockPath = [self.fixture.path stringByAppendingPathComponent:@".git/index.lock"];
	XCTAssertTrue([NSData.data writeToFile:lockPath options:NSDataWritingAtomic error:&error], @"%@", error);
	__block NSUInteger failureCount = 0;
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexIndexRefreshFailed
					object:self.repository.index
					 queue:NSOperationQueue.mainQueue
				usingBlock:^(__unused NSNotification *notification) {
					failureCount++;
				}];

	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];

	[[NSNotificationCenter defaultCenter] removeObserver:token];
	[[NSFileManager defaultManager] removeItemAtPath:lockPath error:nil];
	XCTAssertEqual(failureCount, 0);
	XCTAssertNotNil([self changedFileAtPath:@"tracked.txt"]);
}

- (void)testRefreshReportsFailureWhenUntrackedScanCannotReadExcludes
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"untracked\n" toPath:@"untracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];
	PBChangedFile *untracked = [self changedFileAtPath:@"untracked.txt"];
	XCTAssertNotNil(untracked);

	NSString *gitDirectory = [self.fixture.path stringByAppendingPathComponent:@".git"];
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"core.excludesFile", gitDirectory ] error:&error]), @"%@", error);
	NSMutableArray<NSString *> *failureDescriptions = [NSMutableArray array];
	id token = [[NSNotificationCenter defaultCenter]
		addObserverForName:PBGitIndexIndexRefreshFailed
					object:self.repository.index
					 queue:NSOperationQueue.mainQueue
				usingBlock:^(NSNotification *notification) {
					[failureDescriptions addObject:notification.userInfo[@"description"]];
				}];

	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];

	[[NSNotificationCenter defaultCenter] removeObserver:token];
	XCTAssertNotNil(([self.fixture git:@[ @"config", @"--unset", @"core.excludesFile" ] error:&error]), @"%@", error);
	XCTAssertTrue([failureDescriptions containsObject:@"ls-files failed"]);
	XCTAssertEqual([self changedFileAtPath:@"untracked.txt"], untracked,
				   @"A failed refresh must preserve the last coherent untracked snapshot");
}

- (void)testWholeFileUnstageFailureLeavesIndexUntouched
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"changed\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];
	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	[self refreshIndexAfterPerforming:^{
		XCTAssertTrue([self.repository.index stageFiles:@[ tracked ]]);
	}];
	XCTAssertFalse(self.repository.index.mutationReconciliationPending);
	NSString *lockPath = [self.fixture.path stringByAppendingPathComponent:@".git/index.lock"];
	XCTAssertTrue([NSData.data writeToFile:lockPath options:NSDataWritingAtomic error:&error], @"%@", error);

	__block NSString *failure = nil;
	id token = [[NSNotificationCenter defaultCenter] addObserverForName:PBGitIndexOperationFailed
																 object:self.repository.index
																  queue:nil
															 usingBlock:^(NSNotification *notification) {
																 failure = notification.userInfo[@"description"];
															 }];
	XCTAssertFalse([self.repository.index unstageFiles:@[ tracked ]]);
	[[NSNotificationCenter defaultCenter] removeObserver:token];
	XCTAssertTrue([failure containsString:@"index.lock"], @"Expected the real Git lock failure: %@", failure);

	[[NSFileManager defaultManager] removeItemAtPath:lockPath error:nil];
	NSString *stagedNames = [self.fixture git:@[ @"diff", @"--cached", @"--name-only" ] error:&error];
	XCTAssertEqualObjects(stagedNames, @"tracked.txt\n");
}

- (void)testDiscardRestoresTrackedFilesButLeavesUntrackedFiles
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"modified\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"untracked\n" toPath:@"untracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];
	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	PBChangedFile *untracked = [self changedFileAtPath:@"untracked.txt"];
	[self.repository.index discardChangesForFiles:@[ tracked, untracked ]];
	NSString *trackedText = [NSString stringWithContentsOfFile:[self.fixture.path stringByAppendingPathComponent:@"tracked.txt"] encoding:NSUTF8StringEncoding error:&error];
	XCTAssertEqualObjects(trackedText, @"first line\n");
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[self.fixture.path stringByAppendingPathComponent:@"untracked.txt"]]);
}

- (void)testDiscardTrackedFileClearsUnstagedStateAndPublishesUpdate
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"modified\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];
	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	XCTestExpectation *updated = [self expectationForNotification:PBGitIndexIndexUpdated
														   object:self.repository.index
														  handler:nil];

	[self.repository.index discardChangesForFiles:@[ tracked ]];

	[self waitForExpectations:@[ updated ] timeout:2.0];
	NSString *trackedText = [NSString stringWithContentsOfFile:[self.fixture.path stringByAppendingPathComponent:@"tracked.txt"]
													  encoding:NSUTF8StringEncoding
														 error:&error];
	XCTAssertEqualObjects(trackedText, @"first line\n");
	XCTAssertFalse(tracked.hasUnstagedChanges);
}

- (void)testDiffForMissingUntrackedFileReturnsNil
{
	PBChangedFile *missing = [[PBChangedFile alloc] initWithPath:@"missing-untracked.txt"];
	missing.status = NEW;
	missing.hasUnstagedChanges = YES;

	XCTAssertNil([self.repository.index diffForFile:missing staged:NO contextLines:3]);
}

- (void)testPartialPatchDoesNotCarryNoNewlineMarkerFromOmittedLine
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"a\nold\ntail\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture commitAllWithMessage:@"patch base" error:&error], @"%@", error);
	self.repository = [[PBGitRepository alloc] initWithURL:[NSURL fileURLWithPath:self.fixture.path] error:&error];
	XCTAssertNotNil(self.repository, @"%@", error);

	PBNativeContentView *view = [[PBNativeContentView alloc] initWithFrame:NSMakeRect(0, 0, 500, 300)];
	NSArray *header = @[ @"diff --git a/tracked.txt b/tracked.txt", @"--- a/tracked.txt", @"+++ b/tracked.txt" ];
	NSArray *hunk = @[ @"@@ -1,3 +1,5 @@", @" a", @" old", @"+new", @" tail", @"+extra", @"\\ No newline at end of file" ];
	NSString *patch = [view patchWithFileHeader:header hunkLines:hunk selectedIndexes:[NSIndexSet indexSetWithIndex:3] reverse:NO];
	XCTAssertNotNil(patch);
	XCTAssertFalse([patch containsString:@"No newline at end of file"]);
	XCTAssertTrue([self.repository.index applyPatch:patch stage:YES reverse:NO]);
	NSString *stagedContents = [self.fixture git:@[ @"show", @":tracked.txt" ] error:&error];
	XCTAssertEqualObjects(stagedContents, @"a\nold\nnew\ntail\n");
}

- (void)testWorkingTreeTreatsNulBytesAsBinaryAndUncommittedTreeIsCached
{
	unsigned char bytes[] = {0x89, 0x00, 0x50, 0x4e, 0x47};
	NSData *data = [NSData dataWithBytes:bytes length:sizeof(bytes)];
	NSString *path = [self.fixture.path stringByAppendingPathComponent:@"binary.dat"];
	XCTAssertTrue([data writeToFile:path options:NSDataWritingAtomic error:nil]);

	PBWorkingTree *root = [PBWorkingTree rootForRepository:self.repository];
	PBGitTree *binary = [self treeAtPath:@"binary.dat" inRoot:root];
	XCTAssertNotNil(binary);
	XCTAssertEqualObjects(binary.textContents, @"This file cannot be displayed as text.");

	PBUncommittedChanges *changes = [[PBUncommittedChanges alloc] initWithRepository:self.repository];
	PBGitTree *firstTree = changes.tree;
	XCTAssertNotNil(firstTree);
	XCTAssertEqual(firstTree, changes.tree);
}

- (void)testGitTreeMissingCommandOutputPreservesItsFailureAndBoundaryValues
{
	PBCommitRecoveryRepository *repository = [[PBCommitRecoveryRepository alloc] init];
	PBGitTree *tree = [[PBGitTree alloc] init];
	tree.repository = repository;
	tree.path = @"unavailable.txt";
	tree.sha = @"HEAD";
	tree.leaf = YES;
	XCTAssertFalse([tree hasBinaryHeader:nil]);
	XCTAssertFalse([tree hasBinaryAttributes]);
	XCTAssertNil(tree.contents);
	XCTAssertEqual(tree.fileSize, (long long)-1);
	XCTAssertEqual(tree.fileSize, (long long)-1, @"Failure remains a cached size sentinel");
}

- (void)testGitTreeBinaryHeuristicsAndLocalCacheDecodingAreDeterministic
{
	unichar binaryCharacters[] = {'a', 0, 'b'};
	NSString *binaryHeader = [NSString stringWithCharacters:binaryCharacters length:3];
	PBGitTree *tree = [[PBGitTree alloc] init];
	tree.repository = self.repository;
	tree.path = @"image.png";
	tree.leaf = YES;
	PBGitTree *root = [[PBGitTree alloc] init];
	root.leaf = NO;
	tree.parent = root;
	XCTAssertTrue([tree hasBinaryHeader:binaryHeader]);
	XCTAssertTrue([tree hasBinaryAttributes]);

	NSString *cachePath = [GitXTestTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"GitXTreeCache-%@", NSUUID.UUID.UUIDString]];
	unsigned char latin1Byte = 0xE9;
	XCTAssertTrue([[NSData dataWithBytes:&latin1Byte length:1] writeToFile:cachePath atomically:YES]);
	NSDate *modificationDate = [[NSFileManager defaultManager] attributesOfItemAtPath:cachePath error:nil][NSFileModificationDate];
	[tree setValue:cachePath forKey:@"localFileName"];
	[tree setValue:modificationDate forKey:@"localMtime"];
	XCTAssertEqualObjects(tree.contents, @"é");
	[tree setValue:nil forKey:@"localFileName"];
	[[NSFileManager defaultManager] removeItemAtPath:cachePath error:nil];
}

- (void)testWorkingStateCompatibilitySurfaceAndCommittedTreeExport
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"changed working contents\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"new working contents\n" toPath:@"untracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];

	PBUncommittedChanges *changes = [[PBUncommittedChanges alloc] initWithRepository:self.repository];
	XCTAssertEqual(changes.repository, self.repository);
	XCTAssertEqualObjects(changes.authorEmail, @"");
	XCTAssertEqualObjects(changes.authorDate, @"");
	XCTAssertEqualObjects(changes.committer, @"");
	XCTAssertEqualObjects(changes.committerEmail, @"");
	XCTAssertEqualObjects(changes.committerDate, @"");
	XCTAssertEqualObjects(changes.SHA, @"");
	XCTAssertNil(changes.SVNRevision);
	XCTAssertEqual(changes.parents.count, (NSUInteger)0);
	XCTAssertFalse(changes.isOnHeadBranch);
	XCTAssertEqualObjects(changes.refishName, @"WORKING_STATE");
	XCTAssertEqualObjects(changes.refishType, @"working-state");
	XCTAssertTrue([changes.patch containsString:@"+changed working contents"]);

	PBWorkingTree *workingRoot = (PBWorkingTree *)changes.tree;
	XCTAssertEqualObjects(changes.treeContents, workingRoot.children);
	XCTAssertEqualObjects(workingRoot.contents, @"");
	XCTAssertEqualObjects(workingRoot.blame, @"");
	XCTAssertEqualObjects([workingRoot log:@"%H"], @"");

	PBWorkingTree *tracked = (PBWorkingTree *)[self treeAtPath:@"tracked.txt" inRoot:workingRoot];
	XCTAssertNotNil(tracked);
	XCTAssertTrue([tracked.displayPath containsString:@"[M]"]);
	XCTAssertEqualObjects(tracked.contents, @"changed working contents\n");
	XCTAssertEqualObjects(tracked.textContents, tracked.contents);
	XCTAssertFalse(tracked.blame.length == 0);
	XCTAssertFalse([tracked log:@"%H"].length == 0);
	XCTAssertGreaterThan(tracked.fileSize, (long long)0);
	XCTAssertEqualObjects(tracked.tmpFileNameForContents.stringByResolvingSymlinksInPath,
						  [self.fixture.path stringByAppendingPathComponent:@"tracked.txt"].stringByResolvingSymlinksInPath);

	PBWorkingTree *untracked = (PBWorkingTree *)[self treeAtPath:@"untracked.txt" inRoot:workingRoot];
	XCTAssertNotNil(untracked);
	XCTAssertTrue([untracked.displayPath containsString:@"[?]"]);
	XCTAssertTrue([untracked.blame containsString:@"Not Committed Yet"]);

	NSString *headSHA = [[self.fixture git:@[ @"rev-parse", @"HEAD" ] error:&error]
		stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	GTCommit *gtCommit = [self.repository.gtRepo lookUpObjectBySHA:headSHA objectType:GTObjectTypeCommit error:&error];
	XCTAssertNotNil(gtCommit, @"%@", error);
	PBGitCommit *commit = [[PBGitCommit alloc] initWithRepository:self.repository andCommit:gtCommit];
	PBGitTree *committedRoot = commit.tree;
	XCTAssertTrue([committedRoot.contents hasPrefix:@"This is a tree with path"]);
	PBGitTree *committedTracked = [self treeAtPath:@"tracked.txt" inRoot:committedRoot];
	NSString *cachedFile = committedTracked.tmpFileNameForContents;
	XCTAssertEqualObjects(committedTracked.tmpFileNameForContents, cachedFile);
	NSString *exportedDirectory = committedRoot.tmpFileNameForContents;
	XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:exportedDirectory]);
	NSString *exportedContents = [NSString stringWithContentsOfFile:[exportedDirectory stringByAppendingPathComponent:@"tracked.txt"]
														   encoding:NSUTF8StringEncoding
															  error:&error];
	XCTAssertEqualObjects(exportedContents, @"first line\n", @"%@", error);
}

- (void)testUncommittedChangesSubjectShowsOnlyStats
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"changed\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	XCTAssertTrue([self.fixture writeText:@"new\n" toPath:@"untracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];

	PBUncommittedChanges *changes = [[PBUncommittedChanges alloc] initWithRepository:self.repository];
	XCTAssertEqualObjects(changes.subject, @"0 staged, 1 unstaged, 1 untracked");
	XCTAssertEqualObjects(changes.message, changes.subject);
	XCTAssertEqualObjects(changes.details, changes.subject);
}

- (void)testUncommittedChangesRefreshesStatsAndInvalidatesCachedTree
{
	NSError *error = nil;
	XCTAssertTrue([self.fixture writeText:@"changed\n" toPath:@"tracked.txt" error:&error], @"%@", error);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];

	PBUncommittedChanges *changes = [[PBUncommittedChanges alloc] initWithRepository:self.repository];
	PBGitTree *unstagedTree = changes.tree;
	PBChangedFile *tracked = [self changedFileAtPath:@"tracked.txt"];
	XCTAssertNotNil(tracked);
	XCTAssertEqual(changes.stagedCount, 0);
	XCTAssertEqual(changes.unstagedCount, 1);

	XCTAssertTrue([self.repository.index stageFiles:@[ tracked ]]);
	[self refreshIndexAfterPerforming:^{
		[self.repository.index refresh];
	}];
	[changes refreshFromRepository];

	XCTAssertEqual(changes.stagedCount, 1);
	XCTAssertEqual(changes.unstagedCount, 0);
	XCTAssertNotEqual(changes.tree, unstagedTree);
}

@end


@interface PBTask (GitXCoreTests)
- (NSPipe *)makePipe;
- (nullable NSError *)recordProcessCompletionWithRawWaitStatus:(int32_t)rawWaitStatus
											  supervisionError:(nullable NSError *)supervisionError;
@end

@interface PBFailingPipeTask : PBTask
@end

@implementation PBFailingPipeTask

- (NSPipe *)makePipe
{
	@throw [NSException exceptionWithName:NSInternalInconsistencyException
								   reason:@"forced pipe allocation failure"
								 userInfo:nil];
}

@end


@interface PBTaskCoreTests : XCTestCase
@end


@implementation PBTaskCoreTests

- (void)testInitializationSucceedsWhenDebugLoggingIsEnabled
{
	NSString *key = @"Show Debug Messages";
	id previousValue = [NSUserDefaults.standardUserDefaults objectForKey:key];
	[self addTeardownBlock:^{
		if (previousValue)
			[NSUserDefaults.standardUserDefaults setObject:previousValue forKey:key];
		else
			[NSUserDefaults.standardUserDefaults removeObjectForKey:key];
	}];
	[NSUserDefaults.standardUserDefaults setBool:YES forKey:key];

	PBTask *task = [PBTask taskWithLaunchPath:@"/usr/bin/true" arguments:@[] inDirectory:nil];

	XCTAssertNotNil(task);
}

- (void)testClassAsyncLaunchReturnsCommandOutput
{
	XCTestExpectation *completion = [self expectationWithDescription:@"async task completed"];
	[PBTask launchTask:@"/bin/echo"
				arguments:@[ @"async output" ]
			  inDirectory:nil
		completionHandler:^(NSData *data, NSError *error) {
			XCTAssertNil(error);
			XCTAssertEqualObjects([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding], @"async output\n");
			[completion fulfill];
		}];
	[self waitForExpectations:@[ completion ] timeout:5.0];
}

- (void)testTerminationBeforeLaunchReturnsCancellationError
{
	PBTask *task = [PBTask taskWithLaunchPath:@"/usr/bin/true" arguments:@[] inDirectory:nil];
	[task terminate];
	NSError *error = nil;

	XCTAssertFalse([task launchTask:&error]);
	XCTAssertEqualObjects(error.domain, NSCocoaErrorDomain);
	XCTAssertEqual(error.code, NSUserCancelledError);
}

- (void)testStandardInputRoundTrip
{
	PBTask *task = [PBTask taskWithLaunchPath:@"/bin/cat" arguments:@[] inDirectory:nil];
	task.standardInputData = [@"héllo from stdin\n" dataUsingEncoding:NSUTF8StringEncoding];
	NSError *error = nil;
	XCTAssertTrue([task launchTask:&error], @"%@", error);
	XCTAssertEqualObjects(task.standardOutputString, @"héllo from stdin\n");
}

- (void)testInvalidAdditionalEnvironmentReturnsLaunchError
{
	PBTask *task = [PBTask taskWithLaunchPath:@"/usr/bin/true" arguments:@[] inDirectory:nil];
	task.additionalEnvironment = (NSDictionary *)@{@"VALID_KEY" : @42};
	NSError *error = nil;

	XCTAssertFalse([task launchTask:&error]);
	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskLaunchError);
	NSException *exception = error.userInfo[PBTaskUnderlyingExceptionKey];
	XCTAssertEqualObjects(exception.name, NSInvalidArgumentException);
}

- (void)testInvalidArgumentElementReturnsLaunchError
{
	NSArray *invalidArguments = @[ @"-c", @42 ];
	PBTask *task = [PBTask taskWithLaunchPath:@"/bin/sh"
									arguments:(NSArray<NSString *> *)invalidArguments
								  inDirectory:nil];
	NSError *error = nil;

	XCTAssertFalse([task launchTask:&error]);
	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskLaunchError);
	NSException *exception = error.userInfo[PBTaskUnderlyingExceptionKey];
	XCTAssertEqualObjects(exception.name, NSInvalidArgumentException);
}

- (void)testPipeAllocationExceptionReturnsLaunchError
{
	PBTask *task = [PBFailingPipeTask taskWithLaunchPath:@"/usr/bin/true" arguments:@[] inDirectory:nil];
	NSError *error = nil;

	XCTAssertFalse([task launchTask:&error]);
	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskLaunchError);
	NSException *exception = error.userInfo[PBTaskUnderlyingExceptionKey];
	XCTAssertEqualObjects(exception.name, NSInternalInconsistencyException);
}

- (void)testNonZeroExitIncludesStatusAndCombinedOutput
{
	NSError *error = nil;
	NSString *output = [PBTask outputForCommand:@"/bin/sh"
									  arguments:@[ @"-c", @"printf stdout; printf stderr >&2; exit 7" ]
									inDirectory:nil
										  error:&error];
	XCTAssertNil(output);
	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskNonZeroExitCodeError);
	XCTAssertEqualObjects(error.userInfo[PBTaskTerminationStatusKey], @7);
	NSString *failureOutput = error.userInfo[PBTaskTerminationOutputKey];
	XCTAssertTrue([failureOutput containsString:@"stdout"]);
	XCTAssertTrue([failureOutput containsString:@"stderr"]);
}

- (void)testSignalTerminationReturnsCaughtSignalError
{
	PBTask *task = [PBTask taskWithLaunchPath:@"/bin/sh"
									arguments:@[ @"-c", @"kill -TERM $$" ]
								  inDirectory:nil];
	NSError *error = nil;

	XCTAssertFalse([task launchTask:&error]);
	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskCaughtSignalError);
	XCTAssertTrue([error.localizedFailureReason containsString:@"caught a termination signal"]);
}

- (void)testNonZeroExitCapturesCompleteLargeOutput
{
	NSError *error = nil;
	NSString *output = [PBTask outputForCommand:@"/bin/sh"
									  arguments:@[ @"-c", @"/usr/bin/seq 1 200000; printf 'large-output-tail\\n'; exit 7" ]
									inDirectory:nil
										  error:&error];
	XCTAssertNil(output);
	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskNonZeroExitCodeError);
	NSString *failureOutput = error.userInfo[PBTaskTerminationOutputKey];
	XCTAssertGreaterThan(failureOutput.length, (NSUInteger)1000000);
	XCTAssertTrue([failureOutput hasSuffix:@"200000\nlarge-output-tail\n"]);
}

- (void)testMissingExecutableReturnsLaunchError
{
	PBTask *task = [PBTask taskWithLaunchPath:@"/path/that/does/not/exist" arguments:@[] inDirectory:nil];
	NSError *error = nil;
	XCTAssertFalse([task launchTask:&error]);
	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskLaunchError);
	XCTAssertNotNil(error.userInfo[PBTaskUnderlyingExceptionKey]);
	NSError *underlyingError = error.userInfo[NSUnderlyingErrorKey];
	XCTAssertTrue([underlyingError.localizedDescription containsString:@"spawn child process"]);
}

- (void)testMissingWorkingDirectoryReturnsDistinctLaunchError
{
	PBTask *task = [PBTask taskWithLaunchPath:@"/usr/bin/true"
									arguments:@[]
								  inDirectory:@"/path/that/does/not/exist"];
	NSError *error = nil;

	XCTAssertFalse([task launchTask:&error]);
	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskLaunchError);
	NSError *underlyingError = error.userInfo[NSUnderlyingErrorKey];
	XCTAssertTrue([underlyingError.localizedDescription containsString:@"validate child working directory"]);
}

- (void)testProcessSupervisionFailureMapsToLaunchError
{
	PBTask *task = [PBTask taskWithLaunchPath:@"/usr/bin/true" arguments:@[] inDirectory:nil];
	NSError *supervisionError = [NSError errorWithDomain:NSPOSIXErrorDomain
													code:EIO
												userInfo:@{NSLocalizedDescriptionKey : @"forced supervision failure"}];

	NSError *error = [task recordProcessCompletionWithRawWaitStatus:0 supervisionError:supervisionError];

	XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
	XCTAssertEqual(error.code, PBTaskLaunchError);
	XCTAssertEqualObjects(error.userInfo[NSUnderlyingErrorKey], supervisionError);
	NSException *exception = error.userInfo[PBTaskUnderlyingExceptionKey];
	XCTAssertEqualObjects(exception.name, @"PBTaskProcessSupervisionException");
}

- (void)testAsyncCompletionUsesRequestedQueueAndCapturesLargeOutput
{
	static void *queueKey = &queueKey;
	dispatch_queue_t queue = dispatch_queue_create("org.gitx.tests.task-completion", DISPATCH_QUEUE_SERIAL);
	dispatch_queue_set_specific(queue, queueKey, queueKey, NULL);
	XCTestExpectation *expectation = [self expectationWithDescription:@"task completion"];
	PBTask *task = [PBTask taskWithLaunchPath:@"/usr/bin/seq" arguments:@[ @"1", @"10000" ] inDirectory:nil];
	[task performTaskOnQueue:queue
		   completionHandler:^(NSData *data, NSError *error) {
			   XCTAssertTrue(dispatch_get_specific(queueKey) != NULL);
			   XCTAssertNil(error);
			   NSString *output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
			   XCTAssertTrue([output hasPrefix:@"1\n2\n"]);
			   XCTAssertTrue([output hasSuffix:@"10000\n"]);
			   [expectation fulfill];
		   }];
	[self waitForExpectations:@[ expectation ] timeout:10.0];
}

- (void)testMainQueueTerminationConvenienceCompletesOnMainThread
{
	XCTestExpectation *expectation = [self expectationWithDescription:@"main queue termination"];
	PBTask *task = [PBTask taskWithLaunchPath:@"/usr/bin/true" arguments:@[] inDirectory:nil];
	[task performTaskWithTerminationHandler:^(NSError *error) {
		XCTAssertTrue(NSThread.isMainThread);
		XCTAssertNil(error);
		[expectation fulfill];
	}];
	[self waitForExpectations:@[ expectation ] timeout:10.0];
}

- (void)testTerminationBeforeLaunchReportsCancellation
{
	PBTask *task = [PBTask taskWithLaunchPath:@"/usr/bin/true" arguments:@[] inDirectory:nil];
	[task terminate];

	NSError *error = nil;
	XCTAssertFalse([task launchTask:&error]);
	XCTAssertEqualObjects(error.domain, NSCocoaErrorDomain);
	XCTAssertEqual(error.code, NSUserCancelledError);
}

- (void)testAsyncTimeoutCompletesExactlyOnce
{
	static void *queueKey = &queueKey;
	dispatch_queue_t queue = dispatch_queue_create("org.gitx.tests.task-timeout", DISPATCH_QUEUE_SERIAL);
	dispatch_queue_set_specific(queue, queueKey, queueKey, NULL);
	XCTestExpectation *completionExpectation = [self expectationWithDescription:@"timeout completion"];
	XCTestExpectation *duplicateExpectation = [self expectationWithDescription:@"duplicate completion"];
	duplicateExpectation.inverted = YES;
	__block NSUInteger completionCount = 0;
	PBTask *task = [PBTask taskWithLaunchPath:@"/bin/sleep" arguments:@[ @"0.5" ] inDirectory:nil];
	task.timeout = 0.02;
	[task performTaskOnQueue:queue
		   completionHandler:^(NSData *data, NSError *error) {
			   completionCount += 1;
			   XCTAssertTrue(dispatch_get_specific(queueKey) != NULL);
			   if (completionCount == 1) {
				   XCTAssertNil(data);
				   XCTAssertEqualObjects(error.domain, PBTaskErrorDomain);
				   XCTAssertEqual(error.code, PBTaskTimeoutError);
				   [completionExpectation fulfill];
			   } else {
				   [duplicateExpectation fulfill];
			   }
		   }];
	[self waitForExpectations:@[ completionExpectation ] timeout:0.3];
	[self waitForExpectations:@[ duplicateExpectation ] timeout:0.8];
	XCTAssertEqual(completionCount, (NSUInteger)1);
}

@end
