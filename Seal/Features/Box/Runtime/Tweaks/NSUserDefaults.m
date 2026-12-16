// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
//
//  NSUserDefaults.m
//  LiveContainer
//
//  Created by s s on 2024/11/29.
//

#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "BoxUtils.h"
#import "litehook.h"
#include "Tweaks.h"
@import ObjectiveC;
@import MachO;

BOOL hook_return_false(void) {
    return NO;
}

void swizzle2(Class class, SEL originalAction, Class class2, SEL swizzledAction) {
    if(!class || !class2) {
        NSLog(@"[Box] swizzle2 skipped: nil class");
        return;
    }
    Method m1 = class_getInstanceMethod(class2, swizzledAction);
    Method original = class_getInstanceMethod(class, originalAction);
    if(!m1 || !original) {
        NSLog(@"[Box] swizzle2 skipped: method not found");
        return;
    }
    class_addMethod(class, swizzledAction, method_getImplementation(m1), method_getTypeEncoding(m1));
    Method added = class_getInstanceMethod(class, swizzledAction);
    if(!added) {
        NSLog(@"[Box] swizzle2 skipped: could not add hook method");
        return;
    }
    method_exchangeImplementations(original, added);
}

extern NSString *boxHostBundleIdValue;

// A CFPrefs source created before the hook was installed (or by the
// host-domain bypass write) keeps the real host containerPath and is
// reused without re-running the hook, letting the guest read/write
// Seal's real preferences. Drop cached sources naming the domain.
void BoxPurgeCachedPrefsSourcesForDomain(NSString *domain) {
    if(!domain.length) return;
    Class CFXPreferencesClass = NSClassFromString(@"_CFXPreferences");
    if(!CFXPreferencesClass) return;
    id preferences = [CFXPreferencesClass copyDefaultPreferences];
    Ivar sourcesIvar = class_getInstanceVariable(CFXPreferencesClass, "_sources");
    if(!preferences || !sourcesIvar) return;
    id sources = object_getIvar(preferences, sourcesIvar);
    if(![sources isKindOfClass:NSMutableDictionary.class]) return;
    NSMutableArray *staleKeys = [NSMutableArray array];
    for(id key in [(NSDictionary *)sources allKeys]) {
        if([key isKindOfClass:NSString.class] &&
           [(NSString *)key containsString:domain]) {
            [staleKeys addObject:key];
        }
    }
    for(id key in staleKeys) {
        [(NSMutableDictionary *)sources removeObjectForKey:key];
    }
}

NSURL* appContainerURL = 0;
NSString* appContainerPath = 0;

static void BoxNUDGuestHooksInitOnce(void);

void NUDGuestHooksInit(void) {
    // Installing twice would exchange the swizzled implementations back.
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        BoxNUDGuestHooksInitOnce();
    });
}

static void BoxNUDGuestHooksInitOnce(void) {
    const char *home = getenv("HOME");
    appContainerPath = home ? [NSString stringWithUTF8String:home] : NSHomeDirectory();
    if(!appContainerPath.length) {
        appContainerPath = @"/";
    }
    appContainerURL = [NSURL fileURLWithPath:appContainerPath];
    
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    // fix for macOS host
    Method sharedMethod = class_getInstanceMethod(NSClassFromString(@"CFPrefsPlistSource"), @selector(_isSharedInTheiOSSimulator));
    if(sharedMethod) {
        method_setImplementation(sharedMethod, (IMP)hook_return_false);
    }
#endif

    Class CFPrefsPlistSourceClass = NSClassFromString(@"CFPrefsPlistSource");

    swizzle2(CFPrefsPlistSourceClass, @selector(initWithDomain:user:byHost:containerPath:containingPreferences:), CFPrefsPlistSource2.class, @selector(hook_initWithDomain:user:byHost:containerPath:containingPreferences:));
#pragma clang diagnostic pop
    
    Class CFXPreferencesClass = NSClassFromString(@"_CFXPreferences");
    id defaultPreferences = CFXPreferencesClass ? [CFXPreferencesClass copyDefaultPreferences] : nil;
    Ivar sourcesIvar = CFXPreferencesClass ? class_getInstanceVariable(CFXPreferencesClass, "_sources") : NULL;
    id sourcesValue = (defaultPreferences && sourcesIvar)
        ? object_getIvar(defaultPreferences, sourcesIvar) : nil;
    if([sourcesValue isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary* sources = sourcesValue;
        [sources removeObjectForKey:@"C/A//B/L"];
        [sources removeObjectForKey:@"C/C//*/L"];
    }
    // Sources cached before the hook existed keep the real host
    // container path; force host/guest domains through the hook.
    BoxPurgeCachedPrefsSourcesForDomain(boxHostBundleIdValue);
    BoxPurgeCachedPrefsSourcesForDomain(NSUserDefaults.boxGuestAppIdValue);
    
    // replace _CFPrefsCurrentAppIdentifierCache so kCFPreferencesCurrentApplication refers to the guest app
    const char* coreFoundationPath = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    mach_header_u* coreFoundationHeader = LCGetLoadedImageHeader(2, coreFoundationPath);
    
#if !TARGET_OS_SIMULATOR
    CFStringRef* _CFPrefsCurrentAppIdentifierCache = coreFoundationHeader
        ? getCachedSymbol(@"__CFPrefsCurrentAppIdentifierCache", coreFoundationHeader) : NULL;
    if(!_CFPrefsCurrentAppIdentifierCache) {
        _CFPrefsCurrentAppIdentifierCache = litehook_find_dsc_symbol(coreFoundationPath, "__CFPrefsCurrentAppIdentifierCache");
        if(_CFPrefsCurrentAppIdentifierCache && coreFoundationHeader) {
            uint64_t offset = (uint64_t)((void*)_CFPrefsCurrentAppIdentifierCache - (void*)coreFoundationHeader);
            saveCachedSymbol(@"__CFPrefsCurrentAppIdentifierCache", coreFoundationHeader, offset);
        }
    }
    if(_CFPrefsCurrentAppIdentifierCache && *_CFPrefsCurrentAppIdentifierCache) {
        CFStringRef hostIdentifier = CFStringCreateCopy(nil, *_CFPrefsCurrentAppIdentifierCache);
        [NSUserDefaults.boxHostDefaults _setIdentifier:(__bridge NSString*)hostIdentifier];
        if(hostIdentifier) CFRelease(hostIdentifier);
        // boxGuestAppIdValue is a process-lifetime global; the cache
        // slot borrows it.
        *_CFPrefsCurrentAppIdentifierCache = (__bridge CFStringRef)NSUserDefaults.boxGuestAppIdValue;
    } else {
        NSLog(@"[Box] _CFPrefsCurrentAppIdentifierCache not found; current-app identifier not redirected");
    }
#else
    // FIXME: for now we skip overwriting _CFPrefsCurrentAppIdentifierCache on simulator, since there is no way to find private symbol
#endif
    
    NSUserDefaults* newStandardUserDefaults = [[NSUserDefaults alloc] initWithSuiteName:@"whatever"];
    [newStandardUserDefaults _setIdentifier:NSUserDefaults.boxGuestAppIdValue];
    NSUserDefaults.standardUserDefaults = newStandardUserDefaults;

#if !TARGET_OS_SIMULATOR
    id selectedLanguageValue = NSUserDefaults.boxGuestAppInfo[@"LCSelectedLanguage"];
    NSString* selectedLanguage = [selectedLanguageValue isKindOfClass:NSString.class]
        ? selectedLanguageValue : nil;
    if(selectedLanguage.length) {
        [newStandardUserDefaults setObject:@[selectedLanguage] forKey:@"AppleLanguages"];
        CFMutableArrayRef* _CFBundleUserLanguages = coreFoundationHeader
            ? getCachedSymbol(@"__CFBundleUserLanguages", coreFoundationHeader) : NULL;
        if(!_CFBundleUserLanguages) {
            _CFBundleUserLanguages = litehook_find_dsc_symbol(coreFoundationPath, "__CFBundleUserLanguages");
            if(_CFBundleUserLanguages && coreFoundationHeader) {
                uint64_t offset = (uint64_t)((void*)_CFBundleUserLanguages - (void*)coreFoundationHeader);
                saveCachedSymbol(@"__CFBundleUserLanguages", coreFoundationHeader, offset);
            }
        }
        if(_CFBundleUserLanguages) {
            // set _CFBundleUserLanguages to selected languages; held by a
            // static so the borrowed CF pointer cannot dangle.
            static NSMutableArray* boxUserLanguages;
            boxUserLanguages = [NSMutableArray arrayWithObjects:selectedLanguage, nil];
            *_CFBundleUserLanguages = (__bridge CFMutableArrayRef)boxUserLanguages;
        }
    } else {
        [newStandardUserDefaults removeObjectForKey:@"AppleLanguages"];
    }
#endif
    
    // Create Library/Preferences folder in app's data folder in case it does not exist
    NSFileManager* fm = NSFileManager.defaultManager;
    NSURL* libraryPath = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].lastObject;
    NSURL* preferenceFolderPath = [libraryPath URLByAppendingPathComponent:@"Preferences"];
    if(![fm fileExistsAtPath:preferenceFolderPath.path]) {
        NSError* error;
        [fm createDirectoryAtPath:preferenceFolderPath.path withIntermediateDirectories:YES attributes:@{} error:&error];
    }
    
}

NSArray* appleIdentifierPrefixes = @[
    @"com.apple.",
    @"group.com.apple.",
    @"systemgroup.com.apple."
];

bool isAppleIdentifier(NSString* identifier) {
    if(![identifier isKindOfClass:NSString.class]) {
        return false;
    }
    for(NSString* cur in appleIdentifierPrefixes) {
        if([identifier hasPrefix:cur]) {
            return true;
        }
    }
    return false;
}


// Set only by BoxWriteHostDefaults (LCBootstrap.m) around CFPreferences
// calls for the host domain, so box.error / return-to-host keys land in
// Seal's real preferences instead of the guest container. Thread-local:
// as a process-global, any guest thread writing the host domain during
// the bypass window would have reached Seal's real preferences.
_Thread_local bool boxHostPrefsBypass = false;

@implementation CFPrefsPlistSource2
-(id)hook_initWithDomain:(CFStringRef)domain user:(CFStringRef)user byHost:(bool)host containerPath:(CFStringRef)containerPath containingPreferences:(id)arg5 {
    NSString *domainString = (__bridge NSString*)domain;
    // Compare against the captured host bundle ID, not
    // boxHostBundle.bundleIdentifier: in LiveProcess the main bundle is
    // the appex, and after the main-bundle overwrite it is the guest, so
    // the old comparison never matched and box.error was redirected
    // into the guest container.
    NSString *hostBundleId = boxHostBundleIdValue ?: NSUserDefaults.boxHostBundle.bundleIdentifier;
    if(boxHostPrefsBypass && hostBundleId.length &&
       [domainString isEqualToString:hostBundleId]) {
        return [self hook_initWithDomain:domain user:user byHost:host containerPath:containerPath containingPreferences:arg5];
    }
    if(isAppleIdentifier(domainString)) {
        return [self hook_initWithDomain:domain user:user byHost:host containerPath:containerPath containingPreferences:arg5];
    }
    if(user == kCFPreferencesAnyUser) {
        user = kCFPreferencesCurrentUser;
    }
    return [self hook_initWithDomain:domain user:user byHost:host containerPath:(__bridge CFStringRef)appContainerPath containingPreferences:arg5];
}
@end
