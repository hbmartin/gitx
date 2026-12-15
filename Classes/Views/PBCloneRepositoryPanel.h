//
//  PBCloneRepositoryPanel.h
//  GitX
//
//  Created by Nathan Kinsinger on 2/7/10.
//  Copyright 2010 Nathan Kinsinger. All rights reserved.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class PBGitBinaryDiscovery;

@interface PBCloneRepositoryPanel : NSWindowController

+ (instancetype)panel NS_SWIFT_NAME(panel());
/// Shows the panel filled in and starts the clone; does nothing without a
/// repository or a destination.
+ (void)beginCloneRepository:(nullable NSString *)repository toURL:(nullable NSURL *)targetURL isBare:(BOOL)bare;
/// As above, waiting for `gitDiscovery` rather than the app's own.
+ (void)beginCloneRepository:(nullable NSString *)repository toURL:(nullable NSURL *)targetURL isBare:(BOOL)bare gitDiscovery:(PBGitBinaryDiscovery *)gitDiscovery;

- (void)showErrorSheet:(NSError *)error;

- (IBAction)closeCloneRepositoryPanel:(nullable id)sender;
- (IBAction)clone:(nullable id)sender;
- (IBAction)browseRepository:(nullable id)sender;
- (IBAction)showHideHiddenFiles:(nullable id)sender;
- (IBAction)browseDestination:(nullable id)sender;

@property (nonatomic, weak, nullable) IBOutlet NSTextField *repositoryURL;
@property (nonatomic, weak, nullable) IBOutlet NSTextField *destinationPath;
@property (nonatomic, weak, nullable) IBOutlet NSTextField *errorMessage;
@property (nonatomic, weak, nullable) IBOutlet NSView *repositoryAccessoryView;
@property (nonatomic, weak, nullable) IBOutlet NSButton *cloneButton;

@property (assign) BOOL isBare;
/// The Git discovery a clone waits for: the app's own unless a test
/// replaces it.
@property (nonatomic, strong) PBGitBinaryDiscovery *gitDiscovery;

@end

NS_ASSUME_NONNULL_END
