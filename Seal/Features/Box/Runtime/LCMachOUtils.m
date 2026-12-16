// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// trimmed to what the bootstrap/hooks need. Removed vs upstream:
// LCPatchExecSlice/LCPatchAddRPath/LCPatchAppBundleFixupARM64eSlice/
// LCChangeMachOUUID/LCIsMachOEncrypted/getEntitlementXML/
// getExecutableEntitlementXML/checkCodeSignature -- the converter and
// signature check equivalents (SealLCConvertGuestExecutable,
// SealLCCheckCodeSignature) live in Modules/SealLCMetadata.
@import Darwin;
@import Foundation;
@import MachO;
#import "litehook.h"
#import "BoxDyldCacheFormat.h"
#import "LCMachOUtils.h"
#import "BoxUtils.h"

struct dyld_all_image_infos *_alt_dyld_get_all_image_infos(void) {
    static struct dyld_all_image_infos *result;
    if (result) {
        return result;
    }
    struct task_dyld_info dyld_info;
    mach_vm_address_t image_infos;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    kern_return_t ret;
    ret = task_info(mach_task_self_,
                    TASK_DYLD_INFO,
                    (task_info_t)&dyld_info,
                    &count);
    if (ret != KERN_SUCCESS) {
        return NULL;
    }
    image_infos = dyld_info.all_image_info_addr;
    result = (struct dyld_all_image_infos *)image_infos;
    return result;
}

NSString *LCParseMachO(const char *path, bool readOnly, LCParseMachOCallback callback) {
    if (!path || !callback) {
        return @"Invalid Mach-O parse arguments";
    }
    int fd = open(path, readOnly ? O_RDONLY : O_RDWR);
    if (fd < 0) {
        return [NSString stringWithFormat:@"Failed to open %s: %s", path, strerror(errno)];
    }
    struct stat s;
    if (fstat(fd, &s) != 0) {
        NSString *error = [NSString stringWithFormat:@"Failed to stat %s: %s", path, strerror(errno)];
        close(fd);
        return error;
    }
    if (s.st_size < (off_t)sizeof(uint32_t)) {
        close(fd);
        return @"File too small to be a Mach-O file";
    }
    void *map = mmap(NULL, (size_t)s.st_size, readOnly ? PROT_READ : (PROT_READ | PROT_WRITE),
                     readOnly ? MAP_PRIVATE : MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        NSString *error = [NSString stringWithFormat:@"Failed to map %s: %s", path, strerror(errno)];
        close(fd);
        return error;
    }

    NSString *result = nil;
    uint32_t magic = *(uint32_t *)map;
    if (magic == FAT_CIGAM) {
        if (s.st_size < (off_t)sizeof(struct fat_header)) {
            result = @"Truncated FAT header";
        } else {
            // Find compatible slice
            struct fat_header *header = (struct fat_header *)map;
            uint32_t archCount = OSSwapInt32(header->nfat_arch);
            uint64_t archTableEnd = sizeof(struct fat_header) +
                (uint64_t)archCount * sizeof(struct fat_arch);
            if (archCount > 64 || archTableEnd > (uint64_t)s.st_size) {
                result = @"Invalid FAT architecture table";
            } else {
                struct fat_arch *arch = (struct fat_arch *)(map + sizeof(struct fat_header));
                for (uint32_t i = 0; i < archCount; i++, arch++) {
                    int cputype = OSSwapInt32(arch->cputype);
                    uint32_t sliceOffset = OSSwapInt32(arch->offset);
                    uint32_t sliceSize = OSSwapInt32(arch->size);
                    if (cputype != CPU_TYPE_ARM64 && cputype != CPU_TYPE_ARM) {
                        continue;
                    }
                    if ((uint64_t)sliceOffset + sizeof(struct mach_header_64) > (uint64_t)s.st_size ||
                        (sliceSize > 0 && (uint64_t)sliceOffset + sliceSize > (uint64_t)s.st_size)) {
                        result = @"FAT slice out of bounds";
                        break;
                    }
                    callback(path, (struct mach_header_64 *)(map + sliceOffset), fd, map);
                }
            }
        }
    } else if (magic == MH_MAGIC_64 || magic == MH_MAGIC) {
        if (s.st_size < (off_t)sizeof(struct mach_header_64)) {
            result = @"Truncated Mach-O header";
        } else {
            callback(path, (struct mach_header_64 *)map, fd, map);
        }
    } else {
        result = @"Not a Mach-O file";
    }

    if (!readOnly) {
        msync(map, (size_t)s.st_size, MS_SYNC);
    }
    munmap(map, (size_t)s.st_size);
    close(fd);
    return result;
}

const uint8_t* LCGetMachOUUID(struct mach_header_64 *header) {
    if (!header) return NULL;
    if(*(uint32_t*)header != 0x646c7964) { // dyld
        if (header->magic != MH_MAGIC_64) return NULL;
        uint32_t off = 0;
        for(uint32_t i = 0; i < header->ncmds && off + sizeof(struct load_command) <= header->sizeofcmds; i++) {
            const struct load_command* command =
                (const struct load_command*)((uintptr_t)(header + 1) + off);
            if (command->cmdsize < sizeof(struct load_command) ||
                off + command->cmdsize > header->sizeofcmds) {
                break;
            }
            if(command->cmd == LC_UUID && command->cmdsize >= sizeof(struct uuid_command)) {
                return ((const struct uuid_command*)command)->uuid;
            }
            off += command->cmdsize;
        }
        return NULL;
    } else {
        struct dyld_cache_header* dsc_header = (struct dyld_cache_header*)header;
        return dsc_header->uuid;
    }
}

uint64_t LCFindSymbolOffset(const char *basePath, const char *symbol) {
#if !TARGET_OS_SIMULATOR
    const char *path = basePath;
#else
    char path[PATH_MAX];
    const char *rootPath = getenv("DYLD_ROOT_PATH") ?: "";
    snprintf(path, sizeof(path), "%s%s", rootPath, basePath);
#endif
    __block uint64_t offset = 0;
    LCParseMachO(path, true, ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr) {
        if(header->cputype != CPU_TYPE_ARM64) return;
        void *result = litehook_find_symbol_file(header, symbol);
        if(result) {
            offset = (uint64_t)result - (uint64_t)header;
        }
    });
    if (offset == 0) {
        NSLog(@"[Box] failed to find symbol %s in %s", symbol ?: "(null)", path);
    }
    return offset;
}

mach_header_u *LCGetLoadedImageHeader(int i0, const char* name) {
    if (!name || i0 < 0) return NULL;
    size_t nameLen = strlen(name);
    for(uint32_t i = (uint32_t)i0; i < _dyld_image_count(); ++i) {
        const char* imgName = _dyld_get_image_name(i);
        if(!imgName) continue;
        size_t imgLen = strlen(imgName);
        // cover simulator path aswell; guard the suffix arithmetic
        // against image names shorter than the sought suffix.
        if(imgLen >= nameLen && strcmp(imgName + (imgLen - nameLen), name) == 0) {
            return (struct mach_header_64*)_dyld_get_image_header(i);
        }
    }
    return NULL;
}

#if TARGET_OS_SIMULATOR
// Make it init first on simulator to find dyld_sim
__attribute__((constructor))
#endif
void *getDyldBase(void) {
    static void *dyldBase = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        struct dyld_all_image_infos *infos = _alt_dyld_get_all_image_infos();
        dyldBase = infos ? (void *)infos->dyldImageLoadAddress : NULL;
    });
#if !TARGET_OS_SIMULATOR
    return dyldBase;
#else
    static void *dyldSimBase = NULL;
    if(!dyldSimBase) {
        __block size_t textSize = 0;
        LCParseMachO("/usr/lib/dyld", true, ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr) {
            if(header->cputype != CPU_TYPE_ARM64) return;
            getsegmentdata(header, SEG_TEXT, &textSize);
        });
        NSArray *callStack = [NSThread callStackReturnAddresses];
        for(NSNumber *addr in callStack.reverseObjectEnumerator) {
            // the first addresss outside of dyld's text is dyld_sim
            uintptr_t addrValue = addr.unsignedLongLongValue;
            if(addrValue < (uintptr_t)dyldBase || addrValue >= (uintptr_t)dyldBase + textSize) {
                dyldSimBase = (void *)(addrValue & ~PAGE_MASK);
                while (((mach_header_u *)dyldSimBase)->magic != MH_MAGIC_64) {
                    dyldSimBase -= PAGE_SIZE;
                }
                break;
            }
        }
    }
    return dyldSimBase;
#endif
}

