#ifndef SEAL_BOX_INTERPRETER_H
#define SEAL_BOX_INTERPRETER_H
#include <stdint.h>
#include <stddef.h>
// Dependency slots retain Mach-O dylib ordinal order. -1 is an explicitly
// recognized libSystem import, -2 is a missing weak dependency.
typedef struct {
    const char *path;
    uint64_t sliceOffset, sliceSize;
    const int32_t *dependencies;
    size_t dependencyCount;
} BoxImageInput;
int BoxInterpretImages(const BoxImageInput *images, size_t count,
                       uint64_t *returnValue, char *error, size_t errorSize);
#endif
