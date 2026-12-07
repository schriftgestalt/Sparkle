//
//  AgentConnectionGNUstep.m
//  Sparkle
//
//  AgentConnection for GNUstep, in place of Autoupdate/AgentConnection.m.
//
//  On macOS, Autoupdate's agent is the Updater application, a process of its
//  own that watches the application, asks it to quit, relaunches it and shows
//  the installation's progress. Here Autoupdate is its own agent, without the
//  progress window: the application's process is the one given in the
//  environment (SPUHostProcessIdentifierEnvironmentVariable), it is asked to
//  quit as GNUstep's workspace asks (its listener's -terminate:), and it is
//  started again as a program, in Autoupdate's environment, which it got from
//  the application. The status service, StatusInfo, runs in Autoupdate too.
//

#import "AgentConnection.h"
#import "SPUInstallerAgentProtocol.h"
#import "SPUMessageTypes.h"
#import "SPUGNUstepProcess.h"
#import "SPUSecureCoding.h"
#import "SPUInstallationInfo.h"
#import "StatusInfo.h"
#import "SULog.h"

#include "AppKitPrevention.h"

// What an application's listener (GSServicesManager) answers on its behalf.
@protocol SPUGNUstepApplicationListener
- (void)terminate:(id)sender;
@end

// How often the application is checked for having quit, and how long a request
// to quit may take to be answered (it isn't answered while the application asks
// the user about unsaved documents).
static const NSTimeInterval SPUTerminationCheckInterval = 0.25;
static const NSTimeInterval SPUTerminationRequestTimeout = 2.0;

// Autoupdate calls the agent on the main thread and may exit right after (as
// after -relaunchApplication): what it asks is done before the call returns.
static void SPUAgentPerform(dispatch_block_t block)
{
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

@interface SPUGNUstepInstallerAgent : NSObject <SPUInstallerAgentProtocol>
- (instancetype)initWithHostBundleIdentifier:(NSString *)bundleIdentifier;
- (void)invalidate;
@end

@implementation SPUGNUstepInstallerAgent
{
    StatusInfo *_statusInfo;
    NSBundle *_applicationBundle;
    dispatch_source_t _terminationTimer;
    void (^_terminationCompletionHandler)(void);
    pid_t _processIdentifier;
    BOOL _applicationInitiallyAlive;
    BOOL _willTerminate;
}

- (instancetype)initWithHostBundleIdentifier:(NSString *)bundleIdentifier
{
    self = [super init];
    if (self != nil) {
        _statusInfo = [[StatusInfo alloc] initWithHostBundleIdentifier:bundleIdentifier];
        [_statusInfo startListener];
    }
    return self;
}

- (void)invalidate
{
    [_statusInfo invalidate];
    _statusInfo = nil;
    if (_terminationTimer != NULL) {
        dispatch_source_cancel(_terminationTimer);
        _terminationTimer = NULL;
    }
    _terminationCompletionHandler = nil;
}

// The process of the application in the bundle: the one that launched us, if it still runs that bundle.
- (pid_t)processOfBundle:(NSBundle *)bundle
{
    NSString *processIdentifierString = [[[NSProcessInfo processInfo] environment] objectForKey:SPUHostProcessIdentifierEnvironmentVariable];
    pid_t processIdentifier = (pid_t)processIdentifierString.intValue;
    if (processIdentifier <= 0 || !SPUProcessIsRunning(processIdentifier)) {
        return 0;
    }
    NSString *executable = SPUExecutablePathOfProcess(processIdentifier).stringByResolvingSymlinksInPath;
    NSString *bundlePath = bundle.bundlePath.stringByResolvingSymlinksInPath;
    if (executable != nil && bundlePath != nil && ![executable hasPrefix:[bundlePath stringByAppendingString:@"/"]]) {
        SULog(SULogLevelDefault, @"Process %d runs %@, not the application at %@", processIdentifier, executable, bundlePath);
        return 0;
    }
    return processIdentifier;
}

- (void)registerApplicationBundlePath:(NSString *)applicationBundlePath reply:(void (^)(BOOL))reply
{
    SPUAgentPerform(^{
        NSBundle *applicationBundle = [NSBundle bundleWithPath:applicationBundlePath];
        if (applicationBundle == nil) {
            SULog(SULogLevelError, @"Error: Encountered invalid path for waiting termination: %@", applicationBundlePath);
        }
        self->_applicationBundle = applicationBundle;
        self->_processIdentifier = (applicationBundle != nil) ? [self processOfBundle:applicationBundle] : 0;
        self->_applicationInitiallyAlive = (self->_processIdentifier != 0);
        reply(!self->_applicationInitiallyAlive);
    });
}

- (void)registerInstallationInfoData:(NSData *)installationInfoData
{
    SPUAgentPerform(^{
        if (self->_statusInfo.installationInfoData == nil && installationInfoData != nil) {
            SPUInstallationInfo *installationInfo = (SPUInstallationInfo *)SPUUnarchiveRootObjectSecurely(installationInfoData, [SPUInstallationInfo class]);
            if (installationInfo != nil) {
                installationInfo.systemDomain = NO;
                self->_statusInfo.installationInfoData = SPUArchiveRootObjectSecurely(installationInfo);
            }
        }
    });
}

- (void)listenForTerminationWithCompletion:(void (^)(void))completionHandler
{
    SPUAgentPerform(^{
        if (self->_terminationCompletionHandler != nil) {
            SULog(SULogLevelError, @"Error: -listenForTerminationWithCompletion: called in unexpected state");
            return;
        }
        if (!SPUProcessIsRunning(self->_processIdentifier)) {
            completionHandler();
            return;
        }
        self->_terminationCompletionHandler = [completionHandler copy];
        self->_terminationTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        uint64_t interval = (uint64_t)(SPUTerminationCheckInterval * NSEC_PER_SEC);
        dispatch_source_set_timer(self->_terminationTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval, interval / 10);
        __weak __typeof__(self) weakSelf = self;
        dispatch_source_set_event_handler(self->_terminationTimer, ^{
            __typeof__(self) strongSelf = weakSelf;
            if (strongSelf == nil || SPUProcessIsRunning(strongSelf->_processIdentifier)) {
                return;
            }
            dispatch_source_cancel(strongSelf->_terminationTimer);
            strongSelf->_terminationTimer = NULL;
            void (^handler)(void) = strongSelf->_terminationCompletionHandler;
            strongSelf->_terminationCompletionHandler = nil;
            if (handler != nil) {
                handler();
            }
        });
        dispatch_resume(self->_terminationTimer);
    });
}

- (void)sendTerminationSignal
{
    SPUAgentPerform(^{
        if (self->_willTerminate || !SPUProcessIsRunning(self->_processIdentifier)) {
            return;
        }
        // A GNUstep application listens under its process name, which is its executable's.
        NSString *name = self->_applicationBundle.executablePath.lastPathComponent;
        NSConnection *connection = (name != nil) ? [NSConnection connectionWithRegisteredName:name host:nil] : nil;
        if (connection == nil) {
            SULog(SULogLevelError, @"Error: Can't ask the application %@ to quit: it doesn't listen", name);
            return;
        }
        [connection setRequestTimeout:SPUTerminationRequestTimeout];
        [connection setReplyTimeout:SPUTerminationRequestTimeout];
        @try {
            [(id<SPUGNUstepApplicationListener>)[connection rootProxy] terminate:nil];
        } @catch (NSException *exception) {
            // The application quit before it answered, or is asking the user.
        }
        [connection invalidate];
    });
}

- (void)showProgress
{
    // There is no progress window.
}

- (void)stopProgress
{
    SPUAgentPerform(^{
        // The status service ends with the installation, before a relaunch.
        [self->_statusInfo invalidate];
        self->_statusInfo = nil;
    });
}

- (void)relaunchApplication
{
    SPUAgentPerform(^{
        if (self->_willTerminate || self->_applicationBundle == nil || !self->_applicationInitiallyAlive) {
            return;
        }
        self->_willTerminate = YES;
        // The bundle at the same path, now the new version.
        NSBundle *bundle = [NSBundle bundleWithPath:self->_applicationBundle.bundlePath];
        NSString *executable = bundle.executablePath;
        NSMutableDictionary<NSString *, NSString *> *environment = [[[NSProcessInfo processInfo] environment] mutableCopy];
        [environment removeObjectForKey:SPUHostProcessIdentifierEnvironmentVariable];
        if (executable == nil || SPULaunchDetachedProcess(executable, @[executable], environment) == 0) {
            SULog(SULogLevelError, @"Error: Failed to relaunch bundle at %@: %d", self->_applicationBundle.bundlePath, errno);
        }
    });
}

@end

@implementation AgentConnection
{
    SPUGNUstepInstallerAgent *_agentObject;
    __weak id<AgentConnectionDelegate> _delegate;
    NSString *_bundleIdentifier;
}

@synthesize connected = _connected;
@synthesize invalidationError = _invalidationError;

- (instancetype)initWithHostBundleIdentifier:(NSString *)bundleIdentifier delegate:(id<AgentConnectionDelegate>)delegate
{
    self = [super init];
    if (self != nil) {
        _bundleIdentifier = [bundleIdentifier copy];
        _delegate = delegate;
    }
    return self;
}

- (id<SPUInstallerAgentProtocol>)agent
{
    return _agentObject;
}

- (void)startListener
{
    _agentObject = [[SPUGNUstepInstallerAgent alloc] initWithHostBundleIdentifier:_bundleIdentifier];
    // The agent is here: it is connected at once.
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_connected = YES;
        [self->_delegate agentConnectionDidInitiate];
    });
}

- (void)invalidate
{
    _delegate = nil;
    [_agentObject invalidate];
}

@end
