#include "RuntimeProbe.h"
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <libkern/OSCacheControl.h>
#endif

int seal_box_test_external_plugin(void) {
    char expected[64];
    snprintf(expected, sizeof(expected), "seal-box-test:%ld", (long)getpid());
    const char *actual = getenv("SEAL_BOX_TEST_EXTERNAL_TWEAK");
    return actual && strcmp(expected, actual) == 0;
}

/* Result 0 = fixed function returned 42; 1 = allocation failed;
 * 2 = executable protection denied; 3 = unexpected result; 4 = unsupported CPU.
 * This observes the ordinary mapping/protection path; it is not a general JIT
 * entitlement check, and deliberately does not try to bypass a denial. */
int seal_box_test_jit(int *system_error) {
    if (system_error) *system_error = 0;
#if defined(__aarch64__) || defined(__arm64__)
    const uint32_t instructions[] = {0x52800540u, 0xd65f03c0u}; /* mov w0, #42; ret */
#elif defined(__x86_64__)
    const unsigned char instructions[] = {0xb8, 42, 0, 0, 0, 0xc3};
#else
    return 4;
#endif
#if defined(__aarch64__) || defined(__arm64__) || defined(__x86_64__)
    const long page = sysconf(_SC_PAGESIZE);
    if (page <= 0) return 1;
    void *memory = mmap(NULL, (size_t)page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (memory == MAP_FAILED) {
        if (system_error) *system_error = errno;
        return 1;
    }
    memcpy(memory, instructions, sizeof(instructions));
#if defined(__APPLE__)
    sys_icache_invalidate(memory, sizeof(instructions));
#else
    __builtin___clear_cache((char *)memory, (char *)memory + sizeof(instructions));
#endif
    if (mprotect(memory, (size_t)page, PROT_READ | PROT_EXEC) != 0) {
        if (system_error) *system_error = errno;
        munmap(memory, (size_t)page);
        return 2;
    }
    int value = ((int (*)(void))memory)();
    munmap(memory, (size_t)page);
    return value == 42 ? 0 : 3;
#endif
}
