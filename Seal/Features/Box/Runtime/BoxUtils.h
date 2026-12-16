// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
#import <Foundation/Foundation.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <os/lock.h>
#define PrivClass(name) ((Class)objc_lookUpClass(#name))

const char **_CFGetProgname(void);
const char **_CFGetProcessPath(void);
int _NSGetExecutablePath(char* buf, uint32_t* bufsize);
int csops_audittoken(pid_t pid, unsigned int ops, void * useraddr, size_t usersize, audit_token_t * token);
#define CS_DEBUGGED 0x10000000
int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
void os_unfair_recursive_lock_lock_with_options(void* lock, uint32_t options);
void os_unfair_recursive_lock_unlock(void* lock);
bool os_unfair_recursive_lock_trylock(void* lock);
bool os_unfair_recursive_lock_tryunlock4objc(void* lock);

struct dyld_all_image_infos *_alt_dyld_get_all_image_infos(void);
void *getDyldBase(void);
kern_return_t builtin_vm_protect(mach_port_name_t task, mach_vm_address_t address, mach_vm_size_t size, boolean_t set_max, vm_prot_t new_prot);
void *jitless_hook_dlopen(const char *path, int mode);

uint64_t aarch64_get_tbnz_jump_address(uint32_t instruction, uint64_t pc);
uint64_t aarch64_emulate_adrp(uint32_t instruction, uint64_t pc);
bool aarch64_emulate_add_imm(uint32_t instruction, uint32_t *dst, uint32_t *src, uint32_t *imm);
uint64_t aarch64_emulate_adrp_add(uint32_t instruction, uint32_t addInstruction, uint64_t pc);
uint64_t aarch64_emulate_adrp_ldr(uint32_t instruction, uint32_t ldrInstruction, uint64_t pc);

// Swizzling the same pair twice exchanges the implementations back and
// silently uninstalls the hook, so each (class, original, swizzled) triple
// is installed at most once per translation unit. Missing class/methods
// are a logged no-op instead of method_exchangeImplementations(NULL, ...).
static inline BOOL BoxSwizzleOnce(Class class, SEL originalAction, SEL swizzledAction, BOOL isClassMethod) {
    if (!class || !originalAction || !swizzledAction) {
        NSLog(@"[Box] swizzle skipped: nil class/selector");
        return NO;
    }
    static NSMutableSet<NSString *> *installed;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ installed = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"%p|%s|%s|%d",
                     (void *)class, sel_getName(originalAction),
                     sel_getName(swizzledAction), isClassMethod];
    @synchronized (installed) {
        if ([installed containsObject:key]) {
            return NO;
        }
        Method original = isClassMethod ? class_getClassMethod(class, originalAction)
                                        : class_getInstanceMethod(class, originalAction);
        Method swizzled = isClassMethod ? class_getClassMethod(class, swizzledAction)
                                        : class_getInstanceMethod(class, swizzledAction);
        if (!original || !swizzled) {
            NSLog(@"[Box] swizzle skipped: %@ %s/%s not found",
                  NSStringFromClass(class), sel_getName(originalAction),
                  sel_getName(swizzledAction));
            return NO;
        }
        [installed addObject:key];
        method_exchangeImplementations(original, swizzled);
        return YES;
    }
}

static inline void swizzle(Class class, SEL originalAction, SEL swizzledAction) {
    BoxSwizzleOnce(class, originalAction, swizzledAction, NO);
}

static inline void swizzleClassMethod(Class class, SEL originalAction, SEL swizzledAction) {
    BoxSwizzleOnce(class, originalAction, swizzledAction, YES);
}

@interface NSUserDefaults(LiveContainer)
+ (instancetype)boxHostDefaults;
+ (NSBundle *)boxHostBundle;
+ (NSDictionary *)boxGuestAppInfo;
+ (NSDictionary *)boxGuestContainerInfo;
+ (NSString *)boxGuestAppIdValue;
+ (NSString *)boxLaunchURLValue;
@end

@interface NSDictionary(lc)
- (BOOL)writeBinToFile:(NSString *)path atomically:(BOOL)useAuxiliaryFile;
@end
