// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
// Guest-extension hooks (LivePlugIn) are not ported in phase 1.
#import <Foundation/Foundation.h>

void swizzle(Class class, SEL originalAction, SEL swizzledAction);
bool performHookDyldApi(const char *functionName, uint32_t adrpOffset, void **origFunction, void *hookFunction);

void NUDGuestHooksInit(void);
void SecItemGuestHooksInit(void);
void SecTaskGuestHooksInit(void);
void DyldHooksInit(bool hideLiveContainer, bool hookDlopen, uint32_t spoofSDKVersion);
void NSFMGuestHooksInit(void);
void NSFMGuestExtensionHooksInit(NSString *parentContainerPath);
void NSURLSCGuestHooksInit(void);
/// Drop cached CFPrefs sources for a domain so later accesses re-run the
/// CFPrefsPlistSource hook instead of reusing a source created with the
/// real host container path (box.error / return-to-host writes).
void BoxPurgeCachedPrefsSourcesForDomain(NSString *domain);
/// Restore the host ~/Library/Cookies directory if a guest WebKit hook
/// replaced it with a symlink into the guest container.
void BoxRestoreHostCookiesDirectory(void);
void initDead10ccFix(void);
void IDFVHookInit(NSUUID *uuid);

@interface NSBundle (LiveContainer)
- (instancetype)initWithPathForMainBundle:(NSString *)path;
@end

extern uint32_t appMainImageIndex;
extern void *appExecutableHandle;
extern bool tweakLoaderLoaded;
void *getGuestAppHeader(void);
void *getDSCAddr(void);
void *getCachedSymbol(NSString *symbolName, struct mach_header_64 *header);
void saveCachedSymbol(NSString *symbolName, struct mach_header_64 *header, uint64_t offset);
void *dlopen_nolock(const char *path, int mode);
void bypass_linkedit_checks(void (^block)(void));

static void hook_do_nothing(void) {}
