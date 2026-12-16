// Adapted from LiveContainer upstream MultitaskSupport/UIKitHooks.m (AGPL-3.0).
//
//  UIKitHooks.m
//  LiveContainer
//
//  Created by Duy Tran on 25/6/26.
//
@import ObjectiveC;
#import "../Runtime/BoxUtils.h"
#import "UIKitPrivate+BoxMultitask.h"
#include <math.h>

static BOOL BoxHasRemoteSheetProviderSelector;

UIEdgeInsets BoxUIEdgeInsetsRotateToOrientation(UIEdgeInsets insets, UIInterfaceOrientation orientation) {
    switch(orientation) {
        case UIInterfaceOrientationLandscapeLeft:
            return UIEdgeInsetsMake(insets.left, 0, insets.right, insets.bottom);
        case UIInterfaceOrientationLandscapeRight:
            return UIEdgeInsetsMake(insets.left, insets.bottom, insets.right, 0);
        default:
            return insets;
    }
}

// Fix _UIPrototypingMenuSlider not continually updating its value on iOS 17+
// inside a hosted guest scene. A category would override _state for every
// slider interaction in the host process (Seal's own UI included), so this
// is a runtime swizzle installed by BoxUIKitFixesInit: _state reports 2
// only when the interaction's view sits inside a guest hosting hierarchy,
// and defers to the original implementation everywhere else.
static NSInteger (*BoxOrigFluidSliderState)(id, SEL);

API_AVAILABLE(ios(17.0))
static NSInteger BoxHookFluidSliderState(id self, SEL _cmd) {
    UIView *view = nil;
    if ([self respondsToSelector:@selector(view)]) {
        view = [self performSelector:@selector(view)];
    }
    if ([view isKindOfClass:UIView.class]) {
        Class hostingView = NSClassFromString(@"_UISceneHostingView");
        Class presentationView = NSClassFromString(@"_UIScenePresentationView");
        for (UIView *ancestor = view; ancestor; ancestor = ancestor.superview) {
            if ((hostingView && [ancestor isKindOfClass:hostingView]) ||
                (presentationView && [ancestor isKindOfClass:presentationView])) {
                return 2;
            }
        }
    }
    return BoxOrigFluidSliderState ? BoxOrigFluidSliderState(self, _cmd) : 0;
}

API_AVAILABLE(ios(17.0))
static void BoxInstallFluidSliderHook(void) {
    Class cls = NSClassFromString(@"_UIFluidSliderInteraction");
    Method method = cls ? class_getInstanceMethod(cls, @selector(_state)) : NULL;
    if (!method) return;
    BoxOrigFluidSliderState = (NSInteger (*)(id, SEL))method_getImplementation(method);
    method_setImplementation(method, (IMP)BoxHookFluidSliderState);
}

@interface FBScene(hooks)
- (void)hook__performUpdateWithoutActivation:(void (^)(UIMutableApplicationSceneSettings *settings, FBSSceneTransitionContext *context))updateBlock;
@end

/// Hook to fix safe area scaling and orientation. We use superview's safeAreaInsets because self one tends to bug out with certain scaling, and also allows us to customize safe area while in PiP mode later on.
/// This hook applies across 18.0-27.0. 17.4+ is uncertain.
API_AVAILABLE(ios(17.0))
void hook_FBScene_performUpdateWithoutActivation(FBScene* self, SEL _cmd, void (^updateBlock)(UIMutableApplicationSceneSettings *, FBSSceneTransitionContext *)) {
    // We don't wanna mess up system extensions on iOS 26+
    if(BoxHasRemoteSheetProviderSelector && self.ui_viewServiceComponent) {
        [self hook__performUpdateWithoutActivation:updateBlock];
        return;
    }
    
    // Only scenes hosted by a _UISceneHostingController have a hosting
    // view whose geometry describes the guest. Legacy (17.4) scenes and
    // system extension scenes have other delegates; touching
    // sceneView on them can crash the host, so pass those through.
    id delegate = self.delegate;
    Class hostingClass = NSClassFromString(@"_UISceneHostingController");
    if (!hostingClass || ![delegate isKindOfClass:hostingClass]) {
        [self hook__performUpdateWithoutActivation:updateBlock];
        return;
    }
    _UISceneHostingController *controller = delegate;
    _UISceneHostingView *view = controller.sceneView;
    if (!view || !view.superview || !updateBlock) {
        [self hook__performUpdateWithoutActivation:updateBlock];
        return;
    }
    id wrappedBlock = ^(UIMutableApplicationSceneSettings *settings, FBSSceneTransitionContext *context) {
        updateBlock(settings, context);
        CGAffineTransform transform = view.transform;
        if (transform.a == 0 || transform.d == 0 ||
            !isfinite(transform.a) || !isfinite(transform.d)) {
            return;
        }
        UIEdgeInsets orig = view.superview.safeAreaInsets;
        if(BoxHasRemoteSheetProviderSelector && UIInterfaceOrientationIsLandscape(settings.interfaceOrientation)) {
            // apps with glass has an extra top safe area space, so clear it (will it cause inconsistencies?)
            orig.top = 0;
        }
        UIEdgeInsets insets = UIEdgeInsetsMake(orig.top / transform.d, orig.left / transform.a, orig.bottom / transform.d, orig.right / transform.a);
        if(@available(iOS 19.0, *)) {
            settings.safeAreaEdgeInsets = insets;
            // fix orientation
            settings.safeAreaInsetsPortrait = BoxUIEdgeInsetsRotateToOrientation(insets, settings.interfaceOrientation);
        } else {
            settings.safeAreaInsetsPortrait = insets;
        }
    };
    [self hook__performUpdateWithoutActivation:wrappedBlock];
}

void BoxUIKitFixesInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
    if (@available(iOS 17.0, *)) {
        BoxInstallFluidSliderHook();
        Class FBSceneClass = PrivClass(FBScene);
        if (!FBSceneClass) return;
        BoxHasRemoteSheetProviderSelector = [FBSceneClass instancesRespondToSelector:@selector(ui_viewServiceComponent)];
        class_addMethod(FBSceneClass, @selector(hook__performUpdateWithoutActivation:), (IMP)hook_FBScene_performUpdateWithoutActivation, "v@:@");
        swizzle(FBSceneClass, @selector(_performUpdateWithoutActivation:), @selector(hook__performUpdateWithoutActivation:));
    }
    });
}
