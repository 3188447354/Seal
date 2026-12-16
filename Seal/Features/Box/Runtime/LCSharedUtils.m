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
    // One attempt at a time. The old shape fired two openApplication calls
    // back to back and SIGKILLed from either completion, success or not:
    // the process died before FrontBoard brought the new instance up, which
    // reads as a crash and can leave no Seal UI at all. Now: kill only
    // after a successful relaunch (brief delay so the new instance is
    // frontmost), retry once on failure, then exit cleanly — the selection
    // already points at the host UI, so tapping Seal lands on Seal.
    __block int attempts = 0;
    __block void (^attempt)(void);
    void (^die)(void) = ^{
        __asm__ __volatile__ (
                              "mov x0, #31\n"
                              "mov x16, #26\n"
                              "svc #0x80"
                              );
        raise(SIGKILL);
    };
    attempt = ^{
        attempts++;
        [workspace openApplicationWithBundleIdentifier:hostBundleId
                                         configuration:configuration
                                     completionHandler:^(BOOL success, NSError *error) {
            const char *hostHome = getenv("BOX_HOST_HOME");
            if (hostHome) {
                NSString *path = [@(hostHome) stringByAppendingPathComponent:@"Library/Application Support/Seal/BoxV2/box.log"];
                NSString *entry = [NSString stringWithFormat:@"%@ relaunch attempt=%d success=%d error=%@\n",
                                   NSDate.date, attempts, success, error];
                NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
                if (handle) {
                    [handle seekToEndOfFile];
                    [handle writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
                    [handle synchronizeFile];
                    [handle closeFile];
                }
            }
            if (success) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), die);
            } else if (attempts < 2) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), attempt);
            } else {
                exit(0);
            }
        }];
    };
    attempt();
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
