//
//  SPUGNUstepProcess.m
//  Sparkle
//

#import "SPUGNUstepProcess.h"
#include <sys/eventfd.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "AppKitPrevention.h"

#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 34))
#define SPU_HAVE_CLOSEFROM 1
extern int posix_spawn_file_actions_addclosefrom_np(posix_spawn_file_actions_t *actions, int from);
#endif

#ifndef POSIX_SPAWN_SETSID
#define POSIX_SPAWN_SETSID 0x80
#endif

BOOL SPUProcessIsRunning(pid_t processIdentifier)
{
    if (processIdentifier <= 0) {
        return NO;
    }
    if (kill(processIdentifier, 0) != 0 && errno == ESRCH) {
        return NO;
    }
#ifdef __linux__
    // /proc/<pid>/stat: pid (name) state …, where name may hold spaces and parentheses.
    NSString *statPath = [NSString stringWithFormat:@"/proc/%d/stat", (int)processIdentifier];
    NSString *stat = [NSString stringWithContentsOfFile:statPath encoding:NSUTF8StringEncoding error:NULL];
    if (stat == nil) {
        return NO;
    }
    NSRange nameEnd = [stat rangeOfString:@")" options:NSBackwardsSearch];
    if (nameEnd.location != NSNotFound && NSMaxRange(nameEnd) + 1 < stat.length) {
        unichar state = [stat characterAtIndex:NSMaxRange(nameEnd) + 1];
        if (state == 'Z' || state == 'X' || state == 'x') {
            return NO;
        }
    }
#endif
    return YES;
}

NSString *SPUExecutablePathOfProcess(pid_t processIdentifier)
{
#ifdef __linux__
    NSString *link = [NSString stringWithFormat:@"/proc/%d/exe", (int)processIdentifier];
    return [[NSFileManager defaultManager] pathContentOfSymbolicLinkAtPath:link];
#else
    (void)processIdentifier;
    return nil;
#endif
}

pid_t SPULaunchDetachedProcess(NSString *path, NSArray<NSString *> *arguments, NSDictionary<NSString *, NSString *> *environment)
{
    const char *executable = path.fileSystemRepresentation;
    if (executable == NULL || arguments.count == 0) {
        errno = EINVAL;
        return 0;
    }

    char **argv = calloc(arguments.count + 1, sizeof(char *));
    char **envp = calloc(environment.count + 1, sizeof(char *));
    if (argv == NULL || envp == NULL) {
        free(argv);
        free(envp);
        errno = ENOMEM;
        return 0;
    }
    NSUInteger index = 0;
    for (NSString *argument in arguments) {
        argv[index++] = strdup(argument.UTF8String);
    }
    index = 0;
    for (NSString *name in environment) {
        envp[index++] = strdup([NSString stringWithFormat:@"%@=%@", name, environment[name]].UTF8String);
    }

    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    // Its own session: not ended with the application's terminal or process group.
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID);

    posix_spawn_file_actions_t fileActions;
    posix_spawn_file_actions_init(&fileActions);
    posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
#ifdef SPU_HAVE_CLOSEFROM
    posix_spawn_file_actions_addclosefrom_np(&fileActions, STDERR_FILENO + 1);
#endif

    pid_t processIdentifier = 0;
    int status = posix_spawn(&processIdentifier, executable, &fileActions, &attributes, argv, envp);

    posix_spawn_file_actions_destroy(&fileActions);
    posix_spawnattr_destroy(&attributes);
    for (index = 0; argv[index] != NULL; index++) {
        free(argv[index]);
    }
    for (index = 0; envp[index] != NULL; index++) {
        free(envp[index]);
    }
    free(argv);
    free(envp);

    if (status != 0) {
        errno = status;
        return 0;
    }

    // Reap it when it ends, so that it doesn't stay behind as a zombie.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int exitStatus = 0;
        while (waitpid(processIdentifier, &exitStatus, 0) == -1 && errno == EINTR) {
        }
    });
    return processIdentifier;
}

#if !GS_USE_LIBDISPATCH_RUNLOOP
// libdispatch's hooks for a run loop that services its main queue: a file
// descriptor that becomes readable when blocks are queued, and the function that
// performs them. CoreFoundation and libs-base built with libdispatch use them.
extern uintptr_t _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *message);

@interface SPUMainQueueWatcher : NSObject <RunLoopEvents>
@end

@implementation SPUMainQueueWatcher

- (void)receivedEvent:(void *)data type:(RunLoopEventType)__unused type extra:(void *)__unused extra forMode:(NSString *)__unused mode
{
    uint64_t count;
    (void)eventfd_read((int)(intptr_t)data, &count);
    _dispatch_main_queue_callback_4CF(NULL);
}

@end
#endif

void SPUServiceMainQueueFromRunLoop(void)
{
#if !GS_USE_LIBDISPATCH_RUNLOOP
    static SPUMainQueueWatcher *watcher;
    if (watcher != nil) {
        return;
    }
    watcher = [[SPUMainQueueWatcher alloc] init];
    void *handle = (void *)_dispatch_get_main_queue_handle_4CF();
    // The modes an application and Distributed Objects run the main run loop in.
    NSArray<NSString *> *modes = @[NSDefaultRunLoopMode, NSConnectionReplyMode, @"NSModalPanelRunLoopMode", @"NSEventTrackingRunLoopMode"];
    for (NSString *mode in modes) {
        [[NSRunLoop mainRunLoop] addEvent:handle type:ET_RDESC watcher:watcher forMode:mode];
    }
#endif
}
