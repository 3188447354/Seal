// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
@import Foundation;
#import "BoxUtils.h"
#import "LCSharedUtils.h"
#import "Tweaks.h"
#include "litehook.h"
#include "LCMachOUtils.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

BOOL isolateAppGroup = NO;
static NSString *extensionParentContainerPath;
void* webKitHeader = 0;

static BOOL BoxBoolFromPlistValue(id value) {
    if([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) {
        return [value boolValue];
    }
    return NO;
}

void NSFMGuestExtensionHooksInit(NSString *parentContainerPath) {
    extensionParentContainerPath = parentContainerPath;
    isolateAppGroup = BoxBoolFromPlistValue(NSUserDefaults.boxGuestContainerInfo[@"isolateAppGroup"]);
    swizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:), @selector(hook_containerURLForSecurityApplicationGroupIdentifier:));
}

void NSFMGuestHooksInit(void) {
    NSDictionary* infoDict = [NSUserDefaults boxGuestContainerInfo];
    isolateAppGroup = BoxBoolFromPlistValue(infoDict[@"isolateAppGroup"]);
    swizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:), @selector(hook_containerURLForSecurityApplicationGroupIdentifier:));
    
    /// To fix https://github.com/LiveContainer/LiveContainer/issues/888 i.e. WebKit being unable to save cookie issue, we have to hook -[NSFileManager createDirectoryAtPath:withIntermediateDirectories:attributes:error:] so that WebKit still creates bookmark for the symlinked lc's cookies folder, which is resolved by the kernel to the app's cookies folder
    /// see https://github.com/apple-oss-distributions/WebKit/blob/0c8cf3581e5c01d970ea411128007c9325ba2d48/Source/WebKit/Shared/Cocoa/SandboxExtensionCocoa.mm#L159 and https://github.com/apple-oss-distributions/WebKit/blob/0c8cf3581e5c01d970ea411128007c9325ba2d48/Source/WebKit/UIProcess/WebsiteData/WebsiteDataStore.cpp#L2225
    /// WebKit::WebsiteDataStore::createHandleFromResolvedPathIfPossible requires WebKit::WebsiteDataStore::resolvedCookieStorageDirectory to return a non-empty path to create a bookmark, which is possible when WebKit::resolveAndCreateReadWriteDirectoryForSandboxExtension is non-empty. However if -[NSFileManager createDirectoryAtPath:withIntermediateDirectories:attributes:error:] returns false for cookies folder since it's a symlink, resolveAndCreateReadWriteDirectoryForSandboxExtension will return empty value. So that com.apple.WebKit.Networking process does not receive the bookmark and is unable to access the cookies folder.
    /// So the hook is simple, we just check if the path is lc's cookies folder and return YES. For performance, we check if caller's address falls in WebKit+0 to WebKit+32M
    /// If you have a better solution, please let us know.
    void* dscPtr = getDSCAddr();
    webKitHeader = dscPtr ? getCachedSymbol(@"webKitHeader", dscPtr) : NULL;

    if(!webKitHeader) {
        dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_GLOBAL);
        webKitHeader = LCGetLoadedImageHeader(0, "/System/Library/Frameworks/WebKit.framework/WebKit");
        if(webKitHeader && dscPtr) {
            saveCachedSymbol(@"webKitHeader", dscPtr, webKitHeader-dscPtr);
        }
    }
    
    swizzle(NSFileManager.class, @selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:), @selector(hook_createDirectoryAtPath:withIntermediateDirectories:attributes:error:));
    
}

// NSFileManager simulate app group
@implementation NSFileManager(LiveContainerHooks)

- (nullable NSURL *)hook_containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier {
    // Every group the guest asks for -- including Seal's own groups such as
    // group.com.mjorb.seal.widgets -- resolves to a simulated directory
    // inside the container. The real host group path is never handed out
    // (upstream returned it for the host's own group; removed here).
    // Seal has no shared guest AppGroup, so groups are always isolated
    // per container regardless of the isolateAppGroup container flag.
    if(![groupIdentifier isKindOfClass:NSString.class] ||
       groupIdentifier.length == 0 ||
       [groupIdentifier containsString:@"/"] ||
       [groupIdentifier isEqualToString:@"."] ||
       [groupIdentifier isEqualToString:@".."]) {
        return nil;
    }
    const char *home = getenv("HOME");
    NSString *homePath = extensionParentContainerPath ?: (home ? @(home) : nil);
    if(!homePath.length) {
        return nil;
    }
    NSURL *result = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%@/LCAppGroup/%@", homePath, groupIdentifier]];
    NSError *createError = nil;
    if(![NSFileManager.defaultManager createDirectoryAtURL:[result URLByAppendingPathComponent:@"Library/Caches"]
                               withIntermediateDirectories:YES attributes:nil error:&createError]) {
        NSLog(@"[Box] app group directory creation failed: %@", createError);
        return nil;
    }
    return result;
}

- (bool)hook_createDirectoryAtPath:(NSString *)path withIntermediateDirectories:(BOOL)createIntermediates attributes:(NSDictionary<NSFileAttributeKey,id> *)attributes error:(NSError *__autoreleasing  _Nullable *)error {
    bool ans = [self hook_createDirectoryAtPath:path withIntermediateDirectories:createIntermediates attributes:attributes error:error];
    void* callerAddr = __builtin_return_address(0);
    if(webKitHeader && callerAddr > webKitHeader && callerAddr < (webKitHeader + (32 << 20) )) {
        if([path hasSuffix:@"Library/Cookies"]) {
            // symlink Cookies folder
            // https://github.com/apple-oss-distributions/WebKit/blob/0c8cf3581e5c01d970ea411128007c9325ba2d48/Source/WebKit/Shared/Cocoa/SandboxUtilities.mm#L56
            // unfortunately we cannot hook sandbox_container_path_for_pid, so we symlink Cookies folder in normal mode
            // see NSFileManager+GuestHooks.m for more info
            NSFileManager *fm = NSFileManager.defaultManager;
            const char *lcHomePath = getenv("BOX_HOST_HOME");
            const char *guestHomePath = getenv("HOME");
            if(!lcHomePath || !guestHomePath) {
                return ans;
            }
            NSString *libraryPath = [@(lcHomePath) stringByAppendingPathComponent:@"Library"];
            NSString *cookies2Path = [libraryPath stringByAppendingPathComponent:@"Cookies2"];
            NSString *cookiesPath = [libraryPath stringByAppendingPathComponent:@"Cookies"];
            NSString* appCookiesPath = [@(guestHomePath) stringByAppendingPathComponent:@"Library/Cookies"];

            // Already pointing at this guest's cookies: nothing to do.
            NSString *existingTarget = [fm destinationOfSymbolicLinkAtPath:cookiesPath error:nil];
            if([existingTarget isEqualToString:appCookiesPath]) {
                return YES;
            }
            NSError *opError = nil;
            BOOL cookies2IsDir = NO;
            BOOL cookies2Exists = [fm fileExistsAtPath:cookies2Path isDirectory:&cookies2IsDir];
            if(existingTarget) {
                // A previous guest's symlink (or a stale one): replace it.
                // The original host directory is preserved in Cookies2.
                if(![fm removeItemAtPath:cookiesPath error:&opError]) {
                    NSLog(@"[Box] removing stale Cookies symlink failed: %@", opError);
                    return ans;
                }
            } else if([fm fileExistsAtPath:cookiesPath]) {
                if(cookies2Exists) {
                    // Both a real Cookies directory and a preserved
                    // Cookies2 exist; never destroy either.
                    NSLog(@"[Box] both Cookies and Cookies2 exist; leaving host cookies untouched");
                    return ans;
                }
                if(![fm moveItemAtPath:cookiesPath toPath:cookies2Path error:&opError]) {
                    NSLog(@"[Box] preserving host Cookies directory failed: %@", opError);
                    return ans;
                }
                cookies2Exists = YES;
            }
            if(!cookies2Exists) {
                // No original host cookies; keep an empty Cookies2 so
                // restore has a well-defined state to return to.
                if(![fm createDirectoryAtPath:cookies2Path withIntermediateDirectories:YES
                                   attributes:nil error:&opError]) {
                    NSLog(@"[Box] creating Cookies2 failed: %@", opError);
                    return ans;
                }
            }
            if(![fm createSymbolicLinkAtPath:cookiesPath withDestinationPath:appCookiesPath error:&opError]) {
                NSLog(@"[Box] symlinking guest Cookies failed: %@", opError);
                return ans;
            }
            return YES;
        }
    }
    return ans;
}

@end

// Undo the WebKit cookies symlink: if ~/Library/Cookies is a symlink
// into a Box container and the preserved original Cookies2 exists, put
// the original back. Called on return-to-host and at bootstrap so the
// host never keeps pointing at a guest's cookies. A Cookies symlink
// that does not point into BoxV2 is not ours and is left alone.
void BoxRestoreHostCookiesDirectory(void) {
    const char *hostHome = getenv("BOX_HOST_HOME");
    if(!hostHome) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *libraryPath = [@(hostHome) stringByAppendingPathComponent:@"Library"];
    NSString *cookiesPath = [libraryPath stringByAppendingPathComponent:@"Cookies"];
    NSString *cookies2Path = [libraryPath stringByAppendingPathComponent:@"Cookies2"];
    NSString *target = [fm destinationOfSymbolicLinkAtPath:cookiesPath error:nil];
    if(!target || ![target containsString:@"/BoxV2/"]) {
        return;
    }
    BOOL cookies2IsDir = NO;
    if(![fm fileExistsAtPath:cookies2Path isDirectory:&cookies2IsDir] || !cookies2IsDir) {
        return;
    }
    NSError *opError = nil;
    if(![fm removeItemAtPath:cookiesPath error:&opError]) {
        NSLog(@"[Box] removing guest Cookies symlink failed: %@", opError);
        return;
    }
    if(![fm moveItemAtPath:cookies2Path toPath:cookiesPath error:&opError]) {
        NSLog(@"[Box] restoring host Cookies directory failed: %@", opError);
    }
}
