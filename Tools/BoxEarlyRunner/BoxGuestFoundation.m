#import "BoxEarlyMain.h"
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#include <stdio.h>

/// Standard preferences for the selected Box data directory. The file is
/// atomically updated under a recursive lock. Registration defaults are
/// volatile, and never copied from the runner or Seal account preferences.
/// Explicit suites and direct CFPreferences calls retain their OS semantics.
@interface BoxContainerDefaults : NSUserDefaults
@property(nonatomic, strong) NSRecursiveLock *boxLock;
@property(nonatomic, strong) NSURL *boxFile;
@property(nonatomic, strong) NSMutableDictionary<NSString *, id> *boxValues;
@property(nonatomic, strong) NSMutableDictionary<NSString *, id> *boxRegistered;
@property(nonatomic, copy) NSString *boxDomain;
@property(nonatomic) BOOL boxLastWriteFailed;
- (instancetype)initWithFile:(NSURL *)file domain:(NSString *)domain values:(NSDictionary *)values;
- (BOOL)boxSetPersistentValue:(id)value forKey:(NSString *)key;
- (BOOL)boxApplyValues:(NSDictionary *)values removals:(NSArray *)removals;
@end

@implementation BoxContainerDefaults
- (instancetype)initWithFile:(NSURL *)file domain:(NSString *)domain values:(NSDictionary *)values {
    if ((self = [super init])) {
        _boxLock = [NSRecursiveLock new];
        _boxFile = file;
        _boxDomain = [domain copy];
        _boxValues = [values mutableCopy];
        _boxRegistered = [NSMutableDictionary new];
    }
    return self;
}
- (id)objectForKey:(NSString *)key {
    [self.boxLock lock];
    id result = self.boxValues[key] ?: self.boxRegistered[key];
    [self.boxLock unlock];
    return result;
}
- (BOOL)boxCommit:(NSMutableDictionary *)next {
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:next
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    // Freeze the exact serialized graph before publishing it in memory.
    // A shallow mutableCopy would retain nested caller-owned objects.
    NSDictionary *snapshot = data && data.length <= 8 * 1024 * 1024 ?
        [NSPropertyListSerialization propertyListWithData:data
            options:NSPropertyListImmutable format:nil error:&error] : nil;
    if (![snapshot isKindOfClass:NSDictionary.class] ||
        ![data writeToURL:self.boxFile options:NSDataWritingAtomic error:&error]) {
        NSLog(@"[Box] Guest preference write failed: %@", error.localizedDescription ?: @"size limit");
        self.boxLastWriteFailed = YES;
        return NO;
    }
    self.boxValues = [snapshot mutableCopy];
    self.boxLastWriteFailed = NO;
    return YES;
}
- (void)setObject:(id)value forKey:(NSString *)key {
    [self boxSetPersistentValue:value forKey:key];
}
- (BOOL)boxSetPersistentValue:(id)value forKey:(NSString *)key {
    if (!key || !self.boxLock) return NO;
    // Copy the property-list graph so mutable caller data cannot alter
    // persisted values outside the lock.
    id copied = nil;
    if (value) {
        NSData *bytes = [NSPropertyListSerialization dataWithPropertyList:@[value]
            format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        if (!bytes || bytes.length > 8 * 1024 * 1024) {
            [NSException raise:NSInvalidArgumentException format:@"Invalid Box preference value"];
            return NO;
        }
        NSArray *decoded = [NSPropertyListSerialization propertyListWithData:bytes
            options:NSPropertyListImmutable format:nil error:nil];
        copied = decoded.firstObject;
        if (!copied) return NO;
    }
    [self.boxLock lock];
    NSMutableDictionary *next = [self.boxValues mutableCopy];
    if (copied) next[key] = copied; else [next removeObjectForKey:key];
    BOOL saved = [self boxCommit:next];
    [self.boxLock unlock];
    if (saved) [[NSNotificationCenter defaultCenter] postNotificationName:NSUserDefaultsDidChangeNotification object:self];
    return saved;
}
- (BOOL)boxApplyValues:(NSDictionary *)values removals:(NSArray *)removals {
    NSData *bytes = [NSPropertyListSerialization dataWithPropertyList:@[values, removals]
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (!bytes || bytes.length > 8 * 1024 * 1024) return NO;
    NSArray *snapshot = [NSPropertyListSerialization propertyListWithData:bytes
        options:NSPropertyListImmutable format:nil error:nil];
    if (snapshot.count != 2) return NO;
    NSDictionary *updates = snapshot[0];
    NSArray *deleted = snapshot[1];
    for (id key in updates) if (![key isKindOfClass:NSString.class]) return NO;
    for (id key in deleted) if (![key isKindOfClass:NSString.class]) return NO;
    [self.boxLock lock];
    BOOL saved = NO;
    @try {
        NSMutableDictionary *next = [self.boxValues mutableCopy];
        [next addEntriesFromDictionary:updates];
        [next removeObjectsForKeys:deleted];
        saved = [self boxCommit:next];
    } @finally {
        [self.boxLock unlock];
    }
    if (saved) [[NSNotificationCenter defaultCenter] postNotificationName:NSUserDefaultsDidChangeNotification object:self];
    return saved;
}
- (void)removeObjectForKey:(NSString *)key { [self setObject:nil forKey:key]; }
- (void)registerDefaults:(NSDictionary<NSString *,id> *)registrationDictionary {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:registrationDictionary
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    NSDictionary *snapshot = data && data.length <= 8 * 1024 * 1024 ?
        [NSPropertyListSerialization propertyListWithData:data
            options:NSPropertyListImmutable format:nil error:nil] : nil;
    if (![snapshot isKindOfClass:NSDictionary.class]) {
        [NSException raise:NSInvalidArgumentException format:@"Invalid Box registration defaults"];
        return;
    }
    [self.boxLock lock];
    [self.boxRegistered addEntriesFromDictionary:snapshot];
    [self.boxLock unlock];
}
- (NSDictionary<NSString *,id> *)dictionaryRepresentation {
    [self.boxLock lock];
    NSMutableDictionary *result = [self.boxRegistered mutableCopy];
    [result addEntriesFromDictionary:self.boxValues];
    [self.boxLock unlock];
    return [result copy];
}
- (NSDictionary<NSString *,id> *)persistentDomainForName:(NSString *)domainName {
    if (![domainName isEqualToString:self.boxDomain]) return nil;
    [self.boxLock lock];
    NSDictionary *result = [self.boxValues copy];
    [self.boxLock unlock];
    return result;
}
- (void)setPersistentDomain:(NSDictionary<NSString *,id> *)domain forName:(NSString *)domainName {
    if (![domainName isEqualToString:self.boxDomain]) return;
    [self.boxLock lock];
    BOOL saved = [self boxCommit:[domain mutableCopy]];
    [self.boxLock unlock];
    if (saved) [[NSNotificationCenter defaultCenter] postNotificationName:NSUserDefaultsDidChangeNotification object:self];
}
- (void)removePersistentDomainForName:(NSString *)domainName { [self setPersistentDomain:@{} forName:domainName]; }
- (NSArray<NSString *> *)persistentDomainNames {
    return @[self.boxDomain];
}
- (NSArray<NSString *> *)volatileDomainNames {
    return @[NSRegistrationDomain];
}
- (NSDictionary<NSString *, id> *)volatileDomainForName:(NSString *)domainName {
    if (![domainName isEqualToString:NSRegistrationDomain]) return @{};
    [self.boxLock lock];
    NSDictionary *result = [self.boxRegistered copy];
    [self.boxLock unlock];
    return result;
}
- (void)setVolatileDomain:(NSDictionary<NSString *,id> *)domain forName:(NSString *)domainName {
    // Only the registration domain participates in this isolated store.
    // Never forward unsupported domains to the runner's preferences.
    if (![domainName isEqualToString:NSRegistrationDomain]) {
        [NSException raise:NSInvalidArgumentException format:@"Unsupported Box volatile domain"];
        return;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:domain
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    NSDictionary *snapshot = data && data.length <= 8 * 1024 * 1024 ?
        [NSPropertyListSerialization propertyListWithData:data
            options:NSPropertyListImmutable format:nil error:nil] : nil;
    if (![snapshot isKindOfClass:NSDictionary.class]) {
        [NSException raise:NSInvalidArgumentException format:@"Invalid Box volatile domain"];
        return;
    }
    [self.boxLock lock];
    self.boxRegistered = [snapshot mutableCopy];
    [self.boxLock unlock];
}
- (void)removeVolatileDomainForName:(NSString *)domainName {
    if (![domainName isEqualToString:NSRegistrationDomain]) return;
    [self.boxLock lock];
    [self.boxRegistered removeAllObjects];
    [self.boxLock unlock];
}

// Suite search-list changes are not supported by this single-container
// standard store. Do not delegate to NSUserDefaults' runner-backed state.
- (void)addSuiteNamed:(NSString *)suiteName {
    [NSException raise:NSInvalidArgumentException format:@"Box standard defaults do not support additional suites"];
}
- (void)removeSuiteNamed:(NSString *)suiteName {
    // No additional suite can have been installed in this store.
}
- (BOOL)objectIsForcedForKey:(NSString *)key { return NO; }
- (BOOL)objectIsForcedForKey:(NSString *)key inDomain:(NSString *)domain { return NO; }

- (BOOL)synchronize {
    [self.boxLock lock];
    BOOL saved = !self.boxLastWriteFailed;
    [self.boxLock unlock];
    return saved;
}
- (BOOL)boolForKey:(NSString *)key { id v=[self objectForKey:key]; return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO; }
- (NSInteger)integerForKey:(NSString *)key { id v=[self objectForKey:key]; return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0; }
- (float)floatForKey:(NSString *)key { id v=[self objectForKey:key]; return [v respondsToSelector:@selector(floatValue)] ? [v floatValue] : 0; }
- (double)doubleForKey:(NSString *)key { id v=[self objectForKey:key]; return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0; }
- (NSString *)stringForKey:(NSString *)key { id v=[self objectForKey:key]; if ([v isKindOfClass:NSString.class]) return v; return [v isKindOfClass:NSNumber.class] ? [v stringValue] : nil; }
- (NSArray *)arrayForKey:(NSString *)key { id v=[self objectForKey:key]; return [v isKindOfClass:NSArray.class] ? v : nil; }
- (NSDictionary *)dictionaryForKey:(NSString *)key { id v=[self objectForKey:key]; return [v isKindOfClass:NSDictionary.class] ? v : nil; }
- (NSData *)dataForKey:(NSString *)key { id v=[self objectForKey:key]; return [v isKindOfClass:NSData.class] ? v : nil; }
- (NSArray<NSString *> *)stringArrayForKey:(NSString *)key {
    NSArray *values=[self arrayForKey:key];
    for (id v in values) if (![v isKindOfClass:NSString.class]) return nil;
    return values;
}
- (NSURL *)URLForKey:(NSString *)key {
    NSString *value=[self stringForKey:key];
    return value ? [NSURL URLWithString:value] : nil;
}
- (void)setURL:(NSURL *)url forKey:(NSString *)key { [self setObject:url.absoluteString forKey:key]; }
- (void)setBool:(BOOL)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setInteger:(NSInteger)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setFloat:(float)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setDouble:(double)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
@end

static NSBundle *guestBundle;

static BOOL BoxCFBundleMatches(CFBundleRef cfBundle, NSBundle *bundle) {
    if (!cfBundle || !bundle) return NO;
    CFStringRef identifier = CFBundleGetIdentifier(cfBundle);
    if (!identifier || ![bundle.bundleIdentifier isEqualToString:(__bridge NSString *)identifier])
        return NO;
    NSURL *url = CFBridgingRelease(CFBundleCopyBundleURL(cfBundle));
    return url && [url.URLByResolvingSymlinksInPath.path
        isEqualToString:bundle.bundleURL.URLByResolvingSymlinksInPath.path];
}

CFBundleRef BoxCopyGuestCFBundle(void) {
    if (!guestBundle) return NULL;
    CFBundleRef bundle = CFBundleCreate(kCFAllocatorDefault, (__bridge CFURLRef)guestBundle.bundleURL);
    if (!BoxCFBundleMatches(bundle, guestBundle)) {
        if (bundle) CFRelease(bundle);
        return NULL;
    }
    return bundle;
}
static BoxContainerDefaults *guestDefaults;

CFPropertyListRef BoxCopyGuestPreference(CFStringRef key) {
    if (!guestDefaults || !key || CFGetTypeID(key) != CFStringGetTypeID()) return NULL;
    id value = [guestDefaults persistentDomainForName:guestDefaults.boxDomain][(__bridge NSString *)key];
    return value ? (__bridge_retained CFPropertyListRef)value : NULL;
}

Boolean BoxSetGuestPreference(CFStringRef key, CFPropertyListRef value) {
    if (!guestDefaults || !key || CFGetTypeID(key) != CFStringGetTypeID()) return false;
    if (value && !CFPropertyListIsValid(value, kCFPropertyListBinaryFormat_v1_0)) return false;
    @try {
        return [guestDefaults boxSetPersistentValue:(__bridge id)value forKey:(__bridge NSString *)key];
    } @catch (NSException *exception) {
        return false;
    }
}
Boolean BoxSetGuestPreferences(CFDictionaryRef values, CFArrayRef removals) {
    if (!guestDefaults || (values && CFGetTypeID(values) != CFDictionaryGetTypeID()) ||
        (removals && CFGetTypeID(removals) != CFArrayGetTypeID())) return false;
    @try {
        return [guestDefaults boxApplyValues:(__bridge NSDictionary *)values ?: @{}
                                    removals:(__bridge NSArray *)removals ?: @[]];
    } @catch (NSException *exception) {
        return false;
    }
}
static NSBundle *BoxMainBundle(id self, SEL cmd) { return guestBundle; }
static NSUserDefaults *BoxStandardDefaults(id self, SEL cmd) { return guestDefaults; }
static void BoxResetDefaults(id self, SEL cmd) { /* retain selected domain */ }

static int BoxIdentityFailure(char *error, size_t size, NSString *message) {
    if (error && size) snprintf(error, size, "%s", message.UTF8String);
    return -1;
}

int BoxInstallGuestFoundation(const char *bundlePath, const char *containerPath,
                              const char *bundleID, char *error, size_t errorSize) {
    @autoreleasepool {
        if (![NSThread isMainThread] || guestBundle || !bundlePath || !containerPath || !bundleID)
            return BoxIdentityFailure(error, errorSize, @"Guest identity must be installed once on the main thread.");
        NSString *identity = [NSString stringWithUTF8String:bundleID];
        NSBundle *bundle = [NSBundle bundleWithPath:[NSString stringWithUTF8String:bundlePath]];
        if (!bundle || !identity.length || ![bundle.bundleIdentifier isEqualToString:identity])
            return BoxIdentityFailure(error, errorSize, @"Guest bundle identity mismatch.");
        CFBundleRef cfBundle = CFBundleCreate(kCFAllocatorDefault, (__bridge CFURLRef)bundle.bundleURL);
        BOOL cfMatches = BoxCFBundleMatches(cfBundle, bundle);
        if (cfBundle) CFRelease(cfBundle);
        if (!cfMatches)
            return BoxIdentityFailure(error, errorSize, @"Guest CoreFoundation bundle identity mismatch.");
        // Prefer the real Guest preference filename when the identifier is a
        // valid single component. Keep the earlier Box format readable, without
        // deleting or overwriting an existing Guest domain during migration.
        NSURL *folder = [[NSURL fileURLWithPath:[NSString stringWithUTF8String:containerPath] isDirectory:YES]
            URLByAppendingPathComponent:@"Library/Preferences" isDirectory:YES];
        NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-"];
        BOOL safeDomain = identity.length <= 240 &&
            [identity rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound &&
            ![identity hasPrefix:@"."] && ![identity hasSuffix:@"."] &&
            ![identity containsString:@".."] &&
            [identity caseInsensitiveCompare:@"SealBoxStandardDefaults"] != NSOrderedSame;
        NSURL *legacy = [folder URLByAppendingPathComponent:@"SealBoxStandardDefaults.plist"];
        NSURL *file = safeDomain ? [folder URLByAppendingPathComponent:[identity stringByAppendingString:@".plist"]] : legacy;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *source = file;
        if (![fm fileExistsAtPath:file.path] && ![file isEqual:legacy] && [fm fileExistsAtPath:legacy.path])
            source = legacy;
        NSDictionary *values = @{};
        if ([fm fileExistsAtPath:source.path]) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:source.path error:nil];
            if (![attrs[NSFileType] isEqual:NSFileTypeRegular] ||
                [attrs[NSFileSize] unsignedLongLongValue] > 8 * 1024 * 1024)
                return BoxIdentityFailure(error, errorSize, @"Guest preferences file is invalid.");
            NSData *data = [NSData dataWithContentsOfURL:source options:0 error:nil];
            id decoded = data ? [NSPropertyListSerialization propertyListWithData:data
                options:NSPropertyListImmutable format:nil error:nil] : nil;
            if (![decoded isKindOfClass:NSDictionary.class])
                return BoxIdentityFailure(error, errorSize, @"Guest preferences file is corrupt.");
            values = decoded;
            // Preserve the old file as recovery evidence. Persist the canonical
            // domain immediately so removed keys do not reappear on next launch.
            if (![source isEqual:file] &&
                ![data writeToURL:file options:NSDataWritingAtomic error:nil])
                return BoxIdentityFailure(error, errorSize, @"Guest preference migration failed.");
        }
        Method main = class_getClassMethod(NSBundle.class, @selector(mainBundle));
        Method standard = class_getClassMethod(NSUserDefaults.class, @selector(standardUserDefaults));
        Method reset = class_getClassMethod(NSUserDefaults.class, @selector(resetStandardUserDefaults));
        if (!main || !standard || !reset)
            return BoxIdentityFailure(error, errorSize, @"Foundation identity selectors unavailable.");
        BoxContainerDefaults *defaults = [[BoxContainerDefaults alloc] initWithFile:file domain:identity values:values];
        if (!defaults) return BoxIdentityFailure(error, errorSize, @"Guest preference initialization failed.");
        guestBundle = bundle;
        guestDefaults = defaults;
        method_setImplementation(main, (IMP)BoxMainBundle);
        method_setImplementation(standard, (IMP)BoxStandardDefaults);
        method_setImplementation(reset, (IMP)BoxResetDefaults);
        if (NSBundle.mainBundle != guestBundle || NSUserDefaults.standardUserDefaults != guestDefaults)
            return BoxIdentityFailure(error, errorSize, @"Foundation identity readback failed.");
        return 0;
    }
}

int BoxGuestCFMainBundleMatches(void) {
    return BoxCFBundleMatches(CFBundleGetMainBundle(), guestBundle);
}
