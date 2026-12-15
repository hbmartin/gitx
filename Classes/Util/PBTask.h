//
//  PBTask.h
//  GitX
//
//  Created by Etienne on 22/02/2017.
//
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class PBTaskDiagnosticCapture;
@class PBTaskExecutionContext;

extern NSString *const PBTaskErrorDomain;
extern NSString *const PBTaskUnderlyingExceptionKey;
extern NSString *const PBTaskTerminationStatusKey;
extern NSString *const PBTaskTerminationOutputKey;

typedef NS_ENUM(NSUInteger, PBTaskErrorCode) {
	PBTaskLaunchError = 1,
	PBTaskTimeoutError = 2,
	PBTaskCaughtSignalError = 3,
	PBTaskNonZeroExitCodeError = 4,
};

typedef void(NS_SWIFT_SENDABLE ^ PBTaskOutputChunkHandler)(NSData *chunk);

/// PBTask owns a child process and uses blocks to report when the executable
/// exits. It should be used whenever GitX needs to shell out to git.
@interface PBTask : NSObject

///
/// Setup a task for subsequent execution.
///
/// @param launchPath The absolute path to the executable that should be run.
/// @param arguments  The arguments to pass to the executable. Can be nil.
/// @param directory  The directory to use as the executable working directory. Can be nil.
///
+ (instancetype)taskWithLaunchPath:(NSString *)launchPath arguments:(nullable NSArray<NSString *> *)arguments inDirectory:(nullable NSString *)directory;

///
/// Execute a task.
///
/// @param queue			  The queue on which the handler will be called.
/// @param terminationHandler A block that will be called when the executable exits.
///
- (void)performTaskOnQueue:(dispatch_queue_t)queue terminationHandler:(void (^)(NSError *__nullable error))terminationHandler;

///
/// Execute a task, and process its output
///
/// @param queue			 The queue on which the handler will be called.
/// @param completionHandler A block that will be called when the executable exits.
///							 If readData is nil, it means an error occurred.
///
- (void)performTaskOnQueue:(dispatch_queue_t)queue completionHandler:(void (^)(NSData *__nullable readData, NSError *__nullable error))completionHandler;

/// Execute a task, reporting each raw output chunk before completion.
- (void)performTaskOnQueue:(dispatch_queue_t)queue
		outputChunkHandler:(nullable PBTaskOutputChunkHandler)outputChunkHandler
		 completionHandler:(void (^)(NSData *_Nullable readData, NSError *_Nullable error))completionHandler
	NS_SWIFT_NAME(perform(on:outputChunkHandler:completionHandler:));

/// Execute a task synchronously
///
/// This method will block until the task exits, or a timeout occurs (30s by default).
/// @param error     If the command failed to complete, the pointer will be set to
///                  an error object describing the reason
///
/// @return YES if the command execution was successful, no otherwise
///
- (BOOL)launchTask:(NSError *_Nullable *_Nullable)error;

/// Freeze validated executable inputs for an owned interactive process.
/// Argument and environment exceptions remain inside PBTask's Objective-C boundary.
- (nullable PBTaskExecutionContext *)executionContext:(NSError *_Nullable *_Nullable)error NS_SWIFT_NAME(executionContext());

/// Execute a task synchronously, reporting each raw output chunk before completion.
- (BOOL)launchTaskWithOutputChunkHandler:(nullable PBTaskOutputChunkHandler)outputChunkHandler
								   error:(NSError *_Nullable *_Nullable)error
	NS_SWIFT_NAME(launch(outputChunkHandler:));

/// The standard output of the command
@property (readonly, retain) NSData *standardOutputData;
/// The separate standard error stream, or empty data when streams are merged.
@property (readonly, retain) NSData *standardErrorData;
/// Explicitly distinguish a complete memory stream from a prefix or clipped tail.
@property (readonly) BOOL standardOutputTruncated;
@property (readonly) BOOL standardErrorTruncated;
/// Keep standard error out of standard output. Defaults to NO for existing callers.
@property BOOL separatesStandardError;
/// Set to NO when an output chunk handler consumes a large stream. Defaults to YES.
@property BOOL capturesStandardOutput;
/// Opt in before launch to private file-backed diagnostics and separate streams.
/// Memory output remains bounded to 64 KiB; complete output belongs to the sealed artifact.
/// Existing callers default to nil.
@property (nullable, strong) PBTaskDiagnosticCapture *diagnosticCapture;
/// Maximum synchronous execution time in seconds. Defaults to 30; values at or below zero disable the timeout.
@property NSTimeInterval timeout;
/// Set this if you want to pass data to the command on its standard input
@property (nullable, retain) NSData *standardInputData;
@property (nullable, retain) NSDictionary<NSString *, id> *additionalEnvironment;
/// Variables to leave out of the inherited environment, applied before
/// additionalEnvironment, which can set them again.
@property (nullable, copy) NSArray<NSString *> *removedEnvironmentKeys;

/// Requests SIGTERM for the running process group before returning.
- (void)terminate;

/// Cancels before launch, or preserves ownership of the running process group
/// while allowing the grace period, then sends SIGTERM and finally SIGKILL to
/// any surviving members after the force-kill delay.
- (void)terminateAfterGracePeriod:(NSTimeInterval)gracePeriod
				   forceKillAfter:(NSTimeInterval)forceKillDelay
	NS_SWIFT_NAME(terminate(afterGracePeriod:forceKillAfter:));

@end

@interface PBTask (PBMainQueuePerform)

/// Execute a task
///
/// This uses the main queue
///
/// @see performTaskOnQueue:terminationHandler:
- (void)performTaskWithTerminationHandler:(void(NS_SWIFT_UI_ACTOR ^)(NSError *__nullable error))terminationHandler;

/// Execute a task
///
/// This uses the main queue
///
/// @see performTaskOnQueue:completionHandler:
- (void)performTaskWithCompletionHandler:(void(NS_SWIFT_UI_ACTOR ^)(NSData *__nullable readData, NSError *__nullable error))completionHandler;

@end

@interface PBTask (PBBellsAndWhistles)

/// Execute a command, only caring for its output
///
/// @see -[PBTask outputForCommand:arguments:inDirectory:error]
///
+ (nullable NSString *)outputForCommand:(NSString *)launchPath arguments:(nullable NSArray<NSString *> *)arguments error:(NSError *_Nullable *_Nullable)error;


/// Execute a command, only caring for its output
///
/// @param launchPath The absolute path to the executable that should be run.
/// @param arguments  The arguments to pass to the executable. Can be nil.
/// @param directory  The directory to use as the executable working directory. Can be nil.
///
/// @return The data outputted by the command as a string, nil in case of failure.
/// Hint: We only try to convert from UTF-8 data, so that might fail.
///
+ (nullable NSString *)outputForCommand:(NSString *)launchPath arguments:(nullable NSArray<NSString *> *)arguments inDirectory:(nullable NSString *)directory error:(NSError *_Nullable *_Nullable)error;

/// Directly launch a task with a completion handler
///
/// @param launchPath The absolute path to the executable that should be run.
/// @param arguments  The arguments to pass to the executable. Can be nil.
/// @param directory  The directory to use as the executable working directory. Can be nil.
/// @param completionHandler A block that will be called when the executable exits.
///							 If readData is nil, it means an error occurred.
///
+ (void)launchTask:(NSString *)launchPath arguments:(nullable NSArray<NSString *> *)arguments inDirectory:(nullable NSString *)directory completionHandler:(void(NS_SWIFT_UI_ACTOR ^)(NSData *__nullable readData, NSError *__nullable error))completionHandler;

/// Return the standard output data as a string
///
/// If the data is not valid UTF-8, nil will be returned.
///
- (nullable NSString *)standardOutputString;
@end

NS_ASSUME_NONNULL_END
