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
#include <objc/runtime.h>

#define BoxPrivClass(name) ((Class)objc_lookUpClass(#name))

static inline void BoxSwizzle(Class class, SEL originalAction, SEL swizzledAction) {
    method_exchangeImplementations(class_getInstanceMethod(class, originalAction),
                                   class_getInstanceMethod(class, swizzledAction));
}

static inline void BoxSwizzleClassMethod(Class class, SEL originalAction, SEL swizzledAction) {
    method_exchangeImplementations(class_getClassMethod(class, originalAction),
                                   class_getClassMethod(class, swizzledAction));
}

/// Guest bundle ID, or nil when this process is not running a guest.
NSString *BoxGuestAppId(void);

/// Per-guest option dictionary (upstream guestAppInfo); never nil.
NSDictionary *BoxGuestAppInfo(void);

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

/// Return to the Seal UI. Prefers the host-exported BoxReturnToHost symbol
/// (provided by the Box Runtime; expected signature void BoxReturnToHost(void),
/// it writes box.selectedAppID=ui and relaunches). Falls back to writing
/// box.selectedAppID=ui and relaunching the host with
/// seal://box-launch?app-id=ui, then exiting.
void BoxReturnToHostUI(void);
