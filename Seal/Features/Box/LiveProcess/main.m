// Box LiveProcess extension entry. Adapted from LiveContainer upstream
// LiveProcess/main.m (AGPL-3.0): the extension process runs the guest via
// the same Box runtime bootstrap as classic mode, so the Seal host process
// stays alive and the guest scene is hosted inside Seal's UI.
#import <dlfcn.h>
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#import "../Runtime/Tweaks/Tweaks.h"
#import "../Runtime/BoxRuntimeBootstrap.h"

@interface BoxLiveProcessHandler : NSObject<NSExtensionRequestHandling>
@end
@implementation BoxLiveProcessHandler
static NSExtensionContext *extensionContext;
static NSDictionary *retrievedAppInfo;
static BOOL retrievedAppInfoReady;
+ (NSExtensionContext *)extensionContext {
    return extensionContext;
}
+ (NSDictionary *)retrievedAppInfo {
    return retrievedAppInfo;
}
+ (BOOL)retrievedAppInfoReady {
    return retrievedAppInfoReady;
}
- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    extensionContext = context;
    id userInfo = [(NSExtensionItem *)context.inputItems.firstObject userInfo];
    retrievedAppInfo = [userInfo isKindOfClass:NSDictionary.class] ? userInfo : nil;
    retrievedAppInfoReady = YES;
    // Return control to BoxLiveProcessMain
    CFRunLoopStop(CFRunLoopGetMain());
}
@end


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

static void BoxLiveProcessLog(NSString *line) {
    // box.log lives under the Box root in the App Group container,
    // which this extension is entitled to; the host bookmark is a
    // second grant for the same tree.
    NSString *dir = BoxStorageRootPath();
    if (!dir) return;
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"box.log"];
    BoxAppendLogLine(path, [NSString stringWithFormat:@"%@ pid=%d %@\n",
                            NSDate.date, getpid(), line]);
}

static NSString *BoxStringValue(NSDictionary *info, NSString *key) {
    id value = info[key];
    return [value isKindOfClass:NSString.class] && [value length] > 0 ? value : nil;
}

int BoxLiveProcessMain(int argc, char *argv[]) {
    // Let NSExtensionContext initialize; it calls CFRunLoopStop when the
    // request arrives. Poll with a timeout instead of an unbounded
    // CFRunLoopRun: if the request landed before the run loop started,
    // the Stop was a no-op and an unbounded run would hang forever with
    // the host believing the guest started.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (!BoxLiveProcessHandler.retrievedAppInfoReady) {
        if ([deadline timeIntervalSinceNow] <= 0) {
            return 1;
        }
        CFRunLoopRunResult result =
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
        if (result == kCFRunLoopRunFinished) {
            // No sources yet; the XPC delivery may still add one.
            [NSThread sleepForTimeInterval:0.05];
        }
    }
    NSDictionary *appInfo = BoxLiveProcessHandler.retrievedAppInfo;
    if (!appInfo) {
        return 1;
    }
    NSString *hostHomePath = BoxStringValue(appInfo, @"box.hostHomePath");
    if (hostHomePath) {
        setenv("BOX_HOST_HOME", hostHomePath.fileSystemRepresentation, 1);
    }
    NSString *rootPath = BoxStringValue(appInfo, @"box.rootPath");
    if (rootPath) {
        setenv("BOX_ROOT_PATH", rootPath.fileSystemRepresentation, 1);
    }
    NSString *hostBundleID = BoxStringValue(appInfo, @"box.hostBundleID");
    if (hostBundleID) {
        setenv("BOX_HOST_BUNDLE_ID", hostBundleID.UTF8String, 1);
    }
    setenv("BOX_LIVEPROCESS", "1", 1);

    NSString *selectedAppID = BoxStringValue(appInfo, @"box.selectedAppID");
    NSString *selectedContainerID = BoxStringValue(appInfo, @"box.selectedContainerID");
    NSString *launchURL = BoxStringValue(appInfo, @"box.launchURL");
    if (!selectedAppID || !hostHomePath) {
        BoxLiveProcessLog([NSString stringWithFormat:
            @"extension start rejected: missing app/hostHome app=%@ container=%@",
            selectedAppID, selectedContainerID]);
        return 1;
    }
    // Identity for the per-container return notification.
    setenv("BOX_APP_ID", selectedAppID.UTF8String, 1);
    if (selectedContainerID) {
        setenv("BOX_CONTAINER_ID", selectedContainerID.UTF8String, 1);
    }
    // Sandbox access via three narrow security-scoped bookmarks
    // (guest bundle dir + this container's dir + box.log; upstream
    // LiveProcess shape), never the whole BoxV2 root — one guest must
    // not be granted every other guest. Access is held for the life of
    // the process. Guest/container access failure aborts the launch:
    // continuing without it makes the guest fail later in ways that
    // look like guest bugs, and the host falls back when this process
    // exits. The log bookmark is diagnostic only and never kills a
    // guest that could otherwise run.
    id bookmarksValue = appInfo[@"bookmarks"];
    NSDictionary *bookmarks =
        [bookmarksValue isKindOfClass:NSDictionary.class] ? bookmarksValue : nil;
    if (![bookmarks[@"guest"] isKindOfClass:NSData.class] ||
        ![bookmarks[@"container"] isKindOfClass:NSData.class]) {
        NSLog(@"[BoxLiveProcess] extension start rejected: guest/container bookmark missing");
        BoxLiveProcessLog(@"extension start rejected: guest/container bookmark missing");
        return 1;
    }
    for (NSString *name in @[@"guest", @"container", @"log"]) {
        id bookmark = bookmarks[name];
        if (![bookmark isKindOfClass:NSData.class]) continue;
        BOOL isStale = NO;
        NSError *error = nil;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0
                                        relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
        BOOL access = url && [url startAccessingSecurityScopedResource];
        // Stale alone is not fatal: the host mints fresh bookmarks on
        // every launch. Only a failed access aborts (below).
        NSLog(@"[BoxLiveProcess] bookmark %@ access=%d stale=%d error=%@",
              name, access, isStale, error);
        BoxLiveProcessLog([NSString stringWithFormat:@"bookmark %@ access=%d stale=%d error=%@",
                           name, access, isStale, error]);
        if (!access && ![name isEqualToString:@"log"]) {
            BoxLiveProcessLog([NSString stringWithFormat:
                @"extension start rejected: %@ bookmark access failed", name]);
            return 1;
        }
    }

    BoxLiveProcessLog([NSString stringWithFormat:@"extension start app=%@ container=%@",
                       selectedAppID, selectedContainerID]);

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    // Clear stale selection first so a missing optional key can never
    // resurrect a previous guest's container/launch URL.
    for (NSString *key in @[@"box.selectedAppID", @"box.selectedContainerID",
                            @"box.launchURL", @"boxGuestAppId"]) {
        [defaults removeObjectForKey:key];
    }
    [defaults setObject:selectedAppID forKey:@"box.selectedAppID"];
    if (selectedContainerID) {
        [defaults setObject:selectedContainerID forKey:@"box.selectedContainerID"];
    }
    if (launchURL) {
        [defaults setObject:launchURL forKey:@"box.launchURL"];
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
