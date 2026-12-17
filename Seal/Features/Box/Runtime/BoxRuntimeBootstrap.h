// Seal Box runtime: classic-mode bootstrap entry points, adapted from
// LiveContainer upstream (upstream/LiveContainer, AGPL-3.0;
// see upstream/LiveContainer/LICENSE). Phase 1: classic mode only.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Returned by BoxBootstrapMain when this process should run the Seal UI
/// (no guest selected, or the guest asked to return to the host).
/// Any other return value is a process exit code: a guest was selected but
/// launching it failed (details in the box.error defaults key), or the
/// guest's main returned. When a guest launches successfully
/// BoxBootstrapMain never returns.
#define BOX_BOOTSTRAP_RUN_HOST (-100)

#ifdef __cplusplus
extern "C" {
#endif

/// Process entry dispatch, called from main() before any UIKit/SwiftUI
/// setup. Reads box.selectedAppID / box.selectedContainerID /
/// box.launchURL from the host defaults; enters the guest or returns
/// BOX_BOOTSTRAP_RUN_HOST.
int BoxBootstrapMain(int argc, char *argv[]);

/// Box storage root (…/Seal/BoxV2). Guests must live in the App Group
/// container: the LiveProcess extension sandbox refuses to mmap/execute
/// guest code from the host app's private Library/Application Support
/// (security-scoped bookmark access does not lift that), which made
/// every multitask guest die in dlopen and present a black scene.
/// Resolution order: BOX_ROOT_PATH env (host passes it to the
/// extension), then the group.com.mjorb.seal.widgets container (host
/// and extension are both entitled), then the legacy host-private
/// path when no group container is available.
NSString *_Nullable BoxStorageRootPath(void);

/// Pre-1.1.11 host-private Box root, for migration/compat reads only.
NSString *_Nullable BoxLegacyStorageRootPath(void);

/// This process's signed `com.apple.security.application-groups`
/// entitlement values (exact registered names), or an empty array when
/// the entitlement is absent/unreadable. Single source for the Swift
/// (BoxStorage) and ObjC (BoxStorageRootPath) candidate lists.
NSArray<NSString *> *BoxEntitledAppGroups(void);

/// Escape staging root inside the BoxLiveProcess extension's own data
/// container (`<ext container>/Library/Application Support/Seal/BoxV2`),
/// for installs where no App Group container is usable by both host
/// and extension. The host reaches the extension container through the
/// hotd0g sandbox-extension channel (Glass/WCHotd0g, resolved by dlsym
/// so the extension binary — which does not link Glass — still links);
/// the grant handle is held for the host process lifetime, mirroring
/// WCSandbox's container-tree escape. Returns nil and fills `failure`
/// with the classified reason (carrier / hotd0g-unavailable / container
/// not found) when the escape channel cannot be established; failure
/// is not cached, so a later launch may retry.
NSString *_Nullable BoxEscapeStagingRootPath(NSString *_Nullable *_Nullable failure);

/// Stage one guest for multitask launch from the escape root: syncs
/// `Library/<appID>/Guest` (the executable bundle the extension must
/// mmap from its own container) from `sourceRoot`, and symlinks
/// `Containers` and `box.log` back to the source root so guest data
/// and the log stay single-copy. Idempotent; an unchanged guest bundle
/// (stamp match) is not recopied. Returns the staging root, or nil
/// with `failure` set. Host process only; may copy gigabytes, call
/// off the main thread.
/// Multi-level private-class resolution: exact name, module-prefixed
/// variants, then a class-list scan for a name-suffix match — every
/// level verified against `markerSelector` (class or instance method)
/// so a same-named unrelated class is never accepted. Returns nil
/// when no level verifies; callers must fail cleanly, not guess.
Class _Nullable BoxResolvePrivateClass(NSString *name, SEL _Nullable markerSelector);

NSString *_Nullable BoxPrepareEscapeStaging(NSString *appID,
                                            NSString *containerID,
                                            NSString *sourceRoot,
                                            NSString *_Nullable *_Nullable failure);

/// Host-side launch: records the selection in the host defaults, asks
/// LaunchServices to relaunch Seal itself, then kills this process so the
/// new process enters the guest in classic mode. appID/containerID are the
/// BoxV2 app/container UUID strings; launchURL may be nil. On success this
/// process is killed from the relaunch completion handler and never
/// returns to the UI; returns NO only if the relaunch could not be
/// requested at all.
BOOL BoxLaunchGuestApp(NSString *appID, NSString *_Nullable containerID, NSString *_Nullable launchURL);

/// Reads and clears the box.error defaults key left by a failed guest
/// launch. Returns nil when there is no pending error.
NSString *_Nullable BoxConsumeLaunchError(void);

/// Guest-side return to the Seal UI. Exported with default visibility so
/// TweakLoader.dylib (which cannot link the main app) can find it with
/// dlsym(RTLD_DEFAULT, "BoxReturnToHost"). Writes box.selectedAppID=ui,
/// clears the container/launchURL keys, relaunches Seal and kills this
/// process.
__attribute__((used, visibility("default")))
void BoxReturnToHost(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
