//
//  GitXCommandLineSearch.m
//  GitX
//

#import "GitXCommandLineSearch.h"

static NSString *const GitXShortBasicSearch = @"-s";
static NSString *const GitXBasicSearch = @"--search=";
static NSString *const GitXShortPickaxeSearch = @"-S";
static NSString *const GitXPickaxeSearch = @"--Search=";
static NSString *const GitXShortRegexSearch = @"-r";
static NSString *const GitXRegexSearch = @"--regex=";
static NSString *const GitXShortPathSearch = @"-p";
static NSString *const GitXPathSearch = @"--path=";
// Raw and saved searches have no short forms: -r is the regex search, and git log owns -n and -R.
static NSString *const GitXRawSearch = @"--raw-search=";
static NSString *const GitXSavedSearch = @"--saved-search=";

NSArray<NSString *> *GitXCommandLineSearchPrefixes(void)
{
	return @[ GitXShortBasicSearch, GitXBasicSearch, GitXShortPickaxeSearch, GitXPickaxeSearch,
			  GitXShortRegexSearch, GitXRegexSearch, GitXShortPathSearch, GitXPathSearch, GitXRawSearch ];
}

PBHistorySearchMode GitXCommandLineSearchModeForArgument(NSString *argument)
{
	if ([argument hasPrefix:GitXShortBasicSearch] || [argument hasPrefix:GitXBasicSearch])
		return PBHistorySearchModeBasic;

	if ([argument hasPrefix:GitXShortPickaxeSearch] || [argument hasPrefix:GitXPickaxeSearch])
		return PBHistorySearchModePickaxe;

	if ([argument hasPrefix:GitXShortRegexSearch] || [argument hasPrefix:GitXRegexSearch])
		return PBHistorySearchModeRegex;

	if ([argument hasPrefix:GitXShortPathSearch] || [argument hasPrefix:GitXPathSearch])
		return PBHistorySearchModePath;

	if ([argument hasPrefix:GitXRawSearch])
		return PBHistorySearchModeRaw;

	return 0;
}

NSUInteger GitXCommandLineRepositoryScanLimit(NSArray<NSString *> *arguments)
{
	BOOL inDiffMode = NO;
	for (NSUInteger index = 0; index < arguments.count; index++) {
		NSString *argument = arguments[index];
		// The arguments after --clone are the clone's source and destination,
		// which may be existing folders but are not the repository to open.
		if ([argument isEqualToString:@"--clone"])
			return index;
		if ([argument isEqualToString:@"--"] ||
			(!inDiffMode && ([argument hasPrefix:GitXSavedSearch] || GitXCommandLineSearchModeForArgument(argument) != 0)))
			return index;
		if ([argument isEqualToString:@"--diff"] || [argument isEqualToString:@"-d"])
			inDiffMode = YES;
	}
	return arguments.count;
}

NSString *_Nullable GitXCommandLineSavedSearchName(NSArray<NSString *> *arguments)
{
	NSString *first = arguments.firstObject;
	if (![first hasPrefix:GitXSavedSearch])
		return nil;
	NSMutableArray<NSString *> *words = [arguments mutableCopy];
	words[0] = [first substringFromIndex:GitXSavedSearch.length];
	return [[words componentsJoinedByString:@" "] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *GitXCommandLineSearchRemovingPrefix(NSString *string)
{
	for (NSString *prefix in GitXCommandLineSearchPrefixes()) {
		if ([string hasPrefix:prefix])
			return [string substringFromIndex:prefix.length];
	}
	return string;
}

NSString *GitXCommandLineSearchQuotedArgument(NSString *argument)
{
	static NSCharacterSet *special;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSMutableCharacterSet *characters = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
		[characters addCharactersInString:@"'\"\\"];
		special = [characters copy];
	});
	if (argument.length > 0 && [argument rangeOfCharacterFromSet:special].location == NSNotFound)
		return argument;
	// A literal search also finds quotes followed by combining marks, which the search tokenizer
	// reads as separate Unicode scalars.
	NSString *escaped = [argument stringByReplacingOccurrencesOfString:@"'"
															withString:@"'\\''"
															   options:NSLiteralSearch
																 range:NSMakeRange(0, argument.length)];
	return [NSString stringWithFormat:@"'%@'", escaped];
}

static NSString *GitXJoinSearchOperands(NSArray<NSString *> *terms, PBHistorySearchMode mode)
{
	if (mode != PBHistorySearchModePath && mode != PBHistorySearchModeRaw)
		return [terms componentsJoinedByString:@" "];

	NSMutableArray<NSString *> *quoted = [NSMutableArray arrayWithCapacity:terms.count];
	for (NSString *term in terms) {
		if (mode == PBHistorySearchModeRaw || term.length > 0)
			[quoted addObject:GitXCommandLineSearchQuotedArgument(term)];
	}
	return [quoted componentsJoinedByString:@" "];
}

NSString *GitXCommandLineSearchQuery(NSArray<NSString *> *arguments, PBHistorySearchMode mode)
{
	NSMutableArray<NSString *> *terms = [arguments mutableCopy];
	if (terms.count > 0) {
		terms[0] = GitXCommandLineSearchRemovingPrefix(terms[0]);
		if (terms[0].length == 0)
			[terms removeObjectAtIndex:0];
	}
	return GitXJoinSearchOperands(terms, mode);
}

NSString *GitXCommandLineLiteralPathQuery(NSArray<NSString *> *paths)
{
	return GitXJoinSearchOperands(paths, PBHistorySearchModePath);
}

// Git's url_is_local_not_ssh: no "://", and no colon before the first slash.
static BOOL GitXCommandLineCloneSourceIsLocalPath(NSString *source)
{
	if ([source containsString:@"://"])
		return NO;
	NSRange colon = [source rangeOfString:@":"];
	NSRange slash = [source rangeOfString:@"/"];
	return colon.location == NSNotFound || (slash.location != NSNotFound && slash.location < colon.location);
}

NSString *GitXCommandLineCloneSource(NSString *source, NSString *directory)
{
	// An existing file or folder keeps its exact name, as GitX keeps it, so a
	// folder whose name ends in a space is cloned rather than a sibling without it.
	if (source.length > 0) {
		BOOL anchored = [source hasPrefix:@"/"] || [source hasPrefix:@"~"];
		NSString *exact = anchored ? source : [directory stringByAppendingPathComponent:source];
		if ([NSFileManager.defaultManager fileExistsAtPath:exact.stringByExpandingTildeInPath])
			return exact;
	}
	// Anything else loses surrounding whitespace before it is classified, so a
	// quoted absolute, "~" or address source is not taken for a relative path.
	NSString *trimmed = [source stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	if (trimmed.length == 0 || [trimmed hasPrefix:@"/"] || [trimmed hasPrefix:@"~"] || !GitXCommandLineCloneSourceIsLocalPath(trimmed))
		return trimmed;
	return [directory stringByAppendingPathComponent:trimmed];
}
