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
- (instancetype)initWithAppID:(NSString *)appID
                  containerID:(NSString *)containerID
                     delegate:(id<BoxGuestSceneViewControllerDelegate>)delegate;
- (void)terminate;
- (void)openURLScheme:(NSString *)urlString;
@end
