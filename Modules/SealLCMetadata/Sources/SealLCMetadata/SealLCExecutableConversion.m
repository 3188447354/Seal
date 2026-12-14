// Adapted from upstream/LiveContainer/LiveContainer/LCMachOUtils.m.
// AGPL-3.0; original contributors retain copyright.
// Executable->dylib conversion, LC_ID_DYLIB insertion/dylinker-slot reuse,
// TweakLoader injection (or the 0x114514 placeholder when not injecting),
// duplicate-dylib invalidation (upstream #582), chained-fixups seg_count and
// symtab alignment markers, and the arm64e CPU_SUBTYPE_LIB64 fixup follow
// upstream LCPatchExecSlice / LCPatchMachOFixupARM64eSlice. Strict bounds
// validation and the dry-run/apply two-pass structure are added here: a
// dry-run failure never modifies the file. No private validation hooks.
#import "SealLCMetadata.h"
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <libkern/OSByteOrder.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <libgen.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <limits.h>

// Placeholder load command inserted when TweakLoader is not injected; it can
// later be enabled by rewriting cmd/path in place (upstream convention).
#define SEAL_LC_PLACEHOLDER_CMD 0x114514
// Command number written over duplicate dependency dylib commands (#582).
#define SEAL_LC_INVALIDATED_DUPLICATE_CMD 0x114515
// convertSlice rejects ncmds > 65536 and inserts at most two commands.
#define SEAL_LC_DEP_PATH_CAPACITY (65536 + 2)

static const char *const kSealLCTweakLoaderPath = "@loader_path/../../Tweaks/TweakLoader.dylib";
static const char *const kSealLCPlaceholderPath = "/usr/lib/libc++.1.dylib";

typedef enum {
    SealLCInjectionNone,        // legacy entry point: insert nothing
    SealLCInjectionPlaceholder, // nested appex: 0x114514 placeholder
    SealLCInjectionTweakLoader, // guest main executable: LC_LOAD_DYLIB
} SealLCInjectionMode;

// Minimal local layout of dyld_chained_fixups_header (mach-o/fixup-chains.h
// is not imported); only starts_offset is read, via memcpy after bounds
// checks, so alignment of the payload in the file does not matter.
struct SealLCDyldChainedFixupsHeader {
    uint32_t fixups_version;
    uint32_t starts_offset;
    uint32_t imports_offset;
    uint32_t symbols_offset;
    uint32_t imports_count;
    uint32_t imports_format;
    uint32_t symbols_format;
};

static uint32_t rnd32(uint32_t v, uint32_t r) {
    r--;
    return (v + r) & ~r;
}

static uint64_t dylibCommandSize(const char *path) {
    return sizeof(struct dylib_command) + rnd32((uint32_t)strlen(path) + 1, 8);
}

// minCmdSize pads the command beyond its name length; the placeholder uses
// it to occupy the full TweakLoader command size (0x48) so it can later be
// enabled in place without growing into padding a signer may have reused.
static void insertDylibCommand(uint32_t cmd, const char *path, uint32_t minCmdSize,
                               struct mach_header_64 *header) {
    const char *name = cmd==LC_ID_DYLIB ? basename((char *)path) : path;
    struct dylib_command *dylib;
    size_t cmdsize = sizeof(struct dylib_command) + rnd32((uint32_t)strlen(name) + 1, 8);
    if (cmdsize < minCmdSize) cmdsize = minCmdSize;
    if (cmd == LC_ID_DYLIB) {
        // Make this the first load command on the list (like dylibify does), or some UE3 games may break
        dylib = (struct dylib_command *)(sizeof(struct mach_header_64) + (uintptr_t)header);
        memmove((void *)((uintptr_t)dylib + cmdsize), (void *)dylib, header->sizeofcmds);
        bzero(dylib, cmdsize);
    } else {
        // Appended into load-command padding the caller verified is zeroed,
        // so the name's NUL terminator and tail padding are already in place.
        dylib = (struct dylib_command *)(sizeof(struct mach_header_64) + (void *)header+header->sizeofcmds);
    }
    dylib->cmd = cmd;
    dylib->cmdsize = (uint32_t)cmdsize;
    dylib->dylib.name.offset = sizeof(struct dylib_command);
    dylib->dylib.compatibility_version = 0x10000;
    dylib->dylib.current_version = 0x10000;
    dylib->dylib.timestamp = 2;
    strncpy((void *)dylib + dylib->dylib.name.offset, name, strlen(name));
    header->ncmds++;
    header->sizeofcmds += dylib->cmdsize;
}

static void replaceDylinkerWithIDDylibCommand(struct dylinker_command* dylinkerCommand, const char *path) {
    uint32_t size = dylinkerCommand->cmdsize;
    struct dylib_command* newDylibCommand = (struct dylib_command*)dylinkerCommand;
    newDylibCommand->cmd = LC_ID_DYLIB;

    newDylibCommand->dylib.name.offset = sizeof(struct dylib_command);
    newDylibCommand->dylib.compatibility_version = 0x10000;
    newDylibCommand->dylib.current_version = 0x10000;
    newDylibCommand->dylib.timestamp = 2;
    uint32_t nameSize = size - sizeof(struct dylib_command);
    // we only have 8 bytes to use
    const char* name = basename((char *)path);
    strncpy((void *)newDylibCommand + newDylibCommand->dylib.name.offset, name, nameSize);
    *((char *)newDylibCommand + newDylibCommand->dylib.name.offset + nameSize - 1) = 0;
}

// Validates that a dylib-shaped command carries a NUL-terminated name fully
// inside its cmdsize; only then is the name safe to strcmp.
static bool dylibCommandName(struct load_command *lc, const char **outName) {
    if (lc->cmdsize < sizeof(struct dylib_command)) return false;
    struct dylib_command *dylib = (void *)lc;
    uint32_t offset = dylib->dylib.name.offset;
    if (offset >= lc->cmdsize) return false;
    const char *name = (const char *)lc + offset;
    if (!memchr(name, 0, lc->cmdsize - offset)) return false;
    *outName = name;
    return true;
}

// Reads dyld_chained_starts_in_image.seg_count with full bounds validation.
// Any out-of-bounds field means "cannot tell": returns false and the caller
// leaves the SegCountMismatch flag unset instead of guessing.
static bool chainedFixupsSegCount(void *base, uint64_t size,
                                  struct linkedit_data_command *lc, uint32_t *outSegCount) {
    if (lc->dataoff == 0 || lc->datasize < sizeof(struct SealLCDyldChainedFixupsHeader)) return false;
    if (lc->dataoff > size || lc->datasize > size - lc->dataoff) return false;
    struct SealLCDyldChainedFixupsHeader fixupsHeader;
    memcpy(&fixupsHeader, (uint8_t *)base + lc->dataoff, sizeof(fixupsHeader));
    uint32_t startsOffset = fixupsHeader.starts_offset;
    if (startsOffset < sizeof(struct SealLCDyldChainedFixupsHeader) ||
        startsOffset > lc->datasize - sizeof(uint32_t)) return false;
    memcpy(outSegCount, (uint8_t *)base + lc->dataoff + startsOffset, sizeof(*outSegCount));
    return true;
}

static bool convertSlice(void *base, uint64_t size, const char *path,
                         SealLCInjectionMode mode, bool apply,
                         const char **depPaths, int *outFlags) {
    if (size < sizeof(struct mach_header_64)) return false;
    struct mach_header_64 *header = base;
    if (header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64 ||
        header->filetype != MH_EXECUTE || header->ncmds == 0 ||
        header->ncmds > 65536 || header->sizeofcmds > 16 * 1024 * 1024 ||
        header->sizeofcmds > size - sizeof(*header)) return false;
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(*header);
    uint64_t end = sizeof(*header) + (uint64_t)header->sizeofcmds;
    uint64_t pos = sizeof(*header), firstData = size;
    uint32_t segments = 0;
    struct dylinker_command *dylinker = NULL;
    bool entry = false, text = false, signedCommand = false;
    int flags = 0;
    // An existing TweakLoader load or 0x114514 placeholder (e.g. a guest
    // converted once already) is reused in place instead of inserting a
    // second loader command. Only the standard layout (name right after the
    // dylib_command, room for the TweakLoader path) is reusable.
    uint64_t loaderSlotOffset = 0;
    bool hasLoaderSlot = false;
    uint64_t tweakLoaderSize = dylibCommandSize(kSealLCTweakLoaderPath);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (pos > end || end - pos < sizeof(struct load_command)) return false;
        struct load_command *lc = (void*)((uint8_t*)base + pos);
        if (lc->cmdsize < sizeof(*lc) || lc->cmdsize % 8 || lc->cmdsize > end - pos) return false;
        switch (lc->cmd) {
            case LC_SEGMENT_64: {
                if (lc->cmdsize < sizeof(struct segment_command_64)) return false;
                struct segment_command_64 *s = (void*)lc;
                if (s->nsects > (lc->cmdsize - sizeof(*s)) / sizeof(struct section_64) ||
                    s->fileoff > size || s->filesize > size - s->fileoff) return false;
                if (i == 0 && (strncmp(s->segname, "__PAGEZERO", 16) != 0 || s->vmaddr != 0 ||
                               s->filesize != 0 || s->initprot != 0 || s->maxprot != 0 ||
                               s->nsects != 0 || s->vmsize != 0x100000000ULL)) return false;
                if (s->fileoff != 0 && s->filesize != 0 && s->fileoff < firstData) firstData = s->fileoff;
                struct section_64 *sections = (void*)(s + 1);
                for (uint32_t j = 0; j < s->nsects; j++) {
                    struct section_64 *section = sections + j;
                    uint32_t kind = section->flags & SECTION_TYPE;
                    if (kind == S_ZEROFILL || kind == S_GB_ZEROFILL || kind == S_THREAD_LOCAL_ZEROFILL) continue;
                    if (!section->size) continue;
                    if (section->offset < end || section->offset > size ||
                        section->size > size - section->offset) return false;
                    if (section->offset < firstData) firstData = section->offset;
                    if (!strncmp(s->segname, "__TEXT", 16) && !strncmp(section->sectname, "__text", 16)) text = true;
                }
                segments++;
                break;
            }
            case LC_ID_DYLIB: return false;
            case LC_LOAD_DYLINKER:
                if (dylinker || lc->cmdsize < sizeof(struct dylinker_command)) return false;
                dylinker = (void*)lc;
                break;
            case LC_MAIN:
                if (entry || lc->cmdsize < sizeof(struct entry_point_command)) return false;
                entry = true;
                break;
            case LC_ENCRYPTION_INFO:
            case LC_ENCRYPTION_INFO_64:
                if (lc->cmdsize < sizeof(struct encryption_info_command) ||
                    ((struct encryption_info_command*)lc)->cryptid != 0) return false;
                break;
            case LC_CODE_SIGNATURE:
                if (signedCommand || lc->cmdsize < sizeof(struct linkedit_data_command)) return false;
                signedCommand = true;
                break;
            case LC_LOAD_DYLIB:
            case LC_LOAD_WEAK_DYLIB:
            case LC_REEXPORT_DYLIB:
            case LC_LOAD_UPWARD_DYLIB: {
                const char *name = NULL;
                if (!dylibCommandName(lc, &name)) return false;
                if (lc->cmd == LC_LOAD_DYLIB && !hasLoaderSlot &&
                    lc->cmdsize >= tweakLoaderSize &&
                    ((struct dylib_command *)lc)->dylib.name.offset == sizeof(struct dylib_command) &&
                    strcmp(name, kSealLCTweakLoaderPath) == 0) {
                    hasLoaderSlot = true;
                    loaderSlotOffset = pos;
                }
                break;
            }
            case SEAL_LC_PLACEHOLDER_CMD: {
                const char *name = NULL;
                if (!hasLoaderSlot && lc->cmdsize >= tweakLoaderSize &&
                    dylibCommandName(lc, &name) &&
                    ((struct dylib_command *)lc)->dylib.name.offset == sizeof(struct dylib_command)) {
                    hasLoaderSlot = true;
                    loaderSlotOffset = pos;
                }
                break;
            }
            case LC_DYLD_CHAINED_FIXUPS:
                if (lc->cmdsize < sizeof(struct linkedit_data_command)) return false;
                break;
            case LC_SYMTAB:
                if (lc->cmdsize < sizeof(struct symtab_command)) return false;
                if (((struct symtab_command *)lc)->stroff & 7)
                    flags |= SealLCGuestConversionMisalignedLinkedit;
                break;
        }
        if (i == 0 && lc->cmd != LC_SEGMENT_64) return false;
        pos += lc->cmdsize;
    }
    if (pos != end || !entry || !text || !segments || firstData < end) return false;
    // Chained-fixups seg_count is compared against the total LC_SEGMENT_64
    // count, so it is checked in a second scan once segments are known.
    for (uint64_t scan = sizeof(*header); scan < end; ) {
        struct load_command *lc = (void*)((uint8_t*)base + scan);
        if (lc->cmd == LC_DYLD_CHAINED_FIXUPS) {
            uint32_t segCount = 0;
            if (chainedFixupsSegCount(base, size, (struct linkedit_data_command *)lc, &segCount) &&
                segCount != segments)
                flags |= SealLCGuestConversionSegCountMismatch;
        }
        scan += lc->cmdsize;
    }
    size_t nameLen = strlen(path);
    if (nameLen == 0 || nameLen > 255) return false;
    size_t idSize = sizeof(struct dylib_command) + rnd32((uint32_t)nameLen + 1, 8);
    // Space budget: padding between the load commands and the first file
    // data, minus the 16 bytes reserved for a future LC_CODE_SIGNATURE when
    // the slice has none. LC_ID_DYLIB is budgeted first (inserted when it
    // fits, otherwise the dylinker slot is reused); the loader command gets
    // whatever remains, so the two never double-count the same padding.
    uint64_t available = firstData - end;
    if (!signedCommand) available = available >= 16 ? available - 16 : 0;
    bool canInsert = available >= idSize;
    const char *loaderPath = mode == SealLCInjectionTweakLoader ? kSealLCTweakLoaderPath
                                                                : kSealLCPlaceholderPath;
    // The placeholder is budgeted (and inserted) at the full TweakLoader
    // command size, not its shorter libc++ path size.
    uint64_t loaderSize = (mode == SealLCInjectionNone || hasLoaderSlot)
                              ? 0 : tweakLoaderSize;
    uint64_t afterID = canInsert ? available - idSize : available;
    bool willInsertLoader = loaderSize > 0 && afterID >= loaderSize;
    if (mode == SealLCInjectionTweakLoader && !hasLoaderSlot && !willInsertLoader)
        flags |= SealLCGuestConversionNoSpaceForTweakLoader;
    if (!canInsert && (!dylinker || dylinker->cmdsize <= sizeof(struct dylib_command))) {
        return false;
    }
    uint64_t insertedBytes = (canInsert ? idSize : 0) + (willInsertLoader ? loaderSize : 0);
    if (insertedBytes > 0) {
        // Never overwrite hidden data in the load-command padding; the check
        // covers the whole area the new commands will occupy.
        for (uint64_t i = 0; i < insertedBytes; i++) if (((uint8_t*)base)[end + i]) return false;
    }
    if (!apply) {
        *outFlags = flags;
        return true;
    }
    // Literally convert an executable to a dylib
    if (header->magic == MH_MAGIC_64) {
        //assert(header->flags & MH_PIE);
        header->filetype = MH_DYLIB;
        header->flags |= MH_NO_REEXPORTED_DYLIBS;
        header->flags &= ~MH_PIE;
    }

    // Patch __PAGEZERO to map just a single zero page, fixing "out of address space"
    struct segment_command_64 *seg = (struct segment_command_64 *)imageHeaderPtr;
    assert(seg->cmd == LC_SEGMENT_64 || seg->cmd == LC_ID_DYLIB);
    if (seg->cmd == LC_SEGMENT_64 && seg->vmaddr == 0) {
        seg->vmaddr = 0x100000000 - 0x4000;
        seg->vmsize = 0x4000;
    }
    if (canInsert) insertDylibCommand(LC_ID_DYLIB, path, 0, header);
    else replaceDylinkerWithIDDylibCommand(dylinker, path);
    if (mode != SealLCInjectionNone) {
        if (hasLoaderSlot) {
            // The ID insertion shifted every existing command by idSize.
            uint64_t slotOffset = loaderSlotOffset + (canInsert ? idSize : 0);
            struct dylib_command *slot = (void*)((uint8_t*)base + slotOffset);
            slot->cmd = mode == SealLCInjectionTweakLoader ? LC_LOAD_DYLIB
                                                           : SEAL_LC_PLACEHOLDER_CMD;
            slot->dylib.compatibility_version = 0x10000;
            slot->dylib.current_version = 0x10000;
            slot->dylib.timestamp = 2;
            memset((uint8_t*)slot + sizeof(struct dylib_command), 0,
                   slot->cmdsize - sizeof(struct dylib_command));
            memcpy((uint8_t*)slot + sizeof(struct dylib_command), loaderPath, strlen(loaderPath));
        } else if (willInsertLoader) {
            insertDylibCommand(mode == SealLCInjectionTweakLoader ? LC_LOAD_DYLIB
                                                                  : SEAL_LC_PLACEHOLDER_CMD,
                               loaderPath, (uint32_t)tweakLoaderSize, header);
        }
        // No room for the loader command: TweakLoader mode already raised
        // NoSpaceForTweakLoader (caller falls back to manual dlopen); the
        // placeholder is simply skipped without an error.
    }
    // Invalidate duplicate dependency dylib commands (upstream #582): dyld
    // rejects images listing the same dependency path twice. The first
    // occurrence stays; later ones get an unknown command number.
    size_t depCount = 0;
    uint64_t depPos = sizeof(*header);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        struct load_command *lc = (void*)((uint8_t*)base + depPos);
        switch (lc->cmd) {
            case LC_LOAD_DYLIB:
            case LC_LOAD_WEAK_DYLIB:
            case LC_REEXPORT_DYLIB:
            case LC_LOAD_UPWARD_DYLIB: {
                const char *name = (const char *)lc +
                    ((struct dylib_command *)lc)->dylib.name.offset;
                bool duplicate = false;
                for (size_t j = 0; j < depCount; j++) {
                    if (strcmp(name, depPaths[j]) == 0) { duplicate = true; break; }
                }
                if (duplicate) lc->cmd = SEAL_LC_INVALIDATED_DUPLICATE_CMD;
                else if (depCount < SEAL_LC_DEP_PATH_CAPACITY) depPaths[depCount++] = name;
                break;
            }
            default:
                break;
        }
        depPos += lc->cmdsize;
    }
    *outFlags = flags;
    return true;
}

static bool mapRegularFile(NSURL *url, bool singleLink, uint64_t minSize,
                           int *fdOut, void **mapOut, size_t *sizeOut) {
    const char *path = url.fileSystemRepresentation;
    if (!path) return false;
    int fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat st = {0};
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || (singleLink && st.st_nlink != 1) ||
        st.st_size < 0 || (uint64_t)st.st_size < minSize || (uint64_t)st.st_size > SIZE_MAX) {
        close(fd); return false;
    }
    size_t size = (size_t)st.st_size;
    void *map = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) { close(fd); return false; }
    *fdOut = fd;
    *mapOut = map;
    *sizeOut = size;
    return true;
}

static bool convertGuestFile(NSURL *url, SealLCInjectionMode mode, int *outFlags) {
    const char *name = url.lastPathComponent.UTF8String;
    if (!name || !*name || strchr(name, '/')) return false;
    char filename[256] = {0};
    if (strlen(name) >= sizeof(filename)) return false;
    memcpy(filename, name, strlen(name));
    int fd = -1;
    void *map = NULL;
    size_t size = 0;
    if (!mapRegularFile(url, true, sizeof(struct mach_header_64), &fd, &map, &size))
        return false;
    // Allocated before the dry-run so an allocation failure can never leave
    // a fat file half-converted during the apply pass.
    const char **depPaths = malloc(SEAL_LC_DEP_PATH_CAPACITY * sizeof(char *));
    if (!depPaths) {
        munmap(map, size);
        close(fd);
        return false;
    }
    uint64_t offsets[64] = {0}, lengths[64] = {0};
    uint32_t count = 1;
    offsets[0] = 0; lengths[0] = size;
    bool ok = true;
    uint32_t magic = *(uint32_t*)map;
    if (magic == FAT_CIGAM || magic == FAT_CIGAM_64) {
        bool wide = magic == FAT_CIGAM_64;
        count = OSSwapBigToHostInt32(((struct fat_header*)map)->nfat_arch);
        size_t stride = wide ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
        if (count == 0 || count > 64 || count > (size - sizeof(struct fat_header))/stride) ok = false;
        for (uint32_t i = 0; ok && i < count; i++) {
            void *item = (uint8_t*)map + sizeof(struct fat_header) + i*stride;
            uint32_t cpu = OSSwapBigToHostInt32(((struct fat_arch*)item)->cputype);
            offsets[i] = wide ? OSSwapBigToHostInt64(((struct fat_arch_64*)item)->offset) : OSSwapBigToHostInt32(((struct fat_arch*)item)->offset);
            lengths[i] = wide ? OSSwapBigToHostInt64(((struct fat_arch_64*)item)->size) : OSSwapBigToHostInt32(((struct fat_arch*)item)->size);
            if (cpu != CPU_TYPE_ARM64 || offsets[i] % 8 || offsets[i] < sizeof(struct fat_header)+count*stride ||
                offsets[i] > size || lengths[i] > size-offsets[i] || lengths[i] < sizeof(struct mach_header_64)) ok = false;
            for (uint32_t j = 0; ok && j < i; j++) {
                if (offsets[i] < offsets[j]+lengths[j] && offsets[j] < offsets[i]+lengths[i]) ok = false;
            }
        }
    }
    int flags = 0;
    for (uint32_t i = 0; ok && i < count; i++) {
        int sliceFlags = 0;
        ok = convertSlice((uint8_t*)map + offsets[i], lengths[i], filename, mode, false, depPaths, &sliceFlags);
        if (ok) flags |= sliceFlags;
    }
    for (uint32_t i = 0; ok && i < count; i++) {
        int sliceFlags = 0;
        ok = convertSlice((uint8_t*)map + offsets[i], lengths[i], filename, mode, true, depPaths, &sliceFlags);
        if (ok) flags |= sliceFlags;
    }
    if (ok && msync(map, size, MS_SYNC)) ok = false;
    free(depPaths);
    munmap(map, size);
    close(fd);
    if (ok) *outFlags = flags;
    return ok;
}

BOOL SealLCConvertGuestExecutable(NSURL *url) {
    int flags = 0;
    return convertGuestFile(url, SealLCInjectionNone, &flags);
}

int SealLCConvertGuestExecutableWithInjection(NSURL *url, BOOL injectTweakLoader) {
    int flags = 0;
    SealLCInjectionMode mode = injectTweakLoader ? SealLCInjectionTweakLoader
                                                 : SealLCInjectionPlaceholder;
    if (!convertGuestFile(url, mode, &flags)) return -1;
    return flags;
}

BOOL SealLCFixupARM64eSlice(NSURL *url) {
    if (!url) return NO;
    int fd = -1;
    void *map = NULL;
    size_t size = 0;
    if (!mapRegularFile(url, false, sizeof(uint32_t), &fd, &map, &size)) return NO;
    bool ok = true, modified = false;
    uint32_t magic = *(uint32_t*)map;
    if (magic == FAT_CIGAM || magic == FAT_CIGAM_64) {
        bool wide = magic == FAT_CIGAM_64;
        size_t stride = wide ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
        uint32_t count = 0;
        if (size < sizeof(struct fat_header)) ok = false;
        else {
            count = OSSwapBigToHostInt32(((struct fat_header*)map)->nfat_arch);
            if (count == 0 || count > (size - sizeof(struct fat_header)) / stride) ok = false;
        }
        // Validate every arch entry and every arm64e candidate before
        // writing anything, so a malformed entry cannot leave a partial fix.
        for (uint32_t i = 0; ok && i < count; i++) {
            void *item = (uint8_t*)map + sizeof(struct fat_header) + i*stride;
            uint32_t cpu = OSSwapBigToHostInt32(((struct fat_arch*)item)->cputype);
            uint32_t subtype = OSSwapBigToHostInt32(((struct fat_arch*)item)->cpusubtype);
            uint64_t offset = wide ? OSSwapBigToHostInt64(((struct fat_arch_64*)item)->offset)
                                   : OSSwapBigToHostInt32(((struct fat_arch*)item)->offset);
            uint64_t length = wide ? OSSwapBigToHostInt64(((struct fat_arch_64*)item)->size)
                                   : OSSwapBigToHostInt32(((struct fat_arch*)item)->size);
            if (offset < sizeof(struct fat_header) + count * stride ||
                offset > size || length > size - offset) {
                ok = false;
            } else if (cpu == CPU_TYPE_ARM64 && subtype == CPU_SUBTYPE_ARM64E) {
                if (offset % 8 || length < sizeof(struct mach_header_64)) {
                    ok = false;
                } else {
                    struct mach_header_64 *slice = (void*)((uint8_t*)map + offset);
                    if (slice->magic != MH_MAGIC_64 || slice->cputype != CPU_TYPE_ARM64)
                        ok = false;
                }
            }
        }
        for (uint32_t i = 0; ok && i < count; i++) {
            void *item = (uint8_t*)map + sizeof(struct fat_header) + i*stride;
            uint32_t cpu = OSSwapBigToHostInt32(((struct fat_arch*)item)->cputype);
            uint32_t subtype = OSSwapBigToHostInt32(((struct fat_arch*)item)->cpusubtype);
            if (cpu != CPU_TYPE_ARM64 || subtype != CPU_SUBTYPE_ARM64E) continue;
            uint64_t offset = wide ? OSSwapBigToHostInt64(((struct fat_arch_64*)item)->offset)
                                   : OSSwapBigToHostInt32(((struct fat_arch*)item)->offset);
            struct mach_header_64 *slice = (void*)((uint8_t*)map + offset);
            slice->cpusubtype |= CPU_SUBTYPE_LIB64;
            ((struct fat_arch*)item)->cpusubtype = OSSwapHostToBigInt32((uint32_t)slice->cpusubtype);
            modified = true;
        }
    } else if (magic == MH_MAGIC_64) {
        if (size < sizeof(struct mach_header_64)) ok = false;
        else {
            struct mach_header_64 *header = map;
            if (header->cputype == CPU_TYPE_ARM64 && header->cpusubtype == CPU_SUBTYPE_ARM64E) {
                header->cpusubtype |= CPU_SUBTYPE_LIB64;
                modified = true;
            }
        }
    } else if (magic == MH_MAGIC || magic == MH_CIGAM || magic == MH_CIGAM_64) {
        // A parsed Mach-O without an arm64e slice: nothing to fix.
        if (size < sizeof(struct mach_header)) ok = false;
    } else {
        ok = false;
    }
    if (ok && modified && msync(map, size, MS_SYNC)) ok = false;
    munmap(map, size);
    close(fd);
    return ok;
}
