#import "PBWebDiffController.h"
#import "PBNativeContentView.h"

@interface PBWebDiffController () <PBNativeContentViewDelegate>
@end

@implementation PBWebDiffController

- (void)awakeFromNib
{
	[super awakeFromNib];
	self.nativeView.delegate = self;
	[diffController addObserver:self
					 keyPath:@"diff"
					 options:0
					   block:^(MAKVONotification *notification) {
		PBDiffWindowController *target = notification.target;
		[notification.observer showDiff:target.diff];
	}];
}

- (void)didLoad
{
	[self showDiff:diffController.diff];
}

- (void)showDiff:(NSString *)diff
{
	if (!finishedLoading || diff == nil) return;
	if (diff.length == 0) [self.nativeView showMessage:@"There are no differences"];
	else [self.nativeView showDiffSections:@[@{
		PBNativeSectionTitleKey : @"Diff",
		PBNativeSectionTextKey : diff,
		PBNativeSectionContextKey : @"readOnly",
	}]];
}

@end
