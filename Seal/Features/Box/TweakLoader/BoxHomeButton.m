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
@property(nonatomic, strong) UIButton *button;
@property(nonatomic, weak) UIWindow *buttonWindow;
@property(nonatomic, strong) NSTimer *keepFrontTimer;
+ (instancetype)sharedInstaller;
- (void)installIfNeeded;
- (void)startKeepFrontTimer;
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
    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat x = MAX(safe.left, BoxHomeButtonMargin);
    CGFloat bottomInset = MAX(safe.bottom, BoxHomeButtonMargin);
    CGFloat y = CGRectGetHeight(window.bounds) - bottomInset - BoxHomeButtonSize;
    // Clamp inside the window for split-view / resized bounds.
    x = MIN(x, MAX(0, CGRectGetWidth(window.bounds) - BoxHomeButtonSize));
    y = MAX(0, MIN(y, MAX(0, CGRectGetHeight(window.bounds) - BoxHomeButtonSize)));
    button.frame = CGRectMake(x, y, BoxHomeButtonSize, BoxHomeButtonSize);
}

- (UIButton *)makeButton {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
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
    button.autoresizingMask = UIViewAutoresizingFlexibleTopMargin |
                              UIViewAutoresizingFlexibleRightMargin;
    return button;
}

- (void)installIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self installIfNeeded]; });
        return;
    }
    UIWindow *window = [self targetWindow];
    if (!window) return;

    // The button is held strongly by the installer and identified by
    // identity, never by tag: a guest view reusing the tag must not be
    // hijacked, and the real button must survive window switches.
    if (!self.button) {
        self.button = [self makeButton];
    }
    UIButton *button = self.button;
    if (button.superview != window) {
        [button removeFromSuperview];
        [window addSubview:button];
        self.buttonWindow = window;
    }
    // Restore anything the guest may have changed on it.
    button.hidden = NO;
    button.alpha = 1.0;
    button.userInteractionEnabled = YES;
    [self positionButton:button inWindow:window];
    [window bringSubviewToFront:button];
}

- (void)startKeepFrontTimer {
    if (self.keepFrontTimer) return;
    // Fullscreen modals and the keyboard cover the button without any
    // public notification reaching us; a slow periodic re-front (plus
    // reposition for rotation/resize/safe-area changes) guarantees the
    // return path comes back. 1s is far below perceptible cost.
    self.keepFrontTimer = [NSTimer timerWithTimeInterval:1.0
                                                  target:self
                                                selector:@selector(installIfNeeded)
                                                userInfo:nil
                                                 repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.keepFrontTimer
                            forMode:NSRunLoopCommonModes];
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
    dispatch_async(dispatch_get_main_queue(), ^{
        [self installIfNeeded];
    });
}

@end

__attribute__((constructor))
static void BoxHomeButtonInit(void) {
    // Removed 2026-12-18 (MJ): the in-guest house is gone; returning
    // to Seal and switching guests go through the host side dock
    // only. Its return channels were sandbox-dropped anyway
    // (OSStatus -50 on device).
    return;
    if (!BoxGuestAppId()) return;
    // Multitask guests already get the host-drawn home button overlay
    // (48pt, Seal process). Installing the in-guest 56pt button too
    // shows two houses, and the guest-side one cannot reach the host
    // through the sandbox-dropped channels. Classic mode keeps it:
    // there is no host overlay when the guest runs in-process.
    if (BoxIsLiveProcess()) return;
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
        [center addObserver:installer
                   selector:@selector(windowNotification:)
                       name:UIKeyboardDidShowNotification
                     object:nil];
        [center addObserver:installer
                   selector:@selector(windowNotification:)
                       name:UIKeyboardDidHideNotification
                     object:nil];
        [installer installIfNeeded];
        [installer startKeepFrontTimer];
    });
}
