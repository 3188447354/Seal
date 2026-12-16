// Box LiveProcess extension entry. Adapted from LiveContainer upstream
// LiveProcess/main.m (AGPL-3.0): the extension process runs the guest via
// the same Box runtime bootstrap as classic mode, so the Seal host process
// stays alive and the guest scene is hosted inside Seal's UI.
#import <dlfcn.h>
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#import "../Runtime/Tweaks/Tweaks.h"
#import "../Runtime/BoxRuntimeBootstrap.h"

@interface BoxLiveProcessHandler : NSObject<NSExtensionRequestHandling>
@end
@implementation BoxLiveProcessHandler
static NSExtensionContext *extensionContext;
static NSDictionary *retrievedAppInfo;
+ (NSExtensionContext *)extensionContext {
    return extensionContext;
}
+ (NSDictionary *)retrievedAppInfo {
    return retrievedAppInfo;
}
- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    extensionContext = context;
    retrievedAppInfo = [context.inputItems.firstObject userInfo];
    // Return control to BoxLiveProcessMain
    CFRunLoopStop(CFRunLoopGetMain());
}
@end

static void BoxLiveProcessLog(NSString *line) {
    const char *hostHome = getenv("BOX_HOST_HOME");
    if (!hostHome) return;
    NSString *dir = [@(hostHome) stringByAppendingPathComponent:@"Library/Application Support/Seal/BoxV2"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"box.log"];
    NSString *entry = [NSString stringWithFormat:@"%@ pid=%d %@\n", NSDate.date, getpid(), line];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [entry writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [handle seekToEndOfFile];
    [handle writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
    [handle synchronizeFile];
    [handle closeFile];
}

int BoxLiveProcessMain(int argc, char *argv[]) {
    // Let NSExtensionContext initialize, once it's done it will call CFRunLoopStop
    CFRunLoopRun();
    NSDictionary *appInfo = BoxLiveProcessHandler.retrievedAppInfo;
    if (!appInfo) {
        return 1;
    }
    NSString *hostHomePath = appInfo[@"box.hostHomePath"];
    if (hostHomePath.length) {
        setenv("BOX_HOST_HOME", hostHomePath.fileSystemRepresentation, 1);
    }
    NSString *hostBundleID = appInfo[@"box.hostBundleID"];
    if (hostBundleID.length) {
        setenv("BOX_HOST_BUNDLE_ID", hostBundleID.UTF8String, 1);
    }
    setenv("BOX_LIVEPROCESS", "1", 1);
    BoxLiveProcessLog([NSString stringWithFormat:@"extension start app=%@ container=%@",
                       appInfo[@"box.selectedAppID"], appInfo[@"box.selectedContainerID"]]);

    // Sandbox access to the host BoxV2 library via security-scoped bookmarks
    // (upstream LiveProcess does the same for its container directories).
    for (NSData *bookmark in appInfo[@"bookmarks"] ?: @[]) {
        BOOL isStale = NO;
        NSError *error = nil;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0
                                        relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
        BOOL access = url && [url startAccessingSecurityScopedResource];
        BoxLiveProcessLog([NSString stringWithFormat:@"bookmark %@ access=%d stale=%d error=%@",
                           url.path, access, isStale, error]);
    }

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:appInfo[@"box.selectedAppID"] forKey:@"box.selectedAppID"];
    if (appInfo[@"box.selectedContainerID"]) {
        [defaults setObject:appInfo[@"box.selectedContainerID"] forKey:@"box.selectedContainerID"];
    }
    if (appInfo[@"box.launchURL"]) {
        [defaults setObject:appInfo[@"box.launchURL"] forKey:@"box.launchURL"];
    }
    [defaults synchronize];

    int result = BoxBootstrapMain(argc, argv);
    BoxLiveProcessLog([NSString stringWithFormat:@"bootstrap returned %d", result]);
    return result == BOX_BOOTSTRAP_RUN_HOST ? 1 : result;
}

// Fake UIApplicationMain called from _xpc_objc_uimain (xpc_main), upstream style.
__attribute__((visibility("default")))
int UIApplicationMain(int argc, char *argv[], NSString *principalClassName, NSString *delegateClassName) {
    return BoxLiveProcessMain(argc, argv);
}

// NSExtensionMain will load UIKit and call UIApplicationMain; redirect it.
static void *(*orig_dlopen)(void *dyldApiInstancePtr, const char *path, int mode);
static void *hook_dlopen(void *dyldApiInstancePtr, const char *path, int mode) {
    const char *UIKitFrameworkPath = "/System/Library/Frameworks/UIKit.framework/UIKit";
    if (path && !strncmp(path, UIKitFrameworkPath, strlen(UIKitFrameworkPath))) {
        performHookDyldApi("dlopen", 2, (void **)&orig_dlopen, orig_dlopen);
        return RTLD_MAIN_ONLY;
    }
    __attribute__((musttail)) return orig_dlopen(dyldApiInstancePtr, path, mode);
}

int NSExtensionMain(int argc, char *argv[], char *envp[], char *apple[]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    method_setImplementation(class_getInstanceMethod(NSClassFromString(@"NSXPCDecoder"),
        @selector(_validateAllowedClass:forKey:allowingInvocations:)), (IMP)hook_do_nothing);
#pragma clang diagnostic pop
    performHookDyldApi("dlopen", 2, (void **)&orig_dlopen, hook_dlopen);
    int (*orig_NSExtensionMain)(int, char **) = dlsym(RTLD_NEXT, "NSExtensionMain");
    return orig_NSExtensionMain(argc, argv);
}
