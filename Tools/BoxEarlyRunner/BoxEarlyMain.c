#include "BoxEarlyMain.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/vm_prot.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
extern char **environ;
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static int fail(char *error, size_t size, const char *message) {
    if (error && size) snprintf(error, size, "%s", message);
    return -1;
}

// Resolve the exact image, not the most recently added dyld image: dependency
// constructors may load additional libraries. Validate the live code range.
int BoxExecutePreparedMain(const char *path, uint64_t entryOffset, int32_t *result,
                           char *error, size_t errorSize) {
    if (!path || !result || entryOffset == 0 || (entryOffset & 3))
        return fail(error, errorSize, "Invalid prepared entry.");
    char expected[PATH_MAX];
    if (!realpath(path, expected)) return fail(error, errorSize, "Invalid image path.");
    void *handle = dlopen(expected, RTLD_NOW | RTLD_GLOBAL | RTLD_FIRST);
    if (!handle) {
        const char *message = dlerror();
        return fail(error, errorSize, message ? message : "iOS refused native image.");
    }
    // Do not dlclose: native initializers and runtime registrations may persist.
    const struct mach_header_64 *header = NULL;
    for (uint32_t i = 0, count = _dyld_image_count(); i < count; ++i) {
        const char *name = _dyld_get_image_name(i);
        char resolved[PATH_MAX];
        if (name && realpath(name, resolved) && strcmp(resolved, expected) == 0) {
            if (header) return fail(error, errorSize, "Ambiguous loaded image.");
            header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        }
    }
    if (!header || header->magic != MH_MAGIC_64 || header->filetype != MH_DYLIB ||
        header->sizeofcmds > 16 * 1024 * 1024 || header->ncmds > 65536)
        return fail(error, errorSize, "Loaded image header mismatch.");
    const uint8_t *cursor = (const uint8_t *)(header + 1);
    size_t remaining = header->sizeofcmds;
    int executable = 0;
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        if (remaining < sizeof(struct load_command)) return fail(error, errorSize, "Truncated load commands.");
        const struct load_command *cmd = (const struct load_command *)cursor;
        if (cmd->cmdsize < sizeof(*cmd) || cmd->cmdsize > remaining || (cmd->cmdsize & 7))
            return fail(error, errorSize, "Malformed load command.");
        if (cmd->cmd == LC_SEGMENT_64) {
            if (cmd->cmdsize < sizeof(struct segment_command_64)) return fail(error, errorSize, "Invalid segment.");
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (seg->nsects > (cmd->cmdsize - sizeof(*seg)) / sizeof(struct section_64))
                return fail(error, errorSize, "Invalid sections.");
            if (strncmp(seg->segname, "__TEXT", 16) == 0 && seg->fileoff == 0 &&
                (seg->initprot & VM_PROT_EXECUTE)) {
                const struct section_64 *sections = (const struct section_64 *)(seg + 1);
                for (uint32_t j = 0; j < seg->nsects; ++j) {
                    const struct section_64 *sec = &sections[j];
                    if ((sec->flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)) &&
                        sec->addr >= seg->vmaddr && sec->addr - seg->vmaddr == sec->offset &&
                        entryOffset >= sec->offset && entryOffset - sec->offset < sec->size &&
                        sec->size - (entryOffset - sec->offset) >= 4 &&
                        entryOffset < seg->filesize && seg->filesize - entryOffset >= 4)
                        executable = 1;
                }
            }
        }
        remaining -= cmd->cmdsize;
        cursor += cmd->cmdsize;
    }
    if (!executable || entryOffset > UINTPTR_MAX - (uintptr_t)header)
        return fail(error, errorSize, "Entry is not in mapped executable code.");
    void *address = (void *)((uintptr_t)header + entryOffset);
    Dl_info origin;
    if (!dladdr(address, &origin) || origin.dli_fbase != (const void *)header)
        return fail(error, errorSize, "Entry image provenance mismatch.");
    typedef int (*GuestMain)(int, char **, char **);
#if __has_feature(ptrauth_calls)
    GuestMain mainEntry = (GuestMain)ptrauth_sign_unauthenticated(address, ptrauth_key_function_pointer, 0);
#else
    GuestMain mainEntry = (GuestMain)address;
#endif
    char *arg0 = strdup(expected);
    if (!arg0) return fail(error, errorSize, "Cannot allocate Guest argv.");
    char *argv[] = {arg0, NULL};
    // Only pass the prepared process environment, not Seal host memory.
    *result = mainEntry(1, argv, environ);
    free(arg0);
    return 0;
}
