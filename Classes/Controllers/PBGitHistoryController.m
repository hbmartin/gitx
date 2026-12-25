//
//  PBGitHistoryView.m
//  GitX
//
//  Created by Pieter de Bie on 19-09-08.
//  Copyright 2008 __MyCompanyName__. All rights reserved.
//

#import <Quartz/Quartz.h>

#import "PBGitHistoryController.h"
#import "PBGitTree.h"
#import "PBGitRef.h"
#import "PBGitHistoryList.h"
#import "PBGitRevSpecifier.h"
#import "PBWebHistoryController.h"
#import "PBGitGradientBarView.h"
#import "PBDiffWindowController.h"
#import "PBGitDefaults.h"
#import "PBGitRepositoryWatcher.h"
#import "PBQLTextView.h"
#import "GLFileView.h"
#import "PBGitRevisionRow.h"
#import "PBGitRevisionCell.h"
#import "PBGitStash.h"
#import "PBUncommittedChanges.h"
#import "PBGitIndex.h"
#import "GitX-Swift.h"

#define kHistorySelectedDetailIndexKey @"PBHistorySelectedDetailIndex"

@interface PBGitHistoryController (PBPreviewLifecycle)
- (void)closeExternalPreviews;
@end

@interface PBGitHistoryController () {
	IBOutlet NSArrayController *commitController;
	IBOutlet NSTreeController *treeController;
	IBOutlet PBWebHistoryController *webHistoryController;
	IBOutlet GLFileView *fileView;
	IBOutlet PBHistorySearchController *searchController;

	__weak IBOutlet NSSearchField *searchField;
	__weak IBOutlet NSOutlineView *fileBrowser;
	__weak IBOutlet PBCommitList *commitList;
	__weak IBOutlet NSSplitView *historySplitView;
	__weak IBOutlet PBGitGradientBarView *upperToolbarView;
	__weak IBOutlet PBGitGradientBarView *scopeBarView;
	__weak IBOutlet NSButton *allBranchesFilterItem;
	__weak IBOutlet NSButton *localRemoteBranchesFilterItem;
	__weak IBOutlet NSButton *selectedBranchFilterItem;
	__weak IBOutlet PBFlowDeltaAdapterView *flowAdapterView;

	NSInteger selectedCommitDetailsIndex;
	BOOL forceSelectionUpdate;
	PBGitTree *gitTree;
	NSArray<PBGitCommit *> *webCommits;
	NSArray<PBGitCommit *> *selectedCommits;
	PBUncommittedChanges *uncommittedChanges;
	PBHistoryStateCoordinator *stateCoordinator;
	PBHistoryTreePresentation *treePresentation;
	PBHistoryExternalPreviews *externalPreviews;
	PBHistoryMenuBuilder *menuBuilder;
	PBHistoryTableInteractionCoordinator *tableInteractionCoordinator;
	PBStagingViewController *stagingViewController;
	BOOL pendingUncommittedSelection;
}

- (void)setStagingPaneVisible:(BOOL)visible;

- (void)updateBranchFilterMatrix;
- (void)restoreFileBrowserSelection;
- (void)saveFileBrowserSelection;
- (void)updateUncommittedChanges;

@end


#pragma clang diagnostic push
// Public façade methods implemented in the PBFacadeUI category remain part of
// this runtime class; splitting the source keeps the nib-owning implementation focused.
#pragma clang diagnostic ignored "-Wincomplete-implementation"
@implementation PBGitHistoryController
@synthesize webCommits, gitTree, commitController;
@synthesize searchController;
@synthesize commitList;
@synthesize treeController;
@synthesize selectedCommits;

- (void)awakeFromNib
{
	/* FIXME: Be careful with this method: since PBGitRevisionRow & PBGitRevisionCell
	 * have this controller in their outlets, this method is called *really* often
	 * (vs. the expected *once*)
	 */
}

- (void)loadView
{
	[super loadView];

	[PBHistoryTableInteractionCoordinator configureSplitViewPersistence:historySplitView];

	PBGitRepository *repository = self.repository;
	stateCoordinator = [PBHistoryStateCoordinator new];
	externalPreviews = [PBHistoryExternalPreviews new];
	PBApplicationPreferences *preferences = [PBApplicationComposition sharedComposition].applicationPreferences;
	self.selectedCommitDetailsIndex = [stateCoordinator detailModeForPersistedIndex:[preferences integerForKey:kHistorySelectedDetailIndexKey]];
	treePresentation = [[PBHistoryTreePresentation alloc] initWithRepository:repository];
	menuBuilder = [[PBHistoryMenuBuilder alloc] initWithRepository:repository];
	tableInteractionCoordinator = [[PBHistoryTableInteractionCoordinator alloc] initWithOwner:self commitList:commitList stateCoordinator:stateCoordinator];
	commitList.delegate = tableInteractionCoordinator;
	commitList.dataSource = tableInteractionCoordinator;

	[commitController addObserver:self
						  keyPath:@"selection"
						  options:0
							block:^(MAKVONotification *notification) {
								PBGitHistoryController *observer = notification.observer;
								[observer updateKeys];
							}];

	[commitController addObserver:self
						  keyPath:@"arrangedObjects.@count"
						  options:NSKeyValueObservingOptionInitial
							block:^(MAKVONotification *notification) {
								PBGitHistoryController *observer = notification.observer;
								[observer reselectCommitAfterUpdate];
							}];

	[treeController addObserver:self
						keyPath:@"selection"
						options:0
						  block:^(MAKVONotification *notification) {
							  PBGitHistoryController *observer = notification.observer;
							  [observer updateQuicklookForce:NO];
							  [observer saveFileBrowserSelection];
						  }];

	[repository.revisionList addObserver:self
								 keyPath:@"isUpdating"
								 options:0
								   block:^(MAKVONotification *notification) {
									   PBGitHistoryController *observer = notification.observer;
									   [observer reselectCommitAfterUpdate];
								   }];

	[repository addObserver:self
					keyPath:@"currentBranch"
					options:0
					  block:^(MAKVONotification *notification) {
						  PBGitHistoryController *observer = notification.observer;
						  observer->forceSelectionUpdate = YES;
						  [observer->stateCoordinator beginRevisionSelectionForSnapshot:observer.repository.revisionList.commits
																			 isUpdating:observer.repository.revisionList.isUpdating];
						  // Reset the sorting
						  if ([[observer.commitController sortDescriptors] count]) {
							  [observer.commitController setSortDescriptors:[NSArray array]];
							  [observer.commitController rearrangeObjects];
						  }

						  [observer updateBranchFilterMatrix];
					  }];

	[repository addObserver:self
					keyPath:@"refs"
					options:0
					  block:^(MAKVONotification *notification) {
						  PBGitHistoryController *observer = notification.observer;
						  [observer.commitController rearrangeObjects];
					  }];

	[repository addObserver:self
					keyPath:@"currentBranchFilter"
					options:0
					  block:^(MAKVONotification *notification) {
						  PBGitHistoryController *observer = notification.observer;
						  [PBGitDefaults setBranchFilter:observer.repository.currentBranchFilter];
						  [observer updateBranchFilterMatrix];
					  }];

	forceSelectionUpdate = YES;
	NSSize cellSpacing = [commitList intercellSpacing];
	cellSpacing.height = 0;
	[commitList setIntercellSpacing:cellSpacing];
	commitList.allowsMultipleSelection = YES;
	commitList.accessibilityIdentifier = @"CommitList";
	[fileBrowser setTarget:self];
	[fileBrowser setDoubleAction:@selector(openSelectedFile:)];
	fileBrowser.delegate = (id<NSOutlineViewDelegate>)self;
	fileBrowser.allowsMultipleSelection = YES;
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(historyTreeSettingsDidChange:)
												 name:@"PBHistoryTreeSettingsDidChangeNotification"
											   object:nil];

	if (!repository.currentBranch) {
		[repository reloadRefs];
		[repository readCurrentBranch];
	} else
		[repository lazyReload];

	if (![repository hasSVNRemote]) {
		// Remove the SVN revision table column for repositories with no SVN remote configured
		[commitList removeTableColumn:[commitList tableColumnWithIdentifier:@"GitSVNRevision"]];
	}

	// Set a sort descriptor for the subject column in the history list, as
	// It can't be sorted by default (because it's bound to a PBGitCommit)
	[[commitList tableColumnWithIdentifier:@"SubjectColumn"] setSortDescriptorPrototype:[[NSSortDescriptor alloc] initWithKey:@"subject" ascending:YES]];
	// Add a menu that allows a user to select which columns to view
	[[commitList headerView] setMenu:[self tableColumnMenu]];

	[commitList registerForDraggedTypes:[NSArray arrayWithObject:@"PBGitRef"]];

	commitList.target = tableInteractionCoordinator;
	commitList.doubleAction = @selector(didDoubleClickCommitList:);

	[upperToolbarView setTopShade:237 / 255.0f bottomShade:216 / 255.0f];
	[scopeBarView setTopColor:[NSColor colorWithCalibratedHue:0.579 saturation:0.068 brightness:0.898 alpha:1.000]
				  bottomColor:[NSColor colorWithCalibratedHue:0.579 saturation:0.119 brightness:0.765 alpha:1.000]];
	[self updateBranchFilterMatrix];

	// listen for updates
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_repositoryUpdatedNotification:) name:PBGitRepositoryEventNotification object:repository];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(indexUpdated:) name:PBGitIndexIndexUpdated object:repository.index];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(historySortingPreferenceChanged:) name:PBGitHistorySortingPreferenceDidChangeNotification object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(historyTraversalSettingsDidChange:)
												 name:@"PBHistoryTraversalSettingsDidChangeNotification"
											   object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(applicationDidBecomeActive:) name:NSApplicationDidBecomeActiveNotification object:nil];
	[self updateUncommittedChanges];
	// Populate the Uncommitted Changes row on open; the History view owns
	// the index lifecycle now that the standalone Commit view is gone.
	[repository.index refresh];

	[super awakeFromNib];
}

- (void)indexUpdated:(NSNotification *)notification
{
	[self updateUncommittedChanges];
}

- (void)historySortingPreferenceChanged:(NSNotification *)notification
{
	if (![PBGitDefaults historyColumnSortingEnabled]) commitController.sortDescriptors = @[];
	[commitController rearrangeObjects];
	[commitList reloadData];
}

- (void)historyTraversalSettingsDidChange:(NSNotification *)notification
{
	NSLog(@"[GitX] History traversal setting changed; reloading revisions");
	[self.repository forceUpdateRevisions];
}

- (BOOL)uncommittedChangesSelected
{
	return [self.selectedCommits.firstObject isKindOfClass:PBUncommittedChanges.class];
}

- (void)selectUncommittedChanges
{
	if (uncommittedChanges) {
		self.selectedCommitDetailsIndex = PBHistoryDetailModeDetails;
		[commitController setSelectedObjects:@[ uncommittedChanges ]];
		return;
	}
	// The row only exists while the repository is dirty; refresh the index
	// and let updateUncommittedChanges consume this intent when it appears.
	NSLog(@"[GitX] Deferring Uncommitted Changes selection until the index refresh lands");
	pendingUncommittedSelection = YES;
	[self.repository.index refresh];
}

- (void)updateUncommittedChanges
{
	BOOL consumedPendingSelection = pendingUncommittedSelection;
	BOOL wasSelected = self.uncommittedChangesSelected || pendingUncommittedSelection;
	pendingUncommittedSelection = NO;
	BOOL isDirty = self.repository.index.indexChanges.count > 0;
	if (isDirty) {
		if (!uncommittedChanges) {
			uncommittedChanges = [[PBUncommittedChanges alloc] initWithRepository:self.repository];
			((PBHistoryArrayController *)commitController).pinnedObject = uncommittedChanges;
			if (consumedPendingSelection)
				self.selectedCommitDetailsIndex = PBHistoryDetailModeDetails;
			if (wasSelected) [commitController setSelectedObjects:@[ uncommittedChanges ]];
		} else {
			[uncommittedChanges refreshFromRepository];
			NSArray *arrangedCommits = commitController.arrangedObjects;
			NSUInteger row = [arrangedCommits indexOfObjectIdenticalTo:uncommittedChanges];
			if (row != NSNotFound)
				[commitList reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:row] columnIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, commitList.numberOfColumns)]];
			if (consumedPendingSelection) {
				self.selectedCommitDetailsIndex = PBHistoryDetailModeDetails;
				[commitController setSelectedObjects:@[ uncommittedChanges ]];
			}
			if (wasSelected) {
				if (self.detailMode == PBHistoryDetailModeTree)
					[self updateKeys];
				// In the Details tab the staging pane observes the index
				// itself, so no explicit refresh is needed here.
			}
		}
	} else {
		uncommittedChanges = nil;
		((PBHistoryArrayController *)commitController).pinnedObject = nil;
		if (wasSelected) {
			PBGitCommit *newest = self.firstCommit;
			[commitController setSelectedObjects:newest ? @[ newest ] : @[]];
		}
	}
	tableInteractionCoordinator.hasWorkingState = uncommittedChanges != nil;
	[self updateStatus];
}

- (void)_repositoryUpdatedNotification:(NSNotification *)notification
{
	PBGitRepositoryWatcherEventType eventType = [(NSNumber *)[[notification userInfo] objectForKey:kPBGitRepositoryEventTypeUserInfoKey] unsignedIntValue];
	if (eventType & PBGitRepositoryWatcherEventTypeGitDirectory) {
		// refresh if the .git repository is modified
		[self refresh:self];
	}
	if (eventType & (PBGitRepositoryWatcherEventTypeWorkingDirectory | PBGitRepositoryWatcherEventTypeIndex)) {
		// Keep the Uncommitted Changes row and staging pane current; the
		// History view owns this refresh now that the standalone Commit
		// view is gone.
		[self.repository.index refresh];
	}
}

- (void)applicationDidBecomeActive:(NSNotification *)notification
{
	// Skip hidden windows: the stat-cache refresh writes .git/index, and a
	// headless controller (e.g. app-hosted tests) must not trigger watcher
	// churn for a window nobody can see.
	if (!self.view.window.isVisible)
		return;
	BOOL shouldRefresh = [PBRepositoryRefreshPolicy shouldRefreshStatCacheAfterApplicationActivation];
	NSLog(@"[GitX] Application activation %@ the index stat-cache refresh", shouldRefresh ? @"triggered" : @"skipped");
	if (shouldRefresh) {
		[self.repository.index refreshStatCache];
	}
}

- (void)reselectCommitAfterUpdate
{
	[self updateStatus];
	if ([self.selectedCommits.firstObject isKindOfClass:PBUncommittedChanges.class] && uncommittedChanges) {
		[commitController setSelectedObjects:@[ uncommittedChanges ]];
		return;
	}
	PBGitHistoryList *historyList = self.repository.revisionList;
	PBHistorySelectionUpdate selectionUpdate = [stateCoordinator selectionUpdateForForceSelection:forceSelectionUpdate
																					 hasSelection:self.selectedCommits.count > 0
																					   isUpdating:historyList.isUpdating
																						 snapshot:historyList.commits
																					   hasCommits:historyList.commits.count > 0];
	if (selectionUpdate == PBHistorySelectionUpdateWaitForSnapshot) {
		NSLog(@"[GitX] Retaining explicit History selection until a replacement snapshot is available");
		return;
	}
	if (selectionUpdate == PBHistorySelectionUpdatePreserve) {
		NSArray<PBGitCommit *> *preservedSelection = [stateCoordinator preservedSelection:self.selectedCommits inContent:commitController.content];
		if (preservedSelection) {
			[commitController setSelectedObjects:preservedSelection];
			return;
		}
	}

	if ([self.repository.currentBranch isSimpleRef])
		[self selectCommit:[self.repository OIDForRef:self.repository.currentBranch.ref]];
	else
		[self selectCommit:self.firstCommit.OID];
}

- (void)updateKeys
{
	NSArray<PBGitCommit *> *newSelectedCommits = [stateCoordinator normalizedSelection:commitController.selectedObjects];
	if (![newSelectedCommits isEqualToArray:commitController.selectedObjects])
		[commitController setSelectedObjects:newSelectedCommits];
	if (![self.selectedCommits isEqualToArray:newSelectedCommits]) {
		self.selectedCommits = newSelectedCommits;
	}

	PBGitCommit *firstSelectedCommit = self.selectedCommits.firstObject;
	if (!firstSelectedCommit) {
		[self setStagingPaneVisible:NO];
		self.gitTree = nil;
		if (self.webCommits.count) self.webCommits = @[];
		return;
	}
	self.selectedCommitDetailsIndex = [stateCoordinator detailModeForCurrentMode:self.detailMode selectionCount:self.selectedCommits.count];

	switch (self.detailMode) {
		case PBHistoryDetailModeTree:
			[self setStagingPaneVisible:NO];
			[self rebuildFileBrowserTreeForCommit:firstSelectedCommit];
			break;
		case PBHistoryDetailModeFlow:
			// The Flow adapter observes the selection itself. The hidden Details
			// and Tree panes keep their last content rather than rendering a diff
			// or mounting the staging pane for a selection nobody can see.
			[self setStagingPaneVisible:NO];
			break;
		case PBHistoryDetailModeDetails: {
			BOOL showStagingPane = [stateCoordinator shouldShowStagingForSelection:self.selectedCommits];
			[self setStagingPaneVisible:showStagingPane];
			if (showStagingPane) {
				// The staging pane owns the working-state presentation; leave
				// webCommits untouched so the hidden detail view neither renders
				// the read-only working-state diff nor loses its last commit.
				return;
			}
			if (![self.webCommits isEqualToArray:self.selectedCommits]) {
				self.webCommits = self.selectedCommits;
			}
			break;
		}
	}
}

- (PBHistoryDetailMode)detailMode
{
	return [stateCoordinator detailModeForPersistedIndex:self.selectedCommitDetailsIndex];
}

- (void)setStagingPaneVisible:(BOOL)visible
{
	if (visible && !stagingViewController) {
		stagingViewController = [[PBStagingViewController alloc] initWithRepository:self.repository hostController:self];
		NSView *hostView = webHistoryController.view.superview;
		NSView *paneView = stagingViewController.view;
		paneView.translatesAutoresizingMaskIntoConstraints = NO;
		[hostView addSubview:paneView];
		[NSLayoutConstraint activateConstraints:@[
			[paneView.topAnchor constraintEqualToAnchor:hostView.topAnchor],
			[paneView.bottomAnchor constraintEqualToAnchor:hostView.bottomAnchor],
			[paneView.leadingAnchor constraintEqualToAnchor:hostView.leadingAnchor],
			[paneView.trailingAnchor constraintEqualToAnchor:hostView.trailingAnchor],
		]];
		NSLog(@"[GitX] Created the staging pane inside the Details tab");
	}
	if (!stagingViewController)
		return;

	stagingViewController.view.hidden = !visible;
	webHistoryController.view.hidden = visible;
	if (visible) {
		[stagingViewController updateView];
	}
}

- (void)historyTreeSettingsDidChange:(NSNotification *)notification
{
	if (self.detailMode != PBHistoryDetailModeTree) return;
	PBGitCommit *commit = self.selectedCommits.firstObject;
	if (!commit) return;
	[self rebuildFileBrowserTreeForCommit:commit];
}

- (void)rebuildFileBrowserTreeForCommit:(PBGitCommit *)commit
{
	[stateCoordinator performAutomaticSelection:^{
		self.gitTree = [self->treePresentation treeForCommit:commit];
		[self restoreFileBrowserSelection];
	}];
}

- (void)outlineView:(NSOutlineView *)outlineView
	willDisplayCell:(NSTextFieldCell *)cell
	 forTableColumn:(NSTableColumn *)tableColumn
			   item:(id)item
{
	if (outlineView != fileBrowser || ![item isKindOfClass:NSTreeNode.class]) return;
	PBGitTree *tree = [(NSTreeNode *)item representedObject];
	if (![tree isKindOfClass:PBGitTree.class]) return;
	cell.stringValue = [treePresentation displayTitleForTree:tree];
	cell.lineBreakMode = NSLineBreakByTruncatingHead;
}

- (NSString *)outlineView:(NSOutlineView *)outlineView
		   toolTipForCell:(NSCell *)cell
					 rect:(NSRectPointer)rect
			  tableColumn:(NSTableColumn *)tableColumn
					 item:(id)item
			mouseLocation:(NSPoint)mouseLocation
{
	if (outlineView != fileBrowser || ![item isKindOfClass:NSTreeNode.class]) return nil;
	PBGitTree *tree = [(NSTreeNode *)item representedObject];
	return [tree isKindOfClass:PBGitTree.class] ? [treePresentation toolTipForTree:tree] : nil;
}

- (BOOL)singleCommitSelected
{
	return self.selectedCommits.count == 1 && ![self.selectedCommits.firstObject isKindOfClass:PBUncommittedChanges.class];
}

+ (NSSet *)keyPathsForValuesAffectingSingleCommitSelected
{
	return [NSSet setWithObjects:@"selectedCommits", nil];
}

- (BOOL)singleNonHeadCommitSelected
{
	return self.singleCommitSelected && ![self.selectedCommits.firstObject isOnHeadBranch];
}

+ (NSSet *)keyPathsForValuesAffectingSingleNonHeadCommitSelected
{
	return [self keyPathsForValuesAffectingSingleCommitSelected];
}

- (void)updateBranchFilterMatrix
{
	PBGitRepository *repository = self.repository;
	PBHistoryBranchFilterPresentation *presentation = [stateCoordinator branchFilterPresentationForSimpleBranch:repository.currentBranch.isSimpleRef
																										 filter:repository.currentBranchFilter
																								  selectedTitle:repository.currentBranch.title ?: @""
																										 remote:repository.currentBranch.ref.isRemote];
	allBranchesFilterItem.enabled = presentation.allEnabled;
	localRemoteBranchesFilterItem.enabled = presentation.localEnabled;
	allBranchesFilterItem.state = presentation.allState;
	localRemoteBranchesFilterItem.state = presentation.localState;
	selectedBranchFilterItem.state = presentation.selectedState;
	selectedBranchFilterItem.title = presentation.selectedTitle;
	[selectedBranchFilterItem sizeToFit];
	localRemoteBranchesFilterItem.title = presentation.localTitle;
}

- (PBGitCommit *)firstCommit
{
	NSArray *arrangedObjects = [commitController arrangedObjects];
	for (PBGitCommit *commit in arrangedObjects)
		if (![commit isKindOfClass:PBUncommittedChanges.class]) return commit;

	return nil;
}

- (BOOL)isCommitSelected
{
	return [self.selectedCommits isEqualToArray:[commitController selectedObjects]];
}

- (void)setSelectedCommitDetailsIndex:(NSInteger)detailsIndex
{
	if (selectedCommitDetailsIndex == detailsIndex)
		return;

	selectedCommitDetailsIndex = detailsIndex;
	[[PBApplicationComposition sharedComposition].applicationPreferences setInteger:selectedCommitDetailsIndex forKey:kHistorySelectedDetailIndexKey];
	forceSelectionUpdate = YES;
	[self updateKeys];
}

- (NSInteger)selectedCommitDetailsIndex
{
	return selectedCommitDetailsIndex;
}

- (void)updateStatus
{
	self.isBusy = self.repository.revisionList.isUpdating;
	self.status = [stateCoordinator statusForArrangedCount:[[commitController arrangedObjects] count] hasWorkingState:uncommittedChanges != nil];
}

- (void)restoreFileBrowserSelection
{
	[stateCoordinator performAutomaticSelection:^{
		NSIndexPath *path = [self->stateCoordinator treeSelectionIndexPathForChildren:self.treeController.content treeMode:self.detailMode == PBHistoryDetailModeTree];
		if (path) [self.treeController setSelectionIndexPath:path];
	}];
}

- (void)saveFileBrowserSelection
{
	[stateCoordinator saveFileBrowserSelectionFromSelectedObjects:treeController.selectedObjects hasContent:[treeController.content count] > 0];
}

- (IBAction)setDetailedView:(id)sender
{
	self.selectedCommitDetailsIndex = PBHistoryDetailModeDetails;
	forceSelectionUpdate = YES;
}

- (IBAction)setTreeView:(id)sender
{
	self.selectedCommitDetailsIndex = PBHistoryDetailModeTree;
	forceSelectionUpdate = YES;
}

- (IBAction)setFlowView:(id)sender
{
	self.selectedCommitDetailsIndex = PBHistoryDetailModeFlow;
	forceSelectionUpdate = YES;
}

- (IBAction)setBranchFilter:(id)sender
{
	PBGitRepository *repository = self.repository;

	repository.currentBranchFilter = [(NSView *)sender tag];
	[PBGitDefaults setBranchFilter:repository.currentBranchFilter];
	[self updateBranchFilterMatrix];
	forceSelectionUpdate = YES;
}

- (void)keyDown:(NSEvent *)event
{
	if ([[event charactersIgnoringModifiers] isEqualToString:@"f"] && [event modifierFlags] & NSEventModifierFlagOption && [event modifierFlags] & NSEventModifierFlagCommand)
		[self.windowController.window makeFirstResponder:searchField];
	else
		[super keyDown:event];
}

- (IBAction)performFindPanelAction:(id)sender
{
	[self.windowController.window makeFirstResponder:self->searchField];
}

// NSSearchField (actually textfields in general) prevent the normal Find operations from working. Setup custom actions for the
// next and previous menuitems (in MainMenu.nib) so they will work when the search field is active. When searching for text in
// a file make sure to call the Find panel's action method instead.
- (void)scrollSelectionToTopOfViewFrom:(NSInteger)oldIndex
{
	if (oldIndex == NSNotFound)
		oldIndex = 0;

	NSInteger newIndex = commitController.selectionIndexes.firstIndex;
	NSInteger visibleRows = lround(commitList.superview.bounds.size.height / commitList.rowHeight);
	newIndex = [stateCoordinator adjustedScrollRowForSelectionRow:newIndex oldRow:oldIndex visibleRows:visibleRows contentCount:[commitController.content count]];

	if (newIndex != oldIndex) {
		commitList.useAdjustScroll = YES;
	}

	[commitList scrollRowToVisible:newIndex];
	commitList.useAdjustScroll = NO;
}

- (NSArray *)selectedObjectsForOID:(GTOID *)commitOID
{
	return [stateCoordinator selectedObjectsForOID:commitOID content:commitController.content fallback:self.firstCommit];
}

- (void)selectCommit:(GTOID *)commitOID
{
	if (!forceSelectionUpdate && [[[commitController.selectedObjects lastObject] OID] isEqual:commitOID]) {
		return;
	}

	NSArray *selectedObjects = [self selectedObjectsForOID:commitOID];
	[commitController setSelectedObjects:selectedObjects];

	NSInteger oldIndex = [[commitController selectionIndexes] firstIndex];
	[self scrollSelectionToTopOfViewFrom:oldIndex];

	forceSelectionUpdate = NO;
}

- (void)closeView
{
	// Detach while the window still owns the repository. A render worker
	// can otherwise release it during MAKVONotificationCenter's dealloc cleanup.
	[self stopObservingAllTargets];
	[[NSNotificationCenter defaultCenter] removeObserver:self];

	[self closeExternalPreviews];
	[searchController closeSearch];
	[tableInteractionCoordinator closeSignaturePresentation];
	[webHistoryController closeView];
	[fileView closeView];
	[stagingViewController closeView];
	stagingViewController = nil;

	[super closeView];
}

- (PBHistoryExternalPreviews *)externalPreviews
{
	return externalPreviews;
}

#pragma mark Table Column Methods

#pragma mark Flow Review

/// View ▸ Flow Review commands reach the Flow tab while the commit list or another History control is focused.
/// The adapter disables them whenever the Flow tab is hidden or shows no report.
- (id)supplementalTargetForAction:(SEL)action sender:(id)sender
{
	if (action == @selector(performHistoryFlowCommand:) && flowAdapterView != nil) {
		return flowAdapterView;
	}
	return [super supplementalTargetForAction:action sender:sender];
}

@end
#pragma clang diagnostic pop
