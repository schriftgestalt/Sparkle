//
//  SUCodeSigningVerifierGNUstep.m
//  Sparkle
//
//  SUCodeSigningVerifier for GNUstep, in place of Autoupdate/SUCodeSigningVerifier.m:
//  Linux has no code signatures, so no bundle is signed. Updates are then
//  checked with their EdDSA signatures alone (SUUpdateValidator), and a
//  connection between Sparkle's processes needs no requirement.
//

#import "SUCodeSigningVerifier.h"
#import "SUErrors.h"

#include "AppKitPrevention.h"

@implementation SUCodeSigningVerifier

+ (NSError *)unsupportedError
{
    return [NSError errorWithDomain:SUSparkleErrorDomain code:SUValidationError userInfo:@{ NSLocalizedDescriptionKey: @"Code signatures don't exist on this system." }];
}

+ (BOOL)codeSignatureIsValidAtBundleURL:(NSURL *)__unused newBundleURL andMatchesSignatureAtBundleURL:(NSURL *)__unused oldBundleURL error:(NSError * __autoreleasing *)error
{
    if (error != NULL) {
        *error = [self unsupportedError];
    }
    return NO;
}

+ (BOOL)codeSignatureIsValidAtBundleURL:(NSURL *)__unused bundleURL checkNestedCode:(BOOL)__unused checkNestedCode error:(NSError * __autoreleasing *)error
{
    if (error != NULL) {
        *error = [self unsupportedError];
    }
    return NO;
}

+ (BOOL)codeSignatureIsValidAtBundleURL:(NSURL *)bundleURL error:(NSError * __autoreleasing *)error
{
    return [self codeSignatureIsValidAtBundleURL:bundleURL checkNestedCode:NO error:error];
}

+ (BOOL)codeSignatureIsValidAtDownloadURL:(NSURL *)__unused downloadURL andMatchesDeveloperIDTeamFromOldBundleURL:(NSURL *)__unused oldBundleURL error:(NSError * __autoreleasing *)error
{
    if (error != NULL) {
        *error = [self unsupportedError];
    }
    return NO;
}

+ (BOOL)bundleAtURLIsCodeSigned:(NSURL *)__unused bundleURL
{
    return NO;
}

+ (NSString *)teamIdentifierAtURL:(NSURL *)__unused url
{
    return nil;
}

+ (NSString *)teamIdentifierFromMainExecutable
{
    return nil;
}

+ (SUValidateConnectionStatus)validateConnection:(NSXPCConnection *)__unused connection error:(NSError * __autoreleasing *)__unused error
{
    // Only the user's own processes can reach the message port name server.
    return SUValidateConnectionStatusSetNoRequirementSuccess;
}

@end
