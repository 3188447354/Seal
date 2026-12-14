//
//  BoxTweakUIKitPrivate.h
//  Seal Box TweakLoader
//
//  Private UIKit / LaunchServices declarations needed by the TweakLoader
//  guest hooks. Adapted from LiveContainer upstream
//  (upstream/LiveContainer/LiveContainer/UIKitPrivate.h), trimmed to the
//  subset TweakLoader actually uses and renamed with a Box prefix so the
//  Xcode header map (basename resolution) cannot cross-wire it with any
//  same-named header in the Runtime target.
//
//  LiveContainer is Copyright (C) 2024-2025 Duy Tran (kdt) and contributors,
//  licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
//  This file is a derivative work under the same license.
//

#import <UIKit/UIKit.h>

@interface UIActivityContinuationManager : UIResponder
- (NSDictionary *)handleActivityContinuation:(NSDictionary *)activityDict isSuspended:(id)isSuspended;
@end

@interface UIApplication (BoxTweakPrivate)
- (UIActivityContinuationManager *)_getActivityContinuationManager;
@end

@interface UIOpenURLAction : NSObject
- (NSURL *)url;
- (instancetype)initWithURL:(NSURL *)arg1;
@end

@interface FBSSceneTransitionContext : NSObject
@property (nonatomic, copy) NSSet *actions;
@end

@interface UIApplicationSceneTransitionContext : FBSSceneTransitionContext
@property (nonatomic, retain) NSDictionary *payload;
@end

@interface UIApplicationSceneSettings : NSObject
@end

@interface UIApplicationSceneClientSettings : NSObject
@end

@interface UIMutableApplicationSceneSettings : UIApplicationSceneSettings
@property (assign, nonatomic) UIDeviceOrientation deviceOrientation;
- (void)setInterfaceOrientation:(UIInterfaceOrientation)o;
@end

@interface UIMutableApplicationSceneClientSettings : UIApplicationSceneClientSettings
@property (assign, nonatomic) UIDeviceOrientation deviceOrientation;
@property (nonatomic, assign) NSInteger interfaceOrientation;
@property (nonatomic, assign) NSInteger statusBarStyle;
@end

@interface FBSSceneParameters : NSObject
@property (nonatomic, copy) UIApplicationSceneSettings *settings;
@property (nonatomic, copy) UIApplicationSceneClientSettings *clientSettings;
- (instancetype)initWithXPCDictionary:(NSDictionary *)dict;
@end

@interface FBSMutableSceneParameters : FBSSceneParameters
@property (nonatomic, copy) UIMutableApplicationSceneSettings *settings;
@end

@interface UIWindow (BoxTweakPrivate)
- (void)setAutorotates:(BOOL)autorotates forceUpdateInterfaceOrientation:(BOOL)force;
@end

@interface _LSOpenConfiguration : NSObject
@property (nonatomic, copy) NSDictionary *frontBoardOptions;
@end

// Note: FBSOpenApplicationOptionKey* are intentionally not declared as
// externs here. They are data symbols in the private FrontBoardServices
// framework; referencing them directly could fail this dylib's load in a
// guest process where that framework is not yet loaded. Resolve them with
// dlsym(RTLD_DEFAULT, ...) at use sites instead.

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)openApplicationWithBundleID:(NSString *)arg1;
- (BOOL)openURL:(id)url;
- (BOOL)isApplicationAvailableToOpenURL:(id)arg1 error:(id *)arg2;
- (void)openApplicationWithBundleIdentifier:(NSString *)bundleID
                              configuration:(_LSOpenConfiguration *)configuration
                          completionHandler:(void (^)(BOOL, NSError *))completion;
- (void)openApplicationWithBundleIdentifier:(NSString *)bundleID
                         usingConfiguration:(_LSOpenConfiguration *)configuration
                          completionHandler:(void (^)(BOOL, NSError *))completion;
@end

@interface DOCConfiguration : NSObject
- (void)setHostIdentifier:(NSString *)ignored;
@end
