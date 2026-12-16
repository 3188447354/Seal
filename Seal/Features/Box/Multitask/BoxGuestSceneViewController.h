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
@property(nonatomic, readonly) BOOL isAppRunning;
/// YES once the hosting plumbing (presenter/hosting controller + scene +
/// content view) exists. The manager waits for this instead of sleeping a
/// fixed interval before presenting.
@property(nonatomic, readonly) BOOL isSceneReady;
/// Raw pid liveness, ignoring extension-state flags. Used to wait for
/// actual process death before a classic-mode fallback.
@property(nonatomic, readonly) BOOL isProcessAlive;
- (instancetype)initWithAppID:(NSString *)appID
                  containerID:(NSString *)containerID
                     delegate:(id<BoxGuestSceneViewControllerDelegate>)delegate;
/// Idempotent. Safe before the extension request has handed back a pid:
/// the request is cancelled/killed as soon as it materializes.
- (void)terminate;
/// Idempotent scene/presenter teardown (also run from dealloc).
- (void)invalidateSceneResources;
- (void)openURLScheme:(NSString *)urlString;
@end
