#include "RuntimeProbe.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    if (argc != 2) return 64;
    unsetenv("SEAL_BOX_TEST_EXTERNAL_TWEAK");
    if (seal_box_test_external_plugin()) return 1;
    puts("PASS: external plugin marker absent before load");
    void *handle = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!handle) { fprintf(stderr, "%s\n", dlerror()); return 2; }
    if (!seal_box_test_external_plugin()) return 3;
    puts("PASS: actual constructor marker in current process");
    dlclose(handle);
    unsetenv("SEAL_BOX_TEST_EXTERNAL_TWEAK");
    int error = 0;
    int result = seal_box_test_jit(&error);
    if (result) { fprintf(stderr, "Local JIT probe status=%d errno=%d\n", result, error); return 4; }
    puts("PASS: local generated function returned 42 (not iOS verification)");
    return 0;
}
