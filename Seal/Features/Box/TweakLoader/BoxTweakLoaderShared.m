//
//  BoxTweakLoaderShared.m
//  Seal Box TweakLoader
//
//  Implementation of the shared helpers declared in
//  BoxTweakLoaderShared.h. Written for Seal; the relaunch-and-suicide
//  shape mirrors upstream LiveContainer LCSharedUtils
//  (launchToGuestAppWithClassicMode:) and the entitlement-based host
//  identity lookup mirrors upstream TweakLoader/DocumentPicker.m
//  (hook_setHostIdentifier:).
//
//  LiveContainer is Copyright (C) 2024-2025 Duy Tran (kdt) and contributors,
//  licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
//  This file is a derivative work under the same license.
//

#import "BoxTweakLoaderShared.h"
#import "BoxTweakUIKitPrivate.h"
#import "BoxTweakFoundationPrivate.h"
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <sys/file.h>
#include <unistd.h>

// Multi-level private-class resolution (exact -> module-prefixed ->
// class-list suffix scan), each level verified by a marker method.
// Local copy: this dylib cannot link the host's BoxResolvePrivateClass.
static Class BoxResolveClass(NSString *name, SEL marker) {
    BOOL (^verifies)(Class) = ^BOOL(Class cls) {
        return cls && (!marker || [cls respondsToSelector:marker] ||
                       [cls instancesRespondToSelector:marker]);
    };
    Class exact = objc_lookUpClass(name.UTF8String);
    if (verifies(exact)) return exact;
    for (NSString *prefix in @[@"_", @"FB", @"RBS", @"BS", @"LS", @"_LS"]) {
        Class candidate = objc_lookUpClass(
            [prefix stringByAppendingString:name].UTF8String);
        if (verifies(candidate)) return candidate;
    }
    if (marker) {
        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        Class found = Nil;
        for (unsigned int i = 0; i < count && !found; i++) {
            if ([NSStringFromClass(classes[i]) hasSuffix:name] &&
                verifies(classes[i])) {
                found = classes[i];
            }
        }
        free(classes);
        return found;
    }
    return Nil;
}

static NSString *BoxEnvString(const char *name) {
    const char *value = getenv(name);
    if (!value || !value[0]) return nil;
    return [NSString stringWithUTF8String:value];
}

// box.log writer (same flock-append shape as the host/extension
// writers). The root arrives via BOX_ROOT_PATH, pinned by the bootstrap
// before guest hooks exist (classic) or preset by the host
// (LiveProcess); without it, fall back to the legacy root under the
// captured host home. Return-to-host steps must land in the host log:
// on device the classic return produced no log lines at all, so which
// return path ran (host symbol vs fallback) was unknowable.
static void BoxTweakLog(NSString *line) {
    NSString *root = BoxEnvString("BOX_ROOT_PATH");
    if (!root.length) {
        NSString *hostHome = BoxEnvString("BOX_HOST_HOME");
        if (!hostHome.length) return;
        root = [hostHome stringByAppendingPathComponent:
            @"Library/Application Support/Seal/BoxV2"];
    }
    [NSFileManager.defaultManager createDirectoryAtPath:root
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [root stringByAppendingPathComponent:@"box.log"];
    NSString *entry = [NSString stringWithFormat:@"%@ pid=%d %@\n",
                       NSDate.date, getpid(), line ?: @""];
    // Redact like the other writers: absolute paths collapse to their
    // last component, single line truncated.
    NSRegularExpression *pathRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?:/[A-Za-z0-9._~%+-]+){3,}"
                             options:0 error:nil];
    if (pathRegex) {
        NSMutableString *result = [NSMutableString string];
        NSUInteger cursor = 0;
        for (NSTextCheckingResult *match in
             [pathRegex matchesInString:entry options:0
                                  range:NSMakeRange(0, entry.length)]) {
            [result appendString:[entry substringWithRange:
                NSMakeRange(cursor, match.range.location - cursor)]];
            NSString *last = [[entry substringWithRange:match.range]
                componentsSeparatedByString:@"/"].lastObject ?: @"";
            [result appendFormat:@"…/%@", last];
            cursor = NSMaxRange(match.range);
        }
        [result appendString:[entry substringFromIndex:cursor]];
        entry = result;
    }
    if (entry.length > 2000) {
        entry = [[entry substringToIndex:2000]
            stringByAppendingString:@"…<truncated>\n"];
    }
    int fd = open(path.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    flock(fd, LOCK_EX);
    NSData *data = [entry dataUsingEncoding:NSUTF8StringEncoding];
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

// The Box Runtime (in the host app) also surfaces guest state through an
// NSUserDefaults category (boxGuestAppIdValue / boxGuestAppInfo /
// boxLaunchURLValue / boxHostBundle / isLiveProcess). Messaging it via
// the ObjC runtime keeps this dylib free of any link dependency on host
// code while bridging both contracts; the defaults key / environment
// remain the primary sources.
static id BoxHostDefaultsValue(SEL selector) {
    if ([NSUserDefaults respondsToSelector:selector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        return [NSUserDefaults performSelector:selector];
#pragma clang diagnostic pop
    }
    return nil;
}

static BOOL BoxHostDefaultsBool(SEL selector) {
    // isLiveProcess returns a C bool, so performSelector (id return) is
    // not usable; call the IMP with the correct signature.
    Method method = class_getClassMethod(NSUserDefaults.class, selector);
    if (!method) return NO;
    BOOL (*imp)(id, SEL) = (BOOL (*)(id, SEL))method_getImplementation(method);
    return imp(NSUserDefaults.class, selector);
}

NSString *BoxGuestAppId(void) {
    static NSString *guestAppId;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id value = [NSUserDefaults.standardUserDefaults objectForKey:@"boxGuestAppId"];
        if ([value isKindOfClass:NSString.class] && [value length] > 0) {
            guestAppId = [value copy];
        } else if (BoxEnvString("BOX_GUEST_APP_ID")) {
            guestAppId = [BoxEnvString("BOX_GUEST_APP_ID") copy];
        } else {
            id hostValue = BoxHostDefaultsValue(@selector(boxGuestAppIdValue));
            if ([hostValue isKindOfClass:NSString.class] && [hostValue length] > 0) {
                guestAppId = [hostValue copy];
            }
        }
    });
    return guestAppId;
}

NSDictionary *BoxGuestAppInfo(void) {
    static NSDictionary *guestAppInfo;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id value = [NSUserDefaults.standardUserDefaults objectForKey:@"boxGuestAppInfo"];
        if ([value isKindOfClass:NSDictionary.class]) {
            guestAppInfo = [value copy];
        } else if ([BoxHostDefaultsValue(@selector(boxGuestAppInfo)) isKindOfClass:NSDictionary.class]) {
            guestAppInfo = [BoxHostDefaultsValue(@selector(boxGuestAppInfo)) copy];
        } else {
            // NSBundle.mainBundle is the guest bundle here (the bootstrap
            // swapped it before dlopen-ing the guest, which is what loaded
            // this dylib). Upstream stores per-guest options in
            // LCAppInfo.plist inside the guest bundle.
            NSString *path = [NSBundle.mainBundle.bundlePath
                stringByAppendingPathComponent:@"LCAppInfo.plist"];
            guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:path] ?: @{};
        }
    });
    return guestAppInfo;
}

NSString *BoxHostBundlePath(void) {
    static NSString *hostBundlePath;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *envPath = BoxEnvString("BOX_HOST_BUNDLE_PATH");
        if (envPath.length > 0) {
            hostBundlePath = [envPath copy];
            return;
        }
        id hostBundle = BoxHostDefaultsValue(@selector(boxHostBundle));
        if ([hostBundle isKindOfClass:NSBundle.class] &&
            [[hostBundle bundlePath] hasSuffix:@".app"]) {
            hostBundlePath = [[hostBundle bundlePath] copy];
            return;
        }
        // This dylib ships at Seal.app/Frameworks/TweakLoader.dylib but is
        // loaded through a symlink inside the Box library
        // (.../Tweaks/TweakLoader.dylib), so resolve the real path first.
        Dl_info info;
        if (dladdr((const void *)BoxHostBundlePath, &info) && info.dli_fname) {
            char resolved[PATH_MAX];
            const char *path = realpath(info.dli_fname, resolved) ? resolved : info.dli_fname;
            NSString *imagePath = [NSString stringWithUTF8String:path];
            // .../Seal.app/Frameworks/TweakLoader.dylib -> .../Seal.app
            NSString *candidate = imagePath.stringByDeletingLastPathComponent
                                              .stringByDeletingLastPathComponent;
            if ([candidate.pathExtension isEqualToString:@"app"]) {
                hostBundlePath = [candidate copy];
            }
        }
    });
    return hostBundlePath;
}

NSString *BoxHostBundleIdentifier(void) {
    static NSString *hostBundleIdentifier;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *envId = BoxEnvString("BOX_HOST_BUNDLE_ID");
        if (envId.length > 0) {
            hostBundleIdentifier = [envId copy];
            return;
        }
        // The guest runs inside the host process, so the process
        // entitlement still carries the host identity even though
        // NSBundle.mainBundle now points at the guest. This is the same
        // lookup upstream DocumentPicker.m uses for the host identifier,
        // and it stays correct when Seal is re-signed under a different
        // bundle ID (free-account resigning appends the team ID).
        void *task = SecTaskCreateFromSelf(NULL);
        if (task) {
            CFErrorRef error = NULL;
            CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), &error);
            CFRelease(task);
            if (value) {
                NSString *entitlement = (__bridge NSString *)value;
                NSRange dotRange = [entitlement rangeOfString:@"."];
                if (dotRange.location != NSNotFound && dotRange.location + 1 < entitlement.length) {
                    hostBundleIdentifier = [[entitlement substringFromIndex:dotRange.location + 1] copy];
                }
                CFRelease(value);
            } else if (error) {
                CFRelease(error);
            }
        }
        if (!hostBundleIdentifier) {
            NSString *hostPath = BoxHostBundlePath();
            if (hostPath) {
                hostBundleIdentifier = [[NSBundle bundleWithPath:hostPath].bundleIdentifier copy];
            }
        }
    });
    return hostBundleIdentifier;
}

BOOL BoxIsLiveProcess(void) {
    static BOOL isLiveProcess;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        isLiveProcess = [NSUserDefaults.standardUserDefaults boolForKey:@"boxIsLiveProcess"] ||
                        BoxEnvString("BOX_IS_LIVE_PROCESS") != nil ||
                        BoxHostDefaultsBool(@selector(isLiveProcess));
    });
    return isLiveProcess;
}

NSString *BoxLaunchURLString(void) {
    static NSString *launchURL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id value = [NSUserDefaults.standardUserDefaults objectForKey:@"boxLaunchURL"];
        if ([value isKindOfClass:NSString.class] && [value length] > 0) {
            launchURL = [value copy];
        } else if (BoxEnvString("BOX_LAUNCH_URL")) {
            launchURL = [BoxEnvString("BOX_LAUNCH_URL") copy];
        } else {
            id hostValue = BoxHostDefaultsValue(@selector(boxLaunchURLValue));
            if ([hostValue isKindOfClass:NSString.class] && [hostValue length] > 0) {
                launchURL = [hostValue copy];
            }
        }
    });
    return launchURL;
}

UIWindowScene *BoxForegroundWindowScene(void);

// One relaunch attempt at a time: repeated home-button taps while a
// relaunch is in flight must not stack openApplication calls.
static BOOL BoxRelaunchInFlight;

static void BoxPresentRelaunchFailure(NSError *error) {
    // Stay in the guest and say so; the home button remains available to
    // retry. Killing the guest on a failed relaunch drops the user on
    // the home screen with no way back into either app state.
    NSLog(@"[Box] return-to-host relaunch failed: %@", error);
    BoxTweakLog([NSString stringWithFormat:
        @"return relaunch failed error=%@", error]);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindowScene *scene = BoxForegroundWindowScene();
        UIWindow *window = nil;
        for (UIWindow *candidate in scene.windows) {
            if (candidate.isKeyWindow) { window = candidate; break; }
            if (!window && !candidate.hidden) window = candidate;
        }
        UIViewController *presenter = window.rootViewController;
        while (presenter.presentedViewController) {
            presenter = presenter.presentedViewController;
        }
        if (!presenter || [presenter isKindOfClass:UIAlertController.class]) return;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"返回 Seal 失败"
                             message:@"未能拉起 Seal，仍停留在客应用内。点小房子可重试。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                   style:UIAlertActionStyleDefault
                                                 handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
    });
}

void BoxRelaunchHostWithURL(NSURL *url) {
    if (BoxRelaunchInFlight) return;
    BoxRelaunchInFlight = YES;
    // Diagnostic record of the pending control URL only: the payload URL
    // in the FrontBoard options below is the delivery channel, and the
    // host clears this key when it next appears (it never acts on it, so
    // a stale value cannot trigger a second launch). It exists so a
    // failed return leaves evidence of where the user was headed.
    if (url) {
        [NSUserDefaults.standardUserDefaults setObject:url.absoluteString
                                                forKey:@"boxPendingLaunchURL"];
        [NSUserDefaults.standardUserDefaults synchronize];
    }
    NSString *hostBundleId = BoxHostBundleIdentifier();
    LSApplicationWorkspace *workspace = [BoxResolveClass(@"LSApplicationWorkspace", @selector(defaultWorkspace)) defaultWorkspace];
    if (hostBundleId.length > 0 && workspace &&
        [workspace respondsToSelector:@selector(openApplicationWithBundleIdentifier:configuration:completionHandler:)]) {
        _LSOpenConfiguration *configuration = [BoxResolveClass(@"LSOpenConfiguration", @selector(setFrontBoardOptions:)) new];
        // FBSOpenApplicationOptionKeyPayloadURL is a data symbol in the
        // private FrontBoardServices framework, which may not be loaded
        // in the guest process; resolve it dynamically instead of
        // referencing the extern (a non-lazy data binding could fail the
        // whole dylib load). Upstream only referenced it from host code.
        NSString *payloadKey = nil;
        NSString *const *payloadKeyPtr = (NSString *const *)dlsym(RTLD_DEFAULT, "FBSOpenApplicationOptionKeyPayloadURL");
        if (payloadKeyPtr) payloadKey = *payloadKeyPtr;
        if (url && payloadKey) {
            configuration.frontBoardOptions = @{payloadKey: url};
        }
        __block BOOL settled = NO;
        [workspace openApplicationWithBundleIdentifier:hostBundleId
                                         configuration:configuration
                                     completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (settled) return;
                settled = YES;
                if (success) {
                    // Host is coming up; only now may the guest exit.
                    BoxTweakLog(@"return relaunch success, exiting guest");
                    exit(0);
                }
                BoxRelaunchInFlight = NO;
                BoxPresentRelaunchFailure(error);
            });
        }];
        // The completion may never fire. An unknown result must not kill
        // the guest: log the timeout, release the in-flight latch so the
        // user can retry, and let a late success still exit above.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (settled) return;
            NSLog(@"[Box] return-to-host relaunch completion timed out; staying in guest");
            BoxTweakLog(@"return relaunch completion timed out; staying in guest");
            BoxRelaunchInFlight = NO;
            BoxPresentRelaunchFailure(nil);
        });
        return;
    }
    // No host identity: fall back to opening the control URL, with the
    // same success-only exit rule.
    if (!url) {
        BoxRelaunchInFlight = NO;
        BoxPresentRelaunchFailure(nil);
        return;
    }
    [UIApplication.sharedApplication openURL:url options:@{}
                           completionHandler:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (success) {
                BoxTweakLog(@"return openURL success, exiting guest");
                exit(0);
            }
            BoxRelaunchInFlight = NO;
            BoxPresentRelaunchFailure(nil);
        });
    }];
}

UIWindowScene *BoxForegroundWindowScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
        if (!fallback && scene.activationState == UISceneActivationStateForegroundInactive) {
            fallback = (UIWindowScene *)scene;
        }
    }
    return fallback;
}

void BoxReturnToHostUI(void) {
    // Multitask guest: the Seal host is alive hosting this scene. Post the
    // return notification directly — never relaunch/exit from here, even if
    // the host-exported BoxReturnToHost symbol cannot be found (the appex
    // executable does not export it by default; that fallback killed the
    // guest and read as a crash).
    if (getenv("BOX_LIVEPROCESS")) {
        // Darwin notifications carry no userInfo, so the container
        // identity rides in the notification name; the host only hides
        // the named guest. BOX_CONTAINER_ID is set by the LiveProcess
        // entry point from the validated extension request.
        const char *containerID = getenv("BOX_CONTAINER_ID");
        NSString *name = containerID && containerID[0]
            ? [NSString stringWithFormat:@"com.mjorb.seal.box.returnToHost.%s", containerID]
            : @"com.mjorb.seal.box.returnToHost";
        BoxTweakLog([NSString stringWithFormat:
            @"home tapped liveprocess=1 container=%s posting return notification",
            containerID ?: "(missing)"]);
        // Channel 1: App Group flag file. Darwin notifications posted
        // from the extension sandbox did not reach the host on device
        // (1.1.12: posted repeatedly, host never received), so the flag
        // the host polls while a guest is visible is the guarantee.
        NSString *root = BoxEnvString(@"BOX_ROOT_PATH");
        if (root.length && containerID && containerID[0]) {
            NSString *flag = [root stringByAppendingPathComponent:
                [NSString stringWithFormat:@"return-request-%s.flag",
                    [[NSString stringWithUTF8String:containerID]
                        .lowercaseString UTF8String]]];
            BOOL wrote = [@"1" writeToFile:flag atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
            BoxTweakLog([NSString stringWithFormat:
                @"return flag write ok=%d", wrote]);
        } else {
            BoxTweakLog(@"return flag skipped: root/container missing; "
                        @"notification+URL channels only, host overlay home is the guarantee");
        }
        // Channel 2: Darwin notification (kept; harmless if dropped).
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)name.lowercaseString, NULL, NULL, true);
        BoxTweakLog(@"liveprocess return notification posted");
        // Channel 3: bring the host forward with the control URL (the
        // upstream LiveContainer return path). No exit: the guest stays
        // alive for re-entry; the host hides its scene on receipt.
        NSString *hostBundleId = BoxHostBundleIdentifier();
        LSApplicationWorkspace *workspace =
            [BoxResolveClass(@"LSApplicationWorkspace", @selector(defaultWorkspace)) defaultWorkspace];
        if (hostBundleId.length > 0 && workspace &&
            [workspace respondsToSelector:
                @selector(openApplicationWithBundleIdentifier:configuration:completionHandler:)]) {
            _LSOpenConfiguration *configuration =
                [BoxResolveClass(@"LSOpenConfiguration", @selector(setFrontBoardOptions:)) new];
            NSString *payloadKey = nil;
            NSString *const *payloadKeyPtr = (NSString *const *)
                dlsym(RTLD_DEFAULT, "FBSOpenApplicationOptionKeyPayloadURL");
            if (payloadKeyPtr) payloadKey = *payloadKeyPtr;
            if (payloadKey) {
                // Always carry app-id=ui, even without a container ID:
                // opening the host with no payload just foregrounds
                // Seal with the guest scene still presented on top.
                NSURL *url = [NSURL URLWithString:containerID && containerID[0]
                    ? [NSString stringWithFormat:
                        @"seal://box-launch?app-id=ui&container-id=%s", containerID]
                    : @"seal://box-launch?app-id=ui"];
                configuration.frontBoardOptions = @{payloadKey: url};
            }
            [workspace openApplicationWithBundleIdentifier:hostBundleId
                                             configuration:configuration
                                         completionHandler:^(BOOL success, NSError *error) {
                BoxTweakLog([NSString stringWithFormat:
                    @"return open host success=%d error=%@",
                    success, error.localizedDescription ?: @"(null)"]);
            }];
        } else {
            BoxTweakLog(@"return open host unavailable, flag channel only");
        }
        return;
    }
    typedef void (*BoxReturnToHostFn)(void);
    BoxReturnToHostFn returnToHost = (BoxReturnToHostFn)dlsym(RTLD_DEFAULT, "BoxReturnToHost");
    BoxTweakLog([NSString stringWithFormat:
        @"home tapped liveprocess=0 hostSymbol=%d", returnToHost != NULL]);
    if (returnToHost) {
        returnToHost();
        BoxTweakLog(@"host BoxReturnToHost returned (relaunch pending)");
        return;
    }
    // Fallback: record the intent, relaunch the host with app-id=ui, exit.
    // This path must clear the same keys the host symbol clears —
    // box.guestRunning above all: leaving it set made the next host
    // bootstrap report the intentional return as a guest crash
    // ("上次客应用未正常返回", 2026-12-17 device log).
    [NSUserDefaults.standardUserDefaults setObject:@"ui" forKey:@"box.selectedAppID"];
    [NSUserDefaults.standardUserDefaults synchronize];
    NSString *hostBundleId = BoxHostBundleIdentifier();
    BoxTweakLog([NSString stringWithFormat:
        @"return fallback hostId=%@", hostBundleId]);
    if (hostBundleId.length > 0) {
        CFStringRef domain = (__bridge CFStringRef)hostBundleId;
        CFPreferencesSetAppValue(CFSTR("box.selectedAppID"), CFSTR("ui"), domain);
        for (NSString *key in @[@"box.selectedContainerID", @"box.launchURL",
                                @"boxGuestAppId", @"box.guestRunning"]) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, domain);
        }
        CFPreferencesAppSynchronize(domain);
        BoxTweakLog(@"return fallback ui selection written guestRunning cleared");
    }
    BoxRelaunchHostWithURL([NSURL URLWithString:@"seal://box-launch?app-id=ui"]);
}
