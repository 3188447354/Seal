#include "BoxInterpreter.h"
#include <unicorn/unicorn.h>
#include <unicorn/arm64.h>
#include <mach-o/loader.h>
#include <mach/machine.h>
#include <mach/vm_prot.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

#define BOX_MAX_IMAGE (128ULL * 1024 * 1024)
#define BOX_STACK_SIZE (1024ULL * 1024)
#define BOX_STACK 0x700000000000ULL
#define BOX_STOP 0x700001000000ULL
#define BOX_LIMIT 2000000
static int read_exact(int fd, void *buffer, size_t count, uint64_t offset) {
    unsigned char *p = buffer;
    while (count) {
        ssize_t n = pread(fd, p, count, (off_t)offset);
        if (n <= 0) return 0;
        p += n; count -= (size_t)n; offset += (uint64_t)n;
    }
    return 1;
}
static void guest_interrupt(uc_engine *uc, uint32_t number, void *context) {
    (void)number;
    *(int *)context = 1;
    uc_emu_stop(uc);
}
int BoxInterpretMachO(const char *path, uint64_t off, uint64_t size,
                     uint64_t *value, char *error, size_t cap) {
    if (!path || !value || !error || !cap) return -1;
    int fd = -1, result = -1, interrupted = 0;
    uc_engine *uc = NULL;
    unsigned char *commands = NULL, *chunk = NULL;
    struct stat st;
    struct mach_header_64 h;
    uint64_t entryoff = 0, entry = 0, mapped = 0;
    int entries = 0, entry_found = 0;
    size_t page = 0;
    uc_hook hook = 0;
    uc_err code;
#define FAIL(...) do { snprintf(error, cap, __VA_ARGS__); goto done; } while (0)
#define UC(expr) do { code = (expr); if (code != UC_ERR_OK) FAIL("%s: %s", #expr, uc_strerror(code)); } while (0)
    fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size < 0 ||
        off > (uint64_t)st.st_size || size > (uint64_t)st.st_size-off ||
        size < sizeof h || !read_exact(fd, &h, sizeof h, off))
        FAIL("Unreadable Mach-O slice");
    if (h.magic != MH_MAGIC_64 || h.cputype != CPU_TYPE_ARM64 ||
        ((uint32_t)h.cpusubtype & 0x00ffffffU) > 1 || h.filetype != MH_EXECUTE ||
        h.sizeofcmds > 8*1024*1024 || h.sizeofcmds > size-sizeof h ||
        h.ncmds > h.sizeofcmds/8) FAIL("Unsupported Mach-O header/ABI");
    commands = malloc(h.sizeofcmds ? h.sizeofcmds : 1);
    chunk = malloc(65536);
    if (!commands || !chunk || !read_exact(fd, commands, h.sizeofcmds, off+sizeof h))
        FAIL("Cannot read load commands");
    // Fail closed: no dynamic linking, Objective-C runtime, syscalls, PAC or host API bridge yet.
    size_t pos=0;
    for (uint32_t n=0;n<h.ncmds;n++) {
        struct load_command cmd;
        if (pos > h.sizeofcmds || h.sizeofcmds-pos < sizeof cmd) FAIL("Truncated command");
        memcpy(&cmd, commands+pos, sizeof cmd);
        if (cmd.cmdsize < sizeof cmd || cmd.cmdsize%4 || cmd.cmdsize > h.sizeofcmds-pos)
            FAIL("Invalid command size");
        if (cmd.cmd == LC_MAIN) {
            struct entry_point_command main;
            if (cmd.cmdsize < sizeof main) FAIL("Invalid LC_MAIN");
            memcpy(&main, commands+pos, sizeof main);
            entryoff=main.entryoff; entries++;
            if (main.stacksize > BOX_STACK_SIZE) FAIL("Stack request exceeds limit");
        } else if (cmd.cmd == LC_LOAD_DYLIB || cmd.cmd == LC_LOAD_WEAK_DYLIB ||
                   cmd.cmd == LC_REEXPORT_DYLIB || cmd.cmd == LC_LOAD_UPWARD_DYLIB ||
                   cmd.cmd == LC_LAZY_LOAD_DYLIB || cmd.cmd == LC_DYLD_CHAINED_FIXUPS ||
                   cmd.cmd == LC_THREAD || cmd.cmd == LC_UNIXTHREAD) {
            FAIL("Dynamic linking or alternate entry ABI is not supported");
        } else if (cmd.cmd == LC_DYLD_INFO || cmd.cmd == LC_DYLD_INFO_ONLY) {
            struct dyld_info_command info;
            if (cmd.cmdsize < sizeof info) FAIL("Invalid dyld info");
            memcpy(&info, commands+pos, sizeof info);
            if (info.rebase_size || info.bind_size || info.weak_bind_size || info.lazy_bind_size)
                FAIL("Dynamic fixups are not supported");
        } else if (cmd.cmd == LC_ENCRYPTION_INFO || cmd.cmd == LC_ENCRYPTION_INFO_64) {
            struct encryption_info_command info;
            if (cmd.cmdsize < sizeof info) FAIL("Invalid encryption command");
            memcpy(&info, commands+pos, sizeof info);
            if (info.cryptid) FAIL("Encrypted image");
        }
        pos += cmd.cmdsize;
    }
    if (pos != h.sizeofcmds || entries != 1 || entryoff >= size) FAIL("Missing or invalid LC_MAIN");
    UC(uc_open(UC_ARCH_ARM64, UC_MODE_ARM, &uc));
    UC(uc_query(uc, UC_QUERY_PAGE_SIZE, &page));
    if (!page || (page & (page-1))) FAIL("Invalid emulator page size");
    pos=0;
    for (uint32_t n=0;n<h.ncmds;n++) {
        struct load_command cmd;
        memcpy(&cmd, commands+pos, sizeof cmd);
        if (cmd.cmd == LC_SEGMENT_64) {
            struct segment_command_64 seg;
            if (cmd.cmdsize < sizeof seg) FAIL("Invalid segment");
            memcpy(&seg, commands+pos, sizeof seg);
            if (seg.nsects > (cmd.cmdsize-sizeof seg)/sizeof(struct section_64)) FAIL("Invalid sections");
            if (seg.filesize > seg.vmsize || seg.fileoff > size || seg.filesize > size-seg.fileoff)
                FAIL("Segment file range invalid");
            if (seg.vmsize && strncmp(seg.segname,"__PAGEZERO",16)) {
                if (seg.vmaddr%page || seg.vmsize > BOX_MAX_IMAGE ||
                    seg.vmaddr >= BOX_STACK || seg.vmsize > BOX_STACK-seg.vmaddr)
                    FAIL("Guest address range invalid");
                uint64_t rounded=(seg.vmsize+page-1)&~((uint64_t)page-1);
                if (rounded > BOX_MAX_IMAGE-mapped || rounded > BOX_STACK-seg.vmaddr)
                    FAIL("Guest image exceeds memory budget");
                if (seg.initprot & ~(VM_PROT_READ|VM_PROT_WRITE|VM_PROT_EXECUTE))
                    FAIL("Invalid segment permissions");
                if ((seg.initprot & VM_PROT_WRITE) && (seg.initprot & VM_PROT_EXECUTE))
                    FAIL("Writable executable segment not supported");
                // Only emulator virtual memory is mapped; no native executable pages.
                UC(uc_mem_map(uc,seg.vmaddr,rounded,UC_PROT_READ|UC_PROT_WRITE));
                mapped+=rounded;
                for (uint64_t copied=0;copied<seg.filesize;) {
                    size_t length=(size_t)(seg.filesize-copied>65536?65536:seg.filesize-copied);
                    if (!read_exact(fd,chunk,length,off+seg.fileoff+copied)) FAIL("Segment read failed");
                    UC(uc_mem_write(uc,seg.vmaddr+copied,chunk,length));
                    copied+=length;
                }
                uint32_t prot=0;
                if (seg.initprot&VM_PROT_READ) prot|=UC_PROT_READ;
                if (seg.initprot&VM_PROT_WRITE) prot|=UC_PROT_WRITE;
                if (seg.initprot&VM_PROT_EXECUTE) prot|=UC_PROT_EXEC;
                UC(uc_mem_protect(uc,seg.vmaddr,rounded,prot));
                if ((seg.initprot&VM_PROT_EXECUTE) && entryoff>=seg.fileoff && entryoff-seg.fileoff<seg.filesize) {
                    entry=seg.vmaddr+entryoff-seg.fileoff;
                    entry_found++;
                }
            } else if (seg.filesize) FAIL("Invalid unmapped segment");
        }
        pos+=cmd.cmdsize;
    }
    if (entry_found!=1 || entry%4) FAIL("LC_MAIN not in executable segment");
    UC(uc_mem_map(uc,BOX_STACK,BOX_STACK_SIZE,UC_PROT_READ|UC_PROT_WRITE));
    uint64_t sp=BOX_STACK+BOX_STACK_SIZE-32, lr=BOX_STOP, zero=0;
    UC(uc_reg_write(uc,UC_ARM64_REG_SP,&sp));
    UC(uc_reg_write(uc,UC_ARM64_REG_X30,&lr));
    UC(uc_reg_write(uc,UC_ARM64_REG_X0,&zero));
    UC(uc_reg_write(uc,UC_ARM64_REG_X1,&zero));
    UC(uc_reg_write(uc,UC_ARM64_REG_X2,&zero));
    UC(uc_reg_write(uc,UC_ARM64_REG_X3,&zero));
    UC(uc_hook_add(uc,&hook,UC_HOOK_INTR,(void *)guest_interrupt,&interrupted,1,0));
    code=uc_emu_start(uc,entry,BOX_STOP,1000000,BOX_LIMIT);
    if (interrupted) FAIL("Guest interrupt/system call is unsupported");
    if (code!=UC_ERR_OK) FAIL("Guest execution stopped: %s",uc_strerror(code));
    uint64_t pc=0;
    UC(uc_reg_read(uc,UC_ARM64_REG_PC,&pc));
    if (pc!=BOX_STOP) FAIL("Guest instruction/time budget exhausted");
    UC(uc_reg_read(uc,UC_ARM64_REG_X0,value));
    error[0]=0; result=0;
done:
    if (uc) uc_close(uc);
    free(commands); free(chunk);
    if (fd>=0) close(fd);
    return result;
#undef UC
#undef FAIL
}
