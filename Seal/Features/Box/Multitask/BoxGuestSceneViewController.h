// Guest scene hosting, adapted from LiveContainer upstream
// MultitaskSupport/AppSceneViewController (AGPL-3.0), trimmed to fullscreen
// hosting: no dock/decorated window/PiP. The guest runs in the BoxLiveProcess
// extension process; this controller hosts its scene inside Seal's UI, so
// returning to Seal never exits the Seal process.
#import "UIKitPrivate+BoxMultitask.h"
#import "../Runtime/FoundationPrivate.h"
@import UIKit;
@import Foundation;

@class BoxGuestSceneViewController;

@protocol BoxGuestSceneViewControllerDelegate <NSObject>
- (void)boxGuestSceneVCAppDidExit:(BoxGuestSceneViewController *)vc;
- (void)boxGuestSceneVC:(BoxGuestSceneViewController *)vc didInitializeWithError:(NSError *)error;
@end

@interface BoxGuestSceneViewController : UIViewController<_UISceneSettingsDiffAction>
@property(nonatomic) NSString *appID;
@property(nonatomic) NSString *containerID;
@property(nonatomic) int pid;
@property(nonatomic, weak) id<BoxGuestSceneViewControllerDelegate> delegate;
/// Host-drawn home button tap (overlay above the guest scene, drawn by
/// the Seal process like LiveContainer's dock home): the manager hides
/// the guest scene; neither process exits. This is the guaranteed
/// return path — the guest-internal home button is auxiliary.
@property(nonatomic, copy) void (^onReturnHome)(void);
@property(nonatomic, readonly) BOOL isAppRunning;
/// YES once the hosting plumbing (presenter/hosting controller + scene +
/// content view) exists. The manager waits for this instead of sleeping a
/// fixed interval before presenting.
@property(nonatomic, readonly) BOOL isSceneReady;
/// Raw pid liveness, ignoring extension-state flags. Used to wait for
/// actual process death before a classic-mode fallback.
@property(nonatomic, readonly) BOOL isProcessAlive;
/// rootPath is the Box root this launch runs from: the App Group root
/// normally, or the escape staging root inside the extension container
/// when no group is usable by both processes.
- (instancetype)initWithAppID:(NSString *)appID
                  containerID:(NSString *)containerID
                     rootPath:(NSString *)rootPath
                     delegate:(id<BoxGuestSceneViewControllerDelegate>)delegate;
/// Idempotent. Safe before the extension request has handed back a pid:
/// the request is cancelled/killed as soon as it materializes.
- (void)terminate;
/// Idempotent scene/presenter teardown (also run from dealloc).
- (void)invalidateSceneResources;
- (void)openURLScheme:(NSString *)urlString;
/// Spawn the extension once with an empty request so the system
/// creates its data container (escape staging needs it to exist),
/// then cancel whatever is left. Completion runs on the main queue
/// with NO when the extension lookup itself failed. Lives in ObjC
/// because begin/cancel are private NSExtension methods declared in
/// FoundationPrivate.h, invisible to Swift.
+ (void)probeExtensionContainerWithIdentifier:(NSString *)extensionID
                                   completion:(void (^)(BOOL spawned))completion;
@end
