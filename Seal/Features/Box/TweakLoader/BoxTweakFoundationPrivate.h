//
//  BoxTweakFoundationPrivate.h
//  Seal Box TweakLoader
//
//  Private Foundation / Security declarations needed by the TweakLoader
//  guest hooks. Adapted from LiveContainer upstream
//  (upstream/LiveContainer/LiveContainer/FoundationPrivate.h), trimmed to
//  the SecTask subset TweakLoader actually uses and renamed with a Box
//  prefix so the Xcode header map (basename resolution) cannot cross-wire
//  it with any same-named header in the Runtime target.
//
//  LiveContainer is Copyright (C) 2024-2025 Duy Tran (kdt) and contributors,
//  licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
//  This file is a derivative work under the same license.
//

#import <Foundation/Foundation.h>

void *SecTaskCreateFromSelf(CFAllocatorRef allocator);
NSString *SecTaskCopyTeamIdentifier(void *task, NSError **error);
CFTypeRef SecTaskCopyValueForEntitlement(void *task, CFStringRef key, CFErrorRef *error);
