// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
// Removed vs upstream: SideStore/AltStore AppGroup probing, certificate
// password (JIT-less state is the prepared guest bundle), TrollStore JIT
// relaunch, container lock, shared-app folders, default-container lookup.
#import "LCSharedUtils.h"
#import "FoundationPrivate.h"
#import "UIKitPrivate.h"
#import "BoxUtils.h"
#import "BoxRuntimeBootstrap.h"
#import <Security/Security.h>
#include <signal.h>
@import MachO;

extern NSUserDefaults *boxHostDefaults;
extern NSBundle *boxHostBundle;
extern NSString *boxHostBundleIdValue;

NSString *FBSOpenApplicationOptionKeyActivateAsClassic = @"__ActivateAsClassic";
NSString *FBSOpenApplicationOptionKeyPayloadURL = @"__PayloadURL";

@implementation BoxSharedUtils

+ (NSString *)hostBundleIdentifier {
    // Runtime read: Debug builds carry a team suffix on the bundle ID.
    return boxHostBundleIdValue ?: (boxHostBundle ?: NSBundle.mainBundle).bundleIdentifier;
}

+ (NSString *)teamIdentifier {
    static NSString *ans = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
#if !TARGET_OS_SIMULATOR
        void *taskSelf = SecTaskCreateFromSelf(NULL);
        CFErrorRef error = NULL;
        // Primary: prefix of application-identifier ("<teamID>.<bundleID>").
        CFTypeRef appId = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
        if (appId && CFGetTypeID(appId) == CFStringGetTypeID()) {
            NSString *appIdString = (__bridge NSString *)appId;
            NSRange dot = [appIdString rangeOfString:@"."];
            if (dot.location != NSNotFound && dot.location > 0) {
                ans = [appIdString substringToIndex:dot.location];
            }
        }
        if (appId) CFRelease(appId);
        if (!ans) {
            CFTypeRef cfans = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("com.apple.developer.team-identifier"), &error);
            if (cfans && CFGetTypeID(cfans) == CFStringGetTypeID()) {
                ans = (__bridge NSString *)cfans;
            }
            if (cfans) CFRelease(cfans);
        }
        CFRelease(taskSelf);
#endif
        if (!ans) {
            // Backup from upstream: read the bundle seed ID off a temp
            // keychain item's access group.
            NSString *tempAccountName = @"bundleSeedID";
            NSDictionary *query = @{
                (__bridge NSString *)kSecClass : (__bridge NSString *)kSecClassGenericPassword,
                (__bridge NSString *)kSecAttrAccount : tempAccountName,
                (__bridge NSString *)kSecAttrService : @"",
                (__bridge NSString *)kSecReturnAttributes: (__bridge NSNumber *)kCFBooleanTrue,
            };
            CFDictionaryRef result = nil;
            OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
            if (status == errSecItemNotFound)
                status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
            if (status == errSecSuccess) {
                status = SecItemDelete((__bridge CFDictionaryRef)query); // remove temp item
                NSDictionary *dict = (__bridge_transfer NSDictionary *)result;
                NSString *accessGroup = dict[(__bridge NSString *)kSecAttrAccessGroup];
                ans = [accessGroup componentsSeparatedByString:@"."].firstObject;
            }
        }
    });
    return ans;
}

+ (BOOL)relaunchSelfWithClassicMode:(NSUInteger)classicMode {
    NSString *hostBundleId = [self hostBundleIdentifier];
    if (!hostBundleId) {
        return NO;
    }
    void (^completionHandler)(BOOL) = ^(BOOL success) {
        // ptrace(PT_DENY_ATTACH, 0, 0, 0) then die, so the relaunched
        // instance is a fresh process image (upstream classic mode).
        __asm__ __volatile__ (
                              "mov x0, #31\n"
                              "mov x16, #26\n"
                              "svc #0x80"
                              );
        raise(SIGKILL);
    };

    int tries = 2;
    _LSOpenConfiguration *configuration = [[PrivClass(_LSOpenConfiguration) alloc] init];
    if (classicMode) {
        NSMutableDictionary *dict = [NSMutableDictionary new];
        dict[FBSOpenApplicationOptionKeyActivateAsClassic] = @(classicMode);
        configuration.frontBoardOptions = dict;
    }
    LSApplicationWorkspace *workspace = [PrivClass(LSApplicationWorkspace) defaultWorkspace];
    if (!workspace) {
        return NO;
    }

    for (int i = 0; i < tries; i++) {
        [workspace openApplicationWithBundleIdentifier:hostBundleId
                                         configuration:configuration
                                     completionHandler:^(BOOL success, NSError *error) {
            const char *hostHome = getenv("BOX_HOST_HOME");
            if (hostHome) {
                NSString *path = [@(hostHome) stringByAppendingPathComponent:@"Documents/Logs/box-return.log"];
                NSString *entry = [NSString stringWithFormat:@"%@ relaunch completion success=%d error=%@\n",
                                   NSDate.date, success, error];
                NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
                if (handle) {
                    [handle seekToEndOfFile];
                    [handle writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
                    [handle synchronizeFile];
                    [handle closeFile];
                }
            }
            completionHandler(success);
        }];
    }
    return YES;
}

+ (BOOL)launchGuestAppWithURL:(NSURL *)url {
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (![components.scheme isEqualToString:@"seal"] ||
        ![components.host isEqualToString:@"box-launch"]) {
        return NO;
    }

    NSString *appId = nil;
    NSString *containerId = nil;
    NSString *openUrl = nil;
    for (NSURLQueryItem *queryItem in components.queryItems) {
        if ([queryItem.name isEqualToString:@"app-id"]) {
            appId = queryItem.value;
        } else if ([queryItem.name isEqualToString:@"container-id"]) {
            containerId = queryItem.value;
        } else if ([queryItem.name isEqualToString:@"open-url"]) {
            NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:queryItem.value options:0];
            openUrl = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
        }
    }
    if (!appId.length) {
        return NO;
    }
    return BoxLaunchGuestApp(appId, containerId, openUrl);
}

@end
