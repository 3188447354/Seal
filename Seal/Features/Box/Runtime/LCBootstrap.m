// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
// Removed vs upstream: SideStore builtin, shared (AppGroup) guests,
// bookmark containers, 32-bit translation layer, JIT/dyld-bypass path,
// LaunchAppExtension tasks, LiveProcess/guest-extension entry, container
// lock, host UI framework loading (main.m decides via BOX_BOOTSTRAP_RUN_HOST).
#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "BoxUtils.h"
#import "BoxRuntimeBootstrap.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>

#include <dlfcn.h>
#include <execinfo.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/mman.h>
#include <stdlib.h>
#include <unistd.h>
#include "litehook.h"
#import "Tweaks/Tweaks.h"
#include <mach-o/ldsyms.h>
#include <libkern/OSByteOrder.h>

extern char **environ;
static int (*appMain)(int, char **, char **);
NSUserDefaults *boxHostDefaults;
NSBundle *boxHostBundle;
// Captured as plain strings before the main bundle is overwritten with the
// guest's: afterwards NSBundle.mainBundle (and the boxHostBundle object,
// which is the same singleton) reports the guest bundle identifier, so
// reading it at return-to-host time targets the wrong preferences domain
// and relaunches a bundle ID that is not installed.
NSString *boxHostBundleIdValue;
NSString *boxHostBundlePathValue;
NSDictionary *boxGuestAppInfo;
NSDictionary *boxGuestContainerInfo;
NSString *boxGuestAppIdValue;
NSString *boxLaunchURLValue;

// Defined in Tweaks/NSUserDefaults.m; see the comment there.
extern bool boxHostPrefsBypass;

@implementation NSUserDefaults (LiveContainer)
+ (instancetype)boxHostDefaults {
    return boxHostDefaults;
}
+ (NSBundle *)boxHostBundle {
    return boxHostBundle;
}
+ (NSDictionary *)boxGuestAppInfo {
    return boxGuestAppInfo;
}
+ (NSDictionary *)boxGuestContainerInfo {
    return boxGuestContainerInfo;
}
+ (NSString *)boxGuestAppIdValue {
    return boxGuestAppIdValue;
}
+ (NSString *)boxLaunchURLValue {
    return boxLaunchURLValue;
}
@end

// Write/remove keys in Seal's real preferences domain. Before the guest
// hooks are installed this is just the host defaults; afterwards the
// CFPrefs hook would redirect the host domain into the guest container, so
// go through CFPreferences with the bypass flag raised (the hook lets the
// host domain through only while the flag is set).
static void BoxWriteHostDefaults(NSDictionary<NSString *, id> *setValues, NSArray<NSString *> *removeKeys) {
    NSString *hostBundleId = boxHostBundleIdValue ?: boxHostBundle.bundleIdentifier;
    if (!hostBundleId) {
        return;
    }
    boxHostPrefsBypass = true;
    for (NSString *key in setValues) {
        CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)setValues[key],
                              (__bridge CFStringRef)hostBundleId,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    }
    for (NSString *key in removeKeys) {
        CFPreferencesSetValue((__bridge CFStringRef)key, NULL,
                              (__bridge CFStringRef)hostBundleId,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    }
    CFPreferencesSynchronize((__bridge CFStringRef)hostBundleId,
                             kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    boxHostPrefsBypass = false;
}

static BOOL BoxIsPlainPathComponent(NSString *value) {
    return value.length > 0 &&
           ![value containsString:@"/"] &&
           ![value isEqualToString:@"."] &&
           ![value isEqualToString:@".."];
}

void overwriteMainCFBundle(void) {
    // Overwrite CFBundleGetMainBundle
    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = 0;
    
#if !TARGET_OS_SIMULATOR
    if(@available(iOS 27.0, *)) {
        // at least in iOS 27.0 db1, the logic is inversed and the __mainBundle is right after the first tbz instruction
        while (true) {
            bool isTbz = ((*pc) & 0x7F000000) == 0x36000000;
            if (isTbz) {
                // adrp <- pc-1
                // tbz <- pc
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)(pc+1), (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
    } else {
#endif
        while (true) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                // adrp <- pc-1
                // tbnz <- pc
                // ...
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)addr, (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
#if !TARGET_OS_SIMULATOR
    }
#endif
    assert(mainBundleAddr != NULL);
    *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    for (int i = 0; i < 20; i++) {
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        // In iOS 17, adrp+add gives _MergedGlobals+4, so it uses ldur instruction instead of ldr
        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[2];                  // 0x00, 0x08
    char *mainExecutablePath_old;      // 0x10
    void *gap_0x18;                    // 0x18
    char *mainExecutablePath_18_4;     // 0x20
    size_t mainExecutablePathLen_27_0; // 0x28
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        assert(mainExecutablePathPtr != 0);
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(dyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize);
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint32_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}

// The guest must already be prepared (MH_EXECUTE converted to MH_DYLIB and
// re-signed with the host certificate) by the host-side signing path.
// Phase 1 has no JIT fallback: an unconverted executable is an explicit
// launch error, never a dyld validation bypass.
static BOOL BoxGuestExecutableIsConverted(NSString *executablePath) {
    int fd = open(executablePath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) {
        return NO;
    }
    uint32_t magic = 0;
    BOOL converted = NO;
    if (pread(fd, &magic, sizeof(magic), 0) == sizeof(magic)) {
        if (magic == MH_MAGIC_64) {
            struct mach_header_64 header;
            if (pread(fd, &header, sizeof(header), 0) == sizeof(header)) {
                converted = header.filetype == MH_DYLIB;
            }
        } else if (magic == FAT_CIGAM) {
            struct fat_header fat;
            if (pread(fd, &fat, sizeof(fat), 0) == sizeof(fat)) {
                uint32_t count = OSSwapInt32(fat.nfat_arch);
                for (uint32_t i = 0; i < count; i++) {
                    struct fat_arch arch;
                    off_t archOffset = sizeof(fat) + i * sizeof(arch);
                    if (pread(fd, &arch, sizeof(arch), archOffset) != sizeof(arch)) {
                        break;
                    }
                    if (OSSwapInt32(arch.cputype) != CPU_TYPE_ARM64) {
                        continue;
                    }
                    struct mach_header_64 header;
                    if (pread(fd, &header, sizeof(header), OSSwapInt32(arch.offset)) == sizeof(header)) {
                        converted = header.filetype == MH_DYLIB;
                    }
                    break;
                }
            }
        }
    }
    close(fd);
    return converted;
}

static NSString *invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    if (!BoxIsPlainPathComponent(selectedApp)) {
        return [NSString stringWithFormat:@"Invalid Box app identifier: %@", selectedApp ?: @"(null)"];
    }
    if (selectedContainer && !BoxIsPlainPathComponent(selectedContainer)) {
        return [NSString stringWithFormat:@"Invalid Box container identifier: %@", selectedContainer];
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    const char *hostHome = getenv("BOX_HOST_HOME");
    if (!hostHome) {
        return @"Box host home is not set.";
    }
    // BoxV2 layout: Library/<appUUID>/{Guest/<bundleID>.app,Containers/<containerUUID>,Tweaks/}
    NSString *libraryPath = [@(hostHome) stringByAppendingPathComponent:@"Library/Application Support/Seal/BoxV2/Library"];
    NSString *appPath = [libraryPath stringByAppendingPathComponent:selectedApp];
    NSString *guestDirPath = [appPath stringByAppendingPathComponent:@"Guest"];

    NSArray<NSString *> *guestEntries = [fm contentsOfDirectoryAtPath:guestDirPath error:nil];
    NSMutableArray<NSString *> *guestApps = [NSMutableArray array];
    for (NSString *entry in guestEntries) {
        if ([entry.pathExtension isEqualToString:@"app"]) {
            [guestApps addObject:entry];
        }
    }
    if (guestApps.count != 1) {
        return [NSString stringWithFormat:@"Box guest bundle not found or ambiguous (%lu .app in %@). The app may not be prepared yet.",
                (unsigned long)guestApps.count, guestDirPath];
    }
    NSString *bundlePath = [guestDirPath stringByAppendingPathComponent:guestApps.firstObject];

    // Optional per-guest options, upstream LCAppInfo.plist shape. Absent in
    // phase 1 unless the preparation path writes it; defaults are all off.
    boxGuestAppInfo = [NSDictionary dictionaryWithContentsOfFile:
                       [bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]] ?: @{};

    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    if (!appBundle) {
        return @"App not found";
    }
    if (!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }
    if (!BoxGuestExecutableIsConverted(appBundle.executablePath)) {
        return @"Guest executable is not prepared (not converted/signed for Box). JIT mode is not supported.";
    }

    NSString *dataUUID = selectedContainer;
    NSString *containersPath = [appPath stringByAppendingPathComponent:@"Containers"];
    if (!dataUUID) {
        // URL launches may omit the container; only unambiguous when the
        // app has exactly one container directory.
        NSArray<NSString *> *containers = [fm contentsOfDirectoryAtPath:containersPath error:nil];
        NSMutableArray<NSString *> *containerDirs = [NSMutableArray array];
        for (NSString *entry in containers) {
            BOOL isDir = NO;
            if (![entry hasPrefix:@"."] &&
                [fm fileExistsAtPath:[containersPath stringByAppendingPathComponent:entry] isDirectory:&isDir] && isDir) {
                [containerDirs addObject:entry];
            }
        }
        if (containerDirs.count == 1) {
            dataUUID = containerDirs.firstObject;
        }
    }
    if (!dataUUID) {
        return @"Container not found!";
    }
    NSString *newHomePath = [containersPath stringByAppendingPathComponent:dataUUID];
    BOOL containerIsDir = NO;
    if (![fm fileExistsAtPath:newHomePath isDirectory:&containerIsDir] || !containerIsDir) {
        return [NSString stringWithFormat:@"Container not found: %@", dataUUID];
    }

    NSError *error = nil;

    // Setup tweak loader symlink: the guest's injected load command is
    // @loader_path/../../Tweaks/TweakLoader.dylib relative to
    // Guest/<bundleID>.app/<executable>, i.e. <appUUID>/Tweaks/.
    NSString *tweakFolder = [appPath stringByAppendingPathComponent:@"Tweaks"];
    [fm createDirectoryAtPath:tweakFolder withIntermediateDirectories:YES attributes:nil error:nil];
    setenv("BOX_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);
    setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);
    NSString *tweakLoaderPath = [tweakFolder stringByAppendingPathComponent:@"TweakLoader.dylib"];
    NSString *tweakLoaderTarget = [boxHostBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
    if (![fm fileExistsAtPath:tweakLoaderTarget]) {
        // LiveProcess extension lives in Seal.app/PlugIns/BoxLiveProcess.appex;
        // TweakLoader.dylib is embedded in the host app's Frameworks.
        NSString *hostAppPath = [[boxHostBundle.bundlePath
            stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        tweakLoaderTarget = [hostAppPath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
    }
    NSString *existingTarget = [fm destinationOfSymbolicLinkAtPath:tweakLoaderPath error:nil];
    if (![existingTarget isEqualToString:tweakLoaderTarget]) {
        remove(tweakLoaderPath.UTF8String);
        symlink(tweakLoaderTarget.UTF8String, tweakLoaderPath.UTF8String);
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;

    // Overwrite @executable_path
    const char *appExecPath = appBundle.executablePath.fileSystemRepresentation;
    *path = appExecPath;
    overwriteExecPath(appExecPath);

    boxGuestAppIdValue = appBundle.bundleIdentifier;
    if (!boxGuestAppIdValue.length) {
        return @"Guest bundle identifier not found.";
    }
    // TweakLoader constructor gate (replaces upstream lcGuestAppId). The
    // host-domain write happens now, before the defaults hook; it is
    // repeated on the swapped standard defaults below, because by the time
    // TweakLoader's constructor runs (guest dlopen) standardUserDefaults
    // already belongs to the guest.
    [boxHostDefaults setObject:boxGuestAppIdValue forKey:@"boxGuestAppId"];
    [boxHostDefaults synchronize];
    setenv("BOX_GUEST_APP_ID", boxGuestAppIdValue.UTF8String, 1);

    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    remove(newTmpPath.UTF8String);
    symlink(getenv("TMPDIR"), newTmpPath.UTF8String);

    if ([boxGuestAppInfo[@"doSymlinkInbox"] boolValue]) {
        NSString *inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), appBundle.bundleIdentifier];
        NSString *inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if ([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString *fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if (fileType == NSFileTypeDirectory) {
                NSArray *contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for (NSString *content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content]
                                toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else {
        NSString *inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), appBundle.bundleIdentifier];
        NSDictionary *targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if (targetAttribute && targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
            [fm removeItemAtPath:inboxSymlinkPath error:&error];
        }
    }

    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    // TMPDIR env is intentionally unchanged (upstream #1040/#1125).

    NSArray *dirList = @[@"Library/Caches", @"Library/Cookies", @"Documents", @"SystemData"];
    for (NSString *dir in dirList) {
        NSString *dirPath = [newHomePath stringByAppendingPathComponent:dir];
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }

    NSString *containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    boxGuestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath] ?: @{};

    // Overwrite NSBundle / CFBundle
    overwriteMainNSBundle(appBundle);
    overwriteMainCFBundle();

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy;
    objcArgv[0] = appBundle.executablePath;
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    NSProcessInfo.processInfo.processName = appBundle.infoDictionary[@"CFBundleExecutable"];
    *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if (swiftNSProcessInfo) {
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector),
                                 class_getMethodImplementation(NSProcessInfo.class, selector));
    }

    // Hook before running guest library initializers.
    NUDGuestHooksInit();
    // Repeat the TweakLoader gate on the guest-domain standard defaults
    // that its constructor will actually read (see above).
    [NSUserDefaults.standardUserDefaults setObject:boxGuestAppIdValue forKey:@"boxGuestAppId"];
    [NSUserDefaults.standardUserDefaults synchronize];
    SecItemGuestHooksInit();
    NSFMGuestHooksInit();
    initDead10ccFix();
    // Guest extensions (helperProcessesSupport/LivePlugIn) and the
    // LiveProcess NSURLSession hook are phase 2; not installed here.

    // Ignore setting handler from guest app
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler, hook_do_nothing, nil);

    DyldHooksInit([boxGuestAppInfo[@"hideLiveContainer"] boolValue], false,
                  [boxGuestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);

    if ([boxGuestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
        NSString *idForVendorStr = boxGuestContainerInfo[@"spoofedIdentifierForVendor"];
        if ([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID *idForVendorUUID = [[NSUUID UUID] initWithUUIDString:idForVendorStr];
            if (idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }

    if (![boxGuestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
    }

    appMainImageIndex = _dyld_image_count();
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY | RTLD_GLOBAL | RTLD_FIRST);
    };
    BOOL is27up = false;
    if (@available(iOS 27, *)) { is27up = true; }
    if (is27up && [boxGuestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_linkedit_checks(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        NSString *appError = dlerr ? @(dlerr) : @"dlopen: an unknown error occurred";
        NSLog(@"[BoxBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    if ([boxGuestAppInfo[@"dontInjectTweakLoader"] boolValue] &&
        ![boxGuestAppInfo[@"dontLoadTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
        dlopen(tweakLoaderTarget.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
    }

    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    if (![appBundle loadAndReturnError:&error]) {
        NSLog(@"[BoxBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return error.localizedDescription;
    }
    NSLog(@"[BoxBootstrap] loaded bundle");

    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        *path = oldPath;
        return @"Could not find the main entry point";
    }

    NSLog(@"[BoxBootstrap] jumping to main %p", appMain);
    argv[0] = (char *)appExecPath;
    int ret = appMain(argc, argv, environ);
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

static void exceptionHandler(NSException *exception) {
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    BoxWriteHostDefaults(@{@"box.error": error}, @[]);
}

static void BoxReturnLog(NSString *line);

int BoxBootstrapMain(int argc, char *argv[]) {
    boxHostBundle = NSBundle.mainBundle;
    // LiveProcess extension: host identity/home arrive via environment
    // (main bundle here is the extension, home is the extension sandbox).
    const char *presetHostBundleID = getenv("BOX_HOST_BUNDLE_ID");
    boxHostBundleIdValue = presetHostBundleID
        ? [@(presetHostBundleID) copy]
        : [boxHostBundle.bundleIdentifier copy];
    boxHostBundlePathValue = [boxHostBundle.bundlePath copy];
    boxHostDefaults = NSUserDefaults.standardUserDefaults;

    // Capture the real host home before any guest faking. Respect a preset
    // BOX_HOST_HOME from the LiveProcess entry point.
    if (!getenv("BOX_HOST_HOME")) {
        NSString *hostHome = NSHomeDirectory();
        setenv("BOX_HOST_HOME", hostHome.fileSystemRepresentation, 1);
    }

    NSString *selectedApp = [boxHostDefaults stringForKey:@"box.selectedAppID"];
    BoxReturnLog([NSString stringWithFormat:@"bootstrap selected=%@ liveprocess=%d",
                  selectedApp, getenv("BOX_LIVEPROCESS") != NULL]);
    NSString *selectedContainer = [boxHostDefaults stringForKey:@"box.selectedContainerID"];
    NSString *launchUrl = [boxHostDefaults stringForKey:@"box.launchURL"];

    // In case some weird apps remove the tmp folder
    [NSFileManager.defaultManager createDirectoryAtPath:@(getenv("TMPDIR"))
                            withIntermediateDirectories:YES attributes:nil error:nil];

    if ([selectedApp isEqualToString:@"ui"]) {
        selectedApp = nil;
    }

    if (!selectedApp) {
        // Host UI path: never leave a stale TweakLoader gate behind.
        [boxHostDefaults removeObjectForKey:@"box.selectedAppID"];
        [boxHostDefaults removeObjectForKey:@"box.selectedContainerID"];
        [boxHostDefaults removeObjectForKey:@"box.launchURL"];
        [boxHostDefaults removeObjectForKey:@"boxGuestAppId"];
        [boxHostDefaults synchronize];
        return BOX_BOOTSTRAP_RUN_HOST;
    }

    // Clear the selection before entering the guest so a crash cannot loop.
    [boxHostDefaults removeObjectForKey:@"box.selectedAppID"];
    [boxHostDefaults removeObjectForKey:@"box.selectedContainerID"];
    [boxHostDefaults removeObjectForKey:@"box.launchURL"];
    [boxHostDefaults synchronize];
    boxLaunchURLValue = launchUrl;

    NSSetUncaughtExceptionHandler(&exceptionHandler);
    NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
    BoxReturnLog([NSString stringWithFormat:@"invokeAppMain returned error=%@", appError]);
    if (appError) {
        BoxWriteHostDefaults(@{@"box.error": appError}, @[@"boxGuestAppId"]);
        // Potentially unrecoverable state; exit now. The next launch shows
        // the Seal UI, which consumes box.error.
        return 1;
    }
    return 1;
}

BOOL BoxLaunchGuestApp(NSString *appID, NSString *containerID, NSString *launchURL) {
    if (!boxHostBundle) {
        boxHostBundle = NSBundle.mainBundle;
    }
    if (!boxHostDefaults) {
        boxHostDefaults = NSUserDefaults.standardUserDefaults;
    }
    if (!appID.length) {
        return NO;
    }
    [boxHostDefaults setObject:appID forKey:@"box.selectedAppID"];
    if (containerID.length) {
        [boxHostDefaults setObject:containerID forKey:@"box.selectedContainerID"];
    } else {
        [boxHostDefaults removeObjectForKey:@"box.selectedContainerID"];
    }
    if (launchURL.length) {
        [boxHostDefaults setObject:launchURL forKey:@"box.launchURL"];
    } else {
        [boxHostDefaults removeObjectForKey:@"box.launchURL"];
    }
    [boxHostDefaults synchronize];
    // classicMode 0 matches upstream's default; the FrontBoard classic
    // option remains available in relaunchSelfWithClassicMode:.
    return [BoxSharedUtils relaunchSelfWithClassicMode:0];
}

NSString *BoxConsumeLaunchError(void) {
    NSUserDefaults *defaults = boxHostDefaults ?: NSUserDefaults.standardUserDefaults;
    NSString *error = [defaults stringForKey:@"box.error"];
    if (error) {
        [defaults removeObjectForKey:@"box.error"];
        [defaults synchronize];
    }
    return error;
}

static void BoxReturnLog(NSString *line) {
    const char *hostHome = getenv("BOX_HOST_HOME");
    if (!hostHome) return;
    NSString *dir = [@(hostHome) stringByAppendingPathComponent:@"Library/Application Support/Seal/BoxV2"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"box.log"];
    NSString *entry = [NSString stringWithFormat:@"%@ %@\n", NSDate.date, line];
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

__attribute__((used, visibility("default")))
void BoxReturnToHost(void) {
    BoxReturnLog([NSString stringWithFormat:@"return tapped hostId=%@", boxHostBundleIdValue]);
    if (getenv("BOX_LIVEPROCESS")) {
        // Multitask: the Seal host process is alive hosting this guest's
        // scene. Just ask it to hide the scene; neither process exits.
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.mjorb.seal.box.returnToHost"), NULL, NULL, true);
        BoxReturnLog(@"liveprocess return notification posted");
        return;
    }
    if (!boxHostBundle) {
        boxHostBundle = NSBundle.mainBundle;
    }
    // boxHostBundle was captured before the main-bundle overwrite, so it
    // still names Seal; BoxWriteHostDefaults targets its real domain even
    // though the guest hooks are installed.
    BoxWriteHostDefaults(@{@"box.selectedAppID": @"ui"},
                         @[@"box.selectedContainerID", @"box.launchURL", @"boxGuestAppId"]);
    BoxReturnLog(@"ui selection written, relaunching");
    [BoxSharedUtils relaunchSelfWithClassicMode:0];
}
