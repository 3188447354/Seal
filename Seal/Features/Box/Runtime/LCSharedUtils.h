// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
// SideStore/AppGroup/container-lock helpers from upstream are removed.
@import Foundation;

@interface BoxSharedUtils : NSObject
/// Host team identifier, from the application-identifier entitlement prefix.
+ (NSString *_Nullable)teamIdentifier;
/// Host bundle identifier, read at runtime (Debug builds carry a team suffix).
+ (NSString *_Nullable)hostBundleIdentifier;
/// Relaunch Seal itself via LSApplicationWorkspace, then kill this process
/// (ptrace PT_DENY_ATTACH + SIGKILL) from the completion handler.
/// classicMode != 0 adds the FrontBoard __ActivateAsClassic option.
+ (BOOL)relaunchSelfWithClassicMode:(NSUInteger)classicMode;
/// Parse seal://box-launch?app-id=<appUUID>&container-id=<containerUUID>
/// &open-url=<base64 URL>, record the selection and relaunch into the guest.
+ (BOOL)launchGuestAppWithURL:(NSURL *)url;
@end
