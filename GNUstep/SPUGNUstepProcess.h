//
//  SPUGNUstepProcess.h
//  Sparkle
//
//  Processes on GNUstep, which has neither launchd nor NSRunningApplication:
//  part of the framework and of Autoupdate.
//

#import <Foundation/Foundation.h>
#include <sys/types.h>

NS_ASSUME_NONNULL_BEGIN

// Whether the process runs (and isn't a zombie that its parent didn't reap yet).
BOOL SPUProcessIsRunning(pid_t processIdentifier);

// The executable of a process, or nil.
NSString * _Nullable SPUExecutablePathOfProcess(pid_t processIdentifier);

// Starts a program in a session of its own, so that it outlives this process,
// with none of this process's files open but standard input, output and error.
// The arguments start with the program's name. Returns its process identifier,
// or 0 (with errno set).
pid_t SPULaunchDetachedProcess(NSString *path, NSArray<NSString *> *arguments, NSDictionary<NSString *, NSString *> *environment);

// Has the main run loop perform the blocks of GCD's main queue, which Sparkle
// uses throughout, unless GNUstep's base library already does (it does when it
// is built with libdispatch). Call it on the main thread; more calls do nothing.
void SPUServiceMainQueueFromRunLoop(void);

NS_ASSUME_NONNULL_END
