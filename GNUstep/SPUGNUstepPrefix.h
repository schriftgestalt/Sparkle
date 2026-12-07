//
//  SPUGNUstepPrefix.h
//  Sparkle
//
//  The prefix header of Sparkle's GNUstep targets (Sparkle Linux, Autoupdate
//  Linux): what Apple's SDK has and GNUstep doesn't, so that the sources
//  build with few changes of their own. It imports Foundation only: the
//  Autoupdate tool must not use AppKit (AppKitPrevention.h).
//

#ifndef SPU_GNUSTEP_PREFIX_H
#define SPU_GNUSTEP_PREFIX_H

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#endif

#include <sys/stat.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>
#include <dispatch/dispatch.h>

// Apple's <sys/cdefs.h> has this; glibc's doesn't.
#ifndef __unused
#define __unused __attribute__((__unused__))
#endif

// objc_direct needs the newest runtimes; plain methods do the same here.
#undef SPU_OBJC_DIRECT
#define SPU_OBJC_DIRECT
#undef SPU_OBJC_DIRECT_MEMBERS
#define SPU_OBJC_DIRECT_MEMBERS

// Annotations for Swift and availability (for the public headers, in SUExport.h).
#include "SUExport.h"

// libdispatch takes Apple's qualities of service without naming them on Linux.
#ifndef QOS_CLASS_USER_INTERACTIVE
#define QOS_CLASS_USER_INTERACTIVE 0x21
#define QOS_CLASS_USER_INITIATED 0x19
#define QOS_CLASS_DEFAULT 0x15
#define QOS_CLASS_UTILITY 0x11
#define QOS_CLASS_BACKGROUND 0x09
#endif

#ifdef __OBJC__

// GNUstep's NSXPCConnection is a stub; Sparkle's processes talk through these.
#import "SPUXPCConnection.h"
#define NSXPCConnection SPUXPCConnection
#define NSXPCListener SPUXPCListener
#define NSXPCInterface SPUXPCInterface
#define NSXPCListenerDelegate SPUXPCListenerDelegate

// gnustep-corebase's constant strings aren't Objective-C objects here (a message
// to one crashes): the Info.plist keys as literals, without linking corebase.
#undef kCFBundleNameKey
#define kCFBundleNameKey ((__bridge CFStringRef)@"CFBundleName")
#undef kCFBundleVersionKey
#define kCFBundleVersionKey ((__bridge CFStringRef)@"CFBundleVersion")
#undef kCFBundleIdentifierKey
#define kCFBundleIdentifierKey ((__bridge CFStringRef)@"CFBundleIdentifier")

// Key types that Apple's Foundation names and GNUstep's doesn't.
typedef NSString *NSFileAttributeKey;
typedef NSString *NSErrorUserInfoKey;

#ifndef NSMultipleUnderlyingErrorsKey
#define NSMultipleUnderlyingErrorsKey @"NSMultipleUnderlyingErrorsKey"
#endif

// No process is ever terminated automatically.
@interface NSProcessInfo (SPUGNUstep)
- (void)disableAutomaticTermination:(NSString *)reason;
- (void)enableAutomaticTermination:(NSString *)reason;
- (BOOL)isMacCatalystApp;
@end

@interface NSFileHandle (SPUGNUstep)
- (BOOL)closeAndReturnError:(NSError * _Nullable __autoreleasing * _Nullable)error;
@end

// Sparkle hands a download to Autoupdate as a bookmark: here, its path.
typedef NSUInteger NSURLBookmarkCreationOptions;

@interface NSURL (SPUGNUstep)
- (nullable NSData *)bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)options includingResourceValuesForKeys:(nullable NSArray<NSString *> *)keys relativeToURL:(nullable NSURL *)relativeURL error:(NSError * _Nullable __autoreleasing * _Nullable)error;
+ (nullable instancetype)URLByResolvingBookmarkData:(NSData *)bookmarkData options:(NSURLBookmarkResolutionOptions)options relativeToURL:(nullable NSURL *)relativeURL bookmarkDataIsStale:(BOOL * _Nullable)isStale error:(NSError * _Nullable __autoreleasing * _Nullable)error;
@end

#endif

#endif
