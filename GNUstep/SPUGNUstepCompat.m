//
//  SPUGNUstepCompat.m
//  Sparkle
//
//  Foundation methods that Sparkle uses and GNUstep doesn't have, declared in
//  SPUGNUstepPrefix.h. Part of the framework and of Autoupdate.
//

#import <Foundation/Foundation.h>

#ifdef GNUSTEP

@implementation NSProcessInfo (SPUGNUstep)

- (void)disableAutomaticTermination:(NSString *)__unused reason
{
}

- (void)enableAutomaticTermination:(NSString *)__unused reason
{
}

- (BOOL)isMacCatalystApp
{
    return NO;
}

@end

// GNUstep's NSURL archives only its base URL and relative string, which is safe
// to decode, but it doesn't adopt NSSecureCoding. Appcast items and download data
// that Sparkle's processes exchange contain URLs.
@interface NSURL (SPUGNUstepSecureCoding) <NSSecureCoding>
@end

@implementation NSURL (SPUGNUstepSecureCoding)

+ (BOOL)supportsSecureCoding
{
    return YES;
}

@end

@implementation NSURL (SPUGNUstep)

- (NSData *)bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)__unused options includingResourceValuesForKeys:(NSArray<NSString *> *)__unused keys relativeToURL:(NSURL *)__unused relativeURL error:(NSError * __autoreleasing *)error
{
    NSString *path = self.isFileURL ? self.path : nil;
    if (path == nil) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnsupportedSchemeError userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@ is no file URL.", self] }];
        }
        return nil;
    }
    return [path dataUsingEncoding:NSUTF8StringEncoding];
}

+ (instancetype)URLByResolvingBookmarkData:(NSData *)bookmarkData options:(NSURLBookmarkResolutionOptions)__unused options relativeToURL:(NSURL *)__unused relativeURL bookmarkDataIsStale:(BOOL *)isStale error:(NSError * __autoreleasing *)error
{
    NSString *path = (bookmarkData != nil) ? [[NSString alloc] initWithData:bookmarkData encoding:NSUTF8StringEncoding] : nil;
    if (isStale != NULL) {
        *isStale = NO;
    }
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:@{ NSLocalizedDescriptionKey: @"The bookmarked file doesn't exist." }];
        }
        return nil;
    }
    return [self fileURLWithPath:path];
}

@end

@implementation NSFileHandle (SPUGNUstep)

- (BOOL)closeAndReturnError:(NSError * __autoreleasing *)error
{
    @try {
        [self closeFile];
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:@{ NSLocalizedDescriptionKey: exception.reason ?: exception.name }];
        }
        return NO;
    }
    return YES;
}

@end

#endif
