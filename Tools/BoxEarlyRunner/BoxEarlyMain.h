#ifndef BOX_EARLY_MAIN_H
#define BOX_EARLY_MAIN_H
#include <stdint.h>
#include <stddef.h>
int BoxExecutePreparedMain(const char *path, uint64_t entryOffset, int32_t *result,
                           char *error, size_t errorSize);
// Process-local Foundation identity; does not modify OS signing identity.
int BoxInstallGuestFoundation(const char *bundlePath, const char *containerPath,
                              const char *bundleID, char *error, size_t errorSize);
// Explicit CoreFoundation guest bundle, not a system main-bundle override.
#ifdef __OBJC__
#include <CoreFoundation/CoreFoundation.h>
CFBundleRef BoxCopyGuestCFBundle(void) CF_RETURNS_RETAINED;
// Explicit container preferences for cooperating native modules only.
// Persistent values only; registration defaults are not CF preferences.
CFPropertyListRef BoxCopyGuestPreference(CFStringRef key) CF_RETURNS_RETAINED;
Boolean BoxSetGuestPreference(CFStringRef key, CFPropertyListRef value);
// Atomic multi-key transaction; removals win when a key appears in both.
Boolean BoxSetGuestPreferences(CFDictionaryRef values, CFArrayRef removals);
#endif
int BoxGuestCFMainBundleMatches(void);
int BoxCanStartGuestMain(void);
#endif
