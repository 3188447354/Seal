//
//  Notification.m
//  Seal Box TweakLoader
//
//  Adapted from LiveContainer upstream TweakLoader/Notification.m
//  (created by s s on 2025/7/21).
//
//  LiveContainer is Copyright (C) 2024-2025 Duy Tran (kdt) and contributors,
//  licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
//  This file is a derivative work under the same license.
//
//  Seal adaptations: gate and guest options via BoxGuestAppId() /
//  BoxGuestAppInfo() (NSUserDefaults key "boxGuestAppId"); SideStore
//  branch removed (installs only when fixLocalNotification is set);
//  host bundle ID derived at runtime via BoxHostBundleIdentifier()
//  instead of the upstream lcMainBundle global.
//

#import <UserNotifications/UserNotifications.h>
#import "BoxTweakLoaderShared.h"

@interface UNUserNotificationCenter (BoxTweakPrivate)
@property (nonatomic, copy) NSString *bundleIdentifier;
@end

__attribute__((constructor))
static void BoxNotificationGuestHooksInit(void) {
    if (!BoxGuestAppId()) return;
    if ([BoxGuestAppInfo()[@"fixLocalNotification"] boolValue]) {
        NSString *hostBundleId = BoxHostBundleIdentifier();
        if (hostBundleId.length > 0) {
            [UNUserNotificationCenter.currentNotificationCenter setBundleIdentifier:hostBundleId];
        }
    }
}
