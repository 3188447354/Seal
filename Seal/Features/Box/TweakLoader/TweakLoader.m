//
//  TweakLoader.m
//  Seal Box TweakLoader
//
//  Adapted from LiveContainer upstream TweakLoader/TweakLoader.m
//  (guest tweak/plugin loader).
//
//  LiveContainer is Copyright (C) 2024-2025 Duy Tran (kdt) and contributors,
//  licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
//  This file is a derivative work under the same license.
//
//  Seal adaptations:
//  - Global tweaks folder comes from the BOX_GLOBAL_TWEAKS_FOLDER
//    environment variable (upstream: LC_GLOBAL_TWEAKS_FOLDER), set by the
//    Box Runtime bootstrap before entering the guest. A missing variable
//    is a clean no-op (upstream would build an NSString from NULL).
//  - Added the BoxGuestAppId() gate so tweaks never load into the Seal UI
//    process if the environment leaks.
//  - CydiaSubstrate is optional: it is dlopen-ed from
//    <host>.app/Frameworks/CydiaSubstrate.framework when present, and a
//    missing/failing substrate is logged only -- no error entry, no
//    alert -- and the remaining tweaks still load. The host bundle path
//    is derived at runtime (BoxHostBundlePath), not from a host global.
//  - Guest options via BoxGuestAppInfo(); the per-guest tweak folder key
//    accepts BoxTweakFolder and falls back to upstream LCTweakFolder.
//  - Tweak load failures keep the upstream alert behaviour.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#import "BoxTweakLoaderShared.h"

static NSString *BoxLoadTweakAtURL(NSURL *url) {
    NSString *tweakPath = url.path;
    NSString *tweak = tweakPath.lastPathComponent;
    if (![tweakPath hasSuffix:@".dylib"] && ![tweakPath hasSuffix:@".framework"]) {
        return nil;
    }
    if ([tweakPath hasSuffix:@".framework"]) {
        NSURL *infoPlistURL = [url URLByAppendingPathComponent:@"Info.plist"];
        NSDictionary *infoDict = [NSDictionary dictionaryWithContentsOfURL:infoPlistURL];
        NSString *binary = infoDict[@"CFBundleExecutable"];
        if (!binary || ![binary isKindOfClass:NSString.class]) {
            return [NSString stringWithFormat:@"Unable to load %@: Unable to read Info.Plist", tweak];
        }
        tweakPath = [[url URLByAppendingPathComponent:binary] path];
    }

    void *handle = dlopen(tweakPath.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
    const char *error = dlerror();
    if (handle) {
        NSLog(@"Loaded tweak %@", tweak);
        BoxTweakLog([NSString stringWithFormat:@"plugin injected name=%@ ok=1", tweak]);
        return nil;
    } else if (error) {
        NSLog(@"Error: %s", error);
        BoxTweakLog([NSString stringWithFormat:@"plugin injected name=%@ ok=0 error=%s", tweak, error]);
        return @(error);
    } else {
        NSLog(@"Error: dlopen(%@): Unknown error because dlerror() returns NULL", tweak);
        return [NSString stringWithFormat:@"dlopen(%@): unknown error, handle is NULL", tweakPath];
    }
}

static void BoxLoadTweaksRecursively(NSURL *folderURL, NSMutableArray *errors) {
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folderURL
                                                          includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                                             options:0
                                                                               error:nil];
    for (NSURL *fileURL in items) {
        NSString *name = fileURL.lastPathComponent;
        if ([name hasSuffix:@".disabled"]) {
            NSLog(@"Skipping disabled tweak %@", name);
            continue;
        }
        NSNumber *isDirectory = nil;
        [fileURL getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
        // a .framework is a directory but loads as a single tweak
        if (isDirectory.boolValue && ![name hasSuffix:@".framework"]) {
            BoxLoadTweaksRecursively(fileURL, errors);
        } else {
            NSString *error = BoxLoadTweakAtURL(fileURL);
            if (error) {
                [errors addObject:error];
            }
        }
    }
}

static const char BoxDlerrAlertWindowKey;

static void BoxShowDlerrAlert(NSString *error) {
    UIWindowScene *scene = BoxForegroundWindowScene();
    if (!scene) {
        // Guest scene not connected yet (tweaks load early): show the
        // alert once the guest becomes active instead of attaching to
        // an arbitrary scene or dropping it.
        __block id observer = nil;
        observer = [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            [NSNotificationCenter.defaultCenter removeObserver:observer];
            BoxShowDlerrAlert(error);
        }];
        return;
    }
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    window.frame = scene.coordinateSpace.bounds;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Failed to load tweaks"
                                                                     message:error
                                                              preferredStyle:UIAlertControllerStyleAlert];
    void (^dismissWindow)(void) = ^{
        window.hidden = YES;
        window.windowScene = nil;
        objc_setAssociatedObject(alert, &BoxDlerrAlertWindowKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    };
    UIAlertAction *okAction = [UIAlertAction actionWithTitle:@"OK"
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(UIAlertAction *action) {
        dismissWindow();
    }];
    [alert addAction:okAction];
    UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:@"Copy"
                                                           style:UIAlertActionStyleCancel
                                                         handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = error;
        dismissWindow();
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = 1000;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, &BoxDlerrAlertWindowKey, window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

__attribute__((constructor))
static void BoxTweakLoaderConstructor(void) {
    const char *tweakFolderC = getenv("BOX_GLOBAL_TWEAKS_FOLDER");
    if (!tweakFolderC) {
        // Compatibility: a bootstrap that still exports the upstream name.
        tweakFolderC = getenv("LC_GLOBAL_TWEAKS_FOLDER");
    }
    NSString *globalTweakFolder = tweakFolderC ? @(tweakFolderC) : nil;
    unsetenv("BOX_GLOBAL_TWEAKS_FOLDER");
    unsetenv("LC_GLOBAL_TWEAKS_FOLDER");

    if (!BoxGuestAppId() || globalTweakFolder.length == 0) {
        return;
    }

    if (BoxGuestAppInfoBool(@"dontInjectTweakLoader")) {
        // don't load any tweak since tweakloader is loaded after all initializers
        NSLog(@"Skip loading tweaks");
        return;
    }

    NSMutableArray *errors = [NSMutableArray new];

    NSArray<NSURL *> *globalTweaks = [NSFileManager.defaultManager
        contentsOfDirectoryAtURL:[NSURL fileURLWithPath:globalTweakFolder]
      includingPropertiesForKeys:@[]
                         options:0
                           error:nil];
    NSString *tweakFolderName = BoxGuestAppInfo()[@"BoxTweakFolder"]
        ?: BoxGuestAppInfo()[@"LCTweakFolder"];
    if (![tweakFolderName isKindOfClass:NSString.class]) {
        tweakFolderName = nil;
    }

    // Count actual loadable tweaks: the folder may contain only
    // TweakLoader.dylib itself, or a single real tweak without it
    // (dontInject path), so a raw count <= 1 guess skipped real tweaks.
    NSUInteger loadableCount = 0;
    for (NSURL *fileURL in globalTweaks) {
        NSString *name = fileURL.lastPathComponent;
        if ([name isEqualToString:@"TweakLoader.dylib"] ||
            [name hasSuffix:@".disabled"]) {
            continue;
        }
        if ([name hasSuffix:@".dylib"] || [name hasSuffix:@".framework"]) {
            loadableCount++;
        }
    }
    if (loadableCount == 0 && tweakFolderName.length == 0) {
        // nothing to load
        return;
    }

    // Load CydiaSubstrate if present. Optional in Seal: a missing or
    // unloadable substrate must not block the remaining tweaks and must
    // not surface an alert (tweaks that need MSHook* will fail on their
    // own and report through the normal per-tweak error path).
    NSString *hostBundlePath = BoxHostBundlePath();
    if (hostBundlePath.length > 0) {
        NSString *substratePath = [hostBundlePath
            stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework/CydiaSubstrate"];
        if ([NSFileManager.defaultManager fileExistsAtPath:substratePath]) {
            if (!dlopen(substratePath.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL)) {
                NSLog(@"[Box] CydiaSubstrate present but failed to load: %s", dlerror());
            }
        } else {
            NSLog(@"[Box] CydiaSubstrate not bundled, continuing without it");
        }
    }

    // Load global tweaks
    NSLog(@"Loading tweaks from the global folder");

    for (NSURL *fileURL in globalTweaks) {
        NSString *name = fileURL.lastPathComponent;
        if ([name isEqualToString:@"TweakLoader.dylib"]) {
            // skip loading myself
            continue;
        }
        if ([name hasSuffix:@".disabled"]) {
            NSLog(@"Skipping disabled global tweak %@", name);
            if (getenv("BOX_DIAGNOSTICS")) {
                BoxTweakLog([NSString stringWithFormat:@"plugin skipped disabled name=%@", name]);
            }
            continue;
        }
        NSString *error = BoxLoadTweakAtURL(fileURL);
        if (error) {
            [errors addObject:error];
        }
    }

    // Load selected tweak folder, recursively
    if (tweakFolderName.length > 0) {
        NSLog(@"Loading tweaks from the selected folder");
        NSString *tweakFolder = [globalTweakFolder stringByAppendingPathComponent:tweakFolderName];
        BoxLoadTweaksRecursively([NSURL fileURLWithPath:tweakFolder], errors);
    }

    if (errors.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *error = [errors componentsJoinedByString:@"\n"];
            BoxShowDlerrAlert(error);
        });
    }
}
