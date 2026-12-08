#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

static inline NSString *GitXTestTemporaryDirectory(void)
{
	NSString *scratch = NSProcessInfo.processInfo.environment[@"GITX_TEST_SCRATCH_ROOT"];
	return scratch.length ? scratch : NSTemporaryDirectory();
}

NS_ASSUME_NONNULL_END
