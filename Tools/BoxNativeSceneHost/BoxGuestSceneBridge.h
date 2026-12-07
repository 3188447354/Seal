#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN

/// A handle owns the native UIKit remote-scene controller. The caller must
/// pass the PID of its live system-created XPC connection, not user input.
@interface BoxGuestSceneHandle : NSObject
@property(nonatomic, strong, readonly, nullable) UIViewController *viewController;
@property(nonatomic, copy, readonly, nullable) NSString *errorMessage;
- (void)invalidate;
@end

BoxGuestSceneHandle *BoxOpenGuestScene(int32_t processID);
NS_ASSUME_NONNULL_END
