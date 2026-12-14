//
//  BoxHomeButton.m
//  Seal Box TweakLoader
//
//  Written for Seal (not ported from LiveContainer upstream): an in-guest
//  Home button pinned to the bottom-left corner that returns to the Seal
//  UI. Behaviour follows the version previously added to a LiveContainer
//  build for Seal: 56pt round button, house.fill symbol, translucent
//  black background, haptic tap, always visible.
//
//  Return path: BoxReturnToHostUI() (BoxTweakLoaderShared) prefers the
//  host-exported BoxReturnToHost symbol and falls back to writing
//  box.selectedAppID=ui plus relaunching the host with
//  seal://box-launch?app-id=ui and exiting.
//
//  Licensed under the GNU Affero General Public License v3.0 (AGPL-3.0),
//  matching the rest of this target.
//

#import <UIKit/UIKit.h>
#import "BoxTweakLoaderShared.h"

static const NSInteger BoxHomeButtonTag = 0xB0B0;
static const CGFloat BoxHomeButtonSize = 56.0;
static const CGFloat BoxHomeButtonMargin = 16.0;

@interface BoxHomeButtonInstaller : NSObject
+ (instancetype)sharedInstaller;
- (void)installIfNeeded;
@end

@implementation BoxHomeButtonInstaller

+ (instancetype)sharedInstaller {
    static BoxHomeButtonInstaller *installer;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        installer = [BoxHomeButtonInstaller new];
    });
    return installer;
}

- (UIWindow *)targetWindow {
    // The guest's ordinary-level key window. Alert/keyboard/text-effects
    // windows sit above UIWindowLevelNormal and are never chosen, so the
    // button cannot steal their place or be buried inside them.
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in [(UIWindowScene *)scene windows]) {
            if (window.windowLevel != UIWindowLevelNormal || window.hidden) continue;
            if (window.isKeyWindow) return window;
            if (!fallback) fallback = window;
        }
    }
    return fallback;
}

- (void)positionButton:(UIButton *)button inWindow:(UIWindow *)window {
    CGFloat bottomInset = MAX(window.safeAreaInsets.bottom, BoxHomeButtonMargin);
    button.frame = CGRectMake(BoxHomeButtonMargin,
                              CGRectGetHeight(window.bounds) - bottomInset - BoxHomeButtonSize,
                              BoxHomeButtonSize,
                              BoxHomeButtonSize);
}

- (void)installIfNeeded {
    UIWindow *window = [self targetWindow];
    if (!window) return;

    UIButton *button = (UIButton *)[window viewWithTag:BoxHomeButtonTag];
    if (!button) {
        button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.tag = BoxHomeButtonTag;
        button.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.45];
        button.layer.cornerRadius = BoxHomeButtonSize / 2.0;
        button.layer.masksToBounds = YES;
        button.accessibilityLabel = @"返回 Seal";
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightSemibold];
        UIImage *image = [UIImage systemImageNamed:@"house.fill" withConfiguration:configuration];
        [button setImage:[image imageWithTintColor:UIColor.whiteColor
                                     renderingMode:UIImageRenderingModeAlwaysOriginal]
                forState:UIControlStateNormal];
        [button addTarget:self
                   action:@selector(homeButtonTapped)
         forControlEvents:UIControlEventTouchUpInside];
        // Pin to the bottom-left across rotation/resizing.
        button.autoresizingMask = UIViewAutoresizingFlexibleTopMargin |
                                  UIViewAutoresizingFlexibleRightMargin;
        [window addSubview:button];
    }
    [self positionButton:button inWindow:window];
    [window bringSubviewToFront:button];
}

- (void)homeButtonTapped {
    UIImpactFeedbackGenerator *generator =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [generator prepare];
    [generator impactOccurred];
    BoxReturnToHostUI();
}

- (void)windowNotification:(NSNotification *)notification {
    [self installIfNeeded];
}

- (void)orientationNotification:(NSNotification *)notification {
    // Re-pin after rotation so the safe-area offset stays correct; the
    // autoresizing mask already keeps the button at the bottom-left
    // during the rotation itself.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self installIfNeeded];
    });
}

@end

__attribute__((constructor))
static void BoxHomeButtonInit(void) {
    if (!BoxGuestAppId()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        BoxHomeButtonInstaller *installer = [BoxHomeButtonInstaller sharedInstaller];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:installer
                   selector:@selector(windowNotification:)
                       name:UIWindowDidBecomeKeyNotification
                     object:nil];
        [center addObserver:installer
                   selector:@selector(windowNotification:)
                       name:UIWindowDidBecomeVisibleNotification
                     object:nil];
        [center addObserver:installer
                   selector:@selector(orientationNotification:)
                       name:UIDeviceOrientationDidChangeNotification
                     object:nil];
        [center addObserver:installer
                   selector:@selector(windowNotification:)
                       name:UIApplicationDidBecomeActiveNotification
                     object:nil];
        [installer installIfNeeded];
    });
}
