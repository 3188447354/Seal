// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
//
//  Dyld.m
//  LiveContainer
//
//  Created by s s on 2025/2/7.
//
#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#import "litehook.h"
#import "BoxDyldCacheFormat.h"
#import "LCMachOUtils.h"
#include "mach_excServer.h"
#import "BoxUtils.h"
@import Darwin;
@import Foundation;
@import MachO;

typedef uint32_t dyld_platform_t;

typedef struct {
    dyld_platform_t platform;
    uint32_t        version;
} dyld_build_version_t;

uint32_t lcImageIndex = 0;
uint32_t appMainImageIndex = 0;
void* appExecutableHandle = 0;
bool hookedDlopen = false;
bool tweakLoaderLoaded = false;
bool appExecutableFileTypeOverwritten = false;
const char* boxHostBundlePath = NULL;

void* (*orig_dlopen)(const char *path, int mode) = dlopen;
void* (*orig_dlsym)(void * __handle, const char * __symbol) = dlsym;
uint32_t (*orig_dyld_image_count)(void) = _dyld_image_count;
const struct mach_header* (*orig_dyld_get_image_header)(uint32_t image_index) = _dyld_get_image_header;
intptr_t (*orig_dyld_get_image_vmaddr_slide)(uint32_t image_index) = _dyld_get_image_vmaddr_slide;
const char* (*orig_dyld_get_image_name)(uint32_t image_index) = _dyld_get_image_name;
int (*orig_fcntl)(int fildes, int cmd, void *param) = 0;

uint32_t guestAppSdkVersion = 0;
uint32_t guestAppSdkVersionSet = 0;
bool (*orig_dyld_program_sdk_at_least)(void* dyldPtr, dyld_build_version_t version);
uint32_t (*orig_dyld_get_program_sdk_version)(void* dyldPtr);

mach_port_t excPort;
void *exception_handler(void *unused);

static void ensureBreakpointExceptionHandler(void) {
    if (excPort) return;

    mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &excPort);
    mach_port_insert_right(mach_task_self(), excPort, excPort, MACH_MSG_TYPE_MAKE_SEND);
    pthread_t thread;
    pthread_create(&thread, NULL, exception_handler, NULL);
}

static void overwriteAppExecutableFileType(void) {
    struct mach_header_64* appImageMachOHeader = (struct mach_header_64*) orig_dyld_get_image_header(appMainImageIndex);
    if(!appImageMachOHeader) {
        NSLog(@"[Box] guest image header not found, filetype not overwritten");
        return;
    }
    kern_return_t kret = builtin_vm_protect(mach_task_self(), (vm_address_t)appImageMachOHeader, sizeof(*appImageMachOHeader), false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if(kret != KERN_SUCCESS) {
        NSLog(@"[LC] failed to change appImageMachOHeader to rw");
    } else {
        NSLog(@"[LC] changed appImageMachOHeader to rw");
        appImageMachOHeader->filetype = MH_EXECUTE;
        builtin_vm_protect(mach_task_self(), (vm_address_t)appImageMachOHeader, sizeof(*appImageMachOHeader), false,  PROT_READ);
    }
}

static inline int translateImageIndex(int origin) {
    if(origin == lcImageIndex) {
        if(!appExecutableFileTypeOverwritten) {
            overwriteAppExecutableFileType();
            appExecutableFileTypeOverwritten = true;
        }
        
        return appMainImageIndex;
    }
    
    return origin;
}

void* hook_dlsym(void * __handle, const char * __symbol) {
    if(!__symbol) {
        return orig_dlsym(__handle, __symbol);
    }
    if(__handle == (void*)RTLD_MAIN_ONLY) {
        if(strcmp(__symbol, MH_EXECUTE_SYM) == 0) {
            if(!appExecutableFileTypeOverwritten) {
                overwriteAppExecutableFileType();
                appExecutableFileTypeOverwritten = true;
            }
            return (void*)orig_dyld_get_image_header(appMainImageIndex);
        }
        __handle = appExecutableHandle;
    }
    void* ans = orig_dlsym(__handle, __symbol);
    if(!ans) {
        return 0;
    }
    // RTLD_SELF / RTLD_NEXT / RTLD_DEFAULT used to return the real
    // function unchecked, bypassing every litehook hook (keychain,
    // defaults, dlopen). All handles now consult the rebind table.
    void* replacement = litehook_lookup_rebind(ans);
    return replacement ?: ans;
}

uint32_t hook_dyld_image_count(void) {
    uint32_t count = orig_dyld_image_count();
    uint32_t hidden = 1 + (uint32_t)tweakLoaderLoaded;
    if(count <= hidden) {
        return count ? 1 : 0;
    }
    return count - hidden;
}

const struct mach_header* hook_dyld_get_image_header(uint32_t image_index) {
    __attribute__((musttail)) return orig_dyld_get_image_header(translateImageIndex(image_index));
}

intptr_t hook_dyld_get_image_vmaddr_slide(uint32_t image_index) {
    __attribute__((musttail)) return orig_dyld_get_image_vmaddr_slide(translateImageIndex(image_index));
}

const char* hook_dyld_get_image_name(uint32_t image_index) {
    __attribute__((musttail)) return orig_dyld_get_image_name(translateImageIndex(image_index));
}

void hideLiveContainerImageCallback(const struct mach_header* header, intptr_t vmaddr_slide) {
    Dl_info info;
    if(!header || dladdr(header, &info) == 0 || !info.dli_fname) {
        return;
    }
    size_t hostPathLen = boxHostBundlePath ? strlen(boxHostBundlePath) : 0;
    bool isHostImage = hostPathLen > 0 &&
        strncmp(info.dli_fname, boxHostBundlePath, hostPathLen) == 0 &&
        (info.dli_fname[hostPathLen] == '/' || info.dli_fname[hostPathLen] == '\0');
    if(isHostImage || strstr(info.dli_fname, "/procursus/") != 0) {
        char fakePath[PATH_MAX];
        int fakeLen = snprintf(fakePath, sizeof(fakePath), "/usr/lib/%p.dylib", header);
        // The dyld path string is rewritten in place; never write past
        // the original storage.
        if(fakeLen < 0 || (size_t)fakeLen >= strlen(info.dli_fname)) {
            return;
        }
        vm_address_t pageStart = (vm_address_t)info.dli_fname & ~(vm_address_t)(PAGE_SIZE - 1);
        vm_size_t pageLen = ((vm_address_t)info.dli_fname + fakeLen + 1) - pageStart;
        kern_return_t ret = vm_protect(mach_task_self(), pageStart, pageLen, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
        if(ret != KERN_SUCCESS) {
            if(!os_tpro_is_supported()) {
                return;
            }
            os_thread_self_restrict_tpro_to_rw();
        }
        memcpy((char *)info.dli_fname, fakePath, (size_t)fakeLen + 1);
        if(ret == KERN_SUCCESS) {
            vm_protect(mach_task_self(), pageStart, pageLen, false, PROT_READ);
        } else {
            os_thread_self_restrict_tpro_to_ro();
        }
    }
}

void* getDSCAddr(void) {
    task_dyld_info_data_t dyldInfo;
    
    uint32_t count = TASK_DYLD_INFO_COUNT;
    task_info(mach_task_self_, TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count);
    struct dyld_all_image_infos *infos = (struct dyld_all_image_infos *)dyldInfo.all_image_info_addr;
    return (void*)infos->sharedCacheBaseAddress;
}

// Upstream caches symbol offsets in the AppGroup shared defaults. Seal
// phase 1 has no shared suite for this, and after the NSUserDefaults hook
// the standard defaults belong to the guest, so the cache is a plist file
// under the host sandbox (BOX_HOST_HOME is captured before HOME is faked).
static NSString* boxSymbolOffsetCachePath(void) {
    const char* hostHome = getenv("BOX_HOST_HOME");
    if(!hostHome) return nil;
    return [@(hostHome) stringByAppendingPathComponent:@"Library/Application Support/Seal/BoxV2/symbolOffsetCache.plist"];
}

static NSMutableDictionary* boxLoadSymbolOffsetCache(void) {
    NSString* path = boxSymbolOffsetCachePath();
    NSMutableDictionary* cache = path ? [NSMutableDictionary dictionaryWithContentsOfFile:path] : nil;
    return cache ?: [NSMutableDictionary dictionary];
}

// Extent of the image/cache starting at `header`, used to bound cached
// symbol offsets. The cache plist lives in the host sandbox, which guest
// code in classic mode can also write, so a cached offset must never be
// trusted to point outside the image it claims to belong to.
static uint64_t boxImageExtent(mach_header_u* header) {
    if(!header) return 0;
    if(memcmp(header, "dyld_v", 6) == 0) {
        struct dyld_cache_header* dsc = (struct dyld_cache_header*)header;
        if(dsc->sharedRegionSize > 0 && dsc->sharedRegionSize < (64ULL << 30)) {
            return dsc->sharedRegionSize;
        }
        return 0;
    }
    if(header->magic != MH_MAGIC_64) return 0;
    uint64_t base = UINT64_MAX;
    uint64_t end = 0;
    uint32_t off = 0;
    for(uint32_t i = 0; i < header->ncmds && off + sizeof(struct load_command) <= header->sizeofcmds; i++) {
        struct load_command* lc = (struct load_command*)((uintptr_t)header + sizeof(mach_header_u) + off);
        if(lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > header->sizeofcmds) break;
        if(lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            struct segment_command_64* seg = (struct segment_command_64*)lc;
            if(seg->vmsize > 0) {
                if(seg->vmaddr < base) base = seg->vmaddr;
                uint64_t segEnd = seg->vmaddr + seg->vmsize;
                if(segEnd > end) end = segEnd;
            }
        }
        off += lc->cmdsize;
    }
    if(base == UINT64_MAX || end <= base || end - base > (16ULL << 30)) return 0;
    return end - base;
}

void* getCachedSymbol(NSString* symbolName, mach_header_u* header) {
    if(!symbolName || !header) {
        return NULL;
    }
    id entry = boxLoadSymbolOffsetCache()[symbolName];
    if(![entry isKindOfClass:NSDictionary.class]) {
        return NULL;
    }
    NSDictionary* symbolOffsetDict = entry;
    id cachedUUIDValue = symbolOffsetDict[@"uuid"];
    id offsetValue = symbolOffsetDict[@"offset"];
    if(![cachedUUIDValue isKindOfClass:NSData.class] ||
       ![offsetValue isKindOfClass:NSNumber.class]) {
        return NULL;
    }
    NSData* cachedSymbolUUID = cachedUUIDValue;
    if(cachedSymbolUUID.length != 16) {
        return NULL;
    }
    const uint8_t* uuid = LCGetMachOUUID(header);
    if(!uuid || memcmp(uuid, cachedSymbolUUID.bytes, 16)) {
        return NULL;
    }
    uint64_t offset = [offsetValue unsignedLongLongValue];
    uint64_t extent = boxImageExtent(header);
    if(extent == 0 || offset >= extent) {
        NSLog(@"[Box] discarding cached symbol %@ offset %llu outside image extent %llu",
              symbolName, offset, extent);
        return NULL;
    }
    return (void*)header + offset;
}

void saveCachedSymbol(NSString* symbolName, mach_header_u* header, uint64_t offset) {
    if(!symbolName || !header) {
        return;
    }
    uint64_t extent = boxImageExtent(header);
    if(extent == 0 || offset >= extent) {
        NSLog(@"[Box] not caching symbol %@ offset %llu outside image extent %llu",
              symbolName, offset, extent);
        return;
    }
    const uint8_t* uuid = LCGetMachOUUID(header);
    NSString* path = boxSymbolOffsetCachePath();
    if(!uuid || !path) {
        return;
    }
    NSMutableDictionary* allSymbolOffsetDict = boxLoadSymbolOffsetCache();
    allSymbolOffsetDict[symbolName] = @{
        @"uuid": [NSData dataWithBytes:uuid length:16],
        @"offset": @(offset),
    };
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES attributes:nil error:nil];
    [allSymbolOffsetDict writeToFile:path atomically:YES];
}

bool hook_dyld_program_sdk_at_least(void* dyldApiInstancePtr, dyld_build_version_t version) {
    // we are targeting ios, so we hard code 2
    if(version.platform == 0xffffffff){
        return version.version <= guestAppSdkVersionSet;
    } else if (version.platform != 1){
        return version.version <= guestAppSdkVersion;
    } else {
        return false;
    }
}

uint32_t hook_dyld_get_program_sdk_version(void* dyldApiInstancePtr) {
    return guestAppSdkVersion;
}


bool performHookDyldApi(const char* functionName, uint32_t adrpOffset, void** origFunction, void* hookFunction) {
    if(!functionName || !origFunction || !hookFunction) {
        return false;
    }
    uint32_t* baseAddr = dlsym(RTLD_DEFAULT, functionName);
    if(!baseAddr) {
        NSLog(@"[Box] performHookDyldApi: %s not found", functionName);
        return false;
    }
    uint32_t* scanStart = baseAddr + adrpOffset;

    // Find the following instruction pattern: 1 adrp + 2 ldr
    // adrp    x8, 0x1e6cf0000
    // ldr     x0, [x8, #0x30]  {dyld4::gAPIs}
    // ldr     x16, [x0]
    // Each function is located independently: the prologue shape differs
    // per function, and reusing the first function's offset for the next
    // one computed a wrong vtable slot and wrote a function pointer to
    // an arbitrary address.
    uint32_t* adrpInstPtr = NULL;
    uint32_t* scanEnd = scanStart + 200;
    for(uint32_t* cur = scanStart; cur + 2 < scanEnd; ++cur) {
        if ((*cur & 0x9f000000) != 0x90000000) {
            continue;
        }
        if ((*(cur+1) & 0xFFC00000) != 0xF9400000) {
            continue;
        }
        if ((*(cur+2) & 0xFFC00000) != 0xF9400000) {
            continue;
        }
        // Register pairing: ldr1 base == adrp dest, ldr2 base == ldr1 dest.
        if (((*(cur+1) >> 5) & 0x1F) != (*cur & 0x1F)) {
            continue;
        }
        if (((*(cur+2) >> 5) & 0x1F) != (*(cur+1) & 0x1F)) {
            continue;
        }
        adrpInstPtr = cur;
        break;
    }
    if(!adrpInstPtr) {
        NSLog(@"[Box] performHookDyldApi: adrp/ldr pattern not found in %s", functionName);
        return false;
    }

    void* gdyldPtr = (void*)aarch64_emulate_adrp_ldr(*adrpInstPtr, *(adrpInstPtr + 1), (uint64_t)adrpInstPtr);
    if(!gdyldPtr || !*(void**)gdyldPtr) {
        NSLog(@"[Box] performHookDyldApi: gAPIs pointer invalid for %s", functionName);
        return false;
    }
    void* vtablePtr = **(void***)gdyldPtr;
    if(!vtablePtr) {
        NSLog(@"[Box] performHookDyldApi: vtable invalid for %s", functionName);
        return false;
    }

    void* vtableFunctionPtr = 0;
    uint32_t* movInstPtr = adrpInstPtr + 6;

    if((*movInstPtr & 0x7F800000) == 0x52800000) {
        // arm64e, mov imm + add + ldr
        uint32_t imm16 = (*movInstPtr & 0x1FFFE0) >> 5;
        vtableFunctionPtr = vtablePtr + imm16;
    } else if ((*movInstPtr & 0xFFE00C00) == 0xF8400C00) {
        // arm64e, ldr immediate Pre-index 64bit
        uint32_t imm9 = (*movInstPtr & 0x1FF000) >> 12;
        vtableFunctionPtr = vtablePtr + imm9;
    } else {
        // arm64
        uint32_t* ldrInstPtr2 = adrpInstPtr + 3;
        if((*ldrInstPtr2 & 0xBFC00000) != 0xB9400000) {
            NSLog(@"[Box] performHookDyldApi: unexpected instruction shape in %s", functionName);
            return false;
        }
        uint32_t size2 = (*ldrInstPtr2 & 0xC0000000) >> 30;
        uint32_t imm12_2 = (*ldrInstPtr2 & 0x3FFC00) >> 10;
        vtableFunctionPtr = vtablePtr + (imm12_2 << size2);
    }
    if(!vtableFunctionPtr || ((uintptr_t)vtableFunctionPtr & (sizeof(void*) - 1)) != 0) {
        NSLog(@"[Box] performHookDyldApi: vtable slot invalid for %s", functionName);
        return false;
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)vtableFunctionPtr, sizeof(uintptr_t), false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if(ret != KERN_SUCCESS) {
        if(!os_tpro_is_supported()) {
            NSLog(@"[Box] performHookDyldApi: cannot make vtable slot writable for %s", functionName);
            return false;
        }
        os_thread_self_restrict_tpro_to_rw();
    }
    *origFunction = (void*)*(void**)vtableFunctionPtr;
    *(uint64_t*)vtableFunctionPtr = (uint64_t)hookFunction;
    builtin_vm_protect(mach_task_self(), (mach_vm_address_t)vtableFunctionPtr, sizeof(uintptr_t), false, PROT_READ);
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }
    return true;
}

bool initGuestSDKVersionInfo(void) {
    void* dyldBase = getDyldBase();
    if(!dyldBase) return false;
    // it seems Apple is constantly changing findVersionSetEquivalent's signature so we directly search sVersionMap instead
    uint32_t* versionMapPtr = getCachedSymbol(@"__ZN5dyld3L11sVersionMapE", dyldBase);
    // check if the cached pointer is valid in case dyld is swapped by Dopamine. #1454
    if(!versionMapPtr || versionMapPtr[0] != 0x07db0901) {
#if !TARGET_OS_SIMULATOR
        const char* dyldPath = "/usr/lib/dyld";
#else
        const char* dyldPath = "/usr/lib/dyld_sim";
#endif
        uint64_t offset = 0;
        if(@available(iOS 27.0, *)) {
            offset = LCFindSymbolOffset(dyldPath, "__ZN5dyld311sVersionMapE");
        } else {
            offset = LCFindSymbolOffset(dyldPath, "__ZN5dyld3L11sVersionMapE");
        }
        if(!offset) {
            NSLog(@"[Box] sVersionMap symbol not found; SDK spoof disabled");
            return false;
        }
        versionMapPtr = dyldBase + offset;
        saveCachedSymbol(@"__ZN5dyld3L11sVersionMapE", dyldBase, offset);
    }
    
    if(!versionMapPtr) return false;
    // however sVersionMap's struct size is also unknown, but we can figure it out
    // we assume the size is 10K so we won't need to change this line until maybe iOS 40
    uint32_t* versionMapEnd = versionMapPtr + 2560;
    // ensure the first is versionSet and the third is iOS version (5.0.0)
    if(versionMapPtr[0] != 0x07db0901 || versionMapPtr[2] != 0x00050000) {
        NSLog(@"[Box] sVersionMap shape unexpected; SDK spoof disabled");
        return false;
    }
    // get struct size. we assume size is smaller then 128. appearently Apple won't have so many platforms
    uint32_t size = 0;
    for(int i = 1; i < 128; ++i) {
        // find the next versionSet (for 6.0.0)
        if(versionMapPtr[i] == 0x07dc0901) {
            size = i;
            break;
        }
    }
    if(!size) {
        NSLog(@"[Box] sVersionMap entry size not found; SDK spoof disabled");
        return false;
    }
    
    NSOperatingSystemVersion currentVersion = [[NSProcessInfo processInfo] operatingSystemVersion];
    uint32_t maxVersion = ((uint32_t)currentVersion.majorVersion << 16) | ((uint32_t)currentVersion.minorVersion << 8);
    
    uint32_t candidateVersion = 0;
    uint32_t candidateVersionEquivalent = 0;
    uint32_t newVersionSetVersion = 0;
    for(uint32_t* nowVersionMapItem = versionMapPtr; nowVersionMapItem < versionMapEnd; nowVersionMapItem += size) {
        newVersionSetVersion = nowVersionMapItem[2];
        if (newVersionSetVersion > guestAppSdkVersion) { break; }
        candidateVersion = newVersionSetVersion;
        candidateVersionEquivalent = nowVersionMapItem[0];
        if(newVersionSetVersion >= maxVersion) { break; }
    }
    
    if (newVersionSetVersion == 0xffffffff && candidateVersion == 0) {
        candidateVersionEquivalent = newVersionSetVersion;
    }

    guestAppSdkVersionSet = candidateVersionEquivalent;
    
    return true;
}

#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
void DyldHookLoadableIntoProcess(void) {
    void *dyldBase = getDyldBase();
    uint32_t *patchAddr = dyldBase
        ? (uint32_t *)litehook_find_symbol(dyldBase, "__ZNK6mach_o6Header19loadableIntoProcessENS_8PlatformE7CStringb")
        : NULL;
    if(!patchAddr) {
        NSLog(@"[Box] loadableIntoProcess symbol not found; patch skipped");
        return;
    }
    size_t patchSize = sizeof(uint32_t[2]);

    kern_return_t kret;
    kret = builtin_vm_protect(mach_task_self(), (vm_address_t)patchAddr, patchSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if(kret != KERN_SUCCESS) {
        NSLog(@"[Box] loadableIntoProcess patch: vm_protect failed");
        return;
    }

    patchAddr[0] = 0xD2800020; // mov x0, #1
    patchAddr[1] = 0xD65F03C0; // ret

    builtin_vm_protect(mach_task_self(), (vm_address_t)patchAddr, patchSize, false, PROT_READ | PROT_EXEC);
}
#endif

void DyldHooksInit(bool hideLiveContainer, bool hookDlopen, uint32_t spoofSDKVersion) {
    // iterate through loaded images and find LiveContainer it self
    int imageCount = _dyld_image_count();
    bool foundHostImage = false;
    for(int i = 0; i < imageCount; ++i) {
        const struct mach_header* currentImageHeader = _dyld_get_image_header(i);
        if(currentImageHeader && currentImageHeader->filetype == MH_EXECUTE) {
            lcImageIndex = i;
            foundHostImage = true;
            break;
        }
    }
    if(hideLiveContainer && !foundHostImage) {
        NSLog(@"[Box] host image not found; hide hooks not installed");
        hideLiveContainer = false;
    }
    
    // fileSystemRepresentation is autoreleased; own a copy for the
    // process lifetime (the add-image callback reads it at any time).
    const char* hostBundlePath = NSUserDefaults.boxHostBundle.bundlePath.fileSystemRepresentation;
    free((void*)boxHostBundlePath);
    boxHostBundlePath = hostBundlePath ? strdup(hostBundlePath) : NULL;
    orig_dyld_get_image_header = _dyld_get_image_header;
    
    // hook dlsym to solve RTLD_MAIN_ONLY, hook other functions to hide LiveContainer itself
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, dlsym, hook_dlsym, nil);
    if(hideLiveContainer) {
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_image_count, hook_dyld_image_count, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_header, hook_dyld_get_image_header, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_vmaddr_slide, hook_dyld_get_image_vmaddr_slide, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_name, hook_dyld_get_image_name, nil);
        _dyld_register_func_for_add_image((void (*)(const struct mach_header *, intptr_t))hideLiveContainerImageCallback);
    }
    
    appExecutableFileTypeOverwritten = !hideLiveContainer;
    
    if(spoofSDKVersion) {
        guestAppSdkVersion = spoofSDKVersion;
        if(!initGuestSDKVersionInfo() ||
           !performHookDyldApi("dyld_program_sdk_at_least", 1, (void**)&orig_dyld_program_sdk_at_least, hook_dyld_program_sdk_at_least) ||
           !performHookDyldApi("dyld_get_program_sdk_version", 0, (void**)&orig_dyld_get_program_sdk_version, hook_dyld_get_program_sdk_version)) {
            return;
        }
    }
    
    hookedDlopen = hookDlopen;
    if(hookDlopen) {
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, dlopen, jitless_hook_dlopen, nil);
    }
    
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    DyldHookLoadableIntoProcess();
#endif
}

void* getGuestAppHeader(void) {
    return (void*)orig_dyld_get_image_header(appMainImageIndex);
}

#pragma mark - Fix black screen
#if !TARGET_OS_SIMULATOR
#define HOOK_LOCK_1ST_ARG void *ptr,
#else
#define HOOK_LOCK_1ST_ARG
#endif
// Thread-local: the ignore state belongs to the thread performing
// dlopen_nolock. As globals, a concurrent dlopen on another thread could
// have its dyld lock ignored (or ignore the wrong lock) and deadlock.
static _Thread_local void *lockPtrToIgnore;
static _Thread_local mach_port_t tidToIgnore;
void hook_libdyld_os_unfair_recursive_lock_lock_with_options(HOOK_LOCK_1ST_ARG void* lock, uint32_t options) {
    if(!lockPtrToIgnore) lockPtrToIgnore = lock;
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        os_unfair_recursive_lock_lock_with_options(lock, options);
    }
}
void hook_libdyld_os_unfair_recursive_lock_unlock(HOOK_LOCK_1ST_ARG void* lock) {
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        os_unfair_recursive_lock_unlock(lock);
    }
}

bool hook_libdyld_os_unfair_recursive_lock_trylock(HOOK_LOCK_1ST_ARG void* lock) {
    if(!lockPtrToIgnore) lockPtrToIgnore = lock;
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        return os_unfair_recursive_lock_trylock(lock);
    }
    return true;
}

static void* findDyldSymbolWithCache(NSString* symbolName, void** ptrStorage) {
    if(!ptrStorage) return NULL;
    if(*ptrStorage) {
        return *ptrStorage;
    }
    void *dyldBase = getDyldBase();
    if(!dyldBase) return NULL;
    *ptrStorage = getCachedSymbol(symbolName, dyldBase);
    if(!*ptrStorage) {
        uint64_t offset = LCFindSymbolOffset("/usr/lib/dyld", symbolName.UTF8String);
        if(!offset) {
            NSLog(@"[Box] dyld symbol %@ not found", symbolName);
            return NULL;
        }
        *ptrStorage = dyldBase + offset;
        saveCachedSymbol(symbolName, dyldBase, offset);
    }
    return *ptrStorage;
}

// return index of that function in vtable
int searchVtable(void** vtable, void *func) {
    for(int i = 0; i < 100; ++i) {
        if(vtable[i] == func) {
            return i;
        }
    }
    return -1;
}

static pthread_mutex_t boxDlopenNolockMutex;
static pthread_once_t boxDlopenNolockMutexOnce = PTHREAD_ONCE_INIT;
static void boxInitDlopenNolockMutex(void) {
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&boxDlopenNolockMutex, &attr);
    pthread_mutexattr_destroy(&attr);
}

static void *dlopen_nolock_locked(const char *path, int mode) {
    tidToIgnore = mach_thread_self();
    const char *libdyldPath = "/usr/lib/system/libdyld.dylib";
    mach_header_u *libdyldHeader = LCGetLoadedImageHeader(0, libdyldPath);
    if(!libdyldHeader) {
        NSLog(@"[Box] libdyld header not found; falling back to plain dlopen");
        return hookedDlopen ? jitless_hook_dlopen(path, mode) : dlopen(path, mode);
    }
#if !TARGET_OS_SIMULATOR
    NSString *lockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_lock_with_options";
    NSString *unlockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_unlock_with_options";
    NSString *tryLockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_trylock";
    void **lockPtr = getCachedSymbol(lockPtrName, libdyldHeader);
    void **unlockPtr = getCachedSymbol(unlockPtrName, libdyldHeader);
    void **trylockPtr = 0;
    bool shouldPatchTrylock = false;
    if(@available(iOS 26.5, *)) {
        shouldPatchTrylock = true;
        trylockPtr = getCachedSymbol(tryLockPtrName, libdyldHeader);
    }
    
    if(!unlockPtr || !lockPtr || (shouldPatchTrylock && !trylockPtr)) {
        void **vtableLibSystemHelpers = litehook_find_dsc_symbol(libdyldPath, "__ZTVN5dyld416LibSystemHelpersE");
        
        if(!vtableLibSystemHelpers) {
            NSLog(@"[Box] LibSystemHelpers vtable not found; falling back to plain dlopen");
            return hookedDlopen ? jitless_hook_dlopen(path, mode) : dlopen(path, mode);
        }
        if(!lockPtr) {
            void *lockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers42os_unfair_recursive_lock_lock_with_optionsEP26os_unfair_recursive_lock_s24os_unfair_lock_options_t");
            int lockOffset = lockFunc ? searchVtable(vtableLibSystemHelpers, lockFunc) : -1;
            if(lockOffset == -1) {
                NSLog(@"[Box] dyld lock function not in vtable; falling back to plain dlopen");
                return hookedDlopen ? jitless_hook_dlopen(path, mode) : dlopen(path, mode);
            }
            lockPtr = vtableLibSystemHelpers + lockOffset;
            saveCachedSymbol(lockPtrName, libdyldHeader, (uintptr_t)lockPtr - (uintptr_t)libdyldHeader);
        }

        if(!unlockPtr) {
            void *unlockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers31os_unfair_recursive_lock_unlockEP26os_unfair_recursive_lock_s");
            int unlockOffset = unlockFunc ? searchVtable(vtableLibSystemHelpers, unlockFunc) : -1;
            if(unlockOffset == -1) {
                NSLog(@"[Box] dyld unlock function not in vtable; falling back to plain dlopen");
                return hookedDlopen ? jitless_hook_dlopen(path, mode) : dlopen(path, mode);
            }
            unlockPtr = vtableLibSystemHelpers + unlockOffset;
            saveCachedSymbol(unlockPtrName, libdyldHeader, (uintptr_t)unlockPtr - (uintptr_t)libdyldHeader);
        }
        
        if(shouldPatchTrylock && !trylockPtr) {
            // after 26.5b2 dyld4::RuntimeLocks::couldDlopenLock is added and called when dlopen is called with RTLD_NO_LOAD,
            // which calls os_unfair_recursive_lock_trylock, so we should also hook that
            void *tryLockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers32os_unfair_recursive_lock_trylockEP26os_unfair_recursive_lock_s");
            int trylockOffset = searchVtable(vtableLibSystemHelpers, tryLockFunc);
            // in case people use b1, we don't use NSCAssert here
            if(trylockOffset != -1) {
                trylockPtr = vtableLibSystemHelpers + trylockOffset;
                saveCachedSymbol(tryLockPtrName, libdyldHeader, (uintptr_t)trylockPtr - (uintptr_t)libdyldHeader);
            } else {
                NSLog(@"dyld has changed: trylockOffset not found in vtable");
                shouldPatchTrylock = false;
            }
        }
    }
    
    kern_return_t ret;
    mach_vm_address_t vtablePageStart = (mach_vm_address_t)((uint64_t)lockPtr & ~(16384 - 1));
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if(ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_rw();
    }
    void *origLockPtr = *lockPtr, *origUnlockPtr = *unlockPtr, *origTryLockPtr = 0;
    *lockPtr = hook_libdyld_os_unfair_recursive_lock_lock_with_options;
    *unlockPtr = hook_libdyld_os_unfair_recursive_lock_unlock;
    if(shouldPatchTrylock) {
        origTryLockPtr = *trylockPtr;
        *trylockPtr = hook_libdyld_os_unfair_recursive_lock_trylock;
    }
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ);
    if(ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_ro();
    }

    void *result;
    if(hookedDlopen) {
        result = jitless_hook_dlopen(path, mode);
    } else {
        result = dlopen(path, mode);
    }
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_rw();
    }
    *lockPtr = origLockPtr;
    *unlockPtr = origUnlockPtr;
    if(shouldPatchTrylock) {
        *trylockPtr = origTryLockPtr;
    }
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ);
    if(ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_ro();
    }
#else
    litehook_rebind_symbol(libdyldHeader, os_unfair_recursive_lock_lock_with_options, hook_libdyld_os_unfair_recursive_lock_lock_with_options, nil);
    litehook_rebind_symbol(libdyldHeader, os_unfair_recursive_lock_unlock, hook_libdyld_os_unfair_recursive_lock_unlock, nil);
    void *result = dlopen(path, mode);
    litehook_rebind_symbol(libdyldHeader, hook_libdyld_os_unfair_recursive_lock_lock_with_options, os_unfair_recursive_lock_lock_with_options, nil);
    litehook_rebind_symbol(libdyldHeader, hook_libdyld_os_unfair_recursive_lock_unlock, os_unfair_recursive_lock_unlock, nil);
#endif
    return result;
}

void *dlopen_nolock(const char *path, int mode) {
    pthread_once(&boxDlopenNolockMutexOnce, boxInitDlopenNolockMutex);
    pthread_mutex_lock(&boxDlopenNolockMutex);
    void *result = dlopen_nolock_locked(path, mode);
    tidToIgnore = 0;
    pthread_mutex_unlock(&boxDlopenNolockMutex);
    return result;
}

#pragma mark - Workaround `file system sandbox blocked mmap()`
// when using multitask app in private container, we need to temporarily hook dyld's mmap
void *exception_handler(void *unused) {
    mach_msg_server(mach_exc_server, sizeof(union __RequestUnion__catch_mach_exc_subsystem), excPort, MACH_MSG_OPTION_NONE);
    abort();
}

void *jitless_hook_dlopen(const char *path, int mode) {
    // Upstream installs a hardware-breakpoint hook on dyld's mmap here so
    // LiveProcess guests outside the sandbox can map their __TEXT. Phase 1
    // classic mode dlopens the guest from inside Seal's own sandbox, so a
    // plain dlopen is correct; DyldHooksInit is also called with
    // hookDlopen=false. Kept as a symbol for the phase 2 multitask port.
    return orig_dlopen(path, mode);
}

static void *machOChainedFixupsValidLinkedit;
static void *machOHeaderValidLinkeditStructure;
static void *machoErrorCtor;

void bypass_linkedit_checks(void (^block)(void)) {
    void *validLinkedit = findDyldSymbolWithCache(@"__ZNK6mach_o13ChainedFixups13validLinkeditEybNSt3__14spanIKNS_13MappedSegmentELm18446744073709551615EEEb", &machOChainedFixupsValidLinkedit);
    void *validLinkeditStructure = findDyldSymbolWithCache(@"__ZNK6mach_o6Header22validStructureLinkeditERKNS_6PolicyEy", &machOHeaderValidLinkeditStructure);
    arm_debug_state64_t origValidLinkeditDebugState = {0};
    exception_mask_t validLinkeditMask = EXC_MASK_BREAKPOINT;
    mach_msg_type_number_t validLinkeditMasksCnt = 1;
    exception_handler_t validLinkeditHandler = excPort;
    exception_behavior_t validLinkeditBehavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t validLinkeditFlavor = ARM_THREAD_STATE64;
    mach_port_t thread = mach_thread_self();
    if(validLinkedit) {
        ensureBreakpointExceptionHandler();
        validLinkeditHandler = excPort;
        thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origValidLinkeditDebugState, &(mach_msg_type_number_t){ARM_DEBUG_STATE64_COUNT});
        thread_swap_exception_ports(thread, validLinkeditMask, validLinkeditHandler, validLinkeditBehavior, validLinkeditFlavor, &validLinkeditMask, &validLinkeditMasksCnt, &validLinkeditHandler, &validLinkeditBehavior, &validLinkeditFlavor);
        if(validLinkeditMasksCnt != 1) {
            NSLog(@"[Box] unexpected exception port mask count %u", validLinkeditMasksCnt);
        }

        arm_debug_state64_t hookDebugState = origValidLinkeditDebugState;
        hookDebugState.__bvr[1] = (uint64_t)validLinkedit;
        hookDebugState.__bcr[1] = 0x1e5;
        hookDebugState.__bvr[2] = (uint64_t)validLinkeditStructure;
        hookDebugState.__bcr[2] = 0x1e5;
        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);
    }

    block();
    
    if(validLinkedit) {
        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origValidLinkeditDebugState, ARM_DEBUG_STATE64_COUNT);
        thread_swap_exception_ports(thread, validLinkeditMask, validLinkeditHandler, validLinkeditBehavior, validLinkeditFlavor, &validLinkeditMask, &validLinkeditMasksCnt, &validLinkeditHandler, &validLinkeditBehavior, &validLinkeditFlavor);
    }
}

void bypass_os_variant_has_internal_content(void (^block)(void)) {
#if !TARGET_OS_SIMULATOR
    const char *libsystem_darwinPath = "/usr/lib/system/libsystem_darwin.dylib";
    mach_header_u *libsystem_darwinHeader = LCGetLoadedImageHeader(0, libsystem_darwinPath);
    NSString *internalRelTypeName = @"_internal_release_type";
    uint32_t *internalRelTypePtr = libsystem_darwinHeader
        ? getCachedSymbol(internalRelTypeName, libsystem_darwinHeader) : NULL;
    if (!internalRelTypePtr) {
        internalRelTypePtr = litehook_find_dsc_symbol(libsystem_darwinPath, internalRelTypeName.UTF8String);
        if (internalRelTypePtr && libsystem_darwinHeader) {
            uint64_t offset = (uint64_t)((void*)internalRelTypePtr - (void*)libsystem_darwinHeader);
            saveCachedSymbol(internalRelTypeName, libsystem_darwinHeader, offset);
        }
    }

    uint32_t orig = internalRelTypePtr ? *internalRelTypePtr : 0;
    if (internalRelTypePtr) {
        *internalRelTypePtr = 3;
    }
#endif
    
    // Bypass iOS 16's +[SpringBoardUI load] crash
    Class xctest = objc_allocateClassPair(NSObject.class, "XCTestConfiguration", 0);
    if (xctest) objc_registerClassPair(xctest);
    
    block();
    
    if (xctest) objc_disposeClassPair(xctest);
#if !TARGET_OS_SIMULATOR
    if (internalRelTypePtr) {
        *internalRelTypePtr = orig;
    }
#endif
}

kern_return_t catch_mach_exception_raise_state( mach_port_t exception_port, exception_type_t exception, const mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, const thread_state_t old_state, mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    arm_thread_state64_t *old = (arm_thread_state64_t *)old_state;
    arm_thread_state64_t *new = (arm_thread_state64_t *)new_state;
    uint64_t pc = arm_thread_state64_get_pc(*old);
    // TODO: merge with dyld bypass?
    if (pc == (uint64_t)machOChainedFixupsValidLinkedit || pc == (uint64_t)machOHeaderValidLinkeditStructure) {
        *new = *old;
        *new_stateCnt = old_stateCnt;
        static char emptyValidLinkeditBuffer[100] = "Box: linkedit check bypassed.";
        void (*ctor)(void* self, char* msg) = (void (*)(void*, char*))findDyldSymbolWithCache(@"__ZN6mach_o5ErrorC1EPKcz", &machoErrorCtor);
        if(!ctor) {
            return KERN_FAILURE;
        }
        ctor((void *)old->__x[8], emptyValidLinkeditBuffer);
        // not sure if this offset will change again
        *(uint8_t *)(((void *)old->__x[8]) + 0xa0) = 0;
        arm_thread_state64_set_pc_presigned_fptr(*new, arm_thread_state64_get_lr_fptr(*old) ?: (void *)arm_thread_state64_get_lr(*old));
        return KERN_SUCCESS;
    }
    NSLog(@"[DyldLVBypass] Unknown breakpoint at pc: %p", (void*)pc);
    return KERN_FAILURE;
}

kern_return_t catch_mach_exception_raise(mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception, mach_exception_data_t code, mach_msg_type_number_t codeCnt) {
    abort();
}

kern_return_t catch_mach_exception_raise_state_identity(mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception, mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, thread_state_t old_state, mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    abort();
}
