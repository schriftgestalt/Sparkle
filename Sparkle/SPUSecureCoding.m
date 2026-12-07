//
//  SPUSecureCoding.m
//  Sparkle
//
//  Created by Mayur Pawashe on 3/24/16.
//  Copyright © 2016 Sparkle Project. All rights reserved.
//

#import "SPUSecureCoding.h"
#import "SULog.h"


#include "AppKitPrevention.h"

static NSString *SURootObjectArchiveKey = @"SURootObjectArchive";

#ifdef GNUSTEP
// GNUstep's NSError doesn't support secure coding: an error goes between
// Sparkle's processes as a dictionary of its domain, code, texts and underlying
// error.
static NSDictionary<NSString *, id> *SPUDictionaryFromError(NSError *error)
{
    NSMutableDictionary<NSString *, id> *userInfo = [NSMutableDictionary dictionary];
    for (NSString *key in @[NSLocalizedDescriptionKey, NSLocalizedFailureReasonErrorKey, NSLocalizedRecoverySuggestionErrorKey]) {
        id value = error.userInfo[key];
        if ([value isKindOfClass:[NSString class]]) {
            userInfo[key] = value;
        }
    }
    NSError *underlyingError = error.userInfo[NSUnderlyingErrorKey];
    if ([underlyingError isKindOfClass:[NSError class]]) {
        userInfo[NSUnderlyingErrorKey] = SPUDictionaryFromError(underlyingError);
    }
    return @{@"domain": error.domain ?: @"", @"code": @(error.code), @"userInfo": userInfo};
}

static NSError * _Nullable SPUErrorFromDictionary(id dictionary)
{
    if (![dictionary isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSString *domain = dictionary[@"domain"];
    NSNumber *code = dictionary[@"code"];
    NSDictionary *info = dictionary[@"userInfo"];
    if (![domain isKindOfClass:[NSString class]] || ![code isKindOfClass:[NSNumber class]] || ![info isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSMutableDictionary *userInfo = [info mutableCopy];
    NSError *underlyingError = SPUErrorFromDictionary(info[NSUnderlyingErrorKey]);
    [userInfo removeObjectForKey:NSUnderlyingErrorKey];
    if (underlyingError != nil) {
        userInfo[NSUnderlyingErrorKey] = underlyingError;
    }
    return [NSError errorWithDomain:domain code:code.integerValue userInfo:userInfo];
}
#endif

NSData * _Nullable SPUArchiveRootObjectSecurely(id<NSSecureCoding> rootObject)
{
#ifdef GNUSTEP
    if ([(id)rootObject isKindOfClass:[NSError class]]) {
        rootObject = SPUDictionaryFromError((NSError *)rootObject);
    }
#endif
    NSError *error = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:rootObject requiringSecureCoding:YES error:&error];
    if (data == nil) {
        SULog(SULogLevelError, @"Error while securely archiving object: %@", error);
    }
    return data;
}

id<NSSecureCoding> _Nullable SPUUnarchiveRootObjectSecurely(NSData *data, Class klass)
{
    NSError *error = nil;
#ifdef GNUSTEP
    if (klass == [NSError class]) {
        NSSet *classes = [NSSet setWithObjects:[NSDictionary class], [NSString class], [NSNumber class], nil];
        NSError *decodedError = SPUErrorFromDictionary([NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:data error:&error]);
        if (decodedError == nil) {
            SULog(SULogLevelError, @"Error while securely unarchiving error: %@", error);
        }
        return (id<NSSecureCoding>)decodedError;
    }
#endif
    id<NSSecureCoding> rootObject = [NSKeyedUnarchiver unarchivedObjectOfClass:klass fromData:data error:&error];
    if (rootObject == nil) {
        SULog(SULogLevelError, @"Error while securely unarchiving object: %@", error);
    }
    return rootObject;
}
