/* Standalone test dylib. It changes only its own process's test marker. */
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
__attribute__((constructor)) static void box_fixture_loaded(void) {
    char marker[64];
    snprintf(marker, sizeof(marker), "seal-box-test:%ld", (long)getpid());
    setenv("SEAL_BOX_TEST_EXTERNAL_TWEAK", marker, 1);
}
