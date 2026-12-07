#ifndef SEAL_BOX_INTERPRETER_H
#define SEAL_BOX_INTERPRETER_H
#include <stdint.h>
#include <stddef.h>
int BoxInterpretMachO(const char *path, uint64_t sliceOffset, uint64_t sliceSize,
                     uint64_t *returnValue, char *error, size_t errorSize);
#endif
