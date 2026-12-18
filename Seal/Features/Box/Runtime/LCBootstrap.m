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
#include <sys/file.h>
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

static void BoxReturnLog(NSString *line);
static NSUncaughtExceptionHandler *boxGuestExceptionHandler;
static BOOL boxCrashCaptureEnabled = YES;
static void BoxCrashCaptureHandler(NSException *exception) {
    BoxReturnLog([NSString stringWithFormat:
        @"guest crash captured name=%@ reason=%@ stack=%@",
        exception.name, exception.reason,
        [exception.callStackSymbols componentsJoinedByString:@" | "]]);
    if (boxGuestExceptionHandler) {
        boxGuestExceptionHandler(exception);
    }
}
static void BoxHookSetUncaughtExceptionHandler(NSUncaughtExceptionHandler *handler) {
    // Crash capture on: chain the guest handler behind the recorder.
    // Off: guest handler is ignored (previous behaviour).
    boxGuestExceptionHandler = boxCrashCaptureEnabled ? handler : nil;
    if (boxCrashCaptureEnabled) {
        NSSetUncaughtExceptionHandler(BoxCrashCaptureHandler);
    }
}

// Defined in Tweaks/NSUserDefaults.m; see the comment there.
extern _Thread_local bool boxHostPrefsBypass;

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
    bool previousBypass = boxHostPrefsBypass;
    boxHostPrefsBypass = true;
    @try {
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
    } @finally {
        // An exception here used to leave the bypass raised forever,
        // letting the guest write Seal's real preferences directly.
        boxHostPrefsBypass = previousBypass;
    }
    // The bypass write may have cached a host-domain CFPrefs source
    // with the real container path; drop it so guest accesses to the
    // host domain go through the redirect hook again.
    BoxPurgeCachedPrefsSourcesForDomain(hostBundleId);
}

// Remove defaults keys only when they still hold the values this
// process read/wrote: a selection or marker written by a newer launch
// intent must never be cleared by an older process finishing late.
static void BoxRemoveDefaultsIfUnchanged(NSUserDefaults *defaults,
                                         NSDictionary<NSString *, id> *captured) {
    for (NSString *key in captured) {
        id current = [defaults objectForKey:key];
        if (current == captured[key] || [current isEqual:captured[key]]) {
            [defaults removeObjectForKey:key];
        }
    }
}

static void BoxClearHostDefaultsIfMatching(NSDictionary<NSString *, id> *expected) {
    NSString *hostBundleId = boxHostBundleIdValue ?: boxHostBundle.bundleIdentifier;
    if (!hostBundleId) return;
    bool previousBypass = boxHostPrefsBypass;
    boxHostPrefsBypass = true;
    @try {
        for (NSString *key in expected) {
            CFPropertyListRef current = CFPreferencesCopyValue(
                (__bridge CFStringRef)key, (__bridge CFStringRef)hostBundleId,
                kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            BOOL matches = current &&
                [(__bridge id)current isEqual:expected[key]];
            if (current) CFRelease(current);
            if (matches) {
                CFPreferencesSetValue((__bridge CFStringRef)key, NULL,
                                      (__bridge CFStringRef)hostBundleId,
                                      kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            }
        }
        CFPreferencesSynchronize((__bridge CFStringRef)hostBundleId,
                                 kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    } @finally {
        boxHostPrefsBypass = previousBypass;
    }
    BoxPurgeCachedPrefsSourcesForDomain(hostBundleId);
}

// box.error carries its own attribution: which app failed and when.
// Without it the host could only guess by consumption timing, and a
// stale error from an earlier guest read as the current launch's
// failure. The human-readable prefix rides in the message itself so
// every existing consumer shows it; structured copies ride alongside
// for the host to log/clear.
static NSDictionary<NSString *, id> *BoxLaunchErrorValues(NSString *error, NSString *appID) {
    NSString *stamp = [[NSISO8601DateFormatter new] stringFromDate:NSDate.date];
    NSString *attributed = [NSString stringWithFormat:@"[%@ @ %@] %@",
        appID.length ? appID : @"unknown-app", stamp, error ?: @"unknown error"];
    return @{@"box.error": attributed,
             @"box.errorAppID": appID ?: @"",
             @"box.errorAt": stamp};
}

static BOOL BoxIsPlainPathComponent(NSString *value) {
    return [value isKindOfClass:NSString.class] && value.length > 0 &&
           ![value containsString:@"/"] &&
           ![value isEqualToString:@"."] &&
           ![value isEqualToString:@".."];
}

// LCAppInfo/LCContainerInfo plists are guest-writable; a value of the
// wrong type (array/dict) must read as the default, not crash on
// boolValue/unsignedIntValue.
static BOOL BoxPlistBool(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) {
        return [value boolValue];
    }
    return NO;
}

static uint32_t BoxPlistUnsigned(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) {
        return [value unsignedIntValue];
    }
    return 0;
}

static NSDictionary *BoxPlistDictionaryAtPath(NSString *path) {
    id value = [NSDictionary dictionaryWithContentsOfFile:path];
    return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

// Bounded, validated scan for CFBundleGetMainBundle's __mainBundle slot.
// The old unbounded walk ran off __TEXT (or wrote through a misidentified
// instruction) whenever the instruction shape changed, and asserted when
// it found nothing. Now: scan at most 256 instructions, validate the
// adrp/ldr shapes and register pairing, and only write when the slot
// currently holds the host main bundle's CFBundle.
static BOOL overwriteMainCFBundle(NSBundle *newBundle, id previousCFBundle) {
    if (!newBundle) return NO;
    uint32_t *start = (uint32_t *)CFBundleGetMainBundle;
    const int scanLimit = 256;
    void **mainBundleAddr = NULL;

    for (int i = 1; i < scanLimit && !mainBundleAddr; i++) {
        uint32_t *pc = start + i;
        uint32_t *adrp = pc - 1;
        if ((*adrp & 0x9F000000) != 0x90000000) {
            continue;
        }
        uint32_t *ldr = NULL;
#if !TARGET_OS_SIMULATOR
        if (@available(iOS 27.0, *)) {
            // iOS 27: adrp / tbz / ldr, __mainBundle right after tbz.
            if (((*pc) & 0x7F000000) == 0x36000000) {
                ldr = pc + 1;
            }
        } else
#endif
        {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr && addr >= (uint64_t)start &&
                addr < (uint64_t)(start + scanLimit) &&
                (addr & (sizeof(uint32_t) - 1)) == 0) {
                ldr = (uint32_t *)addr;
            }
        }
        if (!ldr || ((*ldr) & 0xFFC00000) != 0xF9400000) {
            continue;
        }
        if (((*ldr >> 5) & 0x1F) != (*adrp & 0x1F)) {
            continue;
        }
        uint64_t target = aarch64_emulate_adrp_ldr(*adrp, *ldr, (uint64_t)adrp);
        if (!target || (target & (sizeof(void *) - 1)) != 0) {
            continue;
        }
        if (!previousCFBundle || *(void **)target == (__bridge void *)previousCFBundle) {
            mainBundleAddr = (void **)target;
        }
    }
    if (!mainBundleAddr) {
        NSLog(@"[Box] __mainBundle slot not found; CFBundle main bundle not overwritten");
        return NO;
    }
    *mainBundleAddr = (__bridge void *)newBundle._cfBundle;
    return YES;
}

static BOOL overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4
    if (!newBundle) return NO;
    NSString *oldPath = NSBundle.mainBundle.executablePath;
    Method mainBundleMethod = class_getClassMethod(NSBundle.class, @selector(mainBundle));
    if (!mainBundleMethod) return NO;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(mainBundleMethod);
    if (!mainBundleImpl) return NO;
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
        if (NSBundle.mainBundle == newBundle) {
            break;
        }
    }

    BOOL overwritten = NSBundle.mainBundle == newBundle &&
        ![NSBundle.mainBundle.executablePath isEqualToString:oldPath];
    if (!overwritten) {
        NSLog(@"[Box] NSBundle.mainBundle overwrite failed");
    }
    return overwritten;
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
    if(!dyldApiInstancePtr || !newPath) return -1;
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    if(!dyldConfig) return -1;
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        NSLog(@"[Box] dyld mainExecutablePath slot not recognized");
        return -1;
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(DyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        if(!os_tpro_is_supported()) return -1;
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret == KERN_SUCCESS) {
        builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(DyldConfig), false, PROT_READ);
    } else {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

static BOOL overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    if (!newExecPath) return NO;
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize) = NULL;
    if (!performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath)) {
        NSLog(@"[Box] _NSGetExecutablePath hook failed; executable path not overwritten");
        return NO;
    }
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    if (orig__NSGetExecutablePath) {
        performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
    }
    return YES;
}

// Locate a loaded image by filesystem path. Dependencies may load
// before the guest main executable, so "image count before dlopen" is
// not the guest's index; match the actual path (realpath both sides).
static BOOL BoxFindLoadedImageIndex(NSString *path, uint32_t *outIndex) {
    if (!path.length || !outIndex) return NO;
    char resolvedTarget[PATH_MAX];
    const char *target = realpath(path.fileSystemRepresentation, resolvedTarget)
        ? resolvedTarget : path.fileSystemRepresentation;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *imageName = _dyld_get_image_name(i);
        if (!imageName) continue;
        if (strcmp(imageName, target) == 0) {
            *outIndex = i;
            return YES;
        }
        char resolvedImage[PATH_MAX];
        if (realpath(imageName, resolvedImage) &&
            strcmp(resolvedImage, target) == 0) {
            *outIndex = i;
            return YES;
        }
    }
    return NO;
}

static BOOL BoxTweakLoaderImageLoaded(void) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *imageName = _dyld_get_image_name(i);
        if (imageName && strstr(imageName, "/TweakLoader.dylib") != NULL) {
            return YES;
        }
    }
    return NO;
}

static void *getAppEntryPoint(void *handle) {
    const struct mach_header_64 *header = (const struct mach_header_64 *)getGuestAppHeader();
    if (!header || header->magic != MH_MAGIC_64) {
        NSLog(@"[Box] guest image header invalid");
        return NULL;
    }
    uint64_t textVMSize = 0;
    uint64_t entryoff = 0;
    BOOL foundEntry = NO;
    uint32_t off = 0;
    for (uint32_t i = 0; i < header->ncmds &&
         off + sizeof(struct load_command) <= header->sizeofcmds; i++) {
        const struct load_command *command =
            (const struct load_command *)((uintptr_t)(header + 1) + off);
        if (command->cmdsize < sizeof(struct load_command) ||
            off + command->cmdsize > header->sizeofcmds) {
            NSLog(@"[Box] guest load command %u malformed", i);
            return NULL;
        }
        if (command->cmd == LC_MAIN &&
            command->cmdsize >= sizeof(struct entry_point_command)) {
            const struct entry_point_command *ucmd =
                (const struct entry_point_command *)command;
            entryoff = ucmd->entryoff;
            foundEntry = YES;
        } else if (command->cmd == LC_SEGMENT_64 &&
                   command->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg =
                (const struct segment_command_64 *)command;
            if (strncmp(seg->segname, "__TEXT", sizeof(seg->segname)) == 0) {
                textVMSize = seg->vmsize;
            }
        }
        off += command->cmdsize;
    }
    if (!foundEntry || entryoff == 0 ||
        (textVMSize > 0 && entryoff >= textVMSize)) {
        NSLog(@"[Box] guest LC_MAIN entry offset invalid (%llu)", entryoff);
        return NULL;
    }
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

// Roll back the persistent side effects of a failed guest launch: the
// TweakLoader gate, the crash marker, the tmp symlink and the faked
// HOME. (Bundle overwrite and installed hooks cannot be undone; the
// process exits after a launch failure.)
static void BoxCleanupFailedGuestLaunch(NSString *containerHomePath) {
    // Only clear the gate/marker this launch wrote (matching values).
    if (boxGuestAppIdValue.length) {
        BoxClearHostDefaultsIfMatching(@{
            @"boxGuestAppId": boxGuestAppIdValue,
            @"box.guestRunning": boxGuestAppIdValue});
        if ([[NSUserDefaults.standardUserDefaults stringForKey:@"boxGuestAppId"]
                isEqualToString:boxGuestAppIdValue]) {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"boxGuestAppId"];
        }
    }
    [NSUserDefaults.standardUserDefaults synchronize];
    tweakLoaderLoaded = false;
    if (containerHomePath.length) {
        NSString *tmpPath = [containerHomePath stringByAppendingPathComponent:@"tmp"];
        NSString *target = [NSFileManager.defaultManager
            destinationOfSymbolicLinkAtPath:tmpPath error:nil];
        const char *tmpdir = getenv("TMPDIR");
        if (target && tmpdir && [target isEqualToString:@(tmpdir)]) {
            [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
        }
    }
    const char *hostHome = getenv("BOX_HOST_HOME");
    if (hostHome) {
        setenv("HOME", hostHome, 1);
        setenv("CFFIXED_USER_HOME", hostHome, 1);
    }
    unsetenv("BOX_GUEST_APP_ID");
}

static NSString *invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    if (!BoxIsPlainPathComponent(selectedApp)) {
        return [NSString stringWithFormat:@"Invalid Box app identifier: %@", selectedApp ?: @"(null)"];
    }
    if (selectedContainer && !BoxIsPlainPathComponent(selectedContainer)) {
        return [NSString stringWithFormat:@"Invalid Box container identifier: %@", selectedContainer];
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    // BoxV2 layout: Library/<appUUID>/{Guest/<bundleID>.app,Containers/<containerUUID>,Tweaks/}
    // Root is the App Group container (see BoxStorageRootPath): the
    // extension sandbox will not mmap guest code from host-private
    // Library/Application Support even with a security-scoped bookmark.
    NSString *boxRoot = BoxStorageRootPath();
    if (!boxRoot) {
        return @"Box storage root is not available.";
    }
    NSString *libraryPath = [boxRoot stringByAppendingPathComponent:@"Library"];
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
    boxGuestAppInfo = BoxPlistDictionaryAtPath(
        [bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]);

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
    if (![fm createDirectoryAtPath:tweakFolder withIntermediateDirectories:YES attributes:nil error:&error] &&
        ![fm fileExistsAtPath:tweakFolder]) {
        return [NSString stringWithFormat:@"Could not create tweaks folder: %@", error.localizedDescription];
    }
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
    if (![fm fileExistsAtPath:tweakLoaderTarget]) {
        return @"TweakLoader.dylib not found in host bundle.";
    }
    NSString *existingTarget = [fm destinationOfSymbolicLinkAtPath:tweakLoaderPath error:nil];
    if (![existingTarget isEqualToString:tweakLoaderTarget]) {
        if ([fm fileExistsAtPath:tweakLoaderPath] || existingTarget) {
            if (![fm removeItemAtPath:tweakLoaderPath error:&error]) {
                return [NSString stringWithFormat:@"Could not replace TweakLoader link: %@", error.localizedDescription];
            }
        }
        if (![fm createSymbolicLinkAtPath:tweakLoaderPath
                      withDestinationPath:tweakLoaderTarget error:&error]) {
            return [NSString stringWithFormat:@"Could not link TweakLoader: %@", error.localizedDescription];
        }
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;

    boxGuestAppIdValue = appBundle.bundleIdentifier;
    if (!boxGuestAppIdValue.length) {
        return @"Guest bundle identifier not found.";
    }

    // Overwrite @executable_path. dyld keeps this pointer for the
    // process lifetime, so it must own its storage.
    static char *appExecPathStorage;
    free(appExecPathStorage);
    appExecPathStorage = strdup(appBundle.executablePath.fileSystemRepresentation);
    const char *appExecPath = appExecPathStorage;
    if (!appExecPath) {
        return @"Guest executable path could not be copied.";
    }
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    // TweakLoader constructor gate (replaces upstream lcGuestAppId). The
    // host-domain write happens now, before the defaults hook; it is
    // repeated on the swapped standard defaults below, because by the time
    // TweakLoader's constructor runs (guest dlopen) standardUserDefaults
    // already belongs to the guest.
    [boxHostDefaults setObject:boxGuestAppIdValue forKey:@"boxGuestAppId"];
    [boxHostDefaults synchronize];
    setenv("BOX_GUEST_APP_ID", boxGuestAppIdValue.UTF8String, 1);

    const char *tmpdirEnv = getenv("TMPDIR");
    if (!tmpdirEnv) {
        BoxCleanupFailedGuestLaunch(newHomePath);
        return @"TMPDIR is not set.";
    }
    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    NSString *existingTmpTarget = [fm destinationOfSymbolicLinkAtPath:newTmpPath error:nil];
    if (![existingTmpTarget isEqualToString:@(tmpdirEnv)]) {
        if ([fm fileExistsAtPath:newTmpPath] || existingTmpTarget) {
            if (![fm removeItemAtPath:newTmpPath error:&error]) {
                BoxCleanupFailedGuestLaunch(newHomePath);
                return [NSString stringWithFormat:@"Could not replace container tmp: %@", error.localizedDescription];
            }
        }
        if (![fm createSymbolicLinkAtPath:newTmpPath
                      withDestinationPath:@(tmpdirEnv) error:&error]) {
            BoxCleanupFailedGuestLaunch(newHomePath);
            return [NSString stringWithFormat:@"Could not link container tmp: %@", error.localizedDescription];
        }
    }

    if (BoxPlistBool(boxGuestAppInfo, @"doSymlinkInbox")) {
        NSString *inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", tmpdirEnv, appBundle.bundleIdentifier];
        NSString *inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        BOOL inboxReady = YES;
        if ([fm fileExistsAtPath:inboxSymlinkPath] &&
            ![fm destinationOfSymbolicLinkAtPath:inboxSymlinkPath error:nil]) {
            NSString *fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if (fileType == NSFileTypeDirectory) {
                NSArray *contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for (NSString *content in contents) {
                    NSError *moveError = nil;
                    if (![fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content]
                                     toPath:[inboxPath stringByAppendingPathComponent:content] error:&moveError]) {
                        // Never delete the source when a move failed:
                        // that silently loses the guest's inbox files.
                        NSLog(@"[Box] inbox move failed for %@: %@", content, moveError);
                        inboxReady = NO;
                    }
                }
                if (inboxReady) {
                    [fm removeItemAtPath:inboxSymlinkPath error:&error];
                }
            }
        }
        if (inboxReady &&
            ![fm destinationOfSymbolicLinkAtPath:inboxSymlinkPath error:nil] &&
            ![fm createSymbolicLinkAtPath:inboxSymlinkPath
                      withDestinationPath:inboxPath error:&error]) {
            NSLog(@"[Box] inbox symlink failed: %@", error);
        }
    } else {
        NSString *inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", tmpdirEnv, appBundle.bundleIdentifier];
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
    boxGuestContainerInfo = BoxPlistDictionaryAtPath(containerInfoPath);

    // Overwrite NSBundle / CFBundle
    id previousCFBundle = NSBundle.mainBundle._cfBundle;
    if (!overwriteMainNSBundle(appBundle) ||
        !overwriteMainCFBundle(appBundle, previousCFBundle)) {
        BoxCleanupFailedGuestLaunch(newHomePath);
        return @"Could not overwrite the main bundle with the guest bundle.";
    }

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy;
    if (objcArgv.count == 0) {
        [objcArgv addObject:appBundle.executablePath];
    } else {
        objcArgv[0] = appBundle.executablePath;
    }
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    id executableName = appBundle.infoDictionary[@"CFBundleExecutable"];
    NSString *processName = [executableName isKindOfClass:NSString.class] && [executableName length]
        ? executableName : appBundle.executablePath.lastPathComponent;
    NSProcessInfo.processInfo.processName = processName;
    static char *prognameStorage;
    free(prognameStorage);
    prognameStorage = processName ? strdup(processName.UTF8String) : NULL;
    if (prognameStorage) {
        *_CFGetProgname() = prognameStorage;
    }
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if (swiftNSProcessInfo) {
        SEL selector = @selector(arguments);
        Method swiftArguments = class_getInstanceMethod(swiftNSProcessInfo, selector);
        IMP processInfoArguments = class_getMethodImplementation(NSProcessInfo.class, selector);
        if (swiftArguments && processInfoArguments) {
            method_setImplementation(swiftArguments, processInfoArguments);
        }
    }

    // Hook before running guest library initializers.
    NUDGuestHooksInit();
    // Repeat the TweakLoader gate on the guest-domain standard defaults
    // that its constructor will actually read (see above).
    [NSUserDefaults.standardUserDefaults setObject:boxGuestAppIdValue forKey:@"boxGuestAppId"];
    [NSUserDefaults.standardUserDefaults synchronize];
    SecTaskGuestHooksInit();
    SecItemGuestHooksInit();
    NSFMGuestHooksInit();
    initDead10ccFix();
    // Guest extensions (helperProcessesSupport/LivePlugIn) and the
    // LiveProcess NSURLSession hook are phase 2; not installed here.

    // Runtime settings (host-mirrored into LCContainerInfo):
    // diagnostics gates detailed guest box.log lines + plugin
    // injection detail; crash capture chains the guest exception
    // handler behind a box.log recorder instead of ignoring it.
    {
        id crashValue = boxGuestContainerInfo[@"boxCrashCapture"];
        boxCrashCaptureEnabled = [crashValue isKindOfClass:NSNumber.class]
            ? [crashValue boolValue] : YES;
        BOOL diagnostics = BoxPlistBool(boxGuestContainerInfo, @"boxDiagnostics");
        if (diagnostics) {
            setenv("BOX_DIAGNOSTICS", "1", 1);
            BoxReturnLog([NSString stringWithFormat:
                @"guest diagnostics on bundle=%@ crashCapture=%d liveprocess=%d",
                boxGuestAppIdValue, boxCrashCaptureEnabled,
                getenv("BOX_LIVEPROCESS") != NULL]);
        } else {
            unsetenv("BOX_DIAGNOSTICS");
        }
        if (boxCrashCaptureEnabled) {
            NSSetUncaughtExceptionHandler(BoxCrashCaptureHandler);
        }
    }
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler,
                           BoxHookSetUncaughtExceptionHandler, nil);

    DyldHooksInit(BoxPlistBool(boxGuestAppInfo, @"hideLiveContainer"), false,
                  BoxPlistUnsigned(boxGuestAppInfo, @"spoofSDKVersion"));

    if (BoxPlistBool(boxGuestContainerInfo, @"spoofIdentifierForVendor")) {
        NSString *idForVendorStr = boxGuestContainerInfo[@"spoofedIdentifierForVendor"];
        if ([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID *idForVendorUUID = [[NSUUID UUID] initWithUUIDString:idForVendorStr];
            if (idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }

    BOOL dontInjectTweakLoader = BoxPlistBool(boxGuestAppInfo, @"dontInjectTweakLoader");
    BOOL dontLoadTweakLoader = BoxPlistBool(boxGuestAppInfo, @"dontLoadTweakLoader");
    if (!dontInjectTweakLoader) {
        // Provisional: corrected against the real image list after
        // dlopen, so the hide-count never hides an unrelated image.
        tweakLoaderLoaded = true;
    }

    appMainImageIndex = _dyld_image_count();
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY | RTLD_GLOBAL | RTLD_FIRST);
    };
    BOOL is27up = false;
    if (@available(iOS 27, *)) { is27up = true; }
    if (is27up && BoxPlistBool(boxGuestAppInfo, @"segCountMismatch")) {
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
        BoxCleanupFailedGuestLaunch(newHomePath);
        return appError;
    }

    // The guest main executable is whichever image matches its path;
    // dependencies may have loaded first.
    uint32_t guestImageIndex = 0;
    if (!BoxFindLoadedImageIndex(appBundle.executablePath, &guestImageIndex)) {
        *path = oldPath;
        BoxCleanupFailedGuestLaunch(newHomePath);
        return @"Guest executable image not found after dlopen.";
    }
    appMainImageIndex = guestImageIndex;
    tweakLoaderLoaded = BoxTweakLoaderImageLoaded();
    // The ready marker is written below, just before jumping to the
    // guest main — after TweakLoader, bundle load and entry-point
    // checks — so "ready" means the guest is actually about to run,
    // not merely that dlopen succeeded.

    if (dontInjectTweakLoader && !dontLoadTweakLoader) {
        void *tweakHandle = dlopen(tweakLoaderTarget.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
        if (!tweakHandle) {
            const char *tweakError = dlerror();
            *path = oldPath;
            BoxCleanupFailedGuestLaunch(newHomePath);
            return [NSString stringWithFormat:@"TweakLoader failed to load: %s",
                    tweakError ?: "unknown error"];
        }
        tweakLoaderLoaded = BoxTweakLoaderImageLoaded();
        if (!tweakLoaderLoaded) {
            *path = oldPath;
            BoxCleanupFailedGuestLaunch(newHomePath);
            return @"TweakLoader did not load into the guest process.";
        }
    } else if (!dontInjectTweakLoader && !dontLoadTweakLoader && !tweakLoaderLoaded) {
        // Injected load command missing/broken: running without
        // TweakLoader means no return-to-host button and no guest
        // hooks, silently. Fail the launch instead.
        *path = oldPath;
        BoxCleanupFailedGuestLaunch(newHomePath);
        return @"TweakLoader was not loaded by the guest executable.";
    }

    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    if (![appBundle loadAndReturnError:&error]) {
        NSLog(@"[BoxBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        BoxCleanupFailedGuestLaunch(newHomePath);
        return error.localizedDescription ?: @"Guest bundle failed to load.";
    }
    NSLog(@"[BoxBootstrap] loaded bundle");

    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        *path = oldPath;
        BoxCleanupFailedGuestLaunch(newHomePath);
        return @"Could not find the main entry point";
    }

    if (!getenv("BOX_LIVEPROCESS")) {
        // Crash marker (classic mode): cleared on return-to-host and on
        // a clean main return. If it is still present at the next host
        // launch, the guest died without returning (crash/kill).
        BoxWriteHostDefaults(@{@"box.guestRunning": boxGuestAppIdValue}, @[]);
    }
    // Ready marker for the host: every startup check passed and the
    // guest main is about to run, so presenting the scene will not
    // black-screen. The host waits for this file before presenting
    // and falls back to classic mode when it never appears.
    if (getenv("BOX_ROOT_PATH") && selectedContainer.length) {
        NSString *flag = [NSString stringWithFormat:@"%s/guest-ready-%@.flag",
            getenv("BOX_ROOT_PATH"), selectedContainer.lowercaseString];
        BOOL wrote = [NSData.data writeToFile:flag atomically:YES];
        NSLog(@"[BoxBootstrap] guest ready flag wrote=%d", wrote);
    }
    NSLog(@"[BoxBootstrap] jumping to main %p", appMain);
    if (argc > 0 && argv) {
        argv[0] = (char *)appExecPath;
    }
    int ret = appMain(argc, argv, environ);
    if (boxGuestAppIdValue.length) {
        BoxClearHostDefaultsIfMatching(@{
            @"box.guestRunning": boxGuestAppIdValue,
            @"boxGuestAppId": boxGuestAppIdValue});
    }
    if (ret == 0) {
        // Clean exit is not an error; do not surface a fake box.error.
        return nil;
    }
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

static void exceptionHandler(NSException *exception) {
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    BoxWriteHostDefaults(BoxLaunchErrorValues(error, boxGuestAppIdValue), @[]);
    if (boxGuestAppIdValue.length) {
        BoxClearHostDefaultsIfMatching(@{
            @"box.guestRunning": boxGuestAppIdValue,
            @"boxGuestAppId": boxGuestAppIdValue});
    }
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

    // Pin the Box storage root before any guest hooks exist. After
    // NSFMGuestHooksInit, containerURLForSecurityApplicationGroupIdentifier:
    // is swizzled to a simulated directory inside the guest container for
    // every group, so a first BoxStorageRootPath() call from inside the
    // guest (return-to-host logging) resolved under the guest home and
    // its box.log lines never reached the host log. The LiveProcess entry
    // point presets BOX_ROOT_PATH from the host; classic mode resolves
    // and pins it here, while the real group container is still visible.
    if (!getenv("BOX_ROOT_PATH")) {
        NSString *boxRoot = BoxStorageRootPath();
        if (boxRoot.length) {
            setenv("BOX_ROOT_PATH", boxRoot.fileSystemRepresentation, 1);
        }
    }

    NSString *selectedApp = [boxHostDefaults stringForKey:@"box.selectedAppID"];
    BoxReturnLog([NSString stringWithFormat:@"bootstrap selected=%@ liveprocess=%d",
                  selectedApp, getenv("BOX_LIVEPROCESS") != NULL]);
    NSString *selectedContainer = [boxHostDefaults stringForKey:@"box.selectedContainerID"];
    NSString *launchUrl = [boxHostDefaults stringForKey:@"box.launchURL"];

    // In case some weird apps remove the tmp folder
    const char *tmpdirEnv = getenv("TMPDIR");
    if (tmpdirEnv) {
        [NSFileManager.defaultManager createDirectoryAtPath:@(tmpdirEnv)
                                withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if (!getenv("BOX_LIVEPROCESS")) {
        // A previous guest may have left the host Cookies directory
        // symlinked into its container.
        BoxRestoreHostCookiesDirectory();
    }

    // selectedAppID=ui is the explicit return-to-host intent written by
    // the home button. It must never be reported as a guest crash: on
    // device (2026-12-17) every classic return landed on the Seal UI
    // with a spurious "上次客应用未正常返回" error because the
    // guestRunning marker was still visible to this process (the
    // TweakLoader fallback return path never cleared it, and a marker
    // removal racing the relaunch is indistinguishable here). The crash
    // report below therefore only fires on a cold start with no
    // selection at all.
    BOOL returnToHostSelection = [selectedApp isEqualToString:@"ui"];
    if (returnToHostSelection) {
        selectedApp = nil;
    }

    if (!selectedApp) {
        // Crash marker still present: the previous guest died without
        // returning to Seal (signal crash, jetsam, swipe-kill). Surface
        // it instead of silently landing on the Seal UI. A box.error
        // already recorded (e.g. by the exception handler) wins.
        NSString *crashedGuest = [boxHostDefaults stringForKey:@"box.guestRunning"];
        if (returnToHostSelection) {
            BoxReturnLog([NSString stringWithFormat:
                @"return-to-host selection consumed guestRunning=%@ error=%@",
                crashedGuest,
                [boxHostDefaults stringForKey:@"box.error"] ? @"present" : @"none"]);
            // A stale crash error from before the return must not greet
            // the user as this return's failure either. Clear only the
            // values read here, not a newer error written since.
            NSMutableDictionary *capturedError = [NSMutableDictionary dictionary];
            for (NSString *key in @[@"box.error", @"box.errorAppID", @"box.errorAt"]) {
                id value = [boxHostDefaults objectForKey:key];
                if (value) capturedError[key] = value;
            }
            BoxRemoveDefaultsIfUnchanged(boxHostDefaults, capturedError);
        } else if (crashedGuest.length && !getenv("BOX_LIVEPROCESS") &&
            ![boxHostDefaults stringForKey:@"box.error"]) {
            NSDictionary *values = BoxLaunchErrorValues(
                [NSString stringWithFormat:@"上次客应用（%@）未正常返回，可能已崩溃或被系统终止。", crashedGuest],
                crashedGuest);
            for (NSString *key in values) {
                [boxHostDefaults setObject:values[key] forKey:key];
            }
        }
        // Host UI path: never leave a stale TweakLoader gate behind,
        // but only clear the values this process consumed — a newer
        // selection written since must survive.
        NSMutableDictionary *captured = [NSMutableDictionary dictionary];
        if (returnToHostSelection) captured[@"box.selectedAppID"] = @"ui";
        if (selectedContainer) captured[@"box.selectedContainerID"] = selectedContainer;
        if (launchUrl) captured[@"box.launchURL"] = launchUrl;
        id gate = [boxHostDefaults objectForKey:@"boxGuestAppId"];
        if (gate) captured[@"boxGuestAppId"] = gate;
        if (crashedGuest) captured[@"box.guestRunning"] = crashedGuest;
        BoxRemoveDefaultsIfUnchanged(boxHostDefaults, captured);
        [boxHostDefaults synchronize];
        return BOX_BOOTSTRAP_RUN_HOST;
    }

    // Clear the selection before entering the guest so a crash cannot
    // loop — only the values consumed here.
    NSMutableDictionary *capturedSelection = [NSMutableDictionary dictionary];
    capturedSelection[@"box.selectedAppID"] = selectedApp;
    if (selectedContainer) capturedSelection[@"box.selectedContainerID"] = selectedContainer;
    if (launchUrl) capturedSelection[@"box.launchURL"] = launchUrl;
    BoxRemoveDefaultsIfUnchanged(boxHostDefaults, capturedSelection);
    [boxHostDefaults synchronize];
    boxLaunchURLValue = launchUrl;

    NSSetUncaughtExceptionHandler(&exceptionHandler);
    NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
    BoxReturnLog([NSString stringWithFormat:@"invokeAppMain returned error=%@", appError]);
    if (appError) {
        BoxWriteHostDefaults(BoxLaunchErrorValues(appError, selectedApp), @[]);
        if (boxGuestAppIdValue.length) {
            BoxClearHostDefaultsIfMatching(@{
                @"boxGuestAppId": boxGuestAppIdValue,
                @"box.guestRunning": boxGuestAppIdValue});
        }
        // Potentially unrecoverable state; exit now. The next launch shows
        // the Seal UI, which consumes box.error.
        return 1;
    }
    // Guest main returned 0: clean exit, no box.error.
    return 0;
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
        NSMutableDictionary *captured = [NSMutableDictionary dictionary];
        for (NSString *key in @[@"box.error", @"box.errorAppID", @"box.errorAt"]) {
            id value = [defaults objectForKey:key];
            if (value) captured[key] = value;
        }
        BoxRemoveDefaultsIfUnchanged(defaults, captured);
        [defaults synchronize];
    }
    return error;
}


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

static void BoxReturnLog(NSString *line) {
    NSString *dir = BoxStorageRootPath();
    if (!dir) return;
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"box.log"];
    BoxAppendLogLine(path, [NSString stringWithFormat:@"%@ pid=%d %@\n",
                            NSDate.date, getpid(), line]);
}

__attribute__((used, visibility("default")))
void BoxReturnToHost(void) {
    BoxReturnLog([NSString stringWithFormat:
        @"return tapped hostId=%@ liveprocess=%d rootPinned=%d",
        boxHostBundleIdValue, getenv("BOX_LIVEPROCESS") != NULL,
        getenv("BOX_ROOT_PATH") != NULL]);
    if (getenv("BOX_LIVEPROCESS")) {
        // Multitask: the Seal host process is alive hosting this guest's
        // scene. Just ask it to hide the scene; neither process exits.
        // Darwin notifications carry no userInfo, so the container
        // identity rides in the name; the host only observes the
        // per-container name (BOX_CONTAINER_ID is set by the LiveProcess
        // entry point), never the bare generic name.
        const char *containerID = getenv("BOX_CONTAINER_ID");
        NSString *name = containerID && containerID[0]
            ? [NSString stringWithFormat:@"com.mjorb.seal.box.returnToHost.%s", containerID]
            : @"com.mjorb.seal.box.returnToHost";
        // Flag file first: Darwin posts from the extension sandbox did
        // not reach the host on device (1.1.12); the host polls this
        // flag while a guest is visible.
        NSString *root = BoxStorageRootPath();
        if (root.length && containerID && containerID[0]) {
            NSString *flag = [root stringByAppendingPathComponent:
                [NSString stringWithFormat:@"return-request-%s.flag",
                    [[NSString stringWithUTF8String:containerID]
                        .lowercaseString UTF8String]]];
            BOOL wrote = [@"1" writeToFile:flag atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
            BoxReturnLog([NSString stringWithFormat:
                @"return flag write ok=%d", wrote]);
        }
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)name.lowercaseString, NULL, NULL, true);
        BoxReturnLog([NSString stringWithFormat:
            @"liveprocess return notification posted container=%s",
            containerID ?: "(missing)"]);
        return;
    }
    if (!boxHostBundle) {
        boxHostBundle = NSBundle.mainBundle;
    }
    // boxHostBundle was captured before the main-bundle overwrite, so it
    // still names Seal; BoxWriteHostDefaults targets its real domain even
    // though the guest hooks are installed.
    BoxRestoreHostCookiesDirectory();
    BoxWriteHostDefaults(@{@"box.selectedAppID": @"ui"},
                         @[@"box.selectedContainerID", @"box.launchURL",
                           @"boxGuestAppId", @"box.guestRunning"]);
    BoxReturnLog(@"ui selection written guestRunning cleared, relaunching");
    [BoxSharedUtils relaunchSelfWithClassicMode:0];
}
