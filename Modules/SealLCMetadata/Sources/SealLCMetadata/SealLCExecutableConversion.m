// Adapted from upstream/LiveContainer/LiveContainer/LCMachOUtils.m.
// AGPL-3.0; original contributors retain copyright.
// Reuses LCPatchExecSlice's executable conversion and LC_ID_DYLIB helpers.
// No tweak injection, private validation hooks or executable memory mapping.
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
#include <string.h>
#include <assert.h>
#include <limits.h>

static uint32_t rnd32(uint32_t v, uint32_t r) {
    r--;
    return (v + r) & ~r;
}

static void insertDylibCommand(uint32_t cmd, const char *path, struct mach_header_64 *header) {
    const char *name = cmd==LC_ID_DYLIB ? basename((char *)path) : path;
    struct dylib_command *dylib;
    size_t cmdsize = sizeof(struct dylib_command) + rnd32((uint32_t)strlen(name) + 1, 8);
    if (cmd == LC_ID_DYLIB) {
        // Make this the first load command on the list (like dylibify does), or some UE3 games may break
        dylib = (struct dylib_command *)(sizeof(struct mach_header_64) + (uintptr_t)header);
        memmove((void *)((uintptr_t)dylib + cmdsize), (void *)dylib, header->sizeofcmds);
        bzero(dylib, cmdsize);
    } else {
        dylib = (struct dylib_command *)(sizeof(struct mach_header_64) + (void *)header+header->sizeofcmds);
    }
    dylib->cmd = cmd;
    dylib->cmdsize = cmdsize;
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

static bool convertSlice(void *base, uint64_t size, const char *path, bool apply) {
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
        }
        if (i == 0 && lc->cmd != LC_SEGMENT_64) return false;
        pos += lc->cmdsize;
    }
    if (pos != end || !entry || !text || !segments || firstData < end) return false;
    size_t nameLen = strlen(path);
    if (nameLen == 0 || nameLen > 255) return false;
    size_t idSize = sizeof(struct dylib_command) + rnd32((uint32_t)nameLen + 1, 8);
    uint64_t available = firstData - end;
    if (!signedCommand) available = available >= 16 ? available - 16 : 0;
    bool canInsert = available >= idSize;
    if (canInsert) {
        // Never overwrite hidden data in the load-command padding.
        for (size_t i = 0; i < idSize; i++) if (((uint8_t*)base)[end + i]) return false;
    } else if (!dylinker || dylinker->cmdsize <= sizeof(struct dylib_command)) {
        return false;
    }
    if (!apply) return true;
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
    if (canInsert) insertDylibCommand(LC_ID_DYLIB, path, header);
    else replaceDylinkerWithIDDylibCommand(dylinker, path);
    return true;
}

BOOL SealLCConvertGuestExecutable(NSURL *url) {
    const char *name = url.lastPathComponent.UTF8String;
    if (!name || !*name || strchr(name, '/')) return NO;
    char filename[256] = {0};
    if (strlen(name) >= sizeof(filename)) return NO;
    memcpy(filename, name, strlen(name));
    int fd = open(url.fileSystemRepresentation, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return NO;
    struct stat st = {0};
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
        st.st_size < sizeof(struct mach_header_64) || (uint64_t)st.st_size > SIZE_MAX) {
        close(fd); return NO;
    }
    size_t size = (size_t)st.st_size;
    void *map = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) { close(fd); return NO; }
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
    for (uint32_t i = 0; ok && i < count; i++)
        ok = convertSlice((uint8_t*)map + offsets[i], lengths[i], filename, false);
    for (uint32_t i = 0; ok && i < count; i++)
        ok = convertSlice((uint8_t*)map + offsets[i], lengths[i], filename, true);
    if (ok && msync(map, size, MS_SYNC)) ok = false;
    munmap(map, size);
    close(fd);
    return ok;
}
