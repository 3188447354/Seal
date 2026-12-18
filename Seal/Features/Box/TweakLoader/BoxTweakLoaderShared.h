//
//  BoxTweakLoaderShared.h
//  Seal Box TweakLoader
//
//  Shared helpers for the TweakLoader guest hooks, written for Seal.
//
//  Upstream LiveContainer passes guest/host state to TweakLoader through
//  globals in the host framework, surfaced as an NSUserDefaults category
//  (lcGuestAppId / guestAppInfo / lcMainBundle / lcAppUrlScheme /
//  isLiveProcess / lcLaunchURL, declared in upstream
//  LiveContainer/utils.h and implemented in LCBootstrap.m). Seal's
//  TweakLoader must not link host app code, so the equivalent state is
//  derived inside the guest process instead:
//
//  - BoxGuestAppId: NSUserDefaults key "boxGuestAppId", written by the
//    Box Runtime bootstrap before entering the guest (value = guest
//    bundle ID). Environment variable BOX_GUEST_APP_ID is accepted as a
//    fallback. Empty/nil means "not a guest process": no hooks install.
//  - BoxGuestAppInfo: NSDictionary from the "boxGuestAppInfo" defaults
//    key if present, otherwise LCAppInfo.plist inside the guest bundle
//    (NSBundle.mainBundle has already been swapped to the guest by the
//    bootstrap). Keys keep their upstream names (dontInjectTweakLoader,
//    LCTweakFolder, fixLocalNotification, ...); absent keys read as NO.
//  - BoxHostBundleIdentifier / BoxHostBundlePath: derived at runtime,
//    never hardcoded (see BoxTweakLoaderShared.m). In the guest process
//    NSBundle.mainBundle is the guest bundle, so the host identity comes
//    from the process entitlement and from this dylib's own image path.
//  - BoxIsLiveProcess: NO in phase 1 (classic mode). Defaults key
//    "boxIsLiveProcess" / env BOX_IS_LIVE_PROCESS can flip it in phase 2.
//  - BoxLaunchURLString: defaults key "boxLaunchURL" / env
//    BOX_LAUNCH_URL, the URL to deliver to the guest on scene connect
//    (upstream lcLaunchURL).
//
//  LiveContainer is Copyright (C) 2024-2025 Duy Tran (kdt) and contributors,
//  licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
//  The swizzle helpers below are taken from upstream LiveContainer/utils.h
//  under the same license.
//

#import <Foundation/Foundation.h>

/// box.log writer (flock append, redacted); plugin injection results
/// and return-to-host steps land in the host-visible log.
void BoxTweakLog(NSString *line);
#include <objc/runtime.h>

#define BoxPrivClass(name) ((Class)objc_lookUpClass(#name))

// Installing the same swizzle twice exchanges the implementations back
// and silently uninstalls the hook (e.g. hook_setDelegate: runs on every
// delegate assignment), so each triple is installed at most once.
// Missing class/methods are a logged no-op.
static inline BOOL BoxSwizzleOnce(Class class, SEL originalAction, SEL swizzledAction, BOOL isClassMethod) {
    if (!class || !originalAction || !swizzledAction) {
        NSLog(@"[Box] swizzle skipped: nil class/selector");
        return NO;
    }
    static NSMutableSet<NSString *> *installed;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ installed = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"%p|%s|%s|%d",
                     (void *)class, sel_getName(originalAction),
                     sel_getName(swizzledAction), isClassMethod];
    @synchronized (installed) {
        if ([installed containsObject:key]) {
            return NO;
        }
        Method original = isClassMethod ? class_getClassMethod(class, originalAction)
                                        : class_getInstanceMethod(class, originalAction);
        Method swizzled = isClassMethod ? class_getClassMethod(class, swizzledAction)
                                        : class_getInstanceMethod(class, swizzledAction);
        if (!original || !swizzled) {
            NSLog(@"[Box] swizzle skipped: %@ %s/%s not found",
                  NSStringFromClass(class), sel_getName(originalAction),
                  sel_getName(swizzledAction));
            return NO;
        }
        [installed addObject:key];
        method_exchangeImplementations(original, swizzled);
        return YES;
    }
}

static inline void BoxSwizzle(Class class, SEL originalAction, SEL swizzledAction) {
    BoxSwizzleOnce(class, originalAction, swizzledAction, NO);
}

static inline void BoxSwizzleClassMethod(Class class, SEL originalAction, SEL swizzledAction) {
    BoxSwizzleOnce(class, originalAction, swizzledAction, YES);
}

/// Guest bundle ID, or nil when this process is not running a guest.
NSString *BoxGuestAppId(void);

/// Type-checked reads of guest-writable LCAppInfo values: a wrong-typed
/// value (array/dict) reads as the default instead of crashing.
static inline BOOL BoxGuestAppInfoBool(NSString *key);
static inline NSInteger BoxGuestAppInfoInteger(NSString *key);

/// Per-guest option dictionary (upstream guestAppInfo); never nil.
NSDictionary *BoxGuestAppInfo(void);

static inline BOOL BoxGuestAppInfoBool(NSString *key) {
    id value = BoxGuestAppInfo()[key];
    if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) {
        return [value boolValue];
    }
    return NO;
}

static inline NSInteger BoxGuestAppInfoInteger(NSString *key) {
    id value = BoxGuestAppInfo()[key];
    if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) {
        return [value integerValue];
    }
    return 0;
}

/// Host (Seal) bundle identifier derived at runtime; may be nil if every
/// derivation path fails.
NSString *BoxHostBundleIdentifier(void);

/// Host (Seal) .app bundle path derived from this dylib's image path;
/// may be nil.
NSString *BoxHostBundlePath(void);

/// YES only in the phase-2 multitask (LiveProcess-style) guest process.
BOOL BoxIsLiveProcess(void);

/// URL string to deliver to the guest once its scene connects, or nil.
NSString *BoxLaunchURLString(void);

/// Relaunch the host app with the given seal://box-launch URL as payload,
/// then terminate this guest process. Mirrors upstream
/// LCSharedUtils launchToGuestAppWithURL: / launchToGuestAppWithClassicMode:
/// (LSApplicationWorkspace open self + suicide in the completion handler),
/// which is required because opening our own scheme from inside the guest
/// process would just be delivered back to the guest hooks.
void BoxRelaunchHostWithURL(NSURL *url);

@class UIWindowScene;
/// The foreground-active window scene, or nil when the guest has none
/// (background / scene not yet connected). Alert windows must attach to
/// a real UIWindowScene; connectedScenes.anyObject can be a non-window
/// scene or a background one.
UIWindowScene *BoxForegroundWindowScene(void);

/// Return to the Seal UI. Prefers the host-exported BoxReturnToHost symbol
/// (provided by the Box Runtime; expected signature void BoxReturnToHost(void),
/// it writes box.selectedAppID=ui and relaunches). Falls back to writing
/// box.selectedAppID=ui and relaunching the host with
/// seal://box-launch?app-id=ui, then exiting.
void BoxReturnToHostUI(void);
