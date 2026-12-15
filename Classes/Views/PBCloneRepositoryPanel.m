//
//  PBCloneRepositoryPanel.m
//  GitX
//
//  Created by Nathan Kinsinger on 2/7/10.
//  Copyright 2010 Nathan Kinsinger. All rights reserved.
//

#import "PBCloneRepositoryPanel.h"
#import "PBRemoteProgressSheet.h"
#import "PBGitDefaults.h"
#import "PBTask.h"
#import "GitX-Swift.h"


@interface PBCloneRepositoryPanel () <NSWindowDelegate>
@end

@implementation PBCloneRepositoryPanel {
	NSOpenPanel *browseRepositoryPanel;
	NSOpenPanel *browseDestinationPanel;

	NSString *path;
	BOOL isBare;
	/// The clone waiting for Git discovery, if any. Closing the panel drops
	/// it, so a clone cancelled while it waited never starts.
	NSUUID *waitingClone;
}


@synthesize repositoryURL;
@synthesize destinationPath;
@synthesize errorMessage;
@synthesize repositoryAccessoryView;
@synthesize cloneButton;

@synthesize isBare;
@synthesize gitDiscovery = _gitDiscovery;


#pragma mark -
#pragma mark PBCloneRepositoryPanel

+ (instancetype)panel
{
	return [[self alloc] initWithWindowNibName:@"PBCloneRepositoryPanel"];
}

- (PBGitBinaryDiscovery *)gitDiscovery
{
	if (!_gitDiscovery)
		_gitDiscovery = PBGitBinaryDiscovery.shared;
	return _gitDiscovery;
}

+ (void)beginCloneRepository:(NSString *)repository toURL:(NSURL *)targetURL isBare:(BOOL)bare
{
	[self beginCloneRepository:repository toURL:targetURL isBare:bare gitDiscovery:PBGitBinaryDiscovery.shared];
}

+ (void)beginCloneRepository:(NSString *)repository toURL:(NSURL *)targetURL isBare:(BOOL)bare gitDiscovery:(PBGitBinaryDiscovery *)gitDiscovery
{
	if (!repository || [repository isEqualToString:@""] || !targetURL || [[targetURL path] isEqualToString:@""])
		return;

	PBCloneRepositoryPanel *clonePanel = [PBCloneRepositoryPanel panel];
	clonePanel.gitDiscovery = gitDiscovery;
	[clonePanel showWindow:self];

	[clonePanel.repositoryURL setStringValue:repository];
	[clonePanel.destinationPath setStringValue:[targetURL path]];
	clonePanel.isBare = bare;

	[clonePanel clone:self];
}


- (void)awakeFromNib
{
	[[self window] setDelegate:self];
	[self.errorMessage setStringValue:@""];
	path = [PBGitDefaults recentCloneDestination];
	if (path)
		[self.destinationPath setStringValue:path];

	browseRepositoryPanel = [NSOpenPanel openPanel];
	[browseRepositoryPanel setTitle:NSLocalizedString(@"Browse for git repository", @"Title for the file selector sheet for the source on the local file system to clone _from_")];
	[browseRepositoryPanel setMessage:NSLocalizedString(@"Select a folder with a git repository", @"Message on the file selector sheet to clone a repository from the local file system")];
	[browseRepositoryPanel setPrompt:NSLocalizedString(@"Select", @"Select (directory on local file system to clone a new repository from)")];
	[browseRepositoryPanel setCanChooseFiles:NO];
	[browseRepositoryPanel setCanChooseDirectories:YES];
	[browseRepositoryPanel setAllowsMultipleSelection:NO];
	[browseRepositoryPanel setCanCreateDirectories:NO];
	[browseRepositoryPanel setAccessoryView:repositoryAccessoryView];

	browseDestinationPanel = [NSOpenPanel openPanel];
	[browseDestinationPanel setTitle:NSLocalizedString(@"Browse clone destination", @"Title for the file selector sheet for the destination of a clone operation")];
	[browseDestinationPanel setMessage:NSLocalizedString(@"Select a folder to clone the git repository into", @"Message on the file selector sheet for the destination of a clone operation")];
	[browseDestinationPanel setPrompt:NSLocalizedString(@"Select", @"Select (destination to clone a new repository to)")];
	[browseDestinationPanel setCanChooseFiles:NO];
	[browseDestinationPanel setCanChooseDirectories:YES];
	[browseDestinationPanel setAllowsMultipleSelection:NO];
	[browseDestinationPanel setCanCreateDirectories:YES];
}


- (void)showErrorSheet:(NSError *)error
{
	NSAlert *alert = [NSAlert alertWithError:error];
	[alert beginSheetModalForWindow:[self window]
				  completionHandler:^(NSModalResponse returnCode) {
					  [self close];
				  }];
}


#pragma mark IBActions

- (IBAction)closeCloneRepositoryPanel:(id)sender
{
	[self close];
}


- (IBAction)clone:(id)sender
{
	if (waitingClone) {
		NSLog(@"[Clone] A clone already waits for Git discovery; ignoring another request");
		return;
	}
	[self.errorMessage setStringValue:@""];

	NSString *url = [self.repositoryURL stringValue];
	if ([url isEqualToString:@""]) {
		[self.errorMessage setStringValue:NSLocalizedString(@"Repository URL is required", @"Error message for missing source location when starting a clone operation")];
		return;
	}

	path = [self.destinationPath stringValue];
	if ([path isEqualToString:@""]) {
		[self.errorMessage setStringValue:NSLocalizedString(@"Destination path is required", @"Error message for missing target location when starting a clone operation")];
		return;
	}

	NSString *destination = path;
	BOOL bare = self.isBare;
	PBGitBinaryDiscovery *discovery = self.gitDiscovery;
	if (!discovery.path)
		NSLog(@"[Clone] Waiting for Git discovery before cloning into %@", destination);
	NSUUID *request = [NSUUID UUID];
	[self updateWaitingClone:request];
	// Right after launch, Git discovery may still be running; the clone waits
	// for it rather than failing for want of a Git. The callback keeps the
	// panel alive, since nothing else owns a scripted clone's panel, and
	// starts the clone only if it still waits.
	[PBRepositoryCloneOperation resolveGitWithDiscovery:discovery
											 completion:^(NSString *_Nullable gitPath, NSError *_Nullable error) {
												 if (self->waitingClone != request) {
													 NSLog(@"[Clone] Dropping the clone into %@: the panel closed while it waited for Git discovery", destination);
													 return;
												 }
												 [self updateWaitingClone:nil];
												 if (!gitPath) {
													 NSLog(@"[Clone] No Git to clone into %@ with: %@", destination, error.localizedDescription);
													 NSError *reason = error ?: [NSError errorWithDomain:@"PBGitBinaryErrorDomain" code:1 userInfo:@{NSLocalizedDescriptionKey : NSLocalizedString(@"No usable Git executable was found.", @"Clone failure when Git discovery found no Git")}];
													 [self showErrorSheet:reason];
													 return;
												 }
												 [self cloneFrom:url into:destination bare:bare gitPath:gitPath];
											 }];
}

/// Records the clone waiting for Git discovery. Clone stays off while one
/// waits, so a second click cannot queue another into the same folder.
- (void)updateWaitingClone:(nullable NSUUID *)request
{
	waitingClone = request;
	[self.cloneButton setEnabled:request == nil];
}

- (void)windowWillClose:(NSNotification *)notification
{
	if (!waitingClone)
		return;
	NSLog(@"[Clone] The panel closed while its clone waited for Git discovery; the clone won't start");
	[self updateWaitingClone:nil];
}

- (void)cloneFrom:(NSString *)url into:(NSString *)destination bare:(BOOL)bare gitPath:(NSString *)gitPath
{
	// The selected Git clones, so any address and repository format it
	// supports works here, with its credential helpers and SSH settings.
	PBRepositoryCloneOperation *operation = [[PBRepositoryCloneOperation alloc] initWithSource:url destinationPath:destination bare:bare gitPath:gitPath];
	NSURL *documentURL = operation.destinationURL;
	NSLog(@"[Clone] Cloning into %@ with %@ (bare=%@)", documentURL.path, gitPath, bare ? @"YES" : @"NO");

	NSString *title = NSLocalizedString(@"Cloning Repository", @"Title of clone dialogue while clone is running");
	// An address can carry a user name and password; the window never shows them.
	NSString *description = [NSString stringWithFormat:NSLocalizedString(@"Cloning repository at: %@", @"Message in clone dialogue while clone is running."), [PBTaskDiagnostics redacted:url]];


	PBRemoteProgressSheet *sheet = [PBRemoteProgressSheet progressSheetWithTitle:title description:description];
	__weak PBRemoteProgressSheet *weakSheet = sheet;
	[sheet
		beginProgressSheetForBlock:^NSError * {
			NSError *error = nil;
			BOOL cloned = [operation
				runReportingProgress:^(NSString *text, double fraction) {
					[weakSheet updateProgressWithFraction:fraction text:text];
				}
							   error:&error];
			return cloned ? nil : error;
		}
		completionHandler:^(NSError *error) {
			if (error) {
				// Git's explanation can repeat the address, so the log keeps only the error's identity.
				NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
				NSLog(@"[Clone] Clone into %@ failed: domain=%@ code=%ld status=%@", documentURL.path, underlying.domain ?: error.domain, (long)(underlying ?: error).code, underlying.userInfo[PBTaskTerminationStatusKey] ?: @"none");
				[self close];
				[self showErrorSheet:error];
				return;
			}

			[[NSDocumentController sharedDocumentController] openDocumentWithContentsOfURL:documentURL
																				   display:YES
																		 completionHandler:^(NSDocument *_Nullable document, BOOL documentWasAlreadyOpen, NSError *_Nullable error) {
																			 if (!document && error) {
																				 NSLog(@"[Clone] Cloned %@, but it could not be opened: %@", documentURL.path, error.localizedDescription);
																				 [self showErrorSheet:error];
																				 return;
																			 }

																			 [self close];

																			 NSString *containingPath = [documentURL.path stringByDeletingLastPathComponent];
																			 [PBGitDefaults setRecentCloneDestination:containingPath];
																			 [self.destinationPath setStringValue:containingPath];
																			 [self.repositoryURL setStringValue:@""];
																		 }];
		}];
}


- (IBAction)browseRepository:(id)sender
{
	[browseRepositoryPanel beginSheetModalForWindow:[self window]
								  completionHandler:^(NSInteger result) {
									  if (result == NSModalResponseOK) {
										  NSURL *url = [[self->browseRepositoryPanel URLs] lastObject];
										  [self.repositoryURL setStringValue:[url path]];
									  }
								  }];
}


- (IBAction)showHideHiddenFiles:(id)sender
{
	// NSOpenPanel's own setting; the private _navView key it once needed is gone.
	BOOL showHidden = [sender state] == NSControlStateValueOn;
	NSLog(@"[Clone] The repository browser %@ hidden files", showHidden ? @"shows" : @"hides");
	browseRepositoryPanel.showsHiddenFiles = showHidden;
}


- (IBAction)browseDestination:(id)sender
{
	[browseDestinationPanel beginSheetModalForWindow:[self window]
								   completionHandler:^(NSInteger result) {
									   if (result == NSModalResponseOK) {
										   NSURL *url = [[self->browseDestinationPanel URLs] lastObject];
										   [self.destinationPath setStringValue:[url path]];
									   }
								   }];
}


@end
