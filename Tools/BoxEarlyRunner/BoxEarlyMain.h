#ifndef BOX_EARLY_MAIN_H
#define BOX_EARLY_MAIN_H
#include <stdint.h>
#include <stddef.h>
int BoxExecutePreparedMain(const char *path, uint64_t entryOffset, int32_t *result,
                           char *error, size_t errorSize);
// Process-local Foundation identity; does not modify OS signing identity.
int BoxInstallGuestFoundation(const char *bundlePath, const char *containerPath,
                              const char *bundleID, char *error, size_t errorSize);
int BoxGuestCFMainBundleMatches(void);
int BoxCanStartGuestMain(void);
#endif
