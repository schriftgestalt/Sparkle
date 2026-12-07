//
//  SUOperatingSystem.m
//  Sparkle
//
//  Copyright © 2015 Sparkle Project. All rights reserved.
//

#import "SUOperatingSystem.h"


#include "AppKitPrevention.h"
#ifdef GNUSTEP
#include <sys/utsname.h>
#endif

@implementation SUOperatingSystem

+ (NSString *)systemVersionString
{
#ifdef GNUSTEP
    // The kernel's release, such as 6.12.48+deb13-arm64.
    struct utsname systemName;
    if (uname(&systemName) != 0) {
        return @"0";
    }
    return @(systemName.release);
#else
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    return [NSString stringWithFormat:@"%ld.%ld.%ld", (long)version.majorVersion, (long)version.minorVersion, (long)version.patchVersion];
#endif
}

@end
