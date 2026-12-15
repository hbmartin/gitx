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


@implementation PBCloneRepositoryPanel


@synthesize repositoryURL;
@synthesize destinationPath;
@synthesize errorMessage;
@synthesize repositoryAccessoryView;

@synthesize isBare;


#pragma mark -
#pragma mark PBCloneRepositoryPanel

+ (id)panel
{
	return [[self alloc] initWithWindowNibName:@"PBCloneRepositoryPanel"];
}

+ (void)beginCloneRepository:(NSString *)repository toURL:(NSURL *)targetURL isBare:(BOOL)bare
{
	if (!repository || [repository isEqualToString:@""] || !targetURL || [[targetURL path] isEqualToString:@""])
		return;

	PBCloneRepositoryPanel *clonePanel = [PBCloneRepositoryPanel panel];
	[clonePanel showWindow:self];

	[clonePanel.repositoryURL setStringValue:repository];
	[clonePanel.destinationPath setStringValue:[targetURL path]];
	clonePanel.isBare = bare;

	[clonePanel clone:self];
}


- (void)awakeFromNib
{
	[self window];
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

	// The selected Git clones, so any address and repository format it
	// supports works here, with its credential helpers and SSH settings.
	PBRepositoryCloneOperation *operation = [[PBRepositoryCloneOperation alloc] initWithSource:url destinationPath:path bare:self.isBare];
	NSURL *documentURL = operation.destinationURL;
	NSLog(@"[Clone] Cloning into %@ with the selected Git (bare=%@)", documentURL.path, self.isBare ? @"YES" : @"NO");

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
	// This uses undocumented OpenPanel features to show hidden files (required for 10.5 support)
	NSNumber *showHidden = [NSNumber numberWithBool:[sender state] == NSControlStateValueOn];
	[[browseRepositoryPanel valueForKey:@"_navView"] setValue:showHidden forKey:@"showsHiddenFiles"];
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
