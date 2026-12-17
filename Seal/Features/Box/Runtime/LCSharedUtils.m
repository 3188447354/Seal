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
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
@import MachO;

extern NSUserDefaults *boxHostDefaults;

NSString *BoxLegacyStorageRootPath(void) {
    const char *hostHome = getenv("BOX_HOST_HOME");
    NSString *home = hostHome ? @(hostHome) : NSHomeDirectory();
    if (!home.length) return nil;
    return [home stringByAppendingPathComponent:
        @"Library/Application Support/Seal/BoxV2"];
}

NSString *BoxStorageRootPath(void) {
    const char *preset = getenv("BOX_ROOT_PATH");
    if (preset && preset[0]) return @(preset);
    NSURL *group = [NSFileManager.defaultManager
        containerURLForSecurityApplicationGroupIdentifier:
            @"group.com.mjorb.seal.widgets"];
    if (group) {
        return [group.path stringByAppendingPathComponent:@"Seal/BoxV2"];
    }
    return BoxLegacyStorageRootPath();
}
extern NSBundle *boxHostBundle;
extern NSString *boxHostBundleIdValue;

NSString *FBSOpenApplicationOptionKeyActivateAsClassic = @"__ActivateAsClassic";
NSString *FBSOpenApplicationOptionKeyPayloadURL = @"__PayloadURL";


// box.log writer shared shape (mirrors Swift BoxLog): flock-serialized
// append across host/extension/guest processes, redacted the same way
// (absolute paths collapse to their last component, emails masked,
// single line truncated) so a shared log never leaks sandbox paths or
// account identifiers regardless of which process wrote the line.
static NSString *BoxRedactedLogLine(NSString *line) {
    NSString *text = line ?: @"";
    NSString *home = NSHomeDirectory();
    if (home.length) {
        text = [text stringByReplacingOccurrencesOfString:home withString:@"~"];
    }
    NSRegularExpression *pathRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?:/[A-Za-z0-9._~%+-]+){3,}" options:0 error:nil];
    if (pathRegex) {
        NSMutableString *result = [NSMutableString string];
        NSUInteger cursor = 0;
        for (NSTextCheckingResult *match in
             [pathRegex matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
            [result appendString:[text substringWithRange:NSMakeRange(cursor, match.range.location - cursor)]];
            NSString *last = [[text substringWithRange:match.range]
                componentsSeparatedByString:@"/"].lastObject ?: @"";
            [result appendFormat:@"…/%@", last];
            cursor = NSMaxRange(match.range);
        }
        [result appendString:[text substringFromIndex:cursor]];
        text = result;
    }
    NSRegularExpression *emailRegex = [NSRegularExpression
        regularExpressionWithPattern:@"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}"
                             options:0 error:nil];
    if (emailRegex) {
        text = [emailRegex stringByReplacingMatchesInString:text options:0
                                                      range:NSMakeRange(0, text.length)
                                               withTemplate:@"<email>"];
    }
    if (text.length > 2000) {
        text = [[text substringToIndex:2000] stringByAppendingString:@"…<truncated>"];
    }
    return text;
}

static void BoxAppendLogLine(NSString *path, NSString *entry) {
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    flock(fd, LOCK_EX);
    NSData *data = [BoxRedactedLogLine(entry) dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes = data.bytes;
    NSUInteger remaining = data.length;
    while (remaining > 0) {
        ssize_t written = write(fd, bytes, remaining);
        if (written <= 0) break;
        bytes += written;
        remaining -= (NSUInteger)written;
    }
    fsync(fd);
    flock(fd, LOCK_UN);
    close(fd);
}

@implementation BoxSharedUtils

+ (NSString *)hostBundleIdentifier {
    // Runtime read: Debug builds carry a team suffix on the bundle ID.
    return boxHostBundleIdValue ?: (boxHostBundle ?: NSBundle.mainBundle).bundleIdentifier;
}

+ (NSString *)teamIdentifier {
    // A failed lookup must not be cached for the process lifetime (the
    // old dispatch_once froze a transient nil, after which every guest
    // keychain group was built from a missing team ID).
    static NSString *ans = nil;
    @synchronized (self) {
        if (ans) {
            return ans;
        }
        NSString *found = nil;
#if !TARGET_OS_SIMULATOR
        void *taskSelf = SecTaskCreateFromSelf(NULL);
        if (taskSelf) {
            CFErrorRef error = NULL;
            // Primary: prefix of application-identifier ("<teamID>.<bundleID>").
            CFTypeRef appId = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
            if (error) {
                CFRelease(error);
                error = NULL;
            }
            if (appId && CFGetTypeID(appId) == CFStringGetTypeID()) {
                NSString *appIdString = (__bridge NSString *)appId;
                NSRange dot = [appIdString rangeOfString:@"."];
                if (dot.location != NSNotFound && dot.location > 0) {
                    found = [appIdString substringToIndex:dot.location];
                }
            }
            if (appId) CFRelease(appId);
            if (!found) {
                CFTypeRef cfans = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("com.apple.developer.team-identifier"), &error);
                if (error) {
                    CFRelease(error);
                    error = NULL;
                }
                if (cfans && CFGetTypeID(cfans) == CFStringGetTypeID()) {
                    found = [(__bridge NSString *)cfans copy];
                }
                if (cfans) CFRelease(cfans);
            }
            CFRelease(taskSelf);
        }
#endif
        if (!found) {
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
            if (status == errSecSuccess && result) {
                SecItemDelete((__bridge CFDictionaryRef)query); // remove temp item
                NSDictionary *dict = (__bridge_transfer NSDictionary *)result;
                id accessGroup = [dict isKindOfClass:NSDictionary.class]
                    ? dict[(__bridge NSString *)kSecAttrAccessGroup] : nil;
                if ([accessGroup isKindOfClass:NSString.class]) {
                    found = [(NSString *)accessGroup componentsSeparatedByString:@"."].firstObject;
                }
            } else if (result) {
                CFRelease(result);
            }
        }
        if (found.length) {
            ans = [found copy];
        }
        return ans;
    }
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
            NSString *boxRoot = BoxStorageRootPath();
            if (boxRoot) {
                NSString *path = [boxRoot stringByAppendingPathComponent:@"box.log"];
                BoxAppendLogLine(path, [NSString stringWithFormat:
                    @"%@ pid=%d relaunch attempt=%d success=%d error=%@\n",
                    NSDate.date, getpid(), attempts, success, error]);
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
        } else if ([queryItem.name isEqualToString:@"open-url"] && queryItem.value) {
            NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:queryItem.value options:0];
            if (decodedData) {
                openUrl = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
            }
        }
    }
    if (!appId.length) {
        return NO;
    }
    return BoxLaunchGuestApp(appId, containerId, openUrl);
}

@end
