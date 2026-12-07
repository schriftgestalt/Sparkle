//
//  SUApplicationInfo.m
//  Sparkle
//
//  Created by Mayur Pawashe on 2/28/16.
//  Copyright © 2016 Sparkle Project. All rights reserved.
//

#if SPARKLE_BUILD_UI_BITS || !BUILDING_SPARKLE

#import "SUApplicationInfo.h"
#import "SUHost.h"
#import <AppKit/AppKit.h>

@implementation SUApplicationInfo

+ (BOOL)isBackgroundApplication:(NSApplication *)application
{
#ifdef GNUSTEP
    // GNUstep applications have no activation policy; agents set LSUIElement.
    return [[[NSBundle mainBundle] objectForInfoDictionaryKey:@"LSUIElement"] boolValue];
#else
    return (application.activationPolicy == NSApplicationActivationPolicyAccessory);
#endif
}

+ (NSImage *)bestIconForHost:(SUHost *)host
{
    BOOL isMainBundle = [host.bundle isEqualTo:[NSBundle mainBundle]];
 
    // First try NSImageNameApplicationIcon. This image can be dynamically updated if the user's system icon settings change.
    NSImage *icon = isMainBundle ? [NSImage imageNamed:
#ifdef GNUSTEP
        @"NSApplicationIcon"
#else
        NSImageNameApplicationIcon
#endif
        ] : nil;
    
    // Next try asking NSWorkspace for icon of the bundle
    if (icon == nil) {
        icon = [[NSWorkspace sharedWorkspace] iconForFile:host.bundlePath];
    }
    
    return icon;
}

@end

#endif
