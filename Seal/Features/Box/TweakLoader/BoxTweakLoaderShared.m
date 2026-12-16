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
#include <limits.h>
#include <stdlib.h>
#include <unistd.h>

static NSString *BoxEnvString(const char *name) {
    const char *value = getenv(name);
    if (!value || !value[0]) return nil;
    return [NSString stringWithUTF8String:value];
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

void BoxRelaunchHostWithURL(NSURL *url) {
    // Record the pending control URL as a belt-and-braces channel in case
    // the FrontBoard payload option below is unavailable in this process.
    if (url) {
        [NSUserDefaults.standardUserDefaults setObject:url.absoluteString
                                                forKey:@"boxPendingLaunchURL"];
        [NSUserDefaults.standardUserDefaults synchronize];
    }
    NSString *hostBundleId = BoxHostBundleIdentifier();
    LSApplicationWorkspace *workspace = [BoxPrivClass(LSApplicationWorkspace) defaultWorkspace];
    if (hostBundleId.length > 0 && workspace &&
        [workspace respondsToSelector:@selector(openApplicationWithBundleIdentifier:configuration:completionHandler:)]) {
        _LSOpenConfiguration *configuration = [BoxPrivClass(_LSOpenConfiguration) new];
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
        // Ask the system to bring up a fresh host instance, then kill this
        // guest process from the completion handler (upstream shape).
        [workspace openApplicationWithBundleIdentifier:hostBundleId
                                         configuration:configuration
                                     completionHandler:^(BOOL success, NSError *error) {
            (void)success;
            (void)error;
            exit(0);
        }];
        // Safety net: if the completion handler never fires, still hand
        // the device back instead of leaving a zombie guest in front.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            exit(0);
        });
        return;
    }
    // No host identity: fall back to opening the control URL and exiting.
    if (url) {
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        exit(0);
    });
}

void BoxReturnToHostUI(void) {
    // Multitask guest: the Seal host is alive hosting this scene. Post the
    // return notification directly — never relaunch/exit from here, even if
    // the host-exported BoxReturnToHost symbol cannot be found (the appex
    // executable does not export it by default; that fallback killed the
    // guest and read as a crash).
    if (getenv("BOX_LIVEPROCESS")) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.mjorb.seal.box.returnToHost"), NULL, NULL, true);
        return;
    }
    typedef void (*BoxReturnToHostFn)(void);
    BoxReturnToHostFn returnToHost = (BoxReturnToHostFn)dlsym(RTLD_DEFAULT, "BoxReturnToHost");
    if (returnToHost) {
        returnToHost();
        return;
    }
    // Fallback: record the intent, relaunch the host with app-id=ui, exit.
    [NSUserDefaults.standardUserDefaults setObject:@"ui" forKey:@"box.selectedAppID"];
    [NSUserDefaults.standardUserDefaults synchronize];
    NSString *hostBundleId = BoxHostBundleIdentifier();
    if (hostBundleId.length > 0) {
        CFPreferencesSetAppValue(CFSTR("box.selectedAppID"), CFSTR("ui"),
                                 (__bridge CFStringRef)hostBundleId);
        CFPreferencesAppSynchronize((__bridge CFStringRef)hostBundleId);
    }
    BoxRelaunchHostWithURL([NSURL URLWithString:@"seal://box-launch?app-id=ui"]);
}
