//
//  DocumentPicker.m
//  Seal Box TweakLoader
//
//  Adapted from LiveContainer upstream TweakLoader/DocumentPicker.m.
//
//  LiveContainer is Copyright (C) 2024-2025 Duy Tran (kdt) and contributors,
//  licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
//  This file is a derivative work under the same license.
//
//  Seal adaptations: gate and guest options via BoxGuestAppId() /
//  BoxGuestAppInfo() (NSUserDefaults key "boxGuestAppId"); SideStore
//  branch removed (the DOCConfiguration host-identifier hook now installs
//  only when the guest option fixFilePickerNew is set); private
//  declarations come from the renamed BoxTweak*Private.h headers;
//  category/global names renamed to Box* to avoid symbol collisions.
//  The host identifier itself is read from the process entitlement,
//  exactly as upstream.
//

@import UniformTypeIdentifiers;
#import <UIKit/UIKit.h>
#import "BoxTweakLoaderShared.h"
#import "BoxTweakUIKitPrivate.h"
#import "BoxTweakFoundationPrivate.h"

static BOOL BoxFixFilePicker;
// Set only while our own init hook forces multiple selection for the
// folder-only case; guest calls to setAllowsMultipleSelection: outside
// that window must be respected as-is.
static BOOL BoxForceMultipleSelection;
__attribute__((constructor))
static void BoxDocumentPickerGuestHooksInit() {
    if (!BoxGuestAppId()) return;
    BoxFixFilePicker = BoxGuestAppInfoBool(@"doSymlinkInbox");
    
    BoxSwizzle(UIDocumentPickerViewController.class, @selector(initForOpeningContentTypes:asCopy:), @selector(hook_initForOpeningContentTypes:asCopy:));
    BoxSwizzle(UIDocumentPickerViewController.class, @selector(initWithDocumentTypes:inMode:), @selector(hook_initWithDocumentTypes:inMode:));
    BoxSwizzle(UIDocumentBrowserViewController.class, @selector(initForOpeningContentTypes:), @selector(hook_initForOpeningContentTypes));
    BoxSwizzleClassMethod(UTType.class, @selector(typeWithIdentifier:), @selector(hook_typeWithIdentifier:));
    if (BoxFixFilePicker) {
        BoxSwizzle(NSURL.class, @selector(startAccessingSecurityScopedResource), @selector(hook_startAccessingSecurityScopedResource));
        BoxSwizzle(UIDocumentPickerViewController.class, @selector(setAllowsMultipleSelection:), @selector(hook_setAllowsMultipleSelection:));
    }
    if (BoxGuestAppInfoBool(@"fixFilePickerNew")) {
        BoxSwizzle(DOCConfiguration.class, @selector(setHostIdentifier:), @selector(hook_setHostIdentifier:));
    }

}

@implementation UIDocumentPickerViewController(BoxGuestHook)

- (instancetype)hook_initForOpeningContentTypes:(NSArray<UTType *> *)contentTypes asCopy:(BOOL)asCopy {
    if (!BoxFixFilePicker) {
        // Option off: the guest gets exactly the types/mode it asked for.
        return [self hook_initForOpeningContentTypes:contentTypes asCopy:asCopy];
    }
    // prevent crash when selecting only folder
    BOOL shouldMultiselect = [contentTypes count] == 1 && contentTypes[0] == UTTypeFolder;
    // if app is going to choose any unrecognized file type, then we replace it with @[UTTypeItem, UTTypeFolder];
    NSArray<UTType *> *contentTypesNew = @[UTTypeItem, UTTypeFolder];
    UIDocumentPickerViewController *ans = [self hook_initForOpeningContentTypes:contentTypesNew asCopy:YES];
    if (shouldMultiselect) {
        BoxForceMultipleSelection = YES;
        [ans setAllowsMultipleSelection:YES];
        BoxForceMultipleSelection = NO;
    }
    return ans;
}

- (instancetype)hook_initWithDocumentTypes:(NSArray<NSString *> *)documentTypes inMode:(NSUInteger)mode {
    // Legacy API passes UTI strings, not UTType objects; convert instead
    // of handing NSStrings to an API expecting UTType.
    NSMutableArray<UTType *> *contentTypes = [NSMutableArray array];
    for (id entry in documentTypes) {
        UTType *type = nil;
        if ([entry isKindOfClass:UTType.class]) {
            type = entry;
        } else if ([entry isKindOfClass:NSString.class]) {
            type = [UTType typeWithIdentifier:entry];
        }
        if (type) [contentTypes addObject:type];
    }
    if (contentTypes.count == 0) {
        [contentTypes addObject:UTTypeItem];
    }
    return [self initForOpeningContentTypes:contentTypes asCopy:(mode == 1 ? NO : YES)];
}

- (void)hook_setAllowsMultipleSelection:(BOOL)allowsMultipleSelection {
    if (BoxForceMultipleSelection) {
        [self hook_setAllowsMultipleSelection:YES];
        return;
    }
    [self hook_setAllowsMultipleSelection:allowsMultipleSelection];
}

@end


@implementation UIDocumentBrowserViewController(BoxGuestHook)

- (instancetype)hook_initForOpeningContentTypes:(NSArray<UTType *> *)contentTypes {
    if (!BoxFixFilePicker) {
        return [self hook_initForOpeningContentTypes:contentTypes];
    }
    NSArray<UTType *> *contentTypesNew = @[UTTypeItem, UTTypeFolder];
    return [self hook_initForOpeningContentTypes:contentTypesNew];
}

@end


@implementation NSURL(BoxGuestHook)

- (BOOL)hook_startAccessingSecurityScopedResource {
    [self hook_startAccessingSecurityScopedResource];
    return YES;
}

@end

@implementation UTType(BoxGuestHook)

+(instancetype)hook_typeWithIdentifier:(NSString*)identifier {
    UTType* ans = [UTType hook_typeWithIdentifier:identifier];
    // imported / exported TypeWithIdentifier calls ___UTGetDeclarationStatusFromInfoPlist which directly creates types without tags from Info.plist
    if(ans) {
        return ans;
    } else if((ans = [UTType exportedTypeWithIdentifier:identifier])) {
        return ans;
    } else {
        return [UTType importedTypeWithIdentifier:identifier];
    }
}

@end


@implementation DOCConfiguration(BoxGuestHook)

- (void)hook_setHostIdentifier:(NSString *)ignored {
    CFErrorRef error = NULL;
    void *taskSelf = SecTaskCreateFromSelf(NULL);
    CFTypeRef value = taskSelf
        ? SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error)
        : NULL;
    if (taskSelf) CFRelease(taskSelf);
    if (value && CFGetTypeID(value) == CFStringGetTypeID()) {
        NSString *entStr = (__bridge NSString *)value;
        NSRange dotRange = [entStr rangeOfString:@"."];
        NSString *result = (dotRange.location != NSNotFound &&
                            dotRange.location + 1 < entStr.length)
            ? [entStr substringFromIndex:dotRange.location + 1] : entStr;
        CFRelease(value);
        if (error) CFRelease(error);
        [self hook_setHostIdentifier:result];
        return;
    }
    if (value) CFRelease(value);
    if (error) {
        NSLog(@"Error fetching entitlement: %@", error);
        CFRelease(error);
    }
    [self hook_setHostIdentifier:ignored];
}

@end
