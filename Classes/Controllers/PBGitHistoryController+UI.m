#import <Quartz/Quartz.h>

#import "PBGitHistoryController.h"
#import "PBGitTree.h"
#import "PBGitRepository.h"
#import "PBGitCommit.h"
#import "PBGitWindowController.h"
#import "PBQLTextView.h"
#import "PBDiffWindowController.h"
#import "GitX-Swift.h"

@interface PBGitHistoryController (PBFacadePrivate)
- (void)updateKeys;
- (PBGitCommit *)firstCommit;
- (PBHistoryDetailMode)detailMode;
- (PBHistoryExternalPreviews *)externalPreviews;
@end

#pragma clang diagnostic push
// These selectors remain declared on the stable primary façade; this category
// only splits their source-level implementation from nib lifecycle wiring.
#pragma clang diagnostic ignored "-Wobjc-protocol-method-implementation"
@implementation PBGitHistoryController (PBFacadeUI)

- (IBAction)openSelectedFile:(id)sender
{
	NSArray *selectedFiles = [self.treeController selectedObjects];
	if ([selectedFiles count] == 0)
		return;
	PBGitTree *tree = [selectedFiles objectAtIndex:0];
	NSOutlineView *outline = [sender isKindOfClass:NSOutlineView.class] ? sender : [self valueForKey:@"fileBrowser"];
	id item = self.treeController.selectedNodes.firstObject;
	if ([sender isKindOfClass:NSOutlineView.class] && outline.clickedRow >= 0) {
		item = [outline itemAtRow:outline.clickedRow];
		if ([item isKindOfClass:NSTreeNode.class]) tree = ((NSTreeNode *)item).representedObject;
	}
	BOOL (^opener)(NSURL *) = ^BOOL(NSURL *url) {
		return [[NSWorkspace sharedWorkspace] openURL:url];
	};
	__weak PBGitHistoryController *owner = self;
	if ([self.externalPreviews openTree:tree
								 opener:opener
								onError:^(NSError *error) {
									[owner.windowController showErrorSheet:error];
								}]) return;
	(void)[PBHistoryFileOpening openTree:tree outline:outline item:item opener:opener];
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem
{
	SEL action = menuItem.action;

	if (action == @selector(setDetailedView:)) {
		[menuItem setState:(self.detailMode == PBHistoryDetailModeDetails) ? NSControlStateValueOn : NSControlStateValueOff];
	} else if (action == @selector(setTreeView:)) {
		[menuItem setState:(self.detailMode == PBHistoryDetailModeTree) ? NSControlStateValueOn : NSControlStateValueOff];
	} else if (action == @selector(setFlowView:)) {
		[menuItem setState:(self.detailMode == PBHistoryDetailModeFlow) ? NSControlStateValueOn : NSControlStateValueOff];
	}

	if (action == @selector(copy:) || action == @selector(copySHA:) || action == @selector(copyShortName:)) {
		return [GitXCommitCopier canCopyImmutableCommits:self.commitController.selectedObjects];
	}

	if (action == @selector(copyPatch:) || action == @selector(createPatch:)) {
		return self.commitController.selectedObjects.count > 0;
	}

	if ([self respondsToSelector:action]) {
		if (action == @selector(createBranch:) || action == @selector(createTag:)) {
			return self.singleCommitSelected;
		}

		return YES;
	}

	return [[self nextResponder] validateMenuItem:menuItem];
}

- (void)setHistorySearch:(NSString *)searchString mode:(PBHistorySearchMode)mode
{
	[self.searchController setHistorySearch:searchString mode:mode];
}

- (IBAction)selectNext:(id)sender
{
	NSResponder *firstResponder = [[[self view] window] firstResponder];
	if ([firstResponder isKindOfClass:[PBQLTextView class]]) {
		[(PBQLTextView *)firstResponder performFindPanelAction:sender];
		return;
	}

	[self.searchController selectNextResult];
}
- (IBAction)selectPrevious:(id)sender
{
	NSResponder *firstResponder = [[[self view] window] firstResponder];
	if ([firstResponder isKindOfClass:[PBQLTextView class]]) {
		[(PBQLTextView *)firstResponder performFindPanelAction:sender];
		return;
	}

	[self.searchController selectPreviousResult];
}

- (IBAction)selectParentCommit:(id)sender
{
	NSArray *selectedObjects = self.commitController.selectedObjects;
	if (selectedObjects.count != 1) return;

	PBGitCommit *selectedCommit = selectedObjects[0];

	NSArray<GTOID *> *parents = selectedCommit.parents;
	if (parents.count == 0) return;
	/* TODO: This is a merge commit. It would be nice to choose the parent with
	 * the most commits, but for now we will use whatever commit is our first parent.
	 */

	[self selectCommit:parents[0]];
}

- (IBAction)copy:(id)sender
{
	if (![GitXCommitCopier canCopyImmutableCommits:self.commitController.selectedObjects]) return;
	[GitXCommitCopier putStringToPasteboard:[GitXCommitCopier toSHAAndHeadingString:self.commitController.selectedObjects]];
}

- (IBAction)copySHA:(id)sender
{
	if (![GitXCommitCopier canCopyImmutableCommits:self.commitController.selectedObjects]) return;
	[GitXCommitCopier putStringToPasteboard:[GitXCommitCopier toFullSHA:self.commitController.selectedObjects]];
}

- (IBAction)copyShortName:(id)sender
{
	if (![GitXCommitCopier canCopyImmutableCommits:self.commitController.selectedObjects]) return;
	[GitXCommitCopier putStringToPasteboard:[GitXCommitCopier toShortName:self.commitController.selectedObjects]];
}

- (IBAction)copyPatch:(id)sender
{
	PBCommitPatchCopyResult *result = [GitXCommitCopier patchCopyResult:self.commitController.selectedObjects];
	[GitXCommitCopier putStringToPasteboard:result.text];
	if (result.warningMessage) {
		[self.windowController showMessageSheet:result.warningMessage infoText:result.warningInfo];
	}
}

- (IBAction)createPatch:(id)sender
{
	PBCommitPatchExportCoordinator *coordinator = [[PBCommitPatchExportCoordinator alloc] init];
	[coordinator exportCommits:self.commitController.selectedObjects fromWindow:self.view.window];
}

- (IBAction)toggleQLPreviewPanel:(id)sender
{
	if (self.externalPreviews.isClosed) return;
	QLPreviewPanel *panel = [QLPreviewPanel sharedPreviewPanel];
	if (panel.isVisible) {
		[panel close];
	} else {
		[panel updateController];
		[panel makeKeyAndOrderFront:nil];
		[self updateQuicklookForce:YES];
	}
}

- (void)updateQuicklookForce:(BOOL)force
{
	if (![QLPreviewPanel sharedPreviewPanelExists]) return;
	QLPreviewPanel *panel = [QLPreviewPanel sharedPreviewPanel];
	if (panel.currentController != self || (!force && !panel.isVisible)) return;
	[self updateExternalPreviewSelection:panel];
	[panel reloadData];
}

- (void)updateExternalPreviewSelection:(QLPreviewPanel *)panel
{
	__weak PBGitHistoryController *owner = self;
	__weak QLPreviewPanel *weakPanel = panel;
	[self.externalPreviews updateSelection:self.treeController.selectedObjects
									reload:^{
										QLPreviewPanel *currentPanel = weakPanel;
										PBGitHistoryController *currentOwner = owner;
										if (!currentOwner || !currentPanel.isVisible || currentPanel.currentController != currentOwner) return;
										[currentPanel reloadData];
									}];
}

- (IBAction)refresh:(id)sender
{
	[self.repository forceUpdateRevisions];
}

- (void)updateView
{
	[self updateKeys];
}

- (NSResponder *)firstResponder;
{
	return self.commitList;
}

- (BOOL)hasNonlinearPath
{
	return self.commitController.filterPredicate || self.commitController.sortDescriptors.count > 0;
}

- (NSMenu *)tableColumnMenu
{
	NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
	for (NSTableColumn *column in self.commitList.tableColumns) {
		NSMenuItem *item = [[NSMenuItem alloc] init];
		[item setTitle:[[column headerCell] stringValue]];
		[item bind:@"value"
			   toObject:column
			withKeyPath:@"hidden"
				options:[NSDictionary dictionaryWithObject:@"NSNegateBoolean" forKey:NSValueTransformerNameBindingOption]];
		[menu addItem:item];
	}
	return menu;
}

#pragma mark Tree Context Menu Methods

- (void)showCommitsFromTree:(id)sender
{
	// Quote each path so the path-search tokenizer recovers names containing spaces or quotes.
	NSString *searchString = [PBHistorySearchArgumentSyntax joinedArguments:(NSArray<NSString *> *)[sender representedObject]];
	[self setHistorySearch:searchString mode:PBHistorySearchModePath];
}

- (void)checkoutFiles:(id)sender
{
	NSMutableArray *files = [NSMutableArray array];
	for (NSString *filePath in [sender representedObject])
		[files addObject:[filePath stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];

	NSError *error = nil;
	BOOL success = [self.repository checkoutFiles:files fromRefish:self.selectedCommits.firstObject error:&error];
	if (!success) {
		[self.windowController showErrorSheet:error];
	}
}

- (void)diffFilesAction:(id)sender
{
	/* TODO: Move that to the document */
	[PBDiffWindowController showDiffWindowWithFiles:[sender representedObject] fromCommit:self.selectedCommits.firstObject diffCommit:nil];
}

#pragma mark -
#pragma mark File browser

- (NSMenu *)contextMenuForTreeView
{
	NSArray *filePaths = [[self.treeController selectedObjects] valueForKey:@"fullPath"];

	NSMenu *menu = [[NSMenu alloc] init];
	for (NSMenuItem *item in [self menuItemsForPaths:filePaths])
		[menu addItem:item];
	return menu;
}

- (NSArray *)menuItemsForPaths:(NSArray *)paths
{
	PBHistoryMenuBuilder *builder = [self valueForKey:@"menuBuilder"];
	return [builder menuItemsForPaths:paths selectedCommit:self.selectedCommits.firstObject];
}

#pragma mark -
#pragma mark Quick Look

- (BOOL)acceptsPreviewPanelControl:(QLPreviewPanel *)panel
{
	return !self.externalPreviews.isClosed && self.isViewLoaded && self.view.window != nil;
}

- (void)beginPreviewPanelControl:(QLPreviewPanel *)panel
{
	if (self.externalPreviews.isClosed) return;
	[self updateExternalPreviewSelection:panel];
	panel.dataSource = (id<QLPreviewPanelDataSource>)self;
	panel.delegate = (id<QLPreviewPanelDelegate>)self;
	NSLog(@"[GitX] Quick Look began History control with %ld items", (long)self.externalPreviews.itemCount);
}

- (void)endPreviewPanelControl:(QLPreviewPanel *)panel
{
	[self.externalPreviews endPreviewing];
	if (panel.dataSource == (id)self) panel.dataSource = nil;
	if (panel.delegate == self) panel.delegate = nil;
	NSLog(@"[GitX] Quick Look ended History control");
}

- (void)windowWillClose:(NSNotification *)notification
{
	if (notification.object == ([QLPreviewPanel sharedPreviewPanelExists] ? [QLPreviewPanel sharedPreviewPanel] : nil))
		[self.externalPreviews endPreviewing];
}

- (void)closeExternalPreviews
{
	[self.externalPreviews close];
	if (![QLPreviewPanel sharedPreviewPanelExists]) return;
	QLPreviewPanel *panel = [QLPreviewPanel sharedPreviewPanel];
	if (panel.currentController == self) [panel close];
	if (panel.dataSource == (id)self) panel.dataSource = nil;
	if (panel.delegate == self) panel.delegate = nil;
}

#pragma mark <QLPreviewPanelDataSource>

- (NSInteger)numberOfPreviewItemsInPreviewPanel:(id)panel
{
	return panel ? self.externalPreviews.itemCount : self.treeController.selectedObjects.count;
}

- (id<QLPreviewItem>)previewPanel:(id)panel previewItemAtIndex:(NSInteger)index
{
	if (!panel) [self.externalPreviews updateSelection:self.treeController.selectedObjects reload:nil];
	return [self.externalPreviews previewItemAtIndex:index];
}

#pragma mark <QLPreviewPanelDelegate>


- (BOOL)previewPanel:(id)panel handleEvent:(NSEvent *)event
{
	NSOutlineView *browser = [self valueForKey:@"fileBrowser"];
	// redirect all key down events to the table view
	if ([event type] == NSEventTypeKeyDown) {
		[browser keyDown:event];
		return YES;
	}
	return NO;
}

// This delegate method provides the rect on screen from which the panel will zoom.
- (NSRect)previewPanel:(id)panel sourceFrameOnScreenForPreviewItem:(id<QLPreviewItem>)item
{
	NSOutlineView *browser = [self valueForKey:@"fileBrowser"];
	NSTreeNode *first = self.treeController.selectedNodes.firstObject;
	NSInteger index = first ? [browser rowForItem:first] : -1;
	if (index < 0) {
		return NSZeroRect;
	}

	NSRect iconRect = [browser frameOfCellAtColumn:0 row:index];

	// check that the icon rect is visible on screen
	NSRect visibleRect = [browser visibleRect];

	if (!NSIntersectsRect(visibleRect, iconRect)) {
		return NSZeroRect;
	}

	// convert icon rect to screen coordinates
	iconRect = [browser.window.contentView convertRect:iconRect fromView:browser];
	iconRect = [browser.window convertRectToScreen:iconRect];

	return iconRect;
}

@end


@implementation PBGitHistoryController (PBContextMenu)

- (NSArray<NSMenuItem *> *)menuItemsForRef:(PBGitRef *)ref
{
	PBHistoryMenuBuilder *builder = [self valueForKey:@"menuBuilder"];
	return [builder menuItemsForRef:ref];
}

- (NSArray<NSMenuItem *> *)menuItemsForCommits:(NSArray<PBGitCommit *> *)commits
{
	PBHistoryMenuBuilder *builder = [self valueForKey:@"menuBuilder"];
	return [builder menuItemsForCommits:commits];
}

@end
#pragma clang diagnostic pop
