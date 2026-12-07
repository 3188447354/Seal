#ifndef BOX_EARLY_MAIN_H
#define BOX_EARLY_MAIN_H
#include <stdint.h>
#include <stddef.h>
int BoxExecutePreparedMain(const char *path, uint64_t entryOffset, int32_t *result,
                           char *error, size_t errorSize);
#endif
