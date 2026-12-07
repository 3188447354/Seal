#import "BoxGuestSceneBridge.h"
#import <dlfcn.h>

/// Runtime-resolved native framework interfaces, restricted to the process
/// created by Seal's own extension point. No policy patching, task access,
/// entitlement changes, XPC validation overrides or synthetic input.
@interface NSObject (BoxGuestSceneCalls)
+ (id)predicateMatchingIdentifier:(NSNumber *)identifier;
+ (id)handleForPredicate:(id)predicate error:(NSError **)error;
+ (id)specification;
- (instancetype)initWithProcessIdentity:(id)identity;
- (void)setSceneSpecification:(id)specification;
- (void)setAdditionalExtensions:(NSOrderedSet *)extensions;
- (instancetype)initWithAdvancedConfiguration:(id)configuration;
- (UIViewController *)sceneViewController;
- (void)invalidate;
@end

// Scope the identity selector to the expected process-handle interface;
// other SDK classes have unrelated identity selectors with different types.
@protocol BoxGuestProcessIdentity <NSObject>
- (id)identity;
@end

@interface BoxGuestSceneHandle ()
@property(nonatomic, strong, readwrite, nullable) UIViewController *viewController;
@property(nonatomic, copy, readwrite, nullable) NSString *errorMessage;
@property(nonatomic, strong, nullable) id nativeHost;
@end

@implementation BoxGuestSceneHandle
- (void)invalidate {
    if ([_nativeHost respondsToSelector:@selector(invalidate)]) {
        @try { [_nativeHost invalidate]; }
        @catch (NSException *exception) { NSLog(@"[Box] Scene invalidation: %@", exception.reason); }
    }
    _nativeHost = nil;
    _viewController = nil;
}
@end

BoxGuestSceneHandle *BoxOpenGuestScene(int32_t processID) {
    BoxGuestSceneHandle *result = [BoxGuestSceneHandle new];
    if (![NSThread isMainThread] || processID <= 0) {
        result.errorMessage = @"Invalid remote process.";
        return result;
    }
    @try {
        // Use the system's actual identity resolution and scene hosting API.
        // The OS remains responsible for checking ownership/authorization.
        static void *runningBoard;
        if (!runningBoard)
            runningBoard = dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices",
                                  RTLD_LAZY | RTLD_LOCAL);
        Class predicateClass = NSClassFromString(@"RBSProcessPredicate");
        Class handleClass = NSClassFromString(@"RBSProcessHandle");
        Class specificationClass = NSClassFromString(@"UIApplicationSceneSpecification");
        Class configClass = NSClassFromString(@"_UISceneHostingControllerAdvancedConfiguration");
        Class hostClass = NSClassFromString(@"_UISceneHostingController");
        if (![predicateClass respondsToSelector:@selector(predicateMatchingIdentifier:)] ||
            ![handleClass respondsToSelector:@selector(handleForPredicate:error:)] ||
            ![specificationClass respondsToSelector:@selector(specification)] ||
            ![configClass instancesRespondToSelector:@selector(initWithProcessIdentity:)] ||
            ![configClass instancesRespondToSelector:@selector(setSceneSpecification:)] ||
            ![hostClass instancesRespondToSelector:@selector(initWithAdvancedConfiguration:)] ||
            ![hostClass instancesRespondToSelector:@selector(sceneViewController)]) {
            result.errorMessage = @"Native UIApplication scene interface unavailable.";
            return result;
        }
        id predicate = [predicateClass predicateMatchingIdentifier:@(processID)];
        NSError *error = nil;
        id process = predicate ? [handleClass handleForPredicate:predicate error:&error] : nil;
        id<BoxGuestProcessIdentity> processHandle = process;
        id identity = [processHandle respondsToSelector:@selector(identity)] ? [processHandle identity] : nil;
        if (!identity) {
            result.errorMessage = error.localizedDescription ?: @"System did not resolve the Guest process.";
            return result;
        }
        id specification = [specificationClass specification];
        id config = [[configClass alloc] initWithProcessIdentity:identity];
        if (!config || !specification) {
            result.errorMessage = @"Native scene configuration unavailable.";
            return result;
        }
        [config setSceneSpecification:specification];
        if (@available(iOS 27.0, *)) {
            // The iOS 27 system chooses its event deferring configuration.
        } else {
            Class eventExtension = NSClassFromString(@"_UISceneHostingEventDeferringExtension");
            if (eventExtension && [config respondsToSelector:@selector(setAdditionalExtensions:)])
                [config setAdditionalExtensions:[NSOrderedSet orderedSetWithObject:eventExtension]];
        }
        id owner = [[hostClass alloc] initWithAdvancedConfiguration:config];
        UIViewController *controller = [owner sceneViewController];
        if (![controller isKindOfClass:UIViewController.class]) {
            if ([owner respondsToSelector:@selector(invalidate)]) [owner invalidate];
            result.errorMessage = @"System did not supply a native remote scene controller.";
            return result;
        }
        result.nativeHost = owner;
        result.viewController = controller;
    } @catch (NSException *exception) {
        [result invalidate];
        result.errorMessage = exception.reason ?: @"Native scene attachment failed.";
    }
    return result;
}
