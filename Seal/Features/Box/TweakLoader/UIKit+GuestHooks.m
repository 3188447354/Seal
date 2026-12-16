//
//  UIKit+GuestHooks.m
//  Seal Box TweakLoader
//
//  Adapted from LiveContainer upstream TweakLoader/UIKit+GuestHooks.m.
//
//  LiveContainer is Copyright (C) 2024-2025 Duy Tran (kdt) and contributors,
//  licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
//  This file is a derivative work under the same license.
//
//  Seal adaptations:
//  - Gate: BoxGuestAppId() (NSUserDefaults key "boxGuestAppId") instead of
//    upstream NSUserDefaults.lcGuestAppId global.
//  - Host state (guestAppInfo / launch URL / live-process flag) comes from
//    BoxTweakLoaderShared instead of host-framework globals; this dylib
//    links no host app code.
//  - Control URLs use the Seal scheme: seal://box-launch?app-id=...&
//    container-id=...&open-url=<base64> (upstream:
//    <lcScheme>://livecontainer-launch?bundle-name=...&
//    container-folder-name=...&open-url=<base64>). The self-open and
//    web-page control hosts are renamed box-open-url / box-open-web-page /
//    box-install so they cannot collide with Seal's own seal:// routes.
//  - Switching guests relaunches the host via BoxRelaunchHostWithURL
//    (LSApplicationWorkspace + suicide, the upstream
//    launchToGuestAppWithURL: shape) instead of calling into host code.
//  - Removed: SideStore branches (sidestore scheme, builtinSideStore,
//    isSideStore pass-throughs) and the multi-LiveContainer clone logic
//    (forEachInstalledNotCurrentLC and friends; there is exactly one Seal).
//  - Removed: upstream localization (.loc) strings; alert copy is inline.
//  - Removed: hook__handleDelegateCallbacksWithOptions (dead code upstream,
//    its swizzle was commented out).
//  - Multitask/virtual-window related hooks (scene parameter correction,
//    window behaviour correction, orientation lock) are kept as upstream;
//    in phase-1 classic mode the orientation-lock scene hook only installs
//    when a guest explicitly requests an orientation lock, and the window
//    hooks only install for guests without a scene delegate, matching
//    upstream conditions.
//

@import UIKit;
#import "BoxTweakLoaderShared.h"
#import "BoxTweakUIKitPrivate.h"
#import <LocalAuthentication/LocalAuthentication.h>

UIInterfaceOrientation BoxOrientationLock = UIInterfaceOrientationUnknown;
NSMutableArray<NSString *> *BoxSupportedUrlSchemes = nil;
BOOL BoxLaunchURLProcessed = NO;

__attribute__((constructor))
static void BoxUIKitGuestHooksInit(void) {
    if (!BoxGuestAppId()) return;
    BoxSwizzle(UIApplication.class, @selector(_applicationOpenURLAction:payload:origin:), @selector(hook__applicationOpenURLAction:payload:origin:));
    BoxSwizzle(UIApplication.class, @selector(_connectUISceneFromFBSScene:transitionContext:), @selector(hook__connectUISceneFromFBSScene:transitionContext:));
    BoxSwizzle(UIApplication.class, @selector(openURL:options:completionHandler:), @selector(hook_openURL:options:completionHandler:));
    BoxSwizzle(UIApplication.class, @selector(canOpenURL:), @selector(hook_canOpenURL:));
    BoxSwizzle(UIApplication.class, @selector(setDelegate:), @selector(hook_setDelegate:));
    BoxSwizzle(UIScene.class, @selector(scene:didReceiveActions:fromTransitionContext:), @selector(hook_scene:didReceiveActions:fromTransitionContext:));
    BoxSwizzle(UIScene.class, @selector(openURL:options:completionHandler:), @selector(hook_openURL:options:completionHandler:));
    NSInteger orientationLockDirection = BoxGuestAppInfoInteger(@"LCOrientationLock");
    if (orientationLockDirection != 0 && [UIDevice.currentDevice userInterfaceIdiom] == UIUserInterfaceIdiomPhone) {
        switch (orientationLockDirection) {
            case 1:
                BoxOrientationLock = UIInterfaceOrientationLandscapeRight;
                break;
            case 2:
                BoxOrientationLock = UIInterfaceOrientationPortrait;
                break;
            default:
                break;
        }
        if (!BoxIsLiveProcess() && BoxOrientationLock != UIInterfaceOrientationUnknown) {
            BoxSwizzle(FBSSceneParameters.class, @selector(initWithXPCDictionary:), @selector(hook_initWithXPCDictionary:));
            BoxSwizzle(UIViewController.class, @selector(__supportedInterfaceOrientations), @selector(hook___supportedInterfaceOrientations));
            BoxSwizzle(UIViewController.class, @selector(shouldAutorotateToInterfaceOrientation:), @selector(hook_shouldAutorotateToInterfaceOrientation:));
            BoxSwizzle(UIWindow.class, @selector(setAutorotates:forceUpdateInterfaceOrientation:), @selector(hook_setAutorotates:forceUpdateInterfaceOrientation:));
        }
    }
}

// Best-effort lookup of another guest's default container in the Seal Box
// layout (BoxV2/Library/<appUUID>/Guest/<bundleID>.app, with the current
// guest bundle as the anchor). Returns nil when not found; the host is the
// authority and resolves the container itself when container-id is absent.
static NSString *BoxFindDefaultContainerWithBundleId(NSString *bundleId) {
    if (bundleId.length == 0) return nil;
    // <BoxV2>/Library/<appUUID>/Guest/<current>.app -> <BoxV2>/Library
    NSString *libraryPath = NSBundle.mainBundle.bundlePath
        .stringByDeletingLastPathComponent  // Guest
        .stringByDeletingLastPathComponent  // <appUUID>
        .stringByDeletingLastPathComponent; // Library
    NSArray<NSString *> *appFolders = [NSFileManager.defaultManager
        contentsOfDirectoryAtPath:libraryPath error:nil];
    for (NSString *appFolder in appFolders) {
        NSString *infoPath = [NSString stringWithFormat:@"%@/%@/Guest/%@.app/LCAppInfo.plist",
                              libraryPath, appFolder, bundleId];
        NSDictionary *infoDict = [NSDictionary dictionaryWithContentsOfFile:infoPath];
        if (infoDict[@"LCDataUUID"]) {
            return infoDict[@"LCDataUUID"];
        }
    }
    return nil;
}

static NSURL *BoxLaunchURLForAppId(NSString *appId, NSString *containerId, NSString *openUrl) {
    NSURLComponents *components = [NSURLComponents new];
    components.scheme = @"seal";
    components.host = @"box-launch";
    NSMutableArray<NSURLQueryItem *> *queryItems = [NSMutableArray new];
    if (appId.length > 0) {
        [queryItems addObject:[NSURLQueryItem queryItemWithName:@"app-id" value:appId]];
    }
    if (containerId.length > 0) {
        [queryItems addObject:[NSURLQueryItem queryItemWithName:@"container-id" value:containerId]];
    }
    if (openUrl.length > 0) {
        NSString *encoded = [[openUrl dataUsingEncoding:NSUTF8StringEncoding]
            base64EncodedStringWithOptions:0];
        [queryItems addObject:[NSURLQueryItem queryItemWithName:@"open-url" value:encoded]];
    }
    components.queryItems = queryItems;
    return components.URL;
}

static const char BoxAlertWindowKey;

static void BoxShowAlert(NSString *title, NSString *message,
                         NSString *okTitle, void (^okHandler)(void)) {
    UIWindowScene *scene = BoxForegroundWindowScene();
    if (!scene) {
        // No foreground window scene yet: retry once the guest becomes
        // active instead of attaching to an arbitrary scene (or losing
        // the alert entirely).
        __block id observer = nil;
        observer = [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            [NSNotificationCenter.defaultCenter removeObserver:observer];
            BoxShowAlert(title, message, okTitle, okHandler);
        }];
        return;
    }
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    window.frame = scene.coordinateSpace.bounds;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    void (^dismissWindow)(void) = ^{
        window.hidden = YES;
        window.windowScene = nil;
        objc_setAssociatedObject(alert, &BoxAlertWindowKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    };
    UIAlertAction *okAction = [UIAlertAction actionWithTitle:okTitle
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(UIAlertAction *action) {
        dismissWindow();
        if (okHandler) okHandler();
    }];
    [alert addAction:okAction];
    UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:@"取消"
                                                           style:UIAlertActionStyleCancel
                                                         handler:^(UIAlertAction *action) {
        dismissWindow();
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    UIWindow *topWindow = UIApplication.sharedApplication.windows.lastObject;
    window.windowLevel = topWindow ? topWindow.windowLevel + 1 : UIWindowLevelAlert;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, &BoxAlertWindowKey, window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void BoxShowSwitchAppConfirmation(NSURL *url, NSString *bundleId) {
    // If switching without asking is enabled, switch directly. Upstream
    // reads this from host defaults (LCSwitchAppWithoutAsking); the host
    // defaults are not reachable from the guest, so the guest-visible
    // defaults are consulted and the default remains "ask".
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"boxSwitchAppWithoutAsking"]) {
        BoxRelaunchHostWithURL(url);
        return;
    }
    NSString *message = [NSString stringWithFormat:@"切换到 %@？当前应用将会关闭。", bundleId];
    BoxShowAlert(@"Seal", message, @"确定", ^{
        BoxRelaunchHostWithURL(url);
    });
}

static void BoxOpenUniversalLink(NSString *decodedUrl) {
    NSURL *urlToOpen = [NSURL URLWithString:decodedUrl];
    if (![urlToOpen.scheme isEqualToString:@"https"] && ![urlToOpen.scheme isEqualToString:@"http"]) {
        NSData *data = [decodedUrl dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        NSString *finalUrl = [NSString stringWithFormat:@"seal://box-open-url?url=%@", encodedUrl];
        [[UIApplication sharedApplication] openURL:[NSURL URLWithString:finalUrl]
                                           options:@{}
                                 completionHandler:nil];
        return;
    }

    UIActivityContinuationManager *uacm = [[UIApplication sharedApplication] _getActivityContinuationManager];
    NSUserActivity *activity = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
    activity.webpageURL = urlToOpen;
    NSDictionary *dict = @{
        @"UIApplicationLaunchOptionsUserActivityKey": activity,
        @"UICanvasConnectionOptionsUserActivityKey": activity,
        @"UIApplicationLaunchOptionsUserActivityIdentifierKey": NSUUID.UUID.UUIDString,
        @"UINSUserActivitySourceApplicationKey": @"com.apple.mobilesafari",
        @"UIApplicationLaunchOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb,
        @"_UISceneConnectionOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb,
        @"_UISceneConnectionOptionsUserActivityKey": activity,
        @"UICanvasConnectionOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb
    };
    [uacm handleActivityContinuation:dict isSuspended:nil];
}

static void BoxOpenWebPage(NSString *webPageUrlString) {
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"boxOpenWebPageWithoutAsking"]) {
        BoxOpenUniversalLink(webPageUrlString);
        return;
    }
    // Upstream asks whether to hand the page to the host for the next
    // launch or open it in the current guest. The host hand-off is
    // expressed as returning to the Seal UI with the page as open-url.
    BoxShowAlert(@"Seal", @"在 Seal 中打开这个网页？", @"在 Seal 中打开", ^{
        BoxRelaunchHostWithURL(BoxLaunchURLForAppId(@"ui", nil, webPageUrlString));
    });
}

static void BoxAuthenticateUser(void (^completion)(BOOL success, NSError *error)) {
    LAContext *context = [[LAContext alloc] init];
    NSError *error = nil;

    if ([context canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication error:&error]) {
        [context evaluatePolicy:LAPolicyDeviceOwnerAuthentication
                localizedReason:@"需要验证身份才能切换应用"
                          reply:^(BOOL success, NSError *_Nullable evaluationError) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(success, evaluationError);
            });
        }];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([error code] == LAErrorPasscodeNotSet) {
                completion(YES, nil);
            } else {
                completion(NO, error);
            }
        });
    }
}

static void BoxHandleBoxLaunch(NSString *appId, NSString *containerId, NSURL *url) {
    // Locate the target guest in the Box library to honour isLocked.
    // Unlike upstream, a guest that is not found locally is not rejected
    // here: the host resolves app-id itself and reports unknown apps.
    NSDictionary *targetAppInfo = nil;
    NSString *libraryPath = NSBundle.mainBundle.bundlePath
        .stringByDeletingLastPathComponent
        .stringByDeletingLastPathComponent
        .stringByDeletingLastPathComponent;
    NSArray<NSString *> *appFolders = [NSFileManager.defaultManager
        contentsOfDirectoryAtPath:libraryPath error:nil];
    for (NSString *appFolder in appFolders) {
        NSString *infoPath = [NSString stringWithFormat:@"%@/%@/Guest/%@.app/LCAppInfo.plist",
                              libraryPath, appFolder, appId];
        targetAppInfo = [NSDictionary dictionaryWithContentsOfFile:infoPath];
        if (targetAppInfo) {
            // The host resolves app-id as the Box appUUID, while guest
            // code addresses other guests by bundle ID. Rewrite app-id to
            // the appUUID (the Library folder name) when it can be
            // resolved locally; otherwise forward the URL unchanged and
            // let the host decide.
            NSURLComponents *components = [NSURLComponents componentsWithURL:url
                                                       resolvingAgainstBaseURL:NO];
            NSMutableArray<NSURLQueryItem *> *queryItems = [NSMutableArray new];
            for (NSURLQueryItem *queryItem in components.queryItems) {
                if ([queryItem.name isEqualToString:@"app-id"]) {
                    [queryItems addObject:[NSURLQueryItem queryItemWithName:@"app-id"
                                                                      value:appFolder]];
                } else {
                    [queryItems addObject:queryItem];
                }
            }
            components.queryItems = queryItems;
            if (components.URL) url = components.URL;
            break;
        }
    }

    id isLockedValue = targetAppInfo[@"isLocked"];
    BOOL isLocked = ([isLockedValue isKindOfClass:NSNumber.class] ||
                     [isLockedValue isKindOfClass:NSString.class]) &&
                    [isLockedValue boolValue];
    if (isLocked) {
        BoxAuthenticateUser(^(BOOL success, NSError *error) {
            if (success) {
                BoxShowSwitchAppConfirmation(url, appId);
            } else if (error && error.code != LAErrorUserCancel) {
                NSLog(@"[Box] Authentication Error: %@", error.localizedDescription);
            }
        });
    } else {
        BoxShowSwitchAppConfirmation(url, appId);
    }
}

static BOOL BoxShouldRedirectOpenURLToHost(NSURL *url) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    return BoxIsLiveProcess() &&
           [ud boolForKey:@"boxRedirectURLToHost"] &&
           [[ud arrayForKey:@"boxGuestURLSchemes"] containsObject:url.scheme];
}

static BOOL BoxCanAppOpenItself(NSURL *url) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
        NSArray *urlTypes = [infoDictionary objectForKey:@"CFBundleURLTypes"];
        BoxSupportedUrlSchemes = [[NSMutableArray alloc] init];
        for (NSDictionary *urlType in urlTypes) {
            NSArray *schemes = [urlType objectForKey:@"CFBundleURLSchemes"];
            for (NSString *scheme in schemes) {
                [BoxSupportedUrlSchemes addObject:[scheme lowercaseString]];
            }
        }
    });
    return url.scheme.length > 0 &&
           [BoxSupportedUrlSchemes containsObject:[url.scheme lowercaseString]];
}

typedef NS_ENUM(NSInteger, BoxControlAppURLHandling) {
    BoxControlAppURLHandlingPassThrough,
    BoxControlAppURLHandlingReplaceURL,
    BoxControlAppURLHandlingStop,
};

static NSString *BoxDecodedURLStringFromControlURL(NSURL *url) {
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *realUrlEncoded = nil;
    for (NSURLQueryItem *queryItem in components.queryItems) {
        if ([queryItem.name isEqualToString:@"url"]) {
            realUrlEncoded = queryItem.value;
            break;
        }
    }
    if (!realUrlEncoded) {
        realUrlEncoded = components.queryItems.firstObject.value;
    }
    if (!realUrlEncoded) {
        return nil;
    }
    NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:realUrlEncoded options:0];
    if (!decodedData) {
        return nil;
    }
    return [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
}

static BoxControlAppURLHandling BoxHandleControlAppURL(NSURL *url, NSString **modifiedURLStr) {
    if (!url || url.isFileURL) {
        return BoxControlAppURLHandlingPassThrough;
    }

    // Only Seal control URLs are handled here; everything else passes
    // through to the guest untouched.
    if (![url.scheme isEqualToString:@"seal"]) {
        return BoxControlAppURLHandlingPassThrough;
    }
    NSString *urlHost = url.host;

    if ([urlHost isEqualToString:@"box-relaunch"]) {
        return BoxControlAppURLHandlingStop;
    }

    if ([urlHost isEqualToString:@"box-launch"]) {
        NSString *appId = nil;
        NSString *openUrl = nil;
        NSString *containerId = nil;
        NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem *queryItem in components.queryItems) {
            if ([queryItem.name isEqualToString:@"app-id"]) {
                appId = queryItem.value;
            } else if ([queryItem.name isEqualToString:@"open-url"]) {
                NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:queryItem.value options:0];
                openUrl = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
            } else if ([queryItem.name isEqualToString:@"container-id"]) {
                containerId = queryItem.value;
            }
        }

        // Launch back to the Seal UI.
        if ([appId isEqualToString:@"ui"]) {
            BoxShowSwitchAppConfirmation(url, @"Seal");
            return BoxControlAppURLHandlingStop;
        }
        if (appId.length == 0) {
            return BoxControlAppURLHandlingStop;
        }

        NSString *currentContainerId = [NSString stringWithUTF8String:getenv("HOME") ?: ""].lastPathComponent;
        if (!containerId) {
            containerId = BoxFindDefaultContainerWithBundleId(appId);
        }
        // Already running this guest (and container): deliver open-url.
        // app-id may be the guest bundle ID or its Box appUUID
        // (Library/<appUUID>/Guest/<bundleID>.app).
        NSString *currentAppUUID = NSBundle.mainBundle.bundlePath
            .stringByDeletingLastPathComponent
            .stringByDeletingLastPathComponent.lastPathComponent;
        if (([appId isEqualToString:BoxGuestAppId()] ||
             [appId isEqualToString:currentAppUUID]) &&
            (!containerId || [currentContainerId isEqualToString:containerId])) {
            if (openUrl) {
                if ([openUrl hasPrefix:@"file:"]) {
                    *modifiedURLStr = openUrl;
                    return BoxControlAppURLHandlingReplaceURL;
                } else {
                    BoxOpenUniversalLink(openUrl);
                }
            }
        } else {
            BoxHandleBoxLaunch(appId, containerId, url);
        }
        return BoxControlAppURLHandlingStop;
    }

    if ([urlHost isEqualToString:@"box-open-web-page"]) {
        NSString *decodedUrl = BoxDecodedURLStringFromControlURL(url);
        if (decodedUrl) {
            BoxOpenWebPage(decodedUrl);
        }
        return BoxControlAppURLHandlingStop;
    }

    if ([urlHost isEqualToString:@"box-open-url"]) {
        NSString *decodedUrl = BoxDecodedURLStringFromControlURL(url);
        if (!decodedUrl) {
            return BoxControlAppURLHandlingStop;
        }
        // Universal link: hand it to the activity continuation manager.
        if ([decodedUrl hasPrefix:@"https"]) {
            BoxOpenUniversalLink(decodedUrl);
            return BoxControlAppURLHandlingStop;
        }
        *modifiedURLStr = decodedUrl;
        return BoxControlAppURLHandlingReplaceURL;
    }

    if ([urlHost isEqualToString:@"box-install"]) {
        BoxShowAlert(@"Seal", @"请先返回 Seal 再安装应用。", @"确定", nil);
        return BoxControlAppURLHandlingStop;
    }

    // Unknown seal:// host: not a Box control URL. Let it pass through so
    // guest handling of seal-scheme links is not silently swallowed; the
    // system will route it to Seal on the next relaunch if unhandled.
    return BoxControlAppURLHandlingPassThrough;
}

// Handler for AppDelegate
@implementation UIApplication (BoxGuestHook)
- (void)hook__applicationOpenURLAction:(id)action payload:(NSDictionary *)payload origin:(id)origin {
    NSURL *url = [NSURL URLWithString:payload[UIApplicationLaunchOptionsURLKey]];
    NSString *replacementURLString = nil;
    BoxControlAppURLHandling decision = BoxHandleControlAppURL(url, &replacementURLString);
    if (decision == BoxControlAppURLHandlingStop) {
        return;
    }
    if (decision == BoxControlAppURLHandlingReplaceURL) {
        NSMutableDictionary *newPayload = [payload mutableCopy];
        newPayload[UIApplicationLaunchOptionsURLKey] = replacementURLString;
        [self hook__applicationOpenURLAction:action payload:newPayload origin:origin];
        return;
    }
    [self hook__applicationOpenURLAction:action payload:payload origin:origin];
}

- (void)hook__connectUISceneFromFBSScene:(id)scene transitionContext:(UIApplicationSceneTransitionContext *)context {
#if !TARGET_OS_MACCATALYST
    NSString *decodedUrlStr = BoxLaunchURLProcessed ? nil : BoxLaunchURLString();
    BoxLaunchURLProcessed = YES;
    NSString *urlStr;

    if (!decodedUrlStr && context.payload && (urlStr = context.payload[UIApplicationLaunchOptionsURLKey])) {
        do {
            if ([urlStr hasPrefix:@"seal://box-open-url"]) {
                NSURLComponents *components = [NSURLComponents componentsWithString:urlStr];
                NSString *realUrlEncoded = components.queryItems.firstObject.value;
                if (!realUrlEncoded) break;
                NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:realUrlEncoded options:0];
                decodedUrlStr = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
            } else if ([urlStr hasPrefix:@"seal://box-"]) {
                context.payload = nil;
                context.actions = nil;
            }
        } while (0);
    }

    do {
        if (!decodedUrlStr) break;
        NSURL *decodedUrl = [NSURL URLWithString:decodedUrlStr];

        NSMutableDictionary *newDict = [context.payload mutableCopy];
        if (!newDict) newDict = [NSMutableDictionary new];
        newDict[UIApplicationLaunchOptionsURLKey] = decodedUrlStr;
        context.payload = newDict;

        UIOpenURLAction *urlAction = nil;
        for (id obj in context.actions.allObjects) {
            if ([obj isKindOfClass:UIOpenURLAction.class]) {
                urlAction = obj;
                break;
            }
        }

        NSMutableSet *newActions = context.actions.mutableCopy;
        if (newActions && urlAction) {
            [newActions removeObject:urlAction];
        }
        if (!newActions) newActions = [NSMutableSet new];

        UIOpenURLAction *newUrlAction = [[UIOpenURLAction alloc] initWithURL:decodedUrl];
        [newActions addObject:newUrlAction];
        context.actions = newActions;
    } while (0);
#endif
    [self hook__connectUISceneFromFBSScene:scene transitionContext:context];
}

- (void)hook_openURL:(NSURL *)url options:(NSDictionary<NSString *, id> *)options completionHandler:(void (^)(BOOL))completion {
    BOOL openSelf = BoxCanAppOpenItself(url);
    BOOL redirectToHost = BoxShouldRedirectOpenURLToHost(url);
    if (openSelf || redirectToHost) {
        // Route the guest's own scheme back through the Seal control URL
        // so it is delivered to this guest instead of leaving the process.
        NSData *data = [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        NSString *finalUrlStr = [NSString stringWithFormat:@"seal://box-open-url?url=%@", encodedUrl];
        [self hook_openURL:[NSURL URLWithString:finalUrlStr] options:options completionHandler:completion];
    } else {
        [self hook_openURL:url options:options completionHandler:completion];
    }
}

- (BOOL)hook_canOpenURL:(NSURL *)url {
    return BoxCanAppOpenItself(url) || BoxShouldRedirectOpenURLToHost(url) || [self hook_canOpenURL:url];
}

- (void)hook_setDelegate:(id<UIApplicationDelegate>)delegate {
    if (![delegate respondsToSelector:@selector(application:configurationForConnectingSceneSession:options:)]) {
        // Install exactly once: swizzling again on a second setDelegate:
        // would exchange the implementations back and silently uninstall
        // the black-screen fix.
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            // Fix old apps black screen when UIApplicationSupportsMultipleScenes is YES
            BoxSwizzle(UIWindow.class, @selector(makeKeyAndVisible), @selector(hook_makeKeyAndVisible));
            BoxSwizzle(UIWindow.class, @selector(makeKeyWindow), @selector(hook_makeKeyWindow));
            BoxSwizzle(UIWindow.class, @selector(setHidden:), @selector(hook_setHidden:));
            // Fix apps that do not support UISceneDelegate getting 0 status bar frame
            BoxSwizzle(UIApplication.class, @selector(statusBarFrame), @selector(hook_statusBarFrame));
        });
    }
    [self hook_setDelegate:delegate];
}

+ (BOOL)_wantsApplicationBehaviorAsExtension {
    // Kept verbatim from upstream LiveContainer (same return value and
    // same misleading comment there): UIKit's
    // _UIApplicationWantsExtensionBehavior negates this, so returning
    // YES here is what makes the extension-behavior check answer NO and
    // lets delegate code run in the run loop in LiveProcess.
    return YES;
}

- (CGRect)hook_statusBarFrame {
    UIStatusBarManager *manager = [(UIWindowScene *)(UIApplication.sharedApplication.connectedScenes.anyObject) statusBarManager];
    if (manager) {
        return manager.statusBarFrame;
    } else {
        return [self hook_statusBarFrame];
    }
}
@end

// Handler for SceneDelegate
@implementation UIScene (BoxGuestHook)
- (void)hook_scene:(id)scene didReceiveActions:(NSSet *)actions fromTransitionContext:(id)context {
    UIOpenURLAction *urlAction = nil;
    for (id obj in actions.allObjects) {
        if ([obj isKindOfClass:UIOpenURLAction.class]) {
            urlAction = obj;
            break;
        }
    }

    if (!urlAction) {
        [self hook_scene:scene didReceiveActions:actions fromTransitionContext:context];
        return;
    }
    NSString *replacementURLString = nil;
    BoxControlAppURLHandling decision = BoxHandleControlAppURL(urlAction.url, &replacementURLString);
    if (decision == BoxControlAppURLHandlingStop) {
        return;
    }
    if (decision == BoxControlAppURLHandlingReplaceURL) {
        NSURL *finalURL = [NSURL URLWithString:replacementURLString];
        if (!finalURL) {
            return;
        }
        NSMutableSet *newActions = actions.mutableCopy;
        [newActions removeObject:urlAction];
        UIOpenURLAction *newUrlAction = [[UIOpenURLAction alloc] initWithURL:finalURL];
        [newActions addObject:newUrlAction];
        [self hook_scene:scene didReceiveActions:newActions fromTransitionContext:context];
        return;
    }
    [self hook_scene:scene didReceiveActions:actions fromTransitionContext:context];
}

- (void)hook_openURL:(NSURL *)url options:(UISceneOpenExternalURLOptions *)options completionHandler:(void (^)(BOOL success))completion {
    BOOL openSelf = BoxCanAppOpenItself(url);
    BOOL redirectToHost = BoxShouldRedirectOpenURLToHost(url);
    if (openSelf || redirectToHost) {
        NSData *data = [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        NSString *finalUrlStr = [NSString stringWithFormat:@"seal://box-open-url?url=%@", encodedUrl];
        [self hook_openURL:[NSURL URLWithString:finalUrlStr] options:options completionHandler:completion];
    } else {
        [self hook_openURL:url options:options completionHandler:completion];
    }
}
@end

@implementation FBSSceneParameters (BoxGuestHook)
- (instancetype)hook_initWithXPCDictionary:(NSDictionary *)dict {
    FBSSceneParameters *ans = [self hook_initWithXPCDictionary:dict];
    UIMutableApplicationSceneSettings *settings = [ans.settings mutableCopy];
    UIMutableApplicationSceneClientSettings *clientSettings = [ans.clientSettings mutableCopy];
    [settings setInterfaceOrientation:BoxOrientationLock];
    [clientSettings setInterfaceOrientation:BoxOrientationLock];
    ans.settings = settings;
    ans.clientSettings = clientSettings;
    return ans;
}
@end

@implementation UIViewController (BoxGuestHook)
- (UIInterfaceOrientationMask)hook___supportedInterfaceOrientations {
    if (BoxOrientationLock == UIInterfaceOrientationLandscapeRight) {
        return UIInterfaceOrientationMaskLandscape;
    } else {
        return UIInterfaceOrientationMaskPortrait;
    }
}

- (BOOL)hook_shouldAutorotateToInterfaceOrientation:(NSInteger)orientation {
    return YES;
}
@end

@implementation UIWindow (BoxGuestHook)
- (void)hook_setAutorotates:(BOOL)autorotates forceUpdateInterfaceOrientation:(BOOL)force {
    [self hook_setAutorotates:YES forceUpdateInterfaceOrientation:YES];
}

- (void)hook_makeKeyAndVisible {
    [self box_updateWindowScene];
    [self hook_makeKeyAndVisible];
}

- (void)hook_makeKeyWindow {
    [self box_updateWindowScene];
    [self hook_makeKeyWindow];
}

- (void)hook_resignKeyWindow {
    [self box_updateWindowScene];
    [self hook_resignKeyWindow];
}

- (void)hook_setHidden:(BOOL)hidden {
    [self box_updateWindowScene];
    [self hook_setHidden:hidden];
}

- (void)box_updateWindowScene {
    for (UIWindowScene *windowScene in UIApplication.sharedApplication.connectedScenes) {
        if (!self.windowScene && self.screen == windowScene.screen) {
            self.windowScene = windowScene;
            break;
        }
    }
}
@end
