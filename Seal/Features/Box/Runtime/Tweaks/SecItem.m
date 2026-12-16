// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
//
//  SecItem.m
//  LiveContainer
//
//  Created by s s on 2024/11/29.
//
//  Seal hardening over upstream (audit 4/5/6): a guest container only ever
//  touches its own allocated keychain group (suffix 1...127). There is no
//  fallback to the caller's original parameters and no unsuffixed base
//  group: an unallocated/invalid group, or a missing team identifier,
//  makes every keychain call fail with errSecMissingEntitlement instead
//  of landing in Seal's own credential group or a group shared with
//  other guests.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import "BoxUtils.h"
#import <CommonCrypto/CommonDigest.h>
#import "litehook.h"
#import "LCSharedUtils.h"

OSStatus (*orig_SecItemAdd)(CFDictionaryRef attributes, CFTypeRef *result) = SecItemAdd;
OSStatus (*orig_SecItemCopyMatching)(CFDictionaryRef query, CFTypeRef *result) = SecItemCopyMatching;
OSStatus (*orig_SecItemUpdate)(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) = SecItemUpdate;
OSStatus (*orig_SecItemDelete)(CFDictionaryRef query) = SecItemDelete;
SecKeyRef (*orig_SecKeyCreateRandomKey)(CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCreateRandomKey;
SecKeyRef (*orig_SecKeyCreateWithData)(CFDataRef keyData, CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCreateWithData;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
OSStatus (*orig_SecKeyGeneratePair)(CFDictionaryRef query, SecKeyRef *publicKey, SecKeyRef *privateKey) = SecKeyGeneratePair;
#pragma clang diagnostic pop
NSString* accessGroup = nil;
NSString* containerId = nil;

// YES only when this guest has a valid allocated group. Every hook fails
// closed when this is NO; accessGroup stays nil so no code path can
// accidentally build the unsuffixed base group.
static BOOL BoxKeychainGroupReady(void) {
    return accessGroup.length > 0;
}

// The single reviewed fallback shape: the caller's original dictionary
// already names exactly this guest's group, so retrying with it cannot
// escape the guest group. Any other errSecParam (including one induced
// by guest-supplied attributes) is returned as-is; the original
// parameters are never retried unscoped.
static BOOL BoxOriginalAlreadyScopedToGuestGroup(CFDictionaryRef dictionary) {
    if (!dictionary || !BoxKeychainGroupReady()) {
        return NO;
    }
    id originalGroup = ((__bridge NSDictionary *)dictionary)[(__bridge id)kSecAttrAccessGroup];
    return [originalGroup isKindOfClass:[NSString class]]
        && [(NSString *)originalGroup isEqualToString:accessGroup];
}

static NSMutableDictionary *BoxScopedCopy(CFDictionaryRef dictionary) {
    if (!dictionary) {
        return nil;
    }
    NSMutableDictionary *copy = ((__bridge NSDictionary *)dictionary).mutableCopy;
    copy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    return copy;
}

static void BoxSetSecKeyError(CFErrorRef *error, OSStatus status) {
    if (error && !*error) {
        *error = CFErrorCreate(kCFAllocatorDefault, CFSTR("NSOSStatusErrorDomain"), status, NULL);
    }
}

OSStatus new_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    if (!attributes) {
        return errSecParam;
    }
    if (!BoxKeychainGroupReady()) {
        return errSecMissingEntitlement;
    }
    NSMutableDictionary *attributesCopy = BoxScopedCopy(attributes);
    // For keychain cleanup by container, but never overwrite a label the
    // guest itself set: clobbering alis both breaks the guest's own
    // lookups and was usable to induce errSecParam fallbacks.
    if (containerId.length > 0 && !attributesCopy[@"alis"]) {
        attributesCopy[@"alis"] = containerId;
    }

    OSStatus status = orig_SecItemAdd((__bridge CFDictionaryRef)attributesCopy, result);
    if (status == errSecParam && BoxOriginalAlreadyScopedToGuestGroup(attributes)) {
        return orig_SecItemAdd(attributes, result);
    }
    return status;
}

OSStatus new_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    if (!query) {
        return errSecParam;
    }
    if (!BoxKeychainGroupReady()) {
        return errSecMissingEntitlement;
    }
    NSMutableDictionary *queryCopy = BoxScopedCopy(query);
    OSStatus status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)queryCopy, result);
    if (status == errSecParam && BoxOriginalAlreadyScopedToGuestGroup(query)) {
        return orig_SecItemCopyMatching(query, result);
    }
    return status;
}

OSStatus new_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    if (!query || !attributesToUpdate) {
        return errSecParam;
    }
    if (!BoxKeychainGroupReady()) {
        return errSecMissingEntitlement;
    }
    NSMutableDictionary *queryCopy = BoxScopedCopy(query);
    NSMutableDictionary *attrCopy = BoxScopedCopy(attributesToUpdate);

    OSStatus status = orig_SecItemUpdate((__bridge CFDictionaryRef)queryCopy, (__bridge CFDictionaryRef)attrCopy);
    if (status == errSecParam
        && BoxOriginalAlreadyScopedToGuestGroup(query)
        && BoxOriginalAlreadyScopedToGuestGroup(attributesToUpdate)) {
        return orig_SecItemUpdate(query, attributesToUpdate);
    }
    return status;
}

OSStatus new_SecItemDelete(CFDictionaryRef query){
    if (!query) {
        return errSecParam;
    }
    if (!BoxKeychainGroupReady()) {
        return errSecMissingEntitlement;
    }
    NSMutableDictionary *queryCopy = BoxScopedCopy(query);
    OSStatus status = orig_SecItemDelete((__bridge CFDictionaryRef)queryCopy);
    if (status == errSecParam && BoxOriginalAlreadyScopedToGuestGroup(query)) {
        return orig_SecItemDelete(query);
    }
    return status;
}

SecKeyRef new_SecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    if (!parameters) {
        BoxSetSecKeyError(error, errSecParam);
        return NULL;
    }
    if (!BoxKeychainGroupReady()) {
        BoxSetSecKeyError(error, errSecMissingEntitlement);
        return NULL;
    }
    NSMutableDictionary *paramsCopy = BoxScopedCopy(parameters);
    SecKeyRef key = orig_SecKeyCreateRandomKey((__bridge CFDictionaryRef)paramsCopy, error);
    if (!key && error && *error
        && CFErrorGetCode(*error) == errSecParam
        && BoxOriginalAlreadyScopedToGuestGroup(parameters)) {
        // Only the reviewed already-scoped shape may retry, and only with
        // the caller's dictionary that already names the guest group.
        // Authorization errors (errSecMissingEntitlement) and every other
        // failure are returned untouched; keys must never be created in
        // Seal's default group as a fallback.
        CFRelease(*error);
        *error = NULL;
        key = orig_SecKeyCreateRandomKey(parameters, error);
    }
    return key;
}

SecKeyRef new_SecKeyCreateWithData(CFDataRef keyData, CFDictionaryRef parameters, CFErrorRef *error) {
    if (!keyData || !parameters) {
        BoxSetSecKeyError(error, errSecParam);
        return NULL;
    }
    if (!BoxKeychainGroupReady()) {
        BoxSetSecKeyError(error, errSecMissingEntitlement);
        return NULL;
    }
    NSMutableDictionary *paramsCopy = BoxScopedCopy(parameters);
    SecKeyRef key = orig_SecKeyCreateWithData(keyData, (__bridge CFDictionaryRef)paramsCopy, error);
    if (!key && error && *error
        && CFErrorGetCode(*error) == errSecParam
        && BoxOriginalAlreadyScopedToGuestGroup(parameters)) {
        CFRelease(*error);
        *error = NULL;
        key = orig_SecKeyCreateWithData(keyData, parameters, error);
    }
    return key;
}

OSStatus new_SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    if (!parameters) {
        return errSecParam;
    }
    if (!BoxKeychainGroupReady()) {
        return errSecMissingEntitlement;
    }
    NSMutableDictionary *queryCopy = BoxScopedCopy(parameters);
    OSStatus status = orig_SecKeyGeneratePair((__bridge CFDictionaryRef)queryCopy, publicKey, privateKey);
    if (status == errSecParam && BoxOriginalAlreadyScopedToGuestGroup(parameters)) {
        return orig_SecKeyGeneratePair(parameters, publicKey, privateKey);
    }
    return status;
}

void SecItemGuestHooksInit(void)  {
    const char *home = getenv("HOME");
    containerId = home ? [NSString stringWithUTF8String:home].lastPathComponent : nil;
    NSDictionary* infoDict = [NSUserDefaults boxGuestContainerInfo];
    // The allocator only ever assigns 1...127. Anything else (missing,
    // -1/0 legacy sentinel, out of range, wrong type) means this guest
    // has no group: fail closed instead of sharing the unsuffixed base
    // group with every other unallocated guest.
    id rawGroupId = infoDict[@"keychainGroupId"];
    NSNumber *groupIdNumber = [rawGroupId isKindOfClass:[NSNumber class]] ? rawGroupId : nil;
    long long keychainGroupId = groupIdNumber ? groupIdNumber.longLongValue : -1;
    BOOL groupIdIsIntegral = groupIdNumber
        && groupIdNumber.doubleValue == (double)keychainGroupId;
    NSString* teamId = [BoxSharedUtils teamIdentifier];
    BOOL teamIdValid = [teamId isKindOfClass:[NSString class]]
        && teamId.length > 0
        && ![teamId containsString:@"."]
        && ![teamId containsString:@"*"]
        && [teamId rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound;
    if (groupIdIsIntegral && keychainGroupId >= 1 && keychainGroupId <= 127 && teamIdValid) {
        accessGroup = [NSString stringWithFormat:@"%@.com.mjorb.seal.box.shared.%lld", teamId, keychainGroupId];
    } else {
        accessGroup = nil;
    }

    // Hooks install unconditionally (unlike upstream, which skipped them
    // when the group was not entitled): if the provisioning profile does
    // not authorize the group, guest keychain calls fail with
    // errSecMissingEntitlement instead of falling into Seal's own groups.
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemAdd, new_SecItemAdd, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemCopyMatching, new_SecItemCopyMatching, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemUpdate, new_SecItemUpdate, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemDelete, new_SecItemDelete, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateRandomKey, new_SecKeyCreateRandomKey, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateWithData, new_SecKeyCreateWithData, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyGeneratePair, new_SecKeyGeneratePair, nil);
}
