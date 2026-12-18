// Seal Box runtime: guest App Group entitlement simulation
// (MJ approved 2026-12-18).
//
// The guest is signed with the host identifier and no entitlements of
// its own, so a guest that checks
// com.apple.security.application-groups via SecTask sees nothing (or
// only whatever the hosting extension carries) and may refuse its
// own group container. Container paths are already simulated per
// guest (NSFileManager+GuestHooks redirects every group identifier
// into <container>/LCAppGroup/<group>, never the real host group),
// so the entitlement answer is simulated to match: queries for the
// application-groups entitlement return the host group
// (group.com.mjorb.seal.widgets, registered as base+team-suffix on
// free-account signing). Every other entitlement query passes
// through to the real SecTask implementation unchanged.
//
// Host groups are resolved and cached BEFORE the rebind installs:
// BoxEntitledAppGroups() itself calls SecTaskCopyValueForEntitlement,
// and a global rebind would otherwise route that call back here.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import "BoxRuntimeBootstrap.h"
#import "FoundationPrivate.h"
#import "LCSharedUtils.h"
#import "litehook.h"

// Plural variant is not declared in the private header subset; declare
// it here so its symbol can be rebound the same way.
CFDictionaryRef SecTaskCopyValuesForEntitlements(void *task, CFArrayRef entitlementKeys, CFErrorRef *error);

static CFTypeRef (*orig_SecTaskCopyValueForEntitlement)(void *task, CFStringRef key, CFErrorRef *error) =
    SecTaskCopyValueForEntitlement;
static CFDictionaryRef (*orig_SecTaskCopyValuesForEntitlements)(void *task, CFArrayRef keys, CFErrorRef *error) =
    SecTaskCopyValuesForEntitlements;

static NSArray<NSString *> *BoxSimulatedAppGroups = nil;

static BOOL BoxIsAppGroupsKey(CFStringRef key) {
    if (!key) return NO;
    return CFStringCompare(key, CFSTR("com.apple.security.application-groups"), 0) == kCFCompareEqualTo
        || CFStringCompare(key, CFSTR("application-groups"), 0) == kCFCompareEqualTo;
}

static CFTypeRef new_SecTaskCopyValueForEntitlement(void *task, CFStringRef key, CFErrorRef *error) {
    if (BoxIsAppGroupsKey(key) && BoxSimulatedAppGroups.count > 0) {
        if (error) *error = NULL;
        // Copy rule: caller owns the returned value.
        return CFBridgingRetain([BoxSimulatedAppGroups copy]);
    }
    return orig_SecTaskCopyValueForEntitlement(task, key, error);
}

static CFDictionaryRef new_SecTaskCopyValuesForEntitlements(void *task, CFArrayRef keys, CFErrorRef *error) {
    CFDictionaryRef original = orig_SecTaskCopyValuesForEntitlements(task, keys, error);
    if (BoxSimulatedAppGroups.count == 0 || !keys) {
        return original;
    }
    BOOL wantsGroups = NO;
    for (id key in (__bridge NSArray *)keys) {
        if ([key isKindOfClass:NSString.class]
            && BoxIsAppGroupsKey((__bridge CFStringRef)key)) {
            wantsGroups = YES;
            break;
        }
    }
    if (!wantsGroups) {
        return original;
    }
    NSMutableDictionary *values = original
        ? [(__bridge NSDictionary *)original mutableCopy]
        : [NSMutableDictionary dictionary];
    if (original) CFRelease(original);
    values[@"com.apple.security.application-groups"] = BoxSimulatedAppGroups;
    if (error && *error) {
        CFRelease(*error);
        *error = NULL;
    }
    return CFBridgingRetain([values copy]);
}

void SecTaskGuestHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Resolve the host group from this process's real signed
        // entitlements first (exact registered name, base+team-suffix
        // on free-account signing); fall back to constructing
        // base+team-suffix from the team identifier, then the base.
        NSMutableArray<NSString *> *groups = [NSMutableArray array];
        for (NSString *group in BoxEntitledAppGroups()) {
            if ([group hasPrefix:@"group.com.mjorb.seal.widgets"]
                && ![groups containsObject:group]) {
                [groups addObject:group];
            }
        }
        if (groups.count == 0) {
            NSString *teamId = [BoxSharedUtils teamIdentifier];
            if (teamId.length > 0 && ![teamId containsString:@"."]) {
                [groups addObject:[NSString stringWithFormat:
                    @"group.com.mjorb.seal.widgets.%@", teamId]];
            } else {
                [groups addObject:@"group.com.mjorb.seal.widgets"];
            }
        }
        BoxSimulatedAppGroups = [groups copy];
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL,
            SecTaskCopyValueForEntitlement,
            new_SecTaskCopyValueForEntitlement, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL,
            SecTaskCopyValuesForEntitlements,
            new_SecTaskCopyValuesForEntitlements, nil);
    });
}
