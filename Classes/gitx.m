//
//  gitx.m
//  GitX
//
//  Created by Ciarán Walsh on 15/08/2008.
//  Copyright 2008 __MyCompanyName__. All rights reserved.
//

#import "PBRepositoryFinder.h"
#import "GitXApplicationLocator.h"
#import "GitXScriptingConstants.h"
#import "GitX.h"
#import "PBHistorySearchMode.h"
#import "GitXCommandLineSearch.h"

#import <CoreServices/CoreServices.h>
#import <mach-o/dyld.h>
#import <sys/param.h>


#pragma mark GitX application lookup

static NSString *executablePath(void)
{
	char path[MAXPATHLEN];
	uint32_t size = sizeof(path);
	if (_NSGetExecutablePath(path, &size) != 0)
		return nil;

	// The tool is usually invoked through a symlink (e.g. /usr/local/bin/gitx)
	char resolved[MAXPATHLEN];
	if (!realpath(path, resolved))
		return nil;

	return [NSString stringWithUTF8String:resolved];
}

static GitXApplication *gitXApplication(void)
{
	// This tool ships inside the app bundle at Half Dark.app/Contents/Resources/gitx,
	// so locate the app relative to the tool itself. Looking it up by bundle
	// identifier is unreliable: if another bundle on disk claims the same
	// identifier (e.g. Sparkle's embedded Updater.app in some releases),
	// LaunchServices can resolve to a bundle without our scripting definition
	// and every GitX command crashes with an unrecognized selector.
	NSString *bundlePath = GitXApplicationBundlePathForToolPath(executablePath());
	if (bundlePath)
		return [SBApplication applicationWithURL:[NSURL fileURLWithPath:bundlePath]];

	// Not inside an app bundle (e.g. running from the build directory)
	return [SBApplication applicationWithBundleIdentifier:kGitXBundleIdentifier];
}


#pragma mark Commands handled locally

void usage(char const *programName)
{
	printf("Usage: %s (--help|--version|--git-path)\n", programName);
	printf("   or: %s (--commit)\n", programName);
	printf("   or: %s (--all|--local|--branch) [branch/tag]\n", programName);
	printf("   or: %s <revlist options>\n", programName);
	printf("   or: %s (--diff)\n", programName);
	printf("   or: %s (--init)\n", programName);
	printf("   or: %s (--clone <repository> [destination])\n", programName);
	printf("\n");
	printf("    -h, --help             print this help\n");
	printf("    -v, --version          prints version info for both Half Dark and git\n");
	printf("    --git-path             prints the path to the directory containing git\n");
	printf("\n");
	printf("Repository path\n");
	printf("    By default gitx opens the repository in the current directory.\n");
	printf("    Use --git-dir= to send commands to a repository somewhere else.\n");
	printf("    Note: This must be the first argument.\n");
	printf("\n");
	printf("    --git-dir=<path> [gitx commands]\n");
	printf("                           send the gitx commands to the repository located at <path>\n");
	printf("\n");
	printf("Commit/Stage view\n");
	printf("    -c, --commit           open Half Dark showing uncommitted changes\n");
	printf("\n");
	printf("Branch filter options\n");
	printf("    Add an optional branch or tag name to select that branch using the given branch filter\n");
	printf("\n");
	printf("    --all [branch]         view history for all branches\n");
	printf("    --local [branch]       view history for local branches only\n");
	printf("    --branch [branch]      view history for the selected branch only\n");
	printf("\n");
	printf("RevList options\n");
	printf("    See 'man git-log' and 'man git-rev-list' for options you can pass to gitx\n");
	printf("\n");
	printf("    <branch>               select specific branch or tag\n");
	printf("     -- <path(s)>          show commits touching paths\n");
	printf("\n");
	printf("Diff options\n");
	printf("    See 'man git-diff' for options you can pass to gitx --diff\n");
	printf("\n");
	printf("    -d, --diff [<common diff options>] <commit>{0,2} [--] [<path>...]\n");
	printf("                            shows the diff in a window in Half Dark\n");
	printf("    git diff [options] | gitx\n");
	printf("                            use gitx to pipe diff output to a Half Dark window\n");
	printf("\n");
	printf("Search\n");
	printf("\n");
	printf("    -s<string>, --search=<string>\n");
	printf("                           search for string in Subject, Author or SHA\n");
	printf("    -S<string>, --Search=<string>\n");
	printf("                           commits that introduce or remove an instance of <string>\n");
	printf("    -r<regex>, --regex=<regex>\n");
	printf("                           commits that introduce or remove strings that match <regex>\n");
	printf("    -p<file path>, --path=<file path>\n");
	printf("                           commits that modify the file at file path\n");
	printf("    --raw-search=<git log arguments>\n");
	printf("                           commits that the git log arguments select\n");
	printf("    --saved-search=<name>\n");
	printf("                           runs the saved search with that name in its own mode\n");
	printf("\n");
	printf("Creating repositories\n");
	printf("    These commands will create a git repository and then open it up in Half Dark\n");
	printf("\n");
	printf("    --init                  creates (or reinitializes) a git repository\n");
	printf("    --clone <repository URL> [destination path]\n");
	printf("                            clones the repository (at the specified URL) into the current\n");
	printf("                            directory or into the specified path\n");
	printf("\n");
	exit(1);
}

void version_info(void)
{
	NSString *bundlePath = GitXApplicationBundlePathForToolPath(executablePath());
	NSBundle *bundle = bundlePath ? [NSBundle bundleWithPath:bundlePath] : NSBundle.mainBundle;
	NSString *version = [bundle objectForInfoDictionaryKey:(NSString *)kCFBundleVersionKey];
	printf("Half Dark version %s\n", [version UTF8String]);
	exit(1);
}

#pragma mark -
#pragma mark Commands sent to GitX

void handleSTDINDiff(void)
{
	NSFileHandle *handle = [NSFileHandle fileHandleWithStandardInput];
	NSData *data = [handle readDataToEndOfFile];
	NSString *diff = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];

	if (diff && [diff length] > 0) {
		GitXApplication *gitXApp = gitXApplication();
		[gitXApp setSendMode:kAENoReply];
		[gitXApp activate];
		[gitXApp setSendMode:(kAEWaitReply | kAECanInteract)];
		[gitXApp showDiff:diff];
		NSError *deliveryError = [gitXApp lastError];
		if (deliveryError) {
			const char *message = deliveryError.localizedDescription.UTF8String ?: "Unknown Apple-event delivery error";
			fprintf(stderr, "gitx: could not send piped diff to Half Dark: %s\n", message);
			exit(3);
		}
		exit(0);
	}
}

void handleDiffWithArguments(NSURL *repositoryURL, NSArray *arguments)
{
	GitXApplication *gitXApp = gitXApplication();
	[gitXApp setSendMode:kAENoReply];
	[gitXApp activate];
	[gitXApp performDiffIn:repositoryURL withOptions:arguments];
	exit(0);
}

void handleOpenRepository(NSURL *repositoryURL, NSArray *arguments)
{
#if DEBUG
	// Tests run the tool without GitX answering Apple events.
	if ([NSProcessInfo.processInfo.environment[@"GITX_COMMAND_LINE_DRY_RUN"] isEqualToString:@"1"]) {
		printf("open %s\n", repositoryURL.path.fileSystemRepresentation);
		exit(0);
	}
#endif
	GitXApplication *gitXApp = gitXApplication();
	[gitXApp setSendMode:kAENoReply];
	[gitXApp open:repositoryURL withOptions:arguments];
	[gitXApp activate];
	return;
}

void handleInit(NSURL *repositoryURL)
{
	GitXApplication *gitXApp = gitXApplication();
	[gitXApp createRepository:repositoryURL];

	exit(0);
}

void handleClone(NSURL *repositoryURL, NSMutableArray *arguments)
{
	if ([arguments count]) {
		// GitX reads a relative source against the home folder; the user
		// typed it in this shell's folder.
		NSString *repository = GitXCommandLineCloneSource([arguments objectAtIndex:0], [[NSFileManager defaultManager] currentDirectoryPath]);

		if ([arguments count] > 1) {
			NSURL *url = [NSURL fileURLWithPath:[arguments objectAtIndex:1]];
			if (url)
				repositoryURL = url;
		}

#if DEBUG
		// Tests run the tool without GitX answering Apple events.
		if ([NSProcessInfo.processInfo.environment[@"GITX_COMMAND_LINE_DRY_RUN"] isEqualToString:@"1"]) {
			printf("clone %s -> %s\n", repository.UTF8String, repositoryURL.path.fileSystemRepresentation);
			exit(0);
		}
#endif
		GitXApplication *gitXApp = gitXApplication();
		[gitXApp cloneRepository:repository to:repositoryURL isBare:NO];
	} else {
		printf("Error: --clone needs the URL of the repository to clone.\n");
		exit(2);
	}


	exit(0);
}

GitXDocument *documentForURL(SBElementArray *documents, NSURL *theURL)
{
	for (GitXDocument *document in documents) {
		NSURL *docURL = [document file];
		if ([docURL isEqualTo:theURL]) {
			return document;
		}
	}
	return nil;
}

void handleGitXSearch(NSURL *repositoryURL, PBHistorySearchMode mode, NSString *searchString)
{
	if ([searchString isEqualToString:@""])
		exit(0);

	GitXApplication *gitXApp = gitXApplication();
	[gitXApp open:[NSArray arrayWithObject:repositoryURL]];

	// need to find the document after opening it
	GitXDocument *repositoryDocument = documentForURL([gitXApp documents], repositoryURL);
	if (!repositoryDocument) {
		fprintf(stderr, "gitx: could not find the opened repository document.\n");
		exit(3);
	}
	[repositoryDocument searchString:searchString inMode:mode named:nil];
	if ([gitXApp lastError]) {
		fprintf(stderr, "gitx: could not run the search in Half Dark: %s\n", [gitXApp lastError].localizedDescription.UTF8String);
		exit(3);
	}

	exit(0);
}

void handleGitXSavedSearch(NSURL *repositoryURL, NSString *name)
{
	if (name.length == 0) {
		fprintf(stderr, "gitx: --saved-search needs the name of a saved search.\n");
		exit(1);
	}

	GitXApplication *gitXApp = gitXApplication();
	[gitXApp open:[NSArray arrayWithObject:repositoryURL]];

	GitXDocument *repositoryDocument = documentForURL([gitXApp documents], repositoryURL);
	if (!repositoryDocument) {
		fprintf(stderr, "gitx: could not find the opened repository document.\n");
		exit(3);
	}
	[repositoryDocument searchString:nil inMode:0 named:name];
	NSError *deliveryError = [gitXApp lastError];
	if (deliveryError.code == GitXUnknownSavedSearchScriptingError) {
		fprintf(stderr, "gitx: there is no saved search named \"%s\".\n", name.UTF8String);
		exit(1);
	}
	if (deliveryError) {
		const char *message = deliveryError.localizedDescription.UTF8String ?: "Unknown Apple-event delivery error";
		fprintf(stderr, "gitx: could not run the saved search in Half Dark: %s\n", message);
		exit(3);
	}
	exit(0);
}


#pragma mark -
#pragma mark main

#define kGitDirPrefix @"--git-dir"

/// The folder gitx runs in: the shell's PWD, or the process's own when the environment has no PWD.
static NSString *GitXCommandLineWorkingDirectoryPath(void)
{
	NSString *workingDirectory = [[[NSProcessInfo processInfo] environment] objectForKey:@"PWD"];
	if (workingDirectory.length > 0)
		return workingDirectory;
	char path[MAXPATHLEN];
	if (!getcwd(path, sizeof(path)))
		return nil;
	return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:path length:strlen(path)];
}

NSURL *checkWorkingDirectoryPath(NSString *path)
{
	if (!path)
		return nil;
	NSString *workingDirectory = GitXCommandLineWorkingDirectoryPath();

	// We might be looking at a filesystem path, try to standardize it
	if (!([path hasPrefix:@"/"] || [path hasPrefix:@"~"])) {
		path = [workingDirectory stringByAppendingPathComponent:path];
	}
	path = [path stringByStandardizingPath];

	// The path must exist and point to a directory
	BOOL isDirectory = YES;
	BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDirectory];
	if (!exists || !isDirectory) {
		return nil;
	}

	return [NSURL fileURLWithPath:path];
}

NSURL *workingDirectoryURL(NSMutableArray *arguments)
{
	NSString *workingDirectory = GitXCommandLineWorkingDirectoryPath();
	NSUInteger repositoryScanLimit = GitXCommandLineRepositoryScanLimit(arguments);

	// First check our arguments for a --git-dir option
	for (NSUInteger i = 0; i < repositoryScanLimit; i++) {
		NSString *argument = [arguments objectAtIndex:i];
		NSString *path = nil;

		if (![argument isEqualToString:kGitDirPrefix] && ![argument hasPrefix:kGitDirPrefix @"="]) {
			// That's not a --git-dir argument, don't bother
			continue;
		}

		BOOL isInlinePath = NO;
		if ([argument hasPrefix:kGitDirPrefix @"="]) {
			// We're looking at a --git-dir=, extract the argument
			path = [argument substringFromIndex:[kGitDirPrefix length] + 1];
			isInlinePath = YES;
		} else {
			// We're looking at a --git-dir [arg], next argument is our path
			if (i + 1 == arguments.count) {
				fprintf(stderr, "gitx: --git-dir needs a directory.\n");
				exit(2);
			}
			path = [arguments objectAtIndex:i + 1];
		}

		NSURL *url = checkWorkingDirectoryPath(path);

		// Let's check that this points to a repository
		url = [PBRepositoryFinder workDirForURL:url];
		if (!url) {
			NSLog(@"Fatal: --git-dir \"%@\" does not look like a valid repository.", argument);
			exit(2);
		}

		// Valid --git-dir found, let's drop parsed arguments
		[arguments removeObjectAtIndex:i];
		if (!isInlinePath) {
			[arguments removeObjectAtIndex:i];
		}

		return url;
	}

	// No --git-dir option, let's use the first thing that looks like a path
	for (NSUInteger i = 0; i < repositoryScanLimit; i++) {
		NSString *path = [arguments objectAtIndex:i];

		// Prefer the closest repository, but preserve an existing plain folder
		// so the app can offer to initialize it.
		NSURL *folderURL = checkWorkingDirectoryPath(path);
		if (!folderURL) continue; // Invalid path, let's ignore it
		NSURL *url = [PBRepositoryFinder fileURLForURL:folderURL] ?: folderURL;

		// Valid repository found, lets' drop parsed argument
		[arguments removeObjectAtIndex:i];

		return url;
	}

	// Still no path found, default to the current working directory. Keep a
	// plain folder intact so repository creation is coordinated by the app.
	NSURL *folderURL = checkWorkingDirectoryPath(workingDirectory);
	if (!folderURL) return nil;
	return [PBRepositoryFinder fileURLForURL:folderURL] ?: folderURL;
}

int main(int argc, const char **argv)
{
	@autoreleasepool {
		if (argc >= 2 && (!strcmp(argv[1], "--help") || !strcmp(argv[1], "-h")))
			usage(argv[0]);
		if (argc >= 2 && (!strcmp(argv[1], "--version") || !strcmp(argv[1], "-v")))
			version_info();
		if (argc >= 2 && !strcmp(argv[1], "--git-path")) {
			printf("gitx now uses libgit2 to work.");
			exit(1);
		}

		// gitx can be used to pipe diff output to be displayed in GitX
		if (!isatty(STDIN_FILENO))
			handleSTDINDiff();


		NSMutableArray *arguments = [[[NSProcessInfo processInfo] arguments] mutableCopy];
		[arguments removeObjectAtIndex:0]; // url to executable path is not needed

		// A clone needs a working folder only as its default destination: the
		// shell's own folder, as git clone uses, not a repository it is in.
		if ([arguments.firstObject isEqualToString:@"--clone"]) {
			NSURL *defaultDestination = arguments.count > 2 ? nil : checkWorkingDirectoryPath(GitXCommandLineWorkingDirectoryPath());
			if (arguments.count == 2 && !defaultDestination) {
				printf("Could not find a git working directory.\n");
				exit(1);
			}
			[arguments removeObjectAtIndex:0];
			handleClone(defaultDestination, arguments);
		}

		// From this point, we require a working directory and the arguments
		NSURL *wdURL = workingDirectoryURL(arguments);
		if (!wdURL) {
			printf("Could not find a git working directory.\n");
			exit(1);
		}

		if ([arguments count]) {
			NSString *firstArgument = [arguments objectAtIndex:0];

			if ([firstArgument isEqualToString:@"--diff"] || [firstArgument isEqualToString:@"-d"]) {
				[arguments removeObjectAtIndex:0];
				handleDiffWithArguments(wdURL, arguments);
			}

			if ([firstArgument isEqualToString:@"--init"]) {
				[arguments removeObjectAtIndex:0];
				handleInit(wdURL);
			}

			// After a repository selector, as in `gitx --git-dir=<path> --clone
			// <source>`, the selected repository is the default destination.
			if ([firstArgument isEqualToString:@"--clone"]) {
				[arguments removeObjectAtIndex:0];
				handleClone(wdURL, arguments);
			}

			NSString *savedSearchName = GitXCommandLineSavedSearchName(arguments);
			if (savedSearchName)
				handleGitXSavedSearch(wdURL, savedSearchName);

			PBHistorySearchMode mode;
			if ((mode = GitXCommandLineSearchModeForArgument(firstArgument))) {
				handleGitXSearch(wdURL, mode, GitXCommandLineSearchQuery(arguments, mode));
			}

			if ([firstArgument isEqualToString:@"--"]) {
				[arguments removeObjectAtIndex:0];
				handleGitXSearch(wdURL, PBHistorySearchModePath, GitXCommandLineLiteralPathQuery(arguments));
			}
		}

		// No commands handled by gitx, open the current dir in GitX with the arguments
		handleOpenRepository(wdURL, arguments);

		return 0;
	}
}
